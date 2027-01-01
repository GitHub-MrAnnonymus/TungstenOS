#!/usr/bin/env bash
# Writes the notes of an image release (Markdown, on stdout): the security fixes and the
# package changes since an earlier image. Used by .github/workflows/build.yml (compared with
# the previous build) and promote.yml (compared with the previous stable release).
#
# Usage: release-notes.sh OLD_TAG OLD_PACKAGES NEW_TAG NEW_PACKAGES
#   *_PACKAGES   the images' package lists ("name version" lines, published as .packages)
#
# TRACKER_FILE can name a local copy of the Arch Security Tracker's issue list.
set -euo pipefail

old_tag=$1
old_packages_file=$2
new_tag=$3
new_packages_file=$4
repo=${GITHUB_REPOSITORY:?}
tracker_url=https://security.archlinux.org/issues/all.json

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Reads a package list into the associative array named by $2.
read_package_list() {
  local file=$1
  local -n packages=$2
  local name version
  while read -r name version; do
    packages[$name]=$version
  done < "$file"
}

# Prints a collapsed list: a title and the lines of a file, or nothing for an empty file.
print_list() {
  local title=$1
  local file=$2
  if [ ! -s "$file" ]; then
    return
  fi
  echo
  echo "<details><summary>$title ($(wc -l < "$file"))</summary>"
  echo
  cat "$file"
  echo
  echo "</details>"
}

declare -A old=() new=()
read_package_list "$old_packages_file" old
read_package_list "$new_packages_file" new
if [ "${#old[@]}" -eq 0 ] || [ "${#new[@]}" -eq 0 ]; then
  echo "release-notes: empty package list" >&2
  exit 1
fi

# Package changes, in name order.
touch "$work/updated" "$work/added" "$work/removed" "$work/security"
while read -r name; do
  if [ -z "${old[$name]:-}" ]; then
    echo "- $name ${new[$name]}" >> "$work/added"
  elif [ -z "${new[$name]:-}" ]; then
    echo "- $name ${old[$name]}" >> "$work/removed"
  elif [ "${old[$name]}" != "${new[$name]}" ]; then
    echo "- $name ${old[$name]} → ${new[$name]}" >> "$work/updated"
  fi
done < <(printf '%s\n' "${!old[@]}" "${!new[@]}" | LC_ALL=C sort -u)

# Security fixes: advisories whose fixed version the new image has and the old one did not.
tracker_ok=true
if [ -n "${TRACKER_FILE:-}" ]; then
  cp "$TRACKER_FILE" "$work/tracker.json"
elif ! curl -fsSL --proto '=https' --retry 3 "$tracker_url" -o "$work/tracker.json"; then
  tracker_ok=false
fi
if [ "$tracker_ok" = true ]; then
  jq -r '.[] | select(.fixed != null and .status != "Not affected")
         | .packages[] as $package
         | [$package, .fixed, .name, .severity, (.issues | join(", "))] | @tsv' \
    "$work/tracker.json" > "$work/fixes.tsv" || tracker_ok=false
fi
if [ "$tracker_ok" = true ]; then
  while IFS=$'\t' read -r name fixed advisory severity issues; do
    # The tracker has Arch's names: the image may have the package's SELinux build instead.
    if [ -n "${new[$name-selinux]:-}" ]; then
      name=$name-selinux
    fi
    if [ -z "${old[$name]:-}" ] || [ -z "${new[$name]:-}" ]; then
      continue
    fi
    if [ "$(vercmp "${old[$name]}" "$fixed")" -lt 0 ] && [ "$(vercmp "${new[$name]}" "$fixed")" -ge 0 ]; then
      echo "- **$name** ${old[$name]} → ${new[$name]} ($severity): [$advisory](https://security.archlinux.org/$advisory), $issues" \
        >> "$work/security"
    fi
  done < "$work/fixes.tsv"
fi

echo "Changes since [$old_tag](https://github.com/$repo/releases/tag/$old_tag)."
echo
echo "### Security fixes"
echo
if [ "$tracker_ok" = false ]; then
  echo "The Arch Security Tracker could not be read for this release."
elif [ -s "$work/security" ]; then
  LC_ALL=C sort "$work/security"
else
  echo "None listed by the [Arch Security Tracker](https://security.archlinux.org) for the updated packages."
fi
echo
echo "### Packages"
if [ ! -s "$work/updated" ] && [ ! -s "$work/added" ] && [ ! -s "$work/removed" ]; then
  echo
  echo "No package changes."
fi
print_list "Updated" "$work/updated"
print_list "Added" "$work/added"
print_list "Removed" "$work/removed"
echo
echo "### TungstenOS"
echo
echo "[Changes to the system itself](https://github.com/$repo/compare/$old_tag...$new_tag)"
