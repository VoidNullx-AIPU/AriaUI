# main.py
# Project: AriaUI   ·   Run with:  python main.py   (from the AriaUI/ folder)
#
# PySide6 bridge exposing an existing aria2 JSON-RPC daemon to QML.
# All RPC polling runs in a background QThread so QML animations stay smooth.
#
# Structure:
#   DownloadModel — QML ListView model; smart-updates via dataChanged
#   Aria2Worker   — lives in a QThread; owns the RPC client
#   ThemeBridge   — exposes Theme.* colours to QML
#   Bridge        — single object exposed to QML; forwards to worker
#   main()        — wiring

import base64
import os
import shutil
import signal
import sys
from pathlib import Path

from PySide6.QtCore import (
    QAbstractListModel, QMetaObject, QModelIndex, QObject, Property,
    Qt, QThread, QTimer, Signal, Slot,
)
from PySide6.QtCore import QUrl
from PySide6.QtGui  import QColor, QDesktopServices, QFont, QGuiApplication
from PySide6.QtQml import QQmlApplicationEngine
from PySide6.QtQuickControls2 import QQuickStyle

from aria2_rpc import Aria2RPC, parse_torrent, infohash_from_magnet
from settings import (
    PROJECT_DIR, TORRENT_CACHE_DIR,
    load_config, save_config, ensure_dirs, build_rpc_url, url_to_path,
)


# ===========================================================================
# DownloadModel
# ===========================================================================

class DownloadModel(QAbstractListModel):
    """
    Rebuilds delegates only when the set of GIDs changes. Progress-only
    updates go through dataChanged() so RAM stays flat over long runs.
    """

    def __init__(self):
        super().__init__()
        self._downloads: list[dict] = []
        self._last_gids: tuple = ()

    def roleNames(self):
        return {
            Qt.UserRole + 1: b"gid",
            Qt.UserRole + 2: b"name",
            Qt.UserRole + 3: b"status",
            Qt.UserRole + 4: b"totalLength",
            Qt.UserRole + 5: b"completedLength",
            Qt.UserRole + 6: b"downloadSpeed",
            Qt.UserRole + 7: b"progress",
            Qt.UserRole + 8: b"dir",
        }

    def rowCount(self, parent=QModelIndex()):
        return len(self._downloads)

    def data(self, index, role=Qt.DisplayRole):
        if not index.isValid() or index.row() >= len(self._downloads):
            return None
        d = self._downloads[index.row()]
        if role == Qt.UserRole + 1:
            return d.get("gid", "")
        if role == Qt.UserRole + 2:
            name = d.get("name")
            if not name:
                files = d.get("files", [])
                name = files[0].get("path", "") if files else ""
            return name.replace("+", " ") if name else "Unknown"
        if role == Qt.UserRole + 3:
            return d.get("status", "")
        if role == Qt.UserRole + 4:
            return int(d.get("totalLength", 0))
        if role == Qt.UserRole + 5:
            return int(d.get("completedLength", 0))
        if role == Qt.UserRole + 6:
            return int(d.get("downloadSpeed", 0))
        if role == Qt.UserRole + 7:
            total = int(d.get("totalLength", 0))
            done  = int(d.get("completedLength", 0))
            return done / total if total > 0 else 0.0
        if role == Qt.UserRole + 8:
            return d.get("dir", "")
        return None

    @Slot(list)
    def update_downloads(self, downloads: list):
        new_gids = tuple(d.get("gid", "") for d in downloads)
        if new_gids != self._last_gids:
            self._last_gids = new_gids
            self.beginResetModel()
            self._downloads = downloads
            self.endResetModel()
        else:
            self._downloads = downloads
            if downloads:
                self.dataChanged.emit(
                    self.index(0, 0),
                    self.index(len(downloads) - 1, 0),
                    [],
                )


# ===========================================================================
# Aria2Worker — all RPC I/O happens in this thread
# ===========================================================================

