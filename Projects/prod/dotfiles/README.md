<div align="center">
  <img src="https://github.com/BnSplits.png" width="180"/>
</div>

# Dotfiles

Personal visual-only dotfiles for Hyprland and Quickshell.

## Contents

- `.config/hypr` — Hyprland configuration
- `.config/quickshell` — Quickshell desktop shell
- `.config/bnchroma` — wallpaper-based color generation
- `.config/kitty`, `.config/ghostty`, `.config/wezterm`, `.config/cava` — terminal themes
- `.themes/custom-adw`, `.icons/bn-adwaita` — GTK theme and icons
- `.local/share/bnsplit/scripts` — ricing helper scripts
- `bin/` — `bnchroma` and `bnclip`
- `assets/` — default wallpaper

## Install

```sh
git clone https://github.com/bnsplits/dotfiles.git ~/Projects/prod/dotfiles
cd ~/Projects/prod/dotfiles
./Projects/prod/dotfiles/install.sh
```

Because the repo uses `$HOME` as its worktree in the live layout, the installer is tracked under `Projects/prod/dotfiles/`. In a fresh clone, run it from that path.

The installer backs up existing files to `backups/<timestamp>/` before copying anything. It supports both a fresh clone and the live layout, where the repo lives at `~/Projects/prod/dotfiles` and `$HOME` is the worktree. In the live layout, files already in place are skipped.

Dependencies are not installed automatically. Hyprland, Quickshell, the terminal emulators, fonts, and icon themes must already be available.

## Notes

- Only visual configuration is included. Shell, editor, and application settings are intentionally excluded.
- Hyprland JSON state files are not tracked. Missing files are created with defaults on first start.
- `secrets.lua` is created locally if missing and is not tracked.
- Colors are regenerated from `assets/wallpaper.jpg` during installation.

## Structure

```text
.config/        application and desktop configuration
.icons/         custom icon theme
.local/         ricing helper scripts
.themes/        custom GTK theme
assets/         wallpapers and static assets
bin/            standalone helper binaries
install.sh      installer
```
