# aria2_rpc.py
# Pure-Python bencode parser + minimal aria2 JSON-RPC client.
# No external pip dependencies.
#
# Debug wire traffic with:  ARIA2GUI_DEBUG=1 python main.py

import base64
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request

DEBUG = os.environ.get("ARIA2GUI_DEBUG", "0") == "1"


# ---------------------------------------------------------------------------
# Bencode
# ---------------------------------------------------------------------------

def bdecode(data: bytes):
    def parse(pos):
        c = data[pos:pos + 1]
        if c == b'i':
            end = data.index(b'e', pos)
            return int(data[pos + 1:end]), end + 1
        elif c == b'l':
            pos += 1
            items = []
            while data[pos:pos + 1] != b'e':
                item, pos = parse(pos)
                items.append(item)
            return items, pos + 1
        elif c == b'd':
            pos += 1
            d = {}
            while data[pos:pos + 1] != b'e':
                key, pos = parse(pos)
                val, pos = parse(pos)
                d[key] = val
            return d, pos + 1
        elif c.isdigit():
            colon = data.index(b':', pos)
            length = int(data[pos:colon])
            start = colon + 1
            return data[start:start + length], start + length
        else:
            raise ValueError(f"Invalid bencode byte: {c!r}")
    result, _ = parse(0)
    return result


def bencode(obj) -> bytes:
    if isinstance(obj, int):
        return b'i' + str(obj).encode() + b'e'
    elif isinstance(obj, bytes):
        return str(len(obj)).encode() + b':' + obj
    elif isinstance(obj, str):
        return bencode(obj.encode())
    elif isinstance(obj, list):
        return b'l' + b''.join(bencode(i) for i in obj) + b'e'
    elif isinstance(obj, dict):
        items = sorted(obj.items())
        return b'd' + b''.join(bencode(k) + bencode(v) for k, v in items) + b'e'
    else:
        raise TypeError(f"Cannot bencode {type(obj)}")


def parse_torrent(torrent_data: bytes):
    decoded = bdecode(torrent_data)
    info = decoded[b'info']
    info_hash = hashlib.sha1(bencode(info)).hexdigest()

    files = []
    if b'files' in info:
        for idx, f in enumerate(info[b'files'], start=1):
            path = b'/'.join(f[b'path']).decode('utf-8', errors='replace')
            files.append({'index': idx, 'path': path, 'length': f[b'length']})
    else:
        files.append({
            'index': 1,
            'path': info[b'name'].decode('utf-8', errors='replace'),
            'length': info[b'length'],
        })

    return {
        'name': info[b'name'].decode('utf-8', errors='replace'),
        'info_hash': info_hash,
        'files': files,
    }


def infohash_from_magnet(magnet: str) -> str | None:
    m = re.search(r'urn:btih:([a-fA-F0-9]{40})', magnet)
    if m:
        return m.group(1).lower()
    m = re.search(r'urn:btih:([A-Za-z2-7]{32})', magnet)
    if m:
        raw = base64.b32decode(m.group(1).upper())
        return raw.hex()
    return None


# ---------------------------------------------------------------------------
# aria2 JSON-RPC client
# ---------------------------------------------------------------------------

