"""Project WHAM usage and app-server snapshots before the binding stamps its envelope."""

from collections import Counter
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from datetime import UTC, datetime
import re
from typing import Annotated, cast

from credential_usage.envelope import AnonymousResetLot, CreditLot, Instant, InvalidWindow, MissingWindow, Name, ObservedWindow, Percent, PreciseInstant, Quantity, Scope, SlotReason, Sourced, Window, WindowId, precise_instant
from credential_usage.transport import FrozenModel, HttpRequest, RequestFailure, Transport
from pydantic import MISSING, BeforeValidator, Field, HttpUrl, ValidationError, ValidatorFunctionWrapHandler, WrapValidator, model_validator


VENDOR = HttpUrl("https://chatgpt.com")
WEEK: WindowId = "7d"
WEEK_SECONDS = 604800


def whole_number(value: object) -> object:
    """Normalize whole JSON numbers before strict integer validation; leave other types alone."""
    return int(value) if isinstance(value, float) and value.is_integer() else value


def instant(value: object) -> tuple[datetime, str]:
    """WHAM also returns Unix seconds; ISO timestamps use the envelope's precise parser."""
    value = whole_number(value)
    if type(value) is int and 0 <= value <= 253402300799:
        return datetime.fromtimestamp(value, UTC), ""
    return precise_instant(value)


def window_instant(value: object) -> datetime:
    """Window reset times go directly to the microsecond envelope field."""
    return instant(value)[0]


def decimal_balance(value: object) -> object:
    """The vendor also sends decimal strings; all other inputs undergo strict number validation."""
    return float(value) if isinstance(value, str) and re.fullmatch(r"-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", value) else value


def optional_fact(value: object, handler: ValidatorFunctionWrapHandler) -> object:
    """Keep independently measurable facts when an optional wire value is unreadable."""
    try:
        return handler(value)
    except ValidationError:
        return None


Amount = Annotated[float, Field(ge=0, allow_inf_nan=False), BeforeValidator(decimal_balance)]
Duration = Annotated[int, Field(gt=0)]
Timestamp = Annotated[datetime, BeforeValidator(window_instant)]
type OptionalFact[T] = Annotated[T | None, WrapValidator(optional_fact)]


class MonthlyCredits(FrozenModel):
    """Account terms may name the wallet's reach and next monthly refill independently."""

    scope: Scope = None
    resetsAt: Instant | None = None
    usable: bool | None = None


class AccountTerms(FrozenModel):
    """Only the selected ChatGPT account can use these declared wallet and weekly reset terms."""

    accountId: Name
    monthlyCredits: MonthlyCredits | None = None
    weeklyResetPercent: Percent | None = None


class WhamWindow(FrozenModel):
    """WHAM reports window length in seconds."""

    limit_window_seconds: Duration
    used_percent: Percent
    reset_at: Timestamp | None = None


class AppWindow(FrozenModel):
    """The app-server reports window length in minutes."""

    windowDurationMins: Duration
    usedPercent: Percent
    resetsAt: Timestamp | None = None


class WhamCredits(FrozenModel):
    """Read the WHAM wallet separately from the rate limits."""

    has_credits: bool
    balance: OptionalFact[Amount] = None


class AppCredits(FrozenModel):
    """Read the wallet nested inside the app-server limits."""

    hasCredits: bool
    balance: OptionalFact[Amount] = None


class WhamLimits(FrozenModel):
    """Keep both WHAM meters, regardless of which covers the week."""

    primary_window: WhamWindow | None = None
    secondary_window: WhamWindow | None = None


class AppLimits(FrozenModel):
    """Read the meters and wallet from account/rateLimits/read."""

    primary: AppWindow | None = None
    secondary: AppWindow | None = None
    credits: OptionalFact[AppCredits] = None


class AppUsage(FrozenModel):
    """The app-server result contains allowance, not verified reset lot details."""

    rateLimits: AppLimits


class ResetDetail(FrozenModel):
    """Validate expiry even when a lot will not contribute to the applicable count."""

    expiry: Annotated[PreciseInstant, BeforeValidator(instant)] = Field(validation_alias="expires_at")
    status: OptionalFact[str] = None
    is_supported_by_plan: OptionalFact[bool] = None

    @model_validator(mode="before")
    @classmethod
    def select_expiry(cls, value: object) -> object:
        """Consult the fallback spelling only when the primary expiry has no value."""
        if isinstance(value, dict):
            row = cast(dict[str, object], value)
            if row.get("expires_at") is None:
                return row | {"expires_at": row.get("expiresAt")}
            return row
        return value


class ResetDetails(FrozenModel):
    """Only a complete credits array establishes inventory."""

    credits: list[ResetDetail]


class ResetSummary(FrozenModel):
    """Only the applicable count bounds eligible resets; available_count does not."""

    applicable_available_count: OptionalFact[Annotated[Quantity, BeforeValidator(whole_number)]] = None
    credits: OptionalFact[list[ResetDetail]] = None


class WhamUsage(FrozenModel):
    """An invalid optional summary must not discard a successful usage read."""

    rate_limit: WhamLimits
    credits: OptionalFact[WhamCredits] = None
    plan_type: str | None = None
    rate_limit_reset_credits: OptionalFact[ResetSummary] = None


