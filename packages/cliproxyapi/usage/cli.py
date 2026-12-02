"""Turn a CPA Manager+ binding and monthly budget into one proxy-accounted-usage capture.

The `usage-reader.nix` reader (reached from delegate-routing's `usageScripts`)
runs this module's `main`; the packaged `cliproxyapi-accounted-usage` check
exercises it end to end.
"""

from argparse import ArgumentParser
from collections.abc import Mapping, Sequence
from datetime import UTC, datetime, timedelta
import json
from math import isfinite
import os
import re
import sys
from typing import Annotated, Never
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from pydantic import Field, HttpUrl, StringConstraints, TypeAdapter, ValidationError

from credential_usage.envelope import Account, AuthIndices, Binding, Envelope, Name, Observed, ObservedWindow, SlotStates, SpendLimit, Unsupported
from credential_usage.transport import FrozenModel, HttpPolicy, RequestFailure, reader_deadline

from .accounting import CURRENCY, AccountingQuery, CredentialFilter, RunningCollector, UnpricedModels, read_accounted_spend
from .transport import ConfiguredKey, CpaBinding, CpaInstance


class Options(FrozenModel):
    """Validate the command's clock, monthly budget and selection before contacting Manager+."""

    account_name: Name
    auth_index: tuple[Annotated[str, StringConstraints(strip_whitespace=True, min_length=1)], ...]
    base_url: str | None
    limit: Annotated[float, Field(gt=0, allow_inf_nan=False)]
    now_ms: Annotated[int, Field(ge=0)] | None
    pool: Name
    provider: Annotated[str, Field(pattern=r"^[a-zA-Z0-9_-]+$")] | None
    reset_day: Annotated[int, Field(ge=1, le=28)]
    time_zone: str


class Parser(ArgumentParser):
    """Keep rejected argument values out of diagnostics."""

    def error(self, message: str) -> Never:
        raise RequestFailure("invalid proxy usage arguments")


def options(argv: Sequence[str]) -> Options:
    """Parse the command-line flags into the Reader's typed budget and selection."""
    parser = Parser(allow_abbrev=False)
    for name in ("account-name", "limit", "pool", "reset-day"):
        parser.add_argument(f"--{name}", required=True)
    for name in ("base-url", "now-ms", "provider"):
        parser.add_argument(f"--{name}")
    parser.add_argument("--auth-index", action="append", default=[])
    parser.add_argument("--time-zone", default="UTC")
    values = vars(parser.parse_args(argv))
    if values["now_ms"] == "now":
        values["now_ms"] = None
    if not re.fullmatch(r"[1-9][0-9]*", values["reset_day"]) or (
        values["now_ms"] is not None and not re.fullmatch(r"[0-9]+", values["now_ms"])
    ):
        parser.error("invalid integer spelling")
    return Options.model_validate(values, strict=False)


class PinSelection(FrozenModel):
    """Distinct rotation pins chosen on the command line."""

    auth_indices: AuthIndices


class DiscoverySelection(FrozenModel):
    """The discovery pair resolving exactly one index at the exact configured base."""

    provider: Annotated[str, Field(pattern=r"^[a-zA-Z0-9_-]+$")]
    base_url: str


CredentialSelection = PinSelection | DiscoverySelection


def select_credentials(args: Options) -> CredentialSelection:
    """Deduplicate explicit pins, otherwise require the discovery pair before the network."""
    if args.auth_index:
        return PinSelection(auth_indices=tuple(sorted(set(args.auth_index))))
    if args.provider and args.base_url:
        return DiscoverySelection(provider=args.provider, base_url=args.base_url)
    raise RequestFailure("credential discovery requires --provider and --base-url")


class ExactKeyGroup(FrozenModel):
    """Keep the wire spelling: a child path or normalized URL is not an exact base match."""

    base_url: str | None = Field(default=None, alias="base-url")
    keys: tuple[ConfiguredKey, ...] = ()


key_groups = TypeAdapter(tuple[ExactKeyGroup, ...])


