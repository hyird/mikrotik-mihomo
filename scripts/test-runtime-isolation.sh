#!/bin/sh
set -eu

repo_dir="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
config_dir="$test_dir/etc-mihomo"
runtime_dir="$test_dir/run-mihomo"
trap 'chmod -R u+w "$test_dir" 2>/dev/null || true; rm -rf "$test_dir"' EXIT

mkdir -p "$config_dir/ui/xd/_nuxt" "$runtime_dir"
cp "$repo_dir/clash/base.yaml" "$config_dir/base.yaml"
printf 'mmdb-data' > "$config_dir/country.mmdb"
ln -sf country.mmdb "$config_dir/Country.mmdb"
printf '<html></html>' > "$config_dir/ui/xd/index.html"
printf 'asset' > "$config_dir/ui/xd/_nuxt/app.js"
printf '' > "$config_dir/ui/xd/.nojekyll"
printf 'orig-config' > "$config_dir/ui/xd/config.js"
cat > "$config_dir/clash.yaml" <<'EOF'
proxy-groups:
  - name: MountedCustom
    type: select
    proxies: [DIRECT]
rules:
  - "DOMAIN,mounted.example,MountedCustom"
  - "MATCH,DIRECT"
EOF

# Enforce read-only config_dir to prove zero writes hit static/NAND storage.
chmod -R a-w "$config_dir"

sed '$d' "$repo_dir/entrypoint.sh" > "$test_dir/functions.sh"
. "$test_dir/functions.sh"

CLASH_CONFIG_DIR="$config_dir"
CLASH_RUNTIME_DIR="$runtime_dir"
FAKE_CIDR="198.18.0.0/16"
CLASH_WEB_PORT="80"
CLASH_WEB_PASSWORD=""
DEFAULT_BACKEND_URL="http://172.16.0.101"
SUBURL="https://example.com/sub"
LOG_LEVEL="error"

# Run twice to verify idempotency of symlink and file generation.
prepare_runtime
configure_web_ui
generate_clash_config

prepare_runtime
configure_web_ui
generate_clash_config

test "$TMPDIR" = "$runtime_dir/tmp"
test -d "$runtime_dir/tmp"
test -d "$runtime_dir/proxies"
test -L "$runtime_dir/country.mmdb"
test -L "$runtime_dir/Country.mmdb"
test "$(cat "$runtime_dir/Country.mmdb")" = "mmdb-data"
test -L "$runtime_dir/ui/xd/index.html"
test -L "$runtime_dir/ui/xd/_nuxt"
test -L "$runtime_dir/ui/xd/.nojekyll"
test "$(cat "$runtime_dir/ui/xd/_nuxt/app.js")" = "asset"
test ! -L "$runtime_dir/ui/xd/config.js"
grep -q 'defaultBackendURL: "http://172.16.0.101"' "$runtime_dir/ui/xd/config.js"
# Original config.js in read-only config_dir must remain untouched.
test "$(cat "$config_dir/ui/xd/config.js")" = "orig-config"

# Generated clash.yaml lives in runtime_dir and preserves mounted custom rules.
test -f "$runtime_dir/clash.yaml"
grep -q 'name: MountedCustom' "$runtime_dir/clash.yaml"
grep -q 'DOMAIN,mounted.example,MountedCustom' "$runtime_dir/clash.yaml"
grep -q 'store-selected: false' "$runtime_dir/clash.yaml"
grep -q 'store-fake-ip: false' "$runtime_dir/clash.yaml"

# Verify start_clash passes runtime_dir as -d home directory.
pidof() { return 1; }
clash() {
    printf '%s\n' "$*" > "$test_dir/clash-args.txt"
}
start_clash "$runtime_dir/clash.yaml"
wait "$CLASH_PID"
test "$(cat "$test_dir/clash-args.txt")" = "-d $runtime_dir -f $runtime_dir/clash.yaml"

# Also verify same-directory fallback mode works cleanly.
same_dir="$test_dir/same"
mkdir -p "$same_dir/ui/xd"
cp "$repo_dir/clash/base.yaml" "$same_dir/base.yaml"
CLASH_CONFIG_DIR="$same_dir"
CLASH_RUNTIME_DIR="$same_dir"
prepare_runtime
configure_web_ui
generate_clash_config
test -f "$same_dir/clash.yaml"
test -f "$same_dir/ui/xd/config.js"
