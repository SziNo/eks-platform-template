#!/usr/bin/env bash
# Render one Kustomize folder and check it against the Kubernetes (and CRD) schemas with kubeconform.
#
#   .github/scripts/kubeconform-dir.sh <folder> [extra kubeconform arguments, e.g. -schema-location ...]
#
# Needs: $RUNNER_TEMP/kubeconform, KUBERNETES_VERSION, SCHEMA_CACHE (a folder, kept by actions/cache).
#
# The schemas come from raw.githubusercontent.com. On a busy day GitHub refuses part of the runners' downloads
# (phase F: the same pull request failed twice, each time on other files, "giving up after 3 attempts"). So:
#   - every schema downloaded once is kept in SCHEMA_CACHE (-cache), and actions/cache keeps the folder between runs:
#     a later run downloads nothing;
#   - a run that fails ONLY on downloads waits and tries again (up to 3 times): what came down stays in the cache, so
#     each try needs fewer files. A real validation error fails at once, without waiting.
set -euo pipefail

dir=${1:?usage: kubeconform-dir.sh <folder> [kubeconform arguments]}
shift
mkdir -p "$SCHEMA_CACHE"

for try in 1 2 3; do
  if output=$(kubectl kustomize "$dir" | "$RUNNER_TEMP/kubeconform" -strict -summary -output pretty \
    -cache "$SCHEMA_CACHE" -kubernetes-version "$KUBERNETES_VERSION" -schema-location default "$@" 2>&1); then
    echo "$output"
    exit 0
  fi
  echo "$output"
  # Only a download problem is worth another try; a manifest that does not fit its schema ("is invalid") fails now.
  if grep -q "is invalid" <<< "$output" || ! grep -q "failed downloading schema" <<< "$output"; then
    exit 1
  fi
  if [ "$try" -lt 3 ]; then
    echo "::warning::$dir: some schemas could not be downloaded (try $try of 3); waiting $((try * 30)) s, then again"
    sleep $((try * 30))
  fi
done
echo "::error::$dir: the schemas could not be downloaded in 3 tries (raw.githubusercontent.com): run the job again later"
exit 1
