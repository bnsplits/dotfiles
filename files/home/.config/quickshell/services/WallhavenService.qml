pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io
import qs.services
import qs

WallpaperProvider {
    id: root

    providerId: "wallhaven"

    readonly property string displayName: "Wallhaven"
    readonly property bool requiresApiKey: true

    property string categories: "110"
    property string purity: "100"
    property string sorting: "date_added"
    property string order: "desc"
    property string toprange: "1m"
    property string ratios: "16x9,16x10,21x9,32x9,48x9"
    property int currentPage: 1
    property int lastPage: 1
    property int totalResults: 0

    property int pageSize: 24
    property int placeholderStartIndex: 0

    property alias isLoading: fetchProcess.running

    // Provider contract
    function activate() {
        if (root.itemCount === 0)
            root.fetch();
    }

    function setQuery(q) {
        if (root.query !== q) {
            root.query = q;
            return true;
        }
        return false;
    }

    function toggleCategory(index) {
        const c = root.categories.split("");
        c[index] = c[index] === "1" ? "0" : "1";
        root.categories = c.join("");
        root.fetchDebounced();
    }

    function togglePurity(index) {
        const p = root.purity.split("");
        p[index] = p[index] === "1" ? "0" : "1";
        root.purity = p.join("");
        root.fetchDebounced();
    }

    // Public API
    function reset() {
        root.cancelThumbWork();
        root.items.clear();
        root.currentPage = 1;
        root.lastPage = 1;
        root.totalResults = 0;
        root.placeholderStartIndex = 0;
        root.failedCount = 0;
    }

    function fetch(append = false) {
        if (fetchProcess.running)
            fetchProcess.running = false;

        if (!append)
            root.reset();

        root.placeholderStartIndex = root.itemCount;
        for (let i = 0; i < root.pageSize; i++) {
            root.items.append({
                id: "",
                title: "",
                image: "",
                thumb: "",
                badge: "",
                state: "loading",
                animated: false,
                url: "",
                path: "",
                thumbUrl: "",
                thumbAttempts: 0,
                isPlaceholder: true
            });
        }
        fetchProcess.exec([Paths.wallpaperFetcherScript, "wallhaven", "fetch", "--query", root.query, "--categories", root.categories, "--purity", root.purity, "--sorting", root.sorting, "--order", root.order, "--toprange", root.toprange, "--ratios", root.ratios, "--page", root.currentPage.toString(), "--apikey", GlobalSettings.wallpaperProviderKeys?.["wallhaven"] ?? ""]);
    }

    function loadNextPage() {
        if (fetchProcess.running)
            return;
        if (root.currentPage < root.lastPage) {
            root.currentPage++;
            root.fetch(true);
        }
    }

    function handleMeta(jsonText) {
        let data;
        try {
            data = JSON.parse(jsonText);
        } catch (e) {
            data = null;
        }

        const removePlaceholders = () => {
            while (root.itemCount > root.placeholderStartIndex)
                root.items.remove(root.itemCount - 1);
        };

        if (!data || data.error || !data.data) {
            removePlaceholders();
            return;
        }

        const results = data.data;
        for (let i = 0; i < results.length; i++) {
            const wp = results[i];
            const ext = wp.file_type ? wp.file_type.split("/")[1] : "";
            const localThumb = wp.local_thumb || "";
            const item = {
                id: wp.id,
                title: `${wp.id}.${ext}`,
                image: wp.path,
                thumb: localThumb,
                badge: wp.resolution || "",
                state: "loading",
                animated: false,
                url: wp.url,
                path: wp.path,
                thumbUrl: wp.thumb_url || "",
                thumbAttempts: 0,
                isPlaceholder: false
            };

            if (root.placeholderStartIndex + i < root.itemCount)
                root.items.set(root.placeholderStartIndex + i, item);
            else
                root.items.append(item);
        }

        if (results.length < root.pageSize) {
            const actualCount = root.placeholderStartIndex + results.length;
            while (root.itemCount > actualCount)
                root.items.remove(root.itemCount - 1);
        }

        if (data.meta) {
            root.currentPage = data.meta.current_page;
            root.lastPage = data.meta.last_page;
            root.totalResults = data.meta.total;
        }
    }

    function handleLine(line) {
        if (line.startsWith("META "))
            root.handleMeta(line.substring(5));
        else if (line.startsWith("THUMB "))
            root.handleThumbLine(line);
    }

    Timer {
        id: fetchDebounce
        interval: 1000
        repeat: false
        onTriggered: root.fetch()
    }

    Timer {
        id: searchDebounce
        interval: 500
        repeat: false
        onTriggered: root.fetch()
    }

    function fetchDebounced() {
        fetchDebounce.restart();
    }

    function searchDebounced() {
        searchDebounce.restart();
    }

    Process {
        id: fetchProcess
        stdout: SplitParser {
            onRead: data => root.handleLine(data.trim())
        }
        onRunningChanged: {
            if (!running)
                root.sweepLoadingEntries();
        }
    }
}
