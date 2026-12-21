#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unset SINGBOX_CONFIG_FILE SOCKS_SERVER SOCKS_PORT SOCKS_USERNAME SOCKS_PASSWORD DIRECT_TCP_ENDPOINTS
cp "$root/config.json" "$work/source.json"

render() {
  sh "$root/render_config.sh" "${1:-$root/config.json}" "$work/config.json"
}
expect_failure() {
  if render "${2-}" > "$work/stdout" 2> "$work/stderr"; then
    echo "Expected configuration rejection: $1" >&2
    exit 1
  fi
  grep -F "$1" "$work/stderr" >/dev/null
}

expect_failure 'Missing environment variable: SOCKS_SERVER'
export SOCKS_SERVER=192.0.2.10
render
jq -e '.outbounds[0] | .server == "192.0.2.10" and .server_port == 1080 and
       .network == "tcp" and (has("username") | not) and (has("password") | not)' \
  "$work/config.json" >/dev/null
test "$(cat "$work/socks-endpoints.nft")" = '192.0.2.10 . 1080'
test -z "$(cat "$work/direct-tcp-endpoints.nft")"

export DIRECT_TCP_ENDPOINTS='198.51.100.20:2224, 198.51.100.20:2223,198.51.100.20:2223'
render
test "$(cat "$work/direct-tcp-endpoints.nft")" = '198.51.100.20 . 2223, 198.51.100.20 . 2224'
jq -e 'has("direct_tcp_endpoints") | not' "$work/config.json" >/dev/null

for invalid in 'worker.example:2223' '198.51.100.256:2223' '2001:db8::1:2223' \
               '198.51.100.20:2223,' '198.51.100.20:2223; counter accept'; do
  export DIRECT_TCP_ENDPOINTS="$invalid"
  expect_failure 'DIRECT_TCP_ENDPOINTS must contain comma-separated IPv4:port pairs'
done
for invalid in '198.51.100.20:0' '198.51.100.20:65536'; do
  export DIRECT_TCP_ENDPOINTS="$invalid"
  expect_failure 'DIRECT_TCP_ENDPOINTS ports must be in 1..65535'
done
export DIRECT_TCP_ENDPOINTS=198.18.0.2:2223
expect_failure 'TUN subnet overlaps DIRECT_TCP_ENDPOINTS address'
unset DIRECT_TCP_ENDPOINTS
render
test -z "$(cat "$work/direct-tcp-endpoints.nft")"

export SOCKS_PORT=12345 SOCKS_USERNAME=user
export SOCKS_PASSWORD='quotes" backslash\ literal${UNCHANGED}'
render
jq -e '.outbounds[0] | .server_port == 12345 and .username == env.SOCKS_USERNAME
       and .password == env.SOCKS_PASSWORD' "$work/config.json" >/dev/null

export SOCKS_PORT='1080; invalid'
expect_failure 'Port variables must contain decimal integers'
export SOCKS_PORT=65536
expect_failure 'SOCKS server_port must be an integer'
export SOCKS_PORT=1080 SOCKS_SERVER='192.0.2.10; invalid'
expect_failure 'Each SOCKS server must be an IPv4 literal'
export SOCKS_SERVER=198.18.0.2
expect_failure 'TUN subnet overlaps SOCKS endpoint'
export SOCKS_SERVER=192.0.2.10 SOCKS_PASSWORD=''
expect_failure 'Set both SOCKS username and password'
unset SOCKS_USERNAME SOCKS_PASSWORD

export DIRECT_TCP_ENDPOINTS=198.51.100.30:22
for mark in 3 '"0x00000003"' '"0X00000003"' '"3"'; do
  jq --argjson mark "$mark" '
    .outbounds += [{type:"direct", tag:"ssh-direct", routing_mark:$mark}] |
    .route.rules += [
      {action:"route", network:"tcp", ip_cidr:["198.51.100.20/32"],
       port:[2223,2224], outbound:"ssh-direct"}
    ]' "$root/config.json" > "$work/routed.json"
  render "$work/routed.json"
  test "$(cat "$work/direct-tcp-endpoints.nft")" = '198.51.100.30 . 22'
  test "$(cat "$work/routed-direct-tcp-endpoints.nft")" = '198.51.100.20 . 2223, 198.51.100.20 . 2224'
done
jq '.route.rules[-1].ip_cidr = ["198.51.100.0/24"]' "$work/routed.json" > "$work/invalid-direct.json"
expect_failure 'Marked direct rules require IPv4 addresses or /32 CIDRs' "$work/invalid-direct.json"
unset DIRECT_TCP_ENDPOINTS

