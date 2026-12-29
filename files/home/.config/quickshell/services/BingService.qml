pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io
import qs
import qs.services
import "../lib/FileUtils.js" as FileUtils

WallpaperProvider {
    id: root

    providerId: "bing"

    readonly property string displayName: "Bing"
    readonly property bool requiresApiKey: false

    readonly property bool isLoading: (historyProcess.running && !_historyLoaded) || (fetchProcess.running && (_manualSync || root.itemCount === 0))

    readonly property real fullDayMs: 24 * 60 * 60 * 1000
    readonly property real syncGraceMs: 60 * 1000
    readonly property real fastRetryMs: 5 * 60 * 1000
    readonly property real fastRetryWindowMs: 2 * 60 * 60 * 1000
    readonly property real slowRetryMs: 60 * 60 * 1000

    property var _allItems: []
    property bool _historyLoaded: false
    property bool _localLoadDone: false
    property bool _pendingSync: false
    property bool _manualSync: false
    property bool _syncMetaReceived: false
    property string _syncBeforeDate: ""
    property string _lastSyncError: ""
    property int _syncFailures: 0
    property real _nextSyncAt: 0
    property real _rolloverDeadline: 0
    property string _lastAppliedDate: ""
    property real _dailyRetryAt: 0

    // Provider contract
    function activate() {
        if (!root._historyLoaded && !historyProcess.running)
            root.loadLocal();
    }

    function setQuery(q) {
        if (root.query !== q) {
            root.query = q;
            root.applyFilter();
            return true;
        }
        return false;
    }

    function fetch() {
        root.requestSync(true);
    }

    // History and filtering
    function entryFromMeta(raw) {
        const thumb = raw.local_thumb || "";
        return {
            id: raw.id || raw.date || "",
            date: raw.date || raw.id || "",
            title: raw.title || raw.date || "",
            headline: raw.headline || "",
            credit: raw.credit || "",
            image: raw.image || "",
            thumbUrl: raw.thumb_url || "",
            fullstartdate: raw.fullstartdate || "",
            thumb: thumb,
            state: thumb !== "" ? "ready" : "loading",
            thumbAttempts: 0
        };
    }

    function formatDisplayDate(value) {
        const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value || "");
        if (!match)
            return value || "";
        return `${match[3]}/${match[2]}/${match[1]}`;
    }

    function itemForModel(entry) {
        return {
            id: entry.id,
            date: entry.date,
            title: entry.title,
            headline: entry.headline,
            credit: entry.credit,
            image: entry.image,
            path: entry.image,
            url: "",
            thumb: entry.thumb,
            thumbUrl: entry.thumbUrl,
            badge: root.formatDisplayDate(entry.date),
            state: entry.state,
            animated: false,
            thumbAttempts: entry.thumbAttempts,
            isPlaceholder: false
        };
    }

    function filteredEntries() {
        const tokens = root.query.trim().toLowerCase().split(/\s+/).filter(Boolean);
        if (tokens.length === 0)
            return root._allItems;
        return root._allItems.filter(entry => {
            const hay = `${entry.title || ""} ${entry.headline || ""} ${entry.date || ""} ${root.formatDisplayDate(entry.date)}`.toLowerCase();
            return tokens.every(token => hay.includes(token));
        });
    }

    function rowsEqual(a, b) {
        if (!a || !b)
            return false;
        return a.id === b.id && a.date === b.date && a.title === b.title && a.headline === b.headline && a.credit === b.credit && a.image === b.image && a.path === b.path && a.url === b.url && a.thumb === b.thumb && a.thumbUrl === b.thumbUrl && a.badge === b.badge && a.state === b.state && a.thumbAttempts === b.thumbAttempts && a.isPlaceholder === b.isPlaceholder;
    }

    function reconcileModel(entries) {
        let index = 0;
        while (index < entries.length) {
            const next = root.itemForModel(entries[index]);
            const current = index < root.itemCount ? root.items.get(index) : null;
            if (current && current.id === next.id) {
                if (!root.rowsEqual(current, next))
                    root.items.set(index, next);
                index++;
                continue;
            }

            let found = -1;
            for (let j = index + 1; j < root.itemCount; j++) {
                if (root.items.get(j).id === next.id) {
                    found = j;
                    break;
                }
            }

            if (found !== -1) {
                root.items.move(found, index, 1);
                if (!root.rowsEqual(root.items.get(index), next))
                    root.items.set(index, next);
            } else {
                root.items.insert(index, next);
            }
            index++;
        }
        while (root.itemCount > entries.length)
            root.items.remove(root.itemCount - 1);
    }

    function applyFilter() {
        root.reconcileModel(root.filteredEntries());
        root.updateFailedCount();
    }

    function latestEntry() {
        let latest = null;
        for (const entry of root._allItems) {
            if (!latest || (entry.date || "") > (latest.date || ""))
                latest = entry;
        }
        return latest;
    }

    function parseFullStart(value) {
        const match = /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})$/.exec(value || "");
        if (!match)
            return 0;
        return Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]), Number(match[4]), Number(match[5]));
    }

    function handleMeta(jsonText, fromSync) {
        let data = null;
        try {
            data = JSON.parse(jsonText);
        } catch (e) {
            data = null;
        }
        if (!data || !Array.isArray(data.items)) {
            if (fromSync)
                root.handleSyncMeta({
                    error: (data && data.error) || "invalid response"
                });
            return;
        }

        root._historyLoaded = true;
        const previous = {};
        for (const entry of root._allItems)
            previous[entry.id] = entry;

        const mapped = [];
        for (const raw of data.items) {
            const entry = root.entryFromMeta(raw);
            if (entry.id === "")
                continue;
            const old = previous[entry.id];
            if (old) {
                entry.thumbAttempts = old.thumbAttempts || 0;
                if (entry.state === "loading" && old.state === "failed")
                    entry.state = "failed";
            }
            mapped.push(entry);
        }
        mapped.sort((a, b) => (b.date || "").localeCompare(a.date || ""));
        root._allItems = mapped;
        root.applyFilter();

        if (fromSync)
            root.handleSyncMeta(data);
    }

    function handleLine(line, fromSync) {
        if (line.startsWith("META "))
            root.handleMeta(line.substring(5), fromSync);
        else if (line.startsWith("THUMB "))
            root.handleThumbLine(line);
    }

    function loadLocal() {
        if (root._historyLoaded || historyProcess.running)
            return;
        historyProcess.exec([Paths.wallpaperFetcherScript, "bing", "history"]);
    }

    // Background sync and rollover scheduling
    function requestSync(manual) {
        if (manual)
            root._manualSync = true;
        if (fetchProcess.running)
            return;
        if (!root._localLoadDone || historyProcess.running) {
            root._pendingSync = true;
            return;
        }
        root._pendingSync = false;
        root._syncMetaReceived = false;
        const latest = root.latestEntry();
        root._syncBeforeDate = latest ? (latest.date || "") : "";
        fetchProcess.exec([Paths.wallpaperFetcherScript, "bing", "fetch"]);
    }

    function initializeSchedule() {
        root._rolloverDeadline = 0;
        const latest = root.latestEntry();
        if (!latest) {
            root._nextSyncAt = Date.now();
            return;
        }
        const startMs = root.parseFullStart(latest.fullstartdate);
        if (startMs <= 0) {
            root._nextSyncAt = Date.now();
            return;
        }

        let missingThumb = false;
        for (const entry of root._allItems) {
            if (entry.state !== "ready" && entry.thumbUrl) {
                missingThumb = true;
                break;
            }
        }
        const expected = startMs + root.fullDayMs + root.syncGraceMs;
        if (missingThumb || Date.now() >= expected)
            root._nextSyncAt = Date.now();
        else
            root._nextSyncAt = expected;
    }

    function afterLocalLoad() {
        root._localLoadDone = true;
        root.initializeSchedule();
        if (root._pendingSync) {
            root._pendingSync = false;
            root.requestSync(root._manualSync);
            return;
        }
        if (root._nextSyncAt <= Date.now()) {
            root.requestSync(false);
            return;
        }
        root.checkDailyApply();
    }

    function scheduleSyncFailure() {
        const delays = [60 * 1000, 5 * 60 * 1000, 15 * 60 * 1000, 60 * 60 * 1000];
        const index = Math.min(root._syncFailures, delays.length - 1);
        root._syncFailures++;
        root._nextSyncAt = Date.now() + delays[index];
    }

    function scheduleFromLatest(latest) {
        const now = Date.now();
        const startMs = root.parseFullStart(latest ? latest.fullstartdate : "");
        if (startMs <= 0) {
            root._nextSyncAt = now + root.slowRetryMs;
            return;
        }
        const expected = startMs + root.fullDayMs + root.syncGraceMs;
        if (expected > now) {
            root._nextSyncAt = expected;
            root._rolloverDeadline = 0;
            return;
        }

        if (root._rolloverDeadline <= 0 || root._rolloverDeadline < expected)
            root._rolloverDeadline = expected + root.fastRetryWindowMs;
        if (now < root._rolloverDeadline)
            root._nextSyncAt = now + root.fastRetryMs;
        else
            root._nextSyncAt = now + root.slowRetryMs;
    }

    function handleSyncMeta(data) {
        root._syncMetaReceived = true;
        root._lastSyncError = data && data.error ? data.error : "";
        const latest = root.latestEntry();
        const latestDate = latest ? (latest.date || "") : "";
        const advanced = latestDate !== "" && latestDate > root._syncBeforeDate;

        if (latest && (advanced || !root._lastSyncError)) {
            root._syncFailures = 0;
            root.scheduleFromLatest(latest);
        } else {
            root.scheduleSyncFailure();
        }
        root.checkDailyApply();
    }

    function sweepAllLoading() {
        let changed = false;
        for (const entry of root._allItems) {
            if (entry.state !== "loading")
                continue;
            if (root.isRetryQueued(entry.id))
                continue;
            entry.state = "failed";
            changed = true;
        }
        if (changed)
            root.applyFilter();
    }

    function tick() {
        if (!root._localLoadDone)
            return;
        if (root._nextSyncAt > 0 && Date.now() >= root._nextSyncAt && !fetchProcess.running) {
            root.requestSync(false);
            return;
        }
        if (fetchProcess.running || root.downloadBusy)
            return;
        if (GlobalSettings.bingDailyEnabled)
            root.checkDailyApply();
    }

    // Daily auto-apply
    function loadState() {
        try {
            const data = JSON.parse(stateFile.text() || "{}");
            if (data && typeof data.lastAppliedDate === "string")
                root._lastAppliedDate = data.lastAppliedDate;
        } catch (e) {}
    }

    function saveState() {
        stateFile.setData(JSON.stringify({
            lastAppliedDate: root._lastAppliedDate
        }));
    }

    function checkDailyApply() {
        if (!GlobalSettings.bingDailyEnabled)
            return;
        if (root.downloadBusy)
            return;
        if (Date.now() < root._dailyRetryAt)
            return;
        const latest = root.latestEntry();
        if (!latest || !latest.date)
            return;
        if (root._lastAppliedDate !== "" && latest.date <= root._lastAppliedDate)
            return;
        root.requestDownload({
            id: latest.id,
            date: latest.date,
            title: latest.title,
            path: latest.image,
            image: latest.image
        }, false, true, () => GlobalSettings.bingDailyEnabled);
    }

    function handleDailySettingChanged() {
        if (GlobalSettings.bingDailyEnabled) {
            root._dailyRetryAt = 0;
            root.checkDailyApply();
        } else {
            root._dailyRetryAt = 0;
            root.cancelSilentDownload();
        }
    }

    Component.onCompleted: {
        root.loadState();
        root.loadLocal();
    }

    onEntryChanged: (id, changes) => {
        const entry = root._allItems.find(item => item.id === id);
        if (entry)
            Object.assign(entry, changes);
    }

    onWallpaperApplied: (itemId, date, path, silent) => {
        const latest = root.latestEntry();
        if (date !== "" && latest && date === latest.date && date > root._lastAppliedDate) {
            root._lastAppliedDate = date;
            root.saveState();
        }
    }

    onDownloadFinished: (ok, save, itemId, date, silent) => {
        if (silent) {
            if (ok)
                root._dailyRetryAt = 0;
            else if (GlobalSettings.bingDailyEnabled)
                root._dailyRetryAt = Date.now() + root.fastRetryMs;
        }
    }

    Connections {
        target: GlobalSettings

        function onBingDailyEnabledChanged() {
            root.handleDailySettingChanged();
        }
    }

    Timer {
        id: schedulerTimer
        interval: 30 * 1000
        repeat: true
        running: true
        onTriggered: root.tick()
    }

    FileView {
        id: stateFile
        path: FileUtils.trimFileProtocol(Paths.bingStateFile)
        blockLoading: true
        printErrors: false
    }

    Process {
        id: historyProcess
        stdout: SplitParser {
            onRead: data => root.handleLine(data.trim(), false)
        }
        onRunningChanged: {
            if (running)
                return;
            root._historyLoaded = true;
            root.afterLocalLoad();
        }
    }

    Process {
        id: fetchProcess
        stdout: SplitParser {
            onRead: data => root.handleLine(data.trim(), true)
        }
        onRunningChanged: {
            if (running)
                return;
            if (!root._syncMetaReceived)
                root.scheduleSyncFailure();
            root._manualSync = false;
            root.sweepAllLoading();
            Qt.callLater(root.checkDailyApply);
        }
    }
}
