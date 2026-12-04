"""Check the catalog builds' installed manifests and exercise capture retention on their CPA routes."""

import json
from datetime import datetime
from pathlib import Path
import re
import sys

sys.path.insert(0, sys.argv[1])
from usage.config import CaptureFailure, CredentialReader, UsageManifest
from cliproxyapi.usage.transport import UnknownBinding
from credential_usage.runner import MissingReader, ReaderSuccess
from credential_usage.transport import RequestFailure


def packaged_manifest(skill: Path) -> str:
    """Follow the same skill-to-wrapper-to-manifest chain as the installed helper."""
    wrapper = re.search(r"`(/nix/store/[^` ]+/bin/delegate-routing-plan) --role", skill.read_text())
    assert wrapper, (skill, "routing skill no longer points at its installed wrapper")
    manifest = re.search(r"--manifest (/nix/store/[^\s]+)", Path(wrapper[1]).read_text())
    assert manifest, (skill, "installed wrapper no longer points at its manifest")
    return Path(manifest[1]).read_text()


def check_collection(raw: str, expected_routes: list[dict[str, object]], gpt: dict[str, object]) -> None:
    """Check scoped meter reach and keep sibling captures and routes when one pin fails."""
    manifest = UsageManifest.model_validate_json(raw)
    # The Reader offers this model, but its API meter covers only test-alpha-1.
    unknown = next(route for route in manifest.pacing.routes if route.id == "test-unknown-1")
    reach = manifest.pacing.layer_readers(unknown)
    assert reach == {"api": set()}, reach
    cases = Path(__file__).with_name("attribution")
    inputs, expected = (json.loads((cases / f"{part}.json").read_text()) for part in ("input", "expected"))
    for name, first in inputs["first"].items():
        calls: list[tuple[str, str, str | None, int, float]] = []

        def read(instance: str, credential: str, reader: CredentialReader):
            calls.append((instance, credential, reader.pin, reader.transport.retries, reader.transport.timeout))
            if first is None:
                if credential == "second":
                    return UnknownBinding.AMBIGUOUS
                raise RequestFailure("private diagnostic")
            identity = first if credential == "first" else inputs["second"]
            stdout = json.dumps({**gpt, **identity})
            return ReaderSuccess(datetime.fromisoformat(inputs["finished"][credential]), stdout)

        results = manifest.pacing.collect(read)
        # Overlapping offers must not trigger extra calls, mix pins, or lose transport settings.
        assert calls == [("test", "second", None, 0, 75), ("test", "first", "account-17", 3, 11)], (name, calls)
        routes = [result.route.model_dump(mode="json") for result in results]
        assert routes == expected_routes, (name, routes)
        outcomes = [[capture.outcome for capture in result.captures] for result in results]
        (second_capture, second_repeat, first_capture, wide), (wide_repeat,), (missing,), (first_repeat,) = outcomes
        assert wide is wide_repeat is MissingReader.NO_COMMAND, (name, wide)
        assert first_repeat is first_capture and second_repeat is second_capture, (name, "offers did not share their capture")
        assert missing is MissingReader.NO_COMMAND, (name, missing)
        if first is None:
            assert first_capture is CaptureFailure.REQUEST, (name, "first", first_capture)
            assert second_capture is UnknownBinding.AMBIGUOUS, (name, "second", second_capture)
        else:
            for credential, outcome, (timestamp, reason) in (
                ("first", first_capture, expected[name]),
                ("second", second_capture, expected["unpinned sibling"]),
            ):
                assert (int(outcome.observed_at.timestamp()), outcome.reason) == (timestamp, reason), (name, credential, outcome)
                wire = {**gpt, **(first if credential == "first" else inputs["second"])}
                actual = outcome.envelope.model_dump(mode="json") if outcome.envelope else None
                assert actual == (wire if reason is None else None), (name, credential, actual)


if __name__ == "__main__":
    expected = json.loads(Path(__file__).with_name("expected.json").read_text())
    cases = ["claude", "claude", "codex", "codex", "direct", "direct"] * 2
    for case, skill in zip(cases, sys.argv[3:], strict=True):
        raw = packaged_manifest(Path(skill))
        shipped = json.loads(raw)
        assert shipped["runtime"] == ("codex" if case == "direct" else case), skill
        assert shipped["pacing"] == expected[case], (case, skill, shipped["pacing"])
        assert "synthetic-private-upstream-" not in raw and "/run/secrets/upstream" not in raw, skill
        if case == "claude":
            pins = {technique["model"]["value"] for route in shipped["routes"] if route["target"] == "claude" for technique in route["techniques"]}
            assert pins == {"solo"}, (skill, pins)
            check_collection(raw, expected[case]["routes"], json.loads(Path(sys.argv[2]).read_bytes()))
    print(f"PASS {len(cases)} packaged credential manifests and capture retention")
