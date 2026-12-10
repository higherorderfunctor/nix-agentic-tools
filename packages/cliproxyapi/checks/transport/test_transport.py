"""Compare offline CPA request traces and direct HTTP calls to their expected wire contracts."""

import json
from pathlib import Path
from socket import socketpair
import sys
from threading import Event, Thread
import time
import unittest
from typing import NamedTuple
from unittest.mock import ANY, patch

from pydantic import BaseModel, HttpUrl, JsonValue, SecretStr
from urllib3.response import HTTPResponse

HERE = Path(__file__).resolve().parent
CASES = HERE / "cases" / "binding"
sys.path.insert(0, str(HERE))
packages = HERE.parents[1].parent
# A checkout run imports both owners' sources; the Nix check imports the installed modules.
# `cliproxyapi` is a namespace package, so its root is the repository's packages directory.
if (packages / "credential-usage" / "python").is_dir():
    sys.path[:0] = [str(packages / "credential-usage" / "python"), str(packages)]

from mock import RecordingTransport
from cliproxyapi.usage.transport import CpaBinding, CpaInstance, CpaTransport, UnknownBinding
from credential_usage.transport import DirectHttp, HttpPolicy, HttpRequest, RequestFailure


class Case(NamedTuple):
    """Choose a credential and replay the ordered management replies for this case."""

    provider: str | None
    discover_keys: bool
    pin: str | None
    replies: list[str]
    request: str = "usage"


class Fixture(BaseModel):
    """The shared fixture supplies an instance, vendor request and named CPA responses."""

    instance: HttpUrl
    direct: dict[str, str]
    discovery_base: HttpUrl
    requests: dict[str, HttpRequest]
    surfaces: tuple[str, ...]
    replies: dict[str, tuple[int, JsonValue]]
    cases: dict[str, Case]


fixture = Fixture.model_validate_json((CASES / "input.json").read_bytes())
expected = json.loads((CASES / "expected.json").read_bytes())


