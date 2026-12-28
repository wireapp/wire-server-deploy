#!/usr/bin/env bash
# This consumes a list of helm charts from stdin.
# It will invoke helm template on each of them, passing in values from our
# examples in values/, and obtain the list of container images for each of
# those.
# Images a chart declares in its `helm.sh/images` annotation (HIP-15), including
# those of its subcharts, are added too: these also cover optional features which
# our example values leave disabled. ANNOTATED_IMAGE_IGNORE_FILE lists annotated
# images we do not want.
# The list is sorted and deduplicated, then printed to stdout.
#
# Exits non-zero (after processing all charts) if a chart can't be rendered or uses
# an image with a `latest` tag, because its images would be missing in the bundle.
set -euo pipefail

VALUES_DIR=""
HELM_IMAGE_TREE_FILE=""
VALUES_TYPE=""
ANNOTATED_IMAGE_IGNORE_FILE=""

# Extract images using yq-go (v4+) syntax
# Note: This requires yq-go to be in PATH (see default.nix)
extract_images() {
  yq eval '.. | select(has("image")) | .image' "$1" 2>/dev/null || true
}

# Succeeds if the chart itself has a HIP-15 annotation (an empty list counts:
# "this chart has no images").
has_images_annotation() {
  [[ "$(yq eval '.annotations | has("helm.sh/images")' "$1/Chart.yaml" 2>/dev/null)" == "true" ]]
}

# Print the images from the HIP-15 annotations of a chart and its subcharts.
annotated_images() {
  local chart_yaml annotation
  while IFS= read -r chart_yaml; do
    annotation=$(yq eval '.annotations["helm.sh/images"] // ""' "$chart_yaml")
    [[ -z "$annotation" ]] && continue
    yq eval '.[].image' - <<< "$annotation"
  done < <(find "$1" -name Chart.yaml | sort)
}

# docker.io/library/alpine:3 and alpine:3 are the same image
normalize_images() {
  sed -E 's#^docker\.io/##; s#^library/##'
}

# Drop images matching a pattern in ANNOTATED_IMAGE_IGNORE_FILE.
filter_ignored() {
  if [[ -n "$ANNOTATED_IMAGE_IGNORE_FILE" ]]; then
    grep -vE -f <(grep -vE '^[[:space:]]*(#|$)' "$ANNOTATED_IMAGE_IGNORE_FILE") || true
  else
    cat
  fi
}

# Parse the arguments
for arg in "$@"
do
  case $arg in
    VALUES_DIR=*)
      VALUES_DIR="${arg#*=}"
      ;;
    HELM_IMAGE_TREE_FILE=*)
      HELM_IMAGE_TREE_FILE="${arg#*=}"
      ;;
    VALUES_TYPE=*)
      VALUES_TYPE="${arg#*=}"
      ;;
    ANNOTATED_IMAGE_IGNORE_FILE=*)
      ANNOTATED_IMAGE_IGNORE_FILE="${arg#*=}"
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$VALUES_DIR" || -z "$HELM_IMAGE_TREE_FILE" || -z "$VALUES_TYPE" ]]; then
  echo "Error: VALUES_DIR, HELM_IMAGE_TREE_FILE and VALUES_TYPE must be provided." >&2
  echo "Usage: $0 VALUES_DIR=<path> HELM_IMAGE_TREE_FILE=<file> VALUES_TYPE=<type> [ANNOTATED_IMAGE_IGNORE_FILE=<file>]" >&2
  exit 1
fi

if [[ -n "$ANNOTATED_IMAGE_IGNORE_FILE" && ! -r "$ANNOTATED_IMAGE_IGNORE_FILE" ]]; then
  echo "Error: cannot read ANNOTATED_IMAGE_IGNORE_FILE $ANNOTATED_IMAGE_IGNORE_FILE" >&2
  exit 1
fi

# create a dependency tree between helm chart and images
append_chart_entry() {
  local chart=$1
  local images=$2
  local json_file=$3

  if [ ! -f "$json_file" ]; then
    echo '[]' > "$json_file"
  fi

  existing_content=$(jq '.' "$json_file")
  new_entry=$(jq -n --arg chart "$chart" --argjson images "$images" '{"chart": $chart, "images": $images}')
  updated_content=$(echo "$existing_content" | jq --argjson new_entry "$new_entry" '. += [$new_entry]')
  echo "$updated_content" | jq '.' > "$json_file"
}

# Images need an explicit tag or digest. Images tagged `latest` are left out here
# and reported as a failure at the end.
function optionally_complain() {
  while IFS= read -r image; do
    if [[ $image =~ ":latest" ]]; then
      echo "Container $image with a latest tag found. Fix this chart. not compatible with offline. Components need explicit tags for that" >&2
    elif [[ $image =~ ":" ]]; then
      echo "$image"
    elif [[ $image =~ "@" ]]; then
      echo "$image"
    else
      echo "Container $image without a tag found or pin found. Aborting! Fix this chart. not compatible with offline. Components need explicit tags for that" >&2
      exit 1
    fi
  done
}

