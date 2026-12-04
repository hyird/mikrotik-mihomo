#!/bin/sh
set -eu

normalize_log_level() {
    case "$1" in
        debug) printf '%s' "debug" ;;
        info) printf '%s' "info" ;;
        warn|warning) printf '%s' "warning" ;;
        error) printf '%s' "error" ;;
        silent) printf '%s' "silent" ;;
        *) printf '%s' "error" ;;
    esac
}

log_level_rank() {
    case "$1" in
        debug) printf '%s' "0" ;;
        info) printf '%s' "1" ;;
        warn|warning) printf '%s' "2" ;;
        error) printf '%s' "3" ;;
        silent) printf '%s' "4" ;;
        *) return 1 ;;
    esac
}

log() {
    local level=$1
    local threshold
    local level_rank
    local threshold_rank
    local tag
    shift

    threshold="$(normalize_log_level "${LOG_LEVEL:-error}")"
    level_rank="$(log_level_rank "$level" 2>/dev/null || printf '%s' "1")"
    threshold_rank="$(log_level_rank "$threshold" 2>/dev/null || printf '%s' "3")"
    if [ "$level_rank" -lt "$threshold_rank" ]; then
        return 0
    fi

    case "$level" in
        debug) tag="DEBUG" ;;
        info) tag="INFO" ;;
        warn|warning) tag="WARN" ;;
        error) tag="ERROR" ;;
        *) tag="LOG" ;;
    esac

    echo "[$(date +'%H:%M:%S')] [$tag] $*" >&2
}

escape_sed_replacement() {
    printf '%s' "$1" | sed 's/[&|\\]/\\&/g'
}

escape_js_string() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

detect_backend_url() {
    local ip_addr
    local backend_url

    ip_addr="$(hostname -i 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' | head -n 1 || true)"
    if [ -z "$ip_addr" ]; then
        ip_addr="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' | head -n 1 || true)"
    fi
    if [ -z "$ip_addr" ]; then
        ip_addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"
    fi

    if [ -z "$ip_addr" ]; then
        log warn "Unable to detect backend IP, falling back to window.location.origin"
        printf '%s' "window.location.origin"
        return 0
    fi

    if [ "$CLASH_WEB_PORT" = "80" ]; then
        backend_url="http://$ip_addr"
    else
        backend_url="http://$ip_addr:$CLASH_WEB_PORT"
    fi

    printf '%s' "$backend_url"
}

init_system() {
    log info "Initializing system configuration..."

    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null
    sysctl -w net.ipv4.conf.all.send_redirects=0 >/dev/null
    echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null || true

    log info "System configuration completed"
}

delete_quic_filter_rule() {
    while iptables -C FORWARD "$@" >/dev/null 2>&1; do
        iptables -D FORWARD "$@" >/dev/null 2>&1 || break
    done
}

clear_quic_filter() {
    delete_quic_filter_rule -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
    delete_quic_filter_rule -p udp --dport 443 -j DROP
    # Remove leftover interface-bound rules from older images.
    delete_quic_filter_rule -i eth0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
    delete_quic_filter_rule -i eth0 -p udp --dport 443 -j DROP
}

configure_quic_filter() {
    case "${BLOCK_QUIC:-true}" in
        true|false) ;;
        *) log error "BLOCK_QUIC must be true or false"; return 1 ;;
    esac

    clear_quic_filter

    if [ "${BLOCK_QUIC:-true}" = "false" ]; then
        log info "HTTP/3 (QUIC) blocking disabled"
        return 0
    fi

    # Block standard HTTP/3 (QUIC) traffic on UDP port 443.
    if ! iptables -I FORWARD 1 -p udp --dport 443 \
        -j REJECT --reject-with icmp-port-unreachable; then
        log warn "iptables REJECT is unavailable, falling back to DROP"
        iptables -I FORWARD 1 -p udp --dport 443 -j DROP
    fi
    log info "HTTP/3 (QUIC) blocking enabled on UDP/443 traffic through iptables"
}

normalize_dir_path() {
    case "$1" in
        /) printf '%s' "/" ;;
        *) printf '%s' "${1%/}" ;;
    esac
}

get_config_dir() {
    normalize_dir_path "${CLASH_CONFIG_DIR:-/etc/mihomo}"
}

get_runtime_dir() {
    normalize_dir_path "${CLASH_RUNTIME_DIR:-/run/mihomo}"
}

