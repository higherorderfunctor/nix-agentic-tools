"""Bind the requested runtime's CPA account or local z.ai key, then print one usage envelope."""

from collections.abc import Callable, Mapping, Sequence
from datetime import UTC, datetime
import os
from pathlib import Path
import sys

from pydantic import HttpUrl, SecretStr

from cliproxyapi.usage.transport import CpaBinding, UnknownBinding
from credential_usage.envelope import Account, Binding, Envelope
from credential_usage.transport import DirectHttp, RequestFailure, Transport, reader_deadline

from .reader import read_usage

VENDOR = HttpUrl("https://api.z.ai")


def routed_usage(route: str, env: Mapping[str, str], clock: Callable[[], datetime]) -> Envelope:
    """Use only the selected runtime's manager; direct access requires a route with no proxy settings."""
    prefix = f"DELEGATE_USAGE_CPA_{route.upper()}_"
    manager = env.get(prefix + "URL")
    manager_key = env.get(prefix + "MANAGEMENT_KEY_FILE")
    deadline = reader_deadline(env)
    index = None
    transport: Transport
    if manager or manager_key:
        if not (manager and manager_key):
            raise RequestFailure("incomplete z.ai proxy configuration")
        base = VENDOR
        config = CpaBinding(endpoint=HttpUrl(manager), managementKeyFile=manager_key)
        selected = config.instance(deadline, bound_standalone_calls=True).bind(
            base, surfaces=("claude", "codex", "openai-compatibility")
        )
        if isinstance(selected, UnknownBinding):
            raise RequestFailure("z.ai proxy requires one matching key")
        transport = selected
        index = selected.auth_index
        binding = Binding(endpoint=config.endpoint, transport="cpa")
    else:
        key_file = env.get("ZAI_API_KEY_FILE")
        if not key_file:
            raise RequestFailure("missing z.ai key file")
        key = Path(key_file).read_bytes().decode().rstrip("\n")
        if not key or "\n" in key or "\r" in key:
            raise RequestFailure("invalid z.ai key file")
        base = HttpUrl(env.get("ZAI_API_BASE") or str(VENDOR))
        transport = DirectHttp(base, SecretStr(key), deadline=deadline, bound_standalone_calls=True)
        binding = Binding(endpoint=base, transport="direct")
    return read_usage(transport, binding, Account(auth_index=index, name=index, plan=None), base, clock)


def main(args: Sequence[str], env: Mapping[str, str], clock: Callable[[], datetime]) -> int:
    """Print the observation or a public failure without exposing paths, keys or response bodies."""
    try:
        if len(args) != 1 or args[0] not in ("claude", "codex"):
            raise RequestFailure("expected route claude or codex")
        result = routed_usage(args[0], env, clock)
    except RequestFailure as error:
        print(f"usage: {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError):
        print("usage: invalid z.ai configuration or response", file=sys.stderr)
        return 1
    print(result.model_dump_json())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ, lambda: datetime.now(UTC)))
