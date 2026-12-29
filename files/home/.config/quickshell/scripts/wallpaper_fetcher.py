#!/usr/bin/env python3
import os
import sys
import json
import time
import threading
import requests
import re
import argparse
import concurrent.futures
import subprocess
from pathlib import Path

CACHE_ROOT = Path.home() / ".cache" / "bnsplit"
TEMP_ROOT = Path("/tmp/bnsplit")
WALLPAPER_DIR = Path.home() / "Pictures" / "Wallpapers"

WALLPAPER_DIR.mkdir(parents=True, exist_ok=True)

_print_lock = threading.Lock()


def emit(line):
    with _print_lock:
        print(line, flush=True)


# ---------------------------------------------------------------------------
# Shared helpers (provider-agnostic): caching, thumbnails, save/download,
# wallpaper numbering. Every provider funnels its results through these.
# ---------------------------------------------------------------------------


def thumbs_dir_for(provider):
    d = CACHE_ROOT / f"{provider}-thumbnails"
    d.mkdir(parents=True, exist_ok=True)
    return d


def temp_dir_for(provider):
    d = TEMP_ROOT / provider
    d.mkdir(parents=True, exist_ok=True)
    return d


def download_cache_path(provider, item_id, url):
    ext = os.path.splitext(url.split("?")[0])[1] or ".jpg"
    return temp_dir_for(provider) / (item_id + ext)


def thumb_path_for(provider, item_id, url):
    url_path = url.split("?")[0]
    ext = os.path.splitext(url_path)[1]
    if not ext:
        ext = ".jpg"  # Fallback
    return thumbs_dir_for(provider) / (item_id + ext)


def is_valid_image_file(path, min_size=64):
    """Cheap cache sanity check: non-trivial size and a known image signature."""
    try:
        path = Path(path)
        if not path.is_file() or path.stat().st_size < min_size:
            return False
        with open(path, "rb") as f:
            head = f.read(16)
    except OSError:
        return False
    if head.startswith(b"\xff\xd8\xff"):  # JPEG
        return True
    if head.startswith(b"\x89PNG\r\n\x1a\n"):  # PNG
        return True
    if head.startswith((b"GIF87a", b"GIF89a")):  # GIF
        return True
    if head.startswith(b"RIFF") and len(head) >= 12 and head[8:12] == b"WEBP":
        return True
    if head.startswith(b"BM"):  # BMP
        return True
    if len(head) >= 12 and head[4:8] == b"ftyp":  # AVIF/HEIF
        return True
    return False


def download_thumb(url, dest_path):
    """Download a thumbnail to dest_path atomically. Returns True on success."""
    if is_valid_image_file(dest_path):
        return True
    if dest_path.exists():
        try:
            dest_path.unlink()
        except OSError:
            pass

    part_path = dest_path.with_name(
        f"{dest_path.name}.{os.getpid()}.{threading.get_ident()}.part"
    )
    for attempt in range(3):
        try:
            r = requests.get(url, timeout=(5, 20))
            if r.status_code == 200 and r.content:
                with open(part_path, "wb") as f:
                    f.write(r.content)
                if is_valid_image_file(part_path):
                    part_path.replace(dest_path)
                    return True
        except Exception:
            pass
        finally:
            if part_path.exists():
                try:
                    part_path.unlink()
                except OSError:
                    pass
        if attempt < 2:
            time.sleep(0.5 * (2**attempt))
    return False


def download_thumbs_streaming(tasks):
    """Download (url, path, id) tasks concurrently, emitting one THUMB line per result."""

    def worker(task):
        thumb_url, thumb_path, item_id = task
        try:
            if download_thumb(thumb_url, thumb_path):
                emit(f"THUMB {item_id} ok {thumb_path}")
            else:
                emit(f"THUMB {item_id} fail")
        except Exception:
            # Guarantee exactly one THUMB line per task so no cell strands in "loading"
            emit(f"THUMB {item_id} fail")

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as executor:
        list(executor.map(worker, tasks))


def get_next_wallpaper_name(extension, hidden=False):
    if not WALLPAPER_DIR.exists():
        WALLPAPER_DIR.mkdir(parents=True, exist_ok=True)

    max_num = 0
    pattern = re.compile(r"^\.(\d+)\." if hidden else r"^(\d+)\.")

    for f in WALLPAPER_DIR.iterdir():
        if f.is_file():
            match = pattern.match(f.name)
            if match:
                num = int(match.group(1))
                if num > max_num:
                    max_num = num

    next_num = max_num + 1
    # Padding: pad to 3 digits when below 100 (e.g. 007.png), otherwise just the number.
    name = f"{next_num:03d}{extension}"
    return f".{name}" if hidden else name


