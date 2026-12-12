#!/usr/bin/env bash
# Keeps packages/zstd (Arch's zstd, with the assembly decoder compiled with the C flags for
# its shadow stack marking) in step with the version in Arch's [core]. Commits directly
# (exit 0) when Arch changed only the version and checksums; otherwise a pull request
# (exit 10): Arch changed the build, or the new zstd has the fix itself and the package
# can go.
set -euo pipefail
cd "$(dirname -- "$0")/../../packages/zstd"

rel=$(curl -fsSL 'https://archlinux.org/packages/search/json/?name=zstd&repo=Core' |
  jq -r '.results[] | select(.arch == "x86_64") | "\(.pkgver)-\(.pkgrel)"' | head -n1)
if [[ ! $rel =~ ^[0-9.]+-[0-9.]+$ ]]; then
  echo "zstd not found in [core]" >&2
  exit 1
fi
ver=${rel%-*}
cur=$(sed -n 's/^pkgver=//p' PKGBUILD)
if [ "$cur" = "$ver" ]; then
  echo "zstd up to date ($ver)"
  exit 0
fi

arch_pkgbuild=$(curl -fsSL "https://gitlab.archlinux.org/archlinux/packaging/packages/zstd/-/raw/$rel/PKGBUILD")

# The first 64- and 128-digit hex strings in an array: the source's checksums.
first_sum() {   # <array name> <length>
  awk "/^$1=\\(/,/\\)/" <<<"$arch_pkgbuild" | grep -oE "[0-9a-f]{$2}" | head -n1
}
sha=$(first_sum sha256sums 64)
b2=$(first_sum b2sums 128)
if [ ${#sha} -ne 64 ] || [ ${#b2} -ne 128 ]; then
  echo "could not parse Arch's zstd PKGBUILD" >&2
  exit 1
fi

# A PKGBUILD without what differs anyway: the header comments, TungstenOS's own lines (a
# "# TungstenOS:" comment and the line after it), pkgver, pkgrel and the checksums.
comparable() {
  sed -n '/^pkgname=/,$p' |
    sed -e '/# TungstenOS:/,+1d' -e '/^pkgver=/d' -e '/^pkgrel=/d' |
    awk '/^(sha256sums|b2sums)=\(/ { skipping = 1 }
         !skipping { print }
         skipping && /\)/ { skipping = 0 }'
}
same_build=yes
if [ "$(comparable <<<"$arch_pkgbuild")" != "$(comparable < PKGBUILD)" ]; then
  same_build=no
fi

# zstd's own fix (commit 8056d5f): its CMake build passes the C flags to the assembler.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/src.tar.zst" "https://github.com/facebook/zstd/releases/download/v$ver/zstd-$ver.tar.zst"
echo "$sha  $work/src.tar.zst" | sha256sum -c --quiet -
fixed_upstream=no
if tar -xOf "$work/src.tar.zst" "zstd-$ver/build/cmake/lib/CMakeLists.txt" |
     grep -qF 'set(CMAKE_ASM_FLAGS "${CMAKE_C_FLAGS}")'; then
  fixed_upstream=yes
fi

sed -i -e "s/^pkgver=.*/pkgver=$ver/" -e "s/^pkgrel=.*/pkgrel=${rel##*-}.1/" \
       -e "0,/^sha256sums=('[0-9a-f]*'/s//sha256sums=('$sha'/" \
       -e "0,/^b2sums=('[0-9a-f]*'/s//b2sums=('$b2'/" PKGBUILD
{
  echo "zstd $cur -> $ver (Arch $rel)"
  if [ $same_build = no ]; then
    echo "- Arch changed its zstd PKGBUILD beyond the version: copy the changes into packages/zstd/PKGBUILD"
  fi
  if [ $fixed_upstream = yes ]; then
    echo "- zstd $ver compiles its assembly with the C flags itself: if Arch's libzstd.so shows 'x86 feature: IBT, SHSTK' (readelf -n), drop packages/zstd"
  fi
} | tee -a "${REPORT:-/dev/stderr}"
if [ $same_build = yes ] && [ $fixed_upstream = no ]; then
  exit 0
fi
exit 10