def reset_lots(summary: ResetSummary | None, details: str | None, now: datetime, restored: float | None) -> list[AnonymousResetLot] | SlotReason:
    """Count eligible resets in expiry order; expiry alone says nothing about restoration."""
    if summary is not None and summary.applicable_available_count == 0:
        return []  # A measured zero needs no lot details.
    rows = summary.credits if summary else None
    if details is not None:
        try:
            rows = ResetDetails.model_validate_json(details).credits
        except ValidationError as error:
            # An array supersedes embedded inventory even when its lots are invalid.
            if any(len(issue["loc"]) > 1 for issue in error.errors(include_input=False)):
                return "reset-details-unavailable"
    if rows is None:
        return "reset-details-unavailable"
    if summary is None or (count := summary.applicable_available_count) is None:
        return "reset-applicability-unknown"
    if any(row.status is None or (row.status == "available" and row.is_supported_by_plan is None) for row in rows):
        return "reset-eligibility-unknown"
    eligible = sorted(row.expiry for row in rows if row.status == "available" and row.is_supported_by_plan and row.expiry > (now, ""))
    if len(eligible) < count:
        return "reset-eligibility-unknown"
    target = MISSING if restored is None else Sourced[WindowId](basis="declared", value=WEEK)
    share = MISSING if restored is None else Sourced[Percent](basis="declared", value=restored)
    return [AnonymousResetLot(kind="anonymous-reset", expiresAt=expiry, quantity=n, usable=True, target=target, restoredPercent=share)
            for expiry, n in Counter(eligible[:count]).items()]


def windows(meters: Iterable[tuple[int, float, datetime | None]]) -> dict[str, Window]:
    """Only an unambiguous week measures the subscription, never a shorter fallback."""
    weekly = [(used, reset) for seconds, used, reset in meters if seconds == WEEK_SECONDS]
    match weekly:
        case []:
            window = MissingWindow(state="missing", reason="meter-unreported")
        case [(used, None)] if used:
            window = InvalidWindow(state="invalid", reason="invalid-reset", remainingPercent=0) if used == 100 else InvalidWindow(state="invalid", reason="invalid-reset")
        case [(used, reset)]:
            window = ObservedWindow(state="observed", usedPercent=used, remainingPercent=100-used,
                                    resetsAt=reset, windowSeconds=WEEK_SECONDS, enforced=None, status=None)
        case _:
            window = InvalidWindow(state="invalid", reason="conflicting-meter")
    return {WEEK: window}


def balances(has_credits: bool, amount: float | None, monthly: MonthlyCredits | None = None) -> list[CreditLot] | None:
    """Preserve native credits even when the account's monthly terms are unknown."""
    if not has_credits:
        return []
    if amount is None:
        return None
    return [CreditLot(kind="credit", amount=amount, expiresAt=None, funding="monthly" if monthly else "unknown",
                    scope=monthly.scope if monthly else None, unit="credits", usable=monthly.usable if monthly else None,
                    resetsAt=monthly.resetsAt if monthly and monthly.resetsAt else MISSING)]


@dataclass(frozen=True)
class Measurement:
    """Carry the measured allowance and reset inventory to the envelope."""

    plan: str | None
    windows: dict[str, Window]
    balances: list[CreditLot] | None
    resets: list[AnonymousResetLot] | SlotReason


def project_wham(body: str, details: str | None, now: datetime, terms: AccountTerms | None = None) -> Measurement:
    """Project the two WHAM replies observed for one credential."""
    usage = WhamUsage.model_validate_json(body)
    limits, wallet = usage.rate_limit, usage.credits
    return Measurement(
        plan=usage.plan_type,
        windows=windows((w.limit_window_seconds, w.used_percent, w.reset_at)
                        for w in (limits.primary_window, limits.secondary_window) if w is not None),
        balances=balances(wallet.has_credits, wallet.balance, terms.monthlyCredits if terms else None) if wallet else None,
        resets=reset_lots(usage.rate_limit_reset_credits, details, now, terms.weeklyResetPercent if terms else None),
    )


def project_app(usage: AppUsage) -> Measurement:
    """Project the app-server result without turning its summary into reset inventory."""
    limits = usage.rateLimits
    wallet = limits.credits
    return Measurement(
        plan=None,
        windows=windows((w.windowDurationMins * 60, w.usedPercent, w.resetsAt)
                        for w in (limits.primary, limits.secondary) if w is not None),
        balances=balances(wallet.hasCredits, wallet.balance) if wallet else None,
        resets="reset-details-unavailable",
    )


def read_wham(transport: Transport, account_id: str | None, clock: Callable[[], datetime], terms: AccountTerms | None = None) -> Measurement:
    """Read allowance and optional reset details through the same credential-bound transport."""
    headers = {"Content-Type": "application/json", "User-Agent": "codex-tui"}
    if account_id:
        headers["Chatgpt-Account-Id"] = account_id

    def body(resource: str) -> str:
        """Send both WHAM GETs with the account headers selected by the caller."""
        url = HttpUrl(f"{VENDOR}backend-api/wham/{resource}")
        return transport.request(HttpRequest(method="GET", url=url, headers=headers)).body

    usage = body("usage")
    try:
        details = body("rate-limit-reset-credits")
    except RequestFailure:
        details = None
    return project_wham(usage, details, clock(), terms if terms and account_id == terms.accountId else None)
