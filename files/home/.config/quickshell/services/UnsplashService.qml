pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io
import qs.services
import qs

WallpaperProvider {
    id: root

    providerId: "unsplash"

    readonly property string displayName: "Unsplash"
    readonly property bool requiresApiKey: true

    property string orderBy: "relevant"
    property string color: ""
    property string orientation: "landscape"
    property string topic: ""
    property int perPage: 24
    property int currentPage: 1
    property int lastPage: 1
    property int totalResults: 0

    property int pageSize: 24
    property int placeholderStartIndex: 0

    readonly property bool isLoading: fetchProcess.running || topicProcess.running

    property var topics: []

    // Provider contract
    function activate() {
        if (root.itemCount === 0)
            root.fetch();
        if (root.topics.length === 0)
            root.fetchTopics();
    }

    function setQuery(q) {
        if (root.query !== q) {
            root.query = q;
            return true;
        }
        return false;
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

    function apiKey() {
        return GlobalSettings.wallpaperProviderKeys?.["unsplash"] ?? "";
    }

    function fetch(append = false) {
        if (fetchProcess.running)
            fetchProcess.running = false;

        // Search mode needs a query; topic mode does not. Never fire a
        // doomed search request for a blank query.
        if (root.topic === "" && root.query.trim() === "") {
            if (!append)
                root.reset();
            return;
        }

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
        if (root.topic !== "") {
            fetchProcess.exec([Paths.wallpaperFetcherScript, "unsplash", "topic-photos", "--topic", root.topic, "--page", root.currentPage.toString(), "--per_page", root.perPage.toString(), "--order_by", root.topicOrderBy, "--orientation", root.orientation, "--apikey", root.apiKey()]);
        } else {
            fetchProcess.exec([Paths.wallpaperFetcherScript, "unsplash", "fetch", "--query", root.query, "--page", root.currentPage.toString(), "--per_page", root.perPage.toString(), "--order_by", root.orderBy, "--color", root.color, "--orientation", root.orientation, "--apikey", root.apiKey()]);
        }
    }

    function loadNextPage() {
        if (fetchProcess.running)
            return;
        if (root.currentPage < root.lastPage) {
            root.currentPage++;
            root.fetch(true);
        }
    }

    function fetchTopics() {
        topicProcess.exec([Paths.wallpaperFetcherScript, "unsplash", "topics", "--per_page", "30", "--order_by", "featured", "--apikey", root.apiKey()]);
    }

    // Internals
    property string topicOrderBy: "latest"

    function fullUrlFor(photo) {
        const urls = photo.urls || {};
        return urls.raw || urls.full || urls.regular || urls.small || "";
    }

    function itemForPhoto(photo) {
        const urls = photo.urls || {};
        const desc = photo.alt_description || photo.description || photo.slug || photo.id;
        const badge = photo.width && photo.height ? `${photo.width}x${photo.height}` : "";
        const localThumb = photo.local_thumb || "";
        return {
            id: photo.id,
            title: desc,
            image: root.fullUrlFor(photo),
            thumb: localThumb,
            badge: badge,
            state: "loading",
            animated: false,
            url: (photo.links && photo.links.html) || "",
            path: root.fullUrlFor(photo),
            thumbUrl: photo.thumb_url || "",
            thumbAttempts: 0,
            isPlaceholder: false
        };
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

        if (!data || data.error) {
            removePlaceholders();
            return;
        }

        let photos = [];
        if (Array.isArray(data.results)) {
            photos = data.results;
            root.totalResults = data.total || photos.length;
            root.lastPage = data.total_pages || 1;
        } else if (Array.isArray(data.data) || Array.isArray(data)) {
            photos = Array.isArray(data.data) ? data.data : data;
            root.totalResults = root.placeholderStartIndex + photos.length;
            root.lastPage = photos.length >= root.perPage ? root.currentPage + 1 : root.currentPage;
        } else {
            removePlaceholders();
            return;
        }

        for (let i = 0; i < photos.length; i++) {
            const item = root.itemForPhoto(photos[i]);
            if (root.placeholderStartIndex + i < root.itemCount)
                root.items.set(root.placeholderStartIndex + i, item);
            else
                root.items.append(item);
        }

        if (photos.length < root.pageSize) {
            const actualCount = root.placeholderStartIndex + photos.length;
            while (root.itemCount > actualCount)
                root.items.remove(root.itemCount - 1);
        }
    }

    function handleLine(line) {
        if (line.startsWith("META "))
            root.handleMeta(line.substring(5));
        else if (line.startsWith("THUMB "))
            root.handleThumbLine(line);
    }

    function handleTopicsLine(line) {
        if (!line.startsWith("META "))
            return;
        let data;
        try {
            data = JSON.parse(line.substring(5));
        } catch (e) {
            return;
        }
        const list = Array.isArray(data.data) ? data.data : (Array.isArray(data) ? data : []);
        if (list.length > 0)
            root.topics = list;
    }

    Timer {
        id: fetchDebounce
        interval: 400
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
            // Anything still "loading" when the fetcher exits never completed
            if (!running)
                root.sweepLoadingEntries();
        }
    }

    Process {
        id: topicProcess
        stdout: SplitParser {
            onRead: data => root.handleTopicsLine(data.trim())
        }
    }
}
