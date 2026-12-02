"""Bind codex-usage to one login and print its allowance without exposing account labels."""

from collections.abc import Callable, Mapping
from datetime import UTC, datetime
import os
import sys

from cliproxyapi.usage.transport import CpaBinding, UnknownBinding
from credential_usage.envelope import Account, Binding, Envelope, Observed, SlotStates, Unknown, Unsupported
from credential_usage.transport import FrozenModel, RequestFailure, reader_deadline
from pydantic import HttpUrl, Json, ValidationError

from .app_server import read_rate_limits
from .reader import VENDOR, AccountTerms, AppUsage, project_app, read_wham


class Settings(FrozenModel):
    """Accept the registered binding or the legacy pair naming a CPA instance, plus the declared account terms (the only field that can fail validation)."""

    CODEX_USAGE_CPA_BINDING: str | None = None
    DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE: str | None = None
    DELEGATE_USAGE_CPA_CODEX_URL: str | None = None
    GPT_USAGE_ACCOUNT_TERMS: Json[AccountTerms] | None = None

    def proxy(self) -> CpaBinding | None:
        """Only a proxy with no settings at all permits a local app-server read."""
        if self.CODEX_USAGE_CPA_BINDING is not None:
            return CpaBinding.model_validate_json(self.CODEX_USAGE_CPA_BINDING)
        endpoint, key = self.DELEGATE_USAGE_CPA_CODEX_URL, self.DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE
        if not (endpoint or key):
            return None
        if not (endpoint and key):
            raise RequestFailure("incomplete codex proxy configuration")
        return CpaBinding(endpoint=HttpUrl(endpoint), managementKeyFile=key)


def observation(env: Mapping[str, str], clock: Callable[[], datetime]) -> Envelope:
    """Stamp the chosen login's measurement with its public binding and slot states."""
    deadline = reader_deadline(env)
    try:
        settings = Settings.model_validate(dict(env))
    except ValidationError as error:
        raise RequestFailure("invalid GPT_USAGE_ACCOUNT_TERMS") from error
    proxy = settings.proxy()
    index = None
    if proxy is None:
        measured = project_app(AppUsage.model_validate(read_rate_limits(env, deadline)))
        binding = Binding(transport="direct", endpoint=VENDOR)
    else:
        selected = proxy.instance(deadline, bound_standalone_calls=True).bind(VENDOR, provider="codex", pin=proxy.pin)
        if isinstance(selected, UnknownBinding):
            raise RequestFailure(selected.value)
        index = selected.auth_index
        measured = read_wham(selected, selected.account_id, clock, settings.GPT_USAGE_ACCOUNT_TERMS)
        binding = Binding(transport="cpa", endpoint=proxy.endpoint)
    observed, unsupported = Observed(state="observed"), Unsupported(state="unsupported")
    resets = measured.resets
    return Envelope(schemaVersion=1, pool="gpt", account=Account(auth_index=index, name=None, plan=measured.plan),
                    binding=binding, observedAt=clock(), windows=measured.windows, accountedSpend=None,
                    balances=measured.balances or [], bonuses=list(resets) if isinstance(resets, list) else [], slotStates=SlotStates(
                        accountedSpend=unsupported, credits=observed if measured.balances is not None else Unknown(state="unknown", reason="prepaid-unavailable"),
                        grants=unsupported, resetInventory=Unknown(state="unknown", reason=resets) if isinstance(resets, str) else observed))


def main(env: Mapping[str, str], clock: Callable[[], datetime]) -> int:
    """Emit a single envelope or a public diagnostic, never an upstream body."""
    try:
        print(observation(env, clock).model_dump_json())
    except (OSError, ValueError, RequestFailure) as error:
        print(f"usage: {error if isinstance(error, RequestFailure) else 'invalid codex usage response'}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(os.environ, lambda: datetime.now(UTC)))
