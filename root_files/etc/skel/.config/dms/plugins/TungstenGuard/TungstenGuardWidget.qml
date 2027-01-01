// Tungsten Guard: a shield in the bar for updates (TungstenOS, Flatpaks, firmware and the
// Secure Boot dbx), for programs the system refused to run, and for new desktop defaults
// (/etc/skel) an update brought, which it shows for approval.
// Reads what root services write to /run/tungsten-guard (tungsten-guard-check.timer,
// tungsten-guard-execwatch.service); it runs nothing privileged itself.
import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services
import qs.Widgets
import qs.Modules.Plugins
import qs.DCommon.Widgets

PluginComponent {
    id: root

    readonly property string dir: "/run/tungsten-guard"
    property string uid: ""
    property var status: null
    property var blocked: []          // newest first, at most 20
    property var usb: null            // /run/tungsten-guard/usb.json (usb-lock)
    // /usr has a block the error correction could not repair (/run/tungsten-guard/corruption.json,
    // usr-corrupt as root): {version, fallback, action, at}. At "at" the system restarts into
    // the fallback (action "reboot") or, without one, powers off (fail closed); the
    // notification counts down.
    property var corruption: null
    property int nowSecs: 0
    readonly property int corruptionLeft: corruption?.at ? Math.max(0, corruption.at - nowSecs) : -1
    readonly property bool corruptionReboot: corruption?.action === "reboot"
    property string corruptionNoteId: ""
    // Startup entries changed since accepted (/run/tungsten-guard/persist-<uid>.json, written
    // by persist-watch as root); accepting asks for the administrator (run0 tungsten-persist).
    property var persist: null
    property string persistOpen: ""
    readonly property var persistChanges: persist?.changes ?? []
    readonly property bool persistWarn: persistChanges.length > 0

    function homeRel(p) {
        const home = Quickshell.env("HOME") || "";
        return home && p.startsWith(home + "/") ? "~" + p.slice(home.length) : p;
    }

    function onPersist(text) {
        try {
            root.persist = JSON.parse(text);
        } catch (e) {
            return;
        }
        // Once per set of changes; security news, so also while the popout is open.
        const key = root.persistChanges.map(c => c.kind + ":" + c.path + ":" + c.diff).join("\n");
        if (root.persistChanges.length > 0 && key !== loadState("notifiedPersist", "")) {
            saveState("notifiedPersist", key);
            const n = root.persistChanges.length;
            notify(n === 1 ? "A startup entry changed" : n + " startup entries changed",
                   homeRel(root.persistChanges[0].path) + (n > 1 ? " and more" : "")
                   + ". Review them in Tungsten Guard; accept only what you changed yourself.", "critical");
        }
    }

    function persistAccept(path) {
        Quickshell.execDetached(["run0", "tungsten-persist", "accept", path]);
    }
    property bool usbAutolock: false  // ~/.config/tungsten/usb-autolock exists
    readonly property string autolockFile: Quickshell.env("HOME") + "/.config/tungsten/usb-autolock"

    function setUsbLocked(locked) {
        Quickshell.execDetached(["systemctl", locked ? "start" : "stop", "tungsten-usb-lock.service"]);
    }

    function setUsbAutolock(on) {
        Quickshell.execDetached(["sh", "-c", on ? 'mkdir -p "$(dirname "$1")" && : > "$1"' : 'rm -f "$1"', "sh", autolockFile]);
        usbAutolock = on;
    }

    // Desktop defaults an update changed (/usr/lib/tungsten/skel-sync, run as the user).
    // Wi-Fi and Bluetooth turn off when unused (tungsten-radio-timeout.service): seconds,
    // 0 = never; changed through run0 tungsten-radio-timeout (asks for the administrator).
    property int wifiTimeout: 600
    property int bluetoothTimeout: 60
    property string radioOpen: ""     // "wifi" or "bluetooth": its choices are shown
    readonly property var wifiChoices: [0, 120, 300, 600, 1800, 3600, 14400]
    readonly property var bluetoothChoices: [0, 30, 60, 300, 900, 3600]

    function onRadioConf(text) {
        let w = 600, b = 60;
        for (const line of text.split("\n")) {
            const m = line.match(/^(WIFI|BLUETOOTH)_TIMEOUT=([0-9]{1,6})$/);
            if (m && m[1] === "WIFI")
                w = parseInt(m[2]);
            else if (m)
                b = parseInt(m[2]);
        }
        wifiTimeout = w;
        bluetoothTimeout = b;
    }
    function timeoutText(s) {
        return s === 0 ? "Never" : s % 3600 === 0 ? (s / 3600) + " h" : s % 60 === 0 ? (s / 60) + " min" : s + " s";
    }
    function setRadioTimeout(radio, seconds) {
        if (radioSetProc.running)
            return;
        radioSetProc.command = ["run0", "tungsten-radio-timeout", "set", radio, String(seconds)];
        radioSetProc.running = true;
    }

    readonly property string skelSync: "/usr/lib/tungsten/skel-sync"
    property var skelChanges: []      // [{path, kind, added, removed}]
    property string skelOpen: ""      // the file whose diff is shown
    property string skelDiff: ""
    property bool skelDiffLoading: false

    function refreshSkel() {
        if (!skelStatusProc.running)
            skelStatusProc.running = true;
    }

    function skelAction(verb, path) {
        skelActionProc.command = [skelSync, verb, path];
        skelActionProc.running = true;
    }

    function toggleSkelDiff(path) {
        if (skelOpen === path) {
            skelOpen = "";
            return;
        }
        skelOpen = path;
        skelDiff = "";
        skelDiffLoading = true;
        skelDiffProc.command = [skelSync, "diff", path];
        skelDiffProc.running = true;
    }

    function skelKindText(kind) {
        return {
            "add": "New file",
            "update": "Updated default (you had not changed it)",
            "merge": "Updated default, merged with your changes",
            "replace": "Replaces your version (yours is backed up)",
            "differs": "Differs from the default (yours is backed up)"
        }[kind] ?? kind;
    }

    // A unified diff as rich text: additions and removals in the theme's colors.
    function diffHtml(text) {
        const esc = t => t.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/ /g, "&nbsp;");
        return text.split("\n").filter(l => l.length > 0).map(l => {
            const c = l.startsWith("+") ? Theme.success : l.startsWith("-") ? Theme.error
                    : l.startsWith("@@") ? Theme.primary : Theme.onSurfaceVariant;
            return "<span style='color:" + c + "'>" + esc(l) + "</span>";
        }).join("<br>");
    }

    readonly property string osAvailable: status?.os?.available ?? ""
    // "Check now": starts tungsten-guard-check.service (polkit and SELinux allow the session
    // exactly that); done when status.json arrives with a newer check time.
    property bool checking: false
    property string checkStartedFrom: ""

    function checkNow() {
        if (checking)
            return;
        checking = true;
        checkStartedFrom = status?.checked ?? "";
        Quickshell.execDetached(["systemctl", "start", "--no-block", "tungsten-guard-check.service"]);
        checkTimeout.restart();
    }

    // Installing a TungstenOS update (updatectl update), with sysupdated's job progress.
    property bool osInstalling: false
    property int osProgress: 0
    property int osPhase: 0           // 0 starting, 1 downloading (acquire), 2 installing (install)
    property string osInstalled: ""   // the version installed, active after a reboot
    // Installed and waiting for a reboot: from here, or by the update timer in the background.
    readonly property string osReady: osInstalled || (status?.os?.pending ?? "")
    // The update timer installing one right now: no second install from here.
    readonly property bool osBackground: !osInstalling && !osReady && (status?.os?.installing ?? false)
    property string osInstallError: ""

    function installOs() {
        if (osInstalling)
            return;
        osInstalling = true;
        osProgress = 0;
        osPhase = 0;
        osInstallError = "";
        osInstallProc.running = true;
    }
    // What the update changes, from the version that runs (guard-check: os.changes, from the
    // release's signed change history); without an update, what the running version changed.
    readonly property bool osPending: osAvailable !== "" || osReady !== ""
    readonly property var osChanges: (osPending ? status?.os?.changes?.update : status?.os?.changes?.running) ?? null
    property bool notesOpen: false
    property string notesFixOpen: ""       // the package whose fixes are listed
    property bool notesPackagesOpen: false

    function packagesText(n) {
        return n + (n === 1 ? " package" : " packages");
    }

    function notesSummary(c) {
        if (c.security.length > 0)
            return "Security fixes in " + packagesText(c.security.length);
        const n = c.updated.length + c.added.length + c.removed.length;
        return n > 0 ? packagesText(n) + " changed" : "";
    }

    // "3 CVEs", "21 fixes", or the changelog alone for the kernel, whose fixes are not counted.
    function fixCountText(fix) {
        if (fix.count === 0)
            return "Changelog";
        if (fix.links.length === 0 && fix.ids.every(id => id.startsWith("CVE-")))
            return fix.count + (fix.count === 1 ? " CVE" : " CVEs");
        return fix.count + (fix.count === 1 ? " fix" : " fixes");
    }

    function openLink(url) {
        if (url.startsWith("https://"))
            Qt.openUrlExternally(url);
    }
    readonly property int flatpakCount: status?.flatpaks ?? 0
    readonly property var flatpakNames: status?.flatpak_names ?? []
    // Past automatic updates, newest first (/run/tungsten-guard/flatpak-updates.json, written
    // by flatpak-update as root): the apps with their versions and the permissions each one
    // gained or lost. flatpak update accepts new permissions without asking.
    property var flatpakHistory: []
    // Permissions an app gained in an update: a warning each, until dismissed.
    readonly property var flatpakPermGains: {
        const out = [];
        for (const run of flatpakHistory)
            for (const a of (run.apps ?? []))
                if ((a.added ?? []).length > 0 && !a.approved)
                    out.push({key: "fpperm:" + run.time + ":" + a.id, name: a.name, added: a.added,
                              removed: a.removed ?? [], time: run.time});
        return out;
    }
    readonly property bool flatpakPermWarn: flatpakPermGains.some(g => !isDismissed(g.key))
    // Shown until dismissed; a dismissed one is gone for good.
    readonly property var flatpakPermShown: flatpakPermGains.filter(g => !isDismissed(g.key))
    // App updates held back because they add permissions (/run/tungsten-guard/flatpak-held.json,
    // written by flatpak-update as root). Allowing one asks for the administrator
    // (run0 tungsten-flatpak-hold allow), so code running as the user cannot allow it.
    property var flatpakHeld: []
    readonly property bool flatpakHeldWarn: flatpakHeld.length > 0

    function onFlatpakHeld(text) {
        let h;
        try {
            h = JSON.parse(text);
        } catch (e) {
            return;
        }
        root.flatpakHeld = Array.isArray(h?.apps) ? h.apps : [];
        // Once per held update (app and version); security news, so also while the popout is open.
        const key = root.flatpakHeld.map(a => a.id + "@" + a.to).join(",");
        if (key && key !== loadState("notifiedHeld", "")) {
            saveState("notifiedHeld", key);
            const a = root.flatpakHeld[0];
            const n = root.flatpakHeld.length;
            notify(n === 1 ? a.name + " wants new permissions" : n + " Flatpak updates want new permissions",
                   (n === 1 ? a.added.join("\n") + "\n" : root.namesText(root.flatpakHeld.map(x => x.name), 3) + ". ")
                   + "The update waits until you allow it in Tungsten Guard.", "critical");
        }
    }

    function flatpakAllow(id) {
        Quickshell.execDetached(["run0", "tungsten-flatpak-hold", "allow", id]);
    }

    function namesText(names, max) {
        if (names.length <= max)
            return names.join(", ");
        return names.slice(0, max).join(", ") + " and " + (names.length - max) + " more";
    }

    function agoText(time) {
        const s = Date.now() / 1000 - time;
        if (s < 3600)
            return Math.max(1, Math.round(s / 60)) + " min ago";
        if (s < 86400)
            return Math.round(s / 3600) + " h ago";
        return Math.round(s / 86400) + " d ago";
    }

    readonly property string flatpakLastText: {
        const run = flatpakHistory.find(r => (r.apps ?? []).length > 0);
        if (!run)
            return "";
        return "Last updated: " + namesText(run.apps.map(a => a.name), 3) + " · " + agoText(run.time);
    }

    function onFlatpakHistory(text) {
        let h;
        try {
            h = JSON.parse(text);
        } catch (e) {
            return;
        }
        root.flatpakHistory = Array.isArray(h) ? h : [];
        const seen = loadState("flatpakSeen", 0);
        const fresh = root.flatpakHistory.filter(r => r.time > seen);
        if (fresh.length === 0)
            return;
        saveState("flatpakSeen", fresh[0].time);
        if (seen === 0)
            return;           // first run: earlier updates are history, not news
        const apps = [];
        for (const r of fresh)
            for (const a of (r.apps ?? []))
                apps.push(a);
        if (apps.length > 0)
            notifyUpdate(apps.length === 1 ? apps[0].name + " updated" : apps.length + " Flatpak apps updated",
                         apps.map(a => a.name + (a.from && a.to && a.from !== a.to ? " " + a.from + " → " + a.to : "")).join("\n"));
        else if (fresh[0].failed && !root.flatpakUpdating)   // the Update button reports its own
            notifyUpdate("Flatpak update failed", "journalctl -u tungsten-flatpak-update", "critical");
        // Security news: also while the popout is open.
        for (const a of apps)
            if ((a.added ?? []).length > 0 && !a.approved)
                notify(a.name + " gained permissions", a.added.join("\n")
                       + "\nReview them in Tungsten Guard; Flatseal or flatpak override can take them back.", "critical");
    }
    // Updating Flatpaks now: starts the daily update (tungsten-flatpak-update.service; polkit
    // and SELinux allow the session exactly that). systemctl start waits for the oneshot.
    property bool flatpakUpdating: false
    property string flatpakUpdateError: ""

    function updateFlatpaks() {
        if (flatpakUpdating)
            return;
        flatpakUpdating = true;
        flatpakUpdateError = "";
        flatpakUpdateProc.running = true;
    }
    readonly property var firmware: status?.firmware ?? []
    // Warnings the user dismissed, by key; a key includes the state it was about, so a
    // different problem (a new dbx version, another Secure Boot state) warns again.
    property var dismissed: []
    // Events at or before this time are cleared from the history.
    property real clearedTime: 0
    readonly property var dbxEntry: firmware.find(f => f.dbx) ?? null
    readonly property string dbxKey: dbxEntry ? "dbx:" + dbxEntry.new : ""
    readonly property bool dbxUpdate: dbxEntry !== null && !isDismissed(dbxKey)
    readonly property int updateCount: (osAvailable || osReady ? 1 : 0) + (flatpakCount > 0 ? 1 : 0) + firmware.length
                                       + (skelChanges.length > 0 ? 1 : 0)
    readonly property var hw: status?.hardware ?? null
    readonly property bool secureBootOn: (hw?.secure_boot ?? "").startsWith("enabled")
    readonly property bool imageVerified: (hw?.verity ?? false) && (hw?.selinux ?? "") === "Enforcing"
    readonly property string sbKey: "secureboot:" + (hw?.secure_boot ?? "")
    readonly property string diskKey: "disk:weak"
    readonly property string verifyKey: "verify:" + (hw?.verity ?? "") + ":" + (hw?.ipe ?? "") + ":" + (hw?.selinux ?? "")
    readonly property bool sbWarn: hw !== null && !secureBootOn && !isDismissed(sbKey)
    readonly property bool diskWarn: hw !== null && hw.disk === "weak" && !isDismissed(diskKey)
    readonly property bool verifyWarn: hw !== null && !imageVerified && !isDismissed(verifyKey)
    // TungstenOS Secure Boot database updates held back (they would revoke something on the ESP).
    readonly property var sbdb: hw?.secureboot_updates ?? null
    readonly property var sbdbPending: sbdb?.pending ?? []
    readonly property string sbdbKey: "sbdb:" + sbdbPending.map(p => p.name).join(",")
    readonly property bool sbdbWarn: sbdbPending.length > 0 && !isDismissed(sbdbKey)
    // Problems that weaken the system itself (not just pending updates), unless dismissed.
    // Journal not sealed (tungsten-log-seal): a warning until set up or dismissed.
    readonly property string logKey: "logseal:off"
    readonly property bool logWarn: hw !== null && hw?.log_sealed === false && !isDismissed(logKey)
    // Rollback protection (guard-check: hardware.rollback): off until set up on the boot
    // screen; "foreign" when its TPM indexes are taken by something else.
    readonly property var rollback: hw?.rollback ?? null
    readonly property bool rollbackOn: rollback?.state === "ours"
    readonly property bool rollbackShown: rollback !== null && rollback.state !== "no-tpm" && rollback.epoch !== null
    readonly property string rollbackKey: "rollback:" + (rollback?.state ?? "")
    readonly property bool rollbackWarn: rollbackShown && !rollbackOn && !isDismissed(rollbackKey)
    readonly property bool hwProblem: sbWarn || diskWarn || verifyWarn || sbdbWarn || logWarn || persistWarn
                                      || rollbackWarn
    // TungstenOS versions boot counting marks bad (failed starts, or damaged /usr): no
    // fallback until an update replaces them (guard-check: os.set_aside).
    readonly property var osSetAside: status?.os?.set_aside ?? []
    readonly property bool osWarn: osSetAside.length > 0
                                      || flatpakPermWarn || flatpakHeldWarn
    readonly property var history: blocked.filter(e => e.time > clearedTime)
    // Blocked programs within the last day keep the shield on alert, until cleared.
    readonly property bool recentBlock: history.length > 0 && (Date.now() / 1000 - history[0].time) < 86400

    function isDismissed(key) {
        return dismissed.indexOf(key) >= 0;
    }

    function dismiss(key) {
        if (isDismissed(key))
            return;
        dismissed = dismissed.concat([key]);
        saveState("dismissed", dismissed);
    }

    function restore(key) {
        dismissed = dismissed.filter(k => k !== key);
        saveState("dismissed", dismissed);
    }

    function clearHistory() {
        if (blocked.length === 0)
            return;
        clearedTime = blocked[0].time;
        saveState("clearedTime", clearedTime);
    }

    onPluginServiceChanged: {
        if (pluginService) {
            dismissed = loadState("dismissed", []) || [];
            clearedTime = loadState("clearedTime", 0) || 0;
        }
    }

    function stateIcon() {
        if (corruption)
            return "report";
        if (dbxUpdate || recentBlock || hwProblem || osWarn)
            return "gpp_maybe";
        if (updateCount > 0)
            return "security_update_good";
        return "verified_user";
    }

    function stateColor() {
        if (corruption)
            return Theme.error;
        if (dbxUpdate || recentBlock || hwProblem || osWarn)
            return Theme.warning;
        if (updateCount > 0)
            return Theme.primary;
        return Theme.widgetTextColor;
    }

    function notify(summary, body, urgency) {
        Quickshell.execDetached(["notify-send", "--app-name=Tungsten Guard", "--icon=tungsten-guard", "--hint=string:desktop-entry:tungsten-guard",
                                 "--urgency=" + (urgency || "normal"), summary, body]);
    }

    // Results that the open popout shows anyway (updates found or installed, button failures):
    // no notification on top of it while it is open.
    property bool popoutVisible: false
    function notifyUpdate(summary, body, urgency) {
        if (!popoutVisible)
            notify(summary, body, urgency);
    }

    function loadState(key, fallback) {
        const v = pluginService ? pluginService.loadPluginState("tungstenGuard", key) : null;
        return v === null || v === undefined ? fallback : v;
    }

    function saveState(key, value) {
        if (pluginService)
            pluginService.savePluginState("tungstenGuard", key, value);
    }

    function onStatus(text) {
        let s;
        try {
            s = JSON.parse(text);
        } catch (e) {
            return;
        }
        root.status = s;
        if (root.checking && (s?.checked ?? "") !== root.checkStartedFrom)
            root.checking = false;
        root.refreshSkel();
        // Notify once per new TungstenOS version and once per dbx update.
        const os = s?.os?.available ?? "";
        if (os && os !== loadState("notifiedOs", "")) {
            saveState("notifiedOs", os);
            const fixed = s?.os?.changes?.update?.security?.length ?? 0;
            notifyUpdate("TungstenOS update available", fixed > 0
                         ? "Version " + os + " has security fixes in " + packagesText(fixed) + "."
                         : "Version " + os + " is ready to install.");
        }
        // Installed in the background by the update timer: once per version.
        const pending = s?.os?.pending ?? "";
        if (pending && pending !== loadState("notifiedPending", "")) {
            saveState("notifiedPending", pending);
            notifyUpdate("TungstenOS " + pending + " installed", "Restart to use it.");
        }
        const dbx = (s?.firmware ?? []).find(f => f.dbx);
        const dbxKey = dbx ? (dbx.new || "dbx") : "";
        if (dbxKey && dbxKey !== loadState("notifiedDbx", "")) {
            saveState("notifiedDbx", dbxKey);
            notify("Security update: Secure Boot revocation list",
                   "A new UEFI dbx revokes compromised boot software. Install it with: fwupdmgr update", "critical");
        }
    }

    function onEvents(text) {
        const lines = text.split("\n").filter(l => l.trim().length > 0);
        const events = [];
        for (const l of lines) {
            try {
                events.push(JSON.parse(l));
            } catch (e) {}
        }
        events.sort((a, b) => b.time - a.time);
        root.blocked = events.slice(0, 20);
        // Notify for events newer than the last one shown.
        const seen = loadState("seenTime", 0);
        const fresh = events.filter(e => e.time > seen);
        if (fresh.length === 0)
            return;
        saveState("seenTime", fresh[0].time);
        if (seen === 0)
            return;           // first run: old events are history, not news
        const e = fresh[0];
        const more = fresh.length > 1 ? " (and " + (fresh.length - 1) + " more)" : "";
        notify("Blocked: " + e.path.split("/").pop(),
               e.path + " may not run here" + more + ". Programs run only from the system image and Flatpak apps.");
    }

    FileView {
        path: root.dir + "/usb.json"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            try {
                root.usb = JSON.parse(text());
            } catch (e) {}
        }
    }

    FileView {
        path: root.autolockFile
        printErrors: false
        onLoaded: root.usbAutolock = true
        onLoadFailed: root.usbAutolock = false
    }

    FileView {
        id: radioConf
        path: "/etc/tungsten/radio-timeout.conf"
        printErrors: false
        onLoaded: root.onRadioConf(text())
        onLoadFailed: root.onRadioConf("")
    }

    Process {
        id: radioSetProc
        onExited: {
            root.radioOpen = "";
            radioConf.reload();
        }
    }

    Process {
        id: skelStatusProc
        command: [root.skelSync, "status"]
        running: true
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.skelChanges = JSON.parse(text);
                } catch (e) {
                    root.skelChanges = [];
                }
                // Tell once per set of changes.
                const key = root.skelChanges.map(c => c.path).join(",");
                if (key && key !== root.loadState("notifiedSkel", "")) {
                    root.saveState("notifiedSkel", key);
                    root.notifyUpdate("New desktop defaults", root.skelChanges.length
                                + (root.skelChanges.length === 1 ? " file" : " files")
                                + " changed by a TungstenOS update. Review them in Tungsten Guard.");
                }
            }
        }
    }

    Process {
        id: osInstallProc
        command: ["updatectl", "update"]
        stderr: StdioCollector {
            id: osInstallErr
        }
        onExited: exitCode => {
            root.osInstalling = false;
            if (exitCode === 0) {
                root.osInstalled = root.osAvailable;
                root.saveState("notifiedPending", root.osInstalled);   // notified just below
                root.notifyUpdate("TungstenOS " + root.osInstalled + " installed", "Restart to use it.");
            } else {
                const lines = (osInstallErr.text || "").trim().split("\n");
                root.osInstallError = lines[lines.length - 1] || ("updatectl exited with " + exitCode);
                root.notifyUpdate("TungstenOS update failed", root.osInstallError, "critical");
            }
        }
    }

    Process {
        id: flatpakUpdateProc
        command: ["systemctl", "start", "tungsten-flatpak-update.service"]
        stderr: StdioCollector {
            id: flatpakUpdateErr
        }
        onExited: exitCode => {
            root.flatpakUpdating = false;
            if (exitCode !== 0) {   // what changed comes from flatpak-updates.json
                const lines = (flatpakUpdateErr.text || "").trim().split("\n");
                root.flatpakUpdateError = lines[0] || ("systemctl exited with " + exitCode);
                root.notifyUpdate("Flatpak update failed", "journalctl -u tungsten-flatpak-update", "critical");
            }
            root.checkNow();   // the count from before the update is out of date
        }
    }

    // sysupdated's jobs: (id, type, progress in percent, object path).
    Process {
        id: osJobsProc
        command: ["busctl", "--system", "--json=short", "call", "org.freedesktop.sysupdate1",
                  "/org/freedesktop/sysupdate1", "org.freedesktop.sysupdate1.Manager", "ListJobs"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    // An update runs as two jobs, "acquire" (download) then "install", each
                    // 0-100 %. Never backwards: not to an earlier phase (another target's
                    // download) and not to a lower percentage within a phase.
                    const jobs = JSON.parse(text).data[0];
                    const job = jobs.find(j => j[1] === "install") ?? jobs.find(j => j[1] === "acquire");
                    if (!job)
                        return;
                    const phase = job[1] === "install" ? 2 : 1;
                    if (phase > root.osPhase) {
                        root.osPhase = phase;
                        root.osProgress = job[2];
                    } else if (phase === root.osPhase) {
                        root.osProgress = Math.max(root.osProgress, job[2]);
                    }
                } catch (e) {}
            }
        }
    }

    // A check that never reports back (no network, a hang) does not keep the button disabled.
    Timer {
        id: checkTimeout
        interval: 180000
        onTriggered: root.checking = false
    }

    Timer {
        interval: 1000
        repeat: true
        running: root.osInstalling
        onTriggered: if (!osJobsProc.running) osJobsProc.running = true
    }

    Process {
        id: skelDiffProc
        stdout: StdioCollector {
            onStreamFinished: {
                root.skelDiff = text;
                root.skelDiffLoading = false;
            }
        }
    }

    Process {
        id: skelActionProc
        onExited: {
            root.skelOpen = "";
            root.refreshSkel();
        }
    }

    Process {
        command: ["id", "-u"]
        running: true
        stdout: StdioCollector {
            onStreamFinished: root.uid = text.trim()
        }
    }

    // The notification shows two lines: the countdown and what to do. The tile has the rest.
    function corruptionShort() {
        if (!corruption)
            return "";
        return (corruptionReboot ? "Restarting into the previous version (" + corruption.fallback + ") in "
                                 : "Shutting down in ") + corruptionLeft + " s. Save your work.";
    }

    function corruptionText() {
        if (!corruption)
            return "";
        if (!corruptionReboot)
            return "Shutting down in " + corruptionLeft + " s. Save your work. TungstenOS " + corruption.version
                 + " has damaged system files it could not repair, and no other version is installed to "
                 + "restart into. Reinstall TungstenOS.";
        return "Restarting into the previous version (" + corruption.fallback + ") in " + corruptionLeft
             + " s. Save your work. TungstenOS " + corruption.version + " has damaged system files it could not repair. "
             + "The previous version may ask for the recovery key.";
    }

    // One critical notification, updated in place every second (notify-send --replace-id).
    function notifyCorruption() {
        const args = ["notify-send", "--app-name=Tungsten Guard", "--icon=tungsten-guard",
                      "--hint=string:desktop-entry:tungsten-guard", "--urgency=critical"];
        if (corruptionNoteId) {
            Quickshell.execDetached(args.concat(["--replace-id=" + corruptionNoteId, "/usr is corrupted", corruptionShort()]));
        } else if (!corruptNotifyProc.running) {
            corruptNotifyProc.command = args.concat(["--print-id", "/usr is corrupted", corruptionShort()]);
            corruptNotifyProc.running = true;
        }
    }

    FileView {
        path: root.dir + "/corruption.json"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            try {
                root.corruption = JSON.parse(text());
                root.nowSecs = Math.floor(Date.now() / 1000);
                root.notifyCorruption();
            } catch (e) {}
        }
    }

    Process {
        id: corruptNotifyProc
        stdout: StdioCollector {
            onStreamFinished: root.corruptionNoteId = text.trim()
        }
    }

    Timer {
        interval: 1000
        repeat: true
        running: root.corruptionLeft > 0
        onTriggered: {
            root.nowSecs = Math.floor(Date.now() / 1000);
            root.notifyCorruption();
        }
    }

    FileView {
        path: root.dir + "/status.json"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: root.onStatus(text())
    }

    FileView {
        path: root.uid ? root.dir + "/persist-" + root.uid + ".json" : ""
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: root.onPersist(text())
    }

    FileView {
        path: root.dir + "/flatpak-updates.json"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: root.onFlatpakHistory(text())
    }

    FileView {
        path: root.dir + "/flatpak-held.json"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: root.onFlatpakHeld(text())
    }

    FileView {
        path: root.uid ? root.dir + "/exec-" + root.uid + ".jsonl" : ""
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: root.onEvents(text())
    }

    horizontalBarPill: Component {
        Row {
            spacing: Theme.spacingXS
            anchors.verticalCenter: parent.verticalCenter

            DIcon {
                name: root.stateIcon()
                size: Theme.barIconSize(root.barThickness, undefined, root.barConfig?.maximizeWidgetIcons, root.barConfig?.iconScale)
                color: root.stateColor()
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                visible: root.updateCount > 0
                text: root.updateCount
                font.pixelSize: Theme.barTextSize(root.barThickness, root.barConfig?.fontScale, root.barConfig?.maximizeWidgetText)
                color: Theme.widgetTextColor
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    verticalBarPill: Component {
        Column {
            anchors.horizontalCenter: parent.horizontalCenter

            DIcon {
                name: root.stateIcon()
                size: Theme.barIconSize(root.barThickness, undefined, root.barConfig?.maximizeWidgetIcons, root.barConfig?.iconScale)
                color: root.stateColor()
                anchors.horizontalCenter: parent.horizontalCenter
            }
        }
    }

    popoutWidth: 440

    readonly property string headline: {
        if (corruption)
            return "System files damaged";
        if (!status)
            return "Waiting for the first check";
        if (hwProblem || dbxUpdate || recentBlock || osWarn)
            return "Needs attention";
        if (updateCount > 0)
            return updateCount === 1 ? "1 update" : updateCount + " updates";
        return "Protected";
    }

    popoutContent: Component {
        PopoutComponent {
            id: popout
            headerText: ""
            property int tab: 0
            Component.onCompleted: root.popoutVisible = visible
            onVisibleChanged: root.popoutVisible = visible
            Component.onDestruction: root.popoutVisible = false

            // One item of a grouped list: tonal card, large radii only at the group's ends.
            component Tile: DCard {
                id: tile
                property string icon
                property string title
                property string detail
                property color tint: Theme.onSurface
                property bool first: false
                property bool last: false
                // A warning the user can dismiss (warnKey) or restore once dismissed.
                property string warnKey: ""
                property bool warning: false
                readonly property bool dismissedWarning: warnKey !== "" && root.isDismissed(warnKey)
                default property alias actions: actionSlot.data
                readonly property real startR: first ? Theme.cornerRadiusL : Theme.groupedListInnerRadius
                readonly property real endR: last ? Theme.cornerRadiusL : Theme.groupedListInnerRadius

                // A tile whose text changes from state to state (the update tile) keeps one
                // size: a one-line title and exactly detailMinLines of detail, so the popup
                // does not jump.
                property int detailMinLines: 0
                property bool singleLineTitle: false

                width: parent ? parent.width : 0
                height: Math.max(tileRow.implicitHeight, Theme.iconSize) + pad * 2
                restRadius: Theme.groupedListInnerRadius
                topLeftRadius: startR
                topRightRadius: startR
                bottomLeftRadius: endR
                bottomRightRadius: endR

                Row {
                    id: tileRow
                    width: parent.width
                    spacing: Theme.spacingM

                    DIcon {
                        name: tile.icon
                        size: Theme.iconSize
                        color: tile.dismissedWarning ? Theme.onSurfaceVariant : tile.tint
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    Column {
                        width: parent.width - Theme.iconSize - Theme.spacingM
                               - (actionSlot.width > 0 ? actionSlot.width + Theme.spacingM : 0)
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        StyledText {
                            width: parent.width
                            text: tile.title
                            color: Theme.onSurface
                            font.pixelSize: Theme.fontSizeMedium
                            wrapMode: Text.WordWrap
                            maximumLineCount: tile.singleLineTitle ? 1 : 1000
                            elide: tile.singleLineTitle ? Text.ElideRight : Text.ElideNone
                        }

                        StyledText {
                            id: detailText
                            width: parent.width
                            visible: text !== "" || tile.detailMinLines > 0
                            text: tile.detail + (tile.dismissedWarning ? (tile.detail ? " · " : "") + "warning dismissed" : "")
                            color: Theme.onSurfaceVariant
                            font.pixelSize: Theme.fontSizeSmall
                            wrapMode: Text.WordWrap
                            maximumLineCount: tile.detailMinLines > 0 ? tile.detailMinLines : 1000
                            elide: tile.detailMinLines > 0 ? Text.ElideRight : Text.ElideNone
                            height: Math.max(implicitHeight, Math.ceil(detailMetrics.lineSpacing * tile.detailMinLines))

                            FontMetrics {
                                id: detailMetrics
                                font: detailText.font
                            }
                        }
                    }

                    Row {
                        id: actionSlot
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Theme.spacingXS

                        DIconButton {
                            visible: tile.warnKey !== "" && (tile.warning || tile.dismissedWarning)
                            iconName: tile.dismissedWarning ? "undo" : "close"
                            tooltipText: tile.dismissedWarning ? "Warn about this again" : "Dismiss this warning"
                            onClicked: tile.dismissedWarning ? root.restore(tile.warnKey) : root.dismiss(tile.warnKey)
                        }
                    }
                }
            }

            // A row in the release notes that opens what belongs to it.
            component NotesRow: Item {
                id: notesRow
                property string label
                property string value
                property bool open: false
                signal toggled

                width: parent ? parent.width : 0
                height: Math.max(notesLabel.implicitHeight, Theme.iconSize) + Theme.spacingS
                activeFocusOnTab: true
                Accessible.role: Accessible.Button
                Accessible.name: label + " " + value
                Accessible.onPressAction: toggled()
                Keys.onReturnPressed: toggled()
                Keys.onSpacePressed: toggled()

                StyledText {
                    id: notesLabel
                    anchors.left: parent.left
                    anchors.right: notesValue.left
                    anchors.rightMargin: Theme.spacingS
                    anchors.verticalCenter: parent.verticalCenter
                    text: notesRow.label
                    textFormat: Text.PlainText
                    color: notesRow.activeFocus ? Theme.primary : Theme.onSurface
                    font.pixelSize: Theme.fontSizeMedium
                    elide: Text.ElideRight
                }

                StyledText {
                    id: notesValue
                    anchors.right: notesArrow.left
                    anchors.rightMargin: Theme.spacingXS
                    anchors.verticalCenter: parent.verticalCenter
                    text: notesRow.value
                    color: Theme.onSurfaceVariant
                    font.pixelSize: Theme.fontSizeSmall
                }

                DIcon {
                    id: notesArrow
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    name: notesRow.open ? "expand_less" : "expand_more"
                    size: Theme.iconSize * 0.75
                    color: Theme.onSurfaceVariant
                }

                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: notesRow.toggled()
                }
            }

            component NotesHeading: StyledText {
                width: parent ? parent.width : 0
                color: Theme.primary
                font.pixelSize: Theme.fontSizeSmall
                font.weight: Font.Medium
            }

            component NotesText: StyledText {
                width: parent ? parent.width : 0
                textFormat: Text.PlainText
                color: Theme.onSurface
                font.pixelSize: Theme.fontSizeSmall
                wrapMode: Text.Wrap
            }

            component NotesLink: DButton {
                property string url
                variant: "text"
                iconName: "open_in_new"
                onClicked: root.openLink(url)
            }

            Column {
                width: parent.width
                spacing: Theme.spacingM

                // --- Hero: overall state ---
                DCard {
                    id: heroCard
                    width: parent.width
                    height: heroRow.implicitHeight + pad * 2
                    restRadius: Theme.cornerRadiusL

                    Row {
                        id: heroRow
                        width: parent.width
                        spacing: Theme.spacingL

                        DIcon {
                            name: root.stateIcon()
                            size: Theme.iconSize * 2.2
                            color: (root.hwProblem || root.dbxUpdate || root.recentBlock || root.osWarn) ? Theme.warning : Theme.primary
                            anchors.verticalCenter: parent.verticalCenter
                        }

                        Column {
                            anchors.verticalCenter: parent.verticalCenter
                            width: parent.width - Theme.iconSize * 2.2 - Theme.spacingL * 2 - refreshButton.width

                            StyledText {
                                width: parent.width
                                text: root.headline
                                color: Theme.onSurface
                                font.pixelSize: Theme.fontSizeXLarge
                                font.weight: Font.Medium
                                elide: Text.ElideRight   // one line: the popout keeps its height
                            }

                            StyledText {
                                width: parent.width
                                text: root.checking ? "Tungsten Guard · checking…"
                                    : root.status ? "Tungsten Guard · checked "
                                      + new Date(root.status.checked).toLocaleTimeString(Qt.locale(), Locale.ShortFormat)
                                    : "Tungsten Guard"
                                color: Theme.onSurfaceVariant
                                font.pixelSize: Theme.fontSizeSmall
                            }
                        }

                        // Checks TungstenOS, Flatpak and firmware updates now (otherwise hourly).
                        DIconButton {
                            id: refreshButton
                            anchors.verticalCenter: parent.verticalCenter
                            enabled: !root.checking
                            iconName: root.checking ? "hourglass_top" : "refresh"
                            tooltipText: root.checking ? "Checking for updates…" : "Check for updates now"
                            onClicked: root.checkNow()
                        }
                    }
                }

                DTabBar {
                    id: tabBar
                    width: parent.width
                    currentIndex: popout.tab
                    model: [
                        { text: "Updates" + (root.updateCount > 0 ? " · " + root.updateCount : ""), icon: "system_update" },
                        { text: "Security", icon: root.hwProblem ? "gpp_maybe" : "shield" },
                        { text: "Activity" + (root.history.length > 0 ? " · " + root.history.length : ""), icon: "history" }
                    ]
                    onTabClicked: index => popout.tab = index
                }

                // The pages lie on top of each other and cross-fade, in an area of one fixed
                // height; a longer page scrolls. The popout takes its height from this content
                // and the shell animates every change of it with a spring while the content
                // jumps, which flickers. So nothing here may depend on what a page shows: only
                // on the theme, and on the room the screen has (the shell's own update popout
                // has a fixed height too).
                Item {
                    id: pages
                    width: parent.width
                    readonly property real room: (popout.parentPopout?.maxBodyHeight ?? 0) - PopoutMetrics.contentPadding * 2
                                                 - heroCard.height - tabBar.height - Theme.spacingM * 2
                    height: Math.floor(room > 0 ? Math.min(Theme.iconSize * 18, room) : Theme.iconSize * 18)

                    component Page: Flickable {
                        id: page
                        required property int index
                        anchors.fill: parent
                        contentWidth: width
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        opacity: popout.tab === index ? 1 : 0
                        visible: opacity > 0
                        Behavior on opacity { NumberAnimation { duration: 120 } }
                        // The shell's own scrollbar (as in DFlickable): a thin pill, shown while
                        // scrolling or hovered.
                        ScrollBar.vertical: DScrollbar {
                            z: 2
                            targetFlickable: page
                        }
                    }

                // --- Updates ---
                Page {
                    index: 0
                    contentHeight: updatesPage.implicitHeight
                Column {
                    id: updatesPage
                    width: parent.width
                    spacing: 2

                    Tile {
                        visible: root.corruption !== null
                        first: true
                        icon: "report"
                        tint: Theme.error
                        title: "/usr is corrupted"
                        detail: root.corruptionText()

                        DButton {
                            text: root.corruptionReboot ? "Restart now" : "Shut down now"
                            iconName: root.corruptionReboot ? "restart_alt" : "power_settings_new"
                            onClicked: Quickshell.execDetached(["systemctl", root.corruptionReboot ? "reboot" : "poweroff"])
                        }
                    }

                    Tile {
                        first: root.corruption === null
                        detailMinLines: 1
                        singleLineTitle: true
                        icon: root.osReady ? "restart_alt" : root.osAvailable || root.osBackground ? "system_update" : "check_circle"
                        tint: root.osReady || root.osAvailable || root.osBackground ? Theme.primary : Theme.onSurfaceVariant
                        title: root.osReady ? "TungstenOS " + root.osReady + " installed"
                             : root.osAvailable ? "TungstenOS " + root.osAvailable
                             : root.osBackground ? "TungstenOS update" : "TungstenOS is up to date"
                        detail: root.osBackground ? "Installing in the background · active after a reboot"
                              : root.osInstalling ? (root.osPhase === 2 ? "Installing " + root.osProgress + " %"
                                                   : root.osPhase === 1 ? "Downloading " + root.osProgress + " %"
                                                   : "Preparing") + " · active after a reboot"
                              : root.osReady ? "Restart to use it · running " + (root.status?.os?.current || "unknown")
                              : root.osInstallError ? "Update failed: " + root.osInstallError
                              : "Installed: " + (root.status?.os?.current || "unknown")
                                + (root.osAvailable ? " · active after a reboot" : "")

                        // One button for every state, as wide as its widest label, and only
                        // hidden (not removed) when there is nothing to do: the tile keeps its
                        // size from "update found" through installing to "restart".
                        DButton {
                            readonly property bool active: root.osReady !== "" || root.osAvailable !== "" || root.osBackground
                            width: Math.max(implicitWidth, osButtonWidest.implicitWidth)
                            opacity: active ? 1 : 0
                            enabled: active && !root.osInstalling && !root.osBackground
                            text: root.osReady ? "Restart" : root.osInstalling || root.osBackground ? "Updating"
                                : root.osInstallError ? "Retry" : "Install"
                            iconName: root.osReady ? "restart_alt" : root.osInstalling || root.osBackground ? "downloading" : "download"
                            onClicked: root.osReady ? Quickshell.execDetached(["systemctl", "reboot"]) : root.installOs()
                        }

                        DButton {
                            id: osButtonWidest   // measures only; a Row skips invisible items
                            visible: false
                            text: "Updating"
                            iconName: "downloading"
                        }
                    }

                    // What the update changes, or, without one, what the running version did.
                    DCard {
                        id: notesStrip
                        visible: root.osChanges !== null && root.corruption === null
                        width: parent.width
                        height: Theme.iconSize + pad * 2
                        restRadius: Theme.groupedListInnerRadius
                        clickable: true
                        Accessible.name: notesTitle.text + " " + notesCount.text
                        onClicked: root.notesOpen = !root.notesOpen

                        DIcon {
                            id: notesIcon
                            anchors.left: parent.left
                            anchors.verticalCenter: parent.verticalCenter
                            name: (root.osChanges?.security.length ?? 0) > 0 ? "verified_user" : "description"
                            size: Theme.iconSize
                            color: (root.osChanges?.security.length ?? 0) > 0 ? Theme.primary : Theme.onSurfaceVariant
                        }

                        StyledText {
                            id: notesTitle
                            anchors.left: notesIcon.right
                            anchors.leftMargin: Theme.spacingM
                            anchors.right: notesCount.left
                            anchors.rightMargin: Theme.spacingS
                            anchors.verticalCenter: parent.verticalCenter
                            text: root.osPending ? "What's new" : "What changed in this version"
                            color: Theme.onSurface
                            font.pixelSize: Theme.fontSizeMedium
                            elide: Text.ElideRight
                        }

                        StyledText {
                            id: notesCount
                            anchors.right: notesExpand.left
                            anchors.rightMargin: Theme.spacingXS
                            anchors.verticalCenter: parent.verticalCenter
                            text: root.osPending && root.osChanges ? root.notesSummary(root.osChanges) : ""
                            color: (root.osChanges?.security.length ?? 0) > 0 ? Theme.primary : Theme.onSurfaceVariant
                            font.pixelSize: Theme.fontSizeSmall
                        }

                        DIcon {
                            id: notesExpand
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            name: root.notesOpen ? "expand_less" : "expand_more"
                            size: Theme.iconSize
                            color: Theme.onSurfaceVariant
                        }
                    }

                    Tile {
                        visible: root.osPending && root.osChanges === null && root.corruption === null
                        icon: "description"
                        tint: Theme.onSurfaceVariant
                        title: "Release notes not available"
                        detail: "Installing the update works all the same"
                    }

                    DCard {
                        id: notesCard
                        readonly property var c: root.osChanges
                        visible: notesStrip.visible && root.notesOpen
                        width: parent.width
                        height: notesColumn.implicitHeight + pad * 2
                        restRadius: Theme.groupedListInnerRadius

                        Column {
                            id: notesColumn
                            width: parent.width
                            spacing: Theme.spacingM

                            NotesText {
                                color: Theme.onSurfaceVariant
                                text: !notesCard.c ? ""
                                    : "Since " + notesCard.c.from + (root.osPending ? ", the version you run" : ", the version you ran before")
                                      + (notesCard.c.complete ? "" : ". The oldest of these changes are no longer listed")
                            }

                            Column {
                                width: parent.width
                                spacing: Theme.spacingXS

                                NotesHeading {
                                    text: "Security fixes"
                                }

                                NotesText {
                                    visible: text !== ""
                                    text: !notesCard.c ? ""
                                        : !notesCard.c.security_complete ? "Possibly incomplete: some security data could not be read for this release."
                                        : notesCard.c.security.length === 0 ? "None known for the updated packages." : ""
                                }

                                Repeater {
                                    model: notesCard.c?.security ?? []
                                    delegate: Column {
                                        id: fixItem
                                        required property var modelData
                                        readonly property bool open: root.notesFixOpen === modelData.name
                                        width: parent.width

                                        NotesRow {
                                            label: fixItem.modelData.name
                                            value: root.fixCountText(fixItem.modelData)
                                            open: fixItem.open
                                            onToggled: root.notesFixOpen = fixItem.open ? "" : fixItem.modelData.name
                                        }

                                        NotesText {
                                            color: Theme.onSurfaceVariant
                                            font.family: Theme.monoFontFamily
                                            text: (fixItem.modelData.old ?? "new") + " → " + (fixItem.modelData.new ?? "removed")
                                        }

                                        NotesText {
                                            visible: fixItem.open && fixItem.modelData.ids.length > 0
                                            topPadding: Theme.spacingXS
                                            text: fixItem.modelData.ids.join(", ")
                                        }

                                        Flow {
                                            visible: fixItem.open && fixItem.modelData.links.length > 0
                                            width: parent.width

                                            Repeater {
                                                model: fixItem.open ? fixItem.modelData.links : []
                                                delegate: NotesLink {
                                                    required property var modelData
                                                    text: modelData.text
                                                    url: modelData.url
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            Column {
                                visible: (notesCard.c?.commits.length ?? 0) > 0
                                width: parent.width
                                spacing: Theme.spacingXS

                                NotesHeading {
                                    text: "TungstenOS"
                                }

                                Repeater {
                                    model: notesCard.c?.commits ?? []
                                    delegate: NotesText {
                                        required property string modelData
                                        text: "• " + modelData
                                    }
                                }
                            }

                            Column {
                                id: packagesColumn
                                readonly property var all: !notesCard.c ? []
                                    : notesCard.c.updated.concat(notesCard.c.added, notesCard.c.removed)
                                width: parent.width

                                NotesHeading {
                                    text: "Packages"
                                }

                                NotesText {
                                    visible: packagesColumn.all.length === 0
                                    topPadding: Theme.spacingXS
                                    text: "No package changes."
                                }

                                NotesRow {
                                    visible: packagesColumn.all.length > 0
                                    label: !notesCard.c ? "" : [[notesCard.c.updated.length, "updated"], [notesCard.c.added.length, "added"],
                                            [notesCard.c.removed.length, "removed"]].filter(x => x[0] > 0).map(x => x.join(" ")).join(", ")
                                    open: root.notesPackagesOpen
                                    onToggled: root.notesPackagesOpen = !root.notesPackagesOpen
                                }

                                Repeater {
                                    model: root.notesOpen && root.notesPackagesOpen ? packagesColumn.all : []
                                    delegate: Column {
                                        id: packageItem
                                        required property var modelData
                                        width: parent.width
                                        bottomPadding: Theme.spacingXS

                                        NotesText {
                                            text: packageItem.modelData.name
                                        }

                                        NotesText {
                                            color: Theme.onSurfaceVariant
                                            font.family: Theme.monoFontFamily
                                            text: !packageItem.modelData.old ? "added " + packageItem.modelData.new
                                                : !packageItem.modelData.new ? "removed " + packageItem.modelData.old
                                                : packageItem.modelData.old + " → " + packageItem.modelData.new
                                        }
                                    }
                                }
                            }

                            NotesLink {
                                text: "Full notes on GitHub"
                                url: notesCard.c?.url ?? ""
                            }
                        }
                    }

                    Tile {
                        visible: root.osSetAside.length > 0 && root.corruption === null
                        icon: "report"
                        tint: Theme.warning
                        title: "TungstenOS " + root.osSetAside.join(", ") + " set aside"
                        detail: "It failed to start or its system files are damaged, so this computer starts the other version and has no fallback. The next update replaces it."
                    }

                    // tungsten-channel: which builds this machine updates to.
                    Tile {
                        readonly property bool experimental: root.status?.os?.channel === "experimental"
                        icon: experimental ? "science" : "verified"
                        tint: experimental ? Theme.warning : Theme.onSurfaceVariant
                        title: "Release channel: " + (experimental ? "experimental" : "stable")
                        detail: experimental ? "Every new build, before it is promoted to stable"
                                             : "Builds promoted after testing"
                    }

                    Tile {
                        id: flatpakTile
                        readonly property bool pending: root.flatpakCount > 0 || root.flatpakUpdating
                        icon: pending ? "apps" : "check_circle"
                        tint: pending ? Theme.primary : Theme.onSurfaceVariant
                        singleLineTitle: true
                        title: root.flatpakCount > 0 ? root.flatpakCount + " Flatpak updates" : "Flatpak apps are up to date"
                        detail: root.flatpakUpdating ? "Updating apps and runtimes…"
                              : root.flatpakUpdateError ? "Update failed: " + root.flatpakUpdateError
                              : root.flatpakCount > 0 ? root.namesText(root.flatpakNames, 3) + " · installed automatically once a day"
                                    + (root.flatpakHeld.length > 0 ? ", except those waiting for you below" : "")
                              : root.flatpakLastText

                        DButton {
                            visible: flatpakTile.pending
                            enabled: !root.flatpakUpdating
                            text: root.flatpakUpdating ? "Updating" : root.flatpakUpdateError ? "Retry" : "Update"
                            iconName: root.flatpakUpdating ? "downloading" : "download"
                            onClicked: root.updateFlatpaks()
                        }
                    }

                    // Updates that add permissions: held back until allowed.
                    Repeater {
                        model: root.flatpakHeld
                        delegate: Tile {
                            required property var modelData
                            icon: "front_hand"
                            tint: Theme.warning
                            title: modelData.name + " " + modelData.to + " wants new permissions"
                            detail: (modelData.added ?? []).join(", ")
                                    + ((modelData.removed ?? []).length > 0 ? " · drops: " + modelData.removed.join(", ") : "")
                                    + " · not installed until you allow it"

                            DButton {
                                text: "Allow"
                                iconName: "done"
                                onClicked: root.flatpakAllow(modelData.id)
                            }
                        }
                    }

                    // Permissions apps gained in an automatic update.
                    Repeater {
                        model: root.flatpakPermShown
                        delegate: Tile {
                            required property var modelData
                            warnKey: modelData.key
                            warning: true
                            icon: "shield"
                            tint: Theme.warning
                            title: modelData.name + " gained permissions"
                            detail: modelData.added.join(", ")
                                    + (modelData.removed.length > 0 ? " · lost: " + modelData.removed.join(", ") : "")
                                    + " · " + root.agoText(modelData.time)
                        }
                    }

                    Tile {
                        last: root.firmware.length === 0
                        visible: root.firmware.length === 0
                        icon: "check_circle"
                        tint: Theme.onSurfaceVariant
                        title: "Firmware is up to date"
                    }

                    Repeater {
                        model: root.firmware
                        delegate: Tile {
                            required property var modelData
                            required property int index
                            last: index === root.firmware.length - 1
                            warnKey: modelData.dbx ? root.dbxKey : ""
                            warning: modelData.dbx === true
                            icon: modelData.dbx ? "gpp_maybe" : "memory"
                            tint: modelData.dbx ? Theme.warning : Theme.primary
                            title: modelData.dbx ? "Secure Boot revocations (dbx)" : modelData.name
                            detail: modelData.version + " → " + modelData.new + " · fwupdmgr update"
                        }
                    }

                    // Desktop defaults an update changed: each one shown before it is applied.
                    Item {
                        width: parent.width
                        height: Theme.spacingM
                        visible: root.skelChanges.length > 0
                    }

                    Tile {
                        first: true
                        visible: root.skelChanges.length > 0
                        icon: "tune"
                        tint: Theme.primary
                        title: "New desktop defaults"
                        detail: root.skelChanges.length + (root.skelChanges.length === 1 ? " file" : " files")
                                + " changed by a TungstenOS update · your edits are kept where they do not overlap"

                        DButton {
                            text: "Apply all"
                            iconName: "done_all"
                            onClicked: root.skelAction("apply", "--all")
                        }
                    }

                    Repeater {
                        model: root.skelChanges
                        delegate: Column {
                            id: skelItem
                            required property var modelData
                            required property int index
                            readonly property bool open: root.skelOpen === modelData.path
                            readonly property bool lastItem: index === root.skelChanges.length - 1
                            width: parent.width
                            spacing: 2

                            Tile {
                                last: skelItem.lastItem && !skelItem.open
                                icon: skelItem.modelData.kind === "add" ? "note_add" : "description"
                                tint: skelItem.modelData.kind === "replace" || skelItem.modelData.kind === "differs"
                                      ? Theme.warning : Theme.onSurfaceVariant
                                title: "~/" + skelItem.modelData.path
                                detail: root.skelKindText(skelItem.modelData.kind)
                                        + " · +" + skelItem.modelData.added + " −" + skelItem.modelData.removed

                                DIconButton {
                                    iconName: skelItem.open ? "visibility_off" : "visibility"
                                    tooltipText: skelItem.open ? "Hide the changes" : "Show the changes"
                                    onClicked: root.toggleSkelDiff(skelItem.modelData.path)
                                }
                                DIconButton {
                                    iconName: "check"
                                    tooltipText: "Apply"
                                    onClicked: root.skelAction("apply", skelItem.modelData.path)
                                }
                                DIconButton {
                                    iconName: "close"
                                    tooltipText: "Keep mine (asks again after the next change)"
                                    onClicked: root.skelAction("skip", skelItem.modelData.path)
                                }
                            }

                            DCard {
                                visible: skelItem.open
                                width: parent.width
                                height: diffText.implicitHeight + pad * 2
                                restRadius: Theme.groupedListInnerRadius
                                topLeftRadius: Theme.groupedListInnerRadius
                                topRightRadius: Theme.groupedListInnerRadius
                                bottomLeftRadius: skelItem.lastItem ? Theme.cornerRadiusL : Theme.groupedListInnerRadius
                                bottomRightRadius: skelItem.lastItem ? Theme.cornerRadiusL : Theme.groupedListInnerRadius

                                StyledText {
                                    id: diffText
                                    width: parent.width
                                    textFormat: Text.RichText
                                    wrapMode: Text.WrapAnywhere
                                    font.family: Theme.monoFontFamily
                                    font.pixelSize: Theme.fontSizeSmall
                                    text: root.skelDiffLoading ? "Loading…"
                                          : root.skelDiff ? root.diffHtml(root.skelDiff)
                                          : "No line changes (only permissions, or skel-sync could not read the file)"
                                }
                            }
                        }
                    }
                }
                }

                // --- Security ---
                Page {
                    index: 1
                    contentHeight: securityPage.implicitHeight
                Column {
                    id: securityPage
                    width: parent.width
                    spacing: 2

                    Tile {
                        first: true
                        visible: root.hw === null
                        last: true
                        icon: "hourglass_empty"
                        tint: Theme.onSurfaceVariant
                        title: "Not checked yet"
                    }

                    Tile {
                        first: true
                        visible: root.hw !== null
                        warnKey: root.secureBootOn ? "" : root.sbKey
                        warning: !root.secureBootOn
                        icon: root.secureBootOn ? "verified" : "gpp_bad"
                        tint: root.secureBootOn ? Theme.primary : Theme.warning
                        title: root.secureBootOn ? "Secure Boot is on" : "Secure Boot is off"
                        detail: root.secureBootOn ? "Only boot software signed for this computer starts"
                                                  : (root.hw?.secure_boot || "unknown") + " · turn it on in the firmware setup"
                    }

                    Tile {
                        visible: root.hw !== null
                        readonly property string d: root.hw?.disk ?? "unknown"
                        warnKey: d === "weak" ? root.diskKey : ""
                        warning: d === "weak"
                        icon: d === "weak" ? "lock_open" : "lock"
                        tint: d === "weak" ? Theme.warning : Theme.primary
                        title: d === "tpm-pin" ? "Disk bound to the TPM, with PIN"
                             : d === "tpm" ? "Disk bound to the TPM"
                             : d === "passphrase" ? "Disk unlocks with the passphrase"
                             : d === "weak" ? "Disk unlocks with any TungstenOS boot"
                             : "Disk encryption unknown"
                        detail: d === "weak" ? "Bind it to this computer: run0 tungsten-tpm-enroll"
                              : d.startsWith("tpm") ? "Unlocks only if firmware, Secure Boot and boot loader are unchanged"
                              : d === "passphrase" ? "Bind it to the TPM: run0 tungsten-tpm-enroll" : ""
                    }

                    Tile {
                        visible: root.hw !== null && root.secureBootOn
                        readonly property int applied: root.sbdb?.applied ?? 0
                        readonly property var refused: root.sbdb?.refused ?? []
                        warnKey: root.sbdbPending.length > 0 ? root.sbdbKey : ""
                        warning: root.sbdbPending.length > 0
                        icon: root.sbdbPending.length > 0 ? "gpp_maybe" : "policy"
                        tint: root.sbdbPending.length > 0 ? Theme.warning : Theme.primary
                        title: root.sbdbPending.length > 0
                               ? root.sbdbPending.length + " Secure Boot update" + (root.sbdbPending.length > 1 ? "s" : "") + " held back"
                               : "Secure Boot database up to date"
                        detail: root.sbdbPending.length > 0
                                ? root.sbdbPending.map(p => p.name + ": " + p.reason).join("\n")
                                  + "\nApplies at a boot once the affected files are replaced"
                                : (applied > 0 ? applied + " TungstenOS Secure Boot update" + (applied > 1 ? "s" : "") + " applied"
                                               : "No TungstenOS Secure Boot updates needed so far")
                                  + (refused.length > 0 ? " · " + refused.length + " not for this machine's keys" : "")
                    }

                    Tile {
                        visible: root.usb !== null && (root.usb.external ?? 0) > 0
                        readonly property bool locked: root.usb?.locked ?? false
                        icon: locked ? "usb_off" : "usb"
                        tint: locked ? Theme.primary : Theme.onSurfaceVariant
                        title: locked ? "USB ports locked" : "USB ports open"
                        detail: (locked ? (root.usb.disabled + " of " + root.usb.external + " external ports off; plugged-in devices keep working")
                                        : "New devices are checked by USBGuard")
                                + " · auto-lock with the screen " + (root.usbAutolock ? "on" : "off")

                        DIconButton {
                            iconName: root.usbAutolock ? "screen_lock_portrait" : "lock_clock"
                            tooltipText: root.usbAutolock ? "Stop locking USB ports with the screen" : "Lock USB ports whenever the screen locks"
                            onClicked: root.setUsbAutolock(!root.usbAutolock)
                        }

                        DIconButton {
                            iconName: (root.usb?.locked ?? false) ? "lock_open" : "lock"
                            tooltipText: (root.usb?.locked ?? false) ? "Unlock the USB ports" : "Lock the empty external USB ports now"
                            onClicked: root.setUsbLocked(!(root.usb?.locked ?? false))
                        }
                    }

                    Repeater {
                        model: [
                            { radio: "wifi", name: "Wi-Fi", icon: "wifi_off", unused: "without a connection",
                              choices: root.wifiChoices },
                            { radio: "bluetooth", name: "Bluetooth", icon: "bluetooth_disabled", unused: "without a connected device",
                              choices: root.bluetoothChoices }
                        ]
                        delegate: Column {
                            id: radioItem
                            required property var modelData
                            readonly property int seconds: modelData.radio === "wifi" ? root.wifiTimeout : root.bluetoothTimeout
                            readonly property bool open: root.radioOpen === modelData.radio
                            width: parent.width
                            spacing: 2

                            Tile {
                                icon: radioItem.modelData.icon
                                tint: radioItem.seconds > 0 ? Theme.primary : Theme.onSurfaceVariant
                                title: radioItem.seconds > 0
                                       ? radioItem.modelData.name + " turns off when unused"
                                       : radioItem.modelData.name + " stays on when unused"
                                detail: radioItem.seconds > 0
                                        ? "After " + root.timeoutText(radioItem.seconds) + " " + radioItem.modelData.unused
                                        : "Not turned off automatically"

                                DIconButton {
                                    iconName: radioItem.open ? "expand_less" : "timer"
                                    tooltipText: radioItem.open ? "Hide the choices" : "Change when it turns off"
                                    onClicked: root.radioOpen = radioItem.open ? "" : radioItem.modelData.radio
                                }
                            }

                            DCard {
                                visible: radioItem.open
                                width: parent.width
                                height: radioFlow.implicitHeight + pad * 2
                                restRadius: Theme.groupedListInnerRadius

                                Flow {
                                    id: radioFlow
                                    width: parent.width
                                    spacing: Theme.spacingXS

                                    Repeater {
                                        model: radioItem.modelData.choices
                                        delegate: DButton {
                                            required property int modelData
                                            text: (modelData === radioItem.seconds ? "✓ " : "") + root.timeoutText(modelData)
                                            enabled: !radioSetProc.running && modelData !== radioItem.seconds
                                            onClicked: root.setRadioTimeout(radioItem.modelData.radio, modelData)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Tile {
                        visible: root.hw !== null
                        readonly property bool present: root.hw?.tpm !== null && root.hw?.tpm !== undefined
                        icon: "memory"
                        tint: present ? Theme.primary : Theme.onSurfaceVariant
                        title: present ? "TPM " + root.hw.tpm + ".0" : "No TPM"
                        detail: present ? (root.hw.tpm_lockout ? "PIN guessing is rate-limited; the lockout cannot be reset"
                                                               : "PIN lockout not set up (tungsten-tpm-enroll)") : ""
                    }

                    Tile {
                        visible: root.rollbackShown
                        readonly property string rbState: root.rollback?.state ?? ""
                        warnKey: root.rollbackOn ? "" : root.rollbackKey
                        warning: !root.rollbackOn
                        icon: root.rollbackOn ? "lock_clock" : "history_toggle_off"
                        tint: root.rollbackOn ? Theme.primary : Theme.warning
                        title: root.rollbackOn ? "Rollback protection on"
                             : rbState === "foreign" ? "Rollback protection unavailable" : "Rollback protection off"
                        detail: root.rollbackOn
                                ? (root.rollback.floor !== null
                                   ? "Versions before epoch " + root.rollback.floor + " cannot start · this version: epoch " + root.rollback.epoch
                                   : "The floor could not be read")
                                : rbState === "foreign"
                                  ? "Its places in the TPM are taken by something TungstenOS did not create"
                                  : "Restart and press Enter on the boot screen that offers to set it up"
                    }

                    Tile {
                        visible: root.hw !== null
                        warnKey: root.imageVerified ? "" : root.verifyKey
                        warning: !root.imageVerified
                        icon: root.imageVerified ? "verified_user" : "gpp_bad"
                        tint: root.imageVerified ? Theme.primary : Theme.warning
                        title: root.imageVerified ? "Verified system" : "System verification incomplete"
                        detail: "dm-verity " + (root.hw?.verity ? "✓" : "✗")
                                + " · IPE " + (root.hw?.ipe ? "✓" : "✗")
                                + " · SELinux " + (root.hw?.selinux || "?")
                    }

                    Tile {
                        id: persistTile
                        visible: root.persist !== null
                        readonly property int n: root.persistChanges.length
                        warning: n > 0
                        icon: n > 0 ? "rule" : "fact_check"
                        tint: n > 0 ? Theme.warning : Theme.primary
                        title: n > 0 ? (n === 1 ? "1 startup entry changed" : n + " startup entries changed")
                                     : "Startup entries unchanged"
                        detail: n > 0 ? "Accept only what you changed yourself (asks for the administrator)"
                                      : "User units, autostart, shell files, Hyprland exec lines, plugins"

                        DButton {
                            visible: persistTile.n > 1
                            text: "Accept all"
                            onClicked: root.persistAccept("--all")
                        }
                    }

                    Repeater {
                        model: root.persistChanges
                        delegate: Column {
                            id: persistItem
                            required property var modelData
                            readonly property bool open: root.persistOpen === modelData.path
                            width: parent.width
                            spacing: 2

                            Tile {
                                icon: persistItem.modelData.kind === "added" ? "add_circle"
                                    : persistItem.modelData.kind === "removed" ? "remove_circle" : "edit_note"
                                tint: Theme.warning
                                title: root.homeRel(persistItem.modelData.path)
                                detail: persistItem.modelData.kind === "added" ? "New"
                                      : persistItem.modelData.kind === "removed" ? "Removed" : "Changed"

                                DIconButton {
                                    visible: persistItem.modelData.diff !== ""
                                    iconName: persistItem.open ? "visibility_off" : "visibility"
                                    tooltipText: persistItem.open ? "Hide the changes" : "Show the changes"
                                    onClicked: root.persistOpen = persistItem.open ? "" : persistItem.modelData.path
                                }
                                DIconButton {
                                    iconName: "check"
                                    tooltipText: "Accept (asks for the administrator)"
                                    onClicked: root.persistAccept(persistItem.modelData.path)
                                }
                            }

                            DCard {
                                visible: persistItem.open
                                width: parent.width
                                height: persistDiff.implicitHeight + pad * 2
                                restRadius: Theme.groupedListInnerRadius

                                StyledText {
                                    id: persistDiff
                                    width: parent.width
                                    textFormat: Text.RichText
                                    wrapMode: Text.WrapAnywhere
                                    font.family: Theme.monoFontFamily
                                    font.pixelSize: Theme.fontSizeSmall
                                    text: root.diffHtml(persistItem.modelData.diff)
                                }
                            }
                        }
                    }

                    Tile {
                        visible: root.hw !== null && root.hw?.log_sealed !== undefined
                        readonly property bool sealed: root.hw?.log_sealed ?? false
                        warnKey: sealed ? "" : root.logKey
                        warning: !sealed
                        icon: sealed ? "history_edu" : "edit_note"
                        tint: sealed ? Theme.primary : Theme.warning
                        title: sealed ? "Logs sealed" : "Logs not sealed"
                        detail: sealed ? "Changes to earlier entries would show (run0 tungsten-log-seal verify)"
                                       : "Set up with: run0 tungsten-log-seal setup"
                    }

                    Tile {
                        visible: root.hw !== null
                        last: true
                        icon: "developer_board"
                        tint: Theme.primary
                        // fwupd's level, e.g. "HSI:3!": "!" means runtime issues (fwupdmgr security).
                        readonly property string hsi: root.hw?.hsi ?? ""
                        title: "Platform security " + (hsi ? hsi.replace("!", "") : "unknown")
                        detail: ((root.hw?.hsi_failed ?? []).length > 0
                                 ? "Not met: " + root.hw.hsi_failed.join(", ")
                                 : (hsi ? "All firmware platform checks pass" : "fwupd not available"))
                                + (hsi.indexOf("!") >= 0 ? " · runtime issues (fwupdmgr security)" : "")
                    }
                }
                }

                // --- Activity ---
                Page {
                    index: 2
                    contentHeight: activityPage.y + activityPage.implicitHeight
                Row {
                    id: clearRow
                    anchors.right: parent.right
                    visible: root.history.length > 0
                    height: visible ? clearButton.implicitHeight : 0

                    DButton {
                        id: clearButton
                        text: "Clear history"
                        iconName: "delete_sweep"
                        onClicked: root.clearHistory()
                    }
                }

                Column {
                    id: activityPage
                    width: parent.width
                    y: clearRow.visible ? clearRow.height + Theme.spacingS : 0
                    spacing: 2

                    Tile {
                        first: true
                        last: true
                        visible: root.history.length === 0
                        icon: "check_circle"
                        tint: Theme.onSurfaceVariant
                        title: "Nothing blocked"
                        detail: "Programs run only from the system image and Flatpak apps"
                    }

                    Repeater {
                        model: root.history.slice(0, 8)
                        delegate: Tile {
                            required property var modelData
                            required property int index
                            first: index === 0
                            last: index === Math.min(root.history.length, 8) - 1
                            icon: "block"
                            tint: (Date.now() / 1000 - modelData.time) < 86400 ? Theme.warning : Theme.onSurfaceVariant
                            title: modelData.path.split("/").pop()
                            detail: new Date(modelData.time * 1000).toLocaleString(Qt.locale(), Locale.ShortFormat)
                                    + " · " + modelData.path + (modelData.by ? " · from " + modelData.by : "")
                        }
                    }
                }
                }
                }
            }
        }
    }
}