images=""
failures=()
# For each helm chart passed in from stdin, use the example values to
# render the charts, and assemble the list of images this would fetch.
chart_count=0
while IFS= read -r chart; do
  chart_count=$((chart_count + 1))
  echo "[$chart_count] Running helm template on chart ${chart}…" >&2
  set +e  # Temporarily disable exit on error
  # Determine values file to use (prod first, then demo as fallback)
  values_file=""
  if [[ -f "${VALUES_DIR}"/$(basename "${chart}")/"${VALUES_TYPE}"-values.example.yaml ]]; then
    values_file="${VALUES_DIR}/$(basename "${chart}")/${VALUES_TYPE}-values.example.yaml"
  elif [[ -f "${VALUES_DIR}"/$(basename "${chart}")/demo-values.example.yaml ]]; then
    values_file="${VALUES_DIR}/$(basename "${chart}")/demo-values.example.yaml"
    echo "Using demo values for $(basename $chart) (no ${VALUES_TYPE} values found)" >&2
  fi

  # Determine secrets file to use
  secrets_file=""
  if [[ -f "${VALUES_DIR}"/$(basename "${chart}")/"${VALUES_TYPE}"-secrets.example.yaml ]]; then
    secrets_file="${VALUES_DIR}/$(basename "${chart}")/${VALUES_TYPE}-secrets.example.yaml"
  elif [[ -f "${VALUES_DIR}"/$(basename "${chart}")/demo-secrets.example.yaml ]]; then
    secrets_file="${VALUES_DIR}/$(basename "${chart}")/demo-secrets.example.yaml"
  fi

  # Save helm output to temp file to check exit code before parsing
  # This prevents yq from attempting to parse helm error messages
  temp_helm_output=$(mktemp)
  helm template "${chart}" \
    $( [[ -n "$values_file" ]] && echo "-f $values_file" ) \
    $( [[ -n "$secrets_file" ]] && echo "-f $secrets_file" ) \
    > "$temp_helm_output" 2>&1

  helm_exit_code=$?

  # Extract images using version-appropriate yq syntax
  if [[ $helm_exit_code -eq 0 ]]; then
    raw_images=$(extract_images "$temp_helm_output" | grep -v "^null$" | grep -v "^---$" | grep -v "^$" || true)
  else
    raw_images=""
  fi

  set -e  # Re-enable exit on error

  if [[ $helm_exit_code -ne 0 ]]; then
    # Without values, many charts refuse to render. That's fine if the chart lists
    # its images itself. With a values file, the values are broken, or may override
    # images, so the annotation is not enough.
    if [[ -z "$values_file" ]] && has_images_annotation "$chart"; then
      echo "WARNING: Failed to render chart $(basename "$chart") without values, using its helm.sh/images annotation only" >&2
    else
      echo "ERROR: Failed to process chart $(basename $chart)" >&2
      failures+=("$(basename "$chart"): helm template failed (values file: ${values_file:-none})")
    fi
    echo "Chart path: $chart" >&2
    echo "Values file: ${values_file:-none}" >&2
    echo "Secrets file: ${secrets_file:-none}" >&2
    echo "Helm error output:" >&2
    cat "$temp_helm_output" >&2
    echo "Try running: helm template $chart $([ -n "$values_file" ] && echo "-f $values_file") $([ -n "$secrets_file" ] && echo "-f $secrets_file")" >&2
    raw_images=""
  fi

  rm -f "$temp_helm_output"

  # Add annotated images that were not rendered
  annotated=$(annotated_images "$chart" | filter_ignored)
  if [[ -n "$annotated" ]]; then
    rendered_normalized=$(normalize_images <<< "$raw_images")
    while IFS= read -r image; do
      if ! grep -qxF "$(normalize_images <<< "$image")" <<< "$rendered_normalized"; then
        echo "Adding image from chart annotation: $image" >&2
        raw_images+=$'\n'"$image"
      fi
    done < <(sort -u <<< "$annotated")
  fi

  while IFS= read -r image; do
    failures+=("$(basename "$chart"): image $image has a latest tag")
  done < <(grep ':latest' <<< "$raw_images" | sort -u)

  # Process extracted images
  if [[ -n "$raw_images" ]]; then
    current_images=$(echo "$raw_images" | grep -v "^$" | optionally_complain | sort -u)
  else
    current_images=""
  fi

  images+="$current_images\n"
  if [[ -n "$current_images" ]]; then
    current_images=$(echo "$current_images" | awk NF)
    image_array=$(jq -Rn --arg images "$current_images" '$images | split("\n")')
    append_chart_entry "$(basename $chart)" "$image_array" "${HELM_IMAGE_TREE_FILE}"
  fi
done
echo -e "$images" | grep . | sort -u || true

if [[ ${#failures[@]} -gt 0 ]]; then
  echo "ERROR: the image list is incomplete:" >&2
  printf '  - %s\n' "${failures[@]}" >&2
  echo "Add or fix values/<chart>/${VALUES_TYPE}-values.example.yaml, or exclude the chart from the build." >&2
  exit 1
fi
