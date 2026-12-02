"""Collect one manifest row per canonical model, including concrete direct pins.

Each row retains the layers registered on its CPA credentials and each offer's served spelling.
All offers of that credential share its capture, including a binding failure.
"""

from collections.abc import Callable
from dataclasses import dataclass
from enum import Enum

from cliproxyapi.usage.transport import UnknownBinding
from credential_usage.runner import MissingReader, ReaderCapture, ReaderFailure, ReaderSuccess
from credential_usage.transport import FrozenModel, HttpPolicy, RequestFailure
from usage_normalize import CaptureEvidence, attributed_capture

from .scope import Nonempty, Registration


class CredentialReader(Registration):
    """The collector passes the selected command, account and HTTP options to the Reader."""

    command: Nonempty | None
    transport: HttpPolicy


class Offer(FrozenModel, extra="forbid"):
    """A served spelling and the CPA identity to bind, or null for a direct launch."""

    credential: Nonempty | None
    instance: Nonempty | None
    model: Nonempty


class ModelReach(FrozenModel, extra="forbid"):
    """One canonical launch and the distinct layers its offers can draw from."""

    id: Nonempty
    layers: tuple[Nonempty, ...]
    maker: Nonempty | None
    offers: tuple[Offer, ...]
    runtime: Nonempty


class CaptureFailure(Enum):
    """An HTTP failure keeps the offer available without exposing a response body."""

    REQUEST = "Reader request failed"


Outcome = CaptureEvidence | ReaderFailure | MissingReader | UnknownBinding | CaptureFailure
ReadCredential = Callable[[str, str, CredentialReader], ReaderCapture | UnknownBinding]


def collect_credential(
    read: ReadCredential, instance: str, credential: str, reader: CredentialReader
) -> Outcome:
    """Attribute one successful capture before sharing its evidence with a credential's routes."""
    try:
        capture = read(instance, credential, reader)
    except RequestFailure:
        return CaptureFailure.REQUEST
    if isinstance(capture, ReaderSuccess):
        return attributed_capture(capture.stdout, reader, int(capture.completed_at.timestamp()))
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


class CredentialUsage(FrozenModel):
    """Join the manifest's CPA offers to the Reader registered for that instance and credential."""

    readers: dict[str, CredentialReader]
    routes: tuple[ModelReach, ...]

    def collect(self, read: ReadCredential) -> list[ModelCapture]:
        """Run the bound Reader once per credential and retain offers when binding or reading fails."""
        captures: dict[tuple[str, str], Outcome] = {}

        def capture(offer: Offer) -> OfferCapture:
            instance, credential = offer.instance, offer.credential
            if instance is None or credential is None:
                return OfferCapture(offer, MissingReader.NO_COMMAND)
            key = (instance, credential)
            if key not in captures:
                reader = self.readers.get(f"{instance}/{credential}")
                captures[key] = (collect_credential(read, instance, credential, reader)
                                 if reader is not None and reader.command is not None else MissingReader.NO_COMMAND)
            return OfferCapture(offer, captures[key])

        return [ModelCapture(route, tuple(map(capture, route.offers))) for route in self.routes]


class UsageManifest(FrozenModel):
    """Parse the packaged helper JSON once at entry to credential collection."""

    pacing: CredentialUsage