class Aria2Worker(QObject):
    downloadsUpdated       = Signal(list)
    globalStatUpdated      = Signal(dict)
    metadataFetched        = Signal(dict)
    connectionStateChanged = Signal(bool, str)
    countsUpdated          = Signal(int, int, int)
    rpcError               = Signal(str)

    def __init__(self, config: dict):
        super().__init__()
        self._config = config
        self.rpc = Aria2RPC(
            build_rpc_url(config),
            config.get("rpc_secret", ""),
        )
        self._metadata_gids: dict[str, str] = {}       # active metadata fetches
        self._metadata_finished_gids: set = set()      # done, awaiting cleanup
        self._timer: QTimer | None = None
        self._last_connected: bool | None = None
        self._last_signature: tuple | None = None

    # ---- lifecycle ------------------------------------------------------

    @Slot()
    def start(self):
        self._timer = QTimer(self)
        self._timer.timeout.connect(self._poll)
        self._timer.start(1000)
        self._poll()

    @Slot()
    def stop(self):
        if self._timer:
            self._timer.stop()

    # ---- connection reporting ------------------------------------------

    def _report_connection(self, ok: bool, detail: str):
        if self._last_connected != ok:
            self._last_connected = ok
            print(f"[AriaUI] {'CONNECTED' if ok else 'DISCONNECTED'}: {detail}",
                  file=sys.stderr)
            self.connectionStateChanged.emit(ok, detail)

    # ---- polling --------------------------------------------------------

    def _poll(self):
        try:
            active  = self.rpc.tell_active()
            waiting = self.rpc.tell_waiting(0, 100)
            stopped = self.rpc.tell_stopped(0, 50)

            # Hide temporary metadata tasks (used only to fetch .torrent files)
            hidden = set(self._metadata_gids) | self._metadata_finished_gids
            def _visible(lst):
                return [d for d in lst if d.get("gid", "") not in hidden]

            active_v  = _visible(active)
            waiting_v = _visible(waiting)
            stopped_v = _visible(stopped)
            combined  = active_v + waiting_v + stopped_v

            sig = tuple((d.get("gid", ""), d.get("status", ""))
                        for d in combined)
            if sig != self._last_signature:
                self._last_signature = sig
                print(f"[AriaUI] downloads: "
                      f"{len(active_v)} active, {len(waiting_v)} waiting, "
                      f"{len(stopped_v)} stopped", file=sys.stderr)
                self.countsUpdated.emit(
                    len(active_v), len(waiting_v), len(stopped_v))

            self.downloadsUpdated.emit(combined)
            self.globalStatUpdated.emit(self.rpc.get_global_stat())
            self._report_connection(True, "Connected")
        except Exception as e:
            import traceback
            traceback.print_exc()
            self._report_connection(False, str(e))
            self.rpcError.emit(f"Polling error: {e}")
            return

        if self._metadata_gids or self._metadata_finished_gids:
            self._poll_metadata()

    def _poll_metadata(self):
        # 1) Poll active metadata fetches
        finished = []
        for gid, magnet in list(self._metadata_gids.items()):
            try:
                st = self.rpc.tell_status(gid, ["status"])
                if st.get("status") in ("complete", "error", "removed"):
                    finished.append((gid, magnet, st))
                    del self._metadata_gids[gid]
                    self._metadata_finished_gids.add(gid)
            except Exception:
                # GID not found → it's gone, treat as finished
                del self._metadata_gids[gid]
                self._metadata_finished_gids.add(gid)

        for gid, magnet, st in finished:
            self._handle_metadata_done(gid, magnet, st)

        # 2) Always try to clean up finished metadata tasks from aria2's list
        for gid in list(self._metadata_finished_gids):
            try:
                self.rpc.remove_download_result(gid)
            except Exception:
                pass                          # already gone — harmless
            self._metadata_finished_gids.discard(gid)

    def _handle_metadata_done(self, gid: str, magnet: str, status: dict):
        if status.get("status") == "error":
            self.rpcError.emit("Metadata fetch failed for magnet")
            return

        infohash = infohash_from_magnet(magnet)
        if not infohash:
            self.rpcError.emit("Could not extract infohash from magnet")
            return

        torrent_path = TORRENT_CACHE_DIR / f"{infohash}.torrent"
        if not torrent_path.exists():
            candidates = sorted(
                TORRENT_CACHE_DIR.glob("*.torrent"),
                key=lambda p: p.stat().st_mtime,
                reverse=True,
            )
            if candidates:
                torrent_path = candidates[0]
            else:
                self.rpcError.emit(f"Torrent file not found for {infohash}")
                return

        try:
            info = parse_torrent(torrent_path.read_bytes())
        except Exception as e:
            self.rpcError.emit(f"Failed to parse torrent: {e}")
            return

        self.metadataFetched.emit({
            "magnet":       magnet,
            "infohash":     infohash,
            "torrent_path": str(torrent_path),
            "name":         info["name"],
            "files":        info["files"],
        })
        # The metadata GID is added to _metadata_finished_gids in _poll_metadata
        # and cleaned up on the next poll tick.

    # ---- add actions ----------------------------------------------------

    @Slot(str, str)
    def add_uri(self, uri: str, directory: str):
        try:
            self.rpc.add_uri(uri, {"dir": directory})
        except Exception as e:
            self.rpcError.emit(f"addUri failed: {e}")

    @Slot(str, str, str)
    def add_torrent(self, torrent_path: str, select_file: str, directory: str):
        try:
            data = Path(torrent_path).read_bytes()
            b64  = base64.b64encode(data).decode()
            opts = {"dir": directory}
            if select_file:
                opts["select-file"] = select_file
            self.rpc.add_torrent(b64, opts)

            # Cache the .torrent so retry() can find it later
            try:
                info = parse_torrent(data)
                cache_path = TORRENT_CACHE_DIR / f"{info['info_hash']}.torrent"
                if not cache_path.exists():
                    cache_path.write_bytes(data)
            except Exception:
                pass
        except Exception as e:
            self.rpcError.emit(f"addTorrent failed: {e}")

    @Slot(str)
    def fetch_metadata(self, magnet: str):
        try:
            gid = self.rpc.add_uri(magnet, {
                "bt-metadata-only": "true",
                "bt-save-metadata": "true",
                "dir":              str(TORRENT_CACHE_DIR),
            })
            self._metadata_gids[gid] = magnet
        except Exception as e:
            self.rpcError.emit(f"fetchMetadata failed: {e}")

    # ---- per-download actions -------------------------------------------

    @Slot(str)
    def pause(self, gid: str):
        try:
            self.rpc.pause(gid)
        except Exception as e:
            self.rpcError.emit(f"pause({gid}) failed: {e}")

    @Slot(str)
    def resume(self, gid: str):
        try:
            self.rpc.unpause(gid)
        except Exception as e:
            self.rpcError.emit(f"resume({gid}) failed: {e}")

    @Slot(str)
    def remove(self, gid: str):
        """
        Remove from aria2c regardless of state.

        Picks the right call based on current status, then falls back through
        the other two if the task moved state mid-call. "Not found" errors
        are silently ignored (means a concurrent transition already cleared it).
        """
        # 1) Read current state (cheap, single RPC)
        status = ""
        try:
            status = self.rpc.tell_status(gid, ["status"]).get("status", "")
        except Exception:
            pass   # GID may have already vanished

        def _try(fn) -> bool:
            try:
                fn(gid)
                return True
            except Exception as e:
                msg = str(e).lower()
                if any(x in msg for x in
                       ("not found", "cannot find", "cannot be removed",
                        "already", "is not active", "is not paused")):
                    return False         # harmless — state already moved
                raise

        try:
            if status == "active":
                if _try(self.rpc.remove):
                    return
            elif status in ("waiting", "paused"):
                if _try(self.rpc.force_remove):
                    return
            else:
                if _try(self.rpc.remove_download_result):
                    return

            # Fallback chain: task moved state between tell_status and the call
            for fn in (self.rpc.remove,
                       self.rpc.force_remove,
                       self.rpc.remove_download_result):
                try:
                    if _try(fn):
                        return
                except Exception:
                    continue
            self.rpcError.emit(f"Could not remove {gid}")
        except Exception as e:
            self.rpcError.emit(f"remove({gid}) failed: {e}")

    @Slot(str)
    def retry(self, gid: str):
        """
        Re-add a stopped/errored download using its original URIs (HTTP)
        or its cached .torrent (Bittorrent), then clear the old result row.
        """
        try:
            st   = self.rpc.tell_status(gid)
            opts = self.rpc.get_option(gid)

            # Preserve original download options where relevant
            add_opts = {}
            for k in ("dir", "select-file", "out", "split",
                      "max-connection-per-server", "user-agent"):
                if k in opts:
                    add_opts[k] = opts[k]
            add_opts.setdefault("dir", self._config["default_dir"])

            if st.get("bittorrent"):
                infohash = st.get("infoHash", "")
                torrent_path = TORRENT_CACHE_DIR / f"{infohash}.torrent"
                if not torrent_path.exists():
                    self.rpcError.emit(
                        f"Cannot retry torrent — cached .torrent "
                        f"not found for {infohash}"
                    )
                    return
                data = torrent_path.read_bytes()
                b64  = base64.b64encode(data).decode()
                self.rpc.add_torrent(b64, add_opts)
            else:
                uris = []
                for f in st.get("files", []):
                    for u in f.get("uris", []):
                        uri = u.get("uri", "")
                        if uri:
                            uris.append(uri)
                if not uris:
                    self.rpcError.emit(f"No URIs to retry for {gid}")
                    return
                for uri in uris:
                    self.rpc.add_uri(uri, add_opts)

            # Clear the old stopped/error row so the new one doesn't duplicate
            try:
                self.rpc.remove_download_result(gid)
            except Exception:
                pass

            print(f"[AriaUI] retried {gid}", file=sys.stderr)
        except Exception as e:
            self.rpcError.emit(f"retry({gid}) failed: {e}")

    @Slot(str)
    def remove_with_files(self, gid: str):
        """
        Remove from aria2 AND delete every downloaded file + its .aria2
        control file. Called only after the user confirms in QML.
        """
        try:
            st     = self.rpc.tell_status(gid)
            status = st.get("status", "")
            files  = st.get("files", [])

            # 1) Remove from aria2
            if status in ("active", "waiting", "paused"):
                try:
                    self.rpc.force_remove(gid)
                except Exception:
                    try:
                        self.rpc.remove(gid)
                    except Exception:
                        pass
            try:
                self.rpc.remove_download_result(gid)
            except Exception:
                pass

            # 2) Delete files + control files
            deleted = 0
            for f in files:
                path = f.get("path", "")
                if not path:
                    continue
                for p in (path, path + ".aria2"):
                    if os.path.exists(p):
                        try:
                            if os.path.isdir(p):
                                shutil.rmtree(p, ignore_errors=True)
                            else:
                                os.remove(p)
                            deleted += 1
                        except Exception as e:
                            print(f"[AriaUI] delete failed for {p}: {e}",
                                  file=sys.stderr)

            print(f"[AriaUI] removed {gid} and deleted {deleted} item(s)",
                  file=sys.stderr)
        except Exception as e:
            self.rpcError.emit(f"removeWithFiles({gid}) failed: {e}")