load_config() {
    export CLASH_CONFIG_DIR="$(get_config_dir)"
    export CLASH_RUNTIME_DIR="$(get_runtime_dir)"
    export TMPDIR="$CLASH_RUNTIME_DIR/tmp"
    export FAKE_CIDR="${FAKE_CIDR:-198.18.0.0/16}"
    export CLASH_WEB_PORT="${CLASH_WEB_PORT:-80}"
    export CLASH_WEB_PASSWORD="${CLASH_WEB_PASSWORD:-}"
    export SUBURL="${SUBURL:-}"
    export LOG_LEVEL="$(normalize_log_level "${LOG_LEVEL:-error}")"
    export DEFAULT_BACKEND_URL="${DEFAULT_BACKEND_URL:-auto}"
    if [ -z "$DEFAULT_BACKEND_URL" ] || [ "$DEFAULT_BACKEND_URL" = "auto" ]; then
        DEFAULT_BACKEND_URL="$(detect_backend_url)"
        export DEFAULT_BACKEND_URL
    fi

    log info "Configuration loaded"
    log info "Config Dir (read-only): $CLASH_CONFIG_DIR"
    log info "Runtime Dir (writable): $CLASH_RUNTIME_DIR"
    log info "FakeIP CIDR: $FAKE_CIDR"
    log info "Clash Web Port: $CLASH_WEB_PORT"
    log info "Log Level: $LOG_LEVEL"
    log info "Default Web UI backend: $DEFAULT_BACKEND_URL"
}

link_runtime_assets() {
    local config_dir=$1
    local runtime_dir=$2
    local asset
    local src
    local name

    for asset in country.mmdb Country.mmdb geoip.dat geosite.dat geoip.metadb ASN.mmdb; do
        src="$config_dir/$asset"
        if [ -e "$src" ] || [ -L "$src" ]; then
            ln -snf "$src" "$runtime_dir/$asset"
        fi
    done

    if [ -d "$config_dir/ui/xd" ]; then
        mkdir -p "$runtime_dir/ui/xd"
        for src in "$config_dir/ui/xd"/* "$config_dir/ui/xd"/.[!.]* "$config_dir/ui/xd"/..?*; do
            [ -e "$src" ] || [ -L "$src" ] || continue
            name="${src##*/}"
            if [ "$name" = "config.js" ]; then
                continue
            fi
            ln -snf "$src" "$runtime_dir/ui/xd/$name"
        done
    fi
}

prepare_runtime() {
    local config_dir
    local runtime_dir

    config_dir="$(get_config_dir)"
    runtime_dir="$(get_runtime_dir)"

    mkdir -p "$runtime_dir" "$runtime_dir/tmp" "$runtime_dir/proxies"
    export TMPDIR="$runtime_dir/tmp"

    if [ "$runtime_dir" != "$config_dir" ]; then
        link_runtime_assets "$config_dir" "$runtime_dir"
    fi
}

configure_web_ui() {
    local runtime_dir
    local target_ui_dir

    runtime_dir="$(get_runtime_dir)"
    target_ui_dir="$runtime_dir/ui/xd"

    if [ ! -d "$target_ui_dir" ]; then
        log warn "MetaCubeXD web UI not found"
        mkdir -p "$target_ui_dir"
    fi

    local default_backend_js
    if [ "$DEFAULT_BACKEND_URL" = "window.location.origin" ]; then
        default_backend_js="window.location.origin"
    else
        default_backend_js="\"$(escape_js_string "$DEFAULT_BACKEND_URL")\""
    fi

    rm -f "$target_ui_dir/config.js"
    cat > "$target_ui_dir/config.js" << EOF
window.__METACUBEXD_CONFIG__ = {
  defaultBackendURL: $default_backend_js,
}
EOF
}