class TransportTests(unittest.TestCase):
    def test_cpa_binds_one_credential(self) -> None:
        """Compare each complete request and outcome, including refused and failed calls."""
        requests = {
            key: expected["request_defaults"] | value
            for key, value in expected["requests"].items()
        }
        self.assertEqual(set(fixture.cases), set(expected["cases"]))
        for name, case in fixture.cases.items():
            with self.subTest(behavior=name):
                mock = RecordingTransport(fixture.replies[key] for key in case.replies)
                instance = CpaInstance(fixture.instance, mock)
                try:
                    binding = instance.bind(
                        discovery_base=fixture.discovery_base,
                        provider=case.provider,
                        surfaces=fixture.surfaces if case.discover_keys else None,
                        pin=case.pin,
                    )
                    outcome = (
                        binding.value
                        if isinstance(binding, UnknownBinding)
                        else binding.request(fixture.requests[case.request]).model_dump()
                    )
                except RequestFailure as error:
                    outcome = str(error)
                calls, result = expected["cases"][name]
                self.assertEqual(mock.requests, [requests[key] for key in calls])
                self.assertEqual(
                    outcome, expected["success"] if result == "success" else result
                )

    def test_pinned_login_carries_only_its_safe_account_id(self) -> None:
        login = {"provider": "codex", "account_type": "oauth", "auth_index": "selected"}
        other = login | {"auth_index": "other", "id_token": {"chatgpt_account_id": "fake-other"}}
        for token, want in (
            ({"chatgpt_account_id": "fake-selected"}, "fake-selected"), ({}, None), ("not-an-object", None),
            ({"chatgpt_account_id": 1}, None), ({"chatgpt_account_id": "a\nb"}, None),
        ):
            with self.subTest(token=token):
                files = [other, login | {"id_token": token}]
                mock = RecordingTransport(iter([(200, {"files": files})]))
                instance = CpaInstance(fixture.instance, mock)
                bound = instance.bind(fixture.discovery_base, provider="codex", pin="selected")
                self.assertIsInstance(bound, CpaTransport)
                self.assertEqual(bound.account_id, want)
                self.assertNotIn("fake-selected", repr(bound))

    def test_same_status_names_the_failing_boundary_without_the_body(self) -> None:
        for source, reply in (("management", (401, "private")), ("vendor", (200, {"status_code": 401, "body": "private"}))):
            with self.subTest(source=source):
                instance = CpaInstance(fixture.instance, RecordingTransport(iter([reply])))
                bound = CpaTransport(instance, fixture.discovery_base, "selected")
                with self.assertRaisesRegex(RequestFailure, "^HTTP 401$") as failure:
                    bound.request(fixture.requests["usage"])
                self.assertEqual(failure.exception.safe_message(), f"{source} HTTP 401")

    def test_collection_only_treats_management_404_as_absent(self) -> None:
        mock = RecordingTransport(iter([(404, "absent"), (403, "denied")]))
        instance = CpaInstance(fixture.instance, mock)
        self.assertIsNone(instance.key_collection("codex"))
        with self.assertRaisesRegex(RequestFailure, "^HTTP 403$"):
            instance.key_collection("codex")
        with patch.object(mock, "request", side_effect=RequestFailure("HTTP 404", 404, source="vendor")):
            with self.assertRaisesRegex(RequestFailure, "^HTTP 404$"):
                instance.key_collection("codex")

    def test_optional_key_file_trimming_only_removes_terminal_lfs(self) -> None:
        config = CpaBinding(endpoint=fixture.instance, managementKeyFile="unused")
        for raw in (b"\n\n", b"fake\nkey\n", b"fake\r\n"):
            with self.subTest(raw=raw), patch.object(Path, "read_bytes", return_value=raw):
                with self.assertRaisesRegex(RequestFailure, "^invalid management key file$"):
                    config.instance(strip_trailing_lfs=True)
        with patch.object(Path, "read_bytes", return_value=b"fake-key\n\n"):
            with self.assertRaisesRegex(RequestFailure, "^invalid management key file$"):
                config.instance()
            with patch("urllib3.request", return_value=HTTPResponse(status=200, body=b"ok")) as send:
                config.instance(strip_trailing_lfs=True).call("collection")
                self.assertEqual(send.call_args.kwargs["headers"]["Authorization"], "Bearer fake-key")

    def test_standalone_deadline_bounds_a_slow_drip_and_refreshes_per_call(self) -> None:
        config = CpaBinding(endpoint=fixture.instance, managementKeyFile="unused", policy=HttpPolicy(timeout=0.1))
        with patch.object(Path, "read_bytes", return_value=b"fake-key"):
            default = config.instance()
            instance = config.instance(bound_standalone_calls=True)
            with patch("time.monotonic", return_value=5):
                short = config.instance(deadline=5.25, bound_standalone_calls=True)
                with patch("urllib3.request") as send, self.assertRaisesRegex(RequestFailure, "deadline passed"):
                    short.call("inside-print-margin")
                send.assert_not_called()

        # Feed the actual HTTP parser through a local socket pair, without DNS or a listener.
        for binding in (instance, default):
            client, server = socketpair()
            with self.subTest(bounded=binding is instance), client, server:
                client.settimeout(0.1)
                final_byte = Event()

                def drip() -> None:
                    server.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\n")
                    for _ in range(11):
                        server.sendall(b"x")
                        time.sleep(0.02)
                    final_byte.set()
                    server.sendall(b"x")

                writer = Thread(target=drip)
                writer.start()
                try:
                    with patch("urllib3.connection.HTTPConnection._new_conn", return_value=client):
                        if binding is instance:
                            with self.assertRaisesRegex(RequestFailure, "^HTTP request deadline passed$"):
                                binding.call("slow")
                            self.assertFalse(final_byte.is_set(), "caller waited for the entire body")
                        else:
                            self.assertEqual(binding.call("slow").body, "x" * 12)
                finally:
                    writer.join()
        with patch("urllib3.request", return_value=HTTPResponse(status=200, body=b"fresh")):
            self.assertEqual(instance.call("next").body, "fresh")

    def test_direct_http_binds_the_token_and_owns_network_retries(self) -> None:
        """Check the direct authorization, network policy and refusal to cross origins."""
        request = fixture.requests["usage"]
        policy = HttpPolicy(timeout=3, retries=2)
        client = DirectHttp(request.url, SecretStr("local-only"), policy)
        reply = HTTPResponse(status=201, body=b"usage")
        with patch("urllib3.request", return_value=reply) as send:
            result = client.request(request)
            self.assertEqual(result.model_dump(), {"status_code": 201, "body": "usage"})
            with self.assertRaisesRegex(RequestFailure, "origin mismatch"):
                client.request(fixture.requests["elsewhere"])
            send.assert_called_once_with(
                "POST",
                "https://vendor.test/usage",
                headers={"Accept": "text/plain", "Authorization": "Bearer local-only"},
                body="query",
                timeout=3,
                redirect=False,
                retries=ANY,
            )
            self.assertEqual(send.call_args.kwargs["retries"].total, 2)
            send.return_value = HTTPResponse(status=503, body=b"local-only")
            with self.assertRaisesRegex(RequestFailure, "^HTTP 503$"):
                client.request(request)
            name = "private network exception"
            send.side_effect = OSError(fixture.direct[name])
            with self.assertRaises(RequestFailure) as failure:
                client.request(request)
            self.assertEqual(str(failure.exception), expected["direct"][name])


if __name__ == "__main__":
    unittest.main()