def detect_extension(path):
    """Return an image extension for numbering from the file content (the file may have no suffix)."""
    try:
        mime = subprocess.run(
            ["file", "--mime-type", "-b", str(path)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except Exception:
        mime = ""

    ext_by_mime = {
        "image/jpeg": ".jpg",
        "image/png": ".png",
        "image/webp": ".webp",
        "image/gif": ".gif",
        "image/bmp": ".bmp",
        "image/svg+xml": ".svg",
    }
    if mime in ext_by_mime:
        return ext_by_mime[mime]

    suffix = os.path.splitext(str(path))[1]
    return suffix if suffix else ".png"


def save_wallpaper(source_path, hidden=False):
    """Copy a local image into the wallpaper collection with the next number as its name."""
    source = Path(source_path)
    if not source.is_file():
        print(f"Source file not found: {source}", file=sys.stderr)
        sys.exit(1)

    import shutil

    name = get_next_wallpaper_name(detect_extension(source), hidden)
    dest = WALLPAPER_DIR / name
    shutil.copy2(source, dest)
    print(str(dest))


def download_wallpaper(url, dest_path):
    dest_path = Path(dest_path)
    if is_valid_image_file(dest_path):
        return True
    if dest_path.exists():
        try:
            dest_path.unlink()
        except OSError:
            pass

    part_path = dest_path.with_name(
        f"{dest_path.name}.{os.getpid()}.{threading.get_ident()}.part"
    )
    try:
        r = requests.get(url, timeout=30, stream=True)
        r.raise_for_status()
        total = int(r.headers.get("Content-Length", 0) or 0)
        downloaded = 0
        last_reported = -1.0
        with open(part_path, "wb") as f:
            # Emitted only once a real network download starts; cache hits stay silent
            # so the UI can skip creating a progress popup for them.
            print("PROGRESS 0.0000", flush=True)
            for chunk in r.iter_content(chunk_size=8192):
                if not chunk:
                    continue
                f.write(chunk)
                if total > 0:
                    downloaded += len(chunk)
                    fraction = min(1.0, downloaded / total)
                    if fraction - last_reported >= 0.01 or fraction >= 1.0:
                        last_reported = fraction
                        print(f"PROGRESS {fraction:.4f}", flush=True)
        if not is_valid_image_file(part_path):
            raise ValueError("downloaded file is not a valid image")
        os.replace(part_path, dest_path)
        return True
    except Exception as e:
        if part_path.exists():
            try:
                part_path.unlink()
            except OSError:
                pass
        print(f"Error downloading {url}: {e}", file=sys.stderr)
        return False


def generic_download_command(provider, args):
    """Shared implementation for `<provider> download --url --id [--save]`."""
    ext = os.path.splitext(args.url.split("?")[0])[1]
    if not ext:
        ext = ".jpg"
    tmp_path = download_cache_path(provider, args.id, args.url)

    if args.save:
        name = get_next_wallpaper_name(ext)
        dest = WALLPAPER_DIR / name
        if is_valid_image_file(tmp_path):
            import shutil

            shutil.copy2(tmp_path, dest)
            print(str(dest))
        else:
            if tmp_path.exists():
                try:
                    tmp_path.unlink()
                except OSError:
                    pass
            if download_wallpaper(args.url, dest):
                print(str(dest))
            else:
                sys.exit(1)
    else:
        if download_wallpaper(args.url, tmp_path):
            print(str(tmp_path))
        else:
            sys.exit(1)


# ---------------------------------------------------------------------------
# Wallhaven provider
# ---------------------------------------------------------------------------

WALLHAVEN_API_URL = "https://wallhaven.cc/api/v1/search"


def wallhaven_resolve_thumbs(data):
    """Resolve local thumb paths and build the download task list."""
    tasks = []
    for wp in data.get("data", []):
        thumb_url = (
            wp.get("thumbs", {}).get("original")
            or wp.get("thumbs", {}).get("large")
            or wp.get("thumbs", {}).get("small")
        )
        if thumb_url:
            thumb_path = thumb_path_for("wallhaven", wp["id"], thumb_url)
            wp["local_thumb"] = str(thumb_path)
            wp["thumb_url"] = thumb_url
            tasks.append((thumb_url, thumb_path, wp["id"]))
        else:
            wp["local_thumb"] = ""
            wp["thumb_url"] = ""
        cache_path = download_cache_path("wallhaven", wp["id"], wp.get("path", ""))
        wp["local_download"] = str(cache_path)
        wp["downloaded"] = is_valid_image_file(cache_path)
    return tasks


def wallhaven_fetch(args):
    params = {
        "q": args.query,
        "categories": args.categories,
        "purity": args.purity,
        "sorting": args.sorting,
        "order": args.order,
        "toprange": args.toprange,
        "atleast": args.atleast,
        "ratios": args.ratios,
        "page": args.page,
        "apikey": args.apikey,
    }
    params = {k: v for k, v in params.items() if v}

    try:
        response = requests.get(WALLHAVEN_API_URL, params=params, timeout=10)
        response.raise_for_status()
        data = response.json()
    except Exception as e:
        emit("META " + json.dumps({"error": str(e)}))
        return

    # Metadata first so the grid can render immediately
    tasks = wallhaven_resolve_thumbs(data)
    emit("META " + json.dumps(data))

    # Then stream thumbnails as they complete
    download_thumbs_streaming(tasks)


def wallhaven_thumbs(args):
    try:
        items = json.loads(args.items)
    except Exception:
        return
    tasks = []
    for item in items:
        wp_id = item.get("id", "")
        thumb_url = item.get("url", "")
        if wp_id and thumb_url:
            tasks.append(
                (thumb_url, thumb_path_for("wallhaven", wp_id, thumb_url), wp_id)
            )
    download_thumbs_streaming(tasks)


def wallhaven_add_subparsers(sub):
    fetch_parser = sub.add_parser("fetch")
    fetch_parser.add_argument("--query", default="")
    fetch_parser.add_argument("--categories", default="111")
    fetch_parser.add_argument("--purity", default="100")
    fetch_parser.add_argument("--sorting", default="date_added")
    fetch_parser.add_argument("--order", default="desc")
    fetch_parser.add_argument("--toprange", default="1M")
    fetch_parser.add_argument("--atleast", default="")
    fetch_parser.add_argument("--ratios", default="")
    fetch_parser.add_argument("--page", type=int, default=1)
    fetch_parser.add_argument("--apikey", default="")
    fetch_parser.set_defaults(func=wallhaven_fetch)

    thumbs_parser = sub.add_parser("thumbs")
    thumbs_parser.add_argument("--items", required=True)
    thumbs_parser.set_defaults(func=wallhaven_thumbs)

    download_parser = sub.add_parser("download")
    download_parser.add_argument("--url", required=True)
    download_parser.add_argument("--id", required=True)
    download_parser.add_argument("--save", action="store_true")
    download_parser.set_defaults(
        func=lambda args: generic_download_command("wallhaven", args)
    )


# ---------------------------------------------------------------------------
# Unsplash provider
# ---------------------------------------------------------------------------

UNSPLASH_API_URL = "https://api.unsplash.com"
UNSPLASH_CONTENT_FILTER = "low"  # forced, per spec: never exposed as a flag


def unsplash_headers(apikey):
    return {
        "Authorization": f"Client-ID {apikey}",
        "Accept-Version": "v1",
    }


def unsplash_resolve_thumbs(photos):
    """photos: a list of Unsplash photo objects. Mutates them with local_thumb/thumb_url
    and returns the download task list, mirroring wallhaven_resolve_thumbs."""
    tasks = []
    for photo in photos:
        urls = photo.get("urls", {}) or {}
        thumb_url = urls.get("thumb") or urls.get("small")
        photo_id = photo.get("id", "")
        if thumb_url and photo_id:
            thumb_path = thumb_path_for("unsplash", photo_id, thumb_url)
            photo["local_thumb"] = str(thumb_path)
            photo["thumb_url"] = thumb_url
            tasks.append((thumb_url, thumb_path, photo_id))
        else:
            photo["local_thumb"] = ""
            photo["thumb_url"] = ""
        full_url = (
            urls.get("raw")
            or urls.get("full")
            or urls.get("regular")
            or urls.get("small")
            or ""
        )
        cache_path = download_cache_path("unsplash", photo_id, full_url)
        photo["local_download"] = str(cache_path)
        photo["downloaded"] = is_valid_image_file(cache_path)
    return tasks


def unsplash_request(path, params, apikey):
    params = {k: v for k, v in params.items() if v not in (None, "")}
    response = requests.get(
        f"{UNSPLASH_API_URL}{path}",
        params=params,
        headers=unsplash_headers(apikey),
        timeout=10,
    )
    response.raise_for_status()
    return response.json()


def unsplash_topics(args):
    try:
        data = unsplash_request(
            "/topics",
            {
                "page": args.page,
                "per_page": args.per_page,
                "order_by": args.order_by,
            },
            args.apikey,
        )
    except Exception as e:
        emit("META " + json.dumps({"error": str(e)}))
        return

    emit("META " + json.dumps({"data": data}))


def unsplash_topic_photos(args):
    try:
        photos = unsplash_request(
            f"/topics/{args.topic}/photos",
            {
                "page": args.page,
                "per_page": args.per_page,
                "order_by": args.order_by,
                "orientation": args.orientation,
            },
            args.apikey,
        )
    except Exception as e:
        emit("META " + json.dumps({"error": str(e)}))
        return

    tasks = unsplash_resolve_thumbs(photos)
    emit("META " + json.dumps({"data": photos}))
    download_thumbs_streaming(tasks)


def unsplash_fetch(args):
    """Search photos: the unsplash equivalent of wallhaven's `fetch`."""
    try:
        data = unsplash_request(
            "/search/photos",
            {
                "query": args.query,
                "page": args.page,
                "per_page": args.per_page,
                "order_by": args.order_by,
                "color": args.color,
                "orientation": args.orientation,
                "content_filter": UNSPLASH_CONTENT_FILTER,
            },
            args.apikey,
        )
    except Exception as e:
        emit("META " + json.dumps({"error": str(e)}))
        return

    photos = data.get("results", [])
    tasks = unsplash_resolve_thumbs(photos)
    emit("META " + json.dumps(data))
    download_thumbs_streaming(tasks)


def unsplash_thumbs(args):
    try:
        items = json.loads(args.items)
    except Exception:
        return
    tasks = []
    for item in items:
        item_id = item.get("id", "")
        thumb_url = item.get("url", "")
        if item_id and thumb_url:
            tasks.append(
                (thumb_url, thumb_path_for("unsplash", item_id, thumb_url), item_id)
            )
    download_thumbs_streaming(tasks)


def unsplash_add_subparsers(sub):
    topics_parser = sub.add_parser("topics")
    topics_parser.add_argument("--page", type=int, default=1)
    topics_parser.add_argument("--per_page", type=int, default=10)
    topics_parser.add_argument(
        "--order_by",
        default="position",
        choices=["featured", "latest", "oldest", "position"],
    )
    topics_parser.add_argument("--apikey", default="")
    topics_parser.set_defaults(func=unsplash_topics)

    topic_photos_parser = sub.add_parser("topic-photos")
    topic_photos_parser.add_argument("--topic", required=True, help="Topic id or slug")
    topic_photos_parser.add_argument("--page", type=int, default=1)
    topic_photos_parser.add_argument("--per_page", type=int, default=10)
    topic_photos_parser.add_argument(
        "--order_by", default="latest", choices=["latest", "oldest", "popular"]
    )
    topic_photos_parser.add_argument(
        "--orientation",
        default="landscape",
        choices=["landscape", "portrait", "squarish"],
    )
    topic_photos_parser.add_argument("--apikey", default="")
    topic_photos_parser.set_defaults(func=unsplash_topic_photos)

    fetch_parser = sub.add_parser("fetch")
    fetch_parser.add_argument("--query", required=True)
    fetch_parser.add_argument("--page", type=int, default=1)
    fetch_parser.add_argument("--per_page", type=int, default=10)
    fetch_parser.add_argument(
        "--order_by", default="relevant", choices=["relevant", "latest"]
    )
    fetch_parser.add_argument(
        "--color",
        default="",
        choices=[
            "",
            "black_and_white",
            "black",
            "white",
            "yellow",
            "orange",
            "red",
            "purple",
            "magenta",
            "green",
            "teal",
            "blue",
        ],
    )
    fetch_parser.add_argument(
        "--orientation",
        default="landscape",
        choices=["landscape", "portrait", "squarish"],
    )
    fetch_parser.add_argument("--apikey", default="")
    fetch_parser.set_defaults(func=unsplash_fetch)

    thumbs_parser = sub.add_parser("thumbs")
    thumbs_parser.add_argument("--items", required=True)
    thumbs_parser.set_defaults(func=unsplash_thumbs)

    download_parser = sub.add_parser("download")
    download_parser.add_argument("--url", required=True)
    download_parser.add_argument("--id", required=True)
    download_parser.add_argument("--save", action="store_true")
    download_parser.set_defaults(
        func=lambda args: generic_download_command("unsplash", args)
    )


# ---------------------------------------------------------------------------
# Bing provider
# ---------------------------------------------------------------------------

BING_API_URL = "https://www.bing.com/HPImageArchive.aspx"
BING_MARKET = "en-US"
BING_CACHE_DIR = CACHE_ROOT / "bing"
BING_HISTORY_FILE = BING_CACHE_DIR / "history.json"
BING_THUMBS_DIR = BING_CACHE_DIR / "thumbnails"


def bing_thumbs_dir():
    BING_THUMBS_DIR.mkdir(parents=True, exist_ok=True)
    return BING_THUMBS_DIR


def bing_thumb_path(item_id):
    return bing_thumbs_dir() / f"{item_id}.jpg"


def bing_thumb_url(image_url):
    if not image_url:
        return ""
    sep = "&" if "?" in image_url else "?"
    return f"{image_url}{sep}w=640&h=400&c=7"


def bing_parse_copyright(text):
    text = (text or "").strip()
    match = re.match(r"^(.*?)\s*\((©.*)\)\s*$", text)
    if match:
        return match.group(1).strip(), match.group(2).strip()
    return text, ""


def bing_normalize_image(img):
    startdate = str(img.get("startdate", "")).strip()
    if len(startdate) != 8 or not startdate.isdigit():
        return None
    date = f"{startdate[:4]}-{startdate[4:6]}-{startdate[6:8]}"
    fullstartdate = str(img.get("fullstartdate", "")).strip()
    if len(fullstartdate) != 12 or not fullstartdate.isdigit():
        fullstartdate = ""
    urlbase = img.get("urlbase") or ""
    image = ""
    if urlbase:
        image = "https://www.bing.com" + urlbase + "_UHD.jpg"
    else:
        raw = (img.get("url") or "").split("&")[0]
        match = re.match(r"^(/th\?id=.*?)_(?:UHD|\d+x\d+)\.jpg$", raw)
        if match:
            image = "https://www.bing.com" + match.group(1) + "_UHD.jpg"
    if not image:
        return None

    headline = (img.get("title") or "").strip()
    place, credit = bing_parse_copyright(img.get("copyright"))
    return {
        "id": date,
        "date": date,
        "title": place or headline or date,
        "headline": headline,
        "credit": credit,
        "image": image,
        "thumb_url": bing_thumb_url(image),
        "fullstartdate": fullstartdate,
    }


def bing_load_history():
    try:
        data = json.loads(BING_HISTORY_FILE.read_text(encoding="utf-8"))
    except Exception:
        return []
    if not isinstance(data, list):
        return []
    items = []
    for entry in data:
        if (
            not isinstance(entry, dict)
            or not entry.get("date")
            or not entry.get("image")
        ):
            continue
        items.append(
            {
                "id": entry.get("id") or entry["date"],
                "date": entry["date"],
                "title": entry.get("title") or entry["date"],
                "headline": entry.get("headline") or "",
                "credit": entry.get("credit") or "",
                "image": entry["image"],
                "thumb_url": entry.get("thumb_url") or bing_thumb_url(entry["image"]),
                "fullstartdate": entry.get("fullstartdate") or "",
            }
        )
    return items


def bing_save_history(items):
    BING_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    part_path = BING_HISTORY_FILE.with_suffix(".json.part")
    part_path.write_text(
        json.dumps(items, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    part_path.replace(BING_HISTORY_FILE)


def bing_fetch_page(idx):
    response = requests.get(
        BING_API_URL,
        params={"format": "js", "idx": idx, "n": 8, "mkt": BING_MARKET},
        timeout=(5, 15),
    )
    response.raise_for_status()
    data = response.json()
    images = data.get("images") or []
    return images if isinstance(images, list) else []


def bing_sync_history():
    existing = bing_load_history()
    feed_items = []
    errors = []
    for idx in (0, 8):
        try:
            images = bing_fetch_page(idx)
        except Exception as e:
            errors.append(str(e))
            continue
        for img in images:
            item = bing_normalize_image(img)
            if item:
                feed_items.append(item)

    by_date = {item["date"]: item for item in existing}
    seen_feed = set()
    for item in feed_items:
        # Earlier feed pages are fresher; keep their copy on page overlaps.
        if item["date"] not in seen_feed:
            seen_feed.add(item["date"])
            previous = by_date.get(item["date"])
            if (
                previous
                and not item.get("fullstartdate")
                and previous.get("fullstartdate")
            ):
                item["fullstartdate"] = previous["fullstartdate"]
            by_date[item["date"]] = item
    merged = sorted(by_date.values(), key=lambda item: item["date"], reverse=True)
    if feed_items:
        bing_save_history(merged)
    return merged, errors


def bing_emit_history(items, errors, download_missing_thumbs=False):
    public_items = []
    for item in items:
        thumb_path = bing_thumb_path(item["id"])
        public = dict(item)
        public["local_thumb"] = (
            str(thumb_path) if is_valid_image_file(thumb_path) else ""
        )
        cache_path = download_cache_path("bing", item["id"], item.get("image", ""))
        public["local_download"] = str(cache_path)
        public["downloaded"] = is_valid_image_file(cache_path)
        public_items.append(public)

    payload = {"items": public_items}
    if errors:
        payload["error"] = "; ".join(errors)
    emit("META " + json.dumps(payload, ensure_ascii=False))

    if not download_missing_thumbs:
        return

    tasks = []
    for item in items:
        thumb_path = bing_thumb_path(item["id"])
        if is_valid_image_file(thumb_path):
            continue
        thumb_url = item.get("thumb_url") or bing_thumb_url(item.get("image", ""))
        if thumb_url:
            tasks.append((thumb_url, thumb_path, item["id"]))
    if tasks:
        download_thumbs_streaming(tasks)


def bing_history_command(args):
    bing_emit_history(bing_load_history(), [], False)


def bing_fetch_command(args):
    merged, errors = bing_sync_history()
    bing_emit_history(merged, errors, True)


def bing_thumbs_command(args):
    try:
        items = json.loads(args.items)
    except Exception:
        return
    if not isinstance(items, list):
        return
    tasks = []
    for item in items:
        if not isinstance(item, dict):
            continue
        item_id = item.get("id", "")
        thumb_url = item.get("url", "")
        if (
            isinstance(item_id, str)
            and item_id
            and isinstance(thumb_url, str)
            and thumb_url
        ):
            tasks.append((thumb_url, bing_thumb_path(item_id), item_id))
    download_thumbs_streaming(tasks)


def bing_add_subparsers(sub):
    history_parser = sub.add_parser("history")
    history_parser.set_defaults(func=bing_history_command)

    fetch_parser = sub.add_parser("fetch")
    fetch_parser.set_defaults(func=bing_fetch_command)

    thumbs_parser = sub.add_parser("thumbs")
    thumbs_parser.add_argument("--items", required=True)
    thumbs_parser.set_defaults(func=bing_thumbs_command)

    download_parser = sub.add_parser("download")
    download_parser.add_argument("--url", required=True)
    download_parser.add_argument("--id", required=True)
    download_parser.add_argument("--save", action="store_true")
    download_parser.set_defaults(
        func=lambda args: generic_download_command("bing", args)
    )


# ---------------------------------------------------------------------------
# Top-level CLI: script.py <provider> <command> --args
# (+ top-level `save --source` shared by all providers)
# ---------------------------------------------------------------------------

PROVIDERS = {
    "wallhaven": wallhaven_add_subparsers,
    "unsplash": unsplash_add_subparsers,
    "bing": bing_add_subparsers,
}


def main():
    parser = argparse.ArgumentParser()
    provider_sub = parser.add_subparsers(dest="provider")

    for name, add_subparsers in PROVIDERS.items():
        provider_parser = provider_sub.add_parser(name)
        command_sub = provider_parser.add_subparsers(dest="command")
        add_subparsers(command_sub)

    save_parser = provider_sub.add_parser(
        "save", help="Copy a local image into the wallpaper collection"
    )
    save_parser.add_argument("--source", required=True)
    save_parser.add_argument("--hidden", action="store_true")
    save_parser.set_defaults(func=lambda args: save_wallpaper(args.source, args.hidden))

    args = parser.parse_args()

    if not args.provider:
        parser.print_help()
        return

    if args.provider == "save":
        if not hasattr(args, "func"):
            parser.print_help()
            return
        args.func(args)
        return

    if not getattr(args, "command", None):
        parser.parse_args([args.provider, "--help"])
        return

    if not hasattr(args, "func"):
        parser.print_help()
        return

    args.func(args)


if __name__ == "__main__":
    main()
