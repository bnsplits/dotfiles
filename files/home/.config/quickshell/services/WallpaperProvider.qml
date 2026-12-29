import QtQuick
import Quickshell
import Quickshell.Io
import qs
import qs.services

QtObject {
    id: base

    default property list<QtObject> extraObjects

    property string providerId: ""
    property string query: ""
    property int maxAutoRetries: 2
    property int failedCount: 0

    property ListModel model: ListModel {
        id: wallpaperModel
    }
    readonly property ListModel items: wallpaperModel
    readonly property int itemCount: wallpaperModel.count
    readonly property bool thumbBusy: thumbProcess.running
    readonly property bool downloadBusy: downloadProcess.running
    readonly property bool isApplying: downloadProcess.running && !_downloadSaving
    readonly property bool isSaving: downloadProcess.running && _downloadSaving

    property var _retryQueue: ({})
    property var _activeThumbs: ({})
    property bool _downloadSaving: false
    property bool _downloadSilent: false
    property string _downloadId: ""
    property string _downloadDate: ""
    property string _downloadDest: ""
    property int _downloadPopupUid: -1
    property var _downloadGuard: null

    signal wallpaperApplied(string itemId, string date, string path, bool silent)
    signal downloadFinished(bool ok, bool save, string itemId, string date, bool silent)
    signal entryChanged(string id, var changes)

    // Provider contract hooks
    function activate() {
    }

    function deactivate() {
    }

    function fetch() {
    }

    function handleMeta(jsonText) {
    }

    function primaryAction(wp) {
        if (wp && !wp.isPlaceholder && wp.state === "ready")
            downloadAndSet(wp);
    }

    function secondaryAction(wp) {
        if (wp && !wp.isPlaceholder && wp.state === "ready")
            downloadAndSave(wp);
    }

    // Model helpers
    function indexOfId(id) {
        for (let i = 0; i < wallpaperModel.count; i++) {
            if (wallpaperModel.get(i).id === id)
                return i;
        }
        return -1;
    }

    function patchRow(id, changes) {
        const index = base.indexOfId(id);
        if (index === -1)
            return;
        for (const key in changes)
            wallpaperModel.setProperty(index, key, changes[key]);
    }

    function patchEntry(id, changes) {
        base.patchRow(id, changes);
        base.entryChanged(id, changes);
    }

    function updateFailedCount() {
        let count = 0;
        for (let i = 0; i < wallpaperModel.count; i++) {
            const item = wallpaperModel.get(i);
            if (!item.isPlaceholder && item.state === "failed")
                count++;
        }
        base.failedCount = count;
    }

    // Thumbnail retries
    function handleThumbLine(line) {
        if (!line.startsWith("THUMB "))
            return;
        const parts = line.split(" ");
        if (parts.length < 3)
            return;
        base.handleThumb(parts[1], parts[2] === "ok", parts.slice(3).join(" "));
    }

    function handleThumb(id, ok, path) {
        if (!id)
            return;
        delete base._activeThumbs[id];
        if (ok)
            base.patchEntry(id, { thumb: path, state: "ready" });
        else
            base.patchEntry(id, { thumb: "", state: "failed" });
        base.updateFailedCount();
    }

    function isRetryQueued(id) {
        return id in base._retryQueue || id in base._activeThumbs;
    }

    function queueThumbRetry(id, url) {
        if (!id || !url)
            return false;
        if (base._retryQueue[id] || base._activeThumbs[id])
            return false;
        base._retryQueue[id] = url;
        return true;
    }

    function retryThumb(id) {
        const index = base.indexOfId(id);
        if (index === -1)
            return;
        const item = wallpaperModel.get(index);
        if (item.isPlaceholder || item.state === "ready")
            return;
        if (!item.thumbUrl) {
            base.fetch();
            return;
        }
        if (base.queueThumbRetry(item.id, item.thumbUrl)) {
            base.patchEntry(item.id, {
                state: "loading",
                thumbAttempts: (item.thumbAttempts || 0) + 1
            });
            base.updateFailedCount();
        }
        base.flushRetryQueue();
    }

    function retryAllFailed() {
        const rows = [];
        for (let i = 0; i < wallpaperModel.count; i++)
            rows.push(wallpaperModel.get(i));
        for (const item of rows) {
            if (item.isPlaceholder || item.state !== "failed" || !item.thumbUrl)
                continue;
            if (base.queueThumbRetry(item.id, item.thumbUrl)) {
                base.patchEntry(item.id, {
                    state: "loading",
                    thumbAttempts: (item.thumbAttempts || 0) + 1
                });
            }
        }
        base.updateFailedCount();
        base.flushRetryQueue();
    }

    function requestAutoRetry(id) {
        const index = base.indexOfId(id);
        if (index === -1)
            return;
        const item = wallpaperModel.get(index);
        if (item.isPlaceholder || item.state !== "failed" || !item.thumbUrl)
            return;
        if ((item.thumbAttempts || 0) >= base.maxAutoRetries)
            return;
        base.retryThumb(id);
    }

    function retryItem(id) {
        base.retryThumb(id);
    }

    function flushRetryQueue() {
        if (thumbProcess.running)
            return;
        const ids = Object.keys(base._retryQueue);
        if (ids.length === 0)
            return;
        const batch = [];
        for (const id of ids) {
            const url = base._retryQueue[id];
            delete base._retryQueue[id];
            base._activeThumbs[id] = true;
            batch.push({ id: id, url: url });
        }
        thumbProcess.exec([Paths.wallpaperFetcherScript, base.providerId, "thumbs", "--items", JSON.stringify(batch)]);
    }

    function sweepLoadingEntries() {
        const rows = [];
        for (let i = 0; i < wallpaperModel.count; i++)
            rows.push(wallpaperModel.get(i));
        let dirty = false;
        for (const item of rows) {
            if (item.isPlaceholder || item.state !== "loading")
                continue;
            if (base.isRetryQueued(item.id))
                continue;
            base.patchEntry(item.id, { state: "failed" });
            dirty = true;
        }
        if (dirty)
            base.updateFailedCount();
    }

    function finishThumbProcess() {
        const unresolved = base._activeThumbs;
        base._activeThumbs = ({});
        for (const id in unresolved)
            base.patchEntry(id, { state: "failed" });
        base.updateFailedCount();
        base.flushRetryQueue();
    }

    function cancelThumbWork() {
        base._retryQueue = ({});
        base._activeThumbs = ({});
        if (thumbProcess.running)
            thumbProcess.running = false;
    }

    // Set / Save
    function downloadAndSet(wp) {
        if (downloadProcess.running) {
            GlobalIpc.popup?.showInfo("Still applying the previous wallpaper...", "", 3000);
            return false;
        }
        return base.requestDownload(wp, false, false, null);
    }

    function downloadAndSave(wp) {
        if (downloadProcess.running) {
            GlobalIpc.popup?.showInfo("Still saving the previous wallpaper...", "", 3000);
            return false;
        }
        return base.requestDownload(wp, true, false, null);
    }

    function requestDownload(wp, save, silent, guard) {
        if (downloadProcess.running || !wp)
            return false;
        base._downloadSaving = save;
        base._downloadSilent = silent;
        base._downloadId = wp.id || "";
        base._downloadDate = wp.date || "";
        base._downloadDest = "";
        base._downloadGuard = guard || null;
        base._downloadPopupUid = -1;
        if (!silent)
            base._downloadPopupUid = GlobalIpc.popup?.showProgress(save ? "Saving Wallpaper" : "Applying Wallpaper", wp.title ?? "") ?? -1;
        const url = wp.path || wp.image || "";
        const args = [Paths.wallpaperFetcherScript, base.providerId, "download", "--url", url, "--id", base._downloadId];
        if (save)
            args.push("--save");
        downloadProcess.exec(args);
        return true;
    }

    function cancelSilentDownload() {
        if (downloadProcess.running && base._downloadSilent && !base._downloadSaving)
            downloadProcess.running = false;
    }

    function handleDownloadLine(line) {
        if (line.startsWith("PROGRESS ")) {
            const v = parseFloat(line.substring(9));
            if (!isNaN(v) && base._downloadPopupUid !== -1)
                GlobalIpc.popup?.setProgress(base._downloadPopupUid, v);
        } else if (line !== "") {
            base._downloadDest = line;
        }
    }

    function finishDownload() {
        const dest = base._downloadDest;
        const save = base._downloadSaving;
        const silent = base._downloadSilent;
        const id = base._downloadId;
        const date = base._downloadDate;
        const uid = base._downloadPopupUid;
        const guard = base._downloadGuard;

        base._downloadDest = "";
        base._downloadId = "";
        base._downloadDate = "";
        base._downloadPopupUid = -1;
        base._downloadGuard = null;
        base._downloadSaving = false;
        base._downloadSilent = false;

        const downloaded = dest !== "";
        let ok = downloaded;
        let applied = false;
        if (downloaded && !save) {
            if (!guard || guard()) {
                base.applyWallpaper(dest);
                applied = true;
            } else {
                ok = false;
            }
        }

        if (!silent) {
            const title = !ok ? (save ? "Download Failed" : "Apply Failed") : (save ? "Wallpaper Saved" : "Wallpaper Applied");
            GlobalIpc.popup?.completeProgress(uid, ok, title, "", 5000);
        }
        if (ok && save)
            base.refreshWallpaperCollection();
        if (applied)
            base.wallpaperApplied(id, date, dest, silent);
        base.downloadFinished(ok, save, id, date, silent);
    }

    function applyWallpaper(path) {
        if (!path)
            return;
        Quickshell.execDetached([Paths.selectWallpaperScript, "--path", path]);
        DesktopService.selectWallpaper(path);
    }

    function refreshWallpaperCollection() {
        const script = Paths.selectWallpaperScript;
        const slash = script.lastIndexOf("/");
        if (slash === -1)
            return;
        Quickshell.execDetached([script.substring(0, slash) + "/wallwatch", "--refresh"]);
    }

    property Process thumbProc: Process {
        id: thumbProcess
        stdout: SplitParser {
            onRead: data => base.handleThumbLine(data.trim())
        }
        onRunningChanged: {
            if (!running)
                base.finishThumbProcess();
        }
    }

    property Process downloadProc: Process {
        id: downloadProcess
        stdout: SplitParser {
            onRead: data => base.handleDownloadLine(data.trim())
        }
        onRunningChanged: {
            if (!running)
                base.finishDownload();
        }
    }
}
