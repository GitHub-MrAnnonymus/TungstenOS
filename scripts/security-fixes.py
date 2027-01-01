#!/usr/bin/env python3
"""Lists the published security fixes that a newer image has and an older one did not.

The Arch Security Tracker alone misses nearly all of them (it has had few entries since
2023), so this combines it with the data of Alpine and Debian, and with the advisories that
some projects publish on GitHub.

Usage: security-fixes.py OLD_PACKAGES NEW_PACKAGES
         Package lists with "name version" lines (pacman -Q).
       security-fixes.py --download
         Only fills SECURITY_DATA_DIR, for a later run without GH_TOKEN.

Output, tab-separated, sorted by package:
  fix          PACKAGE  OLD_VERSION  NEW_VERSION  ID,ID,...   (CVE, GHSA or AVG numbers)
  chrome       PACKAGE  OLD_VERSION  NEW_VERSION  RELEASE  NUMBER_OF_FIXES  LINK
               (one line for each stable Chrome release in between, for trivalent)
  unavailable  SOURCE                                         (a source that gave no data)

Limits: the other distributions' fixes are compared by upstream version, and only packages
they know under the same name, or under one in OTHER_NAMES, are covered. When Arch has a
release before them, its fixes can be missing at first. The kernel is left out: it fixes too
many issues. Chromium (trivalent) comes from Chrome's release announcements instead.

GH_TOKEN raises GitHub's limit on requests. SECURITY_DATA_DIR keeps the downloads in a
folder and uses the ones already there.
"""
import gzip
import json
import os
import re
import sys
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ARCH_URL = "https://security.archlinux.org/issues/all.json"
ALPINE_URL = "https://secdb.alpinelinux.org/edge/{}.json"
DEBIAN_URL = "https://security-tracker.debian.org/tracker/data/json"
GITHUB_URL = "https://api.github.com/repos/{}/security-advisories?per_page=100&sort=published&direction=desc"

CHROME_URL = ("https://chromereleases.googleblog.com/feeds/posts/default/-/Desktop%20Update"
              "?alt=json&max-results=100")

LEFT_OUT = {"linux-tungsten", "trivalent"}

# Arch's package name -> the names Alpine and Debian use for the same source.
OTHER_NAMES = {
    "freetype2": ["freetype"],
    "gdk-pixbuf2": ["gdk-pixbuf"],
    "glib2": ["glib", "glib2.0"],
    "gnupg": ["gnupg2"],
    "gst-plugins-bad-libs": ["gst-plugins-bad", "gst-plugins-bad1.0"],
    "gst-plugins-base-libs": ["gst-plugins-base", "gst-plugins-base1.0"],
    "gstreamer": ["gstreamer1.0"],
    "gtk3": ["gtk+3.0"],
    "device-mapper": ["lvm2"],
    "libcups": ["cups"],
    "libelf": ["elfutils"],
    "libjxl": ["jpeg-xl"],
    "libldap": ["openldap"],
    "libnghttp2": ["nghttp2"],
    "libnl": ["libnl3"],
    "libp11-kit": ["p11-kit"],
    "libpng": ["libpng1.6"],
    "libpulse": ["pulseaudio"],
    "libsasl": ["cyrus-sasl", "cyrus-sasl2"],
    "libtiff": ["tiff"],
    "libusb": ["libusb-1.0"],
    "libvips": ["vips"],
    "libxfont2": ["libxfont"],
    "networkmanager": ["network-manager"],
    "openjpeg2": ["openjpeg"],
    "openssl-3": ["openssl"],
    "pcsclite": ["pcsc-lite"],
    "python": ["python3", "python3.14"],
    "qt6-base": ["qt6-qtbase"],
    "qt6-svg": ["qt6-qtsvg"],
    "sqlite": ["sqlite3"],
    "wpa_supplicant": ["wpa"],
    "xorg-xwayland": ["xwayland"],
    "xz": ["xz-utils"],
}

# Packages whose projects publish advisories with the fixed versions on GitHub.
GITHUB_PROJECTS = {
    "borg": "borgbackup/borg",
    "bubblewrap": "containers/bubblewrap",
    "crun": "containers/crun",
    "dux-shell": "duxlabs-dev/dux-shell",
    "flatpak": "flatpak/flatpak",
    "git": "git/git",
    "harfbuzz": "harfbuzz/harfbuzz",
    "jq": "jqlang/jq",
    "libarchive": "libarchive/libarchive",
    "libcups": "OpenPrinting/cups",
    "libnghttp2": "nghttp2/nghttp2",
    "libpng": "pnggroup/libpng",
    "neovim": "neovim/neovim",
    "oh-my-posh": "JanDeDobbeleer/oh-my-posh",
    "openexr": "AcademySoftwareFoundation/openexr",
    "p11-kit": "p11-glue/p11-kit",
    "pam": "linux-pam/linux-pam",
    "podman": "podman-container-tools/podman",
    "systemd": "systemd/systemd",
    "tpm2-tss": "tpm2-software/tpm2-tss",
    "udisks2": "storaged-project/udisks",
    "xdg-dbus-proxy": "flatpak/xdg-dbus-proxy",
    "xdg-desktop-portal": "flatpak/xdg-desktop-portal",
}

