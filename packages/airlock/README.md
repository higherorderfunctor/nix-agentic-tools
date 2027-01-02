# Airlock

<!-- cspell:words netfilter -->

Airlock is a local egress proxy for coding harnesses, built from the in-tree
Rust workspace.

The explicit proxy listens only on IP loopback addresses and detects HTTP/1.1 or
cleartext HTTP/2 prior knowledge on the same port. For destinations selected in
configuration, Airlock intercepts TLS over both HTTP/1.1 and HTTP/2 CONNECT. For
other destinations, it forwards opaque bytes to the requested hostname or IP
address and explicit port. Proxy authentication is not implemented.

Cleartext clients choose HTTP/2 by sending its prior-knowledge preface; HTTP/1.1
clients use the same listener automatically. The proxy listener does not yet
offer TLS or ALPN negotiation. Only explicitly selected CONNECT destinations are
intercepted. Native Claude traffic through `HTTPS_PROXY` has not been validated
to use HTTP/2; the HTTP/2 tests here select it with a prior-knowledge client.

HTTP/1.1 clients can also send absolute-form `http://` proxy requests. Airlock
streams request and response bodies without buffering a complete body, following
redirects, or imposing a response duration limit. It regenerates HTTP framing
and removes hop headers and proxy credentials while preserving destination
authorization. Transfer codings other than a single `chunked` coding are
rejected: requests receive `400` before connecting upstream, and upstream
responses receive `502` before their headers are forwarded. Upstream responses
containing both Transfer-Encoding and Content-Length also receive `502`. HTTP
upgrades are unsupported: `Upgrade` and `Connection` are stripped, so an
opportunistic `Upgrade: h2c` request is forwarded as plain HTTP/1.1; an upstream
`101` receives `502`. Declared request trailers are preserved; declared response
trailers are preserved when the client sends `TE: trailers`.

HTTP/2 on the proxy connection supports CONNECT tunnels and the local health
route; it does not support ordinary HTTP forwarding. HTTP/1.1 forwarding keeps
one upstream connection per downstream connection. Changing authorities releases
the old socket, and downstream termination closes its current socket and
connection task. A client reset cancels the upstream request; a FIN waits for
the response. Requests are not retried.

Origin-form `GET /health` returns `200 OK` with an `ok` body once the listener
is ready. Other origin-form paths return `404`; other methods on `/health`
return `405` with `Allow: GET`. Malformed CONNECT targets return `400`. For
opaque tunnels a failed dial returns `502` and a dial exceeding 10 seconds
returns `504`. Selected CONNECT sends `200` before dialing; a later dial or
handshake failure closes the tunnel without a second response. HTTP forwarding
rejects malformed proxy targets with `400`, HTTP/1.0 proxy requests with `505`,
and upstream setup failures (including timeouts) or upstream request failures
with `502`. Both paths limit an upstream connection attempt to 10 seconds,
including DNS capacity waits and lookup. At most 16 blocking DNS lookups run or
wait in the runtime's blocking queue across CONNECT and HTTP forwarding. A
timed-out lookup retains its slot until the resolver finishes. IP literals
bypass DNS.

```bash
airlock serve                         # 127.0.0.1:8318
airlock serve --listen 127.0.0.1:9000
curl http://127.0.0.1:9000/health
curl --proxy http://127.0.0.1:9000 https://example.com/
curl --proxy http://127.0.0.1:9000 http://example.com/
curl --http2-prior-knowledge http://127.0.0.1:9000/health
```

`airlock serve --config FILE` reads a JSON object such as
`{"listen":{"host":"127.0.0.1","port":9000}}` instead of taking `--listen`.
`listen`, `host`, and `port` are required; unknown fields are rejected. The
[JSON Schema](packages/ai/airlock/config.schema.json) checks only the file’s
shape. The parser also rejects duplicate keys and requires a loopback IP address
with a port. Plain startup needs no CA or runtime directory.

An optional `interception` object takes an absolute `base` (the `AIRLOCK_HOME`
used by `ca init`), an `instance` name and a nonempty `destinations` list such
as `["example.com:443"]`. Startup checks the existing CA before binding. It
never creates or repairs it. Case and a final DNS root dot do not change
selection. Other destinations, including other ports on the same name, still
tunnel opaque bytes.

