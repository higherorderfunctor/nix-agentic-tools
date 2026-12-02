"""Build pool cards and model ranking from one attributed capture set, without any I/O."""

from datetime import datetime
from typing import Literal

from credential_usage.envelope import ContractModel, Instant

from usage.config import CredentialUsage, ModelReach
from usage.rates import Meter, SECONDS_PER_HOUR, measure, restrictive
from usage_normalize import CaptureEvidence


class LayerCard(ContractModel):
    """Show configured meters and a rate for the window work they jointly limit."""

    conversion: None = None
    drainWithin: Literal["never"] | None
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


type MeterKey = tuple[str, str]
type LayerReach = dict[str, set[MeterKey]]


def layer_cards(reach: LayerReach, meters: dict[MeterKey, Meter]) -> list[LayerCard]:
    """Describe each distinct layer once, with its reachable meters in stable order."""
    cards = []
    for name, keys in sorted(reach.items()):
        bound = [meters[key] for key in sorted(keys)]
        parent = [meter for meter in bound if meter.scope is None]
        cards.append(LayerCard(
            drainWithin="never" if name == "held-resets" else None,
            meters=bound, name=name, rate=restrictive(meter.rate for meter in parent),
            remainingCapacity=restrictive(meter.remainingShare for meter in parent),
        ))
    return cards


def total_rate(cards: list[LayerCard]) -> float | None:
    """Sum known contributions, leaving no known contribution distinct from zero."""
    rates = [card.rate for card in cards if card.drainWithin is None and card.rate is not None]
    return sum(rates) if rates else None


def normalized_pace(rate: float | None, normal_rate: float | None) -> float | None:
    """Express a rate relative to the baseline, preserving zero without a baseline."""
    if rate == 0:
        return 0.0
    return rate / normal_rate if rate is not None and normal_rate is not None else None


def model_row(route: ModelReach, cards: list[LayerCard], normal_rate: float | None) -> Row:
    """Use the reachable parent rate; scoped windows restrict only the model's pace."""
    rate = total_rate(cards)
    nested = [
        normalized_pace(meter.rate, SECONDS_PER_HOUR / meter.windowSeconds if meter.windowSeconds else None)
        for card in cards if card.drainWithin is None for meter in card.meters if meter.scope is not None
    ]
    pace = restrictive([normalized_pace(rate, normal_rate), *nested])
    return Row(id=route.id, layers=[card.name for card in cards], model=route.offers[0].model,
               pace=pace, pool=route.maker, rate=rate, score=pace, state="out" if pace == 0 else "ready")


def build_envelope(manifest: CredentialUsage, captures: dict[str, CaptureEvidence], as_of: datetime) -> PacingEnvelope:
    """Measure each Reader/meter once and build cards and rows from their exact bindings."""
    meters = {(name, key): measure(name, key, spec, captures[name], as_of)
              for name, reader in manifest.readers.items() for key, spec in reader.meters.items()}
    pool_layers: dict[str, LayerReach] = {}
    rows: list[tuple[ModelReach, LayerReach]] = []
    for route in manifest.routes:
        reach = {layer: {(name, key) for name, keys in sources.items() for key in keys}
                 for layer, sources in route.layerReaders.items()}
        rows.append((route, reach))
        if route.maker is not None:
            configured = pool_layers.setdefault(route.maker, {})
            for layer, keys in reach.items():
                configured.setdefault(layer, set()).update(keys)
    pools = {}
    for pool, reach in sorted(pool_layers.items()):
        layers = layer_cards(reach, meters)
        periods = {meters[name, key].windowSeconds for keys in reach.values() for name, key in keys
                   if manifest.readers[name].meters[key].baseline} - {None}
        period = next(iter(periods)) if len(periods) == 1 else None
        normal = SECONDS_PER_HOUR / period if period is not None else None
        rate = total_rate(layers)
        pools[pool] = PoolCard(
            asOf=as_of, layers=layers, rate=rate, normalRate=normal, pace=normalized_pace(rate, normal),
            omittedLayers={layer.name: "meter-rate-unknown" for layer in layers
                           if layer.drainWithin is None and layer.rate is None
                           and (not layer.meters or any(meter.scope is None for meter in layer.meters))},
        )
    ranked = [model_row(route, layer_cards(reach, meters), pools[route.maker].normalRate if route.maker else None)
              for route, reach in rows]
    ranked.sort(key=lambda row: (row.score is None, -(row.score or 0), row.pool or "", row.id))
    return PacingEnvelope(pools=pools, ranked=ranked)
