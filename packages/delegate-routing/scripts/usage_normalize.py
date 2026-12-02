"""Parse and attribute Reader stdout for credential collection and offline replay."""

from __future__ import annotations

from datetime import datetime
from typing import Annotated, NamedTuple, cast

from credential_usage.envelope import (
    Account, Envelope, Instant, InvalidWindow, ObservedWindow, Window, WindowId,
)
from pydantic import (
    BaseModel, BeforeValidator, JsonValue, TypeAdapter, ValidationError,
)

from usage.scope import Nonempty, Registration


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


class Capture(BaseModel, extra="forbid", strict=True):
    """Read a saved Reader exit status, finish time and stdout before attribution."""

    exit: int
    finishedAt: Instant | None = None
    stdout: str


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
