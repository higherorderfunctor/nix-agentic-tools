"""Bind opencode-usage's runtime to one Go key and print its allowance envelope."""

from collections.abc import Callable, Mapping, Sequence
from datetime import UTC, datetime
import os
from pathlib import Path
import sys
from typing import NamedTuple

from cliproxyapi.usage.transport import CpaBinding, UnknownBinding
from credential_usage.envelope import Account, Binding
from credential_usage.transport import DirectHttp, RequestFailure, Transport, reader_deadline
from pydantic import HttpUrl, SecretStr, ValidationError

from .reader import VENDOR, read_usage


class BoundAccount(NamedTuple):
    """Keep the credential-bound transport and its public attribution together."""

    transport: Transport
    binding: Binding
    account: Account


def bound_account(route: str, env: Mapping[str, str]) -> BoundAccount:
    """Select the named runtime's CPA pair, falling back only when neither setting is present."""
    prefix = f"DELEGATE_USAGE_CPA_{route.upper()}_"
    url, manager_file = env.get(prefix + "URL"), env.get(prefix + "MANAGEMENT_KEY_FILE")
    deadline = reader_deadline(env)
    if url or manager_file:
        if not (url and manager_file):
            raise RequestFailure("incomplete proxy configuration")
        try:
            config = CpaBinding(endpoint=HttpUrl(url), managementKeyFile=manager_file)
            selected = config.instance(deadline, bound_standalone_calls=True).bind(
                HttpUrl(f"{VENDOR}inference/go"), surfaces=("claude", "codex", "openai-compatibility")
            )
        except (OSError, ValueError):
            raise RequestFailure("proxy binding unavailable") from None
        if isinstance(selected, UnknownBinding):
            raise RequestFailure("proxy requires exactly one distinct Go key with an auth index")
        return BoundAccount(selected, Binding(endpoint=config.endpoint, transport="cpa"),
                            Account(auth_index=selected.auth_index, name=selected.auth_index, plan=None))
    try:
        key = Path(env["OPENCODE_API_KEY_FILE"]).read_bytes().decode().rstrip("\n")
        if not key or "\n" in key or "\r" in key:
            raise ValueError
    except (KeyError, OSError, ValueError):
        raise RequestFailure("check OPENCODE_API_KEY_FILE for a readable, single-line Go key") from None
    transport = DirectHttp(VENDOR, SecretStr(key), deadline=deadline, bound_standalone_calls=True)
    return BoundAccount(transport, Binding(endpoint=VENDOR, transport="direct"),
                        Account(auth_index=None, name=None, plan=None))


def main(args: Sequence[str], env: Mapping[str, str], clock: Callable[[], datetime]) -> int:
    """Print one observation for the routing helper, or a diagnostic without private inputs."""
    try:
        if len(args) != 1 or args[0] not in ("claude", "codex"):
            raise RequestFailure("expected route claude or codex")
        result = read_usage(*bound_account(args[0], env), clock)
    except (RequestFailure, ValidationError) as error:
        reason = str(error) if isinstance(error, RequestFailure) else "invalid OpenCode Go usage response"
        print(f"opencode-usage: {reason}", file=sys.stderr)
        return 1
    print(result.model_dump_json())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ, lambda: datetime.now(UTC)))
