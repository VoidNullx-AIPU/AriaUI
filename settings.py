# settings.py
# All persistent config + project-local paths for AriaUI.
#
# Everything is stored next to this file during development. When you're
# ready to install it system-wide, change the three path constants below
# (CONFIG_PATH, DOWNLOADS_DIR, TORRENT_CACHE_DIR) and you're done.

from pathlib import Path
from urllib.parse import urlparse, unquote
import json


# ---------------------------------------------------------------------------
# Project-local paths
# ---------------------------------------------------------------------------
PROJECT_DIR       = Path(__file__).parent.resolve()
CONFIG_PATH       = PROJECT_DIR / "config.json"
DOWNLOADS_DIR     = PROJECT_DIR / "downloads"
TORRENT_CACHE_DIR = PROJECT_DIR / ".torrent_cache"


# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
DEFAULT_HOST   = "localhost"
DEFAULT_PORT   = 1800          # aria2's stock RPC port is 6800 — 1800 is user's setup
DEFAULT_SECRET = ""

DEFAULT_CONFIG = {
    "rpc_host":       DEFAULT_HOST,
    "rpc_port":       DEFAULT_PORT,
    "rpc_secret":     DEFAULT_SECRET,
    "default_dir":    str(DOWNLOADS_DIR),
    "folder_presets": [
        str(DOWNLOADS_DIR),
        str(DOWNLOADS_DIR / "Movies"),
        str(DOWNLOADS_DIR / "ISOs"),
        str(DOWNLOADS_DIR / "Music"),
    ],
    # NEW — theme persistence
    "theme_mode":     "dark",       # "dark" | "light"
    "accent_name":    "crimson",    # "crimson" | "cobalt"
}


# ---------------------------------------------------------------------------
# Load / save
# ---------------------------------------------------------------------------
def _migrate(cfg: dict) -> dict:
    """Convert legacy `rpc_url` / `secret` keys to the new split form."""
    if "rpc_url" in cfg and "rpc_host" not in cfg:
        u = urlparse(cfg["rpc_url"])
        cfg.setdefault("rpc_host", u.hostname or DEFAULT_HOST)
        cfg.setdefault("rpc_port", u.port or DEFAULT_PORT)
    if "secret" in cfg and "rpc_secret" not in cfg:
        cfg.setdefault("rpc_secret", cfg.pop("secret"))
    return cfg


def load_config() -> dict:
    if CONFIG_PATH.exists():
        try:
            with open(CONFIG_PATH, "r", encoding="utf-8") as f:
                cfg = json.load(f)
            cfg = _migrate(cfg)
            for k, v in DEFAULT_CONFIG.items():
                cfg.setdefault(k, v)
            return cfg
        except Exception:
            pass
    return DEFAULT_CONFIG.copy()


def save_config(cfg: dict):
    CONFIG_PATH.parent.mkdir(parents=True, exist_ok=True)
    with open(CONFIG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)


def ensure_dirs():
    DOWNLOADS_DIR.mkdir(parents=True, exist_ok=True)
    TORRENT_CACHE_DIR.mkdir(parents=True, exist_ok=True)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def build_rpc_url(cfg: dict) -> str:
    """Compose `http://host:port/jsonrpc` from the split config fields."""
    host = (cfg.get("rpc_host") or DEFAULT_HOST).strip()
    try:
        port = int(cfg.get("rpc_port") or DEFAULT_PORT)
    except (ValueError, TypeError):
        port = DEFAULT_PORT
    return f"http://{host}:{port}/jsonrpc"


def url_to_path(u: str) -> str:
    """
    Convert a `file:///path/to/thing` URL (as emitted by QML FileDialog /
    FolderDialog) into a plain filesystem path. Plain paths pass through.
    """
    if not u:
        return ""
    if u.startswith("file://"):
        return unquote(urlparse(u).path)
    return u
