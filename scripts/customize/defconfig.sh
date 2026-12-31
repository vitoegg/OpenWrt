#!/bin/bash

# Runs make defconfig and prunes feed packages with broken dependencies

set -eo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/core.sh"

MAX_PRUNE_ROUNDS=8
DEFCONFIG_LOG="tmp/.defconfig.log"

# Output is kept in $DEFCONFIG_LOG, intermediate runs would repeat pruned warnings
run_defconfig() {
    mkdir -p tmp
    if ! make defconfig -j"$(nproc)" > "$DEFCONFIG_LOG" 2>&1; then
        cat "$DEFCONFIG_LOG"
        die "make defconfig failed"
    fi
}

# Selected packages built from a feed source given as <feed>/<package>
selected_packages_of() {
    awk -v src="package/feeds/$1/Makefile" '
        FNR == NR {
            if ($1 == "Source-Makefile:") cur = $2
            else if ($1 == "Package:" && cur == src) pkgs[$2] = 1
            next
        }
        /^CONFIG_PACKAGE_[^=]+=[ym]$/ {
            sub(/^CONFIG_PACKAGE_/, ""); sub(/=[ym]$/, "")
            if ($0 in pkgs) print
        }
    ' tmp/.packageinfo .config
}

# Maps a package name to <feed>/<package> when it comes from an installed feed
feed_source_of() {
    awk -v pkg="$1" '
        /^Source-Makefile: / { src = $2 }
        $1 == "Package:" && $2 == pkg { print src; exit }
    ' tmp/.packageinfo | sed -n 's|^package/feeds/\([^/]*/[^/]*\)/Makefile$|\1|p'
}

# Feed packages that defconfig reported with a missing or recursive dependency
broken_feed_packages() {
    local symbol

    sed -n "s|.*WARNING: Makefile 'package/feeds/\([^/]*/[^/]*\)/Makefile' has a .*dependency on .*|\1|p" \
        "$DEFCONFIG_LOG"
    sed -n '/recursive dependency detected/{n;s/.*symbol PACKAGE_\([^ ]*\) .*/\1/p;}' "$DEFCONFIG_LOG" |
        while IFS= read -r symbol; do
            feed_source_of "$symbol"
        done
}

prune_reason() {
    local deps

    deps=$(sed -n "s|.*WARNING: Makefile 'package/feeds/$1/Makefile' has a .*dependency on '\([^']*\)'.*|\1|p" \
        "$DEFCONFIG_LOG" | sort -u | paste -sd, -)
    printf '%s' "${deps:+missing $deps}"
    [ -n "$deps" ] || printf 'recursive dependency'
}

# Use the runner's Go toolchain (>= 1.24.6 for Go 1.26) instead of building a 4-stage bootstrap
configure_go_bootstrap() {
    local go_ver='' go_root='' major minor patch

    { IFS= read -r go_ver && IFS= read -r go_root; } < <(go env GOVERSION GOROOT 2>/dev/null) || true
    if [[ "$go_ver" =~ ^go([0-9]+)\.([0-9]+)(\.([0-9]+))? ]] && [ -x "$go_root/bin/go" ]; then
        major=${BASH_REMATCH[1]}
        minor=${BASH_REMATCH[2]}
        patch=${BASH_REMATCH[4]:-0}
        if (( major > 1 || (major == 1 && (minor > 24 || (minor == 24 && patch >= 6))) )); then
            printf '# CONFIG_GOLANG_BUILD_BOOTSTRAP is not set\nCONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="%s"\n' \
                "$go_root" >> .config
            log_ok "External Go bootstrap: $go_ver ($go_root)"
            return 0
        fi
    fi

    log_warn "Host Go >= 1.24.6 unavailable (${go_ver:-none}), falling back to Go bootstrap build"
}

verify_disabled_packages() {
    local sym

    for sym in "$@"; do
        if grep -qxF "${sym}=y" .config; then
            die "Disabled package re-selected by Kconfig: ${sym#CONFIG_PACKAGE_}"
        fi
    done
}

section "Defconfig"

mapfile -t disabled_packages < <(awk '
    /^CONFIG_PACKAGE_[^=]+=[ym]$/ { sym = $0; sub(/=[ym]$/, "", sym); delete off[sym]; next }
    /^# CONFIG_PACKAGE_[^ ]+ is not set$/ { off[$2] = 1 }
    END { for (sym in off) print sym }
' .config | LC_ALL=C sort)

configure_go_bootstrap
run_defconfig

for ((round = 1; ; round++)); do
    broken=$(broken_feed_packages | sort -u)
    [ -n "$broken" ] || break

    if [ "$round" -gt "$MAX_PRUNE_ROUNDS" ]; then
        printf '%s\n' "$broken"
        die "Broken feed packages remain after $MAX_PRUNE_ROUNDS rounds"
    fi

    # Pruning an unselected source cannot change the selection, a selected one is a real breakage
    while IFS= read -r entry; do
        selected=$(selected_packages_of "$entry" | paste -sd, -)
        [ -z "$selected" ] || die "Cannot prune $entry ($(prune_reason "$entry")): selected $selected"
        rm -f "package/feeds/$entry"
        log_ok "Pruned $entry ($(prune_reason "$entry"))"
    done <<< "$broken"

    run_defconfig
done

group "make defconfig"
cat "$DEFCONFIG_LOG"
endgroup

if grep -qiE 'warning|recursive dependency' "$DEFCONFIG_LOG"; then
    die "make defconfig still reports warnings"
fi

verify_disabled_packages "${disabled_packages[@]}"

log_ok "$(grep -cE '^CONFIG_PACKAGE_[^=]+=[ym]$' .config) packages selected"