preserve_user_groups_and_rules() {
    local existing_yaml=$1
    local generated_yaml=$2
    local merged_yaml=$3

    awk -v existing_yaml="$existing_yaml" '
        function top_level_key(line, key) {
            if (line !~ /^[^[:space:]#][^:]*:/) return ""
            key = line
            sub(/:.*/, "", key)
            return key
        }
        FILENAME == existing_yaml {
            key = top_level_key($0)
            if (key != "") section = key
            if (section == "proxy-groups" || section == "rules") {
                saved[section] = saved[section] $0 "\n"
            }
            next
        }
        {
            key = top_level_key($0)
            if (key != "") {
                section = key
                if ((key == "proxy-groups" || key == "rules") && saved[key] != "") {
                    printf "%s", saved[key]
                    printed[key] = 1
                }
            }
            if ((section == "proxy-groups" || section == "rules") && saved[section] != "") next
            print
        }
        END {
            if (saved["proxy-groups"] != "" && !printed["proxy-groups"]) printf "%s", saved["proxy-groups"]
            if (saved["rules"] != "" && !printed["rules"]) printf "%s", saved["rules"]
        }
    ' "$existing_yaml" "$generated_yaml" > "$merged_yaml"
}

generate_clash_config() {
    local config_dir
    local runtime_dir
    local base_yaml
    local config_clash_yaml
    local output_yaml
    local fallback_yaml
    local existing_yaml=""

    config_dir="$(get_config_dir)"
    runtime_dir="$(get_runtime_dir)"
    base_yaml="$config_dir/base.yaml"
    config_clash_yaml="$config_dir/clash.yaml"
    output_yaml="$runtime_dir/clash.yaml"
    fallback_yaml="$config_dir/config.yaml"

    mkdir -p "$runtime_dir"

    if [ -f "$base_yaml" ]; then
        log info "Generating Clash configuration from base.yaml"
        local generated_yaml
        local merged_yaml
        generated_yaml="$(mktemp "$runtime_dir/.clash-generated.XXXXXX")"
        merged_yaml="$(mktemp "$runtime_dir/.clash-merged.XXXXXX")"
        cp "$base_yaml" "$generated_yaml"
        chmod 0644 "$generated_yaml"
        sed -i "s|{fake_cidr}|$FAKE_CIDR|g" "$generated_yaml"
        sed -i "s|{clash_web_port}|$CLASH_WEB_PORT|g" "$generated_yaml"
        sed -i "s|{log_level}|$LOG_LEVEL|g" "$generated_yaml"
        if [ -n "$CLASH_WEB_PASSWORD" ]; then
            local escaped_secret
            escaped_secret="$(escape_sed_replacement "$CLASH_WEB_PASSWORD")"
            sed -i "s|{clash_web_password}|$escaped_secret|g" "$generated_yaml"
        else
            sed -i '/^[[:space:]]*secret:[[:space:]]*{clash_web_password}[[:space:]]*$/d' "$generated_yaml"
        fi

        if [ -n "$SUBURL" ]; then
            local escaped_suburl
            escaped_suburl="$(escape_sed_replacement "$SUBURL")"
            sed -i "s|{suburl}|$escaped_suburl|g" "$generated_yaml"

            # Extract domain from SUBURL and set it to DIRECT
            local suburl_domain
            suburl_domain="$(echo "$SUBURL" | sed -E 's|^https?://||' | cut -d'/' -f1 | cut -d':' -f1)"
            if [ -n "$suburl_domain" ]; then
                sed -i "s|{suburl_domain}|$suburl_domain|g" "$generated_yaml"
                log info "Subscription domain '$suburl_domain' set to DIRECT"
            fi
        else
            log warn "SUBURL not set, leaving provider url placeholder as-is"
            # Remove suburl_domain placeholder lines when no SUBURL is set
            sed -i '/{suburl_domain}/d' "$generated_yaml"
        fi

        if [ -f "$output_yaml" ]; then
            existing_yaml="$output_yaml"
        elif [ "$runtime_dir" != "$config_dir" ] && [ -f "$config_clash_yaml" ]; then
            existing_yaml="$config_clash_yaml"
        fi

        if [ -n "$existing_yaml" ]; then
            preserve_user_groups_and_rules "$existing_yaml" "$generated_yaml" "$merged_yaml"
            chmod 0644 "$merged_yaml"
            mv "$merged_yaml" "$output_yaml"
            log info "Preserved existing proxy-groups and rules from $existing_yaml"
        else
            mv "$generated_yaml" "$output_yaml"
        fi
        rm -f "$generated_yaml" "$merged_yaml"
        return 0
    fi

    if [ -f "$output_yaml" ]; then
        log warn "base.yaml not found, using existing clash.yaml"
        return 0
    fi

    if [ "$runtime_dir" != "$config_dir" ] && [ -f "$config_clash_yaml" ]; then
        log warn "base.yaml not found, using $config_clash_yaml"
        cp "$config_clash_yaml" "$output_yaml"
        chmod 0644 "$output_yaml"
        return 0
    fi

    if [ -f "$fallback_yaml" ]; then
        log warn "base.yaml/clash.yaml not found, using config.yaml as clash.yaml"
        cp "$fallback_yaml" "$output_yaml"
        chmod 0644 "$output_yaml"
        return 0
    fi

    log error "No usable Clash configuration found under $config_dir"
    return 1
}

start_clash() {
    local config_path=$1
    local runtime_dir
    local existing_pid

    runtime_dir="$(get_runtime_dir)"

    if [ ! -f "$config_path" ]; then
        log error "Clash configuration file not found: $config_path"
        return 1
    fi

    existing_pid="$(pidof clash 2>/dev/null | awk '{print $1}' || true)"
    if [ -n "$existing_pid" ]; then
        log warn "Clash is already running"
        CLASH_PID="$existing_pid"
        return 0
    fi

    log info "Starting Clash core..."
    clash -d "$runtime_dir" -f "$config_path" &
    CLASH_PID="$!"
    log info "Clash process started with PID $CLASH_PID"
}

cleanup() {
    log info "Shutting down..."
    if [ -n "${CLASH_PID:-}" ]; then
        kill -TERM "$CLASH_PID" 2>/dev/null || true
        wait "$CLASH_PID" 2>/dev/null || true
    fi
    exit 0
}

trap clear_quic_filter EXIT
trap cleanup SIGTERM SIGINT

main() {
    log info "========================================="
    log info "Mihomo startup starting..."
    log info "========================================="

    init_system
    load_config
    prepare_runtime
    configure_quic_filter
    configure_web_ui
    generate_clash_config
    start_clash "$(get_runtime_dir)/clash.yaml"

    log info "========================================="
    log info "Mihomo startup completed!"
    log info "========================================="

    wait "$CLASH_PID"
}

main "$@"
