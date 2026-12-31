#!/bin/bash

# Patches the OpenWrt source tree and verifies every change

set -eo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/core.sh"

load_profile "${1:?Usage: patches.sh <Router|Cloud>}"

PATCH_ROOT="$REPO_ROOT/patches"

validate_patch_file() {
    local patch_file="$1"

    awk '
        function fail(m) { printf "%s:%d: %s\n", FILENAME, NR, m > "/dev/stderr"; exit 1 }
        BEGIN { h = d = o = n = s = 0 }
        !h && (/^diff --git / || /^--- /) { d = 1; next }
        !h && d && /^\+\+\+ / { next }
        /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ {
            if (h && (o || n)) fail("hunk line count mismatch")
            t = $0; sub(/^@@ -/, "", t); split(t, p, " ")
            split(p[1], a, ","); split(substr(p[2], 2), b, ",")
            o = (length(a) > 1) ? a[2] + 0 : 1
            n = (length(b) > 1) ? b[2] + 0 : 1
            h = d = s = 1; next
        }
        h {
            c = substr($0, 1, 1)
            if (c == "+") n--
            else if (c == "-") o--
            else if (c == " " || $0 == "") { o--; n-- }
            else if ($0 ~ /^\\ No newline/) next
            else fail("unexpected line inside hunk")
            if (o < 0 || n < 0) fail("hunk overflow")
            if (!o && !n) h = 0
            next
        }
        /^-- $/ { exit 0 }
        d && (/^[+-]/ || /^ /) { fail("stray diff line outside hunk") }
        END { if (h && (o || n)) fail("truncated hunk"); if (!s) fail("no hunks") }
    ' "$patch_file" || die "Invalid patch file: ${patch_file##*/}"
}

apply_source_patch() {
    local patch_file="$1"
    local label="$2"

    require_file "$patch_file" "Patch file"
    validate_patch_file "$patch_file"

    if git apply --check "$patch_file" >/dev/null 2>&1; then
        git apply "$patch_file"
        log_ok "$label"
    elif git apply --reverse --check "$patch_file" >/dev/null 2>&1; then
        log_ok "$label (already applied)"
    else
        git apply --check "$patch_file" || true
        die "Patch failed: ${patch_file##*/}"
    fi
}

assert_file_contains() {
    local file="$1"
    local expected="$2"
    local label="$3"

    require_file "$file" "$label verification target"
    grep -qF -- "$expected" "$file" || die "$label verification failed"
}

assert_file_not_contains() {
    local file="$1"
    local unexpected="$2"
    local label="$3"

    require_file "$file" "$label verification target"
    ! grep -qF -- "$unexpected" "$file" || die "$label verification failed"
}

kernel_patchver() {
    local target_makefile="target/linux/x86/Makefile"

    require_file "$target_makefile" "x86 target Makefile"
    sed -n 's/^KERNEL_PATCHVER:=//p' "$target_makefile" | head -1 | tr -d '[:space:]'
}

patch_hostname_ip() {
    local config_generate="package/base-files/files/bin/config_generate"

    section "Hostname and IP"

    require_file "$config_generate" "config_generate"

    sed -i "s/192\\.168\\.[0-9]*\\.[0-9]*/$DEFAULT_IP/g" "$config_generate"
    sed -i "s/hostname='.*'/hostname='$DEVICE_NAME'/g" "$config_generate"

    log_ok "Default IP: $DEFAULT_IP"
    log_ok "Hostname: $DEVICE_NAME"
}