class Aria2RPC:
    """
    Thin JSON-RPC client for an already-running aria2c daemon.

    The `token:SECRET` parameter is built ONCE in __init__ and stored on
    `self.token_param`. Every call prepends it as the first element of the
    JSON-RPC `params` array — that's what aria2 expects when started with
    `--rpc-secret`.

    If `secret == ""`, no token is sent at all (correct for daemons
    started without `--rpc-secret`).
    """

    TIMEOUT = 15

    def __init__(self, rpc_url: str, secret: str = "", debug: bool | None = None):
        url = (rpc_url or "").strip().rstrip("/")
        if not url.lower().endswith("/jsonrpc"):
            url += "/jsonrpc"
        self.rpc_url = url

        self.secret      = secret or ""
        self.token_param = f"token:{self.secret}" if self.secret else None

        self.debug = DEBUG if debug is None else debug
        if self.debug:
            shown = f"<set, {len(self.secret)} chars>" if self.secret else "<empty>"
            print(f"[RPC] endpoint={self.rpc_url}  secret={shown}", file=sys.stderr)

    # ------------------------------------------------------------------

    def _build_params(self, method_params: list) -> list:
        if self.token_param is not None:
            return [self.token_param] + list(method_params)
        return list(method_params)

    def _call(self, method: str, method_params: list):
        payload = json.dumps({
            "jsonrpc": "2.0",
            "id":      "aria2gui",
            "method":  method,
            "params":  self._build_params(method_params),
        }).encode("utf-8")

        if self.debug:
            print(f"[RPC →] {self.rpc_url}", file=sys.stderr)
            print(f"[RPC →] {payload.decode()}", file=sys.stderr)

        req = urllib.request.Request(
            url=self.rpc_url,
            data=payload,
            method="POST",
            headers={
                "Content-Type":   "application/json",
                "Content-Length": str(len(payload)),
                "Accept":         "application/json",
            },
        )

        try:
            with urllib.request.urlopen(req, timeout=self.TIMEOUT) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as e:
            try:
                body = e.read().decode("utf-8", errors="replace")
            except Exception:
                body = "<unreadable>"
            raise ConnectionError(
                f"HTTP {e.code} {e.reason}\n  sent: {payload.decode()}\n  got:  {body}"
            ) from e
        except urllib.error.URLError as e:
            raise ConnectionError(
                f"Cannot reach {self.rpc_url}: {e.reason}"
            ) from e

        if self.debug:
            print(f"[RPC ←] {raw}", file=sys.stderr)

        try:
            body = json.loads(raw)
        except json.JSONDecodeError as e:
            raise RuntimeError(f"Non-JSON response: {raw[:200]!r}") from e

        if isinstance(body, dict) and "error" in body:
            err = body["error"] or {}
            raise RuntimeError(
                f"aria2 error {err.get('code', '?')}: {err.get('message', 'unknown')}"
            )

        return body.get("result") if isinstance(body, dict) else body

    # ------------------------------------------------------------------
    # Methods
    # ------------------------------------------------------------------

    def ping(self) -> tuple[bool, str]:
        try:
            v = self._call("aria2.getVersion", [])
            ver = v.get("version", "?") if isinstance(v, dict) else "?"
            return True, f"aria2 {ver}"
        except Exception as e:
            return False, str(e)

    def add_uri(self, uri: str, options: dict | None = None) -> str:
        return self._call("aria2.addUri", [[uri], options or {}])

    def add_torrent(self, torrent_b64: str, options: dict | None = None) -> str:
        return self._call("aria2.addTorrent", [torrent_b64, [], options or {}])

    def tell_active(self)  -> list: return self._call("aria2.tellActive",  [])
    def tell_waiting(self, offset=0, num=100) -> list: return self._call("aria2.tellWaiting", [offset, num])
    def tell_stopped(self, offset=0, num=100) -> list: return self._call("aria2.tellStopped", [offset, num])
    def tell_status(self, gid: str, keys: list | None = None) -> dict:
        params: list = [gid]
        if keys:
            params.append(keys)
        return self._call("aria2.tellStatus", params)

    def get_option(self, gid: str) -> dict:
        return self._call("aria2.getOption", [gid])

    def force_remove(self, gid: str):
        return self._call("aria2.forceRemove", [gid])
    def get_global_stat(self)   -> dict: return self._call("aria2.getGlobalStat", [])

    def pause(self, gid: str):  return self._call("aria2.pause",  [gid])
    def unpause(self, gid: str): return self._call("aria2.unpause", [gid])
    def remove(self, gid: str): return self._call("aria2.remove", [gid])
    def remove_download_result(self, gid: str): return self._call("aria2.removeDownloadResult", [gid])
