"""Project WHAM usage and app-server snapshots before the binding stamps its envelope."""

from collections.abc import Callable, Iterable
from dataclasses import dataclass
from datetime import UTC, datetime
import re
from typing import Annotated, Literal, cast

from credential_usage.envelope import CreditLot, InvalidWindow, ObservedWindow, Percent, Quantity, Window
from credential_usage.transport import FrozenModel, HttpRequest, RequestFailure, Transport
from pydantic import BeforeValidator, Field, HttpUrl, ValidationError, ValidatorFunctionWrapHandler, WrapValidator, model_validator


VENDOR = HttpUrl("https://chatgpt.com")


def whole_number(value: object) -> object:
    """Normalize whole JSON numbers before strict integer validation; leave other types alone."""
    return int(value) if isinstance(value, float) and value.is_integer() else value


type PreciseInstant = tuple[datetime, str]


def instant(value: object) -> PreciseInstant:
    """Keep UTC microseconds and the remaining fractional digits as an ordered key."""
    value = whole_number(value)
    if type(value) is int and 0 <= value <= 253402300799:
        return datetime.fromtimestamp(value, UTC), ""
    if isinstance(value, str) and (match := re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.(\d+))?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)", value)):
        try:
            return datetime.fromisoformat(value).astimezone(UTC), (match[1] or "")[6:].rstrip("0")
        except OverflowError:
            pass
    raise ValueError("invalid Codex timestamp")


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


UnknownInventory = Literal["codex-reset-applicability-unknown", "codex-reset-details-unavailable", "codex-reset-eligibility-unknown"]


def selected_expiries(summary: ResetSummary | None, details: str | None, now: datetime) -> list[datetime] | UnknownInventory:
    """Select one expiry per applicable reset, or explain why inventory cannot be verified."""
    rows = summary.credits if summary else None
    if details is not None:
        try:
            rows = ResetDetails.model_validate_json(details).credits
        except ValidationError as error:
            # An array supersedes embedded inventory even when its lots are invalid.
            if any(len(issue["loc"]) > 1 for issue in error.errors(include_input=False)):
                return "codex-reset-details-unavailable"
    if rows is None:
        return "codex-reset-details-unavailable"
    if summary is None or (count := summary.applicable_available_count) is None:
        return "codex-reset-applicability-unknown"
    if count == 0:
        return []
    if any(row.status is None or (row.status == "available" and row.is_supported_by_plan is None) for row in rows):
        return "codex-reset-eligibility-unknown"
    eligible = sorted(row.expiry for row in rows if row.status == "available" and row.is_supported_by_plan and row.expiry > (now, ""))
    return [expiry for expiry, _ in eligible[:count]] if len(eligible) >= count else "codex-reset-eligibility-unknown"


def windows(meters: Iterable[tuple[int, float, datetime | None]]) -> dict[str, Window]:
    """Name meters by actual duration; two observations under one name are ambiguous."""
    result: dict[str, Window] = {}
    for seconds, used, reset in meters:
        name = {18000: "5h", 604800: "7d"}.get(seconds, "monthly" if 2419200 <= seconds <= 2678400 else f"{seconds}s")
        if name in result:
            result[name] = InvalidWindow(state="invalid", reason="conflicting-meter")
        elif reset is None and used:
            result[name] = InvalidWindow(state="invalid", reason="invalid-reset", remainingPercent=0) if used == 100 else InvalidWindow(state="invalid", reason="invalid-reset")
        else:
            result[name] = ObservedWindow(state="observed", usedPercent=used, remainingPercent=100-used,
                                          resetsAt=reset, windowSeconds=seconds, enforced=None, status=None)
    if not result:
        raise ValueError("missing Codex windows")
    return result


def balances(has_credits: bool, amount: float | None) -> list[CreditLot] | None:
    """Publish the measured wallet amount without inferring funding or scope."""
    if not has_credits:
        return []
    if amount is None:
        return None
    return [CreditLot(kind="credit", amount=amount, expiresAt=None, funding="unknown", scope=None, unit="credits", usable=None)]


@dataclass(frozen=True)
class Measurement:
    """Keep anonymous reset expiries separate until the envelope can represent them."""

    plan: str | None
    windows: dict[str, Window]
    balances: list[CreditLot] | None
    resets: list[datetime] | UnknownInventory


def project_wham(body: str, details: str | None, now: datetime) -> Measurement:
    """Project the two WHAM replies observed for one credential."""
    usage = WhamUsage.model_validate_json(body)
    limits, wallet = usage.rate_limit, usage.credits
    return Measurement(
        plan=usage.plan_type,
        windows=windows((w.limit_window_seconds, w.used_percent, w.reset_at)
                        for w in (limits.primary_window, limits.secondary_window) if w is not None),
        balances=balances(wallet.has_credits, wallet.balance) if wallet else None,
        resets=selected_expiries(usage.rate_limit_reset_credits, details, now),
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
        resets="codex-reset-details-unavailable",
    )


def read_wham(transport: Transport, account_id: str | None, clock: Callable[[], datetime]) -> Measurement:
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
    return project_wham(usage, details, clock())