For a selected CONNECT, client SNI must match the destination. Airlock verifies
the origin using the system trust roots plus any PEM certificates in
`interception.upstream_roots` before it completes client TLS. The client must
trust the instance CA. Inside the tunnel, the client uses HTTP/1.1. Airlock
offers `h2` and `http/1.1` to the origin and streams requests and responses over
one origin connection. Requests for other authorities are refused. Selected
tunnels share a 10-second deadline for both TLS handshakes and origin HTTP
setup. If setup fails after CONNECT was accepted, Airlock closes the tunnel
rather than sending a second HTTP reply.

With an HTTP/2 origin, response trailers reach the HTTP/1.1 client only if the
origin declares them in a `Trailer` header and the client sends `TE: trailers`.
Hyper’s HTTP/1 encoder drops undeclared trailers.

The listen address also accepts IPv6 loopback (`::1` in JSON, `[::1]:9000` on
the CLI) and port `0` to choose a free port. Startup prints the bound address.
The server owns at most 128 accepted connections. Each HTTP/2 connection allows
at most 32 concurrent streams and CONNECT jobs. The connection driver continues
processing reset and flow-control frames while all job slots are occupied. A
connection must deliver its first complete request within 10 seconds, including
the HTTP/2 preface; later HTTP/1 header reads have their own 10-second deadline.
Established tunnels have no lifetime timeout. SIGINT and SIGTERM stop accepting
and allow existing connections up to 3 seconds to finish before closing them.
Runtime teardown has a separate 10-second bound.

## Transparent TLS on Linux

`airlock serve-transparent --config FILE` accepts TCP connections redirected
by Linux netfilter from a workload interface. The client connects to its
destination with ordinary TLS. Airlock checks the TLS name and original
TCP port against the interception selection, confirms the original address
through the gateway resolver, and uses the same TLS and streaming HTTP relay
as selected CONNECT. See [gateway wiring and a namespace smoke test](docs/transparent-tls.md).

## Nix instances

An `ai.airlock.instances.<name>` entry runs `airlock-<name>` on its loopback
port (default 8318) through `ai.services`, on Home Manager and devenv alike. At
startup, the launcher renders the instance port into the JSON config file and
passes its path to `serve --config`. Selecting the instance defaults both
`HTTP_PROXY` and `HTTPS_PROXY` to that listener for supported runtimes. HTTPS
uses CONNECT. Plain HTTP requests are forwarded to their absolute-form
destinations.

```nix
ai.airlock.instances.main = {};
ai.proxy.instance = "main"; # both protocols default to "http://127.0.0.1:8318"
```

Set `settings.interception.destinations` on an instance to enable selection. The
launcher renders its `stateDir` as the CA base and its name as the CA instance.
Before `serve`, the launcher runs `airlock ca init --instance <name>` with
`AIRLOCK_HOME` set to `stateDir`. It creates the private state directories under
the existing backend state root (or under the existing parent for a custom path
outside that root). Missing or unsafe parents stop startup; there is no shared
temporary fallback for the CA. Restarting reuses the CA. Plain instances skip
initialization. Set `settings.interception.upstream_roots` to a store-backed PEM
bundle to trust additional upstream authorities.

See [Network Proxy](../../dev/fragments/ai-proxy/ai-proxy.md) for runtime
selection, protocol defaults and native overrides.

On Home Manager Linux, start and stop the instance with:

```console
$ systemctl --user start airlock-main.service
$ systemctl --user stop airlock-main.service
```

On Home Manager Darwin, the instance is the launchd agent
`org.nix-community.home.airlock-main`, logging to
`~/Library/Logs/ai-service-airlock-main.log`. Restart and stop it with:

```console
$ launchctl kickstart -k gui/$(id -u)/org.nix-community.home.airlock-main
$ launchctl bootout gui/$(id -u)/org.nix-community.home.airlock-main
```

A stopped agent stays stopped until the next Home Manager activation loads it
again, or until you load it yourself:

```console
$ launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.nix-community.home.airlock-main.plist
```

On devenv, use `devenv processes up` and `devenv processes down`. Restart Claude
and other selected runtimes after changing the selection.

### Claude client trust

