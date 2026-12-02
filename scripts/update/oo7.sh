#!/usr/bin/env bash
# Moves packages/oo7 to the newest upstream release (tags without a "v": 0.7.3) and pins
# the tag's commit. Exit 10 (review): the pam_oo7 patch may need rebasing, and Arch's
# PKGBUILD (cherry-picks) should be compared.
set -euo pipefail
cd "$(dirname -- "$0")/../../packages/oo7"
repo=https://github.com/linux-credentials/oo7.git
tag=$(git ls-remote --tags --refs "$repo" | sed 's|.*refs/tags/||' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
cur=$(sed -n 's/^pkgver=//p' PKGBUILD)
[ "$tag" != "$cur" ] || { echo "oo7 up to date ($cur)"; exit 0; }
commit=$(git ls-remote "$repo" "refs/tags/$tag^{}" "refs/tags/$tag" | awk 'NR==1 || /\^\{\}/ {c=$1} END {print c}')
[ ${#commit} -eq 40 ] || { echo "cannot resolve $tag" >&2; exit 1; }
sed -i -e "s/^pkgver=.*/pkgver=$tag/" -e "s/^pkgrel=.*/pkgrel=1.1/" \
       -e "s/^_commit=[0-9a-f]*\(.*\)/_commit=$commit  # tag $tag/" PKGBUILD
echo "oo7 $cur -> $tag"
echo "oo7 $cur -> $tag: https://github.com/linux-credentials/oo7/compare/$cur...$tag (check the pam patch and Arch's PKGBUILD cherry-picks)" >> "${REPORT:-/dev/stderr}"
exit 10
