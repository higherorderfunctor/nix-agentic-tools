"""Attribute Reader stdout for live collection and replay; turn saved windows into ranking allowances."""

from __future__ import annotations

from datetime import datetime
from typing import Annotated, Literal, NamedTuple, Self, cast

from credential_usage.envelope import (
    Account, Envelope, Instant, InvalidWindow, MissingWindow, ObservedWindow, Window, WindowId,
)
from pydantic import (
    MISSING, BaseModel, BeforeValidator, Field, JsonValue, StrictInt, StrictStr, TypeAdapter,
    ValidationError, model_validator,
)

from usage.scope import Amount, LimitSpec, LimitValues, Nonempty, Positive, Registration, Route


def shell_window(value: object) -> Window:
    """Translate usage-cpa.sh's untagged window into the shared allowance type."""
    if not isinstance(value, dict) or "state" in value:
        raise ValueError("expected untagged shell window")
    raw = cast(dict[str, object], value)
    try:
        return ObservedWindow.model_validate({"enforced": None, **raw, "state": "observed"})
    except ValidationError as error:
        fields = {issue["loc"] for issue in error.errors(include_input=False)}
        if fields and fields <= {("resetsAt",), ("windowSeconds",)}:
            reason = "invalid-duration" if ("windowSeconds",) in fields else "invalid-reset"
            if raw.get("remainingPercent") == 0 and raw.get("usedPercent") == 100:
                return InvalidWindow(state="invalid", reason=reason, remainingPercent=0)
            return InvalidWindow(state="invalid", reason=reason)
        # The shared reason codes do not distinguish non-timing field errors.
        return InvalidWindow(state="invalid", reason="invalid-utilization")


class ShellEnvelope(BaseModel, extra="forbid", strict=True):
    """Read the unversioned Claude and Cloudflare shell results without inventing binding or inventory terms."""

    account: Account
    balances: list[JsonValue]
    bonuses: list[JsonValue]
    pool: Nonempty
    windows: dict[WindowId, Annotated[Window, BeforeValidator(shell_window)]]


reader_output: TypeAdapter[Envelope | ShellEnvelope] = TypeAdapter(Envelope | ShellEnvelope)


def normalize(snapshot: Snapshot, now: int) -> Normalized:
    """Keep every configured limit and explain allowance the ranking cannot use."""
    pools: dict[str, PoolEvidence] = {}
    for name, registration in sorted(snapshot.pools.items()):
        capture = read_snapshot_capture(snapshot.readers.get(name), registration)
        limits = [
            window_observation(identifier, spec, capture, now)
            for identifier, spec in sorted(registration.limits.items())
        ]
        source = capture.envelope
        registered = {spec.window for spec in registration.limits.values()}
        pools[name] = PoolEvidence(
            envelope=source if isinstance(source, Envelope) else None,
            limits=limits,
            scopeResolved=source is not None and source.windows.keys() <= registered,
        )
    return Normalized(asOf=now, pools=pools, routes=snapshot.routes)


class Attributed(NamedTuple):
    """An account-checked capture: its source clock and the parsed envelope."""

    observed_at: datetime | None
    envelope: Envelope | ShellEnvelope
    reason: None = None


class Refused(NamedTuple):
    """A refused capture: the command's finish time when known, and the reason."""

    observed_at: datetime | None
    reason: str
    envelope: None = None


# Either variant, never both; the None fields keep .reason and .envelope readable on the union.
CaptureEvidence = Attributed | Refused


class Capture(BaseModel):
    """Read a saved Reader exit status, finish time and stdout before attribution."""

    exit: StrictInt
    finishedAt: Instant | None = None
    stdout: StrictStr


def read_snapshot_capture(raw: object, registration: Registration) -> CaptureEvidence:
    """Read a saved command and validate its single account before using its windows."""
    if raw is None:
        return Refused(None, "missing-capture")
    try:
        capture = Capture.model_validate(raw)
    except ValidationError:
        return Refused(None, "invalid-envelope")

    return read_capture(capture, registration)


def read_capture(capture: Capture | None, registration: Registration) -> CaptureEvidence:
    """Attribute a saved result without executing its Reader."""
    if capture is None:
        return Refused(None, "missing-capture")
    if capture.exit != 0:
        return Refused(capture.finishedAt, "exit-nonzero")
    return attributed_capture(capture.stdout, registration, capture.finishedAt)


