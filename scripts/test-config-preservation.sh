#!/bin/sh
set -eu

repo_dir="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
config_dir="$test_dir/config"
runtime_dir="$test_dir/runtime"
trap 'chmod -R u+w "$test_dir" 2>/dev/null || true; rm -rf "$test_dir"' EXIT

mkdir -p "$config_dir" "$runtime_dir"

# Load the startup functions without running main.
sed '$d' "$repo_dir/entrypoint.sh" > "$test_dir/functions.sh"
. "$test_dir/functions.sh"
cp "$repo_dir/clash/base.yaml" "$config_dir/base.yaml"

CLASH_CONFIG_DIR="$config_dir"
CLASH_RUNTIME_DIR="$runtime_dir"
FAKE_CIDR="198.19.0.0/16"
CLASH_WEB_PORT="9090"
CLASH_WEB_PASSWORD=""
SUBURL="https://example.com/sub"
LOG_LEVEL="info"
# Startup must leave subscription downloads to the node provider.
curl() {
    touch "$test_dir/subscription-download-attempted"
    return 1
}
generate_clash_config
grep -q 'name: "Proxy"' "$runtime_dir/clash.yaml"
grep -q 'ipv6: false' "$runtime_dir/clash.yaml"
grep -q 'mtu: 1400' "$runtime_dir/clash.yaml"
grep -q 'store-selected: false' "$runtime_dir/clash.yaml"
grep -q 'store-fake-ip: false' "$runtime_dir/clash.yaml"
grep -q 'exclude-type: "easytier|tailscale"' "$runtime_dir/clash.yaml"
grep -q 'GEOIP,PRIVATE,DIRECT,no-resolve' "$runtime_dir/clash.yaml"
grep -q 'GEOIP,CN,DIRECT,no-resolve' "$runtime_dir/clash.yaml"
grep -q 'MATCH,Proxy' "$runtime_dir/clash.yaml"
grep -q 'url: https://example.com/sub' "$runtime_dir/clash.yaml"
grep -q 'DOMAIN-SUFFIX,example.com,DIRECT' "$runtime_dir/clash.yaml"
test ! -e "$config_dir/clash.yaml"
test ! -e "$test_dir/subscription-download-attempted"

cat > "$runtime_dir/clash.yaml" <<'EOF'
proxy-groups:
  - name: Custom
    type: select
    proxies: [DIRECT]
rules:
  - "DOMAIN,example.org,Custom"
  - "MATCH,DIRECT"
EOF

generate_clash_config
grep -q 'name: Custom' "$runtime_dir/clash.yaml"
grep -q 'DOMAIN,example.org,Custom' "$runtime_dir/clash.yaml"
grep -q 'external-controller: 0.0.0.0:9090' "$runtime_dir/clash.yaml"
grep -q 'fake-ip-range: 198.19.0.0/16' "$runtime_dir/clash.yaml"
! grep -q 'name: "Proxy"' "$runtime_dir/clash.yaml"
! grep -q 'GEOIP,CN,DIRECT' "$runtime_dir/clash.yaml"
test ! -e "$config_dir/clash.yaml"
test ! -e "$test_dir/subscription-download-attempted"
