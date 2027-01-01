#!/usr/bin/env bash
# Starts an image build as soon as a security fix is out for a package in the newest image,
# instead of waiting for the scheduled build (every two days). Run every six hours by
# .github/workflows/security.yml. Such a build becomes stable on its own 24 hours later
# unless promoted earlier (.github/workflows/promote.yml).
#
# Compares the newest image's package list (<image>.packages, published with each build)
# with what the next build would install ([tungsten] first, then Arch's core and extra);
# security-fixes.py lists the fixes in between. Fixes the next build cannot pick up yet (a
# [tungsten] package that lags Arch, such as the -selinux builds) are reported, not built
# for: a rebuild would change nothing; the nightly updaters bring those.
set -euo pipefail
REPO=${GITHUB_REPOSITORY:?}
MIRROR=${ARCH_MIRROR:-https://geo.mirror.pkgbuild.com}
TUNGSTEN_REPO=${TUNGSTEN_REPO:-https://github.com/$REPO/releases/download/packages}
scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The newest build is always on the experimental channel.
asset=$(gh release view experimental --repo "$REPO" --json assets -q '.assets[].name' | grep '\.packages$' | head -1 || :)
if [ -z "$asset" ]; then
  echo "The newest image has no package list (built before this check existed); nothing to compare."
  exit 0
fi
gh release download experimental --repo "$REPO" --pattern "$asset" --dir "$work"
declare -A image=()
while read -r n v; do image[$n]=$v; done < "$work/$asset"

# What the next build would install: Arch's version, unless [tungsten] has the package.
# "arch" has Arch's own version of every package, also where [tungsten] replaces it.
declare -A next=() arch=()
for r in core extra; do
  curl -fsSL --proto '=https' "$MIRROR/$r/os/x86_64/$r.db" -o "$work/$r.db"
done
curl -fsSL --proto '=https' "$TUNGSTEN_REPO/tungsten.db" -o "$work/tungsten.db"
for r in core extra tungsten; do
  mkdir "$work/$r" && bsdtar -xf "$work/$r.db" -C "$work/$r"
  while read -r n v; do
    next[$n]=$v
    if [ "$r" != tungsten ]; then arch[$n]=$v; fi
  done < <(
    awk '/^%NAME%/{getline; n=$0} /^%VERSION%/{getline; print n, $0}' "$work"/$r/*/desc)
done

# The same packages as in the image, with the versions of the next build and of Arch.
for name in "${!image[@]}"; do
  if [ -n "${next[$name]:-}" ]; then
    echo "$name ${next[$name]}" >> "$work/next.packages"
  fi
  arch_version=${arch[${name%-selinux}]:-}
  if [ -n "$arch_version" ]; then
    echo "$name $arch_version" >> "$work/arch.packages"
  fi
done

# Prints the fixes a package list has and the image does not, one line for each package.
list_fixes() {
  local packages=$1
  local kind name old_version new_version detail count link
  while IFS=$'\t' read -r kind name old_version new_version detail count link; do
    case $kind in
      fix) echo "$name $old_version -> $new_version: ${detail//,/, }" ;;
      chrome)
        if [ "$count" -gt 0 ]; then
          echo "$name $old_version -> $new_version: $count fixes in Chrome $detail, $link"
        fi
        ;;
      unavailable) echo "::warning::no security data from $name" >&2 ;;
    esac
  done < "$packages"
}

export SECURITY_DATA_DIR=$work/security-data   # both runs use the same downloads
mkdir "$SECURITY_DATA_DIR"
"$scripts/security-fixes.py" "$work/$asset" "$work/next.packages" > "$work/next.fixes"
"$scripts/security-fixes.py" "$work/$asset" "$work/arch.packages" > "$work/arch.fixes"
list_fixes "$work/next.fixes" > "$work/build"
if [ "$(grep -cE '^unavailable.(Arch|Alpine|Debian)$' "$work/next.fixes")" -eq 3 ]; then
  echo "::error::none of the security trackers could be read"
  exit 1
fi
list_fixes "$work/arch.fixes" 2>/dev/null > "$work/arch"
mapfile -t build < "$work/build"

# In Arch, but not in the next build.
while read -r line; do
  name=${line%% *}
  if ! grep -q "^$name " "$work/build"; then
    echo "not fixable by a rebuild yet: $line"
  fi
done < "$work/arch"

if [ ${#build[@]} -eq 0 ]; then
  echo "No security fix waiting for the packages in $asset."
  exit 0
fi
for l in "${build[@]}"; do echo "fix available: $l"; done

# One build at a time, and none on top of a failed one: that needs fixing first (the
# failure was mailed), and retrying every six hours would only repeat it.
runs=$(gh run list --repo "$REPO" --workflow build.yml --limit 1 --json status,conclusion -q '.[0] | "\(.status) \(.conclusion)"')
case $runs in
  "completed failure"*) echo "The last image build failed: not starting another one."; exit 0 ;;
  "completed "*) ;;
  *) echo "An image build is already running or queued ($runs)."; exit 0 ;;
esac
gh workflow run build.yml --repo "$REPO" --ref master -f security=true
echo "Image build started for ${#build[@]} security updates."
{
  echo "### Image build started for security fixes"
  printf -- '- %s\n' "${build[@]}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
