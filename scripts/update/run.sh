#!/usr/bin/env bash
# Runs every updater. Verified routine updates (exit 0) are committed to the current
# branch and pushed; updates that need review (exit 10) go to auto/<name> branches
# with a pull request. Writes the package groups to rebuild to $GITHUB_OUTPUT.
set -euo pipefail
cd "$(dirname -- "$0")/../.."
BRANCH=$(git rev-parse --abbrev-ref HEAD)
START=$(git rev-parse HEAD)
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
failed=()

push_branch() { [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$BRANCH")" ] || git push -q origin "$BRANCH"; }

open_pr() {
  local name=$1 title=$2 body=$3 b=auto/$1
  push_branch
  git stash push -q -u
  git checkout -q -B "$b"
  git stash pop -q
  git add -A
  git commit -q -m "$title" -m "$body"
  local mine theirs=""
  mine=$(git diff HEAD~1 HEAD | git patch-id --stable | cut -d' ' -f1)
  if git fetch -q origin "$b" 2>/dev/null; then
    theirs=$(git diff "origin/$BRANCH...FETCH_HEAD" | git patch-id --stable | cut -d' ' -f1)
  fi
  if [ "$mine" = "$theirs" ] && gh pr view "$b" --json state -q .state 2>/dev/null | grep -qx OPEN; then
    echo "  pull request for $b is already up to date"
  else
    git push -q -f origin "$b"
    # Assigned to the repository owner: GitHub notifies (and emails) about pull requests
    # only those taking part, and a bot's pull request otherwise involves nobody.
    local owner=${GITHUB_REPOSITORY_OWNER:-}
    if gh pr view "$b" --json state -q .state 2>/dev/null | grep -qx OPEN; then
      gh pr edit "$b" --title "$title" --body "$body" ${owner:+--add-assignee "$owner"} >/dev/null
    else
      gh pr create --base "$BRANCH" --head "$b" --title "$title" --body "$body" ${owner:+--assignee "$owner"} >/dev/null
    fi
    echo "  pull request: $b"
  fi
  git checkout -q "$BRANCH"
}

# The package is up to date on the branch (updated by hand, or the pull request was
# merged another way): an open pull request for it only offers a stale change.
close_superseded_pr() {
  local name=$1 b=auto/$1
  if ! gh pr view "$b" --json state -q .state 2>/dev/null | grep -qx OPEN; then
    return 0
  fi
  gh pr close "$b" --delete-branch \
    --comment "Superseded: $name is already up to date on $BRANCH." >/dev/null
  echo "  closed superseded pull request: $b"
}

run() {
  local name=$1 out rc=0 report
  shift
  report=$(mktemp)
  out=$(REPORT=$report GNUPGHOME=$(mktemp -d) "$@") || rc=$?
  echo "$name: ${out:-no output} (exit $rc)"
  if git diff --quiet && [ -z "$(git ls-files --others --exclude-standard)" ]; then
    if [ "$rc" -eq 0 ]; then
      close_superseded_pr "$name"
    elif [ "$rc" -ne 10 ]; then
      failed+=("$name")
    fi
    return 0
  fi
  local body; body=$( [ -s "$report" ] && cat "$report" || echo "$out" )
  case $rc in
    0)  git add -A; git commit -q -m "Update $name" -m "$body" ;;
    10) open_pr "$name" "Update $name" "$body" ;;
    *)  failed+=("$name"); git checkout -q -- .; git clean -fdq ;;
  esac
}

run trivalent       python3 packages/trivalent/update.py
run nvidia          kernel/sync-nvidia.sh
run erofs-utils     scripts/update/erofs-utils.sh
run selinux         scripts/update/selinux.sh
# After selinux, which may already have the versions these would add.
for package in pambase-selinux pam-selinux coreutils-selinux findutils-selinux iproute2-selinux \
               psmisc-selinux shadow-selinux util-linux-selinux systemd-selinux dbus-broker-selinux; do
  run "$package" scripts/update/selinux-arch.sh "$package"
done
run kernel          kernel/update-kernel.sh
run secureblue      scripts/update/secureblue.sh
run hardened_malloc scripts/update/hardened-malloc.sh
run dms-greeter     scripts/update/greeter.sh
run gvisor          scripts/update/gvisor.sh
run visorbox        scripts/update/visorbox.sh
run oh-my-posh      scripts/update/git-tag.sh oh-my-posh https://github.com/JanDeDobbeleer/oh-my-posh.git
run fzf-tab         scripts/update/git-tag.sh fzf-tab https://github.com/Aloxaf/fzf-tab.git
run dux-files       scripts/update/git-tag.sh dux-files https://github.com/duxlabs-dev/dux-files.git
run dux-search      scripts/update/git-tag.sh dux-search https://github.com/duxlabs-dev/dux-search.git
run dux-music       scripts/update/git-tag.sh dux-music https://github.com/duxlabs-dev/dux-music.git
run dux-edit        scripts/update/git-tag.sh dux-edit https://github.com/duxlabs-dev/dux-edit.git
run dux-qt-runtime  scripts/update/git-tag.sh dux-qt-runtime https://github.com/duxlabs-dev/dux-qt-runtime.git
run aquamarine      scripts/update/aquamarine.sh
run hyprland        scripts/update/hyprland.sh
# After hyprland, which sets the pkgrel this one raises.
run hyprland-static scripts/update/hyprland-static.sh
run oo7             scripts/update/oo7.sh
run ipkvm-os-services scripts/update/ipkvm-os-services.sh
run zstd            scripts/update/zstd.sh
run qt-rebuild      scripts/update/qt-rebuild.sh
run soname-rebuild  scripts/update/soname-rebuild.sh
push_branch

# Security advisories become issues; they change no files.
scripts/update/advisories.sh || failed+=(advisories)

changed=$(git diff --name-only "$START" HEAD)
groups=()
grep -qE '^kernel/(PKGBUILD|config\.(base|fragment|slim)|patches/|patch-overrides/)' <<<"$changed" && groups+=(kernel)
grep -qE '^packages/(build-selinux\.sh|refpolicy-user-exec-content\.sh|archlinuxhardened\.asc|selinux-updates/|erofs-utils-selinux/)' <<<"$changed" && groups+=(selinux)
grep -qE '^packages/(trivalent|hardened_malloc|greetd-dms-greeter|usbguard-notifier|dux-qt-runtime|no_rlimit_as|qtengine|gvisor|visorbox|oh-my-posh|fzf-tab|dux-files|dux-search|dux-music|dux-edit|aquamarine|hyprland|hyprland-static|oo7|ipkvm-os-services|zstd)/' <<<"$changed" && groups+=(misc)
echo "groups=${groups[*]}" >> "${GITHUB_OUTPUT:-/dev/stdout}"

if [ ${#failed[@]} -gt 0 ]; then
  echo "updaters failed: ${failed[*]}" >&2
  exit 1
fi
