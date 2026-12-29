#!/usr/bin/env bash
# Keeps one of archlinuxhardened's packages (the argument, e.g. pam-selinux) at the version
# in Arch's repositories when archlinuxhardened is behind: takes what Arch changed in its own
# package since the version archlinuxhardened has, applies it to archlinuxhardened's package,
# and writes the result to packages/selinux-updates/<package>.patch, which
# packages/build-selinux.sh applies. Removes the patch once archlinuxhardened caught up.
#
# Exit 0: commit. Exit 10: pull request (a new major version, or changes that conflict).
set -euo pipefail
cd "$(dirname -- "$0")/../.."

package=$1
arch_name=${package%-selinux}
patch_file=$PWD/packages/selinux-updates/$package.patch
selinux_commit=$(sed -n 's/^SELINUX_COMMIT=//p' packages/build-selinux.sh)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

report() {
  echo "$1" | tee -a "${REPORT:-/dev/stderr}"
}

# The full version in a PKGBUILD: pkgver-pkgrel.
package_version() {
  local pkgver pkgrel
  pkgver=$(sed -n 's/^pkgver=//p' "$1")
  pkgrel=$(sed -n 's/^pkgrel=//p' "$1")
  echo "$pkgver-$pkgrel"
}

# The checksum of a local file is part of the PKGBUILD, and differs on both sides when both
# changed the file. Replaced by a placeholder before the merge, filled in after it.
hide_checksums() {
  local directory=$1 file tool sum
  for file in "${common_files[@]}"; do
    for tool in sha256sum sha512sum b2sum; do
      sum=$("$tool" < "$directory/$file" | cut -d' ' -f1)
      sed -i "s/$sum/@$tool:$file@/" "$directory/PKGBUILD"
    done
  done
}

fill_in_checksums() {
  local directory=$1 file tool sum
  for file in "${common_files[@]}"; do
    for tool in sha256sum sha512sum b2sum; do
      sum=$("$tool" < "$directory/$file" | cut -d' ' -f1)
      sed -i "s/@$tool:$file@/$sum/" "$directory/PKGBUILD"
    done
  done
}

# Three-way merge of one file into $work/merged. A separator after every line lets changes
# to neighboring lines merge: git otherwise reports them as a conflict.
merge_file() {
  local file=$1 side
  for side in old new merged; do
    sed 's/$/\n#~/' "$work/$side/$file" > "$work/$side.lines"
  done
  local merged_cleanly=true
  git merge-file -q -L archlinuxhardened -L "Arch $old_version" -L "Arch $new_version" \
    "$work/merged.lines" "$work/old.lines" "$work/new.lines" || merged_cleanly=false
  sed '/^#~$/d' "$work/merged.lines" > "$work/merged/$file"
  $merged_cleanly
}

# The two versions.
git clone -q --filter=blob:none --no-checkout https://github.com/archlinuxhardened/selinux.git "$work/hardened"
mkdir "$work/original"
git -C "$work/hardened" archive "$selinux_commit:$package" | tar -x -C "$work/original"
old_version=$(package_version "$work/original/PKGBUILD")

new_version=$(curl -fsSL --proto '=https' "https://archlinux.org/packages/search/json/?name=$arch_name" |
  jq -r '.results[] | select(.repo == "core" or .repo == "extra") | "\(.pkgver)-\(.pkgrel)"' | head -n1)
if [[ ! $new_version =~ ^[0-9][A-Za-z0-9._+]*-[0-9.]+$ ]]; then
  echo "$arch_name not found in Arch's repositories" >&2
  exit 1
fi

if [ "$(vercmp "$old_version" "$new_version")" -ge 0 ]; then
  if [ -f "$patch_file" ]; then
    rm -- "$patch_file"
    report "$package: archlinuxhardened has $old_version, the update patch is no longer needed"
  else
    echo "$package up to date ($old_version)"
  fi
  exit 0
fi
if [ -f "$patch_file" ] &&
   grep -qx "Version: $new_version" "$patch_file" &&
   patch -d "$work/original" -p1 --dry-run -s -i "$patch_file" >/dev/null; then
  echo "$package up to date ($new_version, archlinuxhardened has $old_version)"
  exit 0
fi

# Arch's package at both versions.
git clone -q --filter=blob:none --no-checkout \
  "https://gitlab.archlinux.org/archlinux/packaging/packages/$arch_name.git" "$work/arch"
mkdir "$work/old" "$work/new"
git -C "$work/arch" archive "refs/tags/$old_version" | tar -x -C "$work/old"
git -C "$work/arch" archive "refs/tags/$new_version" | tar -x -C "$work/new"
cp -r "$work/original" "$work/merged"

common_files=()
while read -r file; do
  if [ "$file" != PKGBUILD ] && [ -f "$work/new/$file" ] && [ -f "$work/merged/$file" ]; then
    common_files+=("$file")
  fi
done < <(cd "$work/old" && find . -maxdepth 1 -type f ! -name '.*' -printf '%f\n')

mapfile -t changed_files < <(git -C "$work/arch" diff --name-only --no-renames \
  "refs/tags/$old_version" "refs/tags/$new_version" -- . ':!.*' ':!keys')

hide_checksums "$work/old"
hide_checksums "$work/new"
hide_checksums "$work/merged"

conflicts=()
for file in "${changed_files[@]}"; do
  if [ ! -e "$work/old/$file" ]; then
    mkdir -p "$(dirname "$work/merged/$file")"
    cp "$work/new/$file" "$work/merged/$file"
  elif [ ! -e "$work/new/$file" ] || [ ! -e "$work/merged/$file" ]; then
    conflicts+=("$file (removed on one side)")
  elif ! merge_file "$file"; then
    conflicts+=("$file")
  fi
done
fill_in_checksums "$work/merged"

# Signing keys: a release may be signed with a new one (reported below).
keys_changed=false
if ! git -C "$work/arch" diff --quiet "refs/tags/$old_version" "refs/tags/$new_version" -- keys; then
  keys_changed=true
  cp -r "$work/new/keys" "$work/merged/"
fi

mkdir -p "$(dirname "$patch_file")"
{
  echo "$package at Arch's version: archlinuxhardened's package with the changes Arch made to"
  echo "$arch_name since $old_version. Written by scripts/update/selinux-arch.sh."
  echo "Version: $new_version"
  echo
  (cd "$work" && diff -ruN original merged) || [ $? -eq 1 ]
} > "$patch_file"

report "$package $old_version -> $new_version (Arch's changes on archlinuxhardened's package)"
report "https://gitlab.archlinux.org/archlinux/packaging/packages/$arch_name/-/compare/$old_version...$new_version"

if [ ${#conflicts[@]} -gt 0 ]; then
  report "- Conflicts, marked with <<<<<<< in the patch, to resolve before merging: ${conflicts[*]}"
  exit 10
fi
if ! bash -n "$work/merged/PKGBUILD"; then
  report "- The merged PKGBUILD is not valid"
  exit 10
fi
if $keys_changed; then
  report "- Arch changed the keys that sign the source: check them"
  exit 10
fi
if [ "${old_version%%[.-]*}" != "${new_version%%[.-]*}" ]; then
  report "- New major version: read the release notes, and test the image before promoting it"
  exit 10
fi
