"""Read z.ai's quota endpoint through the CLI's bound transport and return one usage envelope."""

from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Literal, Self

from pydantic import HttpUrl, JsonValue, PositiveInt, field_validator, model_validator

from credential_usage.envelope import Account, Binding, Envelope, InvalidWindow, Name, ObservedWindow, Percent, SlotStates, Unsupported, Window
from credential_usage.transport import FrozenModel, HttpRequest, Transport


SECONDS_PER_UNIT: dict[float, int] = {3: 3600, 6: 604800}
QUOTA_ROLE_SECONDS: dict[int, str] = {18000: "5h", 604800: "7d"}


class QuotaLimit(FrozenModel):
    """A measured hour or week limit supplies the duration, utilization and optional reset."""

    unit: float
    number: PositiveInt
    percentage: Percent
    nextResetTime: int | None = None

    @model_validator(mode="after")
    def require_started_reset(self) -> Self:
        """Reject a started allowance without its reset before projecting the plan."""
        if self.nextResetTime is None and self.percentage != 0:
            raise ValueError("started z.ai limit has no reset")
        return self

    def window(self) -> ObservedWindow:
        """Translate the vendor's unit count and millisecond clock to envelope units."""
        reset = None
        if self.nextResetTime is not None:
            try:
                reset = datetime(1970, 1, 1, tzinfo=UTC) + timedelta(seconds=self.nextResetTime // 1000)
            except OverflowError:
                raise ValueError("invalid z.ai reset time") from None
        return ObservedWindow(
            state="observed", enforced=None, remainingPercent=100 - self.percentage,
            resetsAt=reset, status=None, usedPercent=self.percentage,
            windowSeconds=self.number * SECONDS_PER_UNIT[self.unit],
        )


def window_name(seconds: int) -> str:
    """Name a quota by the role its measured length establishes: five hours, a week, or the 28-to-31-day monthly range; label other durations by their exact length."""
    if seconds in QUOTA_ROLE_SECONDS:
        return QUOTA_ROLE_SECONDS[seconds]
    if 2419200 <= seconds <= 2678400:
        return "monthly"
    return f"{seconds}s"


class PlanQuota(FrozenModel):
    """The successful response supplies a plan name and a mixed list of vendor limits."""

    level: Name
    limits: list[QuotaLimit]

    @field_validator("limits", mode="before")
    @classmethod
    def supported_limits(cls, limits: JsonValue) -> JsonValue:
        """Select measured units before checking their quota fields; other rows have no quota contract."""
        if not isinstance(limits, list):
            return limits
        supported: list[JsonValue] = [row for row in limits if isinstance(row, dict)
                and isinstance(unit := row.get("unit"), (int, float)) and unit in SECONDS_PER_UNIT]
        if not supported:
            raise ValueError("no supported z.ai limits")
        return supported

    def windows(self) -> dict[str, Window]:
        """Return measured quotas keyed by window name; a second quota resolving to the same name is a reported conflict, not the survivor."""
        windows: dict[str, Window] = {}
        for limit in self.limits:
            window = limit.window()
            name = window_name(int(window.windowSeconds))
            # Two quotas cannot share one window name, so neither reading is the meter; say so rather than pick one.
            windows[name] = InvalidWindow(state="invalid", reason="conflicting-meter") if name in windows else window
        return windows


class QuotaResponse(FrozenModel):
    """Require vendor success as well as HTTP success before using the plan's limits."""

    code: Literal[200]
    data: PlanQuota


def read_usage(
    transport: Transport, binding: Binding, account: Account, api_base: HttpUrl, clock: Callable[[], datetime],
) -> Envelope:
    """Request quota on the bound transport and stamp the completed plan observation for the CLI."""
    headers = {"Accept-Language": "en-US,en"}
    if binding.transport == "cpa":
        headers["Content-Type"] = "application/json"
    url = HttpUrl(str(api_base).rstrip("/") + "/api/monitor/usage/quota/limit")
    response = transport.request(HttpRequest(method="GET", url=url, headers=headers))
    quota = QuotaResponse.model_validate_json(response.body).data
    windows = quota.windows()
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1, account=account.model_copy(update={"plan": quota.level}), binding=binding,
        observedAt=clock(), pool="zhipuai", windows=windows, accountedSpend=None, balances=[], bonuses=[],
        slotStates=SlotStates(accountedSpend=unsupported, credits=unsupported, grants=unsupported, resetInventory=unsupported),
    )
