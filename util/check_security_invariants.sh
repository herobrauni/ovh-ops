#!/usr/bin/env bash

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

failures=0

report_failure() {
    echo "ERROR: $*" >&2
    failures=$((failures + 1))
}

# The media rclone sidecars are the only sanctioned privileged containers and
# the only sanctioned /dev/fuse users (they perform the InfiniDysk FUSE mounts).
declare -A media_rclone_allowlist=(
    [kubernetes/apps/media/bazarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/bazarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk-sync-helper/app/helmrelease.yaml]=1
    [kubernetes/apps/media/jellyfin/app/helmrelease.yaml]=1
    [kubernetes/apps/media/media-debug/app/helmrelease.yaml]=1
    [kubernetes/apps/media/plex/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/silo/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/shelfmark/app/helmrelease.yaml]=1
)

declare -A host_network_allowlist=(
    [kubernetes/apps/rook-ceph/ceph-csi-drivers/app/helmrelease.yaml]=1
)

# hostPath mounts are only sanctioned for the media rclone sidecars (shared
# mount propagation) and the node-level filesystem probes.
declare -A host_path_allowlist=(
    [kubernetes/apps/media/bazarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/bazarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk-sync-helper/app/helmrelease.yaml]=1
    [kubernetes/apps/media/jellyfin/app/helmrelease.yaml]=1
    [kubernetes/apps/media/media-debug/app/helmrelease.yaml]=1
    [kubernetes/apps/media/plex/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/silo/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/shelfmark/app/helmrelease.yaml]=1
    [kubernetes/apps/observability/kube-prometheus-stack/app/filesystem-probe.yaml]=1
    [kubernetes/apps/observability/kube-prometheus-stack/app/helmrelease.yaml]=1
)

declare -A host_pid_ipc_allowlist=()

# Containers running as UID 0 are only sanctioned where the image or the
# node-level probe requires it.
declare -A root_uid_allowlist=(
    [kubernetes/apps/media/bazarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/bazarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk/app/helmrelease.yaml]=1
    [kubernetes/apps/media/infinidysk-sync-helper/app/helmrelease.yaml]=1
    [kubernetes/apps/media/jellyfin/app/helmrelease.yaml]=1
    [kubernetes/apps/media/media-debug/app/helmrelease.yaml]=1
    [kubernetes/apps/media/plex/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/radarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/silo/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr/app/helmrelease.yaml]=1
    [kubernetes/apps/media/sonarr4k/app/helmrelease.yaml]=1
    [kubernetes/apps/media/shelfmark/app/helmrelease.yaml]=1
    [kubernetes/apps/dbms/cloudnative-pg/cluster/pgdumpall.yaml]=1
    [kubernetes/apps/observability/kube-prometheus-stack/app/filesystem-probe.yaml]=1
    [kubernetes/apps/selfhosted/idlers/app/helmrelease.yaml]=1
    [kubernetes/apps/selfhosted/scanopy/app/helmrelease.yaml]=1
)

mapfile -d '' yaml_files < <(find kubernetes -type f -name '*.yaml' -print0)

check_allowlist() {
    local expression=$1
    local allowlist_name=$2
    local description=$3
    local file
    local -n allowlist=$allowlist_name

    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        if [[ -z "${allowlist[$file]+present}" ]]; then
            report_failure "unapproved ${description}: ${file}"
        fi
    done < <(mise exec -- yq eval -r -N "$expression | filename" "${yaml_files[@]}")
}

# The shared values are embedded YAML, not fields visible to the manifest checks.
if ! mise exec -- yq -e '
    .data."values.yaml" | from_yaml | .defaultPodOptions | (
        .automountServiceAccountToken == false and .enableServiceLinks == false and
        .securityContext.runAsNonRoot == true and .securityContext.seccompProfile.type == "RuntimeDefault" and
        .securityContext.fsGroupChangePolicy == "OnRootMismatch" and
        .securityContext.runAsUser == 1000 and .securityContext.runAsGroup == 1000 and .securityContext.fsGroup == 1000
    )
' kubernetes/components/app-template/pod-defaults.yaml >/dev/null; then
    report_failure "invalid app-template pod defaults"
fi

while IFS=$'\t' read -r file digest; do
    [[ -n "$file" ]] || continue
    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        report_failure "OCIRepository is not digest-pinned: ${file}"
    fi
done < <(mise exec -- yq eval -r -N 'select(.kind == "OCIRepository") | filename + "\t" + (.spec.ref.digest // "missing")' "${yaml_files[@]}")

while IFS=$'\t' read -r file image; do
    [[ -n "$file" ]] || continue
    report_failure "mutable explicit image in ${file}: ${image}"
done < <(mise exec -- yq eval -r -N '
    .. | select(tag == "!!map") |
    select(has("repository") and has("tag")) |
    select(
        (((.tag | tostring) | contains("@sha256:")) == false) and
        (((.digest // "") | test("^sha256:[0-9a-f]{64}$")) == false)
    ) |
    filename + "\t" + ((.repository | tostring) + ":" + (.tag | tostring))
' "${yaml_files[@]}")

while IFS=$'\t' read -r file image; do
    [[ -n "$file" ]] || continue
    report_failure "mutable scalar image reference in ${file}: ${image}"
done < <(mise exec -- yq eval -r -N '
    .. | select(tag == "!!map") | to_entries[] |
    select(.key == "image" or .key == "imageName") |
    select(.value | tag == "!!str") |
    select((.value | contains("@sha256:")) == false) |
    filename + "\t" + .value
' "${yaml_files[@]}")

check_allowlist '.. | select(tag == "!!map" and .privileged == true)' media_rclone_allowlist "privileged container"
check_allowlist '.. | select(tag == "!!str" and . == "/dev/fuse")' media_rclone_allowlist "FUSE host device"
check_allowlist '.. | select(tag == "!!map" and .hostNetwork == true)' host_network_allowlist "host networking"
check_allowlist '.. | select(tag == "!!map" and has("hostPath"))' host_path_allowlist "hostPath mount"
check_allowlist '.. | select(tag == "!!map" and ((.hostPID == true) or (.hostIPC == true)))' host_pid_ipc_allowlist "host PID/IPC namespace"
check_allowlist '.. | select(tag == "!!map" and .runAsUser == 0)' root_uid_allowlist "runAsUser 0 container"

if ((failures > 0)); then
    echo "Security invariant check failed with ${failures} issue(s)." >&2
    exit 1
fi

echo "Security invariants passed."