patch_build_version() {
    local apk_cheatsheet="package/base-files/files/etc/profile.d/apk-cheatsheet.sh"
    local banner_file="package/base-files/files/etc/banner"
    local firmware_version="ImmortalWrt ${WRT_BRANCH#openwrt-}-$WRT_DATE"
    local upstream_version="OpenWrt $WRT_VERSION"
    local patchver
    local kernel_version
    local banner_text
    local os_release_file="package/base-files/files/usr/lib/os-release"
    local openwrt_release_file="package/base-files/files/etc/openwrt_release"
    local luci_status_file="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/10_system.js"

    section "Version and Banner"

    if [ -f "$apk_cheatsheet" ]; then
        echo "# Intentionally left empty" > "$apk_cheatsheet"
        log_ok "APK cheatsheet removed"
    fi

    patchver=$(kernel_patchver)
    require_file "target/linux/generic/kernel-$patchver" "kernel version file"
    kernel_version=$(sed -n "s/^LINUX_VERSION-$patchver[[:space:]]*=[[:space:]]*//p" \
        "target/linux/generic/kernel-$patchver" | head -1 | tr -d '[:space:]')
    [ -n "$kernel_version" ] || die "Kernel version not found for ${patchver:-unknown}"
    if [[ "$kernel_version" = .* ]]; then
        kernel_version="${patchver}${kernel_version}"
    fi
    banner_text=" $upstream_version · Kernel $kernel_version"

    require_file "$banner_file" "banner file"
    sed -i "s|^ %D %V, %C.*$|$banner_text|" "$banner_file"
    assert_file_contains "$banner_file" "$banner_text" "Banner"
    log_ok "Banner: ${banner_text# }"

    require_file "$os_release_file" "os-release file"
    sed -i "s#OPENWRT_RELEASE=\"%D %V %C\"#OPENWRT_RELEASE=\"$firmware_version\"#" "$os_release_file"
    assert_file_contains "$os_release_file" "OPENWRT_RELEASE=\"$firmware_version\"" "Firmware version os-release"

    require_file "$openwrt_release_file" "openwrt_release file"
    sed -i "s#DISTRIB_DESCRIPTION='%D %V %C'#DISTRIB_DESCRIPTION='$firmware_version'#" "$openwrt_release_file"
    assert_file_contains "$openwrt_release_file" "DISTRIB_DESCRIPTION='$firmware_version'" "Firmware version openwrt_release"
    log_ok "Firmware version: $firmware_version"

    sed -i "s|luciversion = luciversion.branch + ' ' + luciversion.revision;|luciversion = '$upstream_version';|" \
        "$luci_status_file"
    assert_file_contains "$luci_status_file" "luciversion = '$upstream_version';" "Upstream version"
    log_ok "LuCI version: $upstream_version"
}

patch_x86_cpu_performance() {
    section "X86 CPU Performance"

    apply_source_patch "$PATCH_ROOT/x86/010-kernel-cpufreq-performance.patch" "CPU frequency governor defaults to performance"

    assert_file_contains "config/Config-kernel.in" "default KERNEL_CPU_FREQ_DEFAULT_GOV_PERFORMANCE" "x86 CPU frequency performance"
}

patch_x86_images() {
    local image_makefile="target/linux/x86/image/Makefile"

    section "X86 Images"

    sed -i 's/^    IMAGES-y := rootfs\.img\.gz$/    IMAGES-y :=/' "$image_makefile"

    assert_file_not_contains "$image_makefile" 'IMAGES-y := rootfs.img.gz' "x86 rootfs image skip"
    assert_file_contains "$image_makefile" 'IMAGES-$$(CONFIG_GRUB_EFI_IMAGES) += combined-efi.img.gz' "x86 EFI image"
    log_ok "Standalone rootfs image skipped, EFI image kept"
}

# OpenWrt 25.12 lacks KERNEL_DEBUG_INFO_NONE, so unsetting KERNEL_DEBUG_INFO alone drops REDUCED and enables full DWARF
patch_x86_kernel_debug() {
    local patchver generic_cfg x86_cfg

    section "Kernel Debug Info"

    patchver=$(kernel_patchver)
    generic_cfg="target/linux/generic/config-$patchver"
    x86_cfg="target/linux/x86/config-$patchver"
    require_file "$generic_cfg" "generic kernel config"
    require_file "$x86_cfg" "x86 kernel config"

    sed -i \
        -e 's/^CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y$/# CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT is not set/' \
        -e 's/^# CONFIG_DEBUG_INFO_NONE is not set$/CONFIG_DEBUG_INFO_NONE=y/' \
        "$generic_cfg"
    sed -i 's/^CONFIG_DEBUG_INFO=y$/# CONFIG_DEBUG_INFO is not set/' "$x86_cfg"

    assert_file_contains "$generic_cfg" 'CONFIG_DEBUG_INFO_NONE=y' "kernel debug info disabled"
    assert_file_not_contains "$generic_cfg" 'CONFIG_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y' "kernel DWARF disabled"
    assert_file_not_contains "$x86_cfg" 'CONFIG_DEBUG_INFO=y' "x86 kernel debug info disabled"
    log_ok "Kernel debug info disabled ($patchver)"
}

