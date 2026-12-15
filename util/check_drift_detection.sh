#!/usr/bin/env bash

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

ks_file="kubernetes/flux/cluster/ks.yaml"

echo "Checking HelmRelease drift detection configuration..."
echo ""

if [ ! -f "$ks_file" ]; then
    echo "❌ Cluster Kustomization file not found: $ks_file"
    exit 1
fi

if grep -A 2 "driftDetection:" "$ks_file" | grep -q "mode: enabled"; then
    echo "✅ Global drift detection is enabled in $ks_file (cluster-apps patch)"
else
    echo "❌ Global drift detection is NOT enabled in $ks_file"
    exit 1
fi

echo ""
echo "Checking child Kustomization sourceRef defaults..."
echo ""

if mise exec -- yq -e '
    .spec.patches
    | map(select(.target.kind == "Kustomization"))
    | map(.patch | from_yaml | .spec.sourceRef)
    | any_c(.kind == "GitRepository" and .name == "flux-system" and .namespace == "flux-system")
' "$ks_file" >/dev/null 2>&1; then
    echo "✅ Child Kustomizations inherit sourceRef GitRepository/flux-system/flux-system from the $ks_file patch"
else
    echo "❌ $ks_file cluster-apps patch does not inject sourceRef GitRepository/flux-system/flux-system"
    exit 1
fi

echo ""
echo "Checking per-app Kustomization sourceRef blocks..."
echo ""

leftover=$(grep -rl "sourceRef:" kubernetes/apps --include=ks.yaml | sort || true)
if [ -n "$leftover" ]; then
    echo "❌ The following ks.yaml files still declare sourceRef explicitly:"
    echo "$leftover"
    echo "   GitRepository/flux-system/flux-system is injected by the cluster-apps patch — remove the blocks"
    exit 1
fi
echo "✅ All child Kustomizations inherit their sourceRef from the cluster-apps patch"

echo ""
files=$(find kubernetes/apps -name "helmrelease.yaml" | sort)
total=0
inherited=0
redundant=0
custom=0

for file in $files; do
    total=$((total + 1))
    if ! grep -q "driftDetection:" "$file"; then
        inherited=$((inherited + 1))
        continue
    fi
    echo "ℹ️  $file declares driftDetection explicitly"
    if grep -A 1 "driftDetection:" "$file" | grep -q "mode: enabled"; then
        redundant=$((redundant + 1))
    elif grep -A 1 "driftDetection:" "$file" | grep -q "mode: disabled"; then
        # NOTE: does NOT override the cluster-apps patch — Kustomization patches are applied to the
        # build output, so the global default wins. An app cannot opt out this way.
        echo "⚠️  $file sets mode: disabled, which the global patch overrides"
        custom=$((custom + 1))
    else
        custom=$((custom + 1))
    fi
done

echo ""
echo "Summary:"
echo "-------"
echo "Global drift detection: enabled ($ks_file)"
echo "Total HelmRelease files: $total"
echo "Files inheriting global drift detection: $inherited"
echo "Files carrying redundant explicit driftDetection: $redundant"

if [ "$inherited" -eq "$total" ]; then
    echo "✅ 100% of HelmReleases are covered by global drift detection"
else
    echo "❌ $((total - inherited)) file(s) still declare driftDetection explicitly — remove the blocks"
    exit 1
fi

