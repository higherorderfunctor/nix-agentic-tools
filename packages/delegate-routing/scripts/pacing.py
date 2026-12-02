"""Build pool cards and model rankings without I/O.

Replay.envelope passes attributed captures and their evaluation time to build_envelope.
The builder calls measure for each registered meter before assembling cards and rows.
"""

from calendar import monthrange
from datetime import datetime, timezone
from typing import Literal

from credential_usage.envelope import ContractModel, Instant

from usage.config import CredentialUsage, LayerReach, MeterKey, ModelReach
from usage.rates import SECONDS_PER_HOUR, Meter, measure, restrictive
from usage_normalize import CaptureEvidence


type BaselineReason = Literal["mixed-baselines", "no-baseline"]


class LayerCard(ContractModel):
    """Show configured meters and a rate for the window work they jointly limit."""

    conversion: None = None
    floor: None = None
    meters: list[Meter]
    name: str
    rate: float | None
    remainingCapacity: float | None


class PoolCard(ContractModel):
    """Show all layers, the baseline and reasons a window subtotal may be incomplete."""

    asOf: Instant
    layers: list[LayerCard]
    normalRate: float | None
    normalRateReason: BaselineReason | None
    omittedLayers: dict[str, str]
    pace: float | None
    proposedResets: tuple[()] = ()
    rate: float | None
    unit: Literal["baseline-period/hour"] = "baseline-period/hour"


class Row(ContractModel):
    """Show the served model and the pace its reachable layers permit, without picking a credential."""

    costMultiplier: None = None
    id: str
    layers: list[str]
    model: str
    pace: float | None
    pool: str | None
    rate: float | None
    resetProposed: Literal[False] = False
    score: float | None
    state: Literal["out", "ready"]


class PacingEnvelope(ContractModel):
    """Return the same pool cards and ranked model rows to offline and live callers."""

    pools: dict[str, PoolCard]
    ranked: list[Row]


def baseline_seconds(window: str, as_of: datetime) -> float | None:
    """Resolve the registered fixed window or the UTC calendar month, without consulting captures."""
    if window == "monthly":
        utc = as_of.astimezone(timezone.utc)
        return monthrange(utc.year, utc.month)[1] * 24 * SECONDS_PER_HOUR
    hours_per_unit = {"h": 1, "d": 24}.get(window[-1:])
    if hours_per_unit is None:
        return None
    try:
        seconds = float(int(window[:-1]) * hours_per_unit * SECONDS_PER_HOUR)
    except (ValueError, OverflowError):
        return None
    return seconds if seconds > 0 else None


def baseline_period(reach: LayerReach, registered: dict[MeterKey, float]) -> tuple[float | None, BaselineReason | None]:
    """Use the baseline shared by the reachable meters, or explain why none applies."""
    periods = {registered[key] for keys in reach.values() for key in keys if key in registered}
    if len(periods) == 1:
        return periods.pop(), None
    return None, "mixed-baselines" if periods else "no-baseline"


def periods_per_hour(seconds: float | None) -> float | None:
    """Convert a known full window duration to its even-drain normal rate."""
    return SECONDS_PER_HOUR / seconds if seconds is not None else None


def layer_cards(reach: LayerReach, meters: dict[MeterKey, Meter], period: float | None) -> list[LayerCard]:
    """Describe each distinct layer once, with its reachable meters in stable order."""
    cards = []
    for name, keys in sorted(reach.items()):
        bound = [meters[key] for key in sorted(keys)]
        parent = [meter for meter in bound if meter.scope is None]
        rate = restrictive(meter.rate for meter in parent)
        capacity = None
        if rate is not None and period is not None and {meter.windowSeconds for meter in parent} == {period}:
            capacity = restrictive(meter.remainingShare for meter in parent)
        cards.append(LayerCard(meters=bound, name=name, rate=rate, remainingCapacity=capacity))
    return cards


def counts_toward_subtotal(card: LayerCard) -> bool:
    """Count parent work, including unmeasured layers; nested-only meters constrain rows instead."""
    return not card.meters or any(meter.scope is None for meter in card.meters)


def total_rate(cards: list[LayerCard]) -> float | None:
    """Sum known contributions, leaving no known contribution distinct from zero."""
    rates = [card.rate for card in cards if counts_toward_subtotal(card) and card.rate is not None]
    return sum(rates) if rates else None


def normalized_pace(rate: float | None, normal_rate: float | None) -> float | None:
    """Express a rate relative to the baseline, preserving zero without a baseline."""
    if rate == 0:
        return 0.0
    return rate / normal_rate if rate is not None and normal_rate is not None else None


def model_row(route: ModelReach, cards: list[LayerCard], normal_rate: float | None) -> Row:
    """Use a stable served spelling and a reachable parent rate; scope limits only pace."""
    rate = total_rate(cards)
    nested = [
        normalized_pace(meter.rate, periods_per_hour(meter.windowSeconds))
        for card in cards for meter in card.meters if meter.scope is not None
    ]
    pace = restrictive([normalized_pace(rate, normal_rate), *nested])
    spellings = {offer.model for offer in route.offers}
    model = route.id if route.id in spellings else min(spellings)
    return Row(id=route.id, layers=[card.name for card in cards], model=model,
               pace=pace, pool=route.maker, rate=rate, score=pace, state="out" if pace == 0 else "ready")


def build_envelope(manifest: CredentialUsage, captures: dict[str, CaptureEvidence], as_of: datetime) -> PacingEnvelope:
    """Measure each Reader/meter once and build cards and rows from their exact bindings."""
    meters: dict[MeterKey, Meter] = {}
    registered_periods: dict[MeterKey, float] = {}
    for name, reader in manifest.readers.items():
        for key, spec in reader.meters.items():
            meters[name, key] = measure(name, key, spec, captures[name], as_of)
            if spec.baseline and (period := baseline_seconds(spec.window, as_of)) is not None:
                registered_periods[name, key] = period
    pool_layers: dict[str, LayerReach] = {}
    rows: list[tuple[ModelReach, LayerReach]] = []
    for route in manifest.routes:
        reach = manifest.layer_readers(route)
        rows.append((route, reach))
        if route.maker is not None:
            configured = pool_layers.setdefault(route.maker, {})
            for layer, keys in reach.items():
                configured.setdefault(layer, set()).update(keys)
    pools: dict[str, PoolCard] = {}
    for pool, reach in sorted(pool_layers.items()):
        period, reason = baseline_period(reach, registered_periods)
        layers = layer_cards(reach, meters, period)
        normal = periods_per_hour(period)
        rate = total_rate(layers)
        pools[pool] = PoolCard(
            asOf=as_of, layers=layers, rate=rate, normalRate=normal, normalRateReason=reason,
            pace=normalized_pace(rate, normal),
            omittedLayers={layer.name: "meter-rate-unknown" if layer.meters else "no-meter" for layer in layers
                           if layer.rate is None and counts_toward_subtotal(layer)},
        )
    ranked = []
    for route, reach in rows:
        period, _ = baseline_period(reach, registered_periods)
        ranked.append(model_row(route, layer_cards(reach, meters, period), periods_per_hour(period)))
    ranked.sort(key=lambda row: (row.score is None, -(row.score or 0), row.pool or "", row.id))
    return PacingEnvelope(pools=pools, ranked=ranked)
