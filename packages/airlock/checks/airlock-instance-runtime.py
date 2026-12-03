# cspell:words pkeyopt paramgen
"""Check service wiring through each backend's generated outer launcher."""

import hashlib
import http.client
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def assert_launcher_serves_config(backend, launcher, listen, expected_config):
    """Run launcher; assert its argv uses serve --config, that file holds listen (the expected address), /health answers there, and it shuts down."""
    with tempfile.TemporaryDirectory(prefix="airlock-launcher-") as directory:
        environment = os.environ | {"XDG_RUNTIME_DIR": directory}
        with (Path(directory) / "output").open("w+") as output:
            child = subprocess.Popen([launcher], env=environment, stdout=output, stderr=output)
            try:
                deadline = time.monotonic() + 10
                while True:
                    assert child.poll() is None, f"{backend} service exited before readiness"
                    connection = http.client.HTTPConnection(listen["host"], listen["port"], timeout=0.5)
                    try:
                        connection.request("GET", "/health")
                        response = connection.getresponse()
                        assert response.status == 200, (backend, response.status)
                        body = response.read()
                        assert body == b"ok\n", (backend, body)
                        argv = Path(f"/proc/{child.pid}/cmdline").read_bytes().split(b"\0")
                        assert argv[1:-2] == [b"serve", b"--config"], (backend, argv)
                        config = Path(os.fsdecode(argv[-2]))
                        assert json.loads(config.read_text()) == expected_config, (backend, config)
                        break
                    except OSError:
                        assert time.monotonic() < deadline, f"{backend} service readiness timed out"
                        time.sleep(0.02)
                    finally:
                        connection.close()
            except BaseException:
                output.seek(0)
                sys.stderr.write(output.read())
                raise
            finally:
                child.terminate()
                try:
                    child.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
                    raise
            assert child.returncode == 0, (backend, child.returncode)


def client_trust(runtime, ambient_client, native_client, certificate, native_ca, openssl, overrides):
    """Check bundle contents, reuse, repair and cleanup through the installed launchers."""
    inherited = runtime / "ambient.pem"
    subprocess.run([openssl, "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-nodes", "-subj", "/CN=Ambient Test Root", "-keyout", os.devnull, "-out", inherited], check=True)
    env = os.environ | {"XDG_RUNTIME_DIR": str(runtime), "NODE_EXTRA_CA_CERTS": str(inherited)}
    def command(launcher, arg):
        return [BASH, "-c", 'exec 9>&1; exec "$@"', "probe", launcher, arg]

    for launcher, prefix, arg in [(ambient_client, inherited.read_bytes(), "two words"), (native_client, Path(native_ca).read_bytes(), "signal")]:
        # Pass an inherited descriptor and compare the process identity across exec.
        # Bash opens fd 9 in the child; neither the wrapper nor the probe owns it.
        for attempt in range(3):
            child = subprocess.Popen(command(launcher, arg), env=env, stdout=subprocess.PIPE, text=True)
            out, _ = child.communicate(timeout=10)
            assert child.returncode == (-signal.SIGTERM if arg == "signal" else 42), child.returncode
            pid, bundle, seen = out.splitlines()
            assert int(pid) == child.pid and seen == arg
            expected = prefix + b"\n" + certificate
            path = runtime / "claude-airlock" / (hashlib.sha256(expected).hexdigest() + ".pem")
            assert Path(bundle) == path and path.read_bytes() == expected
            assert path.stat().st_mode & 0o777 == 0o600
            if attempt == 0:
                path.chmod(0o644)  # matching bytes alone must not permit reuse
            elif attempt == 1:
                path.unlink()
                path.mkdir()  # an empty directory must not block publication
    outside = f"{path.parent}/../{inherited.name}"
    for launcher in overrides:
        for source, expected_env in [(f"{runtime}/./claude-airlock/{path.name}", "unset"), (outside, outside)]:
            result = subprocess.run([launcher, "env"], env=env | {"NODE_EXTRA_CA_CERTS": str(source)}, capture_output=True, text=True, check=True, timeout=10)
            assert result.stdout.splitlines() == [expected_env], result
    assert len(list((runtime / "claude-airlock").iterdir())) == 2
    inherited.unlink()
    rejected = subprocess.run(command(ambient_client, "refuse"), env=env, capture_output=True, timeout=10)
    assert rejected.returncode != 0 and not rejected.stdout and os.fsencode(inherited) in rejected.stderr


if __name__ == "__main__":
    mode, backend, parent, endpoint, config, launcher, *clients = sys.argv[1:]
    host, port = endpoint.rsplit(":", 1)
    listen = {"host": host, "port": int(port)}
    parent = Path(parent)
    home = parent / "state"
    expected_config = json.loads(config)
    assert expected_config["listen"] == listen
    assert not parent.exists(), f"fixture already exists: {parent}"
    try:
        if mode == "plain":
            assert expected_config == {"listen": listen}
            parent.mkdir(mode=0o700)
            assert_launcher_serves_config(backend, launcher, listen, expected_config)
            assert not (home / "runtime").exists(), "plain service initialized a CA"
            sys.exit(0)

        assert mode == "intercepting", mode
        ambient_client, native_client, jailed_client, native_ca, openssl, BASH, native_override, shared_override = clients
        for missing in [True, False]:
            if not missing:
                parent.mkdir()
                parent.chmod(0o1777)
            with tempfile.TemporaryDirectory() as runtime:
                failed = subprocess.run(
                    [launcher], env=os.environ | {"XDG_RUNTIME_DIR": runtime},
                    capture_output=True, text=True, timeout=10,
                )
            assert failed.returncode and str(parent) in failed.stderr, failed
            assert not home.exists(), "an unsafe or missing parent was used to create state"

        parent.chmod(0o700)
        assert_launcher_serves_config(backend, launcher, listen, expected_config)
        ca = home / "runtime/main"
        cert = (ca / "ca.pem").read_bytes()
        public = home / "public-main.pem"
        published = public.read_bytes()
        assert published.splitlines() == cert.splitlines() and b"PRIVATE KEY" not in published
        # The wrapper consumes only the publication, not even the source certificate.
        with tempfile.TemporaryDirectory() as runtime:
            env = os.environ | {"XDG_RUNTIME_DIR": runtime, "NODE_EXTRA_CA_CERTS": ""}
            assert (ca / "ca.key").is_file(), "missing signer before jailed launch"
            subprocess.run([jailed_client, "jail", str(ca / "ca.key")], env=env, check=True, timeout=10)
        ca.rename(home / "hidden-signer")
        with tempfile.TemporaryDirectory() as runtime:
            client_trust(Path(runtime), ambient_client, native_client, published, native_ca, openssl, [native_override, shared_override])
            denied = subprocess.run([jailed_client, "jail", str(ca / "ca.key")], env=os.environ | {"XDG_RUNTIME_DIR": runtime}, capture_output=True, timeout=10)
            assert denied.returncode != 0 and os.fsencode(ca) in denied.stderr, denied
        (home / "hidden-signer").rename(ca)
        assert_launcher_serves_config(backend, launcher, listen, expected_config)
        assert (ca / "ca.pem").read_bytes() == cert, "restart replaced the CA"
    finally:
        if parent.exists():
            shutil.rmtree(parent)
