#!/usr/bin/env bash
# Works out the rollback protection epoch (TUNGSTEN_EPOCH) of a new image, for build.sh.
#
# The epoch goes up by one over the previous image's when the new image fixes something:
#   - a package on the watchlist (rollback-watchlist) has a new upstream version, or
#   - the security trackers (security-fixes.py) list a fix that the new image has and the
#     previous one did not.
# It is never lower than the number in the rollback-epoch file, which can be raised by hand.
#
# Usage: rollback-epoch.sh NEW_PACKAGES [PREVIOUS_IMAGE_DIR]
#   NEW_PACKAGES         the new image's package list ("name version" lines, pacman -Q)
#   PREVIOUS_IMAGE_DIR   the previous image's .packages and .epoch files; without it (local
#                        builds, or the first build with this script), the rollback-epoch
#                        file alone sets the epoch
#
# Prints the epoch on stdout, and why it changed on stderr.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
manual_epoch_file=$repo_root/rollback-epoch
watchlist_file=$repo_root/rollback-watchlist

new_packages_file=$1
previous_dir=${2:-}

is_number() {
  [[ $1 =~ ^[1-9][0-9]{0,8}$ ]]
}

# A package version without its pkgrel: "1:26.3.1-3" -> "1:26.3.1".
upstream_version() {
  local version=$1
  echo "${version%-*}"
}

# Reads a package list into the associative array named by $2.
read_package_list() {
  local file=$1
  local -n packages=$2
  local name version
  while read -r name version; do
    packages[$name]=$version
  done < "$file"
}

# True when the package name matches a pattern in the watchlist.
is_watched() {
  local name=$1
  local pattern
  for pattern in "${watch_patterns[@]}"; do
    # shellcheck disable=SC2053  # the pattern is a glob on purpose
    if [[ $name == $pattern ]]; then
      return 0
    fi
  done
  return 1
}

manual_epoch=$(cat "$manual_epoch_file")
if ! is_number "$manual_epoch"; then
  echo "rollback-epoch: not a number: $manual_epoch" >&2
  exit 1
fi

# Without a previous image there is nothing to compare.
previous_packages_file=
previous_epoch_file=
if [ -n "$previous_dir" ]; then
  previous_packages_file=$(find "$previous_dir" -maxdepth 1 -name '*.packages' | head -n 1)
  previous_epoch_file=$(find "$previous_dir" -maxdepth 1 -name '*.epoch' | head -n 1)
fi
if [ -z "$previous_packages_file" ] || [ -z "$previous_epoch_file" ]; then
  echo "rollback epoch: no previous image to compare with, using rollback-epoch ($manual_epoch)" >&2
  echo "$manual_epoch"
  exit 0
fi

previous_epoch=$(cat "$previous_epoch_file")
if ! is_number "$previous_epoch"; then
  echo "rollback epoch: the previous image's epoch is not a number: $previous_epoch" >&2
  exit 1
fi

declare -A new_packages=()
declare -A previous_packages=()
read_package_list "$new_packages_file" new_packages
read_package_list "$previous_packages_file" previous_packages

# The watchlist, without comments and empty lines.
watch_patterns=()
while read -r line; do
  line=${line%%#*}
  line=${line//[[:space:]]/}
  if [ -n "$line" ]; then
    watch_patterns+=("$line")
  fi
done < "$watchlist_file"

reasons=()

# 1. Watched packages with a new upstream version.
for name in "${!new_packages[@]}"; do
  if ! is_watched "$name"; then
    continue
  fi
  old_version=${previous_packages[$name]:-}
  new_version=${new_packages[$name]}
  if [ -z "$old_version" ]; then
    continue   # new in this image: nothing older to protect against
  fi
  if [ "$(upstream_version "$old_version")" != "$(upstream_version "$new_version")" ]; then
    reasons+=("$name $old_version -> $new_version")
  fi
done

# 2. Fixes listed by the security trackers. Without them the watchlist still counts: the
# build goes on. Trivalent's Chrome releases are not needed here: it is on the watchlist.
fixes_file=$(mktemp)
trap 'rm -f "$fixes_file"' EXIT
if ! "$repo_root/scripts/security-fixes.py" "$previous_packages_file" "$new_packages_file" > "$fixes_file"; then
  echo "rollback epoch: the security trackers could not be read; only the watchlist counts" >&2
fi
while IFS=$'\t' read -r kind name old_version new_version issues _; do
  if [ "$kind" = fix ]; then
    reasons+=("$name $old_version -> $new_version, security fixes: ${issues//,/, }")
  fi
done < "$fixes_file"

epoch=$previous_epoch
if [ ${#reasons[@]} -gt 0 ]; then
  epoch=$((previous_epoch + 1))
  echo "rollback epoch: $previous_epoch -> $epoch, for:" >&2
  printf '  %s\n' "${reasons[@]}" | sort >&2
else
  echo "rollback epoch: stays $epoch (no security-relevant changes)" >&2
fi

if [ "$manual_epoch" -gt "$epoch" ]; then
  echo "rollback epoch: raised to $manual_epoch by the rollback-epoch file" >&2
  epoch=$manual_epoch
fi

echo "$epoch"
