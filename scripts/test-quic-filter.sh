#!/bin/sh
set -eu

repo_dir="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
sed '$d' "$repo_dir/entrypoint.sh" > "$test_dir/functions.sh"
. "$test_dir/functions.sh"
trap 'rm -rf "$test_dir"' EXIT

# Simulate the two current rules; older interface-bound rules are absent.
iptables() {
    operation=$1
    shift
    case "$*" in
        *'-i eth0'*) return 1 ;;
        *'REJECT'*) rule=reject ;;
        *'DROP'*) rule=drop ;;
        *) return 1 ;;
    esac
    case "$operation" in
        -C) test -f "$test_dir/$rule" ;;
        -D) rm -f "$test_dir/$rule" ;;
        -I)
            if [ "$rule" = reject ] && [ "${FAIL_REJECT:-false}" = true ]; then
                return 1
            fi
            touch "$test_dir/$rule"
            ;;
    esac
}

unset BLOCK_QUIC
configure_quic_filter
test -f "$test_dir/reject"

BLOCK_QUIC=false
configure_quic_filter
test ! -f "$test_dir/reject"
test ! -f "$test_dir/drop"

BLOCK_QUIC=true
FAIL_REJECT=true
configure_quic_filter
test -f "$test_dir/drop"

BLOCK_QUIC=false
configure_quic_filter
test ! -f "$test_dir/drop"

BLOCK_QUIC=invalid
if configure_quic_filter; then
    echo 'Invalid BLOCK_QUIC value was accepted' >&2
    exit 1
fi
