#!/usr/bin/env bash
# shellcheck disable=SC2190
set -euo pipefail

OUTPUT_DIR=""
# build.json to source chart versions from; override with the WIRE_BUILD=<url>
# argument or the WIRE_BUILD environment variable
WIRE_BUILD="${WIRE_BUILD:-https://raw.githubusercontent.com/wireapp/wire-builds/refs/heads/2026-q4-from-rm/build.json}"
# base build.json for charts missing in WIRE_BUILD (e.g. the 2026-q4-from-rm
# build.json only lists Wire charts, not cert-manager, databases-ephemeral,
# postgresql, ...). WIRE_BUILD wins for charts listed in both. Override with
# the WIRE_BUILD_BASE=<url> argument or environment variable; set it to an
# empty string to use WIRE_BUILD only.
# Default: wire-builds main at "Bump account-pages to 2.11.4" (2026-12-01):
# wire-server 5.39.0, before the 6.0.0 chart bumps on main. Closest main commit to
# the 2026-q4-from-rm build.json (16 of its 20 chart versions match).
WIRE_BUILD_BASE="${WIRE_BUILD_BASE-https://raw.githubusercontent.com/wireapp/wire-builds/890977f3b3e39c3f9a8419e128753337243bfb22/build.json}"
# extra charts (build.json format) added on top of WIRE_BUILD_BASE, e.g. charts
# that are only published as part of an umbrella chart there. WIRE_BUILD wins
# for charts listed in both. Override with the WIRE_BUILD_EXTRA=<file or url>
# argument or environment variable; set it to an empty string to skip.
WIRE_BUILD_EXTRA="${WIRE_BUILD_EXTRA-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/extra-charts.json}"
# Default exclude lists
HELM_CHART_EXCLUDE_LIST="inbucket,wire-server-enterprise,demo-smtp"
# Charts deleted from wire-server (wireapp/wire-server#5764), never bundled.
# rabbitmq is deleted there too, but the demo still deploys it in-cluster, so
# the builds that do not need it exclude it themselves.
DELETED_CHARTS="aws-ingress,aws-storage,calling-test,demo-smtp,elasticsearch-curator,fake-aws,fluent-bit,kibana,outlook-addin"
# Charts nothing in this repo deploys and which have no example values, so their
# images can't be determined:
# - elasticsearch-migrate: only for manual index migrations; its default image tag
#   is `do-not-use`
# - wire-ingress: needs an Envoy Gateway, which is not bundled, and Kubernetes >= 1.33
UNSUPPORTED_CHARTS="elasticsearch-migrate,wire-ingress"

# Parse the arguments
for arg in "$@"
do
  case $arg in
    OUTPUT_DIR=*)
      OUTPUT_DIR="${arg#*=}"
      ;;
    HELM_CHART_EXCLUDE_LIST=*)
      HELM_CHART_EXCLUDE_LIST="${arg#*=}"
      ;;
    WIRE_BUILD=*)
      WIRE_BUILD="${arg#*=}"
      ;;
    WIRE_BUILD_BASE=*)
      WIRE_BUILD_BASE="${arg#*=}"
      ;;
    WIRE_BUILD_EXTRA=*)
      WIRE_BUILD_EXTRA="${arg#*=}"
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

# Check if OUTPUT_DIR is set
if [[ -z "$OUTPUT_DIR" ]]; then
  echo "usage: $0 OUTPUT_DIR=\"output-dir\" [HELM_CHART_EXCLUDE_LIST=\"chart1,chart2,...\"] [WIRE_BUILD=\"build.json-url\"] [WIRE_BUILD_BASE=\"build.json-url\"] [WIRE_BUILD_EXTRA=\"build.json-file-or-url\"]" >&2
  exit 1
fi

echo "Pulling Helm charts in $OUTPUT_DIR"

HELM_CHART_EXCLUDE_LIST=$(echo "${HELM_CHART_EXCLUDE_LIST},${DELETED_CHARTS},${UNSUPPORTED_CHARTS}" | jq -R 'split(",") | map(select(. != "")) | unique')
echo "Excluding following charts from the release: $HELM_CHART_EXCLUDE_LIST"