patch_router_ppp() {
    local ppp_proto="package/network/services/ppp/files/ppp.sh"

    section "PPP"

    sed -i 's/\[ "\$(uci get syncdial\.config\.enabled)" -eq "1" \]/[ "$(uci -q get syncdial.config.enabled)" = "1" ]/' "$ppp_proto"

    assert_file_contains "$ppp_proto" '[ "$(uci -q get syncdial.config.enabled)" = "1" ]' "PPPoE syncdial check"
    assert_file_not_contains "$ppp_proto" '[ "$(uci get syncdial.config.enabled)" -eq "1" ]' "PPPoE syncdial check"
    log_ok "PPPoE syncdial check quieted"
}

patch_router_yq() {
    local yq_makefile="feeds/packages/utils/yq/Makefile"
    local yq_tags="GO_PKG_TAGS:=yq_nolua,yq_noini,yq_notoml,yq_noxml,yq_nohcl"

    section "YQ"

    sed -i -e '/^GO_PKG_TAGS:=/d' -e "/^GO_PKG_LDFLAGS_X:=/a $yq_tags" "$yq_makefile"

    assert_file_contains "$yq_makefile" "$yq_tags" "yq build tags"
    log_ok "yq limited to YAML and JSON"
}

patch_imagebuilder() {
    local imagebuilder_makefile="target/imagebuilder/Makefile"

    section "ImageBuilder"

    apply_source_patch "$PATCH_ROOT/imagebuilder/010-standalone-apk-repositories.patch" "Standalone ImageBuilder ships an empty repositories file"

    assert_file_contains "$imagebuilder_makefile" 'touch $(PKG_BUILD_DIR)/repositories' "standalone APK repositories"
}