On either backend, selecting an intercepting Airlock instance via `ai.proxy`
lets the managed Claude launcher trust its public certificate. At service
startup Airlock validates the pair; the service exports only the certificate as
`public-<instance>.pem` in its state directory. Launching the client never runs
`ca init` or `ca check`: both need access to signing material.

The launcher extends the configured native or inherited `NODE_EXTRA_CA_CERTS`
file, retaining the normal TLS roots. It publishes the resulting bundle under
its SHA-256 in `$XDG_RUNTIME_DIR/claude-airlock/`, even with no inherited file.
Bundles are private, reused, and last until the client runtime directory is
removed. A missing publication, unreadable inherited file, or missing private
runtime directory stops launch. Only the launched process tree gets this trust;
no system or user trust store is changed. The CA is not name-constrained.

A Linux launcher with `ai.jail` enabled masks the selected signer's directory
before starting the client. This blocks direct access through that path; it does
not isolate other same-user processes or remove previously inherited open file
descriptors. Without a jail, a client running as the service user can read the
signing key.

## Local CA

`airlock ca init [--instance NAME]` creates an instance's private local CA and
prints its certificate path. Init does not install trust. Each instance,
`default` unless named, has its own runtime directory:

| Path                                   | Contents and creation mode                  |
| -------------------------------------- | ------------------------------------------- |
| `$XDG_RUNTIME_DIR/airlock/<instance>/` | the instance's runtime directory, mode 0700 |
| `…/<instance>/ca.key`                  | the CA's PKCS#8 private key, mode 0600      |
| `…/<instance>/ca.pem`                  | the CA's self-signed certificate, mode 0644 |

A non-empty `AIRLOCK_HOME` overrides `XDG_RUNTIME_DIR`. Init then uses
`$AIRLOCK_HOME/runtime/<instance>/`. `AIRLOCK_HOME` must already exist; init
never creates it. Without either variable, init fails rather than use `/tmp`.

The selected base must be absolute. Init resolves symlinks in the base path and
checks the base and its ancestors. Each must belong to the user or root and deny
group and other write access. Below the base, init checks each directory in
turn: it refuses symlinks, requires user ownership and no group or other access,
and creates missing directories with mode 0700. An exclusive advisory lock on
the instance directory makes concurrent `airlock ca init` runs for that instance
take turns. Init links each finished temporary file into place without
overwriting a file, so a failed write never leaves a partial `ca.key` or
`ca.pem`.

Init validates and reuses an existing pair. It refuses an invalid pair or a lone
`ca.pem`. If init is interrupted after publishing a readable `ca.key` but before
publishing the certificate, the next init replaces that key.

`airlock ca check [--instance NAME]` validates the existing pair and prints the
same certificate path. It never creates directories or repairs missing files.

Airlock protects the key from other local users. The sandbox guards against
processes running as the same user, including the LLM harness.

## Build and validate

From the repository root:

```bash
nix build .#airlock
nix flake check
```

Inside the repository development shell, from `packages/airlock`:

```bash
cargo build --locked
cargo run --locked -- serve --listen 127.0.0.1:0
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

The overlay exposes Airlock as `pkgs.ai.airlock`. The Nix package uses the
repository's locked Rust toolchain. Rust tests cover HTTP forwarding and framing
rejection, bounded shared DNS, authority validation, byte streaming and
half-close in both directions, client cancellation, HTTP/2 multiplexing and flow
control, stream reset isolation, loopback binding, listener limits, header
deadlines, owned tunnel shutdown, local CA validation and CLI signals.
`checks.airlock-package` checks the packaged `--help` and `--version` entry
points.

`checks.airlock-instances` covers module wiring, port and name claims, proxy
registration, selection defaults and overrides, and Claude settings delivery.
`checks.airlock-instance-runtime` requests `/health` from each backend's plain
service and checks that the intercepting launcher keeps the upstream CA bundle
in its closure. The VM check
`./checks/airlock-tests#checks.x86_64-linux.airlock-tests` runs the intercepting
launchers, checks that missing or unsafe CA parents prevent startup, and
verifies that restarting preserves the certificate. Rust protocol tests run
through the package's `doCheck`; the VM runs the cases that need a trusted root.
