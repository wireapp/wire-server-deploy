#!/usr/bin/env bash
# This consumes a list of containers from stdin and produces a `skopeo sync`
# dir at $1.
#
# Before downloading anything, all requested images are checked for existence
# (manifest lookup only, in parallel). Missing or unauthorized images fail the
# run within a minute instead of after the preceding downloads. Set
# SKIP_IMAGE_PREFLIGHT=1 to disable the check.
#
# Images are downloaded in parallel, IMAGE_DOWNLOAD_JOBS at a time (default 4).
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
export output_dir_abs
image_download_jobs="${IMAGE_DOWNLOAD_JOBS:-4}"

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
export -f trim_image image_filename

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

# Only check and download images that are not there yet, each of them once.
pending=()
declare -A seen=()
for image in "${images[@]}"; do
  filename=$(image_filename "$image")
  [[ -n "${seen[$filename]:-}" ]] && continue
  seen[$filename]=1
  if [[ -s "${output_dir_abs}/${filename}.tar" ]]; then
    echo "Skipping ${filename}…"
  else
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

# Downloads a single image to $output_dir_abs.
# If this errors out for you, copy default-policy.json from the skopeo repo to
# /etc/containers/policy.json
download_image() {
  local image="$1" image_trimmed image_path tmp_path err_file attempt rc
  local creds=()
  image_trimmed=$(trim_image "$image")
  image_path="${output_dir_abs}/$(image_filename "$image").tar"
  tmp_path="${image_path}.tmp"
  err_file="${image_path}.err"

  # All of these images should be publicly fetchable, especially given we
  # ship public tarballs containing these images.
  # ci.sh already honors DOCKER_LOGIN, so do the same here, otherwise
  # fallback to unauthorized fetching.
  if [[ -n "${DOCKER_LOGIN:-}" && "$image" =~ quay.io/wire ]]; then
    creds=(--src-creds "$DOCKER_LOGIN")
  fi

  for attempt in {1..5}; do
    echo "Attempt $attempt/5 for $image_trimmed"
    rm -f "$tmp_path"

    rc=0
    skopeo copy --insecure-policy \
      "${creds[@]}" \
      --retry-times 10 \
      "docker://$image_trimmed" \
      "docker-archive:${tmp_path}" \
      --additional-tag "$image" 2>"$err_file" || rc=$?
    cat "$err_file"

    if [[ $rc -eq 0 && -s "$tmp_path" ]]; then
      mv "$tmp_path" "$image_path"
      rm -f "$err_file"
      return 0
    fi

    if grep -qiE "$PERMANENT_ERROR_PATTERN" "$err_file"; then
      echo "Fetch failed for $image_trimmed with rc=$rc; permanent registry error, not retrying"
      break
    fi

    if [[ $attempt -lt 5 ]]; then
      echo "Fetch failed for $image_trimmed with rc=$rc; retrying…"
      sleep $((attempt * 20))
    fi
  done

  rm -f "$tmp_path" "$err_file"
  return 1
}

# Runs download_image and prints its output in one piece once it is done, so
# that the output of parallel downloads doesn't get mixed up.
download_job() {
  local image="$1" start=$SECONDS output rc=0
  echo "Fetching $(image_filename "$image")…"
  output=$(download_image "$image" 2>&1) || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf '%s\nERROR: failed to fetch %s after retries\n' "$output" "$image" >&2
    return 255 # makes xargs start no further downloads
  fi
  printf '%s\nFetched %s in %ss\n' "$output" "$image" "$((SECONDS - start))"
}
export -f download_image download_job

rc=0
if [[ ${#pending[@]} -gt 0 ]]; then
  # shellcheck disable=SC2016 # $1 is expanded by the inner bash
  printf '%s\n' "${pending[@]}" |
    xargs -r -d '\n' -P "$image_download_jobs" -I{} bash -c 'download_job "$1"' _ {} || rc=$?
fi

# Add the images to index.txt and images.json in the order they were requested.
# Done here and not in the jobs, as both files are shared. After a failure the
# finished images are added too, because the next run skips their download.
touch "${output_dir_abs}/index.txt"
for image in "${images[@]}"; do
  filename="$(image_filename "$image").tar"
  if [[ -s "${output_dir_abs}/${filename}" ]] && ! grep -qxF "$filename" "${output_dir_abs}/index.txt"; then
    echo "$filename" >> "${output_dir_abs}/index.txt"
    create-build-entry "$image" "$output_dir"
  fi
done

if [[ $rc -ne 0 ]]; then
  echo "ERROR: not all images could be downloaded" >&2
  exit 1
fi