patch_luci_common() {
    local led_menu_file="feeds/luci/modules/luci-mod-system/root/usr/share/luci/menu.d/luci-mod-system.json"
    local system_acl_file="feeds/luci/modules/luci-mod-system/root/usr/share/rpcd/acl.d/luci-mod-system.json"
    local flash_file="feeds/luci/modules/luci-mod-system/htdocs/luci-static/resources/view/system/flash.js"
    local dhcp_file="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/40_dhcp.js"
    local pppoe_file="feeds/luci/protocols/luci-proto-ppp/htdocs/luci-static/resources/protocol/pppoe.js"
    local luci_base_root="feeds/luci/modules/luci-base/root"
    local luci_ucode_root="feeds/luci/modules/luci-base/ucode"
    local luci_light_makefile="feeds/luci/collections/luci-light/Makefile"
    local luci_nixio_makefile="feeds/luci/libs/luci-lib-nixio/Makefile"
    local ui_file="feeds/luci/modules/luci-base/htdocs/luci-static/resources/ui.js"
    local translations_file="$luci_ucode_root/controller/admin/index.uc"
    local dispatcher_file="$luci_ucode_root/dispatcher.uc"
    local rpcd_luci_file="$luci_base_root/usr/share/rpcd/ucode/luci"

    section "LuCI"

    apply_source_patch "$PATCH_ROOT/luci/010-remove-led-menu.patch" "LED menu removed"
    apply_source_patch "$PATCH_ROOT/luci/020-dhcp-lease-display.patch" "Empty DHCP lease tables hidden"
    apply_source_patch "$PATCH_ROOT/luci/050-pppoe-disable-autofill.patch" "PPPoE credential autofill disabled"
    apply_source_patch "$PATCH_ROOT/luci/060-translations-cache.patch" "Translation catalog cached by the browser"
    apply_source_patch "$PATCH_ROOT/luci/070-cpu-usage-nonblocking.patch" "CPU usage read from /proc/stat"
    apply_source_patch "$PATCH_ROOT/luci/080-root-http-redirect.patch" "Root URL answered with an HTTP redirect to LuCI"
    apply_source_patch "$PATCH_ROOT/luci/090-persistent-session.patch" "LuCI session extended to 14 days with sliding persistent cookie"
    apply_source_patch "$PATCH_ROOT/luci/110-reconnect-current-host.patch" "LuCI reconnect prefers current host with delayed LAN fallback"
    apply_source_patch "$PATCH_ROOT/luci/120-uhttpd-ucode-perf.patch" "uhttpd-mod-ucode prewarm and template bytecode cache"
    apply_source_patch "$PATCH_ROOT/luci/130-drop-bootstrap-theme.patch" "luci-light default Bootstrap dependency dropped"
    apply_source_patch "$PATCH_ROOT/luci/140-drop-nixio-tls-options.patch" "luci-lib-nixio deprecated TLS options dropped"
    assert_file_not_contains "$led_menu_file" '"admin/system/leds"' "LuCI LED menu"
    assert_file_contains "$dhcp_file" "return result.length ? E(result) : null;" "LuCI DHCP lease display"
    assert_file_contains "$pppoe_file" "input.setAttribute('autocomplete', autocomplete);" "LuCI PPPoE autocomplete"
    assert_file_contains "$pppoe_file" "setAutocomplete(o, 'off');" "LuCI PPPoE username autocomplete"
    assert_file_contains "$pppoe_file" "setAutocomplete(o, 'new-password');" "LuCI PPPoE password autocomplete"
    assert_file_contains "$translations_file" "public, max-age=31536000, immutable" "LuCI translations cache"
    assert_file_contains "$rpcd_luci_file" "let cpu_stat_prev = [ 0, 0 ];" "LuCI non-blocking CPU usage"
    assert_file_not_contains "$rpcd_luci_file" "top -n1" "LuCI non-blocking CPU usage"
    assert_file_contains "$luci_base_root/usr/share/uhttpd/luci-root-redirect.json" '[ "redirect", "/cgi-bin/luci/" ]' "LuCI root HTTP redirect"
    [ -x "$luci_base_root/etc/uci-defaults/50_luci-uhttpd-root-redirect" ] ||
        die "LuCI root HTTP redirect verification failed"
    [ -x "$luci_base_root/etc/uci-defaults/55_luci-uhttpd-perf" ] ||
        die "LuCI uhttpd perf uci-defaults verification failed"
    sh -n "$luci_base_root/etc/uci-defaults/50_luci-uhttpd-root-redirect"
    sh -n "$luci_base_root/etc/uci-defaults/55_luci-uhttpd-perf"
    assert_file_contains "$luci_base_root/etc/uci-defaults/55_luci-uhttpd-perf" "uci add_list uhttpd.main.ucode_prefix=" "LuCI uhttpd ucode_prefix list"
    assert_file_contains "$luci_base_root/etc/config/luci" "option sessiontime 1209600" "LuCI default session timeout"
    assert_file_contains "$dispatcher_file" "Max-Age=%d" "LuCI persistent session cookie"
    assert_file_contains "$dispatcher_file" "SameSite=lax" "LuCI session cookie SameSite"
    assert_file_contains "$dispatcher_file" "export function prewarm()" "LuCI uhttpd prewarm"
    assert_file_contains "$luci_ucode_root/uhttpd.uc" "env.DOCUMENT_ROOT ??= uhttpd.docroot;" "LuCI uhttpd DOCUMENT_ROOT"
    assert_file_contains "$luci_ucode_root/uhttpd.uc" "?.prewarm?.();" "LuCI uhttpd dynamic module prewarm"
    assert_file_not_contains "$luci_ucode_root/uhttpd.uc" "argon" "LuCI uhttpd theme decoupling"
    assert_file_not_contains "$luci_light_makefile" "luci-theme-bootstrap" "luci-light Bootstrap dependency removed"
    assert_file_not_contains "$luci_nixio_makefile" "PACKAGE_luci-lib-nixio_openssl" "luci-lib-nixio TLS options removed"
    assert_file_contains "$ui_file" "const fallbackMs = 120000;" "LuCI reconnect fallback window"
    assert_file_contains "$flash_file" "ui.awaitReconnect(window.location.host, getLanHost());" "LuCI flash reconnect host"
    assert_file_not_contains "$flash_file" "immortalwrt.lan" "LuCI flash reconnect host"
    assert_file_contains "$system_acl_file" '"uci": [ "network" ]' "LuCI flash network UCI ACL"
    jq -e . "$led_menu_file" "$system_acl_file" "$luci_base_root/usr/share/uhttpd/luci-root-redirect.json" >/dev/null ||
        die "LuCI JSON syntax verification failed"
}

