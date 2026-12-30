#!/usr/bin/env bash
# Keeps the hypr* libraries compiled into Hyprland (packages/hyprland-static) at the versions
# in Arch's [extra]. When one changes, takes its version and checksum and raises hyprland's
# pkgrel, so the package workflow rebuilds it: a fix in a library reaches Hyprland only that
# way. Commits directly (exit 0); a pull request (exit 10) only when the changes the PKGBUILD
# makes to a library no longer fit, or Arch started patching it.
set -euo pipefail
cd "$(dirname -- "$0")/../../packages/hyprland-static"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

report() {
  echo "$1" | tee -a "${REPORT:-/dev/stderr}"
}

# The version and release in Arch's [extra], e.g. 0.14.5-1.
arch_release() {
  local library=$1 release
  release=$(curl -fsSL "https://archlinux.org/packages/search/json/?name=$library&repo=Extra" |
    jq -r '.results[] | select(.arch == "x86_64") | "\(.pkgver)-\(.pkgrel)"' | head -n1)
  if [[ ! $release =~ ^[0-9.]+-[0-9.]+$ ]]; then
    echo "$library not found in [extra]" >&2
    return 1
  fi
  echo "$release"
}

# The checksum our PKGBUILD has for a library's archive.
our_checksum() {
  local archive=$1
  bash -c '
    source ./PKGBUILD
    for i in "${!source[@]}"; do
      if [[ ${source[$i]} == "$1"::* ]]; then
        echo "${sha256sums[$i]}"
      fi
    done' _ "$archive"
}

# Whether what prepare() in the PKGBUILD changes is still there in the new source.
changes_still_fit() {
  local library=$1 directory=$2
  grep -qE '^add_library\(\w+ SHARED ' "$directory/CMakeLists.txt" || return 1
  [ -f "$directory/$library.pc.in" ] || return 1
  case $library in
    hyprgraphics)
      grep -q '^Requires: ' "$directory/$library.pc.in" || return 1
      grep -q -- ' -lhyprgraphics$' "$directory/$library.pc.in" || return 1
      ;;
    aquamarine)
      patch -d "$directory" -Np1 --dry-run -s < 0001-keep-crtc-on-exit.patch >/dev/null || return 1
      ;;
  esac
}

needs_review=false

update_library() {
  local library=$1 release version current
  release=$(arch_release "$library")
  version=${release%-*}
  current=$(sed -n "s/^_$library=//p" PKGBUILD)
  if [ "$current" = "$version" ]; then
    return
  fi

  local arch_pkgbuild new_checksum old_checksum
  arch_pkgbuild=$(curl -fsSL "https://gitlab.archlinux.org/archlinux/packaging/packages/$library/-/raw/$release/PKGBUILD")
  new_checksum=$(awk '/^sha256sums=\(/,/\)/' <<<"$arch_pkgbuild" | grep -oE '[0-9a-f]{64}' | head -n1)
  old_checksum=$(our_checksum "$library-$current.tar.gz")
  if [ ${#new_checksum} -ne 64 ] || [ ${#old_checksum} -ne 64 ]; then
    echo "could not find the checksums of $library" >&2
    return 1
  fi

  local archive="$work/$library.tar.gz"
  curl -fsSL -o "$archive" "https://github.com/hyprwm/$library/archive/v$version.tar.gz"
  echo "$new_checksum  $archive" | sha256sum -c --quiet -
  tar -xzf "$archive" -C "$work"

  sed -i -e "s/^_$library=.*/_$library=$version/" -e "s/$old_checksum/$new_checksum/" PKGBUILD
  report "$library $current -> $version (Arch $release), compiled into Hyprland"

  if ! changes_still_fit "$library" "$work/$library-$version"; then
    report "- What the PKGBUILD changes in $library no longer fits: adapt prepare()"
    needs_review=true
  fi
  if [ "$(awk '/^sha256sums=\(/,/\)/' <<<"$arch_pkgbuild" | grep -cE '[0-9a-f]{64}|SKIP')" -gt 1 ]; then
    report "- Arch patches $library: copy the patches"
    needs_review=true
  fi
}

for library in hyprutils hyprlang hyprwire hyprgraphics hyprcursor aquamarine; do
  update_library "$library"
done

if git diff --quiet -- PKGBUILD; then
  echo "hyprland's libraries up to date"
  exit 0
fi

# The version is packages/hyprland's: 1.9 -> 1.10.
release=$(sed -n 's/^pkgrel=//p' ../hyprland/PKGBUILD)
sed -i "s/^pkgrel=.*/pkgrel=${release%.*}.$(( ${release##*.} + 1 ))/" ../hyprland/PKGBUILD

if $needs_review; then
  exit 10
fi
