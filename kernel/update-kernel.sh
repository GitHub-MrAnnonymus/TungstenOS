#!/usr/bin/env bash
# Moves linux-tungsten to the newest signed linux-hardened release.
# Exit 0: up to date, or updated and every check passed (safe to commit).
# Exit 10: updated, but needs review (reasons appended to $REPORT).
# Any other exit: failure; discard the working tree changes.
set -euo pipefail
cd "$(dirname -- "$0")"
REPORT=${REPORT:-/dev/stderr}
note() { echo "- $*" >> "$REPORT"; review=1; }
review=0

cur_tag=$(sed -n '1s/^# linux-hardened \(v[^ ]*\) .*/\1/p' patches/series)
# Only within the series Arch's linux-hardened ships: config.base comes from it, and a
# newer series built from an older config filled every new option with its default (7.3.1
# left a laptop with a black screen). A new series waits until Arch has it.
archrel=$(curl -fsSL 'https://archlinux.org/packages/search/json/?name=linux-hardened&repo=Extra' |
  jq -r '.results[] | select(.arch == "x86_64") | "\(.pkgver)-\(.pkgrel)"' | head -n1)
arch=${archrel%-*}
series=$(sed -nE 's/^([0-9]+\.[0-9]+).*/\1/p' <<<"$arch")
[ -n "$series" ] || { echo "linux-hardened not found in [extra]" >&2; exit 1; }
latest=$(git ls-remote --tags --refs https://github.com/anthraxx/linux-hardened \
  | sed -n 's#.*refs/tags/##p' | grep -E "^v${series//./\\.}(\.[0-9]+)?-hardened[0-9]+\$" | sort -V | tail -n1)
[ -n "$cur_tag" ] && [ -n "$latest" ] || { echo "cannot determine kernel versions" >&2; exit 1; }
if [ "$(printf '%s\n%s\n' "$cur_tag" "$latest" | sort -V | tail -n1)" = "$cur_tag" ]; then
  echo "kernel up to date ($cur_tag)"; exit 0
fi
kver=${latest#v}; kver=${kver%-hardened*}; hrev=${latest##*-}
old_ver=$(sed -n 's/^pkgver=//p' PKGBUILD)
echo "kernel $cur_tag -> $latest"
echo "Kernel: linux-hardened $cur_tag -> $latest" >> "$REPORT"

slugs() { sed -E 's/^(#?)\s*[0-9]{4}-/\1/' patches/series | grep -E '\.patch$' | sort; }
before=$(slugs)
rc=0; ./update-hardened-patches.sh "$kver" "$hrev" >/dev/null || rc=$?
case $rc in
  0) ;;
  3) note "an overridden patch changed upstream; rebase it in kernel/patch-overrides/" ;;
  *) exit "$rc" ;;
esac
after=$(slugs)
if [ "$before" != "$after" ]; then
  note "linux-hardened patch set changed:"
  diff <(echo "$before") <(echo "$after") | sed -n 's/^[<>]/   &/p' >> "$REPORT" || :
fi
# A new series: config.base becomes Arch's config for it (taken unchanged, as before), and
# the PKGBUILD pins its checksum. Still a pull request: new options deserve a look.
if [ "${old_ver%.*}" != "${kver%.*}" ]; then
  oldsum=$(sha256sum config.base | cut -d' ' -f1)
  curl -fsSL -o config.base.new \
    "https://gitlab.archlinux.org/archlinux/packaging/packages/linux-hardened/-/raw/$archrel/config.x86_64"
  grep -q "^# Linux/x86 ${kver%.*}" config.base.new || { rm -f config.base.new; echo "Arch's config is not for ${kver%.*}" >&2; exit 1; }
  mv config.base.new config.base
  sed -i "s/'$oldsum'/'$(sha256sum config.base | cut -d' ' -f1)'/" PKGBUILD
  note "new kernel series ${old_ver%.*} -> ${kver%.*}: config.base is now Arch's $archrel config (new options: $(comm -13 <(git show HEAD:kernel/config.base | grep -oE '^CONFIG_[A-Z0-9_]+' | sort) <(grep -oE '^CONFIG_[A-Z0-9_]+' config.base | sort) | wc -l))"
fi

# Verify the tarball against kernel.org's signing keys before pinning its checksum.
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/tungstenos"; mkdir -p "$CACHE"
TARBALL="$CACHE/linux-$kver.tar.xz"
base="https://cdn.kernel.org/pub/linux/kernel/v${kver%%.*}.x/linux-$kver"
curl -fsSL -o "$TARBALL" "$base.tar.xz"
curl -fsSL -o "$TARBALL.sign" "$base.tar.sign"
G=$(mktemp -d); trap 'rm -rf "$G"' EXIT
GNUPGHOME="$G" gpg --batch --quiet --import keys/torvalds.asc keys/gregkh.asc 2>/dev/null
xz -cd "$TARBALL" | GNUPGHOME="$G" gpg --batch --status-fd 1 --verify "$TARBALL.sign" - 2>/dev/null \
  | grep -qE '^\[GNUPG:\] VALIDSIG (ABAF11C65A2970B130ABE3C479BE3E4300411886|647F28654894E3BD457199BE38DBBDC86092693E) ' \
  || { echo "linux-$kver tarball signature invalid" >&2; exit 1; }
sha=$(sha256sum "$TARBALL" | cut -d' ' -f1)
sed -i -e "s/^pkgver=.*/pkgver=$kver/" -e "s/^pkgrel=.*/pkgrel=1/" \
       -e "0,/^sha256sums=('[0-9a-f]*'/s//sha256sums=('$sha'/" PKGBUILD

./check-patches.sh >/dev/null 2>>"$REPORT" || note "patches do not apply cleanly to linux-$kver"
if [ "$review" -eq 0 ]; then
  cp config.slim "$G/slim.old"
  ./check-config.sh > /dev/null 2>>"$REPORT" || note "kernel config check failed"
  cmp -s config.slim "$G/slim.old" || note "config.slim changed (new or renamed kernel options)"
fi

# Rollback protection: every kernel update fixes holes an attacker could use before login
# on an older version, so once a device runs this one, older ones may no longer start.
epoch=$(cat ../rollback-epoch)
echo $((epoch + 1)) > ../rollback-epoch
echo "Rollback epoch $epoch -> $((epoch + 1))" >> "$REPORT"

exit $(( review ? 10 : 0 ))
