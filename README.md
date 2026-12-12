# AriaUI

> **Work in Progress (Alpha):** This project is under active development and is not a complete application yet. Core downloading, torrent file selection, folder routing, and theming work, while features like detailed piece maps, peer/tracker inspection, global speed limits, and tray integration are still planned.

A sleek, minimalist, hardware-accelerated desktop GUI for `aria2c`, built with **Python**, **PySide6**, and **QML**. Designed for Linux/Wayland setups with low memory overhead and zero bloated dependencies.

## Current Features

- **Connects to Existing `aria2c` Daemon:** Communicates over JSON-RPC (`http://localhost:6800/jsonrpc` or custom port/secret) without hijacking or stopping your background `aria2c` service.
- **Per-Download Destination Routing:** Choose a custom save folder on the fly via native XDG/Wayland folder dialogs, or use saved folder presets.
- **qBittorrent-Style Torrent File Selection:**
  - Built-in pure-Python bencode parser for local `.torrent` files.
  - Two-step metadata resolution for magnet links so you can select specific files before starting the download.
- **Right-Click Context Utilities:** Pause/Resume, Retry failed tasks, Open destination folder, Remove from list, and Remove + Delete files from disk.
- **Customizable Minimalist Theme:** Switch smoothly between Dark Mode (with Crimson Red or Cobalt Blue accents) and Light Mode, persisted locally.

## Planned / Upcoming

- Click-to-open download detail view (segmented piece/split bar, peers, trackers, and source links)
- Global download/upload speed limits & Pause All / Resume All controls
- One-click Clear Completed tasks
- System tray integration

## Requirements (Arch Linux)

Install dependencies directly via `pacman`—no `pip` virtual environments required:

```bash
sudo pacman -S python-pyside6 aria2