VALID_ID = re.compile(r"(CVE-\d{4}-\d{4,}|GHSA(-[0-9a-z]{4}){3}|AVG-\d+)")
# A release number in the free text of a GitHub advisory; not a commit or a pre-release.
RELEASE_NUMBER = re.compile(r"(?<![\w.])v?(\d+(?:\.\d+)*)(?!\w|\.\d|-?(?:rc|alpha|beta))")


# --- Versions ---------------------------------------------------------------------------

def version_key(version):
    """A sortable form of a version: 1.2rc1 < 1.2 < 1.2.1."""
    parts = []
    for part in re.findall(r"\d+|[a-z]+", version.lower()):
        if part.isdigit():
            parts.append((2, int(part), ""))
        else:
            parts.append((0, 0, part))
    parts.append((1, 0, ""))   # the end: after a letter, before a further number
    return parts


def arch_key(version):
    """Like version_key, for a whole Arch version: epoch:version-pkgrel."""
    epoch, _, rest = version.rpartition(":")
    upstream, _, pkgrel = rest.rpartition("-")
    return int(epoch or 0), version_key(upstream), version_key(pkgrel)


def upstream_version(version):
    """The project's own version: without epoch, package release and packaging suffixes."""
    version = version.split(":", 1)[-1]
    if "-" in version:
        version = version.rpartition("-")[0]
    if "+really" in version:
        version = version.split("+really", 1)[1]
    return re.split(r"[+~]", version, maxsplit=1)[0]


def has_distro_patch(version):
    """True when a distribution fixed it in a later package of the same upstream version
    (Alpine 1.2-r3, Debian 1.2-4): then upstream's 1.2 itself is still vulnerable."""
    release = version.rpartition("-")[2] if "-" in version else ""
    return release not in ("", "r0", "0", "1")


class Package:
    def __init__(self, name, old, new):
        self.name = name
        self.old = old
        self.new = new
        self.ids = set()
        self.old_key = version_key(upstream_version(old))
        self.new_key = version_key(upstream_version(new))

    @property
    def upstream_changed(self):
        return self.old_key < self.new_key

    def add(self, *ids):
        self.ids.update(i for i in ids if i and VALID_ID.fullmatch(i))

    def gets_distro_fix(self, fixed):
        fixed_key = version_key(upstream_version(fixed))
        if has_distro_patch(fixed):
            return self.old_key <= fixed_key < self.new_key
        return self.old_key < fixed_key <= self.new_key

    def gets_release_fix(self, releases):
        """For a fix in several branches at once, such as 1.18.6 and 1.19.4."""
        for release in releases:
            branch = version_key(release)[:-2]
            same_branch = len(branch) > 0 and self.old_key[:len(branch)] == branch
            if same_branch and version_key(release) <= self.old_key:
                return False   # the old image's branch had the fix already
        return any(self.old_key < version_key(r) <= self.new_key for r in releases)


# --- Downloads --------------------------------------------------------------------------

