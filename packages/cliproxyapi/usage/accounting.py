"""Read Manager+ spend for a Reader's selected credentials and interval; never publish model names.

`cli.read_budget` builds the query and publishes the returned `AccountedSpend`
inside one Envelope. The `proxy-accounted-usage` Reader and the delegate-routing
`usageScripts` reach it through `cli.main`, which owns the process boundary.
"""

from datetime import UTC, datetime, timedelta
from typing import Annotated, Literal

from pydantic import Field, ValidationError

from cliproxyapi.usage.transport import CpaInstance
from credential_usage.envelope import AccountedSpend, AuthIndices, Name, SpendInterval
from credential_usage.transport import FrozenModel, RequestFailure


CURRENCY = "USD"


class Collector(FrozenModel):
    """Manager+ nests the collector's current state inside the status reply."""

    collector: str


class ManagerStatus(FrozenModel):
    """Ignore unrelated service diagnostics when checking collection."""

    collector: Collector


class CredentialFilter(FrozenModel):
    """Attribute both successful and failed calls to a nonempty selection."""

    auth_indices: AuthIndices
    include_failed: Literal[True] = True


class CompactTotals(FrozenModel):
    """Request the summary cost and the model rows needed to trust it."""

    summary: Literal[True] = True
    summary_profile: Literal["compact"] = "compact"
    model_stats: Literal[True] = True


class AccountingQuery(FrozenModel):
    """Select Manager+ analytics for one credential set and epoch-millisecond interval."""

    from_ms: Annotated[int, Field(ge=0)]
    to_ms: Annotated[int, Field(ge=0)]
    time_zone: Name
    filters: CredentialFilter
    include: CompactTotals = CompactTotals()


Amount = Annotated[float, Field(ge=0, allow_inf_nan=False)]


class Summary(FrozenModel):
    """The compact summary supplies the estimate and tells us when model rows are required."""

    total_calls: Amount
    total_cost: Amount


class ModelStat(FrozenModel):
    """Validate each display-model total before using it as evidence of missing prices."""

    model: str
    calls: Amount
    total_tokens: Amount
    cost: Amount


class Coverage(FrozenModel):
    """A present warning must rule out deleted events and degraded credential totals."""

    raw_deleted_event_count: Amount | None = None
    fidelity_limitations: tuple[str, ...] | None = None

    def supports_estimate(self) -> bool:
        """Ignore fidelity flags for metrics the compact accounting query does not use."""
        return (
            self.raw_deleted_event_count == 0
            and self.fidelity_limitations is not None
            and not {"core_metrics_require_raw_events", "extended_summary_metrics_require_raw_events"}.intersection(self.fidelity_limitations)
        )


class UnpricedModels(RequestFailure):
    """Let the caller report how many model totals lack a price, without naming them."""

    def __init__(self, count: int):
        self.count = count
        super().__init__(f"{count} models have no price in CPA Manager")


class Analytics(FrozenModel):
    """Validate the whole analytics response before classifying its price coverage."""

    summary: Summary
    model_stats: tuple[ModelStat, ...] | None = None
    coverage: Coverage | None = None

    def estimated_cost(self) -> float:
        """Return the observed cost, or refuse it if rows or credential-level coverage are missing."""
        rows = self.model_stats or ()
        if self.summary.total_calls and not rows:
            raise RequestFailure("invalid analytics response")
        unpriced = sum(row.total_tokens > 0 and row.cost == 0 for row in rows)
        if unpriced:
            raise UnpricedModels(unpriced)
        # Manager+ omits coverage when there is no deletion warning. Explicit null has no such meaning.
        if "coverage" in self.model_fields_set and not (self.coverage and self.coverage.supports_estimate()):
            raise RequestFailure("cost coverage incomplete")
        return self.summary.total_cost


class RunningCollector:
    """Verify collection before a Reader discovers credentials or accepts a USD estimate."""

    def __init__(self, instance: CpaInstance):
        try:
            status = ManagerStatus.model_validate_json(instance.call("status").body)
        except ValidationError:
            raise RequestFailure("invalid status response") from None
        if status.collector.collector != "running":
            raise RequestFailure("collector is not running")
        self.instance = instance


def read_accounted_spend(collector: RunningCollector, query: AccountingQuery) -> AccountedSpend:
    """Return the selected credentials' USD estimate, skipping the empty interval at reset."""
    if query.from_ms > query.to_ms:
        raise RequestFailure("invalid accounting interval")
    cost = 0.0
    if query.from_ms < query.to_ms:
        reply = collector.instance.call("v0/management/monitoring/analytics", query.model_dump_json())
        try:
            cost = Analytics.model_validate_json(reply.body).estimated_cost()
        except ValidationError:
            raise RequestFailure("invalid analytics response") from None
    epoch = datetime(1970, 1, 1, tzinfo=UTC)
    return AccountedSpend(
        authIndices=query.filters.auth_indices,
        cost=cost,
        currency=CURRENCY,
        interval=SpendInterval(
            startsAt=epoch + timedelta(milliseconds=query.from_ms),
            endsAt=epoch + timedelta(milliseconds=query.to_ms),
        ),
        source="cpa-manager-plus",
    )