def attributed_capture(
    stdout: str, registration: Registration, finished_at: datetime | None
) -> CaptureEvidence:
    """Validate stdout and bind its evidence to the registered pool and credential."""
    try:
        envelope = reader_output.validate_json(stdout)
    except ValidationError as error:
        invalid_json = any(
            item["type"] == "json_invalid" for item in error.errors(include_input=False)
        )
        return Refused(finished_at, "invalid-json" if invalid_json else "invalid-envelope")
    if envelope.pool != registration.readerPool:
        return Refused(finished_at, "pool-mismatch")
    auth_index = envelope.account.auth_index
    if registration.pin is not None and auth_index is not None and registration.pin != auth_index:
        return Refused(finished_at, "account-mismatch")
    source_time = envelope.observedAt if isinstance(envelope, Envelope) else finished_at
    return Attributed(source_time, envelope)


def window_observation(identifier: str, spec: LimitSpec, capture: CaptureEvidence, now: int) -> Observation:
    """Project one window onto its configured capacity; keep proven zeros and explain unusable readings."""
    observation = Observation(
        capacity=spec.capacity,
        id=identifier,
        models=spec.models,
        observedAt=int(capture.observed_at.timestamp()) if capture.observed_at else None,
        role=spec.role,
    )
    window = capture.envelope.windows.get(spec.window) if capture.envelope is not None else None
    if window is None:
        observation.reason = capture.reason or "missing-window"
        return observation
    if isinstance(window, (InvalidWindow, MissingWindow)):
        observation.status = window.state
        observation.reason = window.reason
        if isinstance(window, InvalidWindow) and window.remainingPercent is not MISSING:
            observation.remaining = 0.0
        return observation

    observation.remaining = spec.capacity * (window.remainingPercent / 100)
    observation.windowSeconds = window.windowSeconds
    observation.enforced = window.enforced
    observation.naturalResetAt = int(window.resetsAt.timestamp()) if window.resetsAt else None
    idle = window.usedPercent == 0 and window.remainingPercent == 100
    open_gate = spec.role == "gate" and window.remainingPercent > 0
    if observation.naturalResetAt is None and not idle and not open_gate:
        observation.status = "invalid"
        observation.reason = "missing-reset"
    elif observation.naturalResetAt is not None and observation.naturalResetAt <= now and not idle:
        observation.status = "stale"
        observation.reason = "expired-reset"
    else:
        observation.status = "valid"
        observation.reason = {None: "enforced-unknown", False: "not-enforced", True: None}[window.enforced]
        return observation

    if observation.remaining > 0:
        observation.remaining = None
    return observation


class SnapshotRegistration(Registration):
    """Older saved snapshots identify only the pool, with no credential pin."""

    limits: dict[str, LimitSpec]
    pin: Nonempty | None = None

    @model_validator(mode="after")
    def unique_windows(self) -> Self:
        """Refuse two limits that claim the same Reader window."""
        windows = {spec.window for spec in self.limits.values()}
        if len(windows) != len(self.limits):
            raise ValueError("duplicate-window-registration")
        return self


class Snapshot(BaseModel):
    """Bind saved commands to registered limits and routes before inspecting their output."""

    pools: dict[str, SnapshotRegistration]
    readers: dict[str, object]
    routes: list[Route]

    @model_validator(mode="after")
    def registered_models_exist(self) -> Self:
        """Refuse limits for models absent from the configured routes."""
        registered = {
            model
            for pool in self.pools.values()
            for spec in pool.limits.values()
            for model in spec.models
        }
        if registered - {route.id for route in self.routes}:
            raise ValueError("unknown-model")
        return self


class Observation(LimitValues):
    """Give ranking one configured limit's allowance and validity status."""

    enforced: bool | None = None
    id: str
    naturalResetAt: int | None = None
    observedAt: int | None = Field(default=None, exclude_if=lambda timestamp: timestamp is None)
    reason: str | None = None
    remaining: Amount | None = None
    status: Literal["invalid", "missing", "stale", "valid"] = "missing"
    windowSeconds: Positive | None = None


class PoolEvidence(BaseModel):
    """Keep configured limits together with their scope completeness."""

    envelope: Envelope | None = Field(default=None, exclude_if=lambda source: source is None)
    limits: list[Observation]
    scopeResolved: bool


class Normalized(BaseModel):
    """Return the replay clock, routes, and allowances used by ranking."""

    asOf: int
    pools: dict[str, PoolEvidence]
    routes: list[Route]