def download(url, file_name):
    """Returns the parsed JSON of a URL, or of the local copy in SECURITY_DATA_DIR."""
    data_dir = os.environ.get("SECURITY_DATA_DIR")
    local_copy = Path(data_dir, file_name) if data_dir else None
    if local_copy and local_copy.exists():
        return json.loads(local_copy.read_bytes())

    request = urllib.request.Request(url, headers={
        "Accept-Encoding": "gzip",
        "User-Agent": "security-fixes",
    })
    token = os.environ.get("GH_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        # Not sent again when GitHub redirects a renamed project.
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                content = response.read()
                if response.headers.get("Content-Encoding") == "gzip":
                    content = gzip.decompress(content)
            break
        except OSError:
            if attempt == 2:
                raise
    if local_copy:
        local_copy.write_bytes(content)
    return json.loads(content)


def download_github(project):
    return download(GITHUB_URL.format(project), f"gh-{project.replace('/', '__')}.json")


def download_all():
    """Fills SECURITY_DATA_DIR. What fails here is tried again by the run that needs it."""
    jobs = [
        lambda: download(ARCH_URL, "arch.json"),
        lambda: download(ALPINE_URL.format("main"), "main.json"),
        lambda: download(ALPINE_URL.format("community"), "community.json"),
        lambda: download(DEBIAN_URL, "debian.json"),
        lambda: download(CHROME_URL, "chrome.json"),
    ]
    for project in GITHUB_PROJECTS.values():
        jobs.append(lambda project=project: download_github(project))
    for job in jobs:
        try:
            job()
        except Exception as error:
            print(f"security-fixes: download: {error!r}", file=sys.stderr)


# --- Sources: each adds the fixes it knows to the packages ------------------------------

def read_arch(packages):
    for advisory in download(ARCH_URL, "arch.json"):
        if not advisory["fixed"] or advisory["status"] == "Not affected":
            continue
        fixed = arch_key(advisory["fixed"])
        for name in advisory["packages"]:
            package = packages.get(name)
            if package and arch_key(package.old) < fixed <= arch_key(package.new):
                package.add(*(advisory["issues"] or [advisory["name"]]))


def read_alpine(packages):
    by_other_name = packages_by_other_name(packages)
    for repository in ("main", "community"):
        for entry in download(ALPINE_URL.format(repository), f"{repository}.json")["packages"]:
            for package in by_other_name.get(entry["pkg"]["name"], []):
                for fixed, ids in entry["pkg"]["secfixes"].items():
                    # "0" lists what never affected Alpine.
                    if fixed != "0" and package.gets_distro_fix(fixed):
                        for text in ids or []:
                            package.add(*text.split())


def read_debian(packages):
    data = download(DEBIAN_URL, "debian.json")
    for name, own_packages in packages_by_other_name(packages).items():
        for issue, details in data.get(name, {}).items():
            unstable = details["releases"].get("sid", {})
            fixed = unstable.get("fixed_version", "0")
            if unstable.get("status") != "resolved" or fixed == "0":
                continue
            for package in own_packages:
                if package.gets_distro_fix(fixed):
                    package.add(issue)


def read_github(packages):
    wanted = {name: project for name, project in GITHUB_PROJECTS.items()
              if name in packages and packages[name].upstream_changed}

    errors = []

    def fetch(project):
        try:
            return download_github(project)
        except OSError as error:
            errors.append(f"{project}: {error}")
            return []

    with ThreadPoolExecutor(8) as pool:
        for name, advisories in zip(wanted, pool.map(fetch, wanted.values())):
            for advisory in advisories:
                for vulnerability in advisory["vulnerabilities"] or []:
                    releases = RELEASE_NUMBER.findall(vulnerability["patched_versions"] or "")
                    if packages[name].gets_release_fix(releases):
                        packages[name].add(advisory["cve_id"] or advisory["ghsa_id"])
    if errors:
        raise OSError("; ".join(errors))   # after the projects that did answer


SOURCES = {
    "Arch": read_arch,
    "Alpine": read_alpine,
    "Debian": read_debian,
    "GitHub": read_github,
}


def read_chrome(old, new):
    """Prints the stable Chrome releases after the old Trivalent, up to the new one."""
    name = "trivalent"
    if old.get(name) == new.get(name) or name not in old or name not in new:
        return
    old_key = version_key(upstream_version(old[name]))
    new_key = version_key(upstream_version(new[name]))
    releases = []
    for post in download(CHROME_URL, "chrome.json")["feed"]["entry"]:
        # Not the beta, dev, early stable and extended stable announcements.
        if not post["title"]["$t"].startswith("Stable Channel Update for Desktop"):
            continue
        # Without the tags: the changelog links in them name the previous release too.
        text = re.sub(r"<[^>]+>", " ", post["content"]["$t"])
        versions = re.findall(r"\b\d{3,}\.0\.\d{4,}\.\d+\b", text)
        link = next(l["href"] for l in post["link"] if l["rel"] == "alternate")
        if not versions or not re.fullmatch(r"https?://chromereleases\.googleblog\.com/[\w./-]+", link):
            continue
        version = min(versions, key=version_key)   # other systems can have a later number
        if old_key < version_key(version) <= new_key:
            count = len(set(re.findall(r"CVE-\d{4}-\d{4,}", text)))
            releases.append((version, count, link.replace("http://", "https://")))
    for version, count, link in sorted(releases, key=lambda r: version_key(r[0])):
        print("chrome", name, old[name], new[name], version, count, link, sep="\t")


# --- Main -------------------------------------------------------------------------------

def read_package_list(file):
    with open(file, encoding="utf-8") as lines:
        return dict(line.split() for line in lines if line.strip())


def packages_by_other_name(packages):
    """Alpine's or Debian's name -> our packages, for those with a new upstream version."""
    result = {}
    for name, package in packages.items():
        if package.upstream_changed:
            for other_name in [name, *OTHER_NAMES.get(name, [])]:
                result.setdefault(other_name, []).append(package)
    return result


def main():
    if sys.argv[1:] == ["--download"]:
        download_all()
        return

    old = read_package_list(sys.argv[1])
    new = read_package_list(sys.argv[2])
    packages = {}
    for name in old.keys() & new.keys() - LEFT_OUT:
        if old[name] != new[name]:
            # The trackers have Arch's names, not those of the SELinux builds.
            packages[name.removesuffix("-selinux")] = Package(name, old[name], new[name])

    if not packages and old.get("trivalent") == new.get("trivalent"):
        return   # nothing changed: no need to ask the sources

    sources = {source: lambda read=read: read(packages) for source, read in SOURCES.items()}
    sources["Chrome"] = lambda: read_chrome(old, new)
    for source, read in sources.items():
        try:
            read()
        except Exception as error:   # one broken source must not hide the others
            print(f"security-fixes: {source}: {error!r}", file=sys.stderr)
            print("unavailable", source, sep="\t")

    for _, package in sorted(packages.items()):
        if package.ids:
            print("fix", package.name, package.old, package.new, ",".join(sorted(package.ids)), sep="\t")


if __name__ == "__main__":
    main()
