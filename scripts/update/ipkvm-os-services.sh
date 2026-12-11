#!/usr/bin/env bash
# Keeps packages/ipkvm-os-services (JetKVM's IP-KVM OS Services) at upstream's latest
# release, and libdrmtap at the commit that release pins (packaging/libdrmtap/build.sh).
# Always a pull request (exit 10): upstream's tags are not signed, the program is still
# experimental, its capture helper runs with CAP_SYS_ADMIN, and our patches remove the
# terminal and fix the helper's paths and seccomp filter, so each release is read first.
# The report lists the changed files that matter most for that.
set -euo pipefail
cd "$(dirname -- "$0")/../../packages/ipkvm-os-services"
API=https://api.github.com/repos/jetkvm/os-services
auth=()
[ -n "${GH_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GH_TOKEN")

# The latest release (GitHub leaves out pre-releases, upstream's -dev builds, here).
tag=$(curl -fsSL "${auth[@]}" "$API/releases/latest" | jq -r .tag_name)
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "unexpected release tag: $tag" >&2; exit 1; }
ver=${tag#v}
cur=$(sed -n 's/^pkgver=//p' PKGBUILD)
[ "$ver" != "$cur" ] || { echo "ipkvm-os-services up to date ($ver)"; exit 0; }
[ "$(printf '%s\n%s\n' "$cur" "$ver" | sort -V | tail -1)" = "$ver" ] ||
  { echo "latest release $ver is older than ours ($cur)" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/os.tar.gz" "https://codeload.github.com/jetkvm/os-services/tar.gz/refs/tags/$tag"
os_sha=$(sha256sum "$work/os.tar.gz" | cut -d' ' -f1)
tar -xzf "$work/os.tar.gz" -C "$work"
src=$work/os-services-$ver
[ -d "$src" ] || { echo "the $tag archive has no os-services-$ver folder" >&2; exit 1; }

drm_cur=$(sed -n 's/^_drmtap_commit=//p' PKGBUILD)
drm=$(sed -n 's/^COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "$src/packaging/libdrmtap/build.sh")
[ ${#drm} -eq 40 ] || { echo "no libdrmtap COMMIT in packaging/libdrmtap/build.sh" >&2; exit 1; }
curl -fsSL -o "$work/drm.tar.gz" "https://codeload.github.com/fxd0h/libdrmtap/tar.gz/$drm"
drm_sha=$(sha256sum "$work/drm.tar.gz" | cut -d' ' -f1)
tar -xzf "$work/drm.tar.gz" -C "$work"
lib=$work/libdrmtap-$drm

# Our patches against the new sources, in the PKGBUILD's order.
problems=()
for p in 0001-no-terminal.patch 0002-system-ffmpeg.patch 0003-helper-path.patch; do
  patch -d "$src" -p1 -s < "$p" >/dev/null || problems+=("$p no longer applies: rebase it")
done
for p in "$src"/packaging/libdrmtap/*.patch; do
  patch -d "$lib" -p1 -s < "$p" >/dev/null || problems+=("upstream's libdrmtap patch ${p##*/} does not apply")
done
patch -d "$lib" -p1 -s < 0004-helper-seccomp-hardened-malloc.patch >/dev/null ||
  problems+=("0004-helper-seccomp-hardened-malloc.patch no longer applies: rebase it")
cmp -s "$lib/include/drmtap.h" "$src/src/video/kms/native/drmtap.h" ||
  problems+=("libdrmtap's drmtap.h differs from the service's copy (prepare() stops on this)")
# The terminal must stay unreachable: 0001 forces it off where sessions start.
grep -q 'shell = false' "$src/src/services/terminal.rs" 2>/dev/null ||
  problems+=("src/services/terminal.rs no longer has 0001's 'shell = false': check that the terminal is still off")
# The accessibility service (0.4.7) lets the KVM read window titles and the text of the
# focused window's controls. On Linux upstream starts it only on X11, so it never runs on
# Hyprland. If that changes, decide whether to patch it out like the terminal.
grep -q 'WAYLAND_DISPLAY' "$src/src/services/accessibility/linux.rs" 2>/dev/null ||
  problems+=("src/services/accessibility/linux.rs no longer checks WAYLAND_DISPLAY: the accessibility service may now run on Wayland")

# Changed files to read first: the terminal, the accessibility service, updates pushed
# from the KVM, approval, the helper and its installation, the USB rule, the unit.
watch='^(src/services/terminal|src/services/accessibility|src/supervisor/|src/approval|src/usb_access|packaging/|build\.rs|Cargo\.toml|SECURITY\.md)'
if compare=$(curl -fsSL "${auth[@]}" "$API/compare/v$cur...$tag" 2>/dev/null); then
  changed=$(jq -r '.files[]?.filename' <<<"$compare" | grep -E "$watch" || true)
else
  changed=""
  problems+=("GitHub could not compare v$cur with $tag: read the release's changes by hand")
fi

python3 - "$ver" "$os_sha" "$drm" "$drm_sha" <<'EOF'
import re, sys
ver, os_sha, drm, drm_sha = sys.argv[1:]
p = 'PKGBUILD'
s = open(p).read()
s = re.sub(r'(?m)^pkgver=.*$', f'pkgver={ver}', s, count=1)
s = re.sub(r'(?m)^pkgrel=.*$', 'pkgrel=1', s, count=1)
s = re.sub(r'(?m)^_drmtap_commit=.*$', f'_drmtap_commit={drm}', s, count=1)
# The first two checksums are the two archives (source order).
m = re.search(r"sha256sums=\('([0-9a-f]{64})'\s+'([0-9a-f]{64})'", s)
if not m:
    sys.exit('could not find the archive checksums in the PKGBUILD')
s = s[:m.start(1)] + os_sha + s[m.end(1):m.start(2)] + drm_sha + s[m.end(2):]
open(p, 'w').write(s)
EOF

{
  echo "ipkvm-os-services $cur -> $ver: https://github.com/jetkvm/os-services/compare/v$cur...$tag"
  echo "Release notes: https://github.com/jetkvm/os-services/releases/tag/$tag"
  if [ "$drm" != "$drm_cur" ]; then
    echo "libdrmtap ${drm_cur:0:10} -> ${drm:0:10} (the capture helper): https://github.com/fxd0h/libdrmtap/compare/$drm_cur...$drm"
  fi
  for x in "${problems[@]}"; do echo "- $x"; done
  if [ -n "$changed" ]; then
    echo "Read these first (terminal, accessibility, KVM updates, approval, helper, packaging, security notes):"
    sed 's/^/  /' <<<"$changed"
  fi
  echo "Untested until the misc build: run the cfi-trial workflow with package=ipkvm-os-services, then video, clipboard and the approval dialog on cerberus."
} | tee -a "${REPORT:-/dev/stderr}"
exit 10
