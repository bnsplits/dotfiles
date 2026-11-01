#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH=$(readlink -f "$0")
REPO_DIR=$(cd "$(dirname "$SCRIPT_PATH")" && pwd)

if [[ ${EUID:-$(id -u)} -eq 0 && -n ${SUDO_USER:-} && ${SUDO_USER} != "root" ]]; then
    exec sudo -u "$SUDO_USER" -H "$SCRIPT_PATH" "$@"
fi

TARGET_HOME=${HOME:?}
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="$REPO_DIR/backups/$STAMP"
SOURCE_HOME="/home/bnsplit"

TEMPLATE_FILES=(
    ".config/quickshell/greeter/greeter.sh"
    ".config/quickshell/greeter/hyprland.lua"
)

SCRIPTS=(
    "bnpkgi"
    "bnpkgr"
    "launch-geoclue"
    "qs-nothp"
    "recolor-adwaita"
    "select-wallpaper"
    "tmux-main"
    "todoist"
    "upscale-wallpaper"
    "wallwatch"
    "xdg-desktop-portal-wallpaper-hypr"
)

SOURCE_PATHS=(
    ".config/quickshell"
    ".config/hypr"
    ".config/bnchroma"
    ".config/kitty"
    ".config/ghostty"
    ".config/wezterm"
    ".config/cava"
    ".config/gtk-3.0"
    ".config/gtk-4.0"
    ".themes/custom-adw"
    ".icons/bn-adwaita"
)

for script in "${SCRIPTS[@]}"; do
    SOURCE_PATHS+=(".local/share/bnsplit/scripts/$script")
done

SOURCE_ROOT="$REPO_DIR"
if command -v git >/dev/null 2>&1; then
    if git_root=$(git -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null); then
        SOURCE_ROOT="$git_root"
    fi
fi
if [[ ! -d "$SOURCE_ROOT/.config" && -d "$TARGET_HOME/.config" ]]; then
    SOURCE_ROOT="$TARGET_HOME"
fi

say() {
    printf '%s\n' "$*"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

[[ -f "$REPO_DIR/assets/wallpaper.jpg" ]] || die "missing assets/wallpaper.jpg"
[[ -x "$REPO_DIR/bin/bnchroma" ]] || die "missing bin/bnchroma"
[[ -x "$REPO_DIR/bin/bnclip" ]] || die "missing bin/bnclip"

mkdir -p "$BACKUP_DIR"

backup_file() {
    local rel=$1
    local dest="$TARGET_HOME/$rel"

    if [[ -e "$dest" || -L "$dest" ]]; then
        mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
        cp -a "$dest" "$BACKUP_DIR/$rel"
    fi
}

install_file() {
    local src=$1
    local rel=$2
    local dest="$TARGET_HOME/$rel"

    if [[ "$src" -ef "$dest" ]]; then
        return 0
    fi

    backup_file "$rel"
    mkdir -p "$(dirname "$dest")"
    cp -a "$src" "$dest"
}

install_bin() {
    local name=$1
    local src="$REPO_DIR/bin/$name"
    local rel=".local/bin/$name"
    local dest="$TARGET_HOME/$rel"

    backup_file "$rel"
    mkdir -p "$(dirname "$dest")"
    install -m 755 "$src" "$dest"
}

for rel in "${SOURCE_PATHS[@]}"; do
    src="$SOURCE_ROOT/$rel"
    [[ -e "$src" ]] || continue

    while IFS= read -r -d '' file; do
        sub=${file#"$SOURCE_ROOT/"}
        install_file "$file" "$sub"
    done < <(
        find "$src" \( -type f -o -type l \) \
            ! -path '*/.trash/*' \
            ! -path '*/scripts/cache/*' \
            ! -path '*/__pycache__/*' \
            ! -path '*/store/settings.json' \
            ! -path '*/store/data.json' \
            ! -path '*/store/colors.json' \
            ! -name 'secrets.lua' \
            ! -path '*/hypr/hyprland/json/*.json' \
            ! -name '.qmlls.ini' \
            ! -path '*/greeter/.luarc.json' \
            ! -path '*/gtk-3.0/bookmarks' \
            ! -name 'flameshot.ini' \
            ! -name 'qt.colors' \
            ! -name 'example.template' \
            ! -name 'ghostty.new' \
            ! -name '*.bak' \
            ! -name '*.tmp' \
            ! -name '*.swp' \
            ! -name '*~' \
            -print0
    )
done

install_bin bnchroma
install_bin bnclip

escaped_home=$(printf '%s' "$TARGET_HOME" | sed 's/[&|\\]/\\&/g')
for rel in "${TEMPLATE_FILES[@]}"; do
    dest="$TARGET_HOME/$rel"
    if [[ -f "$dest" ]]; then
        sed -i "s|$SOURCE_HOME|$escaped_home|g" "$dest"
    fi
done

mkdir -p "$TARGET_HOME/.config/hypr/hyprland/lua" "$TARGET_HOME/.cache/bnsplit" "$TARGET_HOME/.config/quickshell/store"
if [[ ! -e "$TARGET_HOME/.config/hypr/hyprland/lua/secrets.lua" ]]; then
    cat > "$TARGET_HOME/.config/hypr/hyprland/lua/secrets.lua" <<'EOF'
-- Local secrets (git-ignored). Do not commit.
-- hl.env("TODOIST_TOKEN", "")
EOF
fi

if command -v gsettings >/dev/null 2>&1; then
    gsettings set org.gnome.desktop.interface gtk-theme 'custom-adw' || true
    gsettings set org.gnome.desktop.interface icon-theme 'bn-adwaita' || true
    gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark' || true
fi

if command -v gtk-update-icon-cache >/dev/null 2>&1 && [[ -d "$TARGET_HOME/.icons/bn-adwaita" ]]; then
    gtk-update-icon-cache -f -t "$TARGET_HOME/.icons/bn-adwaita" >/dev/null 2>&1 || true
fi

if ! "$TARGET_HOME/.local/bin/bnchroma" --path "$REPO_DIR/assets/wallpaper.jpg" --force; then
    printf 'warning: bnchroma failed; colors can be regenerated later.\n' >&2
fi

say ""
say "Installed into: $TARGET_HOME"
say "Backup: $BACKUP_DIR"
