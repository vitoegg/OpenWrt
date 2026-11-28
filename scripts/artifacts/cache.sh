#!/bin/bash

# Publishes and restores shared base (toolchain, Go) and profile (hostpkg, ccache, gocache) layers on GHCR

set -eo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/registry.sh"

BASE_ARTIFACT_TYPE='application/vnd.openwrt.basecache.v1+tar+zstd'
CACHE_ARTIFACT_TYPE='application/vnd.openwrt.buildcache.v1+tar+zstd'
CCACHE_MAX_SIZE='4.0G'
CCACHE_EVICT_AGE='14d'
GOCACHE_MAX_DAYS=14
GOCACHE_MAX_BYTES=$((2560 * 1024 * 1024))
HOSTPKG_GO_EXCLUDES=(
    --exclude='staging_dir/hostpkg/lib/go-*'
    --exclude='staging_dir/hostpkg/bin/go*'
    --exclude='staging_dir/hostpkg/stamp/.golang*'
)

detected_gcc_version() {
    sed -n 's/^CONFIG_GCC_VERSION="\([^"]*\)"$/\1/p' "$1/.config" 2>/dev/null | head -1
}

detected_go_version() {
    sed -n 's/^GO_DEFAULT_VERSION:=\([^[:space:]]*\).*$/\1/p' \
        "$1/feeds/packages/lang/golang/golang-values.mk" 2>/dev/null | head -1
}

normalize_mtimes() {
    local source_dir="$1"

    group "Normalize source mtimes"
    python3 - "$source_dir" <<'EOF'
import hashlib, os, subprocess, sys

EPOCH, RANGE = 978307200, 400000000
root = sys.argv[1]
base_depth = root.rstrip(os.sep).count(os.sep)
repos = []
for dirpath, dirnames, _ in os.walk(root):
    if ".git" in dirnames or os.path.isfile(os.path.join(dirpath, ".git")):
        repos.append(dirpath)
    if dirpath.count(os.sep) - base_depth >= 3:
        dirnames[:] = []
    elif ".git" in dirnames:
        dirnames.remove(".git")

count = 0
def apply_mtime(target, sha=None):
    global count
    if sha is None:
        try:
            with open(target, "rb") as handle:
                sha = hashlib.md5(handle.read()).hexdigest()
        except OSError:
            return
    mtime = EPOCH + int(sha[:8], 16) % RANGE
    try:
        os.utime(target, (mtime, mtime))
        count += 1
    except OSError:
        pass

for repo in repos:
    dirty = {
        e[3:] for e in subprocess.run(
            ["git", "-C", repo, "status", "--porcelain", "-z", "--untracked-files=no"],
            capture_output=True, text=True, check=True
        ).stdout.split("\0") if len(e) > 3
    }
    for entry in subprocess.run(
        ["git", "-C", repo, "ls-files", "-s", "-z"],
        capture_output=True, text=True, check=True
    ).stdout.split("\0"):
        if not entry:
            continue
        meta, path = entry.split("\t", 1)
        mode, sha = meta.split(" ")[:2]
        if mode not in ("120000", "160000"):
            apply_mtime(os.path.join(repo, path), None if path in dirty else sha)

    for path in subprocess.run(
        ["git", "-C", repo, "ls-files", "--others", "--exclude-standard", "-z"],
        capture_output=True, text=True, check=True
    ).stdout.split("\0"):
        target = os.path.join(repo, path)
        if path and not os.path.islink(target) and os.path.isfile(target):
            apply_mtime(target)

print(f"Normalized {count} files")
EOF
    endgroup
}

configure_ccache() {
    mkdir -p "$1/.ccache"
    cat > "$1/.ccache/ccache.conf" <<EOF
max_size = $CCACHE_MAX_SIZE
compiler_check = content
hash_dir = false
sloppiness = include_file_mtime,include_file_ctime,time_macros,file_macro
EOF
}

