#!/usr/bin/env bash
# Render every external chart the platform installs (kube-prometheus-stack, Loki, Alloy, Argo CD ...) with OUR values
# file, at the version the tfvars example pins. Our own charts are linted elsewhere; an external chart was only ever
# rendered by Terraform during an apply, so a values file the chart's templates cannot take (a removed key, a renamed
# one) failed in the middle of a live build (the AIOps template's live test: Tempo's Service template and
# `jaeger: null`). Here it fails in the pull request.
#
# Which file is which chart: its first line says it.
#   # chart: <repository URL> <chart> <the version's key in terraform/platform/terraform.tfvars.example>
# A values file without that line is not an external chart's (or not yet declared) and is skipped with a notice.
#
# What it cannot see: values Terraform adds at apply time (`set`, a second values document). They are usually sizes
# and addresses, not keys that change shape.
#
# Usage: .github/scripts/render-external-charts.sh        (needs helm; reads the repositories over the network)
set -euo pipefail

tfvars=terraform/platform/terraform.tfvars.example
failed=0
shopt -s nullglob

for values in terraform/platform/modules/*/values/*.yaml; do
  header=$(head -n 1 "$values")
  if [[ "$header" != "# chart: "* ]]; then
    echo "::notice file=$values::no '# chart:' first line: not rendered"
    continue
  fi
  read -r _ _ repo chart key _ <<< "$header"
  version=$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$tfvars" | head -n 1 | sed -E 's/.*=[[:space:]]*"([^"]+)".*/\1/')
  if [ -z "$version" ]; then
    echo "::error file=$values::$key not found in $tfvars"
    failed=1
    continue
  fi
  echo "::group::$chart $version with $values"
  if helm template ci "$chart" --repo "$repo" --version "$version" -f "$values" > /dev/null; then
    echo "rendered"
  else
    echo "::error file=$values::$chart $version does not render with this values file"
    failed=1
  fi
  echo "::endgroup::"
done
exit "$failed"