patch_cloud_luci() {
    local status_root="feeds/luci/modules/luci-mod-status"
    local ports_file="$status_root/htdocs/luci-static/resources/view/status/include/29_ports.js"
    local docker_view="$status_root/htdocs/luci-static/resources/view/status/include/29a_docker.js"
    local docker_rpc="$status_root/root/usr/share/rpcd/ucode/luci.docker"
    local docker_acl="$status_root/root/usr/share/rpcd/acl.d/luci-mod-status-docker.json"
    local status_po="feeds/luci/modules/luci-base/po/zh_Hans/base.po"

    section "Cloud LuCI"

    apply_source_patch "$PATCH_ROOT/luci/030-port-status-table.patch" "Port status shown as a table"
    apply_source_patch "$PATCH_ROOT/luci/040-cloud-status-zh-hans.patch" "Cloud status zh_Hans translations added"
    apply_source_patch "$PATCH_ROOT/luci/100-docker-status.patch" "Docker container status card added"
    assert_file_contains "$ports_file" "No port information available" "LuCI port status table"
    assert_file_contains "$docker_view" "callDockerStatus" "LuCI Docker status view"
    assert_file_contains "$docker_rpc" "'luci.docker'" "LuCI Docker status RPC"
    assert_file_contains "$docker_rpc" "{ sec: 2, usec: 0 }" "LuCI Docker socket timeout"
    assert_file_contains "$docker_acl" '"luci-mod-status-index-docker"' "LuCI Docker status ACL"
    assert_file_contains "$status_po" 'msgid "Speed"' "LuCI port status zh_Hans"
    assert_file_contains "$status_po" 'msgid "Container status"' "LuCI container status zh_Hans"
    jq -e . "$docker_acl" >/dev/null || die "LuCI Cloud JSON syntax verification failed"
}

patch_bbrv3() {
    local patch_dir="$PATCH_ROOT/bbrv3"
    local target_patchver="6.12"
    local target_patch_dir="target/linux/generic/backport-$target_patchver"
    local expected_patch_count=20
    local patchver
    local patch_count

    section "BBRv3"

    require_dir "$patch_dir" "BBRv3 patch directory"
    require_dir "target/linux/generic" "OpenWrt generic target directory"

    patchver=$(kernel_patchver)
    [ "$patchver" = "$target_patchver" ] ||
        die "BBRv3 patches support kernel patch version $target_patchver, current target is ${patchver:-unknown}"

    patch_count=$(find "$patch_dir" -maxdepth 1 -type f -name '010-bbr3-*.patch' | wc -l | tr -d '[:space:]')
    [ "$patch_count" -eq "$expected_patch_count" ] ||
        die "Expected $expected_patch_count BBRv3 patches, found $patch_count"

    local bbr_patch
    for bbr_patch in "$patch_dir"/010-bbr3-*.patch; do
        validate_patch_file "$bbr_patch"
    done

    mkdir -p "$target_patch_dir"
    rm -f "$target_patch_dir"/010-bbr3-*.patch
    cp "$patch_dir"/010-bbr3-*.patch "$target_patch_dir"/

    log_ok "$patch_count patches installed: $target_patch_dir"
}

patch_hostname_ip
patch_build_version
patch_imagebuilder
patch_x86_cpu_performance
patch_x86_images
patch_x86_kernel_debug
patch_luci_common

if [ "$BUILD_PROFILE" = "Router" ]; then
    patch_router_ppp
    patch_router_yq
fi

if [ "$BUILD_PROFILE" = "Cloud" ]; then
    patch_cloud_luci
fi

patch_bbrv3
