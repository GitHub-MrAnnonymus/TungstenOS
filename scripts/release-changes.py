#!/usr/bin/env python3
"""Writes the change history that Tungsten Guard shows with an update (JSON, on stdout).

The release notes on GitHub compare an image with one other image. A machine can come from any
earlier one, so this file holds an entry for each of the last builds, compared with the build
before it, and the machine adds up the entries since the version it runs
(/usr/lib/tungsten/release-changes). Published with each image as tungsten_<version>.changes
and listed in the signed SHA256SUMS.

Usage: release-changes.py OLD_TAG OLD_PACKAGES NEW_TAG NEW_PACKAGES COMMITS [HISTORY]
         *_PACKAGES  package lists with "name version" lines
         COMMITS     the titles of the commits between the two builds, one on each line
         HISTORY     the file published with the old build

The security fixes come from security-fixes.py, which also explains its environment.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

MAX_ENTRIES = 60
MAX_COMMITS = 50
KERNEL = "linux-tungsten"


def read_package_list(file):
    with open(file, encoding="utf-8") as lines:
        return dict(line.split() for line in lines if line.strip())


def package_changes(old, new):
    """Every package that differs; old is null for an added one, new for a removed one."""
    return [{"name": name, "old": old.get(name), "new": new.get(name)}
            for name in sorted(old.keys() | new.keys()) if old.get(name) != new.get(name)]


def security_fixes(old_file, new_file, new):
    """Returns the fixes by package, and whether every source could be read."""
    script = Path(__file__).with_name("security-fixes.py")
    result = subprocess.run([sys.executable, script, old_file, new_file],
                            stdout=subprocess.PIPE, text=True)
    complete = result.returncode == 0
    fixes = {}
    for line in result.stdout.splitlines():
        kind, name, *fields = line.split("\t")
        if kind == "unavailable":
            complete = False
            continue
        # The trackers' name, back to the name of our SELinux build.
        if name not in new and f"{name}-selinux" in new:
            name = f"{name}-selinux"
        fix = fixes.setdefault(name, {"name": name, "ids": [], "fixes": 0, "links": []})
        if kind == "fix":
            fix["ids"] = fields[2].split(",")
        elif kind == "chrome":
            release, count, link = fields[2:5]
            fix["fixes"] += int(count)
            fix["links"].append({"text": f"Chrome {release}", "url": link})
    return fixes, complete


def add_kernel(fixes, old, new):
    """The kernel fixes too many issues to list: its changelog instead."""
    if KERNEL not in old or KERNEL not in new:
        return
    old_version = old[KERNEL].rpartition("-")[0]
    new_version = new[KERNEL].rpartition("-")[0]
    if old_version == new_version:
        return
    major = new_version.split(".")[0]
    fixes[KERNEL] = {"name": KERNEL, "ids": [], "fixes": 0, "links": [{
        "text": f"Linux {new_version}",
        "url": f"https://cdn.kernel.org/pub/linux/kernel/v{major}.x/ChangeLog-{new_version}"}]}


def read_commits(file):
    titles = Path(file).read_text(encoding="utf-8").splitlines()
    return [title.strip()[:200] for title in titles
            if title.strip() and not title.startswith("Merge ")][:MAX_COMMITS]


def main():
    old_tag, old_file, new_tag, new_file, commits_file = sys.argv[1:6]
    history = json.loads(Path(sys.argv[6]).read_text(encoding="utf-8")) if len(sys.argv) > 6 else []
    old = read_package_list(old_file)
    new = read_package_list(new_file)
    if not old or not new or not all(re.fullmatch(r"\d{12}", tag) for tag in (old_tag, new_tag)):
        sys.exit("release-changes: a package list is empty, or a tag is not a version")

    fixes, complete = security_fixes(old_file, new_file, new)
    add_kernel(fixes, old, new)
    entry = {
        "version": new_tag,
        "previous": old_tag,
        "security": [fixes[name] for name in sorted(fixes)],
        "security_complete": complete,
        "packages": package_changes(old, new),
        "commits": read_commits(commits_file),
    }
    earlier = [e for e in history if e["version"] < new_tag]
    json.dump([entry, *earlier][:MAX_ENTRIES], sys.stdout, ensure_ascii=False, separators=(",", ":"))
    print()


if __name__ == "__main__":
    main()