prune_gocache() {
    [ -d "$1" ] || return 0
    python3 - "$1" "$GOCACHE_MAX_DAYS" "$GOCACHE_MAX_BYTES" <<'EOF'
import os, sys, time

root, max_age, max_bytes = sys.argv[1], int(sys.argv[2]) * 86400, int(sys.argv[3])
cutoff, target_bytes = time.time() - max_age, int(max_bytes * 0.8)
kept, total_bytes, evicted = [], 0, 0

for dirpath, _, filenames in os.walk(root):
    for name in filenames:
        if name in ("README", "trim.txt"):
            continue
        path = os.path.join(dirpath, name)
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if st.st_mtime < cutoff:
            try:
                os.unlink(path)
                evicted += 1
            except OSError:
                pass
        else:
            kept.append((st.st_mtime, st.st_size, path))
            total_bytes += st.st_size

kept_count = len(kept)
if total_bytes > max_bytes:
    for _, size, path in sorted(kept, key=lambda x: (x[0], x[2])):
        if total_bytes <= target_bytes:
            break
        try:
            os.unlink(path)
            total_bytes -= size
            kept_count -= 1
            evicted += 1
        except OSError:
            pass

print(f"gocache: {kept_count} files, {total_bytes / 1024 / 1024:.1f} MiB (evicted {evicted})")
EOF
}

layer_paths() (
    local layer="$1" source_dir="$2" gcc_ver="$3" go_ver="$4"
    local tc_glob="toolchain-${gcc_ver:+*_gcc-${gcc_ver}_}*"

    cd "$source_dir" || exit 1
    case "$layer" in
        toolchain)
            [ -d staging_dir/host ] && printf 'staging_dir/host\n'
            find staging_dir -mindepth 1 -maxdepth 1 -name "$tc_glob" 2>/dev/null || true
            find build_dir/host build_dir/$tc_glob -maxdepth 2 -type f -size 0 \
                \( -name '.prepared*' -o -name '.configured*' -o -name '.built*' \) \
                ! -name '*_check' 2>/dev/null || true
            ;;
        golang)
            if [ -n "$go_ver" ] && [ -d "staging_dir/hostpkg/lib/go-$go_ver" ]; then
                printf 'staging_dir/hostpkg/lib/go-%s\n' "$go_ver"
            else
                find staging_dir/hostpkg/lib -mindepth 1 -maxdepth 1 -name 'go-[0-9]*' 2>/dev/null || true
            fi
            if grep -qx 'CONFIG_GOLANG_BUILD_BOOTSTRAP=y' .config 2>/dev/null &&
                [ -d staging_dir/hostpkg/lib/go-bootstrap ]; then
                printf 'staging_dir/hostpkg/lib/go-bootstrap\n'
            fi
            find staging_dir/hostpkg/bin -maxdepth 1 -name 'go*' 2>/dev/null || true
            find staging_dir/hostpkg/stamp -maxdepth 1 -name '.golang*' 2>/dev/null || true
            find build_dir/hostpkg -maxdepth 2 -type f -size 0 \
                \( -path 'build_dir/hostpkg/go-*/*' -o -path 'build_dir/hostpkg/golang-*/*' \) \
                \( -name '.prepared*' -o -name '.configured*' -o -name '.built*' \) \
                ! -name '*_check' 2>/dev/null || true
            ;;
        hostpkg)
            [ -d staging_dir/hostpkg ] && printf 'staging_dir/hostpkg\n'
            find build_dir/hostpkg -maxdepth 3 -type f -size 0 \
                ! -path 'build_dir/hostpkg/go-*' ! -path 'build_dir/hostpkg/golang-*' \
                \( -name '.prepared*' -o -name '.configured*' -o -name '.built*' \) \
                ! -name '*_check' 2>/dev/null || true
            ;;
        ccache)
            [ -d .ccache ] && printf '.ccache\n'
            ;;
        gocache)
            [ -d tmp/go-build ] && printf 'tmp/go-build\n'
            ;;
    esac
    exit 0
)

