#!/usr/bin/env bash
# Writes the notes of an image release (Markdown, on stdout): the security fixes and the
# package changes since an earlier image. Used by .github/workflows/build.yml (compared with
# the previous build) and promote.yml (compared with the previous stable release).
#
# Usage: release-notes.sh OLD_TAG OLD_PACKAGES NEW_TAG NEW_PACKAGES
#   *_PACKAGES   the images' package lists ("name version" lines, published as .packages)
#
# The security fixes come from security-fixes.py, which also explains its environment.
set -euo pipefail

old_tag=$1
old_packages_file=$2
new_tag=$3
new_packages_file=$4
repo=${GITHUB_REPOSITORY:?}
scripts=$(cd "$(dirname "$0")" && pwd)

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

# Prints issue numbers (CVE-1,CVE-2) as links.
link_issues() {
  local links=()
  local issue
  for issue in ${1//,/ }; do
    case $issue in
      CVE-*) links+=("[$issue](https://www.cve.org/CVERecord?id=$issue)") ;;
      AVG-*) links+=("[$issue](https://security.archlinux.org/$issue)") ;;
      *) links+=("$issue") ;;   # GHSA: only on the project's own page
    esac
  done
  local text
  text=$(printf '%s, ' "${links[@]}")
  echo "${text%, }"
}

# Security fixes that the new image has and the old one did not. Long lists are collapsed.
unavailable=()
security_ok=true
"$scripts/security-fixes.py" "$old_packages_file" "$new_packages_file" > "$work/fixes.tsv" ||
  security_ok=false
chrome_total=0
chrome_releases=()
while IFS=$'\t' read -r kind name old_version new_version issues chrome_fixes chrome_link; do
  if [ "$kind" = unavailable ]; then
    unavailable+=("$name")
    continue
  fi
  if [ "$kind" = chrome ]; then
    chrome_total=$((chrome_total + chrome_fixes))
    chrome_releases+=("[$issues]($chrome_link) ($chrome_fixes)")
    continue
  fi
  separators=${issues//[^,]/}
  count=$((${#separators} + 1))
  change="**$name** $old_version → $new_version"
  if [ "$count" -le 5 ]; then
    echo "- $change: $(link_issues "$issues")" >> "$work/security"
  else
    echo "- $change: <details><summary>$count fixes</summary>$(link_issues "$issues" | sed -E 's/\[([^]]*)\]\(([^)]*)\)/<a href="\2">\1<\/a>/g')</details>" \
      >> "$work/security"
  fi
done < "$work/fixes.tsv"

# The kernel and Chromium fix too many issues to list here: link their own notes.
name=linux-tungsten
if [ -n "${old[$name]:-}" ] && [ -n "${new[$name]:-}" ]; then
  kernel=${new[$name]%-*}
  if [ "${old[$name]%-*}" != "$kernel" ]; then
    echo "- **$name** ${old[$name]} → ${new[$name]}: see the [kernel changelog](https://cdn.kernel.org/pub/linux/kernel/v${kernel%%.*}.x/ChangeLog-$kernel)" \
      >> "$work/security"
  fi
fi
name=trivalent
if [ -n "${old[$name]:-}" ] && [ -n "${new[$name]:-}" ] && [ "${old[$name]%-*}" != "${new[$name]%-*}" ]; then
  if [ "${#chrome_releases[@]}" -gt 0 ]; then
    links=$(printf '%s, ' "${chrome_releases[@]}")
    notes="$chrome_total fixes, in Chrome ${links%, }"
  else
    notes="see the [Chrome release notes](https://chromereleases.googleblog.com/search/label/Stable%20updates)"
  fi
  echo "- **$name** ${old[$name]} → ${new[$name]}: $notes" >> "$work/security"
fi

echo "Changes since [$old_tag](https://github.com/$repo/releases/tag/$old_tag)."
echo
echo "### Security fixes"
echo
if [ -s "$work/security" ]; then
  LC_ALL=C sort "$work/security"
elif [ "$security_ok" = true ]; then
  echo "None known for the updated packages."
fi
if [ "$security_ok" = false ]; then
  echo
  echo "The security trackers could not be read for this release."
elif [ "${#unavailable[@]}" -gt 0 ]; then
  echo
  echo "Possibly incomplete: no data from ${unavailable[*]} for this release."
fi
echo
echo "From the security data of Arch, Alpine and Debian, the projects' advisories on GitHub and Chrome's announcements."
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
