#!/usr/bin/env bash
# Starts an image build as soon as Arch has fixed a security advisory for a package in the
# newest image, instead of waiting for the scheduled build (every two days). Run every six
# hours by .github/workflows/security.yml. Such a build becomes stable on its own 24 hours
# later unless promoted earlier (.github/workflows/promote.yml).
#
# Compares the newest image's package list (<image>.packages, published with each build)
# with the Arch Security Tracker: an advisory counts when the image has a version older
# than the fixed one and the next build would install the fix ([tungsten] first, then
# Arch's core and extra). Fixes the next build cannot pick up yet (a [tungsten] package
# that lags Arch, such as the -selinux builds) are reported, not built for: a rebuild
# would change nothing; the nightly updaters bring those.
set -euo pipefail
REPO=${GITHUB_REPOSITORY:?}
MIRROR=${ARCH_MIRROR:-https://geo.mirror.pkgbuild.com}
TUNGSTEN_REPO=${TUNGSTEN_REPO:-https://github.com/$REPO/releases/download/packages}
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
declare -A next=()
for r in core extra; do
  curl -fsSL --proto '=https' "$MIRROR/$r/os/x86_64/$r.db" -o "$work/$r.db"
done
curl -fsSL --proto '=https' "$TUNGSTEN_REPO/tungsten.db" -o "$work/tungsten.db"
for r in core extra tungsten; do
  mkdir "$work/$r" && bsdtar -xf "$work/$r.db" -C "$work/$r"
  while read -r n v; do next[$n]=$v; done < <(
    awk '/^%NAME%/{getline; n=$0} /^%VERSION%/{getline; print n, $0}' "$work"/$r/*/desc)
done

curl -fsSL --proto '=https' https://security.archlinux.org/issues/all.json -o "$work/avg.json"
build=() lagging=()
while IFS=$'\t' read -r pkg fixed avg severity; do
  # The tracker has Arch's names: the image may have the package's SELinux build instead.
  if [ -n "${image[$pkg-selinux]:-}" ]; then
    pkg=$pkg-selinux
  fi
  have=${image[$pkg]:-}
  [ -n "$have" ] || continue
  [ "$(vercmp "$have" "$fixed")" -lt 0 ] || continue
  avail=${next[$pkg]:-}
  line="$avg ($severity): $pkg $have -> fixed in $fixed"
  if [ -n "$avail" ] && [ "$(vercmp "$avail" "$fixed")" -ge 0 ]; then
    build+=("$line")
  else
    lagging+=("$line, next build would still have ${avail:-none}")
  fi
done < <(jq -r '.[] | select(.fixed != null and .status != "Not affected")
                | .packages[] as $p | [$p, .fixed, .name, .severity] | @tsv' "$work/avg.json")

for l in "${lagging[@]}"; do echo "not fixable by a rebuild yet: $l"; done
if [ ${#build[@]} -eq 0 ]; then
  echo "No fixed advisory for the packages in $asset."
  exit 0
fi
for l in "${build[@]}"; do echo "fixed upstream: $l"; done

# One build at a time, and none on top of a failed one: that needs fixing first (the
# failure was mailed), and retrying every six hours would only repeat it.
runs=$(gh run list --repo "$REPO" --workflow build.yml --limit 1 --json status,conclusion -q '.[0] | "\(.status) \(.conclusion)"')
case $runs in
  "completed failure"*) echo "The last image build failed: not starting another one."; exit 0 ;;
  "completed "*) ;;
  *) echo "An image build is already running or queued ($runs)."; exit 0 ;;
esac
gh workflow run build.yml --repo "$REPO" --ref master -f security=true
echo "Image build started for ${#build[@]} fixed advisories."
{
  echo "### Image build started for security fixes"
  printf -- '- %s\n' "${build[@]}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