# Checks stamp directories only (~100 files) rather than full staging trees to detect rebuilds
layer_dirty() {
    local layer="$1" source_dir="$2" ref_file="$3"

    [ -f "$source_dir/.cache-desc-$layer.json" ] || return 0
    case "$layer" in
        toolchain)
            [ -n "$(find "$source_dir/staging_dir/host/stamp" "$source_dir"/staging_dir/toolchain-*/stamp \
                "$source_dir/build_dir/host" "$source_dir"/build_dir/toolchain-* -maxdepth 2 \
                ! -name '.tools_compile_*' ! -name '.toolchain_compile' ! -name '*_check' \
                -type f -newer "$ref_file" -print -quit 2>/dev/null)" ]
            ;;
        golang)
            [ -n "$(find "$source_dir/staging_dir/hostpkg/stamp" \
                "$source_dir"/build_dir/hostpkg/go-* "$source_dir"/build_dir/hostpkg/golang-* -maxdepth 1 \
                \( -path '*/build_dir/hostpkg/*' -o -name '.golang*' \) ! -name '*_check' \
                -type f -newer "$ref_file" -print -quit 2>/dev/null)" ]
            ;;
        hostpkg)
            [ -n "$(find "$source_dir/staging_dir/hostpkg/stamp" "$source_dir/build_dir/hostpkg" -maxdepth 3 \
                \( -path '*/build_dir/hostpkg/go-*' -o -path '*/build_dir/hostpkg/golang-*' \) -prune \
                -o \( -type f ! -name '.golang*' ! -name '*_check' -newer "$ref_file" -print -quit \) 2>/dev/null)" ]
            ;;
        *)
            return 0
            ;;
    esac
}

pack_layer() {
    local layer="$1" source_dir="$2" paths_file="$3" out_file="$4"
    local extra_opts=() rc=0

    group "Pack $layer"
    case "$layer" in
        toolchain|golang|hostpkg)
            [ "$layer" != "hostpkg" ] || extra_opts=("${HOSTPKG_GO_EXCLUDES[@]}")
            tar --sort=name --mtime="@$ARTIFACT_EPOCH" --owner=0 --group=0 --numeric-owner \
                -I 'zstd -T0 -3 --long=27' "${extra_opts[@]}" \
                -cpf "$out_file" -C "$source_dir" -T "$paths_file" || rc=$?
            ;;
        ccache|gocache)
            tar --sort=name -I 'zstd -T0 -3' -cpf "$out_file" -C "$source_dir" -T "$paths_file" || rc=$?
            ;;
    esac
    endgroup
    return "$rc"
}

discard_layer() {
    local layer="$1" target_dir="$2"

    rm -f "$target_dir/.cache-desc-$layer.json"
    case "$layer" in
        toolchain)
            rm -rf "$target_dir/staging_dir/host" "$target_dir"/staging_dir/toolchain-* \
                "$target_dir/build_dir/host" "$target_dir"/build_dir/toolchain-*
            ;;
        hostpkg)
            rm -rf "$target_dir/staging_dir/hostpkg" "$target_dir/build_dir/hostpkg"
            ;;
        golang)
            rm -rf "$target_dir"/staging_dir/hostpkg/lib/go-* "$target_dir"/staging_dir/hostpkg/bin/go* \
                "$target_dir"/staging_dir/hostpkg/stamp/.golang* \
                "$target_dir"/build_dir/hostpkg/go-* "$target_dir"/build_dir/hostpkg/golang-*
            ;;
        ccache)
            rm -rf "$target_dir/.ccache"
            ;;
        gocache)
            rm -rf "$target_dir/tmp/go-build"
            ;;
    esac
}

