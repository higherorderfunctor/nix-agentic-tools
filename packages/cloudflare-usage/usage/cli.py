"""Read one runtime's Cloudflare allowance through CPA and print its attributed envelope."""

from collections.abc import Callable, Mapping, Sequence
from datetime import UTC, datetime
import math
import os
from pathlib import Path
import sys

from cliproxyapi.usage.transport import CpaBinding, UnknownBinding
from credential_usage.envelope import Binding
from credential_usage.transport import HttpPolicy, RequestFailure, reader_deadline
from pydantic import HttpUrl

from .reader import API_BASE, DailyAllowance, read_usage

REQUEST_SECONDS = 75
SURFACES = ("claude", "codex", "openai-compatibility", "passthrough")


def configured_allowance(env: Mapping[str, str]) -> DailyAllowance:
    """Read the account from its file so it never travels in command arguments."""
    try:
        account = Path(env["CLOUDFLARE_ACCOUNT_ID_FILE"]).read_bytes().decode().removesuffix("\n")
    except (KeyError, OSError, ValueError):
        raise RequestFailure("requires readable account-ID file") from None
    try:
        return DailyAllowance.model_validate_strings({
            "account_id": account, "daily_limit": env.get("CLOUDFLARE_DAILY_NEURONS_LIMIT", ""),
        })
    except ValueError:
        raise RequestFailure("requires valid account ID and positive finite daily neurons limit") from None


def runtime_proxy(route: str, env: Mapping[str, str]) -> CpaBinding:
    """Take both halves of the CPA binding from the requested runtime only."""
    prefix = f"DELEGATE_USAGE_CPA_{route.upper()}_"
    endpoint, key = env.get(prefix + "URL"), env.get(prefix + "MANAGEMENT_KEY_FILE")
    if not (endpoint and key):
        raise RequestFailure("requires both URL and management-key file in the matching runtime pair")
    return CpaBinding(endpoint=HttpUrl(endpoint), managementKeyFile=key,
                      pin=env.get("CLOUDFLARE_AUTH_INDEX") or None, policy=HttpPolicy(timeout=REQUEST_SECONDS))


def main(args: Sequence[str], env: Mapping[str, str], clock: Callable[[], datetime]) -> int:
    """Print one observation for the standalone command or a diagnostic without private inputs."""
    try:
        if len(args) != 1 or args[0] not in ("claude", "codex"):
            raise RequestFailure("expected route claude or codex")
        observed_at = clock()
        allowance = configured_allowance(env)
        config = runtime_proxy(args[0], env)
        binding = Binding(endpoint=config.endpoint, transport="cpa")
        if allowance.account_id.casefold() in str(binding.endpoint).casefold():
            raise RequestFailure("private account ID in public endpoint")
        deadline = reader_deadline(env)
        # Standalone runs have no overall deadline, but each request still has a wall-clock budget.
        instance = config.instance(math.inf if deadline is None else deadline)
        selected = instance.bind(API_BASE, pin=config.pin, surfaces=None if config.pin else SURFACES)
        if isinstance(selected, UnknownBinding):
            raise RequestFailure(f"cloudflare requires exactly one distinct key with an auth index on {API_BASE.host}{API_BASE.path}")
        if allowance.account_id.casefold() in selected.auth_index.casefold():
            raise RequestFailure("private account ID in credential attribution")
        result = read_usage(selected, binding, selected.auth_index, allowance, observed_at)
    except (OSError, ValueError, RequestFailure) as error:
        reason = str(error) if isinstance(error, RequestFailure) else "invalid cloudflare proxy configuration or response"
        print(f"usage: {reason}", file=sys.stderr)
        return 1
    print(result.model_dump_json())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ, lambda: datetime.now(UTC)))
