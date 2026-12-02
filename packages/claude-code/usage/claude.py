"""Read usage, profile and prepaid replies on the CLI's bound transport for one usage envelope.

The weekly subscription meter and the named Fable weekly window are the only allowance windows published.
"""

from collections.abc import Callable
from datetime import UTC, datetime
from math import floor, isfinite
from string import ascii_lowercase, ascii_uppercase
from typing import Annotated, Literal, NamedTuple, Self

from pydantic import MISSING, AliasPath, BeforeValidator, Field, HttpUrl, JsonValue, ValidationError, ValidatorFunctionWrapHandler, WrapValidator, model_validator

from credential_usage.envelope import (
    Account, AccountedSpend, Binding, CreditLot, Envelope, Grant, Instant, InvalidWindow, MissingWindow, Name, Observed, ObservedWindow,
    Percent, Quantity, Scope, SlotState, SlotStates, SpendLimit, Unknown, Unsupported, Window,
)
from credential_usage.transport import FrozenModel, HttpRequest, RequestFailure, Transport


VENDOR = HttpUrl("https://api.anthropic.com")
PROFILE_URL = HttpUrl("https://api.anthropic.com/api/oauth/profile")
USAGE_URL = HttpUrl("https://api.anthropic.com/api/oauth/usage?cedar_ember=1")
ASCII_LOWER = str.maketrans(ascii_uppercase, ascii_lowercase)
FIVE_HOUR_SECONDS = 5 * 3600
WEEK_SECONDS = 604800


def invalid_as(fallback: object) -> WrapValidator:
    """Keep a malformed field local to its meter so sibling windows can still be observed."""
    def validate(value: object, handler: ValidatorFunctionWrapHandler) -> object:
        try:
            return handler(value)
        except ValueError:
            return fallback
    return WrapValidator(validate)


ReportedSwitch = Annotated[bool | None, invalid_as(None)]
Used = Annotated[Percent | None, invalid_as(None)]
Reset = Annotated[Instant | None | Literal["invalid"], invalid_as("invalid")]


class VendorResponse(FrozenModel, extra="ignore"):
    """Read known fields strictly as the usage API adds new fields."""


class Meter(VendorResponse):
    """Read each vendor meter independently and preserve only proven remaining capacity."""

    utilization: Used = None
    resets_at: Reset = None

    def window(self, seconds: int, status: str | None) -> Window:
        """Project this meter's share and reset together under its own window id."""
        used, reset = self.utilization, self.resets_at
        if used is None:
            return InvalidWindow(state="invalid", reason="invalid-utilization")
        if reset == "invalid" or (reset is None and used != 0):
            if used == 100:
                return InvalidWindow(state="invalid", reason="invalid-reset", remainingPercent=0)
            return InvalidWindow(state="invalid", reason="invalid-reset")
        return ObservedWindow(
            state="observed", enforced=None, remainingPercent=100 - used, resetsAt=reset,
            status=status, usedPercent=used, windowSeconds=seconds,
        )


ReportedMeter = Annotated[Meter | None, invalid_as(Meter())]


class Limit(Meter):
    """Read the weekly status and the separately metered model from Claude's limits array."""

    kind: Annotated[str | None, invalid_as(None)] = None
    utilization: Used = Field(default=None, alias="percent")
    display_name: Annotated[str | None, Field(pattern=r"^[^:\s][^:]*$"), invalid_as(None)] = Field(
        default=None, validation_alias=AliasPath("scope", "model", "display_name")
    )
    is_active: ReportedSwitch = None
    severity: Annotated[str | None, invalid_as(None)] = None


def limit_object_or_empty(value: JsonValue) -> JsonValue:
    """A non-object supplies no kind, name or weekly status."""
    return value if isinstance(value, dict) else {}


def integral_float_as_int(value: JsonValue) -> JsonValue:
    """JSON numbers such as 2.0 still report a whole reset count."""
    return int(value) if isinstance(value, float) and value.is_integer() else value