# ===========================================================================
# ThemeBridge — unchanged
# ===========================================================================

class ThemeBridge(QObject):
    changed = Signal()

    def __init__(self, config: dict):
        super().__init__()
        self._config = config

    @Property(str, notify=changed)
    def mode(self):       return self._config.get("theme_mode", "dark")

    @Property(str, notify=changed)
    def accentName(self): return self._config.get("accent_name", "crimson")

    @Property(bool, notify=changed)
    def isDark(self):     return self.mode == "dark"

    @Property(QColor, notify=changed)
    def background(self):   return QColor("#0E0E11" if self.isDark else "#F6F7F9")
    @Property(QColor, notify=changed)
    def surface(self):      return QColor("#16161B" if self.isDark else "#FFFFFF")
    @Property(QColor, notify=changed)
    def surfaceHover(self): return QColor("#1E1E25" if self.isDark else "#F9FAFB")
    @Property(QColor, notify=changed)
    def surfaceActive(self):return QColor("#22222A" if self.isDark else "#F3F4F6")
    @Property(QColor, notify=changed)
    def border(self):       return QColor("#26262E" if self.isDark else "#E2E4E9")
    @Property(QColor, notify=changed)
    def borderHover(self):  return QColor("#35353F" if self.isDark else "#D1D5DB")

    @Property(QColor, notify=changed)
    def text(self):      return QColor("#F2F2F5" if self.isDark else "#18181B")
    @Property(QColor, notify=changed)
    def textMuted(self): return QColor("#9A9AA6" if self.isDark else "#6B7280")
    @Property(QColor, notify=changed)
    def textDim(self):   return QColor("#6B6B76" if self.isDark else "#9CA3AF")

    @Property(QColor, notify=changed)
    def accent(self):
        if self.accentName == "cobalt":
            return QColor("#3B82F6" if self.isDark else "#2563EB")
        return QColor("#E63946" if self.isDark else "#DC2626")
    @Property(QColor, notify=changed)
    def accentHover(self):
        if self.accentName == "cobalt":
            return QColor("#60A5FA" if self.isDark else "#1D4ED8")
        return QColor("#FF4D5A" if self.isDark else "#B91C1C")

    @Property(QColor, notify=changed)
    def success(self): return QColor("#22C55E" if self.isDark else "#16A34A")
    @Property(QColor, notify=changed)
    def warning(self): return QColor("#F59E0B" if self.isDark else "#D97706")
    @Property(QColor, notify=changed)
    def danger(self):  return QColor("#EF4444" if self.isDark else "#DC2626")

    @Property(int, constant=True)
    def radiusCard(self):  return 10
    @Property(int, constant=True)
    def radiusSmall(self): return 6
    @Property(int, constant=True)
    def radiusPill(self):  return 999
    @Property(int, constant=True)
    def animMs(self):      return 180

    @Slot(str)
    def setMode(self, m):
        if m not in ("dark", "light") or m == self.mode:
            return
        self._config["theme_mode"] = m
        save_config(self._config)
        self.changed.emit()

    @Slot(str)
    def setAccent(self, a):
        if a not in ("crimson", "cobalt") or a == self.accentName:
            return
        self._config["accent_name"] = a
        save_config(self._config)
        self.changed.emit()


