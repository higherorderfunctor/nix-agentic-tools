# Transparent TLS

<!-- cspell:words ahostsv cacert conntrack dnat dstnat getent KVM netfilter netns nfproto nft nodad prerouting Seatbelt veth -->

On Linux, route a workload's traffic through a dedicated interface on the
gateway. A TAP for a VM and a veth for a network namespace use the same
prerouting rules. Netfilter redirects selected TCP ports to Airlock and keeps
the original IPv4 or IPv6 destination in conntrack. Airlock can run
unprivileged on a high port.

`airlock serve-transparent --config FILE` uses the same JSON fields and
instance CA as `serve`. Supply an interception selection and a specific
gateway address for `listen.host`. Run a listener per address when serving
both IP families. Airlock accepts only redirected flows with a selected TLS
server name and original TCP port. It checks the original address against
the gateway's DNS result for that name and dials that address. Use a trusted
resolver on the gateway. Workload and gateway DNS need compatible answers.

The client trusts the instance's public CA. It uses HTTP/1.1 inside TLS
and Airlock negotiates HTTP/1.1 or HTTP/2 to the origin. Request and response
bodies use the existing streaming relay. Other TCP protocols, cleartext HTTP,
HTTP/3 over UDP, and connections without a usable TLS server name are outside
this listener's protocol coverage.

## Workload boundary

Keep the CA signing key and any future upstream credentials on the trusted
side. A task can start with just its own loopback. Give tasks that need egress
an interface and a gateway that drops direct forwarding and access to gateway
services by default. Permit only the redirect and any explicitly configured
services, including DNS if needed. Apply the policy to both IP families and
UDP, since Airlock can only decide the fate of flows delivered to it. Use
explicit forwarding for a host-to-workload development port, and explicit
gateway endpoints for workload-to-host access such as hosted MCP. A listener
and its configuration can belong to a single task or profile.

The repository's current `ai.sandboxes` launcher uses Linux KVM and gives
guests no network interface. A future networked profile can attach a TAP
and run Airlock on the Linux host. On macOS, a NixOS VM running under Apple's
Virtualization framework can host the same gateway outside the workload's
network namespace. A native macOS implementation could use
`NETransparentProxyProvider` to receive TCP flows and their destinations.
Seatbelt can contribute process restrictions, while the Network Extension
supplies flow capture.

## Linux smoke test

Use a disposable Linux host with `ip`, `nft`, `curl`, and a direct route
to your TLS origin. This example uses IPv4 and `example.com`. Run
`ca init` as the same user that will run Airlock. Use a trusted
`AIRLOCK_HOME` directory whose ancestors are writable only by root or
that user.

```sh
export AIRLOCK_HOME="$HOME/.airlock-transparent-demo"
mkdir -m 700 "$AIRLOCK_HOME"
airlock ca init
cat > "$AIRLOCK_HOME/gateway.json" <<EOF
{
  "listen": {"host": "192.0.2.1", "port": 8319},
  "interception": {
    "base": "$AIRLOCK_HOME",
    "instance": "default",
    "destinations": ["example.com:443"]
  }
}
EOF

sudo ip netns add airlock-demo
sudo ip link add al-gw type veth peer name al-work
sudo ip link set al-work netns airlock-demo
sudo ip addr add 192.0.2.1/24 dev al-gw
sudo nft -f - <<'EOF'
table inet airlock_demo {
  chain redirect_tls {
    type nat hook prerouting priority dstnat; policy accept;
    iifname "al-gw" meta nfproto ipv4 tcp dport 443 dnat ip to 192.0.2.1:8319
  }
  chain workload_input {
    type filter hook input priority filter; policy accept;
    iifname "al-gw" ct status dnat ip daddr 192.0.2.1 tcp dport 8319 accept
    iifname "al-gw" drop
  }
  chain workload_forward {
    type filter hook forward priority filter; policy accept;
    iifname "al-gw" drop
  }
}
EOF
sudo ip link set al-gw up
sudo ip -n airlock-demo link set lo up
sudo ip -n airlock-demo link set al-work up
sudo ip -n airlock-demo addr add 192.0.2.2/24 dev al-work
sudo ip -n airlock-demo route add default via 192.0.2.1

airlock serve-transparent --config "$AIRLOCK_HOME/gateway.json"
```

From a second terminal, use the certificate path printed by `ca init`
for `--cacert`. Resolve the origin on the gateway so the workload test
needs no DNS access.

```sh
origin="$(getent ahostsv4 example.com | awk 'NR == 1 {print $1}')"
sudo ip netns exec airlock-demo curl --noproxy '*' --max-time 10 \
  --cacert "$HOME/.airlock-transparent-demo/runtime/default/ca.pem" \
  --resolve "example.com:443:$origin" https://example.com/
# This TLS handshake should fail even though it goes to the same address.
sudo ip netns exec airlock-demo curl --noproxy '*' --max-time 10 \
  --cacert "$HOME/.airlock-transparent-demo/runtime/default/ca.pem" \
  --resolve "denied.invalid:443:$origin" https://denied.invalid/
```

Stop Airlock with Ctrl-C. Then remove the test namespace and its firewall table.

```sh
sudo ip netns del airlock-demo
sudo nft delete table inet airlock_demo
```
