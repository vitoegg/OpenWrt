#!/bin/bash

# Generates the first-boot uci-defaults script and the root crontab

set -eo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/core.sh"

load_profile "${1:?Usage: settings.sh <Router|Cloud>}"

SETTINGS_FILE="files/etc/uci-defaults/99-custom-settings"
CRONTAB_FILE="files/etc/crontabs/root"

begin_settings_file() {
    section "First Boot Settings"

    : "${ROOT_PASSWORD_HASH:?ROOT_PASSWORD_HASH is required}"
    mkdir -p "$(dirname "$SETTINGS_FILE")"
    cat > "$SETTINGS_FILE" <<SETTINGS
#!/bin/sh

# Set Password
sed -i 's|root:::0:99999:7:::|root:$ROOT_PASSWORD_HASH:20211:0:99999:7:::|g' /etc/shadow

SETTINGS
}

write_lines() {
    local line

    for line in "$@"; do
        line=$(expand_config_vars "$line")
        printf '%s\n' "$line" >> "$SETTINGS_FILE"
    done
}

resolve_wan_mode() {
    case "${WAN_MODE:-SingleWAN}" in
        SingleWAN|DualWAN)
            WAN_V6_IFACE="wan6"
            WAN2_IPV6="0"
            ;;
        DualWANv6)
            WAN_V6_IFACE="wanv6"
            WAN2_IPV6="1"
            ;;
        *)
            die "Unsupported WAN mode: $WAN_MODE"
            ;;
    esac
}

append_uci_block() {
    local count="$#"
    local lines=("$@")

    while [ "$count" -gt 0 ] && [ -z "${lines[$((count - 1))]}" ]; do
        count=$((count - 1))
    done
    [ "$count" -gt 0 ] || return 0

    if [ "$WRITTEN_BLOCKS" -gt 0 ]; then
        printf '\n' >> "$SETTINGS_FILE"
    fi
    write_lines "${lines[@]:0:$count}"
    WRITTEN_BLOCKS=$((WRITTEN_BLOCKS + 1))
}

write_settings() {
    resolve_wan_mode
    WRITTEN_BLOCKS=0

    append_uci_block "${UCI_DEFAULTS[@]}"

    case "${WAN_MODE:-SingleWAN}" in
        DualWAN|DualWANv6)
            if [ "${#DUAL_WAN_UCI_DEFAULTS[@]}" -gt 0 ]; then
                log_ok "Dual WAN settings appended"
                append_uci_block "${DUAL_WAN_UCI_DEFAULTS[@]}"
            fi
            ;;
    esac

    if [ "${WAN_MODE:-SingleWAN}" = "DualWANv6" ] && [ "${#DUAL_WAN_V6_UCI_DEFAULTS[@]}" -gt 0 ]; then
        log_ok "Dual WAN IPv6 settings appended"
        append_uci_block "${DUAL_WAN_V6_UCI_DEFAULTS[@]}"
    fi
}

finish_settings_file() {
    echo "exit 0" >> "$SETTINGS_FILE"
    sh -n "$SETTINGS_FILE"
    chmod +x "$SETTINGS_FILE"
    log_ok "$SETTINGS_FILE ($(wc -l < "$SETTINGS_FILE" | tr -d '[:space:]') lines)"
}

write_crontab() {
    local entry
    local guard_file
    local cron_line

    section "Scheduled Tasks"

    mkdir -p "$(dirname "$CRONTAB_FILE")"
    touch "$CRONTAB_FILE"

    for cron_line in "${CRON_ENTRIES[@]}"; do
        echo "$cron_line" >> "$CRONTAB_FILE"
        log_ok "$cron_line"
    done

    for entry in "${OPTIONAL_CRON_ENTRIES[@]}"; do
        IFS='|' read -r guard_file cron_line <<< "$entry"

        if [ -x "$guard_file" ]; then
            echo "$cron_line" >> "$CRONTAB_FILE"
            log_ok "$cron_line"
        else
            log_warn "$guard_file not found, crontab entry skipped"
        fi
    done
}

begin_settings_file
write_settings
finish_settings_file
write_crontab
