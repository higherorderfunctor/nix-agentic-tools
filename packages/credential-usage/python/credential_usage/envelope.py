"""Usage Readers emit one Envelope per binding. Consumers validate its JSON at capture time."""

from datetime import UTC, datetime
from hashlib import sha256
import json
from math import isclose
import re
from typing import Annotated, Literal, Self, cast

from pydantic import (
    MISSING,
    AfterValidator,
    AwareDatetime,
    BeforeValidator,
    ConfigDict,
    Field,
    HttpUrl,
    ModelWrapValidatorHandler,
    PlainSerializer,
    PlainValidator,
    computed_field,
    model_validator,
)

from .transport import FrozenModel


class ContractModel(FrozenModel):
    """Reject extra fields, infinities and NaN throughout the public result."""

    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, field_title_generator=lambda name, _: name)


def aware_instant(value: object) -> datetime:
    """Read an ISO timestamp or a fill's datetime without treating numbers as epochs."""
    if isinstance(value, str):
        try:
            value = datetime.fromisoformat(value)
        except ValueError:
            raise ValueError("invalid ISO timestamp") from None
    if not isinstance(value, datetime) or value.utcoffset() is None:
        raise ValueError("timestamp needs a UTC offset")
    try:
        return value.astimezone(UTC)
    except OverflowError:
        raise ValueError("timestamp falls outside the UTC calendar") from None


def utc_text(value: datetime, finer: str = "") -> str:
    """Write a UTC instant with just the fractional digits the capture needs, including any finer than microseconds."""
    stamp = value.replace(tzinfo=None).isoformat(timespec="microseconds") + finer
    return stamp.rstrip("0").rstrip(".") + "Z"


WIRE_TIMESTAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.(\d+))?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)", re.ASCII)


def precise_instant(value: object) -> tuple[datetime, str]:
    """Read a Reader's (instant, finer digits) pair or one wire timestamp into a UTC microsecond instant and the digits beyond it."""
    match value:
        case tuple([datetime() as instant, str() as finer]) if re.fullmatch("[0-9]*", finer):
            return aware_instant(instant), finer.rstrip("0")
        case str() if (found := WIRE_TIMESTAMP.fullmatch(value)):
            return aware_instant(value), (found[1] or "")[6:].rstrip("0")
        case _:
            raise ValueError("expiry needs a (datetime, digits) pair or a timestamp like 2026-01-01T00:00:00.0000001Z")


Instant = Annotated[AwareDatetime, BeforeValidator(aware_instant), PlainSerializer(utc_text, when_used="json")]
"""Publish UTC instants at microsecond precision. Drop finer digits without rounding."""

PreciseInstant = Annotated[
    tuple[datetime, str], PlainValidator(precise_instant, json_schema_input_type=str),
    PlainSerializer(lambda pair: utc_text(*pair), return_type=str, when_used="json"),
]
"""Keep an expiry later in the capture's microsecond usable; consumers compare it with `(observedAt, "")`."""

Amount = Annotated[float, Field(ge=0)]
Name = Annotated[str, Field(pattern=r"\S")]


def distinct_names(values: tuple[Name, ...]) -> tuple[Name, ...]:
    """A credential set cannot contain the same index twice."""
    if len(values) != len(set(values)):
        raise ValueError("spend credential indices must be distinct")
    return values


AuthIndices = Annotated[tuple[Name, ...], Field(min_length=1), AfterValidator(distinct_names)]
"""A nonempty, deduplicated credential set attributed on the shared wire."""
Percent = Annotated[float, Field(ge=0, le=100), AfterValidator(abs)]
"""A share from 0 to 100; `abs` folds -0.0 into 0.0 so equal shares print, and hash, alike."""
Quantity = Annotated[int, Field(ge=0)]
PositiveAmount = Annotated[float, Field(gt=0)]
SlotReason = Literal[
    "grants-unavailable", "prepaid-organization-unknown", "prepaid-unavailable",
    "reset-applicability-unknown", "reset-details-unavailable", "reset-eligibility-unknown", "spend-unavailable",
]
Scope = Literal["account"] | Annotated[list[Name], Field(min_length=1)] | None
WindowId = Annotated[str, Field(pattern=r"^[^:\s]+(:[^:\s][^:]*)?$")]


def public_endpoint(url: HttpUrl) -> HttpUrl:
    """Publish only the endpoint's origin, so a credential in its path, query or user info never reaches output."""
    port = "" if url.port is None or url.port == {"http": 80, "https": 443}.get(url.scheme) else f":{url.port}"
    return HttpUrl(f"{url.scheme}://{url.host}{port}/")


