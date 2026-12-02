"""Read raw Codex rate limits over stdio; codex-usage projects the returned object."""

from collections.abc import Mapping
import json
import math
import os
import signal
import subprocess
import sys
from threading import Timer
import time

from credential_usage.transport import DEADLINE_MARGIN, FrozenModel, RequestFailure, reader_deadline
from pydantic import JsonValue, ValidationError


class Reply(FrozenModel):
    """Read the app-server envelope without interpreting the vendor's allowance fields."""

    id: int | str | None = None
    method: str | None = None
    error: JsonValue = None
    result: dict[str, JsonValue] | None = None


def read_rate_limits(env: Mapping[str, str], deadline: float | None) -> dict[str, JsonValue]:
    """Return the login's raw rate-limit result before the deadline, or raise RequestFailure."""
    timeout = min(25, math.inf if deadline is None else deadline - time.monotonic() - DEADLINE_MARGIN)
    if timeout <= 0:
        raise RequestFailure("codex app-server timed out")
    try:
        return _request_rate_limits(env, timeout)
    except (OSError, ValidationError):
        raise RequestFailure("codex app-server reply unavailable") from None


def _request_rate_limits(env: Mapping[str, str], timeout: float) -> dict[str, JsonValue]:
    """Run one bounded app-server conversation and return its raw result."""
    with subprocess.Popen(["codex", "app-server"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as child:
        assert child.stdin and child.stdout
        stdin, stdout = child.stdin, child.stdout

        def send(method: str, **fields: object) -> None:
            """Flush one request or notification so the peer can respond."""
            stdin.write(json.dumps({"method": method, **fields}).encode() + b"\n")
            stdin.flush()

        def request(request_id: int, method: str, **fields: object) -> dict[str, JsonValue]:
            """Send the request and return its result, skipping intervening notifications."""
            send(method, id=request_id, **fields)
            for line in stdout:
                reply = Reply.model_validate_json(line)
                if reply.method is not None and reply.id is None:
                    continue
                if reply.id == request_id and reply.error is None and reply.result is not None:
                    return reply.result
                break
            raise RequestFailure("codex app-server reply unavailable")

        def kill_group() -> None:
            """A descendant can hold stdout open after app-server exits."""
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

        timer = Timer(timeout, kill_group)
        timer.start()
        try:
            request(1, "initialize", params={"clientInfo": {"name": "usage_check", "version": "1.0"}})
            send("initialized")
            return request(2, "account/rateLimits/read")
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


if __name__ == "__main__":
    try:
        print(json.dumps(read_rate_limits(os.environ, reader_deadline(os.environ))))
    except RequestFailure:
        sys.exit(1)  # The shell Reader reports failure without quoting a vendor reply.