# ===========================================================================
# Bridge — single object exposed to QML
# ===========================================================================

class Bridge(QObject):
    torrentFilesReady = Signal(dict)
    globalStatChanged = Signal(dict)
    connectionChanged = Signal(bool, str)
    countsChanged     = Signal(int, int, int)
    errorOccurred     = Signal(str)

    def __init__(self, config: dict):
        super().__init__()
        self._config = config
        self._model  = DownloadModel()
        self._worker: Aria2Worker | None = None
        self._thread: QThread | None = None
        self._start_worker()

    def _start_worker(self):
        self._thread = QThread()
        self._worker = Aria2Worker(self._config)
        self._worker.moveToThread(self._thread)

        self._thread.started.connect(self._worker.start)
        self._worker.downloadsUpdated.connect(self._model.update_downloads)
        self._worker.globalStatUpdated.connect(self.globalStatChanged)
        self._worker.connectionStateChanged.connect(self.connectionChanged)
        self._worker.countsUpdated.connect(self.countsChanged)
        self._worker.metadataFetched.connect(self.torrentFilesReady)
        self._worker.rpcError.connect(self.errorOccurred)
        self._thread.start()

    def _stop_worker(self):
        if not self._thread:
            return
        if self._worker:
            QMetaObject.invokeMethod(self._worker, "stop", Qt.QueuedConnection)
        self._thread.quit()
        self._thread.wait(3000)
        self._worker = None
        self._thread = None

    # ---- credentials ----------------------------------------------------

    @Slot(result=str)
    def rpcHost(self):   return self._config.get("rpc_host", "localhost")
    @Slot(result=int)
    def rpcPort(self):   return int(self._config.get("rpc_port", 1800))
    @Slot(result=str)
    def rpcSecret(self): return self._config.get("rpc_secret", "")
    @Slot(result=str)
    def rpcUrl(self):    return build_rpc_url(self._config)

    @Slot(str, str, str)
    def applyRpcConfig(self, host: str, port: str, secret: str):
        host = (host or "localhost").strip()
        try:
            port_num = int(str(port).strip())
            if not (1 <= port_num <= 65535):
                raise ValueError
        except (ValueError, TypeError):
            self.errorOccurred.emit(f"Invalid port: {port!r}")
            return
        self._config["rpc_host"]   = host
        self._config["rpc_port"]   = port_num
        self._config["rpc_secret"] = secret
        save_config(self._config)
        print(f"[AriaUI] RPC config updated → "
              f"http://{host}:{port_num}/jsonrpc  secret="
              f"{'<set>' if secret else '<empty>'}", file=sys.stderr)
        self._stop_worker()
        self._start_worker()

    # ---- model / settings ----------------------------------------------

    @property
    def downloadModel(self): return self._model

    @Slot(result=str)
    def defaultDir(self):    return self._config.get("default_dir", "")
    @Slot(result=list)
    def folderPresets(self): return self._config.get("folder_presets", [])

    @Slot(str)
    def setDefaultDir(self, directory_url: str):
        self._config["default_dir"] = url_to_path(directory_url)
        save_config(self._config)

    # ---- add actions ----------------------------------------------------

    @Slot(str, str)
    def addDownload(self, url: str, directory_url: str):
        directory = url_to_path(directory_url) or self._config["default_dir"]
        self._worker.add_uri(url, directory)

    @Slot(str)
    def prepareTorrentFile(self, file_url: str):
        file_path = url_to_path(file_url)
        try:
            info = parse_torrent(Path(file_path).read_bytes())
            self.torrentFilesReady.emit({
                "magnet":       "",
                "infohash":     info["info_hash"],
                "torrent_path": file_path,
                "name":         info["name"],
                "files":        info["files"],
            })
        except Exception as e:
            self.errorOccurred.emit(f"Failed to read torrent: {e}")

    @Slot(str)
    def prepareMagnet(self, magnet: str):
        self._worker.fetch_metadata(magnet)

    @Slot(str, str, str)
    def confirmTorrentAdd(self, torrent_url: str,
                          select_file: str, directory_url: str):
        torrent_path = url_to_path(torrent_url)
        directory    = url_to_path(directory_url) or self._config["default_dir"]
        self._worker.add_torrent(torrent_path, select_file, directory)

    # ---- per-download actions ------------------------------------------

    @Slot(str)
    def pause(self, gid: str):  self._worker.pause(gid)

    @Slot(str)
    def resume(self, gid: str): self._worker.resume(gid)

    @Slot(str)
    def remove(self, gid: str): self._worker.remove(gid)

    @Slot(str)
    def retry(self, gid: str):  self._worker.retry(gid)

    @Slot(str)
    def removeWithFiles(self, gid: str): self._worker.remove_with_files(gid)

    @Slot(str)
    def openFolder(self, path: str):
         if not path:
             return
         url = QUrl.fromLocalFile(path)
         if not QDesktopServices.openUrl(url):
             self.errorOccurred.emit(f"Cannot open folder: {path}")