restore_one_layer() {
    local manifest="$1" layer="$2" target_dir="$3"
    local desc digest

    desc=$(manifest_layer "$manifest" "$layer.tar.zst") || return 1
    digest=$(jq -r '.digest' <<< "$desc")

    group "Restore $layer"
    if fetch_blob "$digest" "$target_dir"; then
        endgroup
        printf '%s\n' "$desc" > "$target_dir/.cache-desc-$layer.json"
        return 0
    fi
    endgroup

    discard_layer "$layer" "$target_dir"
    log_warn "Failed to restore $layer, rebuilding cold"
    return 1
}

restore_layers() {
    local profile="$1" target_dir="$2"
    local base_ref cache_ref base_manifest cache_manifest
    local gcc_ver go_ver cache_branch cache_gcc cache_go cache_profile
    local restored=()

    if is_enabled "${CLEAN_BUILD:-}"; then
        log "Clean build requested, skipping cache restore"
        return 0
    fi

    gcc_ver=$(detected_gcc_version "$target_dir")
    go_ver=$(detected_go_version "$target_dir")
    registry_login

    # Restore profile hostpkg before base golang so a failed hostpkg extract can wipe hostpkg cleanly
    cache_ref=$(artifact_ref "cache-$profile")
    if cache_manifest=$(oras manifest fetch "$cache_ref" 2>/dev/null); then
        cache_profile=$(jq -r '.annotations["openwrt.profile"] // empty' <<< "$cache_manifest")
        cache_branch=$(jq -r '.annotations["openwrt.wrt-branch"] // empty' <<< "$cache_manifest")

        if [ "$cache_profile" = "$profile" ] && [ "$cache_branch" = "${WRT_BRANCH:-}" ]; then
            for layer in hostpkg ccache gocache; do
                restore_one_layer "$cache_manifest" "$layer" "$target_dir" && restored+=("$layer") || true
            done
        else
            log_warn "Profile cache mismatch (profile ${cache_profile:-empty}, branch ${cache_branch:-empty}), starting cold"
        fi
    else
        log_warn "Profile cache unavailable: $cache_ref, starting cold"
    fi

    base_ref=$(artifact_ref base)
    if base_manifest=$(oras manifest fetch "$base_ref" 2>/dev/null); then
        cache_branch=$(jq -r '.annotations["openwrt.wrt-branch"] // empty' <<< "$base_manifest")
        cache_gcc=$(jq -r '.annotations["openwrt.gcc-version"] // empty' <<< "$base_manifest")
        cache_go=$(jq -r '.annotations["openwrt.go-version"] // empty' <<< "$base_manifest")

        if [ "$cache_branch" = "${WRT_BRANCH:-}" ]; then
            if [ "$cache_gcc" != "$gcc_ver" ]; then
                log_warn "Base toolchain skipped (gcc ${cache_gcc:-empty} vs ${gcc_ver:-empty})"
            elif restore_one_layer "$base_manifest" toolchain "$target_dir"; then
                restored+=(toolchain)
            fi

            if [ "$cache_go" != "$go_ver" ]; then
                log_warn "Base golang skipped (go ${cache_go:-empty} vs ${go_ver:-empty})"
            elif restore_one_layer "$base_manifest" golang "$target_dir"; then
                restored+=(golang)
            fi
        else
            log_warn "Base cache branch mismatch (${cache_branch:-empty}), starting base cold"
        fi
    else
        log_warn "Base cache unavailable: $base_ref, starting base cold"
    fi

    if [ "${#restored[@]}" -gt 0 ]; then
        log_ok "Cache layers restored: ${restored[*]}"
    fi
}

restore() {
    local profile=${1:?Usage: cache.sh restore <Router|Cloud> <source-dir>}
    local target_dir=${2:?Usage: cache.sh restore <Router|Cloud> <source-dir>}

    require_profile "$profile"
    require_dir "$target_dir" "OpenWrt source directory"
    require_command oras
    require_command jq
    require_command python3

    normalize_mtimes "$target_dir"
    restore_layers "$profile" "$target_dir"
    configure_ccache "$target_dir"
}