class Binding(ContractModel):
    """Identify the transport and public endpoint that supplied this observation."""

    endpoint: Annotated[HttpUrl, AfterValidator(public_endpoint)]
    transport: Literal["direct", "cpa"]


class Account(ContractModel):
    """Preserve the Reader's account identity even when some fields are unknown."""

    auth_index: str | None
    name: str | None
    plan: str | None


class ObservedWindow(ContractModel):
    """Publish the measured shares and the vendor's reset and enforcement information."""

    state: Literal["observed"]
    enforced: bool | None
    remainingPercent: Percent
    resetsAt: Instant | None
    status: str | None
    usedPercent: Percent
    windowSeconds: Annotated[float, Field(gt=0)]

    @model_validator(mode="after")
    def complementary_shares(self) -> Self:
        """Keep the Reader and the pacing helper on the same capacity scale."""
        if not isclose(self.usedPercent + self.remainingPercent, 100):
            raise ValueError("usage percentages must total 100")
        return self


class ReportedPercent(ContractModel):
    """Preserve a vendor percentage outside the pacing scale without clamping it."""

    kind: Literal["percent"]
    used: Annotated[float, Field(lt=0)] | Annotated[float, Field(gt=100)]


class ReportedQuantity(ContractModel):
    """Preserve both raw meter readings rather than dividing by a tiny allowance."""

    kind: Literal["quantity"]
    limit: Annotated[int, Field(gt=0)] | PositiveAmount
    unit: Name
    used: int | float

    @model_validator(mode="after")
    def exceeds_limit(self) -> Self:
        if self.used <= self.limit:
            raise ValueError("reported quantity must exceed its limit")
        return self


ReportedUsage = Annotated[ReportedPercent | ReportedQuantity, Field(discriminator="kind")]


class InvalidWindow(ContractModel):
    """Keep a measured zero when the window duration or reset is invalid."""

    state: Literal["invalid"]
    reason: Literal["conflicting-meter", "invalid-duration", "invalid-reset", "invalid-utilization"]
    remainingPercent: Annotated[float, Field(ge=0, le=0)] | MISSING = MISSING
    reportedUsage: ReportedUsage | MISSING = MISSING

    @model_validator(mode="after")
    def usage_requires_invalid_utilization(self) -> Self:
        if self.reportedUsage is not MISSING and self.reason != "invalid-utilization":
            raise ValueError("reported usage requires invalid utilization")
        return self

    @model_validator(mode="after")
    def zero_requires_invalid_timing(self) -> Self:
        """A conflict or invalid utilization leaves remaining capacity unknown."""
        if self.remainingPercent is not MISSING and self.reason not in ("invalid-duration", "invalid-reset"):
            raise ValueError("only invalid timing can retain a measured zero")
        return self


class MissingWindow(ContractModel):
    """Name a window the vendor omitted so consumers can distinguish it from zero."""

    state: Literal["missing"]
    reason: Literal["meter-unreported"]


Window = Annotated[ObservedWindow | InvalidWindow | MissingWindow, Field(discriminator="state")]


class Observed(ContractModel):
    """Mark a successful inventory read, including one that returned no entries."""

    state: Literal["observed"]


class Unknown(ContractModel):
    """Give consumers a reason code when the Reader could not verify a slot."""

    state: Literal["unknown"]
    reason: SlotReason


class Unsupported(ContractModel):
    """Declare that this Reader does not supply a slot."""

    state: Literal["unsupported"]


SlotState = Annotated[Observed | Unknown | Unsupported, Field(discriminator="state")]


class SlotStates(ContractModel):
    """Require a separate declaration for every optional source of usage data."""

    accountedSpend: SlotState
    credits: SlotState
    grants: SlotState
    resetInventory: SlotState


class CreditLot(ContractModel):
    """Keep one wallet lot's value, expiry and reach separate from allowance."""

    kind: Literal["credit"]
    amount: Amount
    expiresAt: Instant | None
    funding: Name
    resetsAt: Instant | MISSING = MISSING
    scope: Scope
    unit: Name
    usable: bool | None


class Grant(ContractModel):
    """Keep the vendor's grant terms so consumers can decide where it applies."""

    kind: Literal["grant"]
    clears: list[str]
    effect: str | None
    eligible: bool | None
    expiresAt: Instant | None
    funding: Name
    givesBackWeekly: bool | None
    handle: Name
    remaining: Quantity
    requiresLimit: bool | None
    scope: Scope
    startsAt: Instant | None
    usable: bool | None
    weeklyResetsAt: Instant | None