def credential_filter(instance: CpaInstance, selection: CredentialSelection) -> CredentialFilter:
    """Use distinct rotation pins, otherwise require one index at the exact configured base."""
    if isinstance(selection, PinSelection):
        return CredentialFilter(auth_indices=selection.auth_indices)
    indices: set[str] = set()
    reply = instance.key_collection(selection.provider)
    try:
        groups = key_groups.validate_json(reply.body) if reply is not None else ()
        indices.update(key.auth_index for group in groups if group.base_url == selection.base_url for key in group.keys if key.auth_index)
    except ValidationError:
        raise RequestFailure("invalid api-keys response") from None
    if len(indices) != 1:
        raise RequestFailure(f"credential discovery matched {len(indices)} credentials; pass --auth-index to pin")
    return CredentialFilter(auth_indices=tuple(sorted(indices)))


def next_reset(start: datetime, reset_day: int) -> datetime:
    """Return the reset after `start`, rolled onto the following calendar month's reset day."""
    return (start.replace(day=1) + timedelta(days=32)).replace(day=reset_day)


def read_budget(instance: CpaInstance, args: Options, selection: CredentialSelection) -> Envelope:
    """Price this calendar month's selected traffic and publish both full USD and capacity remaining."""
    zone = ZoneInfo(args.time_zone)
    now = datetime.now(zone) if args.now_ms is None else datetime.fromtimestamp(args.now_ms / 1000, zone)
    boundary = datetime(now.year, now.month, args.reset_day, tzinfo=zone)

    # A rollback can put the local date in the previous month after its next reset has passed.
    if now.timestamp() < boundary.timestamp():
        start = (boundary.replace(day=1) - timedelta(days=1)).replace(day=args.reset_day)
    else:
        following = next_reset(boundary, args.reset_day)
        start = following if following.timestamp() <= now.timestamp() else boundary
    reset = next_reset(start, args.reset_day)
    collector = RunningCollector(instance)
    filters = credential_filter(instance, selection)
    query = AccountingQuery(from_ms=round(start.timestamp() * 1000), to_ms=round(now.timestamp() * 1000),
                            time_zone=args.time_zone, filters=filters)
    limit = SpendLimit(amount=args.limit, currency=CURRENCY, resetsAt=reset)
    spend = read_accounted_spend(collector, query)
    percent = spend.cost / limit.amount * 100
    if not isfinite(percent):
        raise RequestFailure("used percent is not finite")
    # Shares describe capacity, not debt. Accounted spend retains every dollar above the limit.
    used = min(percent, 100)
    window = ObservedWindow(
        state="observed", enforced=None, usedPercent=used, remainingPercent=100 - used,
        resetsAt=reset, status="estimated", windowSeconds=reset.timestamp() - start.timestamp(),
    )
    unsupported = Unsupported(state="unsupported")
    return Envelope(
        schemaVersion=1, pool=args.pool, observedAt=now.astimezone(UTC),
        account=Account(auth_index=filters.auth_indices[0] if len(filters.auth_indices) == 1 else None, name=args.account_name, plan=None),
        binding=Binding(endpoint=instance.url, transport="cpa"),
        accountedSpend=spend, windows={"monthly": window}, balances=[], bonuses=[],
        slotStates=SlotStates(accountedSpend=Observed(state="observed"), credits=unsupported, grants=unsupported, resetInventory=unsupported),
        spendLimit=limit,
    )


def main(argv: Sequence[str], env: Mapping[str, str]) -> int:
    """Emit one capture or a safe failure, never a credential or management response body."""
    try:
        args = options(argv)
        selection = select_credentials(args)
        url, key_file = env.get("MANAGER_URL"), env.get("MANAGER_KEY_FILE")
        if not url or not key_file:
            raise RequestFailure("requires MANAGER_URL and MANAGER_KEY_FILE")
        config = CpaBinding(endpoint=HttpUrl(url), managementKeyFile=key_file, policy=HttpPolicy(timeout=75))
        deadline = reader_deadline(env)
        try:
            instance = config.instance(deadline, bound_standalone_calls=True, strip_trailing_lfs=True)
        except (OSError, UnicodeDecodeError):
            raise RequestFailure("cannot read management key file") from None
        result = read_budget(instance, args, selection)
    except UnpricedModels as error:
        print(json.dumps({"count": error.count, "reason": "unpriced-models"}))
        print(f"usage: proxy {error}", file=sys.stderr)
    except RequestFailure as error:
        print(f"usage: proxy {error.safe_message()}", file=sys.stderr)
    except (ValueError, OSError, ZoneInfoNotFoundError, OverflowError):
        print("usage: proxy invalid configuration or clock", file=sys.stderr)
    else:
        print(result.model_dump_json())
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ))
