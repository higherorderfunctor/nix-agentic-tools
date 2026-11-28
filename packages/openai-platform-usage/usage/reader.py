"""The Platform CLI reads organization costs into spend and an optional grant estimate."""

from datetime import UTC, datetime, timedelta
from decimal import Decimal, DecimalException, Inexact, localcontext
import json
from typing import Annotated, Literal
from urllib.parse import urlencode

from credential_usage.envelope import (
    Account, AccountedSpend, Binding, Envelope, MissingWindow, Observed, ObservedWindow, SlotStates, SpendInterval, SpendLimit, Unsupported,
)
from credential_usage.transport import DirectHttp, FrozenModel, HttpRequest, RequestFailure
from pydantic import MISSING, Field, HttpUrl


COSTS_ENDPOINT = HttpUrl("https://api.openai.com/v1/organization/costs")


class Amount(FrozenModel):
    currency: Annotated[str, Field(pattern=r"^[a-z]{3}$")]
    value: Decimal | int


class CostResult(FrozenModel, extra="allow"):
    """Retain result attribution so equal amounts alone cannot identify a replay."""

    object: Literal["organization.costs.result"]
    amount: Amount


class CostBucket(FrozenModel):
    object: Literal["bucket"]
    start_time: int
    end_time: int
    results: list[CostResult]


class CostPage(FrozenModel):
    object: Literal["page"]
    data: list[CostBucket]
    has_more: bool
    next_page: str | None = None


def billing_start(observed_at: datetime, reset_day: int) -> datetime:
    """Return the UTC midnight that opened the current monthly billing window."""
    if observed_at.utcoffset() is None or not 1 <= reset_day <= 28:
        raise ValueError("need an aware observation time and reset day from 1 to 28")
    now = observed_at.astimezone(UTC)
    month = now if now.day >= reset_day else now.replace(day=1) - timedelta(days=1)
    return month.replace(day=reset_day, hour=0, minute=0, second=0, microsecond=0)


def organization_spend(http: DirectHttp, endpoint: HttpUrl, start: int, end: int, limit: float | None) -> AccountedSpend:
    """Return accounted spend for the exact UTC-second range [start, end).

    Attach the optional USD limit only to USD spend; reject a currency mismatch.
    """
    query = {"start_time": str(start), "end_time": str(end)}
    seen_cursors: set[str] = set()
    buckets_by_start: dict[int, CostBucket] = {}
    currency = None
    total = Decimal(0)
    while start < end:
        try:
            url = HttpUrl(f"{endpoint}?{urlencode(query)}")
        except ValueError:
            raise RequestFailure("invalid organization costs cursor") from None
        request = HttpRequest(method="GET", url=url)
        body = http.request(request).body
        try:
            page = CostPage.model_validate(json.loads(body, parse_float=Decimal))
        except (DecimalException, ValueError):
            raise RequestFailure("invalid organization costs page") from None
        for bucket in page.data:
            if not (start <= bucket.start_time < end and 0 < bucket.end_time - bucket.start_time <= 86400):
                raise RequestFailure("invalid organization costs bucket")
            if bucket.start_time in buckets_by_start:
                if bucket != buckets_by_start[bucket.start_time]:
                    raise RequestFailure("conflicting organization costs bucket")
                continue
            buckets_by_start[bucket.start_time] = bucket
            for result in bucket.results:
                if currency is not None and currency != result.amount.currency:
                    raise RequestFailure("organization costs have mixed currencies")
                currency = result.amount.currency
                try:
                    with localcontext() as ctx:
                        ctx.traps[Inexact] = True
                        total += result.amount.value
                except DecimalException:
                    raise RequestFailure("unrepresentable organization costs") from None
        cursor = page.next_page
        if not page.has_more and cursor is None:
            break
        if not page.has_more or not cursor or cursor in seen_cursors:
            raise RequestFailure("invalid organization costs cursor")
        seen_cursors.add(cursor)
        query["page"] = cursor
    cost = float(total)
    if total < 0 or Decimal(str(cost)) != total:
        raise RequestFailure("unrepresentable organization costs")
    denomination = (currency or "usd").upper()
    if limit is not None and denomination != "USD":
        raise RequestFailure("cannot compare non-USD costs to a USD limit")
    return AccountedSpend(
        cost=cost, currency=denomination, source="organization.costs",
        interval=SpendInterval(startsAt=datetime.fromtimestamp(start, UTC), endsAt=datetime.fromtimestamp(end, UTC)),
        limit=MISSING if limit is None else SpendLimit(amount=limit, currency="USD"),
    )


def monthly_window(start: datetime, spend: AccountedSpend) -> MissingWindow | ObservedWindow:
    """Estimate the unused share of a declared USD grant; costs alone give no allowance."""
    if spend.limit is MISSING:
        return MissingWindow(state="missing", reason="meter-unreported")
    limit = spend.limit.amount
    reset = (start.replace(day=1) + timedelta(days=31)).replace(day=start.day)
    used = min(spend.cost, limit) / limit * 100
    return ObservedWindow(state="observed", enforced=None, status="estimated", usedPercent=used,
                          remainingPercent=100 - used, resetsAt=reset, windowSeconds=(reset - start).total_seconds())


def read_costs(http: DirectHttp, endpoint: HttpUrl, observed_at: datetime, reset_day: int, pool: str, limit: float | None = None) -> Envelope:
    """Read all costs since the configured reset; compare with a grant only if the consumer declared one."""
    start = billing_start(observed_at, reset_day)
    spend = organization_spend(http, endpoint, int(start.timestamp()), int(observed_at.timestamp()), limit)
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1,
        pool=pool,
        observedAt=observed_at,
        account=Account(auth_index=None, name=None, plan=None),
        binding=Binding(transport="direct", endpoint=endpoint),
        accountedSpend=spend,
        windows={"monthly": monthly_window(start, spend)},
        balances=[],
        bonuses=[],
        slotStates=SlotStates(
            accountedSpend=Observed(state="observed"), credits=unsupported, grants=unsupported, resetInventory=unsupported,
        ),
    )
