"""Bind codex-usage to one login and print its allowance without exposing account labels."""

from collections.abc import Callable, Mapping
from datetime import UTC, datetime
import json
import os
import signal
import subprocess
import sys
from threading import Timer
import time

from cliproxyapi.usage.transport import CpaBinding, UnknownBinding
from credential_usage.envelope import Account, AnonymousResetLot, Binding, Envelope, Observed, SlotStates, Unknown, Unsupported
from credential_usage.transport import DEADLINE_MARGIN, FrozenModel, RequestFailure, reader_deadline
from pydantic import HttpUrl, JsonValue

from .reader import VENDOR, AppUsage, Measurement, project_app, read_wham


class Settings(FrozenModel):
    """Accept the registered binding or the legacy pair naming a CPA instance."""

    CODEX_USAGE_CPA_BINDING: str | None = None
    DELEGATE_USAGE_CPA_CODEX_MANAGEMENT_KEY_FILE: str | None = None
    DELEGATE_USAGE_CPA_CODEX_URL: str | None = None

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


class Reply(FrozenModel):
    """Ignore notifications while waiting for a matching app-server reply."""

    id: int | str | None = None
    error: JsonValue = None
    result: JsonValue = None


def local_usage(env: Mapping[str, str], deadline: float | None) -> Measurement:
    """Initialize app-server, read its quota and reap the child even if it stalls."""
    timeout = 25.0 if deadline is None else min(25.0, deadline - time.monotonic() - DEADLINE_MARGIN)
    if timeout <= 0:
        raise RequestFailure("codex app-server timed out")
    with subprocess.Popen(["codex", "app-server"], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True) as child:
        assert child.stdin and child.stdout
        stdin, stdout = child.stdin, child.stdout

        def send(message: dict[str, object]) -> None:
            """Flush each protocol message before waiting for its reply."""
            stdin.write(json.dumps(message).encode() + b"\n")
            stdin.flush()

        def receive(request_id: int) -> JsonValue:
            """Return only the successful result for this outstanding request."""
            for line in stdout:
                reply = Reply.model_validate_json(line)
                if reply.id == request_id:
                    if reply.error is None and reply.result is not None:
                        return reply.result
                    break
            raise RequestFailure("codex app-server reply unavailable")

        def kill_group() -> None:
            """Release the reply pipe even if a server descendant inherited it."""
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

        timer = Timer(timeout, kill_group)
        timer.start()
        try:
            send({"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "usage_check", "version": "1.0"}}})
            receive(1)
            send({"method": "initialized"})
            send({"id": 2, "method": "account/rateLimits/read"})
            return project_app(AppUsage.model_validate(receive(2)))
        finally:
            try:
                stdin.close()
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
            finally:
                kill_group()
                timer.cancel()
                timer.join()


def observation(env: Mapping[str, str], clock: Callable[[], datetime]) -> Envelope:
    """Stamp the chosen login's measurement with its public binding and slot states."""
    deadline = reader_deadline(env)
    proxy = Settings.model_validate(dict(env)).proxy()
    index = None
    if proxy is None:
        measured = local_usage(env, deadline)
        binding = Binding(transport="direct", endpoint=VENDOR)
    else:
        selected = proxy.instance(deadline, bound_standalone_calls=True).bind(VENDOR, provider="codex", pin=proxy.pin)
        if isinstance(selected, UnknownBinding):
            raise RequestFailure(selected.value)
        index = selected.auth_index
        measured = read_wham(selected, selected.account_id, clock)
        binding = Binding(transport="cpa", endpoint=proxy.endpoint)
    observed, unsupported = Observed(state="observed"), Unsupported(state="unsupported")
    resets = measured.resets
    return Envelope(schemaVersion=1, pool="codex", account=Account(auth_index=index, name=None, plan=measured.plan),
                    binding=binding, observedAt=clock(), windows=measured.windows, accountedSpend=None,
                    balances=measured.balances or [], bonuses=[
                        AnonymousResetLot(kind="anonymous-reset", expiresAt=expiry, quantity=1)
                        for expiry in resets
                    ] if isinstance(resets, list) else [], slotStates=SlotStates(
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