wire_build_chart_release () {

  wire_build="$1"
  wire_build_base="$2"
  curl -fsSL "$wire_build" -o "${OUTPUT_DIR}/build.json"
  cp "${OUTPUT_DIR}/build.json" "${OUTPUT_DIR}/build-top.json"
  if [[ -n "$wire_build_base" ]]; then
    curl -fsSL "$wire_build_base" -o "${OUTPUT_DIR}/build-base.json"
    echo "Charts taken from base build.json ${wire_build_base}:" >&2
    jq -r --slurpfile top "${OUTPUT_DIR}/build.json" \
      '.helmCharts | to_entries[] | select($top[0].helmCharts[.key] == null) | "  \(.key) \(.value.version)"' \
      "${OUTPUT_DIR}/build-base.json" >&2
    # merged build.json: base charts, overridden by the charts of WIRE_BUILD
    jq --slurpfile top "${OUTPUT_DIR}/build.json" \
      '.helmCharts += $top[0].helmCharts | .version = $top[0].version' \
      "${OUTPUT_DIR}/build-base.json" > "${OUTPUT_DIR}/build-merged.json"
    mv "${OUTPUT_DIR}/build-merged.json" "${OUTPUT_DIR}/build.json"
    rm "${OUTPUT_DIR}/build-base.json"
  fi
  if [[ -n "$WIRE_BUILD_EXTRA" ]]; then
    if [[ -f "$WIRE_BUILD_EXTRA" ]]; then
      cp "$WIRE_BUILD_EXTRA" "${OUTPUT_DIR}/build-extra.json"
    else
      curl -fsSL "$WIRE_BUILD_EXTRA" -o "${OUTPUT_DIR}/build-extra.json"
    fi
    echo "Charts taken from extra build.json ${WIRE_BUILD_EXTRA}:" >&2
    jq -r '.helmCharts | to_entries[] | "  \(.key) \(.value.version)"' "${OUTPUT_DIR}/build-extra.json" >&2
    # extra charts override the base, but not the charts of WIRE_BUILD
    jq --slurpfile extra "${OUTPUT_DIR}/build-extra.json" --slurpfile top "${OUTPUT_DIR}/build-top.json" \
      '.helmCharts += $extra[0].helmCharts | .helmCharts += $top[0].helmCharts' \
      "${OUTPUT_DIR}/build.json" > "${OUTPUT_DIR}/build-merged.json"
    mv "${OUTPUT_DIR}/build-merged.json" "${OUTPUT_DIR}/build.json"
    rm "${OUTPUT_DIR}/build-extra.json"
  fi
  rm "${OUTPUT_DIR}/build-top.json"
  jq -r --argjson HELM_CHART_EXCLUDE_LIST "$HELM_CHART_EXCLUDE_LIST" '
  .helmCharts
  | with_entries(select(.key as $k | $HELM_CHART_EXCLUDE_LIST | index($k) | not))
  | to_entries
  | map("\(.key) \(.value.repo) \(.value.version)")
  | join("\n")
  ' "${OUTPUT_DIR}/build.json"
}

# Log in to an OCI registry once, if credentials are available
# (OCI_REGISTRY_USERNAME / OCI_REGISTRY_PASSWORD). Public charts are pulled
# anonymously when no credentials are set.
declare -A registry_logged_in
oci_registry_login() {
  local registry="$1"
  if [[ -n "${registry_logged_in[$registry]}" || -z "${OCI_REGISTRY_USERNAME:-}" ]]; then
    return 0
  fi
  echo "Logging in to OCI registry $registry as $OCI_REGISTRY_USERNAME"
  helm registry login "$registry" --username "$OCI_REGISTRY_USERNAME" --password-stdin <<< "${OCI_REGISTRY_PASSWORD:?OCI_REGISTRY_PASSWORD must be set}"
  registry_logged_in[$registry]=1
}

# pull_charts() accepts charts in format
# <chart-name> <repo-url> <chart-version>
# on stdin.
# For OCI charts, <repo-url> is the full chart reference
# (e.g. oci://quay.io/wire/charts/dev/wire-server), whose last path segment
# may differ from <chart-name> (e.g. webapp -> wire-webapp).
# Every chart is extracted to ${OUTPUT_DIR}/charts/<chart-name>.
pull_charts() {
  echo "Pulling charts into ${OUTPUT_DIR}/charts ..."
  mkdir -p "${OUTPUT_DIR}"/charts

  home=$(mktemp -d)
  export HELM_CACHE_HOME="$home"
  export HELM_DATA_HOME="$home"
  export HELM_CONFIG_HOME="$home"

  declare -A repos
  # needed to handle associative array lookup
  set +u

  while IFS=$'\n' read -r line
  do
    echo "$line"
    IFS=$' ' read -r -a parts <<< "$line"
    name=${parts[0]}
    repo=${parts[1]}
    version=${parts[2]}

    if [[ "$repo" == oci://* ]]; then
      # OCI charts are pulled directly by reference, no helm repo add needed
      registry=${repo#oci://}
      oci_registry_login "${registry%%/*}"
      chart_ref="$repo"
    else
      # For traditional repos, add and update only on first encounter
      repo_short_name=${repos[$repo]}
      if [ "$repo_short_name" == "" ]; then
        n=${#repos[@]}
        repo_short_name="repo_$((n+1))"
        repos[$repo]=$repo_short_name
        helm repo add "$repo_short_name" "$repo"
        helm repo update "$repo_short_name"
      fi
      chart_ref="$repo_short_name/$name"
    fi

    # untar into a scratch dir, then move to charts/<name> so the layout does
    # not depend on the chart's own name
    untar_dir=$(mktemp -d)
    helm pull --version "$version" --untar --untardir "$untar_dir" "$chart_ref"
    # helm also creates an empty dir named after the OCI reference when it
    # differs from the chart name (wire-webapp vs webapp): take the dir that
    # holds Chart.yaml
    chart_yaml=("$untar_dir"/*/Chart.yaml)
    if [[ ${#chart_yaml[@]} -ne 1 || ! -f "${chart_yaml[0]}" ]]; then
      echo "Expected exactly one chart in $untar_dir for $chart_ref, found: ${chart_yaml[*]}" >&2
      exit 1
    fi
    rm -rf "${OUTPUT_DIR:?}/charts/${name}"
    mv "$(dirname "${chart_yaml[0]}")" "${OUTPUT_DIR}/charts/${name}"
    rm -rf "$untar_dir"
  done
  echo "Pulling charts done."

}

wire_build_chart_release "$WIRE_BUILD" "$WIRE_BUILD_BASE" | pull_charts
