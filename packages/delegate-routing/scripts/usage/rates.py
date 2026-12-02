"""Measure a registered window without losing its native evidence.

Replay.envelope hands attributed captures to build_envelope, which calls measure
with each meter registration and the shared evaluation time. Meter cards keep
observed shares separate from rates usable for ranking.
"""

from collections.abc import Iterable
from datetime import datetime
from math import isfinite

from credential_usage.envelope import (
    Account, Binding, ContractModel, Envelope, Instant, InvalidWindow, ObservedWindow, ReportedUsage,
)
from pydantic import MISSING

from usage.scope import MeterSpec
from usage_normalize import CaptureEvidence

SECONDS_PER_HOUR = 3600


class Meter(ContractModel):
    """Publish one configured window's native evidence and hourly rate on a layer card."""

    account: Account | None
    capacity: float | None
    enforced: bool | None
    name: str
    observedAt: Instant | None
    rate: float | None
    reader: str
    reason: str | None
    remainingShare: float | None
    reportedUsage: ReportedUsage | None
    resetsAt: Instant | None
    scope: str | None
    source: Binding | None
    unit: str = "window-period"
    windowSeconds: float | None


def window_rate(window: ObservedWindow, share: float, as_of: datetime) -> tuple[float | None, str | None]:
    """Turn a usable share with a future reset into periods per hour, or explain why not."""
    if window.enforced is False:
        return None, "not-enforced"
    if window.resetsAt is None:
        return None, "missing-reset"
    seconds = (window.resetsAt - as_of).total_seconds()
    if seconds <= 0:
        return None, "expired-reset"
    if seconds > window.windowSeconds:
        return None, "invalid-reset"
    rate = share * SECONDS_PER_HOUR / seconds
    return (rate, None) if isfinite(rate) else (None, "invalid-rate")


def measure(reader: str, name: str, spec: MeterSpec, capture: CaptureEvidence, as_of: datetime) -> Meter:
    """Use only this configured window; another meter cannot stand in for missing evidence."""
    envelope = capture.envelope
    window = envelope.windows.get(spec.window) if envelope is not None else None
    observed = window if isinstance(window, ObservedWindow) else None
    share, rate, reported = None, None, None
    if observed is not None:
        share = observed.remainingPercent / 100
        rate, reason = window_rate(observed, share, as_of)
    else:
        reason = window.reason if window is not None else capture.reason or "missing-window"
        if isinstance(window, InvalidWindow):
            if window.remainingPercent is not MISSING:
                share = 0.0
            if window.reportedUsage is not MISSING:
                reported = window.reportedUsage
    return Meter(
        account=envelope.account if envelope is not None else None,
        capacity=1.0 if observed is not None else None,
        enforced=observed.enforced if observed is not None else None,
        name=name, observedAt=capture.observed_at, rate=rate, reader=reader, reason=reason,
        remainingShare=share, reportedUsage=reported, resetsAt=observed.resetsAt if observed is not None else None,
        scope=spec.window.partition(":")[2] or None,
        source=envelope.binding if isinstance(envelope, Envelope) else None,
        windowSeconds=observed.windowSeconds if observed is not None else None,
    )


def restrictive(rates: Iterable[float | None]) -> float | None:
    """Take the minimum of same-work rates; only a valid zero can settle an unknown minimum."""
    values = list(rates)
    if 0.0 in values:
        return 0.0
    if None in values:
        return None
    return min((value for value in values if value is not None), default=None)
