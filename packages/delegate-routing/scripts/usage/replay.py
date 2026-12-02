"""Parse saved captures for the helper, then pass attributed evidence to the pacing builder."""

from credential_usage.envelope import Instant
from credential_usage.transport import FrozenModel

from pacing import PacingEnvelope, build_envelope
from usage.config import UsageManifest
from usage_normalize import Capture, read_capture


class UnregisteredCapture(ValueError):
    """A saved capture names a Reader outside the effective manifest."""


class Replay(FrozenModel, extra="forbid"):
    """Save one evaluation instant and at most one command result per registered Reader."""

    asOf: Instant
    readers: dict[str, Capture]

    def envelope(self, manifest: UsageManifest) -> PacingEnvelope:
        """Build with the effective packaged manifest without contacting its Reader commands."""
        registrations = manifest.pacing.readers
        if self.readers.keys() - registrations.keys():
            raise UnregisteredCapture("capture names an unregistered Reader")
        captures = {name: read_capture(self.readers.get(name), registration)
                    for name, registration in registrations.items()}
        return build_envelope(manifest.pacing, captures, self.asOf)