def expiry_from_epoch_seconds(value: JsonValue) -> JsonValue | datetime:
    """Claude also reports lot and grant expiries as epoch seconds, floored to whole seconds."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return value
    try:
        return datetime.fromtimestamp(floor(value), UTC)
    except (OverflowError, OSError, ValueError):
        raise ValueError("expiry outside the UTC calendar") from None


VendorExpiry = Annotated[Instant, BeforeValidator(expiry_from_epoch_seconds)]


class VendorGrant(VendorResponse):
    """Read one grant's terms from the primary response for the public inventory."""

    id: Name
    clears: list[str]
    resets_left: Annotated[Quantity, BeforeValidator(integral_float_as_int)]
    effect: str | None = None
    ends_at: VendorExpiry | None = None
    gives_back_weekly: bool | None = None
    paused: bool | None = None
    scope: Scope = None
    starts_at: Instant | None = None
    usable_now: bool | None = None
    use_requires_limit: bool | None = None

    def public_grant(self, eligible: bool | None, weekly_reset: datetime | None) -> Grant:
        """Combine account eligibility with the grant's own usability flags."""
        usable = None
        if eligible is False or self.paused is True or self.usable_now is False:
            usable = False
        elif eligible is True and self.paused is False and self.usable_now is True:
            usable = True
        return Grant(
            kind="grant", clears=self.clears, effect=self.effect, eligible=eligible,
            expiresAt=self.ends_at, funding="promotional", givesBackWeekly=self.gives_back_weekly,
            handle=self.id, remaining=self.resets_left, requiresLimit=self.use_requires_limit,
            scope=self.scope, startsAt=self.starts_at, usable=usable, weeklyResetsAt=weekly_reset,
        )


class GrantInventory(VendorResponse):
    """Read eligibility and the shared weekly reset alongside every grant on this account."""

    eligible: bool | None = None
    grants: list[VendorGrant]
    weekly_resets_at: Instant | None = None


class ExtraUsage(VendorResponse):
    """Read the account switches that can prevent spending prepaid credit."""

    is_enabled: ReportedSwitch = None
    spend_limit_reached: ReportedSwitch = None
    user_disabled: ReportedSwitch = None


class Money(VendorResponse):
    """Read vendor money with its own scale, refusing an amount that overflows or rounds a positive cost to zero."""

    amount_minor: Quantity
    currency: Name
    exponent: Quantity

    @property
    def amount(self) -> float:
        """Convert the vendor's minor units into the envelope's currency units."""
        return float(f"{self.amount_minor}e-{self.exponent}")

    @model_validator(mode="after")
    def representable(self) -> Self:
        """A cost the float cannot hold would publish as infinity or as a false zero."""
        if not isfinite(self.amount) or (self.amount_minor > 0 and self.amount == 0):
            raise ValueError("money amount outside the representable range")
        return self


Reported = Annotated[Money | None | Literal["invalid"], invalid_as("invalid")]


class Spend(VendorResponse):
    """Read the extra-usage meter's monthly cost and cap in their reported currencies."""

    limit: Annotated[Money | None, invalid_as(None)] = None
    used: Reported = None

    def project(self) -> tuple[AccountedSpend | None, SpendLimit | MISSING, SlotState]:
        """Publish the cap, zero included, and measured cost; spend is unknown when malformed or in another currency than the cap."""
        cap = MISSING if self.limit is None else SpendLimit(amount=self.limit.amount, currency=self.limit.currency)
        if self.used is None:
            return None, cap, Unsupported(state="unsupported")
        if self.used == "invalid" or (self.limit is not None and self.limit.currency != self.used.currency):
            return None, cap, Unknown(state="unknown", reason="spend-unavailable")
        spend = AccountedSpend(cost=self.used.amount, currency=self.used.currency, source="claude-extra-usage")
        return spend, cap, Observed(state="observed")


class Usage(VendorResponse):
    """Parse the primary reply once, keeping null optional meters distinct from malformed ones."""

    cedar_ember: Annotated[GrantInventory | None, invalid_as(None)] = None
    extra_usage: Annotated[ExtraUsage | None, invalid_as(None)] = None
    spend: Annotated[Spend | None, invalid_as(None)] = None
    five_hour: ReportedMeter = None
    seven_day: ReportedMeter = None
    limits: Annotated[list[Annotated[Limit, BeforeValidator(limit_object_or_empty)]] | None, invalid_as(None)] = []

    def credit_usable(self) -> bool | None:
        """An explicit block prevents spending; every switch must agree before promising credit."""
        extra = self.extra_usage
        if extra is None:
            return None
        if extra.is_enabled is False or extra.user_disabled is True or extra.spend_limit_reached is True:
            return False
        if extra.is_enabled is True and extra.user_disabled is False and extra.spend_limit_reached is False:
            return True
        return None

    def meter_readings(self) -> dict[str, Window]:
        """Project the weekly meters published in the envelope."""
        limits = self.limits or []
        weekly_status = next((limit.severity for limit in limits if limit.kind == "weekly_all"), None)
        rows: dict[str, Window] = {
            "7d": self.seven_day.window(WEEK_SECONDS, weekly_status)
            if self.seven_day else MissingWindow(state="missing", reason="meter-unreported"),
        }
        fables = [
            limit for limit in limits
            if limit.kind == "weekly_scoped" and limit.display_name and limit.display_name.translate(ASCII_LOWER) == "fable"
        ]
        if len(fables) > 1:
            rows["7d:fable"] = InvalidWindow(state="invalid", reason="conflicting-meter")
        elif fables:
            active = fables[0].is_active
            rows["7d:fable"] = fables[0].window(WEEK_SECONDS, None if active is None else "active" if active else "inactive")
        return rows


