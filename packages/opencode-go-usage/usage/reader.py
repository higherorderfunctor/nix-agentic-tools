"""Read OpenCode Go's three allowance meters through the CLI's bound transport."""

from calendar import monthrange
from collections.abc import Callable
from datetime import UTC, datetime
from decimal import Decimal
from math import floor
import re
from typing import Annotated, Self

from credential_usage.envelope import (
    Account, Binding, Envelope, Instant, InvalidWindow, ObservedWindow, ReportedPercent, SlotStates, Unsupported, Window,
)
from credential_usage.transport import FrozenModel, HttpRequest, Transport
from pydantic import BeforeValidator, Field, HttpUrl, ValidateAs, model_validator

VENDOR = HttpUrl("https://opencode.ai")
USAGE_URL = HttpUrl(f"{VENDOR}zen/go/v1/usage")
FIVE_HOURS = 5 * 3600
WEEK = 7 * 86400


def meter_name(seconds: float) -> str:
    """Give consumers the duration key, independent of the vendor's source label."""
    if seconds == FIVE_HOURS:
        return "5h"
    if seconds == WEEK:
        return "7d"
    if 28 * 86400 <= seconds <= 31 * 86400:
        return "monthly"
    return f"{int(seconds) if seconds.is_integer() else Decimal(str(seconds))}s"


def calendar_month_seconds(reset: datetime) -> float:
    """Measure back one UTC calendar month, clamping the reset day at month end."""
    previous_days = monthrange(reset.year, reset.month - 1)[1] if reset.month > 1 else 31
    return max(previous_days, reset.day) * 86400


def normalize_epoch_reset(value: object) -> object:
    """The vendor also reports Unix seconds; retain the baseline's whole-second reset."""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            return datetime.fromtimestamp(floor(value), UTC)
        except (OverflowError, OSError, ValueError):
            raise ValueError("reset outside UTC calendar") from None
    if isinstance(value, str) and not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})", value):
        raise ValueError("invalid reset timestamp")
    return value


class Meter(FrozenModel):
    """Validate one wire reading before publishing its used and remaining shares."""

    percent: Annotated[float, Field(allow_inf_nan=False)]
    resetsAt: Annotated[Instant, BeforeValidator(normalize_epoch_reset)] | None = None
    status: str
    windowSeconds: Annotated[float, Field(gt=0, allow_inf_nan=False)] | None = None

    @model_validator(mode="after")
    def active_meter_has_reset(self) -> Self:
        """An unstarted allowance may have no reset; consumed capacity needs one."""
        if self.resetsAt is None and self.percent != 0:
            raise ValueError("used meter needs a reset")
        return self

    def named_window(self, fallback_seconds: int | None) -> tuple[str, Window]:
        """Prefer the vendor's duration, deriving it only when the response omits it."""
        seconds = self.windowSeconds or fallback_seconds
        if seconds is None:
            if self.resetsAt is None:
                raise ValueError("monthly meter needs a duration or reset")
            seconds = calendar_month_seconds(self.resetsAt)
        name = meter_name(seconds)
        if not 0 <= self.percent <= 100:
            return name, InvalidWindow(
                state="invalid", reason="invalid-utilization", reportedUsage=ReportedPercent(kind="percent", used=self.percent),
            )
        return name, ObservedWindow(
            state="observed", enforced=None, remainingPercent=100 - self.percent,
            resetsAt=self.resetsAt.replace(microsecond=0) if self.resetsAt is not None else None,
            status=self.status, usedPercent=self.percent, windowSeconds=seconds,
        )


class Usage(FrozenModel):
    """Require all three vendor meters before attributing any allowance to the account."""

    monthly: Annotated[tuple[str, Window], ValidateAs(Meter, lambda m: m.named_window(None))]
    rolling: Annotated[tuple[str, Window], ValidateAs(Meter, lambda m: m.named_window(FIVE_HOURS))]
    weekly: Annotated[tuple[str, Window], ValidateAs(Meter, lambda m: m.named_window(WEEK))]

    def windows(self) -> dict[str, Window]:
        """Keep the last reading for a shared duration, in the baseline's meter order."""
        return dict((self.rolling, self.weekly, self.monthly))


class UsageResponse(FrozenModel):
    """Read the usage object from the GET response; unrelated vendor fields are ignored."""

    usage: Usage


def read_usage(transport: Transport, binding: Binding, account: Account, clock: Callable[[], datetime]) -> Envelope:
    """Fetch the bound account's allowances and stamp the envelope after projection."""
    headers = {"Accept": "application/json"}
    if binding.transport == "cpa":
        headers["Content-Type"] = "application/json"
    response = transport.request(HttpRequest(method="GET", url=USAGE_URL, headers=headers))
    windows = UsageResponse.model_validate_json(response.body).usage.windows()
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1, pool="opencode", account=account, binding=binding, observedAt=clock(), windows=windows,
        accountedSpend=None, balances=[], bonuses=[], slotStates=SlotStates(
            accountedSpend=unsupported, credits=unsupported, grants=unsupported, resetInventory=unsupported,
        ),
    )
