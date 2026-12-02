"""Serialize synthetic Reader stdout, discover observation and ranking cases, and
share the replay clock and typed snapshot builders both runners use.

Register each case name and the regression it catches in the owning runner's
regressions table.
"""

import datetime as dt
import json
from pathlib import Path
from typing import Any

import usage_normalize as N

NOW = 1794447300


def reader_stdout(windows: dict[str, object]) -> str:
    """Wrap untagged test windows in the schema emitted by usage-cpa.sh."""
    return json.dumps({
        "account": {"auth_index": None, "name": "fixture", "plan": None},
        "balances": [], "bonuses": [], "pool": "reader", "windows": windows,
    })


def read_cases(directory: Path) -> dict[str, tuple[Path, Path]]:
    """Find the input and sole expected outcome for each named case."""
    cases = {}
    for path in sorted(directory.iterdir()):
        if not path.is_dir():
            continue
        expected = path / "expected.json"
        error = path / "expected-error.json"
        if expected.exists() == error.exists():
            raise ValueError(f"{path.name}: requires exactly one expected file")
        cases[path.name] = (path / "input.json", error if error.exists() else expected)
    return cases


def reader_window(remaining: int, duration: int, reset_in: int | None, *, enforced: bool = True) -> dict[str, Any]:
    """Build one complete Reader window, including its used share."""
    reset = None if reset_in is None else dt.datetime.fromtimestamp(NOW + reset_in, dt.timezone.utc).isoformat()
    return {
        "enforced": enforced,
        "remainingPercent": float(remaining),
        "resetsAt": reset,
        "status": "ok" if enforced else "vendor-disabled",
        "usedPercent": float(100 - remaining),
        "windowSeconds": duration,
    }


def typed_snapshot(pools: dict[str, dict[str, N.LimitSpec]], readers: dict[str, object], routes: list[N.Route], *, reader_pool: str = "reader") -> N.Snapshot:
    """Assemble already typed test data without revalidating individual windows."""
    return N.Snapshot(
        pools={name: N.SnapshotRegistration(limits=limits, readerPool=reader_pool) for name, limits in pools.items()},
        readers=readers,
        routes=routes,
    )


def captured_pool(windows: dict[str, object]) -> N.Capture:
    """Build one saved successful Reader command result."""
    return N.Capture(exit=0, stdout=reader_stdout(windows))