class AccountFacts(NamedTuple):
    """Carry the primary reply's independent non-meter facts into the envelope; absent values do not identify a usage reply."""

    spend: AccountedSpend | None
    cap: SpendLimit | MISSING
    credits_usable: bool | None
    inventory: GrantInventory | None


def recognizes_usage(windows: dict[str, Window], five_hour: Meter | None, facts: AccountFacts) -> bool:
    """A measured share (including the unpublished five-hour meter) or any validated account fact identifies usage."""
    if any(value is not None and value is not MISSING for value in facts):
        return True
    readings = list(windows.values())
    if five_hour is not None:
        readings.append(five_hour.window(FIVE_HOUR_SECONDS, None))
    return any(not isinstance(window, MissingWindow) and window.remainingPercent is not MISSING for window in readings)


class Profile(VendorResponse):
    """Only the organization on the bound profile can select the prepaid endpoint."""

    organization_id: Annotated[str, Field(pattern=r"^[A-Za-z0-9-]+$")] = Field(
        validation_alias=AliasPath("organization", "uuid")
    )


class Tranche(VendorResponse):
    """Read the amount and expiry from one USD lot before converting cents to dollars."""

    currency: Literal["USD"]
    expires_at: VendorExpiry | None = None
    remaining_amount_minor_units: Annotated[float, Field(ge=0, allow_inf_nan=False)]

    def credit_lot(self, funding: Literal["promotional", "purchased"], usable: bool | None) -> CreditLot:
        """Keep each funding source and expiry attached to its own balance."""
        return CreditLot(
            kind="credit", amount=self.remaining_amount_minor_units / 100, expiresAt=self.expires_at,
            funding=funding, scope=None, unit=self.currency, usable=usable,
        )


class Prepaid(VendorResponse):
    """Require both tranche arrays so a partial wallet cannot look like a complete balance."""

    promo_tranches: list[Tranche]
    tranches: list[Tranche]


def read_credits(get_body: Callable[[HttpUrl], str], usable: bool | None) -> tuple[list[CreditLot], Observed | Unknown]:
    """Fetch the bound account's wallet and distinguish an unknown organization from a failed balance."""
    try:
        profile = Profile.model_validate_json(get_body(PROFILE_URL))
    except (RequestFailure, ValidationError):
        return [], Unknown(state="unknown", reason="prepaid-organization-unknown")
    try:
        url = HttpUrl(f"https://api.anthropic.com/api/oauth/organizations/{profile.organization_id}/prepaid/credits")
        prepaid = Prepaid.model_validate_json(get_body(url))
    except (RequestFailure, ValidationError):
        return [], Unknown(state="unknown", reason="prepaid-unavailable")
    return [
        *(lot.credit_lot("promotional", usable) for lot in prepaid.promo_tranches),
        *(lot.credit_lot("purchased", usable) for lot in prepaid.tranches),
    ], Observed(state="observed")


def read_usage(
    transport: Transport, binding: Binding, account: Account, agent: str, clock: Callable[[], datetime],
) -> Envelope:
    """Require a measured share or validated account fact before fetching optional inventories."""
    headers = {"anthropic-beta": "oauth-2025-04-20", "User-Agent": agent}
    if binding.transport == "cpa":
        headers["Content-Type"] = "application/json"

    def get_body(url: HttpUrl) -> str:
        """Keep each GET on the same credential and send the same vendor headers."""
        return transport.request(HttpRequest(method="GET", url=url, headers=headers)).body

    try:
        body = get_body(USAGE_URL)
    except RequestFailure:
        raise RequestFailure("claude usage request failed") from None
    usage = Usage.model_validate_json(body)
    windows = usage.meter_readings()
    spend, cap, spend_state = (usage.spend or Spend()).project()
    facts = AccountFacts(spend, cap, usage.credit_usable(), usage.cedar_ember)
    if not recognizes_usage(windows, usage.five_hour, facts):
        raise RequestFailure("invalid claude usage response")
    balances, credits = read_credits(get_body, facts.credits_usable)
    inventory = facts.inventory
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1, account=account, binding=binding, observedAt=clock(), pool="claude",
        windows=windows, accountedSpend=facts.spend, balances=balances, spendLimit=facts.cap,
        creditsUsable=MISSING if facts.credits_usable is None else facts.credits_usable,
        bonuses=[
            grant.public_grant(inventory.eligible, inventory.weekly_resets_at)
            for grant in inventory.grants
        ] if inventory else [],
        slotStates=SlotStates(
            accountedSpend=spend_state, credits=credits, resetInventory=unsupported,
            grants=Observed(state="observed") if inventory else Unknown(state="unknown", reason="grants-unavailable"),
        ),
    )