class Sourced[T](ContractModel):
    """Say whether a reset term came from the vendor's reply, its documented terms or the consumer's declaration."""

    basis: Literal["declared", "documented", "reported"]
    value: T


class HeldResets(ContractModel):
    """Hold a lot's count, expiry, usability, and the sourced window and percent one reset restores, never inferred."""

    expiresAt: PreciseInstant | None
    quantity: Quantity
    restoredPercent: Sourced[Percent] | MISSING = MISSING
    target: Sourced[WindowId] | MISSING = MISSING
    usable: bool | None


class ResetLot(HeldResets):
    """Identify one lot of resets by the vendor's handle."""

    kind: Literal["reset"]
    handle: Name


class AnonymousResetLot(HeldResets):
    """Name a lot the vendor gives no handle by its facts, so a proposal can cite it without a fabricated handle."""

    kind: Literal["anonymous-reset"]

    @computed_field
    @property
    def id(self) -> str:
        """Hash the lot's JSON without its count, so identical lots share an ID in every run and order."""
        facts = self.model_dump(mode="json", exclude={"id", "quantity"})
        return "anonymous-reset:" + sha256(json.dumps(facts, sort_keys=True).encode()).hexdigest()[:16]

    @model_validator(mode="wrap")
    @classmethod
    def published_id_matches(cls, data: object, handler: ModelWrapValidatorHandler[Self]) -> Self:
        """Re-read a printed lot, but refuse an ID its facts do not produce."""
        if not isinstance(data, dict) or "id" not in data:
            return handler(data)
        fields = cast(dict[str, object], data).copy()
        claimed, lot = fields.pop("id"), handler(fields)
        if claimed != lot.id:
            raise ValueError("anonymous reset ID does not match its facts")
        return lot


class SpendInterval(ContractModel):
    """Report the actual query range, including an empty range at reset."""

    startsAt: Instant
    endsAt: Instant

    @model_validator(mode="after")
    def ordered(self) -> Self:
        if self.startsAt > self.endsAt:
            raise ValueError("spend interval ends before it starts")
        return self


class SpendLimit(ContractModel):
    """Publish a cap in its own currency, even when the Reader could not measure spend."""

    amount: Amount
    currency: Name
    resetsAt: Instant | MISSING = MISSING


class AccountedSpend(ContractModel):
    """Attribute an observed cost to its source and currency, and to the queried credentials when known."""

    cost: Amount
    currency: Name
    source: Name
    authIndices: AuthIndices | MISSING = MISSING
    interval: SpendInterval | MISSING = MISSING


class Envelope(ContractModel):
    """Publish allowance windows and optional inventory for one account at one instant."""

    schemaVersion: Annotated[int, Field(ge=1, le=1)]
    account: Account
    binding: Binding
    observedAt: Instant
    pool: Name
    windows: Annotated[
        dict[WindowId, Window],
        Field(min_length=1, json_schema_extra={"additionalProperties": False}),
    ]
    accountedSpend: AccountedSpend | None
    balances: list[CreditLot]
    bonuses: list[Annotated[AnonymousResetLot | Grant | ResetLot, Field(discriminator="kind")]]
    creditsUsable: bool | MISSING = MISSING
    slotStates: SlotStates
    spendLimit: SpendLimit | MISSING = MISSING

    @model_validator(mode="after")
    def matching_spend_currency(self) -> Self:
        """Consumers can compare a cap with measured spend only in the same currency."""
        spend, limit = self.accountedSpend, self.spendLimit
        if spend is not None and limit is not MISSING and spend.currency != limit.currency:
            raise ValueError("spend and limit currencies must match")
        return self

    @model_validator(mode="after")
    def entries_require_observed_slots(self) -> Self:
        """Prevent consumers from using inventory that its own source could not verify."""
        states = self.slotStates
        if self.balances and not isinstance(states.credits, Observed):
            raise ValueError("credit lots require observed credits")
        if (self.accountedSpend is not None) != isinstance(states.accountedSpend, Observed):
            raise ValueError("observed accounted spend requires a measurement and only this state permits one")
        for bonus in self.bonuses:
            state = states.grants if isinstance(bonus, Grant) else states.resetInventory
            if not isinstance(state, Observed):
                raise ValueError("bonus requires an observed inventory")
        return self

    @model_validator(mode="after")
    def anonymous_lots_listed_once(self) -> Self:
        """Each anonymous ID must name one lot, so a Reader counts identical lots in one quantity."""
        ids = [bonus.id for bonus in self.bonuses if isinstance(bonus, AnonymousResetLot)]
        if len(ids) != len(set(ids)):
            raise ValueError("identical anonymous lots must share one quantity")
        return self