# Sets PUBLISHED_CHANGED=true when a blob was packed and uploaded
publish_layer() {
    local layer="$1" source_dir="$2" gcc_ver="$3" go_ver="$4" ref_file="$5"
    local desc_file="$source_dir/.cache-desc-$layer.json"
    local paths_file="$WORKSPACE/$layer.paths"
    local out_file="$WORKSPACE/bundle/$layer.tar.zst"
    local desc size

    PUBLISHED_CHANGED=false
    if ! layer_dirty "$layer" "$source_dir" "$ref_file"; then
        log "Layer $layer unchanged, reusing $(jq -r '.digest[0:19]' "$desc_file")"
        return 0
    fi

    layer_paths "$layer" "$source_dir" "$gcc_ver" "$go_ver" | LC_ALL=C sort -u > "$paths_file"
    if [ ! -s "$paths_file" ]; then
        rm -f "$desc_file"
        return 0
    fi

    pack_layer "$layer" "$source_dir" "$paths_file" "$out_file"
    size=$(du -h "$out_file" | cut -f1)

    group "Push $layer"
    desc=$(push_blob "$out_file" "$layer.tar.zst")
    endgroup
    rm -f "$out_file"

    printf '%s\n' "$desc" > "$desc_file"
    PUBLISHED_CHANGED=true
    log_ok "Layer $layer pushed ($size)"
}

# Reuses :base already pushed by the sibling profile in the same workflow run
adopt_sibling_base() {
    local base_ref="$1" source_dir="$2" gcc_ver="$3" go_ver="$4"
    local manifest tc_desc go_desc

    [ -n "${GITHUB_RUN_ID:-}" ] || return 1
    manifest=$(oras manifest fetch "$base_ref" 2>/dev/null) || return 1
    jq -e \
        --arg run_id "$GITHUB_RUN_ID" --arg branch "${WRT_BRANCH:-}" \
        --arg gcc "$gcc_ver" --arg go "$go_ver" \
        '.annotations["openwrt.run-id"] == $run_id
            and .annotations["openwrt.wrt-branch"] == $branch
            and .annotations["openwrt.gcc-version"] == $gcc
            and .annotations["openwrt.go-version"] == $go' \
        <<< "$manifest" >/dev/null 2>&1 || return 1

    tc_desc=$(manifest_layer "$manifest" "toolchain.tar.zst") || return 1
    go_desc=$(manifest_layer "$manifest" "golang.tar.zst") || return 1
    printf '%s\n' "$tc_desc" > "$source_dir/.cache-desc-toolchain.json"
    printf '%s\n' "$go_desc" > "$source_dir/.cache-desc-golang.json"
}

