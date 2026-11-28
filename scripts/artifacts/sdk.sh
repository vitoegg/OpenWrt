#!/bin/bash

# Publishes a lightweight composed SDK manifest and rebuilds stale custom apps on demand

set -eo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/registry.sh"

SDK_ARTIFACT_TYPE='application/vnd.openwrt.sdk.v1+tar+zstd'
SDK_REQUIRED=(Makefile rules.mk Config.in config include scripts toolchain tools package/Makefile)
SDK_OPTIONAL=(feeds.conf feeds.conf.default)
SDK_LUCI=(feeds/luci/luci.mk)
SDK_HOST_TOOLS=(jsmin po2lmo)
SDK_GO_META=(feeds/packages/lang/golang)

needs_golang() {
    grep -rq 'golang-package\.mk' "$1/package/custom" 2>/dev/null
}

custom_apps() {
    local profile="$1" selected entry repo branch name

    selected=$(config_packages "$profile")

    load_profile "$profile"
    for entry in "${PACKAGE_CLONES[@]}"; do
        IFS='|' read -r repo branch name <<< "$entry"
        name=${name:-${repo#*/}}
        if printf '%s\n' "$selected" | grep -qxF "$name"; then
            printf '%s\t%s\t%s\n' "$name" "$repo" "$branch"
        fi
    done
    return 0
}

upstream_commit() {
    git ls-remote "https://github.com/${1}.git" "${2:-HEAD}" 2>/dev/null |
        awk 'NR == 1 { print $1 }' || true
}

sdk_meta_paths() (
    local source_dir="$1" path

    cd "$source_dir" || exit 1

    for path in "${SDK_REQUIRED[@]}" "${SDK_OPTIONAL[@]}" "${SDK_LUCI[@]}"; do
        if [ -e "$path" ]; then printf '%s\n' "$path"; fi
    done
    for path in "${SDK_HOST_TOOLS[@]}"; do
        path="staging_dir/hostpkg/bin/$path"
        if [ -e "$path" ]; then printf '%s\n' "$path"; fi
    done

    find target -mindepth 1 -maxdepth 1 ! -name linux 2>/dev/null || true
    for path in target/linux/Makefile target/linux/generic target/linux/x86; do
        if [ -e "$path" ]; then printf '%s\n' "$path"; fi
    done

    find staging_dir -maxdepth 2 -type d -name pkginfo 2>/dev/null || true

    if needs_golang .; then
        for path in "${SDK_GO_META[@]}"; do
            if [ -e "$path" ]; then printf '%s\n' "$path"; fi
        done
    fi
    exit 0
)

resolve_layer_desc() {
    local source_dir="$1" layer="$2" fallback_tag="$3"
    local desc_file="$source_dir/.cache-desc-$layer.json"
    local manifest

    if [ -f "$desc_file" ]; then
        cat "$desc_file"
        return 0
    fi

    manifest=$(oras manifest fetch "$(artifact_ref "$fallback_tag")" 2>/dev/null) || return 1
    manifest_layer "$manifest" "$layer.tar.zst"
}

publish() {
    local profile=${1:?Usage: sdk.sh publish <Router|Cloud> <source-dir>}
    local source_dir=${2:?Usage: sdk.sh publish <Router|Cloud> <source-dir>}
    local path ref cutoff meta_file meta_desc toolchain_desc golang_desc gocache_desc annotations
    local layers=()

    require_profile "$profile"
    require_dir "$source_dir" "OpenWrt source directory"
    require_file "$source_dir/.config" "OpenWrt .config"
    require_command oras
    require_command jq
    : "${WRT_HASH:?WRT_HASH is required}"

    for path in "${SDK_REQUIRED[@]}" "${SDK_LUCI[@]}"; do
        [ -e "$source_dir/$path" ] || die "$path missing from $source_dir"
    done
    for path in "${SDK_HOST_TOOLS[@]}"; do
        [ -x "$source_dir/staging_dir/hostpkg/bin/$path" ] ||
            die "Host tool $path missing, LuCI packages cannot be rebuilt"
    done
    if needs_golang "$source_dir"; then
        for path in "${SDK_GO_META[@]}"; do
            [ -e "$source_dir/$path" ] || die "$path missing from $source_dir"
        done
    fi

    make_workspace
    mkdir -p "$WORKSPACE/sdk-config"
    sdk_meta_paths "$source_dir" | LC_ALL=C sort -u > "$WORKSPACE/paths"
    grep -q '/pkginfo$' "$WORKSPACE/paths" ||
        die "Target package metadata missing from $source_dir"

    # Strip CONFIG_CCACHE so on-demand SDK rebuilds do not populate a throwaway cold ccache
    sed 's/^CONFIG_CCACHE=y$/# CONFIG_CCACHE is not set/' \
        "$source_dir/.config" > "$WORKSPACE/sdk-config/.config"

    meta_file="$WORKSPACE/sdk-meta.tar.zst"
    group "Pack sdk-meta ($(wc -l < "$WORKSPACE/paths" | tr -d ' ') paths)"
    tar --sort=name --mtime="@$ARTIFACT_EPOCH" --owner=0 --group=0 --numeric-owner \
        -I 'zstd -T0 -3' -cpf "$meta_file" \
        -C "$source_dir" -T "$WORKSPACE/paths" \
        -C "$WORKSPACE/sdk-config" .config
    endgroup

    ref=$(artifact_ref "sdk-$profile")
    cutoff=$(registry_cutoff)
    registry_login

    toolchain_desc=$(resolve_layer_desc "$source_dir" toolchain base) ||
        die "Base toolchain layer missing, run publish-cache before publish-sdk"

    group "Push $ref"
    meta_desc=$(push_blob "$meta_file" "sdk-meta.tar.zst")
    layers=("$meta_desc" "$toolchain_desc")

    if needs_golang "$source_dir"; then
        golang_desc=$(resolve_layer_desc "$source_dir" golang base) ||
            die "Base golang layer missing, run publish-cache before publish-sdk"
        layers+=("$golang_desc")

        if gocache_desc=$(resolve_layer_desc "$source_dir" gocache "cache-$profile"); then
            layers+=("$gocache_desc")
        fi
    fi

    annotations=$(jq -n \
        --arg source "https://github.com/${GITHUB_REPOSITORY}" \
        --arg created "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
        --arg profile "$profile" \
        --arg hash "$WRT_HASH" \
        --arg topdir "$source_dir" \
        '{
            "org.opencontainers.image.source": $source,
            "org.opencontainers.image.created": $created,
            "openwrt.profile": $profile,
            "openwrt.wrt-hash": $hash,
            "openwrt.topdir": $topdir
        }')
    push_manifest "$ref" "$SDK_ARTIFACT_TYPE" "$annotations" "${layers[@]}"
    prune_stale_versions "$cutoff"
    endgroup

    log_ok "SDK published: $ref (meta $(du -h "$meta_file" | cut -f1), ${#layers[@]} layers)"
}

emit_stale() {
    local stale="$1"

    if [ -n "$stale" ]; then
        log "Rebuilding: $stale"
    else
        log_ok "All apps up to date"
    fi
    printf 'STALE_APPS=%s\n' "$stale" >> "${GITHUB_ENV:-/dev/null}"
}

report_app() {
    local line
    printf -v line '%-17s %-26s %s' "$1" "$2" "$3"
    log "$line"
}

check() {
    local profile=${1:?Usage: sdk.sh check <Router|Cloud> <imagebuilder-dir>}
    local ib_dir=${2:?Usage: sdk.sh check <Router|Cloud> <imagebuilder-dir>}
    local baseline="$ib_dir/.imagebuilder-apps.json"
    local stale='' name repo branch current recorded source

    require_profile "$profile"
    require_command jq
    section "Custom Apps"

    if [ "${FORCE_APPS:-false}" = 'true' ]; then
        emit_stale "$(custom_apps "$profile" | cut -f1 | xargs)"
        return 0
    fi

    while IFS=$'\t' read -r name repo branch; do
        recorded=$(jq -r --arg n "$name" '.[$n].commit // empty' "$baseline" 2>/dev/null || true)
        current=$(upstream_commit "$repo" "$branch")
        source="$repo${branch:+@$branch}"

        if [ -z "$recorded" ]; then
            report_app "$name" "$source" "not in baseline, keeping shipped build"
        elif [ -z "$current" ]; then
            report_app "$name" "$source" "${recorded:0:12}  upstream unreachable, keeping shipped build"
        elif [ "$current" = "$recorded" ]; then
            report_app "$name" "$source" "${recorded:0:12}  up to date"
        else
            report_app "$name" "$source" "${recorded:0:12} -> ${current:0:12}  rebuild"
            stale="${stale:+$stale }$name"
        fi
    done < <(custom_apps "$profile")

    emit_stale "$stale"
}

fetch_sdk_manifest() {
    local profile="$1" sdk_dir="$2" ref manifest topdir sdk_profile sdk_hash

    ref=$(artifact_ref "sdk-$profile")
    registry_login
    require_command jq

    manifest=$(oras manifest fetch "$ref") || die "Cannot fetch $ref"
    sdk_profile=$(jq -r '.annotations["openwrt.profile"] // empty' <<< "$manifest")
    sdk_hash=$(jq -r '.annotations["openwrt.wrt-hash"] // empty' <<< "$manifest")
    topdir=$(jq -r '.annotations["openwrt.topdir"] // empty' <<< "$manifest")

    [ "$sdk_profile" = "$profile" ] ||
        die "SDK profile mismatch: expected $profile, got ${sdk_profile:-empty}"
    [ -n "${WRT_HASH:-}" ] || die "WRT_HASH is required"
    [ "$sdk_hash" = "$WRT_HASH" ] ||
        die "SDK upstream mismatch: ImageBuilder $WRT_HASH, SDK ${sdk_hash:-empty}"
    [ "${topdir:-$sdk_dir}" = "$sdk_dir" ] ||
        die "SDK was built at $topdir, cannot use it at $sdk_dir"

    printf '%s' "$manifest"
}

dump_log() {
    local sdk_dir="$1" pkg="$2" file found=''

    section "Build Log: $pkg"
    while IFS= read -r file; do
        printf '\n===== %s =====\n' "$file"
        tail -n 60 "$file"
        found=1
    done < <(find "$sdk_dir/logs" -type f -name 'compile.txt' -path "*/$pkg/*" 2>/dev/null)

    [ -n "$found" ] || log_warn "No compile log found for $pkg"
}

replace_apks() {
    local sdk_dir="$1" ib_dir="$2" apk name dest
    local built=() stale=()

    section "Replace Apks"
    mapfile -t built < <(find "$sdk_dir/bin/packages" -type f -name '*.apk' 2>/dev/null | sort)
    [ "${#built[@]}" -gt 0 ] || die "No apks were produced"

    for apk in "${built[@]}"; do
        name=$(basename "$apk")
        name=${name%-[0-9]*}

        mapfile -t stale < <(find "$ib_dir/packages" -type f -name "$name-[0-9]*.apk" | sort)
        if [ "${#stale[@]}" -gt 0 ]; then
            dest=$(dirname "${stale[0]}")
            rm -f "${stale[@]}"
        else
            dest="$ib_dir/packages"
        fi

        cp "$apk" "$dest/"
        log "$(basename "$apk") -> ${dest#"$ib_dir/"}"
    done

    # package_index fails silently without keys; let make image rebuild and sign packages.adb
    rm -f "$ib_dir/packages/packages.adb"

    log_ok "Replaced ${#built[@]} apks"
}

build() {
    local profile=${1:?Usage: sdk.sh build <Router|Cloud> <sdk-dir> <imagebuilder-dir>}
    local sdk_dir=${2:?Usage: sdk.sh build <Router|Cloud> <sdk-dir> <imagebuilder-dir>}
    local ib_dir=${3:?Usage: sdk.sh build <Router|Cloud> <sdk-dir> <imagebuilder-dir>}
    local stale="${STALE_APPS:-}" name repo branch dest pkg manifest gocache_desc
    local packages=()

    if [ -z "$stale" ]; then
        log "No stale apps"
        return 0
    fi

    require_profile "$profile"
    require_dir "$ib_dir" "ImageBuilder directory"
    require_command oras

    make_workspace
    manifest=$(fetch_sdk_manifest "$profile" "$sdk_dir")

    mkdir -p "$sdk_dir"
    find "$sdk_dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +

    group "Pull sdk-meta"
    fetch_layer "$manifest" "sdk-meta.tar.zst" "$sdk_dir" || die "Failed to restore sdk-meta"
    endgroup

    section "Clone Apps"
    while IFS=$'\t' read -r name repo branch; do
        case " $stale " in
            *" $name "*) ;;
            *) continue ;;
        esac

        dest="$sdk_dir/package/custom/$name"
        rm -rf "$dest"
        group "Clone $repo"
        git clone --depth=1 --single-branch ${branch:+--branch "$branch"} \
            "https://github.com/${repo}.git" "$dest"
        endgroup
        log "$name: $(git -C "$dest" rev-parse --short HEAD)"
    done < <(custom_apps "$profile")

    group "Pull toolchain"
    fetch_layer "$manifest" "toolchain.tar.zst" "$sdk_dir" || die "Failed to restore toolchain"
    endgroup

    if needs_golang "$sdk_dir"; then
        group "Pull golang"
        fetch_layer "$manifest" "golang.tar.zst" "$sdk_dir" || die "Failed to restore golang"
        endgroup
        if gocache_desc=$(manifest_layer "$manifest" "gocache.tar.zst"); then
            group "Pull gocache"
            fetch_blob "$(jq -r '.digest' <<< "$gocache_desc")" "$sdk_dir" ||
                log_warn "Failed to restore gocache, building Go apps cold"
            endgroup
        fi
    else
        log "No Go apps in rebuild list, skipping golang and gocache layers"
    fi

    log_ok "SDK ready at $sdk_dir ($(du -sh "$sdk_dir" | cut -f1))"

    mapfile -t packages < <(
        for name in $stale; do
            find "$sdk_dir/package/custom/$name" -mindepth 1 -maxdepth 2 \
                -name Makefile -printf '%P\n' 2>/dev/null |
                awk -v root="$name" '
                    $0 == "Makefile" { print root; next }
                    { sub("/Makefile$", ""); print }
                '
        done | sort -u
    )
    [ "${#packages[@]}" -gt 0 ] || die "No package directories found in cloned apps"

    section "Scan Packages"
    group "make prepare-tmpinfo"
    make -C "$sdk_dir" prepare-tmpinfo
    endgroup
    log "Found ${#packages[@]} packages: ${packages[*]}"

    section "Compile Apps"
    for pkg in "${packages[@]}"; do
        group "Compile $pkg"
        make -C "$sdk_dir" "package/$pkg/compile" \
            NO_DEPS=1 -j"$(nproc)" BUILD_LOG=1 || {
            endgroup
            dump_log "$sdk_dir" "$pkg"
            die "$pkg failed to build"
        }
        endgroup
        log_ok "$pkg built"
    done

    replace_apks "$sdk_dir" "$ib_dir"
}

usage() {
    printf "Usage: %s <publish|check|build> <Router|Cloud> <dir>...\n" "$0" >&2
}

main() {
    local action="${1:-}"
    shift || true

    case "$action" in
        publish) publish "$@" ;;
        check) check "$@" ;;
        build) build "$@" ;;
        *) usage; exit 1 ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