# ===========================================================================
# Entry point
# ===========================================================================

def main():
    os.environ.setdefault("QT_QPA_PLATFORMTHEME", "xdgdesktopportal")
    os.environ.setdefault("QT_QUICK_CONTROLS_MATERIAL_VARIANT", "Dense")
    QQuickStyle.setStyle("Material")

    ensure_dirs()
    config = load_config()
    save_config(config)

    app = QGuiApplication(sys.argv)
    app.setFont(QFont("DejaVu Sans"))

    # Graceful Ctrl+C — quit the event loop (not raise KeyboardInterrupt)
    signal.signal(signal.SIGINT, lambda *_: app.quit())
    heartbeat = QTimer()
    heartbeat.start(100)
    heartbeat.timeout.connect(lambda: None)

    bridge       = Bridge(config)
    theme_bridge = ThemeBridge(config)
    engine       = QQmlApplicationEngine()

    engine.rootContext().setContextProperty("Theme",         theme_bridge)
    engine.rootContext().setContextProperty("bridge",        bridge)
    engine.rootContext().setContextProperty("downloadModel", bridge.downloadModel)
    engine.load(PROJECT_DIR / "Main.qml")

    if not engine.rootObjects():
        bridge._stop_worker()
        sys.exit(-1)

    app.aboutToQuit.connect(bridge._stop_worker)

    exit_code = app.exec()

    try:
        import shiboken6
        shiboken6.delete(engine)
    except Exception:
        engine.deleteLater()
        app.processEvents()

    sys.exit(exit_code)


if __name__ == "__main__":
    main()