publish() {
    local profile=${1:?Usage: cache.sh publish <Router|Cloud> <source-dir>}
    local source_dir=${2:?Usage: cache.sh publish <Router|Cloud> <source-dir>}
    local ccache_bin gcc_ver go_ver ref_file cutoff created base_ref cache_ref
    local base_changed=false layer annotations
    local base_descs=() cache_descs=()

    require_profile "$profile"
    require_dir "$source_dir" "OpenWrt source directory"
    require_command oras
    require_command jq
    require_command python3
    : "${WRT_HASH:?WRT_HASH is required}"

    make_workspace
    mkdir -p "$WORKSPACE/bundle"
    ref_file="$WORKSPACE/.cache-epoch-ref"
    TZ=UTC touch -t "$ARTIFACT_EPOCH_TOUCH" "$ref_file"

    ccache_bin="$source_dir/staging_dir/host/bin/ccache"
    if [ -x "$ccache_bin" ] && [ -d "$source_dir/.ccache" ]; then
        CCACHE_DIR="$source_dir/.ccache" "$ccache_bin" --evict-older-than "$CCACHE_EVICT_AGE" >/dev/null ||
            log_warn "ccache eviction failed"
        group "ccache statistics"
        CCACHE_DIR="$source_dir/.ccache" "$ccache_bin" -s || true
        endgroup
    fi

    if [ -d "$source_dir/tmp/go-build" ]; then
        log "$(prune_gocache "$source_dir/tmp/go-build")"
    fi

    gcc_ver=$(detected_gcc_version "$source_dir")
    go_ver=$(detected_go_version "$source_dir")
    cutoff=$(registry_cutoff)
    created=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    registry_login

    base_ref=$(artifact_ref base)
    if (layer_dirty toolchain "$source_dir" "$ref_file" || layer_dirty golang "$source_dir" "$ref_file") &&
        adopt_sibling_base "$base_ref" "$source_dir" "$gcc_ver" "$go_ver"; then
        log_ok "Base cache already published in run $GITHUB_RUN_ID, reusing $base_ref"
    else
        for layer in toolchain golang; do
            publish_layer "$layer" "$source_dir" "$gcc_ver" "$go_ver" "$ref_file"
            [ "$PUBLISHED_CHANGED" != true ] || base_changed=true
            [ ! -f "$source_dir/.cache-desc-$layer.json" ] ||
                base_descs+=("$(cat "$source_dir/.cache-desc-$layer.json")")
        done

        if [ "$base_changed" = true ] && [ "${#base_descs[@]}" -gt 0 ]; then
            annotations=$(jq -n \
                --arg source "https://github.com/${GITHUB_REPOSITORY}" \
                --arg created "$created" --arg hash "$WRT_HASH" --arg branch "${WRT_BRANCH:-}" \
                --arg gcc "$gcc_ver" --arg go "$go_ver" --arg run_id "${GITHUB_RUN_ID:-}" \
                '{
                    "org.opencontainers.image.source": $source,
                    "org.opencontainers.image.created": $created,
                    "openwrt.wrt-hash": $hash,
                    "openwrt.wrt-branch": $branch,
                    "openwrt.gcc-version": $gcc,
                    "openwrt.go-version": $go,
                    "openwrt.run-id": $run_id
                }')
            group "Push $base_ref"
            push_manifest "$base_ref" "$BASE_ARTIFACT_TYPE" "$annotations" "${base_descs[@]}"
            endgroup
            log_ok "Base cache published: $base_ref"
        else
            log_ok "Base cache unchanged, skipped push: $base_ref"
        fi
    fi

    for layer in hostpkg ccache gocache; do
        publish_layer "$layer" "$source_dir" "$gcc_ver" "$go_ver" "$ref_file"
        [ ! -f "$source_dir/.cache-desc-$layer.json" ] ||
            cache_descs+=("$(cat "$source_dir/.cache-desc-$layer.json")")
    done
    [ "${#cache_descs[@]}" -gt 0 ] || die "No profile cache layers to publish"

    cache_ref=$(artifact_ref "cache-$profile")
    annotations=$(jq -n \
        --arg source "https://github.com/${GITHUB_REPOSITORY}" \
        --arg created "$created" --arg profile "$profile" \
        --arg hash "$WRT_HASH" --arg branch "${WRT_BRANCH:-}" \
        '{
            "org.opencontainers.image.source": $source,
            "org.opencontainers.image.created": $created,
            "openwrt.profile": $profile,
            "openwrt.wrt-hash": $hash,
            "openwrt.wrt-branch": $branch
        }')
    group "Push $cache_ref"
    push_manifest "$cache_ref" "$CACHE_ARTIFACT_TYPE" "$annotations" "${cache_descs[@]}"
    prune_stale_versions "$cutoff"
    endgroup

    log_ok "Build cache published: $cache_ref"
}

usage() {
    printf "Usage: %s <restore|publish> <Router|Cloud> <dir>\n" "$0" >&2
}

main() {
    local action="${1:-}"
    shift || true

    case "$action" in
        restore) restore "$@" ;;
        publish) publish "$@" ;;
        *) usage; exit 1 ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
