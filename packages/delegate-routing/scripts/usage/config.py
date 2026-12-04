"""Collect one manifest row per canonical model, including concrete direct pins.

Each row keeps its canonical ID, maker, runtime and served offers. Pacing derives
layer reach from Reader registrations; collection shares one capture per credential.
"""

from collections.abc import Callable
from dataclasses import dataclass
from enum import Enum
from typing import Self

from cliproxyapi.usage.transport import UnknownBinding
from credential_usage.runner import MissingReader, ReaderCapture, ReaderFailure, ReaderSuccess
from credential_usage.transport import FrozenModel, HttpPolicy, RequestFailure
from pydantic import Field, model_validator
from usage_normalize import CaptureEvidence, attributed_capture

from .scope import LayerRegistration, Nonempty


class CredentialReader(LayerRegistration):
    """The collector passes the selected command, account and HTTP options to the Reader."""

    command: Nonempty | None
    transport: HttpPolicy


class Offer(FrozenModel, extra="forbid"):
    """A served spelling and the CPA identity to bind, or null for a direct launch."""

    credential: Nonempty | None
    instance: Nonempty | None
    model: Nonempty


class ModelReach(FrozenModel, extra="forbid"):
    """One canonical model and the served offers available on its runtime."""

    id: Nonempty
    maker: Nonempty | None
    offers: tuple[Offer, ...] = Field(min_length=1)
    runtime: Nonempty


class CaptureFailure(Enum):
    """An HTTP failure keeps the offer available without exposing a response body."""

    REQUEST = "Reader request failed"


Outcome = CaptureEvidence | ReaderFailure | MissingReader | UnknownBinding | CaptureFailure
ReadCredential = Callable[[str, str, CredentialReader], ReaderCapture | UnknownBinding]


def reader_name(instance: str, credential: str) -> str:
    """Use the instance/credential key emitted for Readers in the manifest."""
    return f"{instance}/{credential}"


def collect_credential(
    read: ReadCredential, instance: str, credential: str, reader: CredentialReader
) -> Outcome:
    """Attribute one successful capture before sharing its evidence with a credential's routes."""
    try:
        capture = read(instance, credential, reader)
    except RequestFailure:
        return CaptureFailure.REQUEST
    if isinstance(capture, ReaderSuccess):
        return attributed_capture(capture.stdout, reader, capture.completed_at)
    return capture


@dataclass(frozen=True)
class OfferCapture:
    """A pacing caller receives every offer alongside its capture or failure."""

    offer: Offer
    outcome: Outcome


@dataclass(frozen=True)
class ModelCapture:
    """Keep each credential's evidence on its offer without repeating the model row."""

    route: ModelReach
    captures: tuple[OfferCapture, ...]


type MeterKey = tuple[str, str]
type LayerReach = dict[str, set[MeterKey]]


class CredentialUsage(FrozenModel):
    """Join the manifest's CPA offers to the Reader registered for that instance and credential."""

    readers: dict[Nonempty, CredentialReader]
    routes: tuple[ModelReach, ...]

    def offered_readers(self, route: ModelReach) -> set[str]:
        """Find registered Readers for this row's offers, excluding direct pins."""
        return {reader_name(offer.instance, offer.credential) for offer in route.offers
                if offer.instance is not None and offer.credential is not None} & self.readers.keys()

    def layer_readers(self, route: ModelReach) -> LayerReach:
        """Bind offered layers to the meters covering this model, keeping layers without meters visible."""
        reach: LayerReach = {}
        for name in self.offered_readers(route):
            reader = self.readers[name]
            for layer in reader.layers:
                reach.setdefault(layer, set())
            for key, meter in reader.meters.items():
                if route.id in meter.models:
                    reach[meter.layer].add((name, key))
        return reach

    @model_validator(mode="after")
    def validate_reach(self) -> Self:
        """Refuse duplicate models and meter scopes not offered by the registered Reader."""
        if len({route.id for route in self.routes}) != len(self.routes):
            raise ValueError("duplicate-model")
        offered: dict[str, set[str]] = {name: set() for name in self.readers}
        for route in self.routes:
            for name in self.offered_readers(route):
                offered[name].add(route.id)
        if any(set(meter.models) - offered[name] for name, reader in self.readers.items() for meter in reader.meters.values()):
            raise ValueError("unknown-model")
        return self

    def collect(self, read: ReadCredential) -> list[ModelCapture]:
        """Run the bound Reader once per credential and retain offers when binding or reading fails."""
        captures: dict[tuple[str, str], Outcome] = {}

        def capture(offer: Offer) -> OfferCapture:
            instance, credential = offer.instance, offer.credential
            if instance is None or credential is None:
                return OfferCapture(offer, MissingReader.NO_COMMAND)
            key = (instance, credential)
            if key not in captures:
                reader = self.readers.get(reader_name(instance, credential))
                captures[key] = (collect_credential(read, instance, credential, reader)
                                 if reader is not None and reader.command is not None else MissingReader.NO_COMMAND)
            return OfferCapture(offer, captures[key])

        return [ModelCapture(route, tuple(map(capture, route.offers))) for route in self.routes]


class UsageManifest(FrozenModel):
    """Parse the packaged helper JSON once at entry to credential collection."""

    pacing: CredentialUsage