# Only marked WireGuard peers grant UDP transport. Do not copy tunnel
# destinations, key material, duplicate pairs or unrelated endpoint types.
test -z "$(cat "$work/wireguard-udp-endpoints.nft")"
export WG_PEER=203.0.113.1 WG_PORT=51820
jq '.endpoints = [
  {type:"wireguard", routing_mark:3, system:false, peers:[
    {address:"${WG_PEER}", port:"${WG_PORT}", allowed_ips:["192.0.2.0/24"]},
    {address:"203.0.113.1", port:51820}]},
  {type:"wireguard", routing_mark:"0x3", peers:[{address:"203.0.113.2", port:1234}]},
  {type:"other", peers:[{address:"203.0.113.3", port:5555}]}
]' "$root/config.json" > "$work/wg.json"
render "$work/wg.json"
test "$(cat "$work/wireguard-udp-endpoints.nft")" = '203.0.113.1 . 51820, 203.0.113.2 . 1234'
jq -e '.endpoints[0].peers[0].port == 51820 and (has("wireguard_udp_endpoints") | not)' \
  "$work/config.json" >/dev/null
for invalid in 'peer.example' '::1' '203.0.113.256' '203.0.113.0/24' '203.0.113.1; accept'; do
  WG_PEER="$invalid" expect_failure 'WireGuard peer address must be an IPv4 literal' "$work/wg.json"
done
WG_PEER=198.18.0.2 expect_failure 'TUN subnet overlaps WireGuard peer' "$work/wg.json"
for invalid in 0 65536; do
  WG_PORT="$invalid" expect_failure 'WireGuard peer port must be an integer' "$work/wg.json"
done
for edit in 'del(.routing_mark)' '.routing_mark = 1' '.peers = []' \
            '.system = true' '.detour = "proxy"' 'del(.peers[0].port)' '.peers[0].port = 1.5'; do
  jq ".endpoints[0] |= ($edit)" "$work/wg.json" > "$work/wg-invalid.json"
  expect_failure 'WireGuard' "$work/wg-invalid.json"
done
unset WG_PEER WG_PORT
render
test -z "$(cat "$work/wireguard-udp-endpoints.nft")"

# Revoke old direct and WireGuard permissions even when startup fails.
mkdir "$work/bin"
cat > "$work/bin/nft" <<'EOF'
#!/bin/sh
case "$1:$2" in
  list:set) exit 0 ;;
  -f:-) cat >> "$TEST_NFT_BATCHES" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/nft"
sed -e 's|/run/sing-box|${TEST_RUNTIME}|g' \
    -e 's|^/render_config.sh$|sh "$TEST_RENDERER" "$TEST_CONFIG" "$TEST_RUNTIME/config.json"|' \
    "$root/entrypoint.sh" > "$work/entrypoint.sh"
if PATH="$work/bin:$PATH" TEST_RUNTIME="$work/runtime" TEST_RENDERER="$root/render_config.sh" \
   TEST_CONFIG="$root/config.json" TEST_NFT_BATCHES="$work/nft-batches" \
   DIRECT_TCP_ENDPOINTS=198.51.100.20:65536 sh "$work/entrypoint.sh" \
   > "$work/stdout" 2> "$work/stderr"; then
  echo 'Expected invalid reload to fail' >&2
  exit 1
fi
grep -F 'DIRECT_TCP_ENDPOINTS ports must be in 1..65535' "$work/stderr" >/dev/null
printf '%s\n' 'flush set inet proxy_guard direct_tcp_endpoints' \
  'flush set inet proxy_guard routed_direct_tcp_endpoints' \
  'flush set inet proxy_guard wireguard_udp_endpoints' > "$work/expected-batches"
cmp "$work/expected-batches" "$work/nft-batches"

# Generate the nft batch using stubs only. Stop before any policy routing.
sed '/^echo "\[guard\] Installing policy routing/,$d' "$work/entrypoint.sh" > "$work/guard.sh"
grep -q '^ip ' "$work/guard.sh" && exit 1
printf '%s\n' '#!/bin/sh' 'test "$1" = check' > "$work/bin/sing-box"
chmod +x "$work/bin/sing-box"
PATH="$work/bin:$PATH" TEST_RUNTIME="$work/runtime" TEST_RENDERER="$root/render_config.sh" \
  TEST_CONFIG="$work/wg.json" TEST_NFT_BATCHES="$work/guard-batches" \
  WG_PEER=203.0.113.1 WG_PORT=51820 sh "$work/guard.sh" >/dev/null
grep -F 'elements = { 203.0.113.1 . 51820, 203.0.113.2 . 1234 };' "$work/guard-batches" >/dev/null
grep -F 'meta mark 0x3 ip daddr . udp dport @wireguard_udp_endpoints counter accept' \
  "$work/guard-batches" >/dev/null

# A complete custom config works without the bundled config's variables.
jq '.outbounds[0].server = "192.0.2.20" |
    .outbounds[0].server_port = 2080 |
    .outbounds[0] |= del(.username, .password)' "$root/config.json" > "$work/custom.json"
unset SOCKS_SERVER
SINGBOX_CONFIG_FILE="$work/custom.json" sh "$root/render_config.sh" '' "$work/custom-rendered.json"
jq -e '.outbounds[0].server == "192.0.2.20" and .outbounds[0].server_port == 2080' \
  "$work/custom-rendered.json" >/dev/null

# Read-only source config is never rewritten.
cmp "$root/config.json" "$work/source.json" >/dev/null
printf '%s\n' 'Configuration renderer checks passed'
