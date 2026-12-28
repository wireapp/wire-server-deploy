#!/usr/bin/env bash
# This consumes a list of containers from stdin and produces a `skopeo sync`
# dir at $1.
#
# Before downloading anything, all requested images are checked for existence
# (manifest lookup only, in parallel). Missing or unauthorized images fail the
# run within a minute instead of after the preceding downloads. Set
# SKIP_IMAGE_PREFLIGHT=1 to disable the check.
set -eou pipefail

if [[ ! $# -eq 1 ]]; then
  echo "usage: $0 OUTPUT-DIR" >&2
  exit 1
fi

export HTTP_TIMEOUT=600     # Timeout in seconds (default is typically 90)
export REGISTRY_TIMEOUT=600 # Registry specific timeout

output_dir=$1
mkdir -p "$1"
output_dir_abs="$(realpath "$1")"

# Registry errors that will not go away by retrying.
PERMANENT_ERROR_PATTERN='manifest unknown|unauthorized|denied|name unknown|not found'
export PERMANENT_ERROR_PATTERN

# If an image has both a tag and digest, remove the tag. Return the original if there is no match.
trim_image() {
  sed -E 's/(.+)(:.+(@.+))/\1\3/' <<< "$1"
}

# sanitize the image file name, replace slashes and colons with underscores
image_filename() {
  sed -r "s/[:\/]/_/g" <<< "$1"
}

# Checks that a single image's manifest is fetchable. Prints a MISSING line on
# permanent errors and a WARN line on other (possibly transient) errors.
preflight_image() {
  local image="$1" image_trimmed err rc=0
  image_trimmed=$(sed -E 's/(.+)(:.+(@.+))/\1\3/' <<< "$image")
  if [[ -n "${DOCKER_LOGIN:-}" && "$image" =~ quay.io/wire ]]; then
    err=$(skopeo inspect --raw --retry-times 3 --creds "$DOCKER_LOGIN" "docker://$image_trimmed" 2>&1 >/dev/null) || rc=$?
  else
    err=$(skopeo inspect --raw --retry-times 3 "docker://$image_trimmed" 2>&1 >/dev/null) || rc=$?
  fi
  if [[ $rc -ne 0 ]]; then
    if grep -qiE "$PERMANENT_ERROR_PATTERN" <<< "$err"; then
      echo "MISSING $image: $(tail -n1 <<< "$err")"
    else
      echo "WARN $image: $(tail -n1 <<< "$err")"
    fi
  fi
}
export -f preflight_image

images=()
while IFS= read -r image; do
  [[ -z "$image" ]] && continue
  images+=("$image")
done

# Only check images that are not already downloaded.
pending=()
for image in "${images[@]}"; do
  if [[ ! -s "${output_dir_abs}/$(image_filename "$image").tar" ]]; then
    pending+=("$image")
  fi
done

if [[ "${SKIP_IMAGE_PREFLIGHT:-}" != "1" && ${#pending[@]} -gt 0 ]]; then
  echo "Preflight: checking ${#pending[@]} image(s) exist before downloading…"
  # shellcheck disable=SC2016 # $1 is expanded by the inner bash
  preflight_result=$(printf '%s\n' "${pending[@]}" | xargs -r -d '\n' -P 8 -I{} bash -c 'preflight_image "$1"' _ {})
  if grep -q '^WARN ' <<< "$preflight_result"; then
    echo "Preflight warnings (will be retried during download):"
    grep '^WARN ' <<< "$preflight_result"
  fi
  if grep -q '^MISSING ' <<< "$preflight_result"; then
    echo "ERROR: the following images are missing or not accessible:" >&2
    grep '^MISSING ' <<< "$preflight_result" >&2
    exit 1
  fi
  echo "Preflight: OK"
fi

# Download all the docker images into $1, and append its name to an index.txt
# If this errors out for you, copy default-policy.json from the skopeo repo to
# /etc/containers/policy.json
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

for image in "${images[@]}"; do

  image_filename=$(image_filename "$image")
  image_path="${output_dir_abs}/${image_filename}.tar"

  if [[ -s "$image_path" ]]; then
    echo "Skipping $image_filename…"
    continue
  fi

  echo "Fetching $image_filename…"

  # All of these images should be publicly fetchable, especially given we
  # ship public tarballs containing these images.
  # ci.sh already honors DOCKER_LOGIN, so do the same here, otherwise
  # fallback to unauthorized fetching.

  image_trimmed=$(trim_image "$image")

  tmp_path="${image_path}.tmp"
  rm -f "$tmp_path"

  success=false

  for attempt in {1..5}; do
    echo "Attempt $attempt/5 for $image_trimmed"

    rc=0
    if [[ -n "${DOCKER_LOGIN:-}" && "$image" =~ quay.io/wire ]]; then
      skopeo copy --insecure-policy \
        --src-creds "$DOCKER_LOGIN" \
        --retry-times 10 \
        "docker://$image_trimmed" \
        "docker-archive:${tmp_path}" \
        --additional-tag "$image" 2>"$err_file" || rc=$?
    else
      skopeo copy --insecure-policy \
        --retry-times 10 \
        "docker://$image_trimmed" \
        "docker-archive:${tmp_path}" \
        --additional-tag "$image" 2>"$err_file" || rc=$?
    fi
    cat "$err_file" >&2

    if [[ $rc -eq 0 && -s "$tmp_path" ]]; then
      mv "$tmp_path" "$image_path"
      success=true
      break
    fi

    rm -f "$tmp_path"

    if grep -qiE "$PERMANENT_ERROR_PATTERN" "$err_file"; then
      echo "Fetch failed for $image_trimmed with rc=$rc; permanent registry error, not retrying"
      break
    fi

    echo "Fetch failed for $image_trimmed with rc=$rc; retrying…"
    sleep $((attempt * 20))
  done

  if [[ "$success" != true ]]; then
    echo "ERROR: failed to fetch $image after retries" >&2
    exit 1
  fi

  echo "${image_filename}.tar" >> "${output_dir_abs}/index.txt"
  create-build-entry "$image" "$output_dir"
done
