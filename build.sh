#!/usr/bin/env bash
# Builds the image: SELinux-labeled EROFS /usr, dm-verity tree, signed UKI, and one
# signed system extension (sysext) per directory in components/.
# Env: OS_BUILD_TAG, UPDATE_URL, TUNGSTEN_REPO, [PROVENANCE_REPO],
#      SB_DIR (db.key, db.pem, tpm2-pcr-private-key.pem, and optionally
#      tpm2-pcr-public-key.pem, which replaces keys/: install/dev/build.sh)
set -euo pipefail
: "${OS_BUILD_TAG:?}" "${UPDATE_URL:?}" "${TUNGSTEN_REPO:?}" "${SB_DIR:?}"

SRC="$(cd "$(dirname -- "$0")" && pwd)"
# Build time per phase, in the log and at the end (GitHub: also the job summary).
PHASE_NAME= PHASE_START=$SECONDS PHASES=()
phase() {
  [ -z "$PHASE_NAME" ] || PHASES+=("$(printf '%5ds  %s' $((SECONDS - PHASE_START)) "$PHASE_NAME")")
  PHASE_NAME=$1 PHASE_START=$SECONDS
  [ -z "$1" ] || echo "=== $1"
}
phase_summary() {
  phase ""
  printf 'Build phases:\n'; printf '  %s\n' "${PHASES[@]}"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    { echo '### Image build phases'; echo '```'; printf '%s\n' "${PHASES[@]}"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
  fi
}
# The public half of the PCR signing key: the release key, or a development key.
PCR_PUB=$SRC/keys/tpm2-pcr-public-key.pem
[ -f "$SB_DIR"/tpm2-pcr-public-key.pem ] && PCR_PUB=$SB_DIR/tpm2-pcr-public-key.pem
IMAGE_ID=tungsten
WORKDIR=/tungsten/rootfs
EXTDIR=/tungsten/ext
OUT=/tungsten/out
POLICY=refpolicy-arch
EXTENSIONS=()
for d in "$SRC"/components/*/; do EXTENSIONS+=("$(basename "$d")"); done
# Word list from a file, without comments.
words() { [ -f "$1" ] && sed 's/#.*//' "$1" | xargs || :; }

if [ "$EUID" -ne 0 ]; then echo "Be root!"; exit 1; fi

for m in "$EXTDIR"/*/merged "$EXTDIR"/*/rw; do umount -R "$m" 2>/dev/null || :; done
umount -R "$WORKDIR" 2>/dev/null || :
rm -rf "$WORKDIR" "$EXTDIR" "$OUT" && mkdir -p "$WORKDIR" "$EXTDIR" "$OUT"

# --- Packages ---
phase "Packages"
# [tungsten] goes first so its packages win over same-named providers.
PACMAN_CONF=/tmp/pacman-tungsten.conf
awk -v repo="$TUNGSTEN_REPO" '
  /^\[/ { skip = ($0 == "[tungsten]") }   # drop a [tungsten] section the host may already have
  skip { next }
  /^\[core\]/ && !done { print "[tungsten]\nSigLevel = Required DatabaseRequired\nServer = " repo "\n"; done=1 }
  { print }' /etc/pacman.conf > "$PACMAN_CONF"

PACKAGES=(
  # Base system (SELinux-enabled builds)
  base systemd-selinux systemd-libs-selinux systemd-sysvcompat-selinux
  pam-selinux pambase-selinux coreutils-selinux findutils-selinux
  util-linux-selinux util-linux-libs-selinux shadow-selinux iproute2-selinux
  psmisc-selinux dbus-broker-selinux

  # SELinux
  libselinux libsepol libsemanage policycoreutils semodule-utils checkpolicy
  secilc selinux-python setools selinux-refpolicy-arch audit

  # Kernel, firmware, graphics
  linux-tungsten linux-firmware sof-firmware amd-ucode intel-ucode mkinitcpio
  mesa vulkan-radeon vulkan-intel intel-media-driver fwupd

  tpm2-tss tpm2-tools hardened_malloc no_rlimit_as usbguard usbguard-notifier
  zram-generator  # compressed swap in RAM (/etc/systemd/zram-generator.conf); no disk swap
  sbsigntools  # sbverify: tungsten-secureboot-update checks the ESP before a revocation

  # Network
  networkmanager iptables firewalld firewall-config dnscrypt-proxy ntpd-rs bluez bluez-utils

  # Desktop
  plymouth greetd greetd-dms-greeter flatpak
  hyprland uwsm xdg-desktop-portal-hyprland xdg-desktop-portal-gtk dux-shell qtengine
  dux-qt-runtime  # Dux Shell, Dux Files and the greeter load it since 2.2.0 (packages/dux-qt-runtime)
  matugen polkit alacritty zsh dux-files dux-search nwg-look adw-gtk-theme kdeconnect papirus-icon-theme
  # zsh (/etc/skel/.zshrc): plugins and prompt from the image, not downloaded into homes
  zsh-completions zsh-autosuggestions zsh-syntax-highlighting fzf-tab fzf zoxide atuin oh-my-posh
  ttf-manrope ttf-jetbrains-mono  # UI and monospace fonts (fontconfig: 50-tungsten-fonts.conf)
  ttf-jetbrains-mono noto-fonts noto-fonts-emoji noto-fonts-cjk
  # Nerd Font icons only (fontconfig falls back to it): fastfetch themes, oh-my-posh prompts
  ttf-nerd-fonts-symbols-mono
  pipewire pipewire-pulse pipewire-alsa pipewire-jack wireplumber pavucontrol qt6-multimedia-ffmpeg
  oo7 gcr wl-clipboard grim slurp libnotify xdg-utils udiskie ddcutil # oo7: Secret Service (Rust); gcr: its password prompt
  power-profiles-daemon trivalent android-tools tailscale  # Bazaar: a Flatpak (default-flatpaks)
  sequoia-chameleon-gnupg  # update signatures checked with Sequoia (/usr/lib/tungsten/sq/gpg)
  github-cli  # build provenance of updates checked with gh attestation verify (/usr/lib/tungsten/provenance)
  usbmuxd  # iPhone pairing ("Trust this computer"), needed for USB tethering from an iPhone
  pika-backup borg  # backups to an SSH server, in their own SELinux domain (tungsten_pika_t)

  # Dev containers: rootless Podman with gVisor as its only runtime (visorbox, runsc)
  podman passt fuse-overlayfs gvisor visorbox

  # Tools
  less git jq fastfetch tmux rsync unzip zip arch-repro-status nano neovim
  efibootmgr  # firmware boot entries (run0 efibootmgr)
  gum  # first-boot wizard (/usr/lib/tungsten/firstboot-users)
  librsvg  # rsvg-convert renders the boot splash layers at build time
)
# Dependencies the image leaves out (pacman counts them as installed):
# python-networkx: setools needs it only for its graph analyses (sedta, seinfoflow) and
# imports it optionally; Arch's networkx pulls in scipy and pandas, about 250 MB of /usr.
NOT_INSTALLED=(--assume-installed python-networkx=3)
# Retried: a mirror dropping connections aborts the whole transaction.
for try in 1 2 3; do
  pacstrap -C "$PACMAN_CONF" -c -P "$WORKDIR" "${PACKAGES[@]}" "${NOT_INSTALLED[@]}" && break
  [ "$try" -lt 3 ] || exit 1
  echo "pacstrap failed, retrying ($try)" >&2; sleep 120
done

# The SELinux module is compiled on the host; the image has no make/m4.
pacman -S --needed --noconfirm --config "$PACMAN_CONF" make m4 checkpolicy semodule-utils selinux-refpolicy-arch
SEBUILD=$(mktemp -d)
cp "$SRC"/selinux/tungsten.{te,fc,if} "$SEBUILD"/
make -C "$SEBUILD" -f /usr/share/selinux/"$POLICY"/include/Makefile tungsten.pp

# Boot warning fonts (/usr/lib/tungsten/boot-warning, the Plymouth theme): Plymouth draws
# text with one font file per kind (label-freetype, without fontconfig), and Manrope is a
# variable font whose default instance is ExtraLight. Static instances, made here with
# fontTools (not in the image); the tungsten initramfs hook puts them where Plymouth looks.
pacman -S --needed --noconfirm --config "$PACMAN_CONF" python-fonttools
BOOTFONTS="$WORKDIR"/usr/lib/tungsten/boot-fonts
mkdir -p "$BOOTFONTS"
MONO=$(arch-chroot "$WORKDIR" fc-match -f '%{file}' 'JetBrains Mono:weight=regular')
python3 - "$WORKDIR/usr/share/fonts/manrope/Manrope[wght].ttf" 500 "$BOOTFONTS/Manrope-Medium.ttf" \
  "$WORKDIR$MONO" 400 "$BOOTFONTS/JetBrainsMono-Regular.ttf" <<'PY'
import sys
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer
args = sys.argv[1:]
for src, weight, out in zip(args[0::3], args[1::3], args[2::3]):
    font = TTFont(src)
    if "fvar" in font:
        pins = {ax.axisTag: float(weight) if ax.axisTag == "wght" else ax.defaultValue
                for ax in font["fvar"].axes}
        font = instancer.instantiateVariableFont(font, pins)
    font.save(out)
    print("boot font:", out.rsplit("/", 1)[-1], "from", src.rsplit("/", 1)[-1])
PY

arch-chroot "$WORKDIR" /bin/bash -c 'mkdir -p /usr/share/tungstenos && arch-repro-status > /usr/share/tungstenos/arch-repro-status-report.txt 2>&1 || :'

# Dux Shell 2.2.0 and later do not start without it. Arch has it too since 2026-12-19, but
# only the [tungsten] build has CFI and the fixes in packages/dux-qt-runtime.
pacman --config "$PACMAN_CONF" --root "$WORKDIR" -Sl tungsten | grep -c '^tungsten dux-qt-runtime .*\[installed' >/dev/null \
  || { echo "dux-qt-runtime is not installed from [tungsten]; check packages/dux-qt-runtime" >&2; exit 1; }
# Hyprland too: Arch's lowers "max bpc" on its first commit, a full modeset that blanks the
# panel when the login screen and the session start (packages/hyprland).
pacman --config "$PACMAN_CONF" --root "$WORKDIR" -Sl tungsten | grep -c '^tungsten hyprland .*\[installed' >/dev/null \
  || { echo "hyprland is not the patched [tungsten] build; update packages/hyprland" >&2; exit 1; }
# And oo7: the [tungsten] build's pam_oo7 unlocks during auth when the daemon runs, which
# the lock screen needs (/etc/pam.d/dankshell); with Arch's, keyrings stayed locked.
pacman --config "$PACMAN_CONF" --root "$WORKDIR" -Sl tungsten | grep -c '^tungsten oo7 .*\[installed' >/dev/null \
  || { echo "oo7 is not the patched [tungsten] build; update packages/oo7" >&2; exit 1; }
# And aquamarine (its DRM backend): Arch's switches the outputs off when the compositor exits,
# so every handover between login screen and session power-cycled the panel (packages/aquamarine).
pacman --config "$PACMAN_CONF" --root "$WORKDIR" -Sl tungsten | grep -c '^tungsten aquamarine .*\[installed' >/dev/null \
  || { echo "aquamarine is not the patched [tungsten] build; update packages/aquamarine" >&2; exit 1; }
# And zstd: Arch's libzstd lacks the shadow stack marking, so programs that load it late
# (Mesa in xdg-desktop-portal-hyprland: screen capture) fail (packages/zstd).
pacman --config "$PACMAN_CONF" --root "$WORKDIR" -Sl tungsten | grep -c '^tungsten zstd .*\[installed' >/dev/null \
  || { echo "zstd is not the patched [tungsten] build; update packages/zstd" >&2; exit 1; }

# --- Configuration ---
phase "Configuration"
cp -r "$SRC"/root_files/. "$WORKDIR"/
chmod 600 "$WORKDIR"/etc/crypttab   # as Arch's filesystem package ships it
# oo7 creates ~/.local/share/keyrings on the first login (as gnome-keyring did); without ~/.local it
# would create that in the home's top directory type, which its domain may not use.
install -d -m 700 "$WORKDIR"/etc/skel/.local/share/keyrings
# The user folders named in skel's user-dirs.dirs (xdg-user-dirs, which would create them
# at the first login, is not in the image).
install -d -m 755 "$WORKDIR"/etc/skel/{Desktop,Documents,Downloads,Music,Pictures,Projects,Public,Templates,Videos}
# Staged outside /tmp: arch-chroot mounts an empty tmpfs there.
STAGE=/root/tungsten-build
install -Dm644 "$SEBUILD"/tungsten.pp "$WORKDIR$STAGE"/tungsten.pp
install -Dm755 "$SRC"/scripts/remove-suid.sh "$WORKDIR$STAGE"/remove-suid.sh

sed -i "s|@UPDATE_URL@|${UPDATE_URL}|; s|@IMAGE_ID@|${IMAGE_ID}|g" "$WORKDIR"/usr/lib/sysupdate.d/*.transfer
# Build provenance of updates (/usr/lib/tungsten/provenance): the repository whose build.yml
# must have built a release's SHA256SUMS, from a GitHub update URL. Off for other sources
# (dev builds with no releases). Releases enforce it: an update without valid provenance is
# refused even with a good signature. Dev builds only report (their updates are local).
if [[ $UPDATE_URL =~ ^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/releases/ ]]; then
  printf 'MODE=enforce\nREPO=%s\n' "${BASH_REMATCH[1]}" > "$WORKDIR"/usr/lib/tungsten/provenance.conf
elif [ -n "${PROVENANCE_REPO:-}" ]; then   # dev builds (install/dev): the checkout's repository
  printf 'MODE=warn\nREPO=%s\n' "$PROVENANCE_REPO" > "$WORKDIR"/usr/lib/tungsten/provenance.conf
else
  printf 'MODE=off\nREPO=\n' > "$WORKDIR"/usr/lib/tungsten/provenance.conf
fi
# Rollback protection (/usr/lib/tungsten/rollback): its base index may only be written in
# the initrd, under PolicyAuthorize with the PCR signing key and the reference "initrd"
# (the signature ukify --sign-initrd-pcrs adds). From the public key: the key as the
# TPM2B_PUBLIC the initrd loads (RSA, SHA-256 name, decrypt|sign|userwithauth, no scheme,
# default exponent), and that policy's digest from the same bytes, so the two always
# agree. A base keeps the key it was set up with: after a new PCR key, append the old
# policies to keys/rollback-base-policies.old (one hex digest per line).
[ "$(openssl rsa -pubin -in "$PCR_PUB" -noout -text 2>/dev/null | sed -n 's/^Exponent: \([0-9]*\).*/\1/p')" = 65537 ] ||
  { echo "the PCR signing key is not RSA with exponent 65537" >&2; exit 1; }
python3 - "$(openssl rsa -pubin -in "$PCR_PUB" -noout -modulus | sed -n 's/^Modulus=//p')" \
  "$WORKDIR"/usr/lib/tungsten/rollback-pcr-key.tpm "$WORKDIR"/usr/lib/tungsten/rollback-base.policy <<'PYEOF'
import hashlib, struct, sys
n = bytes.fromhex(sys.argv[1])
assert len(n) in (256, 384, 512), len(n)
sha = lambda b: hashlib.sha256(b).digest()
# TPMT_PUBLIC: type RSA, nameAlg SHA-256, objectAttributes, empty authPolicy, TPMS_RSA_PARMS
# (symmetric NULL, scheme NULL, keyBits, exponent 0 = 65537), unique (the modulus).
public = (struct.pack('>HHI', 0x0001, 0x000B, (1 << 6) | (1 << 17) | (1 << 18)) + struct.pack('>H', 0)
          + struct.pack('>HHHI', 0x0010, 0x0010, len(n) * 8, 0) + struct.pack('>H', len(n)) + n)
open(sys.argv[2], 'wb').write(struct.pack('>H', len(public)) + public)
name = struct.pack('>H', 0x000B) + sha(public)
# TPM2_PolicyAuthorize from an empty digest: H(H(0 || CC_PolicyAuthorize || keyName) || policyRef),
# policyRef being SHA-256("initrd") as systemd makes it.
digest = sha(sha(bytes(32) + struct.pack('>I', 0x0000016A) + name) + sha(b'initrd'))
open(sys.argv[3], 'w').write(digest.hex() + '\n')
PYEOF
if [ -f "$SRC"/keys/rollback-base-policies.old ]; then
  grep -E '^[0-9a-f]{64}$' "$SRC"/keys/rollback-base-policies.old >> "$WORKDIR"/usr/lib/tungsten/rollback-base.policy
fi
# LOGO: the icon name of the mark (/usr/share/icons/hicolor/scalable/apps/tungstenos.svg).
# ID: our own, with ID_LIKE=arch for tools that look for Arch. With ID=arch, programs
# that know the Arch logo (DankMaterialShell's system logo) show it instead of LOGO.
sed -i -e 's/^NAME=.*/NAME="TungstenOS"/' -e 's/^PRETTY_NAME=.*/PRETTY_NAME="TungstenOS"/' \
  -e 's/^ID=.*/ID=tungstenos/' -e '/^ID_LIKE=/d' -e '/^LOGO=/d' "$WORKDIR"/usr/lib/os-release
grep -qx 'ID=tungstenos' "$WORKDIR"/usr/lib/os-release
printf 'ID_LIKE=arch\nLOGO=tungstenos\n' >> "$WORKDIR"/usr/lib/os-release
# Rollback protection epoch (/usr/lib/tungsten/rollback): versions below the floor in the
# TPM are refused before the disk passphrase. scripts/rollback-epoch.sh raises it over the
# previous image's (PREVIOUS_IMAGE: its .packages and .epoch, downloaded by build.yml) when
# a watched package has a new upstream version or Arch lists a fix; the rollback-epoch
# file is the lowest it can be. Published as <image>.epoch for the next build.
pacman --root "$WORKDIR" --dbpath "$WORKDIR"/var/lib/pacman -Q > "$WORKDIR.packages"
TUNGSTEN_EPOCH=$(bash "$SRC"/scripts/rollback-epoch.sh "$WORKDIR.packages" "${PREVIOUS_IMAGE:-}")
rm -f "$WORKDIR.packages"
[[ $TUNGSTEN_EPOCH =~ ^[1-9][0-9]{0,8}$ ]] || { echo "rollback epoch: not a number" >&2; exit 1; }
echo "$TUNGSTEN_EPOCH" > "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}.epoch"
cat >> "$WORKDIR"/usr/lib/os-release <<EOF
IMAGE_ID=${IMAGE_ID}
IMAGE_VERSION=${OS_BUILD_TAG}
SYSEXT_LEVEL=${OS_BUILD_TAG}
TUNGSTEN_EPOCH=${TUNGSTEN_EPOCH}
EOF

# dnscrypt-proxy: set each key, failing if it isn't present exactly once.
DNSCRYPT="$WORKDIR"/etc/dnscrypt-proxy/dnscrypt-proxy.toml
set_toml() {
  local n; n=$(grep -cE "^#? *$1 *=" "$DNSCRYPT")
  [ "$n" -eq 1 ] || { echo "dnscrypt-proxy.toml: '$1' found $n times" >&2; exit 1; }
  sed -i -E "s|^#? *$1 *=.*|$1 = $2|" "$DNSCRYPT"
}
set_toml server_names "['cloudflare', 'google']"
set_toml require_dnssec true
set_toml timeout 1000
set_toml blocked_query_response "'refused'"
set_toml dnscrypt_ephemeral_keys true
set_toml block_ipv6 true
set_toml skip_incompatible true
# Wait for the network as long as it takes (default: 60 s). After giving up it retries only
# at the next certificate refresh, hours later: a Wi-Fi card that came up late left the
# system without DNS until dnscrypt-proxy was restarted.
set_toml netprobe_timeout -1

# The only keyring systemd-sysupdate trusts.
install -Dm644 "$SRC"/keys/tungsten.pgp "$WORKDIR"/usr/lib/systemd/import-pubring.pgp
# Secure Boot database updates signed with the KEK (keys/sign-efi-update.sh), applied at
# boot by tungsten-secureboot-update.service.
# Development builds pass their own (SB_UPDATES_DIR, signed with the development KEK).
SB_UPDATES_DIR=${SB_UPDATES_DIR:-$SRC/keys/secureboot/updates}
if [ -d "$SB_UPDATES_DIR" ]; then
  mkdir -p "$WORKDIR"/usr/share/tungsten/secureboot-updates
  cp -r "$SB_UPDATES_DIR"/. "$WORKDIR"/usr/share/tungsten/secureboot-updates/
fi
# Verifies the dm-verity signatures of system extensions.
install -Dm644 "$SB_DIR"/db.pem "$WORKDIR"/usr/lib/verity.d/tungsten.crt
# Verifies the signed PCR 11 policy in each UKI (default path for systemd-cryptenroll).
install -Dm644 "$PCR_PUB" "$WORKDIR"/etc/systemd/tpm2-pcr-public-key.pem

# Development builds only (install/dev/build.sh --audit-all): the policy without its
# dontaudit rules, so refusals the policy normally hides show up in the audit log.
AUDIT_ALL=${TUNGSTEN_AUDIT_ALL:-0}
# Development builds only (install/dev/build.sh --permissive=<domain>): domains whose
# refusals are logged but not enforced, to collect a new domain's needs in one run.
PERMISSIVE=${TUNGSTEN_PERMISSIVE:-}
if { [ "$AUDIT_ALL" = 1 ] || [ -n "$PERMISSIVE" ]; } && [ "${UPDATE_URL:-}" != https://tungsten.invalid/ ]; then
  echo "TUNGSTEN_AUDIT_ALL and TUNGSTEN_PERMISSIVE are for development builds only" >&2; exit 1
fi
phase "Configuration (chroot)"
arch-chroot "$WORKDIR" /bin/bash -s "$POLICY" "$AUDIT_ALL" "$PERMISSIVE" <<'CHROOT'
set -euo pipefail
POLICY=$1 AUDIT_ALL=$2 PERMISSIVE=$3

# Users and groups declared by TungstenOS's own sysusers.d files (usbguard), copied in
# after the packages: otherwise the first boot creates them and writes /etc/passwd or
# /etc/group into the /etc overlay, where that copy hides every later image's IDs.
systemd-sysusers

ln -sf /usr/share/zoneinfo/UTC /etc/localtime
locale-gen

systemctl enable \
  greetd NetworkManager bluetooth firewalld usbguard tungsten-usbguard-init dnscrypt-proxy ntpd-rs \
  systemd-homed systemd-homed-firstboot auditd power-profiles-daemon systemd-oomd \
  tungsten-relabel tungsten-clear-console tungsten-sysext-sysusers tungsten-udev-early \
  tungsten-guard-check.timer tungsten-guard-execwatch fwupd-refresh.timer tungsten-secureboot-update tungsten-wifi-recover tungsten-wifi-watchdog tungsten-radio-timeout tungsten-loader-conf tungsten-usb-lock-status tungsten-usb-lock-boot \
  systemd-sysupdate.timer systemd-boot-update tungsten-boot-check tungsten-usr-verify tungsten-boot-confirm tungsten-flatpak-update.timer tungsten-flatpak-defaults \
  systemd-pcrlock-firmware-code systemd-pcrlock-firmware-config \
  systemd-pcrlock-secureboot-policy systemd-pcrlock-secureboot-authority \
  tungsten-pcrlock-predict systemd-pcrlock-make-policy systemd-sysext tungsten-sysupdate-channel
# sysupdate tells the sockets in /run/systemd/sysupdate/notify that an update is installed;
# the pcrlock one recomputes the TPM policy for the new UKI before the reboot (drop-in:
# pcrlock-predict --make-policy). Not enabled, nothing heard it: PCR 4 of the updated boot
# was outside the policy until the boot after it. The bootctl and sysext ones stay off:
# systemd-boot-update.service installs the boot loader at boot, and refreshing extensions
# would swap parts of /usr under the running session.
systemctl enable systemd-sysupdate-notify-pcrlock.socket
systemctl disable systemd-timesyncd.service
# Locale, keymap and timezone come from the image, and root stays locked: never ask.
systemctl mask systemd-firstboot.service
# oo7-daemon (Secret Service) with the session, so it takes the login password from PAM;
# locks the keyrings while a session is locked; XDG folders in the sidebar; user tmpfiles
# (Steam's data directory, tungsten-steam.conf), which the image's presets leave disabled;
# Dux Search's index service (file search in the Dux Shell launcher); exec directories for the
# Flatpak apps in TUNGSTEN_EXEC_APPS (/usr/lib/tungsten/exec-apps).
systemctl --global enable oo7-daemon.service tungsten-keyring-lock.service tungsten-user-folders.service tungsten-exec-apps.service \
  systemd-tmpfiles-setup.service systemd-tmpfiles-clean.timer dsearch.service
# See /etc/systemd/logind.conf
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

# SELinux: enforcing.
sed -i 's/^SELINUX=.*/SELINUX=enforcing/; s/^SELINUXTYPE=.*/SELINUXTYPE='"$POLICY"'/' /etc/selinux/config
# Permissions the kernel knows but the policy does not define yet are allowed (as on
# Fedora); with "deny" they are refused without any audit message, which breaks early
# boot services (kmod-static-nodes, systemd-pcrmachine) whenever the kernel is newer.
echo 'handle-unknown = allow' >> /etc/selinux/semanage.conf
semodule -n -s "$POLICY" -X 300 -i /root/tungsten-build/tungsten.pp
# The store keeps the setting, so the later rebuilds (semanage boolean) keep it too.
if [ "$AUDIT_ALL" = 1 ]; then
  echo "Development build: dontaudit rules disabled" >&2
  semodule -n -s "$POLICY" -DB
fi
if [ -n "$PERMISSIVE" ]; then
  for d in $PERMISSIVE; do
    [[ $d =~ ^[a-z0-9_]+_t$ ]] || { echo "not a domain type: $d" >&2; exit 1; }
    printf '(typepermissive %s)\n' "$d"
  done > /root/tungsten-build/permissive.cil
  echo "Development build: permissive domains: $PERMISSIVE" >&2
  semodule -n -s "$POLICY" -X 300 -i /root/tungsten-build/permissive.cil
fi
# Local SELinux settings, imported in one transaction: every separate semanage call
# rebuilds the whole binary policy (about 15 rebuilds before, one now).
#
# login: every login account is user_u (user_r, user_t): no role change is possible from
#   a session. The administrator only authorizes: run0 gets sysadm_t from PID 1's PAM
#   session (root's context), not from the caller's SELinux user.
# fcontext:
# - /etc defaults in the image carry the labels of their /etc paths.
# - systemd-pcrlock runs in its caller's domain (init_t for its services, sysadm_t for
#   tungsten-tpm-enroll) instead of systemd_pcrphase_t: that domain is made for
#   systemd-pcrextend and systemd-tpm2-setup, while pcrlock also reads /var, the event
#   log and block devices and writes the ESP credential the initrd unlocks with. Refused
#   there (silently, dontaudit), the TPM got each new policy but the ESP kept the old
#   one. A local file context, as refpolicy's systemd module defines this path itself.
# - Xwayland runs in the session's domain (user_t), like Hyprland, which starts it; local,
#   as refpolicy's wm module defines the path (wm_exec_t). user_wm_t cannot read the
#   keymap its xkbcomp (switched back to user_t) writes to /tmp ("Failed to activate
#   virtual core keyboard"), and isolates nothing: it may switch to user_t by running
#   any program.
# - Local /etc changes live in the overlay's upper directory on the root partition.
# - udisks mounts in /run/media/<user>, refpolicy labels only /media: there /run/media got
#   var_run_t and the user's folder udisks' own runtime type, which the session may not
#   even look at (dontaudit). As /media, both are mnt_t (the session may list them,
#   udisks may create and mount on them; tungsten-selinux.conf creates /run/media
#   labeled at boot).
# - Podman's helpers in /usr/lib/podman run as programs: quadlet is the user manager's
#   generator for ~/.config/containers/systemd, netavark and aardvark-dns set up container
#   networks for Podman itself; as lib_t neither may run them.
# boolean:
# - systemd_logind_get_bootloader: logind reads boot loader entries on the ESP (reboot
#   into a chosen entry).
# - xserver_allow_dri: the compositor (user_t) maps GPU buffers.
# - user_rw_noexattrfile: the session may write to USB sticks and other file systems
#   without SELinux labels (FAT, exFAT, NTFS); without it, only reading. Nothing on them
#   can be executed.
# - systemd_tmpfiles_manage_all: systemd-tmpfiles creates the directories of /var
#   (libvirt, AccountsService, udisks2, xkb, the greeter's cache, ...) on a fresh root
#   partition: each package's tmpfiles.d entry needs the target type, which refpolicy
#   grants only per service.
# - secure_mode_policyload, secure_mode_setbool: not even root (sysadm_t) can switch to
#   permissive, load another policy or change booleans at runtime; the policy changes
#   only with an image update. Booting with enforcing=0 needs a kernel command line
#   change, i.e. an unsigned add-on, which Secure Boot rejects.
semanage import -N -S "$POLICY" <<'SEMANAGE'
login -m -s user_u __default__
fcontext -a -e /etc /usr/share/factory/etc
fcontext -a -t bin_t /usr/lib/systemd/systemd-pcrlock
fcontext -a -t bin_t /usr/bin/Xwayland
fcontext -a -e /etc /var/lib/tungsten/etc/upper
fcontext -a -e /media /run/media
fcontext -a -f f -t bin_t '/usr/lib/podman/[^/]+'
boolean -m --on systemd_logind_get_bootloader
boolean -m --on xserver_allow_dri
boolean -m --on user_rw_noexattrfile
boolean -m --on systemd_tmpfiles_manage_all
boolean -m --on secure_mode_policyload
boolean -m --on secure_mode_setbool
SEMANAGE
# run0: PID 1 runs its PAM session, so pam_selinux looks up root's context "from init_t";
# use the admin domain instead of the user manager domain (selinux/tungsten.te).
ctx=/etc/selinux/$POLICY/contexts/users/root
grep -q '^system_r:init_t' "$ctx"
sed -i 's/^system_r:init_t.*/system_r:init_t\t\tsysadm_r:sysadm_t/' "$ctx"
# The policy store belongs to the image: installed systems would otherwise keep the
# store of their first boot, and rebuilding from it (semodule -B) would write an old
# policy into the /etc overlay that hides every later update. Read-only at runtime.
mkdir -p /usr/lib/tungsten
mv /var/lib/selinux /usr/lib/tungsten/selinux-store
echo 'store-root = /usr/lib/tungsten/selinux-store' >> /etc/selinux/semanage.conf

bash /root/tungsten-build/remove-suid.sh

# Firewall: drop unsolicited inbound traffic.
sed -i 's/^DefaultZone=.*/DefaultZone=drop/' /etc/firewalld/firewalld.conf

# USBGuard: block unknown devices; rules for devices present at first boot are
# generated by tungsten-usbguard-init.service.
conf=/etc/usbguard/usbguard-daemon.conf
sed -i -e 's/^ImplicitPolicyTarget=.*/ImplicitPolicyTarget=block/' \
       -e 's/^PresentDevicePolicy=.*/PresentDevicePolicy=apply-policy/' \
       -e 's/^InsertedDevicePolicy=.*/InsertedDevicePolicy=apply-policy/' \
       -e 's/^IPCAllowedGroups=.*/IPCAllowedGroups=wheel usbguard/' "$conf"
: > /etc/usbguard/rules.conf
printf 'Devices=listen\nPolicy=list\nExceptions=listen\n' > /etc/usbguard/IPCAccessControl.d/:usbguard
chmod 600 /etc/usbguard/IPCAccessControl.d/:usbguard

cat >> /etc/fstab <<'FSTAB'
tmpfs             /tmp              tmpfs  defaults,noexec,nosuid,nodev,mode=1777,size=4G                     0  0
tmpfs             /dev/shm          tmpfs  defaults,noexec,nosuid,nodev                                       0  0
# The only writable locations mounted exec (the root partition is noexec): Flatpak's apps
# and runtimes, Steam's per-user data (the client and games) and programs other Flatpak
# apps download (tungsten-apps: VSCodium's extensions). SELinux lets only Flatpak apps
# execute in the last two. nofail: without it a failed mount stops the boot in emergency mode,
# and root is locked there.
/var/lib/flatpak  /var/lib/flatpak  none   bind,exec,nosuid,nodev,x-mount.mkdir,nofail                        0  0
/var/lib/tungsten-steam /var/lib/tungsten-steam none bind,exec,nosuid,nodev,nofail                       0  0
/var/lib/tungsten-apps  /var/lib/tungsten-apps  none bind,exec,nosuid,nodev,nofail                       0  0
FSTAB

mkdir -p /etc/flatpak/remotes.d
curl -fsSL --proto '=https' https://dl.flathub.org/repo/flathub.flatpakrepo -o /etc/flatpak/remotes.d/flathub.flatpakrepo
# Only apps whose publisher Flathub has verified (tungsten-unverified-flatpaks lifts it).
echo 'Subset=verified' >> /etc/flatpak/remotes.d/flathub.flatpakrepo

# Label homed homes at login (see /usr/lib/tungsten/home-label).
# Before pam_selinux opens the user's context, so it runs in the login domain.
grep -q '^session *required *pam_selinux.so open' /etc/pam.d/system-login
sed -i '/^session *required *pam_selinux.so open/i session    optional   pam_exec.so quiet /usr/lib/tungsten/home-label' /etc/pam.d/system-login

# Brute force: pam_faillock (system-auth) already locks an account for 10 minutes after
# 3 failures, but its counters live in /run; every failure also waits 3 seconds.
grep -q '^auth *required *pam_faillock.so *preauth' /etc/pam.d/system-auth
sed -i '/^auth *required *pam_faillock.so *preauth/a auth       optional                    pam_faildelay.so     delay=3000000' /etc/pam.d/system-auth

# oo7: the login password unlocks the login keyring. pam_oo7 keeps it from auth and hands
# it to oo7-daemon in the session (auto_start: through oo7-daemon-login when the daemon
# is not up yet, which it picks up when it starts).
grep -q '^auth *include *system-local-login' /etc/pam.d/greetd
grep -q pam_oo7 /etc/pam.d/greetd || {
  sed -i '/^auth *include *system-local-login/a auth       optional     pam_oo7.so' /etc/pam.d/greetd
  sed -i '/^session *include *system-local-login/a session    optional     pam_oo7.so auto_start' /etc/pam.d/greetd
}

# The administrator (wheel) only authorizes run0/polkit; it may not log in at the login
# screen (a console login still works).
grep -q '^account *include *system-local-login' /etc/pam.d/greetd
sed -i '/^account *include *system-local-login/i account    requisite    pam_succeed_if.so quiet user notingroup wheel' /etc/pam.d/greetd

# Containers run only in gVisor. crun (Podman's dependency) would run them natively on the
# host kernel, in the Podman domain, which may execute container files: users could run
# their own native code, which noexec homes and SELinux otherwise prevent. Without the
# binary only runsc is left (containers.conf.d/50-tungsten.conf makes it the default).
rm -f /usr/bin/crun /usr/bin/runc
# Subordinate UIDs and GIDs for rootless Podman (newuidmap; visorbox uses --userns=keep-id).
# homed accounts are not in /etc/passwd, and their UIDs come from a fixed range
# (60001-60513): one entry per UID, which shadow accepts in place of the name, 65536 IDs
# each from 524288 on, so every account created later has its range too.
for f in /etc/subuid /etc/subgid; do
  for uid in $(seq 60001 60513); do
    echo "$uid:$((524288 + (uid - 60001) * 65536)):65536"
  done > "$f"
  chmod 644 "$f"
done

# Admin tools that live in /usr/lib/systemd, callable by name (run0 systemd-pcrlock ...).
for t in systemd-pcrlock systemd-sysupdate; do
  [ -e /usr/bin/$t ] || ln -s ../lib/systemd/$t /usr/bin/$t
done

# mDNS/Zeroconf: avahi comes in as a library (libcups, ostree, pipewire-pulse, ...); its
# daemon is D-Bus activatable, so "disabled" is not enough to keep the machine from
# announcing itself on every network. Network printers are added by address.
systemctl mask avahi-daemon.service avahi-daemon.socket
# pacman's keyring agents (sockets for /etc/pacman.d/gnupg, enabled by the pacman package)
# and the weekly key refresh over the network, both as root: pacman installs nothing on
# an installed system (images and extensions come signed, checked by sysupdate).
systemctl mask {dirmngr,gpg-agent,gpg-agent-browser,gpg-agent-extra,gpg-agent-ssh,keyboxd}@etc-pacman.d-gnupg.socket \
  archlinux-keyring-wkd-sync.timer
# Menu entries of tools that come in only as dependencies (avahi browsers, hwloc,
# v4l-utils): installed, but not offered in the app launcher.
for f in bvnc bssh avahi-discover lstopo qv4l2 qvidcap; do
  d=/usr/share/applications/$f.desktop
  if [ -f "$d" ]; then sed -i '/^\[Desktop Entry\]/a NoDisplay=true' "$d"; fi
done

# GSettings defaults from /usr/share/glib-2.0/schemas/90-tungsten.gschema.override.
glib-compile-schemas /usr/share/glib-2.0/schemas

# Boot splash: the TungstenOS mark, its filament heating up (root_files/usr/share/plymouth/
# themes/tungsten, layers from branding/make-logo.py). Plymouth's script module loads
# PNG images; the initramfs hook takes the theme directory along.
T=/usr/share/plymouth/themes/tungsten
for l in frame cold hot glow; do
  rsvg-convert -w 512 -h 512 -o $T/$l.png $T/$l.svg
done
# Rendered at their displayed sizes: Plymouth's own scaling is coarse (jagged text).
rsvg-convert -w 24 -h 24 -o $T/bullet.png $T/bullet.svg
for h in 24 32 40 48 56 64 72 88; do
  rsvg-convert -h $h -o $T/wordmark-$h.png $T/wordmark.svg
done
# Boot warnings: the filament states (scaled by the script like the mark), the countdown
# bar's pixels, and the headlines and key caps at the sizes the script picks from.
for l in warn-red warn-amber warn-burnt; do
  rsvg-convert -w 512 -h 512 -o $T/$l.png $T/$l.svg
done
rsvg-convert -o $T/warn-bar-track.png $T/warn-bar-track.svg
rsvg-convert -w 64 -h 64 -o $T/warn-dot.png $T/warn-dot.svg
rsvg-convert -o $T/warn-bar-fill.png $T/warn-bar-fill.svg
for t in damaged broken secureboot rollback rollback-setup; do
  for h in 40 48 56 64 72 88 104; do
    rsvg-convert -h $h -o $T/warn-title-$t-$h.png $T/warn-title-$t.svg
  done
done
for k in enter enter-default space; do
  for h in 28 34 40 48; do
    rsvg-convert -h $h -o $T/warn-key-$k-$h.png $T/warn-key-$k.svg
  done
done
rm -f $T/*.svg

passwd -l root
rm -rf /root/tungsten-build
# "uninitialized": the first boot (ConditionFirstBoot) mounts a transient ID over this
# labeled file and systemd-machine-id-commit saves it into the /etc overlay. Without the
# file, PID 1 creates it in the overlay before the new root partition is labeled, and the
# overlay keeps that unlabeled inode, so saving the ID fails on the first boot.
printf 'uninitialized\n' > /etc/machine-id
CHROOT

# System users and groups get the IDs in system-ids.conf, so files that installed systems
# keep in /var stay with their account across images.
phase "System IDs"
bash "$SRC"/scripts/pin-system-ids.sh "$WORKDIR" "$SRC"/system-ids.conf

# Programs that will not start because a library is missing or too old (repository skew).
arch-chroot "$WORKDIR" /bin/bash -c '
  for f in /usr/bin/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    out=$(ldd -r "$f" 2>&1) || continue
    grep -q "not found" <<<"$out" && continue   # optional dependency not installed
    bad=$(grep "undefined symbol" <<<"$out" | head -3)
    [ -n "$bad" ] && printf "::warning::%s will not start (library version skew):\n%s\n" "$f" "$bad"
  done; :'

# --- Drop files nothing in the image can use (there is no compiler) ---
phase "Drop files nothing in the image can use"
rm -rf "$WORKDIR"/usr/include "$WORKDIR"/usr/src/debug \
       "$WORKDIR"/usr/share/{doc,gtk-doc,info,devhelp,gir-1.0,vala} \
       "$WORKDIR"/usr/lib/{cmake,pkgconfig} "$WORKDIR"/usr/share/pkgconfig
find "$WORKDIR"/usr/lib -name '*.a' -type f -delete
# CJK fonts: Regular and Bold of Sans and Serif only. The other ten weights (about 21 MB
# each, already compressed, so nearly full size in /usr) are drawn with the nearest kept
# weight; CJK text renders either way.
for cjk_font in "$WORKDIR"/usr/share/fonts/noto-cjk/Noto{Sans,Serif}CJK-*.ttc; do
  case "$cjk_font" in
    *-Regular.ttc | *-Bold.ttc) ;;
    *) rm -f "$cjk_font" ;;
  esac
done
echo "Largest directories in /usr:"
du -x --max-depth=3 "$WORKDIR"/usr 2>/dev/null | sort -rn | sed -n '2,21p' | numfmt --field=1 --from-unit=1024 --to=iec | sed "s#$WORKDIR##"

# --- Package database: read-only in /usr, so `pacman -Q` describes exactly this image ---
phase "Package database"
# (sync: the repositories' package lists at build time, for -Qm/-Qn and -Si). Extensions
# add their own packages' entries (build_extension). /var/lib/pacman stays for the
# extension builds but is not part of the installed system.
mkdir -p "$WORKDIR"/usr/lib/pacman
cp -a "$WORKDIR"/var/lib/pacman/local "$WORKDIR"/var/lib/pacman/sync "$WORKDIR"/usr/lib/pacman/
grep -q '^#DBPath' "$WORKDIR"/etc/pacman.conf
sed -i 's|^#DBPath.*|DBPath      = /usr/lib/pacman/|' "$WORKDIR"/etc/pacman.conf
# The image's package versions, published with it: scripts/security-check.sh compares them
# with the Arch Security Tracker and starts a build when a fix is out.
pacman --root "$WORKDIR" --dbpath "$WORKDIR"/var/lib/pacman -Q > "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}.packages"

# --- Hermetic /usr: everything outside /usr is recreated from /usr on boot ---
phase "Hermetic /usr"
FACTORY="$WORKDIR"/usr/share/factory
TMPFILES="$WORKDIR"/usr/lib/tmpfiles.d/tungsten-factory.conf
rm -rf "$FACTORY" && mkdir -p "$FACTORY/var/lib"
# pacman's keyring: archlinux-keyring's install script creates a local master key, whose
# private half would ship to every machine in this public image. Nothing uses pacman at
# runtime (/usr is read-only); "pacman-key --init" makes a machine its own if needed.
# Extensions are verified with the build host's keyring (pacstrap).
rm -rf "$WORKDIR"/etc/pacman.d/gnupg
# /etc defaults: the lower layer of the /etc overlay.
cp -a "$WORKDIR"/etc "$FACTORY"/etc
{
  echo "# Generated by build.sh: recreates the image's skeleton outside /usr."
  for p in "$WORKDIR"/*; do
    n=$(basename "$p")
    case "$n" in usr|etc|var|proc|sys|dev|run|tmp) continue ;; esac
    if [ -L "$p" ]; then echo "L /$n - - - - $(readlink "$p")"
    elif [ -d "$p" ]; then echo "d /$n $(stat -c %a "$p") - - -"; fi
  done
  echo "d /efi 0755 - - -"
  for p in "$WORKDIR"/var/lib/*; do
    n=$(basename "$p")
    [ "$n" = pacman ] && continue
    cp -a "$p" "$FACTORY/var/lib/$n"
    echo "C /var/lib/$n - - - - /usr/share/factory/var/lib/$n"
  done
} > "$TMPFILES"

# --- System extensions ---
phase "System extensions"
# Each is built on an overlay above the finished base tree, so it contains exactly the
# files its packages add or change. Only /usr is kept.
FC="$WORKDIR/etc/selinux/$POLICY/contexts/files/file_contexts"
declare -A EXT_HASH
build_extension() {
  local name=$1 comp=$SRC/components/$1 E=$EXTDIR/$1 pkgs units u t targets
  mkdir -p "$E"/rw "$E"/merged "$E"/tree "$E"/repart.d
  # The container's own overlayfs cannot hold an upper directory; use memory.
  mount -t tmpfs -o size=12G tmpfs "$E"/rw
  mkdir -p "$E"/rw/upper "$E"/rw/work
  mount -t overlay overlay -o "lowerdir=$WORKDIR,upperdir=$E/rw/upper,workdir=$E/rw/work" "$E"/merged
  read -ra pkgs <<<"$(words "$comp"/packages)"
  # Kernel modules would make pacman rebuild the initramfs, which an extension does not
  # contain, and before the IPE policy it needs exists ("file not found: hardened.policy.p7b").
  # pacman reads HookDir on the build system, not under --root: mask the hook there.
  mkdir -p /etc/pacman.d/hooks
  ln -sfn /dev/null /etc/pacman.d/hooks/90-mkinitcpio-install.hook
  pacstrap -C "$PACMAN_CONF" -c "$E"/merged "${pkgs[@]}" || { sleep 30; pacstrap -C "$PACMAN_CONF" -c "$E"/merged "${pkgs[@]}"; }
  rm -f /etc/pacman.d/hooks/90-mkinitcpio-install.hook
  [ -d "$comp"/root_files ] && cp -r "$comp"/root_files/. "$E"/merged/
  # Enable units through .wants symlinks under /usr, as /etc is not part of an extension.
  read -ra units <<<"$(words "$comp"/units)"
  for u in "${units[@]}"; do
    [[ $u == *.* ]] || u=$u.service
    [ -f "$E"/merged/usr/lib/systemd/system/"$u" ] || { echo "$name: unit $u not found" >&2; exit 1; }
    targets=$(sed -n 's/^\(WantedBy\|RequiredBy\)=//p' "$E"/merged/usr/lib/systemd/system/"$u")
    # Static units (no [Install] target, e.g. asusd) are pulled in by multi-user.target.
    [ -n "$targets" ] || { echo "$name: $u has no [Install] target, linking into multi-user.target"; targets=multi-user.target; }
    for t in $targets; do
      mkdir -p "$E"/merged/usr/lib/systemd/system/"$t".wants
      ln -sf ../"$u" "$E"/merged/usr/lib/systemd/system/"$t".wants/"$u"
    done
  done
  umount "$E"/merged

  # What the packages add to /etc (libvirt's configuration and default network, ...) goes
  # to /usr/share/factory/etc, and tmpfiles copies it to /etc at boot where it is missing,
  # so local changes stay. Base files the packages changed (passwd, group, ...) stay out.
  local f rel etc_new=() etc_changed=()
  if [ -d "$E"/rw/upper/etc ]; then
    while IFS= read -r -d '' f; do
      rel=${f#"$E"/rw/upper/}
      case $rel in etc/ld.so.cache|etc/pacman.d/*) continue ;; esac
      if [ -e "$WORKDIR/$rel" ] || [ -L "$WORKDIR/$rel" ]; then etc_changed+=("/$rel"); else etc_new+=("$rel"); fi
    done < <(find "$E"/rw/upper/etc \( -type f -o -type l \) -print0 | sort -z)
  fi
  if [ ${#etc_new[@]} -gt 0 ]; then
    mkdir -p "$E"/rw/upper/usr/lib/tmpfiles.d
    for rel in "${etc_new[@]}"; do
      mkdir -p "$E/rw/upper/usr/share/factory/$(dirname "$rel")"
      cp -dp "$E/rw/upper/$rel" "$E/rw/upper/usr/share/factory/$rel"
      echo "C /$rel - - - - /usr/share/factory/$rel"
    done > "$E"/rw/upper/usr/lib/tmpfiles.d/tungsten-ext-"$name".conf
    echo "$name: ${#etc_new[@]} files for /etc as factory defaults"
  fi
  [ ${#etc_changed[@]} -eq 0 ] || echo "::warning::$name: changes to base files in /etc are not part of the extension: ${etc_changed[*]}"

  # Copy without xattrs: overlayfs metadata must not reach the image.
  cp -dR --preserve=mode,ownership,timestamps,links "$E"/rw/upper/usr "$E"/tree/usr
  # The extension's packages in the package database (the base's entries are in the base).
  if [ -d "$E"/rw/upper/var/lib/pacman/local ]; then
    mkdir -p "$E"/tree/usr/lib/pacman/local
    cp -dR --preserve=mode,ownership,timestamps "$E"/rw/upper/var/lib/pacman/local/. \
      "$E"/tree/usr/lib/pacman/local/
  fi
  find "$E"/tree/usr -type c -delete
  rm -rf "$E"/tree/usr/include "$E"/tree/usr/src "$E"/tree/usr/share/{doc,gtk-doc,info,man} \
         "$E"/tree/usr/lib/{cmake,pkgconfig}
  # nvidia-modprobe needs no setuid bit: nvidia-utils' udev rule runs it as root.
  find "$E"/tree/usr -type f -perm /6000 -exec chmod ug-s {} +
  # File capabilities, with the owner and mode they go with (components/<name>/capabilities:
  # path owner:group mode capabilities). Set here because the copy above leaves extended
  # attributes behind, and a package cannot bring them: ipkvm's drmtap-helper.
  if [ -f "$comp"/capabilities ]; then
    local cpath cowner cmode ccaps
    while read -r cpath cowner cmode ccaps; do
      case $cpath in ''|'#'*) continue ;; esac
      [ -f "$E/tree/$cpath" ] || { echo "$name: $cpath (capabilities) not found" >&2; exit 1; }
      chown "$cowner" "$E/tree/$cpath"
      chmod "$cmode" "$E/tree/$cpath"
      setcap "$ccaps" "$E/tree/$cpath"
      echo "$name: $cpath $cowner $cmode $(getcap "$E/tree/$cpath" | cut -d' ' -f2-)"
    done < "$comp"/capabilities
  fi
  [ -d "$E"/tree/usr/lib/tmpfiles.d ] && \
    sed -i -E '/^[zZ][[:space:]]+\/usr\S*[[:space:]]+[0-7]?[2467][0-7]{3}[[:space:]]/d' "$E"/tree/usr/lib/tmpfiles.d/*.conf
  mkdir -p "$E"/tree/usr/lib/extension-release.d
  printf 'ID=tungstenos\nSYSEXT_LEVEL=%s\nSYSEXT_SCOPE=system\n' "$OS_BUILD_TAG" \
    > "$E"/tree/usr/lib/extension-release.d/extension-release."$name"
  umount "$E"/rw

  phase "Extension $name: EROFS and verity"
  mkfs.erofs -L "$name" --mount-point=/usr --file-contexts="$FC" \
    -zzstd,level=15 -C262144 -Efragments,ztailpacking,48bit "$E"/usr.erofs "$E"/tree/usr
  printf '[Partition]\nType=usr\nCopyBlocks=%s\nVerity=data\nVerityMatchKey=usr\n' "$E"/usr.erofs > "$E"/repart.d/10-usr.conf
  printf '[Partition]\nType=usr-verity\nVerity=hash\nVerityMatchKey=usr\nMinimize=best\n' > "$E"/repart.d/20-usr-verity.conf
  printf '[Partition]\nType=usr-verity-sig\nVerity=signature\nVerityMatchKey=usr\n' > "$E"/repart.d/30-usr-verity-sig.conf
  # Offline: the image is a file, built without loop devices, which containers may not
  # get (install/dev/build.sh under podman: "Failed to make loopback device").
  EXT_HASH[$name]=$(systemd-repart --offline=yes --empty=create --size=auto --dry-run=no \
      --definitions="$E"/repart.d --private-key="$SB_DIR"/db.key --certificate="$SB_DIR"/db.pem \
      --json=short "$OUT/${name}_${OS_BUILD_TAG}.raw" | jq -r '[.[] | .roothash // empty | select(. != "")][0]')
  [[ ${EXT_HASH[$name]} =~ ^[0-9a-f]{64}$ ]] || { echo "$name: no verity root hash" >&2; exit 1; }
  echo "$name extension hash: ${EXT_HASH[$name]}"
}
for e in "${EXTENSIONS[@]}"; do phase "Extension $e: packages and tree"; build_extension "$e"; done

# --- Bootloader (installed to the ESP by systemd-boot-update.service) ---
phase "Bootloader"
sbsign --key "$SB_DIR"/db.key --cert "$SB_DIR"/db.pem \
  --output "$WORKDIR"/usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed \
  "$WORKDIR"/usr/lib/systemd/boot/efi/systemd-bootx64.efi
cp "$WORKDIR"/usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}.systemd-bootx64.efi"

# --- /usr image and verity ---
phase "/usr EROFS"
# 48bit (Linux 6.15+): byte-aligned compressed extents. Block-aligned zstd needs a binary
# search per cluster (zstd cannot fill an exact output size): measured on 5 GB of system
# files with 4 workers, 1026 s and 1543 MB block-aligned, 116 s and 1514 MB with 48bit.
USR_IMG=/tmp/usr.erofs
VERITY_IMG=/tmp/usr.verity
mkfs.erofs -L "${OS_BUILD_TAG}" --mount-point=/usr --file-contexts="$FC" \
  -zzstd,level=15 -C262144 -Efragments,ztailpacking,48bit "$USR_IMG" "$WORKDIR/usr"

phase "/usr verity"
# Forward error correction (Reed-Solomon, 2 roots: about 0.8% of /usr), as on Android: a
# corrupted block is rebuilt from it while it is read instead of failing. Written after the
# hash tree in the same file, so it travels in the usr-verity partition and sysupdate's
# transfer stays as it is (the 512 MiB partition holds hashes and FEC with room to spare).
# Computed against the hash file alone: with the FEC in the hash device, the kernel covers
# the hash area up to fec-offset, where the hashes end (cryptsetup's VERITY_FEC_blocks).
FEC_ROOTS=2
# verity_fec DATA HASH: writes HASH (hash tree, then FEC), prints "<root hash> <fec offset>".
verity_fec() {
  local data=$1 hash=$2 fec root off
  fec=$(mktemp)
  root=$(veritysetup format --fec-device="$fec" --fec-roots="$FEC_ROOTS" "$data" "$hash" |
    awk '/Root hash:/ {print $3}')
  [ "${#root}" -eq 64 ] || { echo "Failed to extract verity root hash" >&2; return 1; }
  off=$(stat -c %s "$hash")
  (( off % 4096 == 0 )) || { echo "verity hash file size $off is not block aligned" >&2; return 1; }
  cat "$fec" >> "$hash"
  rm -f "$fec"
  echo "$root $off"
}
verity_check() {   # DATA HASH ROOT OFFSET: veritysetup verify with the FEC in place
  veritysetup verify "$1" "$2" "$3" --fec-device="$2" --fec-offset="$4" --fec-roots="$FEC_ROOTS"
}
# Self-test of this layout on a small image: it verifies, and a corrupted block is one the
# FEC can repair (veritysetup only reads the FEC once a hash check fails).
t=$(mktemp -d)
head -c 64M /dev/urandom > "$t/data"
read -r troot toff < <(verity_fec "$t/data" "$t/hash")
verity_check "$t/data" "$t/hash" "$troot" "$toff" >/dev/null ||
  { echo "verity FEC self-test: a clean image does not verify" >&2; exit 1; }
head -c 4096 /dev/urandom | dd of="$t/data" bs=4096 seek=1000 conv=notrunc status=none
out=$(verity_check "$t/data" "$t/hash" "$troot" "$toff" 2>&1) &&
  { echo "verity FEC self-test: a corrupted image verifies" >&2; exit 1; }
grep -q 'repairable errors with FEC' <<<"$out" ||
  { echo "verity FEC self-test: the FEC cannot repair one corrupted block: $out" >&2; exit 1; }
rm -rf "$t"
echo "verity FEC self-test passed (${out##*Found })"

read -r VERITY_HASH FEC_OFFSET < <(verity_fec "$USR_IMG" "$VERITY_IMG")
[ "${#VERITY_HASH}" -eq 64 ] || exit 1
verity_check "$USR_IMG" "$VERITY_IMG" "$VERITY_HASH" "$FEC_OFFSET" >/dev/null ||
  { echo "/usr does not verify with its FEC at offset $FEC_OFFSET" >&2; exit 1; }
echo "verity: hashes $FEC_OFFSET bytes, with FEC $(stat -c %s "$VERITY_IMG") bytes"
# Partition UUIDs derive from the root hash (Discoverable Partitions Spec).
hex_to_uuid() { echo "${1:0:8}-${1:8:4}-${1:12:4}-${1:16:4}-${1:20:12}"; }
UUID_USR=$(hex_to_uuid "${VERITY_HASH:0:32}")
UUID_VERITY=$(hex_to_uuid "${VERITY_HASH:32:32}")
mv "$USR_IMG"    "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}_${UUID_USR}.usr.raw"
mv "$VERITY_IMG" "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}_${UUID_VERITY}.usr-verity.raw"
echo "usr hash: $VERITY_HASH"
# GitHub rejects release assets of 2 GiB or more; fail here rather than at upload.
for f in "$OUT"/*; do
  [ "$(stat -c %s "$f")" -lt 2147483648 ] || { echo "$(basename "$f") is $(du -h "$f" | cut -f1), over GitHub's 2 GiB asset limit" >&2; exit 1; }
done
ls -lh "$OUT"

# --- IPE policy (initramfs only, as it embeds the verity hash) ---
phase "IPE policy"
mkdir -p "$WORKDIR"/etc/ipe_setup
cat > "$WORKDIR"/etc/ipe_setup/hardened.policy <<EOF
policy_name=hardened policy_version=0.0.0

DEFAULT action=DENY
# Execution is governed by SELinux and noexec mounts (Flatpak needs /var/lib/flatpak).
DEFAULT op=EXECUTE action=ALLOW

op=KMODULE  dmverity_roothash=sha256:$VERITY_HASH action=ALLOW
op=KMODULE  boot_verified=TRUE action=ALLOW
op=FIRMWARE dmverity_roothash=sha256:$VERITY_HASH action=ALLOW
op=FIRMWARE boot_verified=TRUE action=ALLOW
EOF
for e in "${EXTENSIONS[@]}"; do
  printf 'op=KMODULE  dmverity_roothash=sha256:%s action=ALLOW\nop=FIRMWARE dmverity_roothash=sha256:%s action=ALLOW\n' \
    "${EXT_HASH[$e]}" "${EXT_HASH[$e]}" >> "$WORKDIR"/etc/ipe_setup/hardened.policy
done
openssl smime -sign -in "$WORKDIR"/etc/ipe_setup/hardened.policy \
  -signer "$SB_DIR"/db.pem -inkey "$SB_DIR"/db.key \
  -noattr -nodetach -nosmimecap -outform der \
  -out "$WORKDIR"/etc/ipe_setup/hardened.policy.p7b
arch-chroot "$WORKDIR" mkinitcpio -p linux-tungsten

# --- UKI ---
phase "UKI"
BOOT="$WORKDIR"/boot
CMDLINE=(
  # Boot: verified /usr, encrypted writable root (lazytime: access and change times are
  # kept in memory and written with other updates, not as a write of their own each time)
  # FEC: in the usr-verity partition after the hashes; its partition UUID is the second half
  # of the root hash, so the path is known here whichever slot (A or B) the update lands in.
  # No panic-on-corruption: a block the FEC cannot repair fails with an I/O error (never the
  # altered data), and tungsten-usr-corrupt.service marks the version bad, warns in Tungsten
  # Guard and restarts into the other version 30 seconds later (powers off without one).
  usrhash="$VERITY_HASH"
  systemd.verity_usr_options=fec-device=/dev/disk/by-partuuid/$UUID_VERITY,fec-offset=$FEC_OFFSET,fec-roots=$FEC_ROOTS
  mount.usrfstype=erofs mount.usrflags=ro
  root=/dev/mapper/root rootfstype=ext4 rootflags=nosuid,nodev,noexec,lazytime rw
  rd.emergency=halt rd.shell=0 systemd.ssh_auto=no audit_backlog_limit=8192
  # Credentials from the ESP: only the pcrlock policy. Anyone who can start another OS on
  # this machine can seal others to its TPM, and PCR 12, which measures them, is not part
  # of the disk key's policy.
  'systemd.import_credentials_filter=pcrlock.*'
  # LSMs and lockdown
  lsm=landlock,lockdown,yama,integrity,selinux,bpf,ipe ipe.enforce=1
  lockdown=confidentiality module.sig_enforce=1 bdev_allow_write_mounted=0
  proc_mem.force_override=never
  # Memory
  slab_nomerge slab_debug=FZ init_on_alloc=1 init_on_free=1 page_alloc.shuffle=1
  randomize_kstack_offset=on hash_pointers=always vsyscall=none vdso32=0
  oops=panic debugfs=off zswap.enabled=0
  # Reboot at once on a panic from the first moment (kernel.panic=-1 only applies once
  # sysctl has run; before that the kernel's default waits forever): an oops early in boot
  # reboots, so boot counting can fall back.
  panic=-1
  # Plain kCFI everywhere, as on AMD (no IBT there). On Intel with IBT the default is
  # paranoid FineIBT, whose ITS thunks break plain retpoline calls such as __efi_call:
  # Tiger Lake panicked in the first EFI runtime call (upstream bug, not patched here).
  cfi=kcfi
  # Entropy
  random.trust_cpu=off random.trust_bootloader=off extra_latent_entropy
  # DMA
  iommu=force iommu.strict=1 iommu.passthrough=0 amd_iommu=force_isolation intel_iommu=on
  amdgpu.iommu_perfopt=0
  efi=disable_early_pci_dma modprobe.blacklist=thunderbolt mem_encrypt=on
  pti=on spectre_v2=on spec_store_bypass_disable=on l1d_flush=on l1tf=full,force
  gather_data_sampling=force tsx=off kvm.nx_huge_pages=force kvm.mitigate_smt_rsb=1
  # KVM
  kvm_amd.sev=1 kvm_amd.sev_es=1 kvm_amd.sev_snp=1 kvm-amd.nested=0 kvm-intel.nested=0
  kvm-intel.vmentry_l1d_flush=always
  # Misc
  # Plymouth waits for the GPU driver (i915, xe or amdgpu from the initramfs, see the
  # tungsten mkinitcpio hook) instead of starting on the firmware framebuffer: the driver
  # taking over mid-splash and Plymouth moving to it each blanked the screen. Without such
  # a driver it falls back to the firmware framebuffer after its device timeout.
  preempt=full loglevel=0 quiet splash
  # amdgpu keeps the display the firmware set up instead of switching it off and on again
  # (seconds of black on raptor's monitors when it takes over from simpledrm). On by
  # default only for APUs; forced here for desktop cards too, which AMD does not test.
  # Trial: keep or drop after testing on raptor (RX 6650 XT).
  amdgpu.seamless=1
  # Plymouth shows the text log instead of the splash when a serial console is active;
  # virt-manager adds one (console=uart,... through SMBIOS for systemd-stub).
  plymouth.ignore-serial-consoles
)
cat "$BOOT"/*-ucode.img > /tmp/ucode.img
ukify build \
  --output /tmp/uki.efi \
  --cmdline "${CMDLINE[*]}" \
  --os-release "@$WORKDIR/usr/lib/os-release" \
  --microcode /tmp/ucode.img \
  --linux "$BOOT/vmlinuz-linux-tungsten" \
  --initrd "$BOOT/initramfs-linux-tungsten.img" \
  --pcr-private-key "$SB_DIR"/tpm2-pcr-private-key.pem \
  --pcr-public-key "$PCR_PUB" \
  --sign-initrd-pcrs
sbsign --key "$SB_DIR"/db.key --cert "$SB_DIR"/db.pem \
  --output "$OUT/${IMAGE_ID}_${OS_BUILD_TAG}.efi" /tmp/uki.efi

rm -rf /tmp/ucode.img /tmp/uki.efi "$PACMAN_CONF" "$SEBUILD" "$EXTDIR"
ls -lh "$OUT"
phase_summary
