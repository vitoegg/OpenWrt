#!/bin/bash

# Unified GHCR OCI helpers for imagebuilder, base, cache and sdk artifacts

source "$(dirname "${BASH_SOURCE[0]}")/core.sh"

OCI_MANIFEST_TYPE='application/vnd.oci.image.manifest.v1+json'
OCI_EMPTY_TYPE='application/vnd.oci.empty.v1+json'
OCI_EMPTY_CONFIG='{"mediaType":"application/vnd.oci.empty.v1+json","digest":"sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a","size":2,"data":"e30="}'
# Strictly newer than normalized source mtimes (2001-2013) so OpenWrt timestamp.pl skips unchanged builds
ARTIFACT_EPOCH=1700000000
ARTIFACT_EPOCH_TOUCH='202311142213.20'

WORKSPACE=""
OCI_EMPTY_PUSHED=false

cleanup_workspace() {
    if [ -n "$WORKSPACE" ]; then
        rm -rf "$WORKSPACE"
    fi
}

make_workspace() {
    WORKSPACE=$(mktemp -d)
    trap cleanup_workspace EXIT
}

registry_repo() {
    printf 'ghcr.io/%s/openwrt' \
        "${GITHUB_REPOSITORY_OWNER:?GITHUB_REPOSITORY_OWNER is required}" |
        tr '[:upper:]' '[:lower:]'
}

# Usage: artifact_ref <tag>
artifact_ref() {
    printf '%s:%s' "$(registry_repo)" "${1,,}"
}

registry_cutoff() {
    date -u +'%Y-%m-%dT%H:%M:%SZ'
}

registry_login() {
    if [ -z "${GHCR_TOKEN:-}" ]; then
        log "No GHCR token, using anonymous access to ghcr.io"
        return 0
    fi

    printf '%s' "$GHCR_TOKEN" | oras login ghcr.io \
        --username "${GITHUB_ACTOR:-github-actions}" --password-stdin >/dev/null
}

# Pushes a single layer blob and prints its OCI descriptor JSON
push_blob() {
    local file="$1"
    local title="$2"
    local media_type="${3:-application/zstd}"
    local descriptor

    descriptor=$(oras blob push "$(registry_repo)" "$file" --media-type "$media_type" --descriptor)
    jq -ce --arg title "$title" \
        '. + {annotations: {"org.opencontainers.image.title": $title}}' <<< "$descriptor"
}

# Composes and pushes an OCI artifact manifest referencing existing repo blobs
push_manifest() {
    local ref="$1"
    local artifact_type="$2"
    local annotations_json="$3"
    shift 3
    local repo empty_file manifest_file layers_json

    [ "$#" -gt 0 ] || die "push_manifest requires at least one layer descriptor"
    [ -n "$WORKSPACE" ] || die "make_workspace must be called before push_manifest"

    repo=$(registry_repo)
    if [ "$OCI_EMPTY_PUSHED" != true ]; then
        empty_file="$WORKSPACE/.oci-empty.json"
        printf '{}' > "$empty_file"
        oras blob push "$repo" "$empty_file" --media-type "$OCI_EMPTY_TYPE" >/dev/null
        OCI_EMPTY_PUSHED=true
    fi

    layers_json=$(printf '%s\n' "$@" | jq -cs '.')
    manifest_file="$WORKSPACE/.oci-manifest.json"
    jq -n \
        --arg mediaType "$OCI_MANIFEST_TYPE" \
        --arg artifactType "$artifact_type" \
        --argjson config "$OCI_EMPTY_CONFIG" \
        --argjson layers "$layers_json" \
        --argjson annotations "$annotations_json" \
        '{
            schemaVersion: 2,
            mediaType: $mediaType,
            artifactType: $artifactType,
            config: $config,
            layers: $layers,
            annotations: $annotations
        }' > "$manifest_file"

    oras manifest push --media-type "$OCI_MANIFEST_TYPE" "$ref" "$manifest_file"
}

manifest_layer() {
    local manifest="$1"
    local title="$2"

    jq -ce --arg title "$title" \
        '.layers[] | select(.annotations["org.opencontainers.image.title"] == $title)' \
        <<< "$manifest" 2>/dev/null
}

# Streams a single compressed tar blob by digest directly into target_dir
fetch_blob() {
    local digest="$1"
    local target_dir="$2"

    [ -n "$digest" ] || return 1
    oras blob fetch "$(registry_repo)@$digest" --output - | tar --zstd -xpf - -C "$target_dir"
}

# Streams a named layer from a fetched manifest directly into target_dir
fetch_layer() {
    local manifest="$1"
    local title="$2"
    local target_dir="$3"
    local desc

    desc=$(manifest_layer "$manifest" "$title") || return 1
    fetch_blob "$(jq -r '.digest' <<< "$desc")" "$target_dir"
}

# Removes untagged versions left behind by pushes; ignores 404 from sibling parallel jobs
prune_stale_versions() {
    local cutoff="$1"
    local versions_api stale_ids version_id err

    versions_api="/user/packages/container/openwrt/versions"

    if [ -z "${GH_TOKEN:-}" ] || ! command -v gh >/dev/null 2>&1; then
        log_warn "No gh token, skipping stale version cleanup"
        return 0
    fi

    if ! stale_ids=$(PRUNE_CUTOFF="$cutoff" gh api --paginate "$versions_api" --jq '
            .[]
            | select(.created_at < $ENV.PRUNE_CUTOFF)
            | select(.metadata.container.tags | length == 0)
            | .id' 2>/dev/null); then
        log_warn "Failed to list versions of openwrt"
        return 0
    fi

    while IFS= read -r version_id; do
        [ -n "$version_id" ] || continue

        if err=$(gh api --method DELETE "$versions_api/$version_id" 2>&1); then
            log "Removed stale version: openwrt/$version_id"
        elif [[ "$err" != *404* ]]; then
            log_warn "Failed to remove stale version: openwrt/$version_id"
        fi
    done <<< "$stale_ids"
}
