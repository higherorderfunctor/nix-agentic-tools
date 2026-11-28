"""Read today's Workers AI neurons through a bound transport and publish one daily window."""

from datetime import UTC, date as Day, datetime, time, timedelta
from typing import Annotated

from credential_usage.envelope import (
    Account, Binding, Envelope, Instant, InvalidWindow, ObservedWindow, ReportedQuantity, SlotStates, Unsupported,
)
from credential_usage.transport import FrozenModel, HttpRequest, RequestFailure, Transport
from pydantic import AliasPath, Field, HttpUrl, ValidationError

API_BASE = HttpUrl("https://api.cloudflare.com/client/v4")
QUERY = (
    "query WorkersAINeurons($account:String!,$date:Date!){viewer{"
    "accounts(filter:{accountTag:$account}){accountTag "
    "aiInferenceAdaptiveGroups(limit:1,filter:{date_geq:$date,date_leq:$date})"
    "{sum{totalNeurons} count}}}}"
)


class DailyAllowance(FrozenModel):
    """Bind the deployment's daily entitlement to one Cloudflare account ID."""

    account_id: Annotated[str, Field(pattern=r"^[0-9a-fA-F]{32}$")]
    daily_limit: Annotated[float, Field(gt=0, allow_inf_nan=False)]


class Variables(FrozenModel):
    """Select the account and UTC date for the query's single aggregate."""

    account: str
    date: Day


class NeuronQuery(FrozenModel):
    """Serialize GraphQL variables as data rather than interpolating them into the query."""

    query: str = QUERY
    variables: Variables


class NeuronGroup(FrozenModel):
    """A populated group must report an actual aggregate, not a missing or negative count."""

    total: Annotated[float, Field(ge=0, allow_inf_nan=False, validation_alias=AliasPath("sum", "totalNeurons"))]


class AccountUsage(FrozenModel):
    """Keep the returned account identity beside its zero or one daily groups."""

    accountTag: str
    aiInferenceAdaptiveGroups: Annotated[list[NeuronGroup], Field(max_length=1)]


class Analytics(FrozenModel):
    """Require one account's data and reject even partial results with GraphQL errors."""

    errors: Annotated[list[object], Field(max_length=0)] | None = None
    accounts: Annotated[list[AccountUsage], Field(min_length=1, max_length=1, validation_alias=AliasPath("data", "viewer", "accounts"))]


def analytics_request(account_id: str, day: Day) -> HttpRequest:
    """Build the daily aggregate POST; only the transport supplies authorization."""
    payload = NeuronQuery(variables=Variables(account=account_id, date=day))
    return HttpRequest(
        method="POST", url=HttpUrl(f"{API_BASE}/graphql"),
        headers={"Content-Type": "application/json"}, body=payload.model_dump_json(),
    )


def daily_window(body: str, allowance: DailyAllowance, day: Day) -> ObservedWindow | InvalidWindow:
    """Attribute the aggregate before interpreting an empty group list as zero usage."""
    try:
        account = Analytics.model_validate_json(body).accounts[0]
    except ValidationError:
        raise RequestFailure("invalid vendor usage response") from None
    if account.accountTag != allowance.account_id:
        raise RequestFailure("invalid vendor usage response")
    groups = account.aiInferenceAdaptiveGroups
    neurons = groups[0].total if groups else 0
    if neurons > allowance.daily_limit:
        return InvalidWindow(
            state="invalid", reason="invalid-utilization",
            reportedUsage=ReportedQuantity(kind="quantity", used=neurons, limit=allowance.daily_limit, unit="neurons"),
        )
    used = neurons / allowance.daily_limit * 100
    return ObservedWindow(
        state="observed", usedPercent=used, remainingPercent=100 - used,
        resetsAt=datetime.combine(day + timedelta(days=1), time.min, UTC),
        windowSeconds=86400, enforced=None, status=None,
    )


def read_usage(
    transport: Transport, binding: Binding, auth_index: str, allowance: DailyAllowance, observed_at: Instant,
) -> Envelope:
    """Use the same UTC date for the request and reset, then publish the bound account's window."""
    day = observed_at.astimezone(UTC).date()
    response = transport.request(analytics_request(allowance.account_id, day))
    window = daily_window(response.body, allowance, day)
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1, pool="cloudflare", account=Account(auth_index=auth_index, name=auth_index, plan=None),
        binding=binding, observedAt=observed_at, windows={"daily": window}, balances=[], bonuses=[], accountedSpend=None,
        slotStates=SlotStates(accountedSpend=unsupported, grants=unsupported, credits=unsupported, resetInventory=unsupported),
    )
