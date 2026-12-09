#!/usr/bin/env python3
"""Omarchy Sync Mesh backend.

Every command prints a single JSON object to stdout. QML and tests both
speak this interface. Network git operations never prompt; they fail with
a message instead of hanging the panel.
"""
from __future__ import annotations

import argparse
import errno
import hashlib
import json
import os
import re
import shutil
import signal
import shlex
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

PLUGIN_ID = "lfdm85.omarchy-sync-mesh"
STATE_VERSION = 1
SESSION_FILE = ".sync-session"
MARKER_NAME = ".omarchy-config.json"
MARKER_FORMAT = "omarchy-config"
MAX_DIFF_LINES = 48
MAX_DIFF_BYTES = 12_000
# Network git operations (clone, fetch, push, and merges that download blobs
# in a partial clone) are not bounded by a fixed wall clock: a big theme repo
# on a slow link legitimately takes minutes. They are stopped only when they
# make no progress (no output and no bytes written) for NETWORK_STALL_SECONDS,
# with NETWORK_HARD_TIMEOUT as an absolute ceiling.
NETWORK_STALL_SECONDS = 90
NETWORK_HARD_TIMEOUT = 60 * 60
CLONE_TIMEOUT = NETWORK_HARD_TIMEOUT
FETCH_TIMEOUT = NETWORK_HARD_TIMEOUT
PUSH_TIMEOUT = NETWORK_HARD_TIMEOUT
MERGE_TIMEOUT = NETWORK_HARD_TIMEOUT
MAX_RESPONSE_BYTES = 5 * 1024 * 1024
MAX_SUBPROCESS_BYTES = 2 * 1024 * 1024
MAX_INVENTORY_FILES = 20_000
MAX_TEXT_FILE_BYTES = 2 * 1024 * 1024
MAX_URL_INPUT_BYTES = 64 * 1024
MIB = 1024 * 1024
# GitHub rejects any single file over 100 MB, so the per-file cap can be
# raised only up to this.
MAX_FILE_MIB_CEILING = 95
# Defaults for the user-adjustable limits (``settings`` command / panel).
DEFAULT_LIMITS = {
    # A single file larger than this is left out (and reported as left out).
    "max_file_mib": 50,
    # Bytes one apply/publish may copy (backup + installed files).
    "max_operation_mib": 4096,
    # On-disk budget for the managed clone *including* git history while git
    # writes into it from the remote, and for the checked-out files at rest.
    "max_clone_mib": 8192,
}
MAX_SYNC_FILE_BYTES = DEFAULT_LIMITS["max_file_mib"] * MIB
# Hard on-disk budget for the managed clone while git (clone/fetch/pull/merge/
# checkout) runs against an untrusted remote, and for the checked-out tree.
MAX_REPO_DISK_BYTES = DEFAULT_LIMITS["max_clone_mib"] * MIB
# Aggregate bytes one apply/publish may copy (backup + installed files), so the
# per-file cap cannot be multiplied by the inventory cap.
MAX_SYNC_TOTAL_BYTES = DEFAULT_LIMITS["max_operation_mib"] * MIB
# Free space that must remain on the destination disk after an apply/publish.
FREE_SPACE_MARGIN_BYTES = 256 * MIB
# Leftover temporary files git leaves behind when a transfer is interrupted.
GIT_GARBAGE_MIN_AGE_SECONDS = 120
BIG_FILE_THRESHOLD = "4m"

BIND_RE = re.compile(
    r"""o\.bind\(\s*"([^"]+)"\s*,\s*(?:nil|"([^"]*)")""",
    re.MULTILINE,
)
UNBIND_RE = re.compile(r"""hl\.unbind\(\s*"([^"]+)"\s*\)""")

SKIP_DIR_NAMES = {".git", "__pycache__", ".mypy_cache", ".pytest_cache", "node_modules"}
SKIP_FILE_NAMES = {".DS_Store"}
SKIP_NAME_RE = re.compile(r"\.bak(\.|$)")
PROTECTED_PLUGINS = {PLUGIN_ID}  # this plugin is excluded from sync so it does not self-report or overwrite itself
PLUGIN_VERSION = "1.4.0"
PACKAGE_RELS = ("packages/pacman.txt", "packages/aur.txt", "packages/flatpak.txt")

FILE_SUMMARIES = {
    "hypr/autostart.lua": "Autostart programs",
    "hypr/bindings.lua": "Keyboard shortcuts",
    "hypr/hyprexpo.lua": "Workspace overview",
    "hypr/hyprland.lua": "Workspaces and window rules",
    "hypr/hyprsunset.conf": "Night light",
    "hypr/input.lua": "Keyboard, mouse, and touchpad",
    "hypr/looknfeel.lua": "Gaps, borders, animations, opacity",
    "hypr/monitors.lua": "Display layout (machine-specific)",
    "hypr/xdph.conf": "Screen share / XDG portal",
    "omarchy/shell.json": "Bar layout, widgets, and idle lock",
    "omarchy/shell.toml": "Shell font and type scale",
    "omarchy/theme.name": "Selected Omarchy theme",
}

MACHINE_LOCAL_PATHS = {"hypr/monitors.lua"}
THEME_REL = "omarchy/theme.name"
AI_ROOTS = (".claude", ".codex", ".agents", ".gemini", ".hermes")
AI_DIRS = ("skills", "agents", "commands", "rules", "memories")


class SyncError(Exception):
    def __init__(self, message: str, extra: dict[str, Any] | None = None):
        super().__init__(message)
        self.extra = extra or {}


def home_relative(ctx: "Context", path: Path | str) -> str:
    """Show a path under the home folder as ~/..., which is shorter to read."""
    try:
        return "~/" + str(Path(path).relative_to(ctx.home))
    except ValueError:
        return str(path)


def human_bytes(n: int | float) -> str:
    value = float(n or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1024 or unit == "GB":
            if unit == "B":
                return f"{int(value)} B"
            return f"{value:.1f} {unit}" if value < 10 else f"{value:.0f} {unit}"
        value /= 1024
    return f"{value:.0f} GB"


# ---------------------------------------------------------------- progress
# Long operations report what they are doing on stderr, one line each, as
# "@@progress {json}". stdout stays a single JSON object for the result.
_PROGRESS_ENABLED = False
_last_progress = {"t": 0.0, "text": ""}


def progress(text: str, phase: str = "", force: bool = False) -> None:
    if not _PROGRESS_ENABLED:
        return
    now = time.monotonic()
    if not force and text == _last_progress["text"]:
        return
    if not force and now - _last_progress["t"] < 0.4:
        return
    _last_progress["t"] = now
    _last_progress["text"] = text
    try:
        sys.stderr.write("@@progress " + json.dumps({"phase": phase, "text": text}, ensure_ascii=False) + "\n")
        sys.stderr.flush()
    except (OSError, ValueError):
        pass


_GIT_PROGRESS_RE = re.compile(
    r"(Receiving objects|Resolving deltas|Writing objects|Compressing objects|Counting objects|"
    r"Updating files|Checking out files|Enumerating objects|remote: Counting objects|remote: Compressing objects)"
    r":\s+(\d+)%(?:\s*\(\d+/\d+\))?(?:,\s*([0-9.]+\s*[KMG]iB)(?:\s*\|\s*([0-9.]+\s*[KMG]iB/s))?)?"
)
_GIT_PHASE_WORDS = {
    "Receiving objects": "downloading",
    "Resolving deltas": "unpacking",
    "Writing objects": "uploading",
    "Compressing objects": "preparing",
    "Counting objects": "counting",
    "Enumerating objects": "counting",
    "remote: Counting objects": "the remote is counting",
    "remote: Compressing objects": "the remote is preparing",
    "Updating files": "writing files",
    "Checking out files": "writing files",
}


def describe_git_progress(label: str, chunk: str) -> str | None:
    """Turn git's \\r-separated progress output into one short human line."""
    last = None
    for m in _GIT_PROGRESS_RE.finditer(chunk):
        last = m
    if not last:
        return None
    word = _GIT_PHASE_WORDS.get(last.group(1), last.group(1).lower())
    text = f"{label}: {word} {last.group(2)}%"
    if last.group(3):
        text += f" · {last.group(3).replace('iB', 'B')}"
    if last.group(4):
        text += f" at {last.group(4).replace('iB', 'B')}"
    return text


# ---------------------------------------------------------------- settings
def settings_path(ctx: "Context") -> Path:
    return ctx.state_dir / "settings.json"


def load_limits(ctx: "Context") -> dict[str, int]:
    limits = dict(DEFAULT_LIMITS)
    try:
        raw = load_json(settings_path(ctx), default={}, within=ctx.state_dir)
    except Exception:  # noqa: BLE001 — a broken settings file must not break sync
        raw = {}
    if isinstance(raw, dict):
        for key in DEFAULT_LIMITS:
            value = raw.get(key)
            if isinstance(value, int) and not isinstance(value, bool) and value > 0:
                limits[key] = value
    limits["max_file_mib"] = min(limits["max_file_mib"], MAX_FILE_MIB_CEILING)
    return limits


def apply_limits(limits: dict[str, int]) -> None:
    global MAX_SYNC_FILE_BYTES, MAX_REPO_DISK_BYTES, MAX_SYNC_TOTAL_BYTES
    MAX_SYNC_FILE_BYTES = int(limits["max_file_mib"]) * MIB
    MAX_REPO_DISK_BYTES = int(limits["max_clone_mib"]) * MIB
    MAX_SYNC_TOTAL_BYTES = int(limits["max_operation_mib"]) * MIB


def current_limits() -> dict[str, int]:
    return {
        "max_file_mib": MAX_SYNC_FILE_BYTES // MIB,
        "max_operation_mib": MAX_SYNC_TOTAL_BYTES // MIB,
        "max_clone_mib": MAX_REPO_DISK_BYTES // MIB,
    }


def raise_limit_hint(key: str, suggested_mib: int) -> str:
    return (
        f"Press Raise limit in the panel, or run: "
        f"config_sync.py settings --set {key}={suggested_mib}"
    )


@dataclass
class Context:
    home: Path
    state_dir: Path
    default_clone: Path
    plugin_root: Path | None = None

    @classmethod
    def from_env(cls) -> "Context":
        home = Path(os.environ.get("HOME") or Path.home()).expanduser()
        data = Path(os.environ.get("XDG_DATA_HOME") or (home / ".local/share"))
        state_dir = data / "omarchy-sync-mesh"
        plugin_root = home / ".config" / "omarchy" / "plugins" / PLUGIN_ID
        if not plugin_root.is_dir():
            plugin_root = None
        return cls(home=home, state_dir=state_dir, default_clone=state_dir / "repo", plugin_root=plugin_root)

    @property
    def state_path(self) -> Path:
        return self.state_dir / "state.json"

    @property
    def config_hypr(self) -> Path:
        return self.home / ".config" / "hypr"

    @property
    def config_omarchy(self) -> Path:
        return self.home / ".config" / "omarchy"

    @property
    def config_plugins(self) -> Path:
        return self.config_omarchy / "plugins"

    @property
    def local_bin(self) -> Path:
        return self.home / ".local" / "bin"

    @property
    def theme_name_path(self) -> Path:
        return self.home / ".local" / "state" / "omarchy" / "current" / "theme.name"

    @property
    def user_themes(self) -> Path:
        return self.config_omarchy / "themes"

    @property
    def package_cache(self) -> Path:
        return self.state_dir / "packages"


def now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def ok(payload: dict[str, Any] | None = None) -> dict[str, Any]:
    out = {"ok": True}
    if payload:
        out.update(payload)
    return out


def fail(message: str, **extra: Any) -> dict[str, Any]:
    out = {"ok": False, "error": message}
    out.update(extra)
    return out


def ensure_parent(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)


def file_too_large(path: Path, max_bytes: int | None = None) -> bool:
    """True when a file exceeds the cap. Untrusted repo files feed the text
    parsers and previews; slurping them without a bound is a memory DoS."""
    if max_bytes is None:
        max_bytes = MAX_TEXT_FILE_BYTES
    try:
        return path.is_file() and path.stat().st_size > max_bytes
    except OSError:
        return False


def _open_bound(path: Path | str, max_bytes: int | None = None, within: Path | None = None) -> int | None:
    """Open a file with every trust property bound to the opened inode:
    O_NOFOLLOW refuses a symlink leaf at open time, S_ISREG and the size cap
    run via fstat on the descriptor, and (when `within` is given) the opened
    inode's canonical path is rechecked through /proc/self/fd. Nothing a
    concurrent writer swaps in between a stat and an open can redirect the
    read, inflate it past its cap, or escape containment. Returns None when
    the file is missing, a symlink, non-regular, oversized, or out of tree."""
    flags = (
        os.O_RDONLY
        | getattr(os, "O_CLOEXEC", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    try:
        fd = os.open(str(path), flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(errno.EINVAL, "not a regular file")
        if max_bytes is not None and st.st_size > max_bytes:
            raise OSError(errno.EFBIG, "exceeds size cap")
        if within is not None:
            proc_link = f"/proc/self/fd/{fd}"
            if not os.path.lexists(proc_link):
                # Containment was requested; without /proc we cannot prove it,
                # so refuse rather than silently skipping the check.
                raise OSError(errno.ENOSYS, "cannot verify containment without /proc")
            actual = Path(os.path.realpath(proc_link))
            if not actual.is_relative_to(within.resolve()):
                raise OSError(errno.EXDEV, "resolves outside the allowed root")
        return fd
    except OSError:
        os.close(fd)
        return None


def _read_fd_capped(fd: int, max_bytes: int) -> bytes | None:
    """Read at most max_bytes from fd; None when more data exists (covers a
    file that grows after the fstat size check)."""
    chunks: list[bytes] = []
    remaining = max_bytes + 1
    while remaining > 0:
        try:
            chunk = os.read(fd, min(65536, remaining))
        except OSError:
            return None
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    if remaining <= 0:
        return None
    return b"".join(chunks)


def _write_all(fd: int, data: bytes | memoryview) -> int:
    """Write the whole buffer to fd. POSIX permits short writes even to regular
    files, so a single os.write() may leave bytes unwritten; loop until every
    byte is out and fail on zero progress rather than installing a truncated
    file. (os.write already retries EINTR itself.) Returns bytes written."""
    view = memoryview(data)
    total = 0
    while total < len(view):
        n = os.write(fd, view[total:])
        if n <= 0:
            raise OSError(errno.EIO, "short write: no progress")
        total += n
    return total


class ByteBudget:
    """Running aggregate byte limit shared across the copies of one operation."""

    def __init__(self, limit: int, what: str) -> None:
        self.limit = limit
        self.what = what
        self.used = 0

    def consume(self, n: int) -> None:
        self.used += n
        if self.used > self.limit:
            limit_mib = self.limit // MIB
            raise SyncError(
                f"{self.what} stopped: it would copy more than the {limit_mib} MiB per-operation size limit. "
                "Nothing past this point was changed. Select fewer items, or "
                + raise_limit_hint("max_operation_mib", limit_mib * 2)
                + ".",
                extra={"limit": "max_operation_mib", "suggested_mib": limit_mib * 2},
            )


def _tree_disk_usage(root: Path, cap: int | None = None, skip_top: frozenset[str] = frozenset()) -> int:
    """Allocated bytes (st_blocks) under root without following symlinks —
    covers worktree files, loose objects, packs and their temp files alike.
    Stops early once `cap` is exceeded so a runaway tree is not fully walked.
    Names in skip_top are ignored directly under root (e.g. ".git" to measure
    only the checked-out files)."""
    total = 0
    stack = [str(root)]
    top = str(root)
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    if skip_top and current == top and entry.name in skip_top:
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    total += st.st_blocks * 512
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                    if cap is not None and total > cap:
                        return total
        except OSError:
            continue
    return total


def read_bytes_bound(path: Path, max_bytes: int | None = None, within: Path | None = None) -> bytes | None:
    cap = MAX_TEXT_FILE_BYTES if max_bytes is None else max_bytes
    fd = _open_bound(path, cap, within)
    if fd is None:
        return None
    try:
        return _read_fd_capped(fd, cap)
    finally:
        os.close(fd)


def read_text(path: Path, within: Path | None = None) -> str:
    data = read_bytes_bound(path, within=within)
    if data is None:
        return ""
    return data.decode("utf-8", errors="replace")


def _open_dir_bound(root: Path, rel_parent: Path, create: bool = True) -> int:
    """Open root/rel_parent as a directory descriptor whose canonical location
    is verified to sit inside root. The walk is descriptor-relative end to
    end: each component is opened with openat() from the previous descriptor
    and missing ones are created with mkdirat(), so not even directory
    creation traverses a symlinked parent by pathname. A component that is a
    symlink is followed, but the directory it lands on is containment-checked
    on the opened descriptor via /proc/self/fd at every hop — symlinks that
    stay inside root (dotfiles setups) pass, escapes are refused."""
    if any(part in ("..", "") for part in rel_parent.parts):
        raise SyncError(f"Refusing to write through unsafe path: {rel_parent}")
    root_resolved = root.resolve()
    flags = os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(str(root), flags)
    except OSError as exc:
        raise SyncError(f"Cannot open destination directory: {root}") from exc

    def verify(fd_: int) -> None:
        proc_link = f"/proc/self/fd/{fd_}"
        if not os.path.lexists(proc_link):
            raise SyncError("Cannot verify write containment without /proc; refusing to write.")
        actual = Path(os.path.realpath(proc_link))
        if not actual.is_relative_to(root_resolved):
            raise SyncError(f"Refusing to write into {root / rel_parent}: it resolves outside {root}")

    try:
        verify(fd)
        for part in rel_parent.parts:
            try:
                nxt = os.open(part, flags, dir_fd=fd)
            except OSError as exc:
                if exc.errno != errno.ENOENT or not create:
                    raise SyncError(f"Cannot open destination directory: {root / rel_parent}") from exc
                try:
                    os.mkdir(part, 0o755, dir_fd=fd)
                except FileExistsError:
                    pass
                except OSError as mk_exc:
                    raise SyncError(f"Cannot create destination directory: {root / rel_parent}") from mk_exc
                try:
                    nxt = os.open(part, flags, dir_fd=fd)
                except OSError as exc2:
                    raise SyncError(f"Cannot open destination directory: {root / rel_parent}") from exc2
            os.close(fd)
            fd = nxt
            verify(fd)
        return fd
    except Exception:
        os.close(fd)
        raise


def _replace_at(dir_fd: int, name: str, mode: int, write_body) -> None:
    """Create an exclusive temp file relative to an already-verified directory
    descriptor, let write_body(fd) fill it, then atomically rename it over
    `name` inside that same directory. rename never follows a symlink target,
    so a planted link named `name` is replaced, not traversed."""
    tmp_name = f".{name}.tmp-{os.getpid()}-{os.urandom(4).hex()}"
    open_flags = (
        os.O_WRONLY
        | os.O_CREAT
        | os.O_EXCL
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    tmp_fd = os.open(tmp_name, open_flags, 0o600, dir_fd=dir_fd)
    try:
        os.fchmod(tmp_fd, mode)
        write_body(tmp_fd)
        os.fsync(tmp_fd)
    except Exception:
        os.close(tmp_fd)
        try:
            os.unlink(tmp_name, dir_fd=dir_fd)
        except OSError:
            pass
        raise
    os.close(tmp_fd)
    try:
        os.replace(tmp_name, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
    except Exception:
        try:
            os.unlink(tmp_name, dir_fd=dir_fd)
        except OSError:
            pass
        raise


def _write_within(root: Path, dst: Path, mode: int, write_body) -> None:
    """Write dst atomically with its parent directory bound to root: the
    directory is opened and containment-verified first, and both the temp
    file and the final rename are dir_fd-relative to that descriptor."""
    try:
        rel = dst.relative_to(root)
    except ValueError as exc:
        raise SyncError(f"Refusing to write {dst}: outside {root}") from exc
    dir_fd = _open_dir_bound(root, rel.parent)
    try:
        _replace_at(dir_fd, rel.name, mode, write_body)
    finally:
        os.close(dir_fd)


def atomic_write_text(path: Path, content: str, mode: int = 0o600, within: Path | None = None) -> None:
    data = content.encode("utf-8")
    if within is not None:
        def body(fd: int) -> None:
            _write_all(fd, data)
        _write_within(within, path, mode, body)
        return
    ensure_parent(path)
    with tempfile.NamedTemporaryFile(
        dir=path.parent,
        prefix=f".{path.name}.tmp-",
        delete=False,
    ) as tmp:
        tmp_path = Path(tmp.name)
        try:
            os.chmod(tmp.fileno(), mode)
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
        except Exception:
            tmp.close()
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)
            raise
    os.replace(tmp_path, path)


def write_json(path: Path, data: Any, within: Path | None = None) -> None:
    content = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    atomic_write_text(path, content, mode=0o600, within=within)


def load_json(path: Path, default: Any = None, within: Path | None = None) -> Any:
    if not path.is_file() or path.is_symlink() or os.path.islink(path):
        return default
    data = read_bytes_bound(path, within=within)
    if data is None:
        return default
    try:
        return json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return default


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# Content hashes keyed by the identity of the inode they were read from
# (device, inode, size, mtime in ns). Themes with hundreds of MB of
# wallpapers are then hashed once, not on every refresh. Loaded from and
# saved to the state folder by main().
_HASH_CACHE: dict[str, str] = {}
_HASH_CACHE_DIRTY = [False]
HASH_CACHE_MAX_ENTRIES = 50_000


def load_hash_cache(ctx: "Context") -> None:
    data = load_json(ctx.state_dir / "hash-cache.json", default={}, within=ctx.state_dir)
    if isinstance(data, dict):
        _HASH_CACHE.update({str(k): str(v) for k, v in data.items() if isinstance(v, str) and len(v) == 64})


def save_hash_cache(ctx: "Context") -> None:
    if not _HASH_CACHE_DIRTY[0] or not ctx.state_dir.is_dir():
        return
    data = _HASH_CACHE
    if len(data) > HASH_CACHE_MAX_ENTRIES:
        data = dict(list(data.items())[-HASH_CACHE_MAX_ENTRIES:])
    try:
        write_json(ctx.state_dir / "hash-cache.json", data, within=ctx.state_dir)
    except (OSError, SyncError):
        pass


def sha256_file(path: Path, within: Path | None = None) -> str | None:
    fd = _open_bound(path, MAX_SYNC_FILE_BYTES, within)
    if fd is None:
        return None
    try:
        st = os.fstat(fd)
        cache_key = f"{st.st_dev}:{st.st_ino}:{st.st_size}:{st.st_mtime_ns}"
    except OSError:
        cache_key = ""
    if cache_key and cache_key in _HASH_CACHE:
        os.close(fd)
        return _HASH_CACHE[cache_key]
    h = hashlib.sha256()
    total = 0
    try:
        while True:
            chunk = os.read(fd, 1024 * 256)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_SYNC_FILE_BYTES:
                return None
            h.update(chunk)
    except OSError:
        return None
    finally:
        os.close(fd)
    digest = h.hexdigest()
    if cache_key:
        _HASH_CACHE[cache_key] = digest
        _HASH_CACHE_DIRTY[0] = True
    return digest


def canonical_shell_bytes(path: Path, within: Path | None = None) -> bytes | None:
    """Hash shell.json without this plugin's bar entry.

    Apply restores the tray widget after copying, so a naive hash would
    always look dirty. Stripping our own id keeps real bar edits visible.
    """
    if not path.is_file() or file_too_large(path):
        return None
    data = load_json(path, default=None, within=within)
    if not isinstance(data, dict):
        return read_bytes_bound(path, within=within)
    bar = data.get("bar")
    if isinstance(bar, dict):
        layout = bar.get("layout")
        if isinstance(layout, dict):
            for section, entries in list(layout.items()):
                if not isinstance(entries, list):
                    continue
                layout[section] = [
                    entry
                    for entry in entries
                    if (entry.get("id") if isinstance(entry, dict) else entry) != PLUGIN_ID
                ]
    return json.dumps(data, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def file_hash(path: Path, rel: str, within: Path | None = None) -> str | None:
    if rel == "omarchy/shell.json":
        data = canonical_shell_bytes(path, within=within)
        return sha256_bytes(data) if data is not None else None
    return sha256_file(path, within=within)


def is_skipped_file(name: str) -> bool:
    return name in SKIP_FILE_NAMES or bool(SKIP_NAME_RE.search(name))


def validate_safe_rel_path(rel: str) -> bool:
    if not rel or not isinstance(rel, str):
        return False
    rel = rel.strip()
    if not rel or rel.startswith("/") or rel.startswith("\\") or rel.startswith("-"):
        return False
    parts = Path(rel).parts
    if ".." in parts or "." in parts or "~" in parts:
        return False
    return not any(":" in p or "\0" in p or "\n" in p for p in parts)


def normalize_source(raw: str) -> tuple[str, str]:
    src = (raw or "").strip()
    if not src or src.startswith("-") or "\0" in src or "\n" in src:
        raise SyncError("Paste a git URL or a local path to your Omarchy config repo.")
    if src.startswith("git@") or src.startswith("ssh://") or src.startswith("file://"):
        return "url", src
    if src.startswith("http://") or src.startswith("https://"):
        return "url", src
    if src.startswith("github.com/") or src.startswith("gitlab.com/") or src.startswith("codeberg.org/"):
        return "url", "https://" + src
    if re.fullmatch(r"[\w.-]+/[\w.-]+", src) and not src.startswith("-"):
        return "url", f"https://github.com/{src}.git"
    path = Path(os.path.expanduser(src)).resolve()
    if path.exists() and not str(path).startswith("-"):
        return "path", str(path)
    raise SyncError(
        f"Not a local path, and not a git URL: {sanitize_url(src)}. "
        "Use https://github.com/you/omarchy-config.git or ~/Github/omarchy-config."
    )


def git_env() -> dict[str, str]:
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_ASKPASS"] = env.get("GIT_ASKPASS") or "true"
    env.setdefault("GIT_SSH_COMMAND", "ssh -oBatchMode=yes")
    return env


class GitStalled(subprocess.TimeoutExpired):
    """A network operation made no progress for its stall window."""


def _drain_capped(
    pipe: Any,
    sink: list[bytes],
    max_bytes: int,
    overflow: threading.Event,
    activity: list[float] | None = None,
    on_chunk: Any = None,
) -> None:
    """Read a child pipe to EOF, keeping at most max_bytes and flagging overflow.

    Draining continues past the cap (discarding) so the child never blocks on a
    full pipe; the overflow flag lets the parent kill the process group instead.
    Every chunk counts as activity for the stall timeout, and on_chunk sees it
    (used to turn git's progress meter into panel progress)."""
    kept = 0
    total = 0
    try:
        while True:
            chunk = pipe.read1(65536) if hasattr(pipe, "read1") else pipe.read(65536)
            if not chunk:
                return
            if activity is not None:
                activity[0] = time.monotonic()
            if on_chunk is not None:
                try:
                    on_chunk(chunk)
                except Exception:  # noqa: BLE001 — progress must never break the drain
                    pass
            total += len(chunk)
            if kept < max_bytes:
                take = chunk[: max_bytes - kept]
                sink.append(take)
                kept += len(take)
            if total > max_bytes:
                overflow.set()
    except (OSError, ValueError):
        pass


def run_bounded(
    cmd: list[str],
    *,
    input: str | None = None,
    env: dict[str, str] | None = None,
    cwd: str | None = None,
    timeout: float = 30,
    max_bytes: int = MAX_SUBPROCESS_BYTES,
    disk_root: Path | None = None,
    max_disk_bytes: int | None = None,
    stall_timeout: float | None = None,
    on_stderr: Any = None,
    on_disk: Any = None,
) -> subprocess.CompletedProcess[str]:
    """subprocess.run(capture_output=True) with the byte cap enforced WHILE the
    child (git on an untrusted remote, hyprctl, omarchy-shell) is running, not
    after it exits: output streams through capped drain threads, nothing is
    spooled to disk, and a child that exceeds its output budget has its whole
    process group killed immediately instead of running until the timeout.

    With disk_root/max_disk_bytes, the tree's allocated size is also sampled
    while the child runs (packs, loose objects, worktree files and anything a
    helper descendant writes there) and the process group is killed the moment
    it exceeds the budget; a final check after exit makes the bound hard even
    for a child that finished between two samples.

    With stall_timeout, the child is stopped (GitStalled) only when it has
    produced no output and grown nothing on disk for that many seconds; the
    plain timeout stays an absolute ceiling."""
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        cwd=cwd,
        start_new_session=True,
    )

    def kill_group() -> None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            proc.kill()

    overflow = threading.Event()
    out_chunks: list[bytes] = []
    err_chunks: list[bytes] = []
    activity = [time.monotonic()]
    readers = [
        threading.Thread(
            target=_drain_capped, args=(proc.stdout, out_chunks, max_bytes, overflow, activity), daemon=True
        ),
        threading.Thread(
            target=_drain_capped,
            args=(proc.stderr, err_chunks, max_bytes, overflow, activity, on_stderr),
            daemon=True,
        ),
    ]
    for t in readers:
        t.start()
    if input is not None and proc.stdin is not None:
        try:
            proc.stdin.write(input.encode("utf-8"))
            proc.stdin.close()
        except (BrokenPipeError, OSError):
            pass

    disk_overflow = threading.Event()
    watcher_done = threading.Event()
    watcher: threading.Thread | None = None
    if disk_root is not None and max_disk_bytes is not None:
        def watch_disk() -> None:
            last = -1
            while not watcher_done.is_set():
                used = _tree_disk_usage(disk_root, max_disk_bytes)
                if used > max_disk_bytes:
                    disk_overflow.set()
                    return
                if used != last:
                    # Bytes landing on disk (a partial-clone blob download, a
                    # checkout) count as progress for the stall timeout.
                    if last >= 0:
                        activity[0] = time.monotonic()
                        if on_disk is not None:
                            try:
                                on_disk(used)
                            except Exception:  # noqa: BLE001
                                pass
                    last = used
                watcher_done.wait(0.25)

        watcher = threading.Thread(target=watch_disk, daemon=True)
        watcher.start()

    def close_pipes() -> None:
        for pipe in (proc.stdout, proc.stderr, proc.stdin):
            try:
                if pipe is not None:
                    pipe.close()
            except OSError:
                pass

    deadline = time.monotonic() + timeout
    truncated = False
    disk_exceeded = False
    try:
        while True:
            try:
                proc.wait(timeout=0.05)
                break
            except subprocess.TimeoutExpired:
                pass
            if overflow.is_set() or disk_overflow.is_set():
                truncated = overflow.is_set()
                disk_exceeded = disk_overflow.is_set()
                kill_group()
                proc.wait()
                break
            now = time.monotonic()
            stalled = stall_timeout is not None and now - activity[0] >= stall_timeout
            if now >= deadline or stalled:
                kill_group()
                proc.wait()
                for t in readers:
                    t.join(timeout=2)
                close_pipes()
                if stalled:
                    raise GitStalled(cmd, stall_timeout)
                raise subprocess.TimeoutExpired(cmd, timeout)
    finally:
        watcher_done.set()
        if watcher is not None:
            watcher.join(timeout=5)
    for t in readers:
        t.join(timeout=5)
    close_pipes()
    returncode = proc.returncode
    if disk_root is not None and max_disk_bytes is not None and not disk_exceeded:
        if _tree_disk_usage(disk_root, max_disk_bytes) > max_disk_bytes:
            disk_exceeded = True
    out = b"".join(out_chunks).decode("utf-8", errors="replace")
    err = b"".join(err_chunks).decode("utf-8", errors="replace")
    if truncated:
        err = (err + "\n[output truncated: process exceeded its output limit and was stopped]").strip()
    if disk_exceeded:
        limit_mib = (max_disk_bytes or 0) // (1024 * 1024)
        err = (err + f"\n[repository exceeded its {limit_mib} MiB on-disk budget and was stopped]").strip()
        if returncode == 0:
            returncode = 1
    return subprocess.CompletedProcess(cmd, returncode, out, err)


_GIT_ACTION_WORDS = {
    "clone": "Downloading the config repo",
    "fetch": "Checking your config repo for updates",
    "push": "Uploading to your config repo",
    "merge": "Bringing in repo updates",
    "pull": "Bringing in repo updates",
    "checkout": "Writing repo files",
}


def _git_verb(args: list[str]) -> str:
    for a in args:
        if not a.startswith("-") and a not in {"credential.helper"} and "=" not in a:
            return a
    return args[0] if args else "git"


def run_git(
    repo: Path | None,
    args: list[str],
    timeout: int = 30,
    check: bool = False,
    cwd: Path | None = None,
    disk_root: Path | None = None,
    network: bool = False,
) -> subprocess.CompletedProcess[str]:
    """disk_root enables the on-disk budget for operations that can grow the
    clone from untrusted data (clone, fetch, pull, merge, checkout).

    network=True marks an operation that talks to the remote (or may, like a
    merge in a partial clone): it reports progress and is stopped only when
    it stalls, not after a fixed number of seconds."""
    cmd = ["git"]
    if repo is not None:
        cmd += ["-C", str(repo)]
    # Wallpapers and videos neither compress nor delta well; without this git
    # spends minutes trying to delta-compress every big file on each push.
    cmd += ["-c", f"core.bigFileThreshold={BIG_FILE_THRESHOLD}"]
    cmd += args
    verb = _git_verb(args)
    label = _GIT_ACTION_WORDS.get(verb, f"git {verb}")
    on_stderr = None
    on_disk = None
    if network:
        progress(label + "…", phase=verb, force=True)
        last_meter = [0.0]

        def on_stderr(chunk: bytes) -> None:
            line = describe_git_progress(label, chunk.decode("utf-8", errors="replace"))
            if line:
                last_meter[0] = time.monotonic()
                progress(line, phase=verb)

        def on_disk(used: int) -> None:
            # Git is quiet while a partial clone pulls file contents; show
            # the bytes arriving instead of a frozen percentage.
            if time.monotonic() - last_meter[0] > 2:
                progress(f"{label}: {human_bytes(used)} on disk so far", phase=verb)

    try:
        result = run_bounded(
            cmd,
            timeout=timeout,
            env=git_env(),
            cwd=str(cwd) if cwd else None,
            disk_root=disk_root,
            max_disk_bytes=MAX_REPO_DISK_BYTES if disk_root is not None else None,
            stall_timeout=NETWORK_STALL_SECONDS if network else None,
            on_stderr=on_stderr,
            on_disk=on_disk,
        )
    except GitStalled as exc:
        if disk_root is not None:
            clean_git_garbage(disk_root, min_age=0)
        raise SyncError(
            f"{label} stopped: nothing arrived from the remote for {NETWORK_STALL_SECONDS} seconds. "
            "Check the network connection, then press Retry. Partial downloads were cleaned up.",
            extra={"retryable": True, "stalled": verb},
        ) from exc
    except subprocess.TimeoutExpired as exc:
        if disk_root is not None:
            clean_git_garbage(disk_root, min_age=0)
        took = f"{int(timeout)} seconds" if timeout < 120 else f"{int(timeout // 60)} minutes"
        raise SyncError(
            f"{label} was still running after {took} and was stopped. Press Retry to try again.",
            extra={"retryable": True},
        ) from exc
    if disk_root is not None and "on-disk budget" in (result.stderr or ""):
        clean_git_garbage(disk_root, min_age=0)
    if check and result.returncode != 0:
        raise SyncError(git_error_message(args, result))
    return result


def _clean_paths(paths: list[Path], min_age: float) -> int:
    freed = 0
    now = time.time()
    for path in paths:
        try:
            st = path.lstat()
        except OSError:
            continue
        if min_age and now - st.st_mtime < min_age:
            continue
        try:
            if stat.S_ISDIR(st.st_mode):
                size = _tree_disk_usage(path)
                shutil.rmtree(path, ignore_errors=True)
            else:
                size = st.st_blocks * 512
                path.unlink()
            freed += size
        except OSError:
            continue
    return freed


def clean_git_garbage(repo: Path, min_age: float = GIT_GARBAGE_MIN_AGE_SECONDS) -> int:
    """Remove what an interrupted git transfer leaves behind: temporary packs
    and indexes (tmp_pack_*, tmp_idx_*, tmp_rev_*), quarantine directories
    (incoming-*), and stale lock files that would make the next git command
    fail with "File exists". Returns the bytes freed. Callers hold the Sync
    Mesh lock, so no git process of ours is running concurrently; min_age
    keeps a user's own concurrent git command in a self-managed clone safe."""
    git_dir = repo / ".git"
    if not git_dir.is_dir() or git_dir.is_symlink():
        return 0
    objects = git_dir / "objects"
    candidates: list[Path] = []
    pack = objects / "pack"
    if pack.is_dir() and not pack.is_symlink():
        candidates += [p for p in pack.iterdir() if p.name.startswith(("tmp_pack_", "tmp_idx_", "tmp_rev_", ".tmp-"))]
    if objects.is_dir() and not objects.is_symlink():
        candidates += [p for p in objects.iterdir() if p.name.startswith(("incoming-", "tmp_obj_"))]
    for name in ("index.lock", "HEAD.lock", "ORIG_HEAD.lock", "FETCH_HEAD.lock", "packed-refs.lock", "shallow.lock", "config.lock"):
        candidates.append(git_dir / name)
    refs = git_dir / "refs"
    if refs.is_dir() and not refs.is_symlink():
        for dirpath, dirnames, filenames in os.walk(refs, followlinks=False):
            candidates += [Path(dirpath) / f for f in filenames if f.endswith(".lock")]
    return _clean_paths(candidates, min_age)


_URL_CREDENTIALS_RE = re.compile(r"^(https?://)([^/@]+)@(.+)$")
_CRLF_NUL_RE = re.compile(r"[\r\n\x00]")


def _write_credential_store(path: Path, protocol: str, host: str, username: str, secret: str) -> None:
    """Write the git-credential-store file ourselves through a verified
    descriptor: the secret never enters a subprocess, O_NOFOLLOW blocks a
    raced-in symlink, O_NONBLOCK keeps a raced-in FIFO from blocking the open,
    and the S_ISREG check runs on the opened descriptor itself (fstat), so no
    pathname race between a stat and the open can redirect the write."""
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(path), flags, 0o600)
    except OSError as exc:
        raise SyncError("Refusing to write git credentials: unsafe credential store path.") from exc
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise SyncError("Refusing to write git credentials: credential store is not a regular file.")
        os.fchmod(fd, 0o600)
        line = (
            f"{protocol}://{urllib.parse.quote(username, safe='')}:"
            f"{urllib.parse.quote(secret, safe='')}@{host}\n"
        )
        os.ftruncate(fd, 0)
        _write_all(fd, line.encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)


def prepare_git_credentials(ctx: Context, url: str) -> tuple[str, Path | None]:
    """Strip HTTP(S) credentials embedded in a git URL before it ever becomes a
    git child-process argument. The credential is stashed in a 0600 git
    credential-store file instead, so git authenticates via credential.helper
    rather than argv, .git/config, or our own state/UI carrying the secret."""
    match = _URL_CREDENTIALS_RE.match(url)
    if not match:
        return url, None
    scheme, userinfo, rest = match.groups()
    username, _, secret = userinfo.partition(":")
    username = urllib.parse.unquote(username)
    secret = urllib.parse.unquote(secret) if secret else "x-oauth-basic"
    host = rest.split("/", 1)[0]
    protocol = scheme.split("://", 1)[0]
    # Percent-decoding can smuggle CR/LF into the line-based store format and
    # git's credential protocol; reject it rather than let it inject fields.
    if any(_CRLF_NUL_RE.search(v) for v in (username, secret, host)):
        raise SyncError("Git URL contains invalid characters in its credentials.")
    clean_url = f"{scheme}{rest}"
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    cred_file = ctx.state_dir / ".git-credentials"
    _write_credential_store(cred_file, protocol, host, username, secret)
    return clean_url, cred_file


def _cred_helper_value(cred_file: Path) -> str:
    """credential.helper value with the store path single-quoted for the shell
    git uses to split helper commands, so a space or metacharacter in
    HOME/XDG_DATA_HOME cannot break or extend the helper command line."""
    p = str(cred_file)
    if _CRLF_NUL_RE.search(p):
        raise SyncError("Unsafe characters in the credential store path.")
    return "store --file=" + "'" + p.replace("'", "'\\''") + "'"


def git_cred_config_args(cred_file: Path | None) -> list[str]:
    if not cred_file:
        return []
    return ["-c", f"credential.helper={_cred_helper_value(cred_file)}"]


def persist_git_credential_helper(repo: Path, cred_file: Path | None) -> None:
    if not cred_file:
        return
    run_git(repo, ["config", "credential.helper", _cred_helper_value(cred_file)], check=False)


def sanitize_url(text: str) -> str:
    """Mask tokens or passwords embedded in git URLs (e.g. https://token@github.com)."""
    return re.sub(r"://([^/@:]+):([^/@]+)@", "://***:***@", re.sub(r"://([^/@:]+)@", "://***@", text))


_GIT_NOISE_RE = re.compile(
    r"^(remote: )?(Enumerating|Counting|Compressing|Receiving|Resolving|Writing|Total|Updating files|"
    r"Checking out files|Delta compression|Unpacking)\b|^Cloning into|^warning: filtering not recognized|^From |^To |^\s*[0-9a-f]+\.\.[0-9a-f]+"
)


def strip_git_noise(text: str) -> str:
    """Drop progress meters and chatter so the actual error is what remains."""
    lines = [ln.strip() for ln in re.split(r"[\r\n]+", text or "")]
    return "\n".join(ln for ln in lines if ln and not _GIT_NOISE_RE.search(ln))


def git_error_message(args: list[str], result: subprocess.CompletedProcess[str]) -> str:
    err = strip_git_noise((result.stderr or result.stdout or "").strip())
    if "on-disk budget" in err:
        limit_mib = MAX_REPO_DISK_BYTES // MIB
        return (
            f"The download was stopped because the config repo grew past its {limit_mib} MiB on-disk budget "
            "(history included). Partial data was cleaned up. "
            + raise_limit_hint("max_clone_mib", limit_mib * 2)
            + ", then press Retry."
        )
    err = re.sub(r"\s+", " ", err)
    err = sanitize_url(err)
    if "Permission denied" in err or "Could not read from remote" in err:
        return "Git could not authenticate with the remote. Set up SSH keys or a credential helper, then try again."
    if "Repository not found" in err or "not found" in err.lower():
        return "Remote repository was not found. Check the URL and that this machine can access it."
    if "Authentication failed" in err or "could not read Username" in err:
        return "Git asked for a username/password and we refused so the panel would not hang. Use SSH or a stored credential."
    if not err:
        err = f"git {' '.join(args)} failed with exit {result.returncode}"
    if len(err) > 400:
        err = err[:397] + "..."
    return err


def git_out(repo: Path, *args: str, timeout: int = 20) -> str:
    result = run_git(repo, list(args), timeout=timeout)
    if result.returncode != 0:
        return ""
    return (result.stdout or "").strip()


def load_state(ctx: Context) -> dict[str, Any]:
    bind_install_session(ctx)
    data = load_json(ctx.state_path, default={}, within=ctx.state_dir)
    if not isinstance(data, dict):
        return {}
    return data


def save_state(ctx: Context, state: dict[str, Any]) -> None:
    state["version"] = STATE_VERSION
    session = read_or_create_session(ctx.plugin_root) if ctx.plugin_root is not None else None
    if session:
        state["plugin_instance"] = session
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    write_json(ctx.state_path, state, within=ctx.state_dir)


def read_or_create_session(plugin_root: Path | None) -> str | None:
    if plugin_root is None:
        return None
    path = plugin_root / SESSION_FILE
    value = read_text(path, within=plugin_root).strip()
    if value:
        return value
    value = uuid.uuid4().hex
    try:
        atomic_write_text(path, value + "\n", mode=0o600, within=plugin_root)
    except (OSError, SyncError):
        return None
    return value


def _remove_managed_clone(ctx: Context, clone: Path) -> bool:
    """Delete a plugin-managed clone (incomplete, over budget, or being
    forgotten) only if it sits inside state_dir, relative to a verified
    state_dir descriptor: the containment-checked path cannot be swapped for
    a symlink between the check and the rmtree, the rmtree descends
    dir_fd-relative, and a symlink at the top is refused. Never touches a
    user's own checkout."""
    if not clone.is_dir():
        return False
    try:
        rel = clone.resolve().relative_to(ctx.state_dir.resolve())
    except (ValueError, OSError):
        return False
    if not rel.parts:
        return False
    try:
        state_fd = _open_dir_bound(ctx.state_dir, Path(), create=False)
    except SyncError:
        return False
    try:
        shutil.rmtree(str(rel), ignore_errors=True, dir_fd=state_fd)
    finally:
        os.close(state_fd)
    return not clone.is_dir()


def purge_saved_settings(ctx: Context) -> bool:
    """Forget linked-repo settings. Never deletes a user clone outside state_dir."""
    deleted_clone = False
    state: dict[str, Any] = {}
    if ctx.state_path.is_file():
        loaded = load_json(ctx.state_path, default={}, within=ctx.state_dir)
        if isinstance(loaded, dict):
            state = loaded
    clone = Path(state.get("clone_path") or "")
    using_existing = bool(state.get("using_existing_clone"))
    if not using_existing:
        deleted_clone = _remove_managed_clone(ctx, clone)
    if ctx.state_dir.is_dir():
        # rmtree refuses a symlinked root itself, and state_dir is a fixed
        # plugin-owned path, so a plain pathname delete is safe here.
        shutil.rmtree(ctx.state_dir, ignore_errors=True)
    return deleted_clone


def bind_install_session(ctx: Context) -> None:
    """Drop leftover XDG settings when this plugin folder is a new install.

    Omarchy's plugin remove only deletes ~/.config/omarchy/plugins/<id>/.
    Linked-repo state lives in XDG, so a reinstall would otherwise reconnect
    automatically. A session file in the plugin folder dies with the plugin;
    a new folder gets a new id and leftover settings are purged.
    """
    if ctx.plugin_root is None or not ctx.plugin_root.is_dir():
        return
    if not ctx.state_path.is_file():
        return
    session = read_or_create_session(ctx.plugin_root)
    if not session:
        return
    data = load_json(ctx.state_path, default={}, within=ctx.state_dir)
    if not isinstance(data, dict) or not data:
        return
    stored = str(data.get("plugin_instance") or "")
    if stored == session:
        return
    if stored:
        purge_saved_settings(ctx)
        return
    data["plugin_instance"] = session
    try:
        write_json(ctx.state_path, data, within=ctx.state_dir)
    except (OSError, SyncError):
        return


def configured_repo(ctx: Context, state: dict[str, Any] | None = None) -> Path:
    state = state if state is not None else load_state(ctx)
    raw = state.get("clone_path") or ""
    if not raw:
        raise SyncError("No config repo is linked yet. Paste a git URL to get started.")
    path = Path(raw)
    if not path.is_dir():
        raise SyncError(f"Linked repo is missing on disk: {path}")
    return path


def validate_repo(path: Path) -> dict[str, Any]:
    reasons: list[str] = []
    score = 0
    if not path.is_dir():
        return {"valid": False, "score": 0, "reasons": [], "error": f"Not a directory: {path}"}

    marker = path / MARKER_NAME
    if marker.is_file():
        marker_data = load_json(marker, default={}, within=path)
        if isinstance(marker_data, dict) and marker_data.get("format") == MARKER_FORMAT:
            score += 5
            reasons.append("Omarchy config marker")
        else:
            score += 1
            reasons.append("config marker file")

    hypr = path / "hypr"
    hypr_files = []
    if hypr.is_dir():
        hypr_files = [p.name for p in hypr.iterdir() if p.is_file() and p.suffix in {".lua", ".conf"}]
        if hypr_files:
            score += 2
            reasons.append(f"{len(hypr_files)} Hyprland config files")

    shell = path / "omarchy" / "shell.json"
    if shell.is_file():
        score += 2
        reasons.append("Omarchy shell.json")

    plugins_dir = path / "plugins"
    plugin_ids = []
    if plugins_dir.is_dir():
        for child in sorted(plugins_dir.iterdir()):
            if child.is_dir() and (child / "manifest.json").is_file():
                plugin_ids.append(child.name)
        if plugin_ids:
            score += 2
            reasons.append(f"{len(plugin_ids)} shell plugins")

    if (path / "apply.sh").is_file() or (path / "sync.sh").is_file():
        score += 1
        reasons.append("apply/sync scripts")

    if (path / "terminals").is_dir() and any((path / "terminals").iterdir()):
        score += 1
        reasons.append("terminal configs")

    has_core = bool(hypr_files) and (shell.is_file() or bool(plugin_ids) or (path / "apply.sh").is_file())
    valid = score >= 3 and (has_core or any(r == "Omarchy config marker" for r in reasons))
    if not hypr_files and not shell.is_file() and not plugin_ids:
        valid = any(r == "Omarchy config marker" for r in reasons) and score >= 5

    return {
        "valid": valid,
        "score": score,
        "reasons": reasons,
        "hypr_files": hypr_files,
        "plugin_ids": plugin_ids,
        "has_shell": shell.is_file(),
        "empty": False,
    }


STARTER_FILE_NAMES = {
    "readme",
    "readme.md",
    "readme.txt",
    "license",
    "license.md",
    "licence",
    "licence.md",
    "copying",
    "copying.md",
    ".gitignore",
    ".gitattributes",
    ".editorconfig",
    "code_of_conduct.md",
    "security.md",
    "contributing.md",
    "authors",
    "changelog.md",
}

STARTER_TOP_DIRS = {".github", ".git", "docs"}
PROJECT_MARKERS = {
    "hypr",
    "omarchy",
    "plugins",
    "apply.sh",
    "sync.sh",
    "src",
    "lib",
    "app",
    "package.json",
    "cargo.toml",
    "pyproject.toml",
    "go.mod",
    "makefile",
    "cmakelists.txt",
}


def is_seedable_empty(path: Path) -> bool:
    """True for a brand-new GitHub repo: empty, or only README/LICENSE/.gitignore."""
    if not path.is_dir():
        return False
    if validate_repo(path).get("valid"):
        return False
    for child in path.iterdir():
        name = child.name
        if name in {".git", ".github"}:
            continue
        if name.lower() in PROJECT_MARKERS:
            return False
        if child.is_dir() and name.lower() not in STARTER_TOP_DIRS:
            return False
        if child.is_file() and name.lower() not in STARTER_FILE_NAMES:
            return False
    for file_path in iter_files(path):
        rel = rel_posix(file_path, path).lower()
        if rel.startswith(".github/"):
            continue
        if Path(rel).name.lower() in STARTER_FILE_NAMES:
            continue
        return False
    return True


def write_marker(repo: Path) -> None:
    marker_path = repo / MARKER_NAME
    existing = load_json(marker_path, default={}, within=repo)
    data = existing if isinstance(existing, dict) else {}
    data.update({"format": MARKER_FORMAT, "version": 1, "synced_by": PLUGIN_ID})
    write_json(marker_path, data, within=repo)


def summary_for(rel: str) -> str:
    if rel.startswith("packages/"):
        return "Application package list"
    if rel in FILE_SUMMARIES:
        return FILE_SUMMARIES[rel]
    if rel.startswith("plugins/"):
        name = rel.split("/")[1] if "/" in rel else rel
        return f"Plugin {name}"
    if rel == THEME_REL:
        return "Selected Omarchy theme"
    if rel.startswith("omarchy/themes/"):
        parts = rel.split("/")
        slug = parts[2] if len(parts) > 2 else ""
        return f"Custom theme files ({theme_display_name(slug)})" if slug else "Custom theme files"
    if rel.startswith("omarchy/hooks/"):
        return "Automation hook"
    if rel.startswith("omarchy/agents/"):
        return "Agent helper"
    if rel.startswith("omarchy/branding/"):
        return "Branding text"
    if rel.startswith("omarchy/extensions/"):
        return "Menu extension"
    if rel.startswith("terminals/"):
        return "Terminal config"
    if rel.startswith("bin/"):
        return "Helper script"
    if rel.startswith("hypr/"):
        return "Hyprland config"
    if rel.startswith("omarchy/"):
        return "Omarchy setting"
    return rel


def is_machine_local(rel: str) -> bool:
    return rel in MACHINE_LOCAL_PATHS


def is_bundled_path(rel: str) -> bool:
    """True for plugin/hook/agent/helper trees that carry executable code or
    agent instructions and must never be auto-selected for Apply."""
    return (
        rel.startswith("plugins/")
        or rel.startswith("omarchy/hooks/")
        or rel.startswith("omarchy/agents/")
        or rel.startswith("omarchy/branding/")
        or rel.startswith("omarchy/extensions/")
        or rel.startswith("bin/")
        or is_skill_payload(rel)
    )


def is_skill_payload(rel: str) -> bool:
    """A skill's scripts and config (anything but its Markdown): opt-in only,
    like plugins, because a skill can run them."""
    parts = rel.split("/")
    return len(parts) >= 5 and parts[0] == "ai" and parts[2] == "skills" and not rel.lower().endswith(".md")


def is_executable_payload(rel: str) -> bool:
    """Files that would land as (or be treated as) runnable code."""
    return rel.endswith((".sh", ".py", ".hook"))


def is_hidden_item(kind: str, item_id: str, hidden_keys: set[str]) -> bool:
    if not hidden_keys:
        return False
    if f"{kind}:{item_id}" in hidden_keys or item_id in hidden_keys:
        return True
    if kind == "f":
        parts = item_id.split("/")
        if item_id.startswith("plugins/") and len(parts) >= 2:
            pid = parts[1]
            if f"g:plugin:{pid}" in hidden_keys or f"p:{pid}" in hidden_keys or f"plugin:{pid}" in hidden_keys:
                return True
        elif item_id.startswith("omarchy/hooks/") and len(parts) >= 3:
            event = parts[2].replace(".d", "")
            if f"g:hooks:{event}" in hidden_keys or f"hooks:{event}" in hidden_keys:
                return True
        elif item_id.startswith("omarchy/agents/"):
            if "g:agents" in hidden_keys or "agents" in hidden_keys:
                return True
        elif item_id.startswith("omarchy/branding/"):
            if "g:branding" in hidden_keys or "branding" in hidden_keys:
                return True
        elif item_id.startswith("omarchy/extensions/"):
            if "g:extensions" in hidden_keys or "extensions" in hidden_keys:
                return True
        elif item_id.startswith("bin/"):
            if "g:bin" in hidden_keys or "bin" in hidden_keys:
                return True
        elif item_id == THEME_REL or item_id.startswith("omarchy/themes/"):
            if "t:selected" in hidden_keys or "t:theme" in hidden_keys or "theme" in hidden_keys:
                return True
    elif kind == "g":
        if item_id.startswith("plugin:"):
            pid = item_id[7:]
            if f"p:{pid}" in hidden_keys:
                return True
    elif kind == "p":
        if f"g:plugin:{item_id}" in hidden_keys or f"plugin:{item_id}" in hidden_keys:
            return True
    return False


def iter_files(root: Path, links: list[Path] | None = None, ignored: list[Path] | None = None) -> list[Path]:
    """Regular files under root, skipping dot-names, caches and symlinks. With
    `links`, symlinked files and folders found on the way are collected there
    so callers can report them instead of dropping them silently; with
    `ignored`, so are the hidden files and cache or dependency folders."""
    if root.is_symlink() or os.path.islink(root):
        # os.walk(top) descends into a symlinked top directory even with
        # followlinks=False; refuse it so a repo cannot alias a config dir
        # to somewhere else (e.g. omarchy/hooks -> ~/.ssh).
        return []
    if not root.exists():
        return []
    if root.is_file():
        return [root]
    out: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        if links is not None:
            links.extend(
                Path(dirpath) / d
                for d in dirnames
                if not d.startswith(".") and os.path.islink(os.path.join(dirpath, d))
            )
        if ignored is not None:
            ignored.extend(
                Path(dirpath) / d
                for d in dirnames
                if (d in SKIP_DIR_NAMES or d.startswith(".")) and not os.path.islink(os.path.join(dirpath, d))
            )
        dirnames[:] = [
            d
            for d in dirnames
            if d not in SKIP_DIR_NAMES
            and not d.startswith(".")
            and not os.path.islink(os.path.join(dirpath, d))
        ]
        for name in filenames:
            if name.startswith(".") and name not in {MARKER_NAME}:
                if ignored is not None and not os.path.islink(os.path.join(dirpath, name)):
                    ignored.append(Path(dirpath) / name)
                continue
            if is_skipped_file(name):
                continue
            fpath = Path(dirpath) / name
            if fpath.is_symlink() or os.path.islink(fpath):
                if links is not None:
                    links.append(fpath)
                continue
            out.append(fpath)
    return out


def rel_posix(path: Path, root: Path) -> str:
    return path.relative_to(root).as_posix()


def read_theme_slug(path: Path, within: Path | None = None) -> str:
    if not path.is_file():
        return ""
    for line in read_text(path, within=within).splitlines():
        slug = line.strip().lower().replace(" ", "-")
        if slug and not slug.startswith("#"):
            return slug
    return ""


def theme_display_name(slug: str) -> str:
    if not slug:
        return ""
    return " ".join(part[:1].upper() + part[1:] for part in slug.replace("_", "-").split("-") if part)


def iter_theme_files(root: Path) -> list[Path]:
    return iter_files(root)


def terminal_map(ctx: Context) -> dict[str, Path]:
    return {
        "terminals/alacritty.toml": ctx.home / ".config" / "alacritty" / "alacritty.toml",
        "terminals/ghostty.config": ctx.home / ".config" / "ghostty" / "config",
        "terminals/kitty.conf": ctx.home / ".config" / "kitty" / "kitty.conf",
        "terminals/foot.ini": ctx.home / ".config" / "foot" / "foot.ini",
    }


def package_names(command: list[str]) -> list[str]:
    """Read a package-manager list without failing on unavailable managers."""
    try:
        result = run_bounded(command, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return []
    if result.returncode != 0:
        return []
    return sorted({line.strip() for line in result.stdout.splitlines() if re.fullmatch(r"[A-Za-z0-9@._+:-]+", line.strip())})


def capture_package_profile(ctx: Context) -> None:
    """Capture explicit apps so an Omarchy profile can bootstrap a new host."""
    pacman = shutil.which("pacman")
    official = package_names([pacman, "-Qqen"]) if pacman else []
    aur = package_names([pacman, "-Qqem"]) if pacman else []
    flatpak = shutil.which("flatpak")
    flats = package_names([flatpak, "list", "--app", "--columns=application"]) if flatpak else []
    ctx.package_cache.mkdir(parents=True, exist_ok=True)
    for name, values in (("pacman.txt", official), ("aur.txt", aur), ("flatpak.txt", flats)):
        atomic_write_text(ctx.package_cache / name, "\n".join(values) + ("\n" if values else ""), within=ctx.home)


def repo_worktree_bytes(repo: Path, cap: int | None = None) -> int:
    """Size of the checked-out files only. Git history (.git) is not walked
    or hashed by the inventory, so it does not count against reading it."""
    return _tree_disk_usage(repo, cap, skip_top=frozenset({".git"}))


def check_repo_size(repo: Path) -> None:
    used = repo_worktree_bytes(repo, MAX_REPO_DISK_BYTES)
    if used > MAX_REPO_DISK_BYTES:
        # The clone is budgeted while git writes it; this catches a tree that
        # grew past the budget by any other route before we walk or hash it.
        limit_mib = MAX_REPO_DISK_BYTES // MIB
        # Walk once more without the cap so the suggested limit actually fits.
        actual_mib = max(limit_mib + 1, round(repo_worktree_bytes(repo) / MIB))
        suggested = max(limit_mib * 2, -(-(actual_mib * 3 // 2) // 256) * 256)
        raise SyncError(
            f"The config repo's files take {actual_mib} MiB on disk (history not counted), "
            f"above the {limit_mib} MiB storage limit, so Sync Mesh did not read them. "
            + raise_limit_hint("max_clone_mib", suggested)
            + ", or move big videos out of the themes.",
            extra={"limit": "max_clone_mib", "suggested_mib": suggested},
        )


def _bin_file_kind(path: Path) -> str:
    """script (starts with #!), binary (has NUL bytes or an executable
    header) or text (anything else) for a file in ~/.local/bin."""
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0))
    except OSError:
        return "binary"
    try:
        head = os.read(fd, 8192)
    except OSError:
        return "binary"
    finally:
        os.close(fd)
    if head.startswith(b"#!"):
        return "script"
    if b"\0" in head or head.startswith((b"\x7fELF", b"MZ")):
        return "binary"
    return "text"


def collect_inventory(ctx: Context, repo: Path, skipped: list[dict[str, Any]] | None = None) -> list[dict[str, Any]]:
    """Every syncable path on either side. With `skipped`, also records each
    path that was left out and why (too big, a symlink), so a publish can tell
    the owner exactly what did not travel."""
    items: dict[str, dict[str, Any]] = {}
    check_repo_size(repo)
    repo_resolved = repo.resolve()
    home_resolved = ctx.home.resolve()
    skipped_seen: set[str] = set()

    def skip(rel: str, reason: str, size: int = 0) -> None:
        if skipped is None or rel in skipped_seen:
            return
        skipped_seen.add(rel)
        skipped.append({"path": rel, "reason": reason, "bytes": size})

    def add(rel: str, local: Path, repo_file: Path, group: str, extra: dict[str, Any] | None = None) -> None:
        if not validate_safe_rel_path(rel):
            return
        if rel in items:
            return
        for side in (local, repo_file):
            if os.path.islink(side):
                skip(rel, "it is a symbolic link; links are not copied")
                return
        if len(items) >= MAX_INVENTORY_FILES:
            # Bound memory during collection itself, not just the final JSON
            # size: a malicious/huge linked repo could otherwise balloon the
            # in-memory inventory long before any response-size check runs.
            raise SyncError(
                f"Linked repo has more than {MAX_INVENTORY_FILES} tracked files; "
                "refusing to build a diff to avoid unbounded memory use."
            )
        try:
            # An intermediate directory symlink could alias a tracked path to
            # somewhere outside the clone or the home tree; refuse the item.
            if not repo_file.resolve().is_relative_to(repo_resolved):
                return
            if not local.resolve().is_relative_to(home_resolved):
                return
        except OSError:
            return
        if file_too_large(local, MAX_SYNC_FILE_BYTES) or file_too_large(repo_file, MAX_SYNC_FILE_BYTES):
            # Skip rather than hash/copy something huge, but say so.
            try:
                size = max(
                    local.stat().st_size if local.is_file() else 0,
                    repo_file.stat().st_size if repo_file.is_file() else 0,
                )
            except OSError:
                size = 0
            limit_mib = MAX_SYNC_FILE_BYTES // MIB
            hint = (
                f"raise the per-file limit up to {MAX_FILE_MIB_CEILING} MiB in settings"
                if limit_mib < MAX_FILE_MIB_CEILING
                else "GitHub rejects files over 100 MB; compress or shorten it"
            )
            skip(rel, f"{human_bytes(size)} is over the {limit_mib} MiB per-file limit ({hint})", size)
            return
        local_regular = local.is_file() and not local.is_symlink() and not os.path.islink(local)
        repo_regular = repo_file.is_file() and not repo_file.is_symlink() and not os.path.islink(repo_file)
        items[rel] = {
            "path": rel,
            "group": group,
            "summary": summary_for(rel),
            "portable": not is_machine_local(rel),
            "local_path": str(local),
            "repo_path": str(repo_file),
            "local_exists": local_regular,
            "repo_exists": repo_regular,
            "local_hash": file_hash(local, rel, within=ctx.home) if local_regular else None,
            "repo_hash": file_hash(repo_file, rel, within=repo) if repo_regular else None,
            "git_managed": False,
        }
        if extra:
            items[rel].update(extra)

    def local_tree(root: Path, prefix: str) -> list[Path]:
        """iter_files on a local tree, reporting symlinks inside it."""
        links: list[Path] = [] if skipped is not None else None  # type: ignore[assignment]
        found = iter_files(root, links=links)
        for link in links or []:
            skip(prefix + rel_posix(link, root), "it is a symbolic link; links are not copied")
        return found

    hypr_names: set[str] = set()
    repo_hypr = repo / "hypr"
    if repo_hypr.is_dir():
        for p in repo_hypr.iterdir():
            if p.is_file() and p.suffix in {".lua", ".conf"} and not is_skipped_file(p.name):
                hypr_names.add(p.name)
    local_hypr = ctx.config_hypr
    if local_hypr.is_dir():
        for p in local_hypr.iterdir():
            if p.is_file() and p.suffix in {".lua", ".conf"} and not is_skipped_file(p.name):
                hypr_names.add(p.name)
    for name in sorted(hypr_names):
        add(f"hypr/{name}", local_hypr / name, repo_hypr / name, "hypr")

    omarchy_roots = ["branding", "extensions", "hooks", "agents"]
    for sub in omarchy_roots:
        repo_sub = repo / "omarchy" / sub
        local_sub = ctx.config_omarchy / sub
        rels: set[str] = set()
        for p in iter_files(repo_sub):
            rels.add(rel_posix(p, repo))
        for p in local_tree(local_sub, f"omarchy/{sub}/"):
            rels.add(f"omarchy/{sub}/" + rel_posix(p, local_sub))
        for rel in sorted(rels):
            add(rel, ctx.home / ".config" / rel, repo / rel, "omarchy")

    repo_shell = repo / "omarchy" / "shell.json"
    local_shell = ctx.config_omarchy / "shell.json"
    if repo_shell.is_file() or local_shell.is_file():
        add("omarchy/shell.json", local_shell, repo_shell, "omarchy")

    repo_shell_toml = repo / "omarchy" / "shell.toml"
    local_shell_toml = ctx.config_omarchy / "shell.toml"
    if repo_shell_toml.is_file() or local_shell_toml.is_file():
        add("omarchy/shell.toml", local_shell_toml, repo_shell_toml, "omarchy")

    plugin_ids: set[str] = set()
    repo_plugins = repo / "plugins"
    if repo_plugins.is_dir():
        plugin_ids.update(
            p.name
            for p in repo_plugins.iterdir()
            if p.is_dir() and not p.is_symlink() and not p.name.startswith(".") and p.name != PLUGIN_ID
        )
    if ctx.config_plugins.is_dir():
        plugin_ids.update(
            p.name
            for p in ctx.config_plugins.iterdir()
            if p.is_dir() and not p.name.startswith(".") and p.name != PLUGIN_ID
        )
        if (ctx.config_plugins / PLUGIN_ID).is_dir():
            skip(
                f"plugins/{PLUGIN_ID}/",
                "Sync Mesh never copies itself; install it on each machine with omarchy plugin add",
            )
    for plugin_id in sorted(plugin_ids):
        if plugin_id == PLUGIN_ID:
            continue
        repo_plugin = repo_plugins / plugin_id
        local_plugin = ctx.config_plugins / plugin_id
        rels = set()
        for p in iter_files(repo_plugin):
            rels.add(rel_posix(p, repo))
        for p in local_tree(local_plugin, f"plugins/{plugin_id}/"):
            rels.add(f"plugins/{plugin_id}/" + rel_posix(p, local_plugin))
        git_managed = (local_plugin / ".git").exists()
        for rel in sorted(rels):
            add(
                rel,
                ctx.home / ".config" / "omarchy" / rel,
                repo / rel,
                "plugin",
                extra={"git_managed": git_managed},
            )

    for rel, local in terminal_map(ctx).items():
        repo_file = repo / rel
        if local.is_file() or repo_file.is_file():
            add(rel, local, repo_file, "terminal")

    for rel in PACKAGE_RELS:
        add(rel, ctx.package_cache / Path(rel).name, repo / rel, "apps")

    # Instruction Markdown at the top of each AI folder, Markdown in agents,
    # commands, rules and memories, and whole skill folders (their scripts and
    # config travel with them). Never sessions, plans or credentials: those
    # live outside these folders, and hidden files inside them stay here.
    for root in AI_ROOTS:
        local_root = ctx.home / root
        repo_root = repo / "ai" / root[1:]
        prefix = f"ai/{root[1:]}/"
        rels: set[str] = set()
        for base in (local_root, repo_root):
            is_local = base == local_root
            if base.is_dir() and not base.is_symlink():
                rels.update(p.name for p in base.glob("*.md") if p.is_file() and not p.is_symlink())
            for directory in AI_DIRS:
                links: list[Path] | None = [] if (is_local and skipped is not None) else None
                ignored: list[Path] | None = [] if (is_local and skipped is not None) else None
                for p in iter_files(base / directory, links=links, ignored=ignored):
                    rel = rel_posix(p, base)
                    if directory == "skills" or p.suffix.lower() == ".md":
                        rels.add(rel)
                    elif is_local:
                        skip(prefix + rel, f"only Markdown is synced from {directory}/; skills travel whole")
                for link in links or []:
                    skip(prefix + rel_posix(link, base), "it is a symbolic link; links are not copied")
                for hidden in ignored or []:
                    rel = rel_posix(hidden, base)
                    if hidden.is_dir():
                        reason = (
                            "a hidden folder; hidden files are not copied"
                            if hidden.name.startswith(".")
                            else "a dependency or cache folder; rebuild it on each machine"
                        )
                        skip(prefix + rel + "/", reason)
                    else:
                        skip(prefix + rel, "a hidden file; hidden files are not copied (they often hold secrets)")
        for rel in sorted(rels):
            add(prefix + rel, local_root / rel, repo_root / rel, "ai")

    # Helper scripts: whatever the repo has, plus every script in
    # ~/.local/bin. Compiled programs, links and folders are listed, not sent.
    bin_names: set[str] = set()
    repo_bin = repo / "bin"
    if repo_bin.is_dir():
        bin_names.update(p.name for p in repo_bin.iterdir() if p.is_file() and not is_skipped_file(p.name))
    local_bin = ctx.local_bin
    if local_bin.is_dir() and not local_bin.is_symlink():
        for p in sorted(local_bin.iterdir()):
            name = p.name
            if name in bin_names or is_skipped_file(name):
                continue
            if os.path.islink(p):
                skip(f"bin/{name}", "it is a symbolic link; links are not copied")
            elif p.is_dir():
                skip(f"bin/{name}/", "a folder; only scripts directly in ~/.local/bin are synced")
            elif name.startswith("."):
                skip(f"bin/{name}", "a hidden file; hidden files are not copied (they often hold secrets)")
            elif p.is_file():
                kind = _bin_file_kind(p)
                if kind == "script":
                    bin_names.add(name)
                elif kind == "binary":
                    skip(f"bin/{name}", "a compiled program, not a script; install it on each machine")
                else:
                    skip(f"bin/{name}", "a plain file without a #! line, so not a script; only scripts are synced")
    for name in sorted(bin_names):
        add(f"bin/{name}", local_bin / name, repo_bin / name, "bin")

    local_theme = ctx.theme_name_path
    repo_theme = repo / THEME_REL
    if local_theme.is_file() or repo_theme.is_file():
        add(THEME_REL, local_theme, repo_theme, "theme")

    slugs: set[str] = set()
    for slug in (read_theme_slug(local_theme, within=ctx.home), read_theme_slug(repo_theme, within=repo)):
        if slug:
            slugs.add(slug)
    repo_themes = repo / "omarchy" / "themes"
    if ctx.user_themes.is_dir():
        slugs.update(p.name for p in ctx.user_themes.iterdir() if p.is_dir() and not p.is_symlink() and not p.name.startswith("."))
    if repo_themes.is_dir():
        slugs.update(p.name for p in repo_themes.iterdir() if p.is_dir() and not p.is_symlink() and not p.name.startswith("."))
    for slug in sorted(slugs):
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", slug or ""):
            if slug and (ctx.user_themes / slug).is_dir():
                skip(
                    f"omarchy/themes/{slug}/",
                    "theme folder name is not lowercase letters, digits and dashes; rename it to sync it",
                )
            continue
        repo_overlay = repo_themes / slug
        local_overlay = ctx.user_themes / slug
        rels: set[str] = set()
        for p in iter_theme_files(repo_overlay):
            rels.add(rel_posix(p, repo))
        for p in local_tree(local_overlay, f"omarchy/themes/{slug}/"):
            rels.add(f"omarchy/themes/{slug}/" + rel_posix(p, local_overlay))
        for rel in sorted(rels):
            add(rel, ctx.home / ".config" / rel, repo / rel, "theme")

    return [items[k] for k in sorted(items)]


def classify_file(item: dict[str, Any], stored_hash: str | None) -> str:
    local_hash = item.get("local_hash")
    repo_hash = item.get("repo_hash")
    local_exists = bool(item.get("local_exists"))
    repo_exists = bool(item.get("repo_exists"))
    if local_exists and repo_exists and local_hash == repo_hash:
        return "identical"
    if not item.get("portable", True):
        return "machine"
    if stored_hash:
        local_changed = local_exists and local_hash != stored_hash
        repo_changed = repo_exists and repo_hash != stored_hash
        local_deleted = (not local_exists) and stored_hash
        repo_deleted = (not repo_exists) and stored_hash
        if local_deleted and repo_changed:
            return "repo"
        if repo_deleted and local_changed:
            return "local"
        if local_deleted and repo_deleted:
            return "identical"
        if local_changed and repo_changed:
            return "both" if item.get("portable", True) else "machine"
        if local_changed or local_deleted:
            return "local" if item.get("portable", True) else "machine"
        if repo_changed or repo_deleted:
            return "repo" if item.get("portable", True) else "machine"
        if not local_exists and repo_exists:
            return "added-repo"
        if local_exists and not repo_exists:
            return "added-local"
    if not local_exists and not repo_exists:
        return "identical"
    if local_exists and not repo_exists:
        return "added-local"
    if repo_exists and not local_exists:
        return "added-repo"
    if not item.get("portable", True):
        # Display layout stays on this machine unless the user opts in.
        return "machine"
    return "differs"


def unified_preview(local_path: Path, repo_path: Path, local_within: Path | None = None, repo_within: Path | None = None) -> str:
    try:
        import difflib
    except Exception:
        return ""
    if file_too_large(local_path) or file_too_large(repo_path):
        return "Binary or very large file — open the paths to compare."
    local_text = read_text(local_path, within=local_within) if local_path.is_file() else ""
    repo_text = read_text(repo_path, within=repo_within) if repo_path.is_file() else ""
    if len(local_text) + len(repo_text) > MAX_DIFF_BYTES * 4:
        return "Binary or very large file — open the paths to compare."
    diff = list(
        difflib.unified_diff(
            local_text.splitlines(),
            repo_text.splitlines(),
            fromfile="local",
            tofile="repo",
            lineterm="",
        )
    )
    if not diff:
        return ""
    clipped = diff[:MAX_DIFF_LINES]
    text = "\n".join(clipped)
    if len(diff) > MAX_DIFF_LINES:
        text += f"\n… {len(diff) - MAX_DIFF_LINES} more lines"
    if len(text) > MAX_DIFF_BYTES:
        text = text[: MAX_DIFF_BYTES - 20] + "\n… truncated"
    return text


def format_change_duration(sec: Any) -> str:
    if sec is None:
        return "none"
    try:
        s = int(sec)
        if s <= 0:
            return "disabled"
        if s % 60 == 0:
            return f"{s // 60}m"
        return f"{s // 60}m{s % 60}s" if s > 60 else f"{s}s"
    except (ValueError, TypeError):
        return str(sec)


def format_setting_change(label: str, old_val: Any, new_val: Any, status: str) -> str:
    if old_val is None or old_val == "None":
        return f"{label}: {new_val}"
    if new_val is None or new_val == "None":
        return f"{label}: {old_val} (removed)"
    if status in {"repo", "added-repo"}:
        return f"{label}: {old_val} → {new_val}"
    elif status in {"local", "added-local"}:
        return f"{label}: {old_val} → {new_val}"
    else:
        return f"{label}: local {old_val} vs repo {new_val}"


def extract_shell_widgets(data: Any) -> set[str]:
    if not isinstance(data, dict):
        return set()
    bar = data.get("bar") or {}
    layout = bar.get("layout") or {}
    widgets: set[str] = set()
    for section in ("left", "center", "right"):
        for item in layout.get(section) or []:
            if isinstance(item, dict) and item.get("id"):
                widgets.add(item["id"])
            elif isinstance(item, str):
                widgets.add(item)
    return widgets


def parse_lua_simple_vars(text: str) -> dict[str, str]:
    vals: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("--"):
            continue
        if " --" in line:
            line = line.split(" --", 1)[0]
        for m in re.finditer(r'(\w+)\s*=\s*("[^"]*"|\'[^\']*\'|[^\s,;{}]+)', line):
            vals[m.group(1)] = m.group(2).strip("\"'")
    return vals


def parse_terminal_font_settings(rel: str, text: str) -> tuple[str | None, str | None]:
    font_size: str | None = None
    font_family: str | None = None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("#"):
            continue
        if "ghostty" in rel:
            m_sz = re.search(r"font-size\s*=\s*([0-9.]+)", line)
            m_fam = re.search(r"font-family\s*=\s*[\"']?([^\"'\n#]+)[\"']?", line)
            if m_sz:
                font_size = m_sz.group(1)
            if m_fam:
                font_family = m_fam.group(1).strip()
        elif "alacritty" in rel:
            m_sz = re.search(r"size\s*=\s*([0-9.]+)", line)
            m_fam = re.search(r"family\s*=\s*[\"']?([^\"'\n#]+)[\"']?", line)
            if m_sz:
                font_size = m_sz.group(1)
            if m_fam:
                font_family = m_fam.group(1).strip()
        elif "kitty" in rel:
            m_sz = re.search(r"^font_size\s+([0-9.]+)", line)
            m_fam = re.search(r"^font_family\s+([^\n#]+)", line)
            if m_sz:
                font_size = m_sz.group(1)
            if m_fam:
                font_family = m_fam.group(1).strip()
        elif "foot" in rel:
            m = re.search(r"^font\s*=\s*([^:\n#]+)(?::size=([0-9.]+))?", line)
            if m:
                font_family = m.group(1).strip()
                if m.group(2):
                    font_size = m.group(2)
    return font_size, font_family


def summarize_file_diff(
    rel: str,
    local_path: Path,
    repo_path: Path,
    status: str,
    local_within: Path | None = None,
    repo_within: Path | None = None,
) -> tuple[str, list[str]]:
    """Generate human-readable semantic summary and change pills for config diffs."""
    try:
        import difflib
    except Exception:
        return ("", [])

    if file_too_large(local_path) or file_too_large(repo_path):
        return ("", [])

    local_text = read_text(local_path, within=local_within) if local_path.is_file() else ""
    repo_text = read_text(repo_path, within=repo_within) if repo_path.is_file() else ""

    if not local_text and not repo_text:
        return ("", [])

    changes: list[str] = []

    # 1. omarchy/shell.json
    if rel == "omarchy/shell.json":
        try:
            loc = json.loads(local_text) if local_text.strip() else {}
        except Exception:
            loc = {}
        try:
            rep = json.loads(repo_text) if repo_text.strip() else {}
        except Exception:
            rep = {}

        before, after = (loc, rep) if status in {"repo", "added-repo"} else (rep, loc)

        # Bar position
        b_pos = (before.get("bar") or {}).get("position")
        a_pos = (after.get("bar") or {}).get("position")
        if b_pos != a_pos and (b_pos or a_pos):
            changes.append(format_setting_change("Dock Bar", b_pos or "top", a_pos or "top", status))

        # Transparency
        b_tr = (before.get("bar") or {}).get("transparent")
        a_tr = (after.get("bar") or {}).get("transparent")
        if b_tr != a_tr and (b_tr is not None or a_tr is not None):
            changes.append(format_setting_change("Bar transparency", "on" if b_tr else "off", "on" if a_tr else "off", status))

        # Idle lock
        b_lock = (before.get("idle") or {}).get("lock")
        a_lock = (after.get("idle") or {}).get("lock")
        if b_lock != a_lock and (b_lock is not None or a_lock is not None):
            changes.append(format_setting_change("Idle Lock", format_change_duration(b_lock), format_change_duration(a_lock), status))

        # Screensaver
        b_ss = (before.get("idle") or {}).get("screensaver")
        a_ss = (after.get("idle") or {}).get("screensaver")
        if b_ss != a_ss and (b_ss is not None or a_ss is not None):
            changes.append(format_setting_change("Screensaver", format_change_duration(b_ss), format_change_duration(a_ss), status))

        # Widgets
        b_w = extract_shell_widgets(before)
        a_w = extract_shell_widgets(after)
        added = a_w - b_w
        removed = b_w - a_w
        if added:
            top_added = sorted(added)[:2]
            s = ", ".join("+" + w.split(".")[-1] for w in top_added)
            if len(added) > 2:
                s += f" (+{len(added)-2} more)"
            changes.append(s)
        if removed:
            top_removed = sorted(removed)[:2]
            s = ", ".join("-" + w.split(".")[-1] for w in top_removed)
            if len(removed) > 2:
                s += f" (-{len(removed)-2} more)"
            changes.append(s)

    # 2. omarchy/shell.toml
    elif rel == "omarchy/shell.toml":
        m_loc = re.search(r"base-size\s*=\s*([0-9.]+)", local_text)
        m_rep = re.search(r"base-size\s*=\s*([0-9.]+)", repo_text)
        loc_sz = m_loc.group(1) if m_loc else None
        rep_sz = m_rep.group(1) if m_rep else None
        if loc_sz != rep_sz:
            b_sz, a_sz = (loc_sz, rep_sz) if status in {"repo", "added-repo"} else (rep_sz, loc_sz)
            old_str = f"{b_sz}px" if b_sz else None
            new_str = f"{a_sz}px" if a_sz else None
            changes.append(format_setting_change("Font base-size", old_str, new_str, status))

    # 3. Terminal configs
    elif rel.startswith("terminals/"):
        loc_sz, loc_fam = parse_terminal_font_settings(rel, local_text)
        rep_sz, rep_fam = parse_terminal_font_settings(rel, repo_text)
        if loc_sz != rep_sz and (loc_sz or rep_sz):
            b_sz, a_sz = (loc_sz, rep_sz) if status in {"repo", "added-repo"} else (rep_sz, loc_sz)
            changes.append(format_setting_change("Font size", b_sz, a_sz, status))
        if loc_fam != rep_fam and (loc_fam or rep_fam):
            b_f, a_f = (loc_fam, rep_fam) if status in {"repo", "added-repo"} else (rep_fam, loc_fam)
            changes.append(format_setting_change("Font", b_f, a_f, status))

    # 4. hypr/looknfeel.lua
    elif rel == "hypr/looknfeel.lua":
        loc_v = parse_lua_simple_vars(local_text)
        rep_v = parse_lua_simple_vars(repo_text)
        before_v, after_v = (loc_v, rep_v) if status in {"repo", "added-repo"} else (rep_v, loc_v)

        b_in = before_v.get("gaps_in")
        a_in = after_v.get("gaps_in")
        b_out = before_v.get("gaps_out")
        a_out = after_v.get("gaps_out")
        if (b_in != a_in or b_out != a_out) and (b_in or a_in or b_out or a_out):
            changes.append(format_setting_change("Gaps", f"{b_in or 0}/{b_out or 0}", f"{a_in or 0}/{a_out or 0}", status))

        b_b = before_v.get("border_size")
        a_b = after_v.get("border_size")
        if b_b != a_b and (b_b or a_b):
            changes.append(format_setting_change("Border", f"{b_b or 0}px", f"{a_b or 0}px", status))

        b_r = before_v.get("rounding")
        a_r = after_v.get("rounding")
        if b_r != a_r and (b_r or a_r):
            changes.append(format_setting_change("Corners", f"{b_r or 0}px", f"{a_r or 0}px", status))

        b_l = before_v.get("layout")
        a_l = after_v.get("layout")
        if b_l != a_l and (b_l or a_l):
            changes.append(format_setting_change("Layout", b_l or "default", a_l or "default", status))

    # 5. hypr/input.lua
    elif rel == "hypr/input.lua":
        loc_v = parse_lua_simple_vars(local_text)
        rep_v = parse_lua_simple_vars(repo_text)
        before_v, after_v = (loc_v, rep_v) if status in {"repo", "added-repo"} else (rep_v, loc_v)

        b_kb = before_v.get("kb_layout")
        a_kb = after_v.get("kb_layout")
        if b_kb != a_kb and (b_kb or a_kb):
            changes.append(format_setting_change("Keyboard", b_kb or "us", a_kb or "us", status))

        b_tap = before_v.get("tap_to_click")
        a_tap = after_v.get("tap_to_click")
        if b_tap != a_tap and (b_tap or a_tap):
            changes.append(format_setting_change("Tap-to-click", "on" if b_tap == "true" else "off", "on" if a_tap == "true" else "off", status))

        b_nat = before_v.get("natural_scroll")
        a_nat = after_v.get("natural_scroll")
        if b_nat != a_nat and (b_nat or a_nat):
            changes.append(format_setting_change("Natural scroll", "on" if b_nat == "true" else "off", "on" if a_nat == "true" else "off", status))

        b_sens = before_v.get("sensitivity")
        a_sens = after_v.get("sensitivity")
        if b_sens != a_sens and (b_sens or a_sens):
            changes.append(format_setting_change("Sensitivity", b_sens or "0", a_sens or "0", status))

    # 6. hypr/hyprsunset.conf
    elif rel == "hypr/hyprsunset.conf":
        m_loc = re.search(r"temperature\s*=\s*(\d+)", local_text)
        m_rep = re.search(r"temperature\s*=\s*(\d+)", repo_text)
        loc_t = m_loc.group(1) if m_loc else None
        rep_t = m_rep.group(1) if m_rep else None
        if loc_t != rep_t and (loc_t or rep_t):
            b_t, a_t = (loc_t, rep_t) if status in {"repo", "added-repo"} else (rep_t, loc_t)
            changes.append(format_setting_change("Night light", f"{b_t}K" if b_t else "off", f"{a_t}K" if a_t else "off", status))

    # 7. hypr/autostart.lua
    elif rel == "hypr/autostart.lua":
        loc_cmds = set(re.findall(r'o\.launch_on_start\(\s*"([^"]+)"\s*\)', local_text))
        rep_cmds = set(re.findall(r'o\.launch_on_start\(\s*"([^"]+)"\s*\)', repo_text))
        before_c, after_c = (loc_cmds, rep_cmds) if status in {"repo", "added-repo"} else (rep_cmds, loc_cmds)
        added_c = [c.split()[0] for c in sorted(after_c - before_c)]
        removed_c = [c.split()[0] for c in sorted(before_c - after_c)]
        if added_c:
            changes.append("+" + ", +".join(added_c[:2]))
        if removed_c:
            changes.append("-" + ", -".join(removed_c[:2]))

    # Fallback diff if no specific keys matched
    if not changes:
        if status in {"added-repo", "added-local"}:
            lines = (local_text if status == "added-local" else repo_text).splitlines()
            changes.append(f"New file ({len(lines)} lines)")
        else:
            diff = list(difflib.unified_diff(local_text.splitlines(), repo_text.splitlines(), lineterm=""))
            added_n = sum(1 for l in diff if l.startswith("+") and not l.startswith("+++"))
            removed_n = sum(1 for l in diff if l.startswith("-") and not l.startswith("---"))
            if added_n or removed_n:
                changes.append(f"+{added_n}, -{removed_n} lines")

    summary_text = " · ".join(changes) if changes else summary_for(rel)
    return (summary_text, changes)


def strip_lua_comments(text: str) -> str:
    lines = []
    for line in text.splitlines():
        if line.strip().startswith("--"):
            continue
        lines.append(line)
    return "\n".join(lines)


def parse_shortcuts(text: str) -> list[dict[str, str]]:
    return [
        {"keys": e["keys"], "label": e["label"], "kind": e["kind"]}
        for e in extract_bind_statements(text)
    ]


def extract_bind_statements(text: str) -> list[dict[str, Any]]:
    """One-line o.bind / hl.unbind entries. Last occurrence of each key wins.

    Omarchy rebinds a default with `hl.unbind` then `o.bind` for the same key.
    Hyprland executes in order, so the later statement is the effective shortcut.
    """
    by_key: dict[str, dict[str, Any]] = {}
    order: list[str] = []
    for index, line in enumerate(text.splitlines()):
        stripped = line.strip()
        if stripped.startswith("--"):
            continue
        bind = BIND_RE.search(line)
        unbind = UNBIND_RE.search(line) if not bind else None
        if bind:
            keys = bind.group(1).strip()
            label = (bind.group(2) or "").strip() or "Custom binding"
            kind = "bind"
        elif unbind:
            keys = unbind.group(1).strip()
            label = "Unbound default"
            kind = "unbind"
        else:
            continue
        if keys not in by_key:
            order.append(keys)
        by_key[keys] = {
            "keys": keys,
            "label": label,
            "kind": kind,
            "line": index,
            "raw": line.rstrip("\n"),
        }
    return [by_key[key] for key in order]


def shortcut_diff(
    local_path: Path,
    repo_path: Path,
    stored_hash: str | None = None,
    local_within: Path | None = None,
    repo_within: Path | None = None,
) -> list[dict[str, Any]]:
    local_text = read_text(local_path, within=local_within) if local_path.is_file() else ""
    repo_text = read_text(repo_path, within=repo_within) if repo_path.is_file() else ""
    local_map = {e["keys"]: e for e in extract_bind_statements(local_text)}
    repo_map = {e["keys"]: e for e in extract_bind_statements(repo_text)}
    local_file_hash = file_hash(local_path, "hypr/bindings.lua", within=local_within) if local_path.is_file() else None
    repo_file_hash = file_hash(repo_path, "hypr/bindings.lua", within=repo_within) if repo_path.is_file() else None
    local_at_baseline = bool(stored_hash) and local_file_hash == stored_hash
    repo_at_baseline = bool(stored_hash) and repo_file_hash == stored_hash
    rows = []
    for keys in sorted(set(local_map) | set(repo_map)):
        local_e = local_map.get(keys)
        repo_e = repo_map.get(keys)
        local_raw = local_e["raw"] if local_e else ""
        repo_raw = repo_e["raw"] if repo_e else ""
        if local_e and repo_e and local_raw.strip() == repo_raw.strip():
            continue
        if local_e and not repo_e:
            status = "added-local"
            change = "added"
        elif repo_e and not local_e:
            status = "added-repo"
            change = "added"
        elif local_at_baseline and not repo_at_baseline:
            status = "repo"
            change = "changed"
        elif repo_at_baseline and not local_at_baseline:
            status = "local"
            change = "changed"
        elif stored_hash:
            status = "both"
            change = "changed"
        else:
            # No sync baseline yet: treat as incoming so Apply can cherry-pick
            # which repo binds land locally. Uncheck to keep the local bind.
            status = "repo"
            change = "changed"
        local_label = (local_e or {}).get("label") or ""
        repo_label = (repo_e or {}).get("label") or ""
        if status in {"added-repo", "repo"}:
            label = repo_label or local_label or keys
            detail = f"was: {local_label}" if change == "changed" and local_label else "new in repo"
        elif status in {"added-local", "local"}:
            label = local_label or repo_label or keys
            detail = f"repo has: {repo_label}" if change == "changed" and repo_label else "new on this machine"
        else:
            label = local_label or repo_label or keys
            detail = f"this machine: {local_label} · repo: {repo_label}"
        rows.append(
            {
                "keys": keys,
                "label": label,
                "detail": detail,
                "change": change,
                "kind": (local_e or repo_e or {}).get("kind") or "bind",
                "status": status,
                "local_label": local_label,
                "repo_label": repo_label,
                "local_raw": local_raw,
                "repo_raw": repo_raw,
                "default_apply": status in {"added-repo", "repo"},
                "default_publish": status in {"added-local", "local"},
            }
        )
    return rows


def upsert_shortcut_lines(dest_text: str, source_entries: dict[str, dict[str, Any]], selected_keys: list[str]) -> str:
    dest_entries = {e["keys"]: e for e in extract_bind_statements(dest_text)}
    lines = dest_text.splitlines(keepends=True)
    replacements: dict[int, str] = {}
    append: list[str] = []
    for key in selected_keys:
        src = source_entries.get(key)
        if not src:
            continue
        raw = src["raw"].rstrip("\n") + "\n"
        dest = dest_entries.get(key)
        if dest is not None and 0 <= dest["line"] < len(lines):
            replacements[dest["line"]] = raw
        else:
            append.append(raw)
    out: list[str] = []
    for i, line in enumerate(lines):
        out.append(replacements[i] if i in replacements else line)
    if append:
        body = "".join(out)
        if body and not body.endswith("\n"):
            out.append("\n")
        if "-- sync-mesh cherry-pick" not in body:
            out.append("\n-- sync-mesh cherry-pick\n")
        out.extend(append)
    return "".join(out)


def merge_shortcuts_file(
    dest: Path,
    source: Path,
    selected_keys: list[str],
    dest_within: Path | None = None,
    source_within: Path | None = None,
) -> bool:
    if not selected_keys:
        return False
    if file_too_large(source) or file_too_large(dest):
        # read_text() degrades oversized files to ""; merging on top of that
        # would silently replace the user's bindings. Refuse instead.
        raise SyncError("bindings.lua is too large to merge safely.")
    source_text = read_text(source, within=source_within) if (source.is_file() and not source.is_symlink() and not os.path.islink(source)) else ""
    source_entries = {e["keys"]: e for e in extract_bind_statements(source_text)}
    dest_text = read_text(dest, within=dest_within) if (dest.is_file() and not dest.is_symlink() and not os.path.islink(dest)) else ""
    merged = upsert_shortcut_lines(dest_text, source_entries, selected_keys)
    if merged == dest_text:
        return False
    atomic_write_text(dest, merged, mode=0o600, within=dest_within)
    return True


def _rollup_statuses(statuses: list[str]) -> str | None:
    unique = set(s for s in statuses if s not in {"identical", "machine"})
    if not unique:
        return None
    if "both" in unique or ("local" in unique and "repo" in unique) or ("added-local" in unique and "added-repo" in unique):
        return "both"
    if unique <= {"local", "added-local"}:
        return "added-local" if "added-local" in unique else "local"
    if unique <= {"repo", "added-repo"}:
        return "added-repo" if "added-repo" in unique else "repo"
    return "differs"


def plugin_groups(files: list[dict[str, Any]]) -> list[dict[str, Any]]:
    groups: dict[str, dict[str, Any]] = {}
    for item in files:
        path = str(item.get("path") or "")
        if item.get("group") != "plugin" and not path.startswith("plugins/"):
            continue
        pid = plugin_id_from_path(item["path"])
        if not pid:
            continue
        g = groups.setdefault(
            pid,
            {
                "id": pid,
                "name": pid,
                "files": [],
                "statuses": [],
                "all_removals": True,
                "git_managed": bool(item.get("git_managed")),
            },
        )
        g["files"].append(item["path"])
        g["statuses"].append(item.get("status") or "identical")
        if item.get("status") not in {"identical", "machine"} and not item.get("removal"):
            g["all_removals"] = False
        if item.get("git_managed"):
            g["git_managed"] = True
    out = []
    for pid, g in sorted(groups.items()):
        if pid == PLUGIN_ID:
            continue
        statuses = [s for s in g["statuses"] if s not in {"identical", "machine"}]
        status = _rollup_statuses(g["statuses"])
        if not status:
            continue
        removal = bool(g["all_removals"])
        out.append(
            {
                "id": pid,
                "name": pid,
                "status": status,
                "removal": removal,
                "files": g["files"],
                "file_count": len(g["files"]),
                "changed_count": len(statuses),
                "git_managed": g["git_managed"],
                # Plugins carry executable code; incoming ones require explicit opt-in, never a default-checked Apply.
                "default_apply": False,
                "default_publish": status in {"local", "added-local", "differs", "both"} and not removal,
            }
        )
    return out


def file_bundles(files: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Group plugin trees, hook dirs, and similar folders into one checkbox each."""
    buckets: dict[str, dict[str, Any]] = {}

    def bucket_for(path: str) -> tuple[str, str, str] | None:
        parts = path.split("/")
        if path.startswith("plugins/") and len(parts) >= 2 and parts[1]:
            pid = parts[1]
            if pid == PLUGIN_ID:
                return None
            return "plugin:" + pid, "plugin", pid
        if path.startswith("omarchy/hooks/") and len(parts) >= 3:
            event = parts[2]
            return "hooks:" + event, "hooks", event.replace(".d", "")
        if path.startswith("omarchy/agents/"):
            return "agents", "agents", "Agent helpers"
        if path.startswith("omarchy/branding/"):
            return "branding", "branding", "Branding"
        if path.startswith("omarchy/extensions/"):
            return "extensions", "extensions", "Menu extensions"
        if path.startswith("bin/") and len(parts) >= 2:
            return "bin", "bin", "Helper scripts"
        return None

    for item in files:
        spec = bucket_for(item.get("path") or "")
        if not spec:
            continue
        bid, kind, title = spec
        b = buckets.setdefault(
            bid,
            {
                "id": bid,
                "kind": kind,
                "plugin_id": title if kind == "plugin" else "",
                "name": title,
                "files": [],
                "statuses": [],
                "all_removals": True,
            },
        )
        b["files"].append(item["path"])
        b["statuses"].append(item.get("status") or "identical")
        if item.get("status") not in {"identical", "machine"} and not item.get("removal"):
            b["all_removals"] = False

    out = []
    for bid, b in sorted(buckets.items()):
        status = _rollup_statuses(b["statuses"])
        if not status:
            continue
        changed = [s for s in b["statuses"] if s not in {"identical", "machine"}]
        n = len(changed)
        removal = bool(b["all_removals"])
        plural = "s" if n != 1 else ""
        if removal:
            where = "here" if status in {"local", "added-local"} else "in the repo"
            summary = f"Removed {where} · {n} file{plural}"
        elif b["kind"] == "plugin":
            if status == "added-repo":
                summary = f"New plugin · {n} file{'s' if n != 1 else ''}"
            elif status == "added-local":
                summary = f"New on this machine · {n} file{'s' if n != 1 else ''}"
            else:
                summary = f"Plugin updates · {n} file{'s' if n != 1 else ''}"
        elif b["kind"] == "hooks":
            summary = f"{n} hook file{'s' if n != 1 else ''}"
        else:
            summary = f"{n} file{'s' if n != 1 else ''}"
        out.append(
            {
                "id": b["id"],
                "kind": b["kind"],
                "plugin_id": b["plugin_id"],
                "name": b["name"],
                "summary": summary,
                "status": status,
                "removal": removal,
                "files": [p for p, s in zip(b["files"], b["statuses"]) if s not in {"identical", "machine"}],
                "changed_count": n,
                # Hooks/agents/branding/extensions/bin run code or steer an agent;
                # incoming bundles require explicit opt-in, never a default-checked Apply.
                "default_apply": False,
                "default_publish": status in {"local", "added-local", "differs"} and not removal,
            }
        )
    return out


AI_TOOL_NAMES = {"claude": "Claude", "codex": "Codex", "agents": "Agents", "gemini": "Gemini", "hermes": "Hermes"}
CATEGORY_ORDER = (
    "plugins",
    "themes",
    "ai",
    "shortcuts",
    "hyprland",
    "shell",
    "terminals",
    "apps",
    "hooks",
    "scripts",
    "display",
    "other",
)
CATEGORY_TITLES = {
    "plugins": "Plugins",
    "themes": "Themes",
    "ai": "AI skills, agents and instructions",
    "shortcuts": "Keyboard shortcuts",
    "hyprland": "Hyprland settings",
    "shell": "Shell and bar",
    "terminals": "Terminals",
    "apps": "Application lists",
    "hooks": "Hooks",
    "scripts": "Helper scripts",
    "display": "Display layout (this machine only)",
    "other": "Other",
}
TERMINAL_NAMES = {
    "terminals/alacritty.toml": "Alacritty",
    "terminals/ghostty.config": "Ghostty",
    "terminals/kitty.conf": "Kitty",
    "terminals/foot.ini": "Foot",
}
PACKAGE_NAMES = {
    "packages/pacman.txt": "Arch packages",
    "packages/aur.txt": "AUR packages",
    "packages/flatpak.txt": "Flatpak apps",
}
VIDEO_SUFFIXES = (".mp4", ".webm", ".mkv", ".mov", ".gif")


def catalogue_key(rel: str) -> tuple[str, str, str]:
    """(entry id, category, display name) for the catalogue entry a path belongs to."""
    parts = rel.split("/")
    if rel.startswith("plugins/") and len(parts) >= 3:
        return "plugin:" + parts[1], "plugins", parts[1]
    if rel == THEME_REL:
        return "active-theme", "themes", "Active theme"
    if rel.startswith("omarchy/themes/") and len(parts) >= 4:
        return "theme:" + parts[2], "themes", theme_display_name(parts[2])
    if rel.startswith("ai/") and len(parts) >= 3:
        tool = AI_TOOL_NAMES.get(parts[1], parts[1].title())
        if len(parts) >= 4 and parts[2] in AI_DIRS:
            name = parts[3][:-3] if len(parts) == 4 and parts[3].endswith(".md") else parts[3]
            kind = parts[2][:-1] if parts[2].endswith("s") else parts[2]
            return f"ai:{parts[1]}/{parts[2]}/{name}", "ai", f"{tool} {kind}: {name}"
        return f"ai:{parts[1]}/instructions", "ai", f"{tool} instructions"
    if rel == "hypr/bindings.lua":
        return "file:" + rel, "shortcuts", "All shortcuts (whole bindings.lua)"
    if rel in MACHINE_LOCAL_PATHS:
        return "file:" + rel, "display", FILE_SUMMARIES.get(rel, rel)
    if rel.startswith("hypr/"):
        return "file:" + rel, "hyprland", FILE_SUMMARIES.get(rel, Path(rel).name)
    if rel in {"omarchy/shell.json", "omarchy/shell.toml"}:
        return "file:" + rel, "shell", FILE_SUMMARIES.get(rel, rel)
    if rel.startswith("omarchy/branding/"):
        return "branding", "shell", "Branding text"
    if rel.startswith("omarchy/extensions/"):
        return "extensions", "shell", "Menu extensions"
    if rel.startswith("omarchy/agents/"):
        return "omarchy-agents", "ai", "Omarchy agent helpers"
    if rel.startswith("terminals/"):
        return "file:" + rel, "terminals", TERMINAL_NAMES.get(rel, Path(rel).name)
    if rel.startswith("packages/"):
        return "file:" + rel, "apps", PACKAGE_NAMES.get(rel, Path(rel).name)
    if rel.startswith("omarchy/hooks/") and len(parts) >= 4:
        event = parts[2][:-2] if parts[2].endswith(".d") else parts[2]
        return "hooks:" + event, "hooks", f"{event} hooks"
    if rel.startswith("bin/") and len(parts) == 2:
        return "bin:" + parts[1], "scripts", parts[1]
    return "file:" + rel, "other", rel


ENTRY_STATE_LABELS = {
    "same": "Same here",
    "new": "New on this machine if applied",
    "update": "Repo has a newer version",
    "changed-here": "Changed on this machine",
    "only-here": "Only on this machine",
    "conflict": "Changed on both sides",
    "removed-in-repo": "Deleted in the repo",
    "removed-here": "Deleted on this machine",
    "not-picked": "In the repo, not picked for this machine",
}


def _file_size(path: str) -> int:
    try:
        st = os.lstat(path)
    except OSError:
        return 0
    return st.st_size if stat.S_ISREG(st.st_mode) else 0


def _entry_state(rows: list[dict[str, Any]]) -> str:
    changed = [r for r in rows if r.get("status") not in {"identical", "machine"}]
    in_repo = any(r.get("repo_exists") for r in rows)
    here = any(r.get("local_exists") for r in rows)
    if not changed:
        return "same" if (in_repo or here) else "same"
    statuses = [str(r.get("status")) for r in changed]
    rolled = _rollup_statuses(statuses) or "differs"
    if all(r.get("removal") for r in changed):
        return "removed-in-repo" if rolled in {"repo", "added-repo"} else "removed-here"
    if rolled == "both":
        return "conflict"
    if not in_repo:
        return "only-here"
    if not here:
        if all(r.get("not_picked") for r in changed):
            return "not-picked"
        return "new"
    if rolled in {"local", "added-local"}:
        return "changed-here"
    return "update"


def build_catalogue(
    ctx: Context,
    repo: Path,
    files: list[dict[str, Any]],
    shortcuts: list[dict[str, Any]],
    hidden_keys: set[str],
) -> dict[str, Any]:
    """Everything in the repo and on this machine as items a person can pick
    one by one: each plugin, each theme, each AI skill/agent, each shortcut,
    each terminal, each package list. Every entry carries the exact files an
    apply or publish of that entry would touch, so choosing it changes those
    files and nothing else."""
    groups: dict[str, dict[str, Any]] = {}
    for item in files:
        rel = str(item.get("path") or "")
        if not rel or rel.startswith(f"plugins/{PLUGIN_ID}/"):
            continue
        entry_id, category, name = catalogue_key(rel)
        g = groups.setdefault(entry_id, {"id": entry_id, "category": category, "name": name, "rows": []})
        g["rows"].append(item)

    entries: list[dict[str, Any]] = []
    repo_slug = read_theme_slug(repo / THEME_REL, within=repo)
    local_slug = read_theme_slug(ctx.theme_name_path, within=ctx.home)
    for entry_id, g in groups.items():
        rows = g["rows"]
        changed = [r for r in rows if r.get("status") not in {"identical", "machine"}]
        apply_files = sorted(
            r["path"]
            for r in changed
            if (r.get("repo_exists") or (r.get("removal") and r.get("status") == "repo"))
            and not (g["category"] == "themes" and is_executable_payload(r["path"]))
        )
        publish_files = sorted(
            r["path"]
            for r in changed
            if r.get("local_exists") or (r.get("removal") and r.get("status") == "local")
        )
        repo_bytes = sum(_file_size(r["repo_path"]) for r in rows if r.get("repo_exists"))
        local_bytes = sum(_file_size(r["local_path"]) for r in rows if r.get("local_exists"))
        n_repo = sum(1 for r in rows if r.get("repo_exists"))
        n_local = sum(1 for r in rows if r.get("local_exists"))
        state = _entry_state(rows)
        name = g["name"]
        detail_bits: list[str] = []
        if entry_id.startswith("plugin:"):
            pid = entry_id[7:]
            manifest = load_json(repo / "plugins" / pid / "manifest.json", default=None, within=repo) or load_json(
                ctx.config_plugins / pid / "manifest.json", default=None, within=ctx.home
            )
            if isinstance(manifest, dict):
                name = str(manifest.get("name") or name)
                if manifest.get("version"):
                    detail_bits.append("v" + str(manifest.get("version")))
                if manifest.get("description"):
                    detail_bits.append(str(manifest.get("description"))[:120])
        theme_names: dict[str, str] = {}
        if entry_id == "active-theme":
            theme_names = {
                "theme_repo": theme_display_name(repo_slug or local_slug) or "—",
                "theme_here": theme_display_name(local_slug) if repo_slug and local_slug and repo_slug != local_slug else "",
            }
            if repo_slug and local_slug and repo_slug != local_slug:
                name = f"Active theme: {theme_display_name(repo_slug)} (here: {theme_display_name(local_slug)})"
            else:
                name = f"Active theme: {theme_display_name(repo_slug or local_slug) or '—'}"
        size_n = n_repo or n_local
        size_b = repo_bytes or local_bytes
        if entry_id != "active-theme":
            detail_bits.append(f"{size_n} file{'s' if size_n != 1 else ''} · {human_bytes(size_b)}")
        if g["category"] == "themes" and entry_id.startswith("theme:"):
            videos = sum(1 for r in rows if r["path"].lower().endswith(VIDEO_SUFFIXES))
            if videos:
                detail_bits.append(f"{videos} video{'s' if videos != 1 else ''}")
            if entry_id[6:] == repo_slug:
                detail_bits.append("active in the repo")
        portable = all(r.get("portable", True) for r in rows)
        hidden = bool(changed) and all(r.get("hidden") for r in changed)
        runs_code = (
            g["category"] in {"plugins", "hooks", "scripts"}
            or entry_id in {"extensions", "omarchy-agents"}
            or any(is_skill_payload(r["path"]) for r in rows)
        )
        entries.append(
            {
                "id": entry_id,
                "kind": "files",
                "category": g["category"],
                "name": name,
                "detail": " · ".join(detail_bits),
                "state": state,
                "state_label": ENTRY_STATE_LABELS.get(state, state),
                "in_repo": n_repo > 0,
                "on_machine": n_local > 0,
                "apply_files": apply_files,
                "publish_files": publish_files,
                "can_apply": bool(apply_files),
                "can_publish": bool(publish_files),
                "repo_bytes": repo_bytes,
                "local_bytes": local_bytes,
                "files": len(rows),
                "runs_code": runs_code,
                "machine_specific": not portable,
                "hidden": hidden,
                **theme_names,
            }
        )
    for sc in shortcuts:
        status = str(sc.get("status") or "")
        state = {
            "added-repo": "new",
            "repo": "update",
            "added-local": "only-here",
            "local": "changed-here",
            "both": "conflict",
        }.get(status, "update")
        can_apply = bool(sc.get("repo_raw"))
        can_publish = bool(sc.get("local_raw"))
        entries.append(
            {
                "id": "shortcut:" + str(sc.get("keys")),
                "kind": "shortcut",
                "keys": sc.get("keys"),
                "category": "shortcuts",
                "name": f"{sc.get('keys')} — {sc.get('label')}",
                "detail": str(sc.get("detail") or ""),
                "state": state,
                "state_label": ENTRY_STATE_LABELS.get(state, state),
                "in_repo": can_apply,
                "on_machine": can_publish,
                "apply_files": [],
                "publish_files": [],
                "can_apply": can_apply,
                "can_publish": can_publish,
                "repo_bytes": 0,
                "local_bytes": 0,
                "files": 0,
                "runs_code": False,
                "machine_specific": False,
                "hidden": bool(sc.get("hidden")),
            }
        )
    order = {c: i for i, c in enumerate(CATEGORY_ORDER)}
    entries.sort(key=lambda e: (order.get(e["category"], 99), e["kind"] != "files", e["name"].lower()))
    categories = []
    for cat in CATEGORY_ORDER:
        mine = [e for e in entries if e["category"] == cat]
        if not mine:
            continue
        categories.append(
            {
                "id": cat,
                "title": CATEGORY_TITLES[cat],
                "count": len(mine),
                "in_repo": sum(1 for e in mine if e["in_repo"]),
                "to_apply": sum(1 for e in mine if e["can_apply"]),
                "not_picked": sum(1 for e in mine if e["state"] == "not-picked"),
                "to_publish": sum(1 for e in mine if e["can_publish"]),
            }
        )
    return {"entries": entries, "categories": categories}


def resolve_catalogue_items(
    catalogue: dict[str, Any], item_ids: list[str], direction: str
) -> tuple[set[str], list[str], bool]:
    """Turn picked catalogue ids into the exact files and shortcut keys to sync.
    Unknown ids, or ids with nothing to do in this direction, are an error:
    a typo must not silently sync less (or more) than the owner picked."""
    by_id = {e["id"]: e for e in catalogue.get("entries") or []}
    files: set[str] = set()
    keys: list[str] = []
    include_machine = False
    unknown = [i for i in item_ids if i not in by_id]
    if unknown:
        raise SyncError(
            "Not in the catalogue: " + ", ".join(unknown[:5]) + ". Run `config_sync.py catalogue` to list item ids.",
            extra={"unknown_items": unknown},
        )
    for item_id in item_ids:
        e = by_id[item_id]
        if e["kind"] == "shortcut":
            if (direction == "apply" and e["can_apply"]) or (direction == "publish" and e["can_publish"]):
                keys.append(str(e["keys"]))
            continue
        chosen = e["apply_files"] if direction == "apply" else e["publish_files"]
        files.update(chosen)
        if e.get("machine_specific") and chosen:
            include_machine = True
    return files, keys, include_machine


def category_of_path(rel: str) -> str:
    return catalogue_key(rel)[1]


def plugin_id_from_path(rel: str) -> str:
    if not rel.startswith("plugins/"):
        return ""
    parts = rel.split("/")
    return parts[1] if len(parts) > 1 else ""


def expand_plugin_paths(files: list[dict[str, Any]], plugin_ids: list[str], direction: str) -> set[str]:
    wanted = set(plugin_ids)
    out: set[str] = set()
    for item in files:
        pid = plugin_id_from_path(item["path"])
        if pid not in wanted:
            continue
        removal = bool(item.get("removal"))
        if direction == "apply" and (item.get("repo_exists") or (removal and item.get("status") == "repo")):
            out.add(item["path"])
        elif direction == "publish" and (item.get("local_exists") or (removal and item.get("status") == "local")):
            out.add(item["path"])
    return out


def expand_theme_paths(files: list[dict[str, Any]], direction: str, slug: str | None = None) -> set[str]:
    """Files that make the active theme work: theme.name plus that one theme's
    folder. Other themes are separate catalogue items and are never pulled in
    by choosing the active theme."""
    out: set[str] = set()
    for item in files:
        if item.get("group") != "theme":
            continue
        rel = str(item.get("path") or "")
        if slug is not None and rel != THEME_REL and not rel.startswith(f"omarchy/themes/{slug}/"):
            continue
        if direction == "apply" and item.get("repo_exists"):
            # The theme checkbox must not smuggle runnable code onto the
            # machine; scripts inside a theme overlay need their own opt-in.
            if is_executable_payload(item["path"]):
                continue
            out.add(item["path"])
        elif direction == "publish" and item.get("local_exists"):
            out.add(item["path"])
    return out


def apply_omarchy_theme(slug: str, dry_run: bool) -> str:
    slug = (slug or "").strip()
    if dry_run or not slug:
        return ""
    if not re.match(r"^[a-zA-Z0-9_][a-zA-Z0-9._-]*$", slug) or slug.startswith("-"):
        return "Invalid theme slug"
    binary = shutil.which("omarchy")
    if not binary:
        return "omarchy CLI not found; theme name was copied but not applied"
    try:
        result = run_bounded([binary, "theme", "set", "--", slug], timeout=90)
    except subprocess.TimeoutExpired:
        return f"omarchy theme set {slug} timed out"
    if result.returncode != 0:
        err = (result.stderr or result.stdout or "failed").strip()
        return err or f"omarchy theme set {slug} failed"
    return "ok"


def inspect_repo(ctx: Context, repo: Path, prefer_local: bool = False) -> dict[str, Any]:
    validation = validate_repo(repo)
    tree_root = ctx.home if prefer_local else repo
    hypr_root = ctx.config_hypr if prefer_local else repo / "hypr"
    omarchy_root = ctx.config_omarchy if prefer_local else repo / "omarchy"
    plugins_dir = ctx.config_plugins if prefer_local else repo / "plugins"
    shortcuts: list[dict[str, str]] = []
    bindings = hypr_root / "bindings.lua"
    if bindings.is_file():
        shortcuts = parse_shortcuts(read_text(bindings, within=tree_root))

    plugins = []
    if plugins_dir.is_dir():
        for child in sorted(plugins_dir.iterdir()):
            manifest_path = child / "manifest.json"
            if not child.is_dir() or not manifest_path.is_file():
                continue
            manifest = load_json(manifest_path, default={}, within=tree_root) or {}
            plugins.append(
                {
                    "id": manifest.get("id") or child.name,
                    "name": manifest.get("name") or child.name,
                    "version": manifest.get("version") or "",
                    "description": manifest.get("description") or "",
                    "kinds": manifest.get("kinds") or [],
                }
            )

    bar = {"position": "", "widgets": {"left": [], "center": [], "right": []}}
    idle = {}
    shell = load_json(omarchy_root / "shell.json", default={}, within=tree_root) or {}
    if isinstance(shell, dict):
        idle = shell.get("idle") or {}
        bar_cfg = shell.get("bar") or {}
        bar["position"] = bar_cfg.get("position") or ""
        layout = bar_cfg.get("layout") or {}
        for section in ("left", "center", "right"):
            ids = []
            for entry in layout.get(section) or []:
                if isinstance(entry, dict) and entry.get("id"):
                    ids.append(entry["id"])
                elif isinstance(entry, str):
                    ids.append(entry)
            bar["widgets"][section] = ids

    hooks = []
    hooks_root = omarchy_root / "hooks"
    if hooks_root.is_dir():
        for event_dir in sorted(hooks_root.iterdir()):
            if not event_dir.is_dir():
                continue
            event = event_dir.name[:-2] if event_dir.name.endswith(".d") else event_dir.name
            for hook in sorted(event_dir.iterdir()):
                if hook.is_file() and not hook.name.startswith("."):
                    hooks.append(
                        {
                            "event": event,
                            "name": hook.name,
                            "sample": hook.name.endswith(".sample"),
                        }
                    )

    bins = []
    repo_bin = repo / "bin"
    if repo_bin.is_dir():
        bins = [p.name for p in sorted(repo_bin.iterdir()) if p.is_file()]

    terminals = []
    for rel, local in terminal_map(ctx).items():
        present = local.is_file() if prefer_local else (repo / rel).is_file()
        if present:
            terminals.append(Path(rel).stem.replace("ghostty.config", "ghostty"))

    configs = []
    for item in collect_inventory(ctx, repo):
        wanted = item["local_exists"] if prefer_local else item["repo_exists"]
        if item["group"] in {"hypr", "omarchy", "terminal"} and wanted:
            configs.append(
                {
                    "path": item["path"],
                    "summary": item["summary"],
                    "portable": item["portable"],
                    "group": item["group"],
                }
            )

    return {
        "valid": validation["valid"],
        "score": validation["score"],
        "reasons": validation["reasons"],
        "empty": is_seedable_empty(repo),
        "source": "local" if prefer_local else "repo",
        "shortcuts": shortcuts,
        "plugins": plugins,
        "bar": bar,
        "idle": idle,
        "hooks": hooks,
        "bins": bins,
        "terminals": terminals,
        "configs": configs,
        "theme": inspect_theme(ctx, repo, prefer_local=prefer_local),
    }


def inspect_theme(ctx: Context, repo: Path, prefer_local: bool = False) -> dict[str, Any]:
    local_slug = read_theme_slug(ctx.theme_name_path, within=ctx.home)
    repo_slug = read_theme_slug(repo / THEME_REL, within=repo)
    slug = local_slug if prefer_local else (repo_slug or local_slug)
    custom = bool(slug) and (
        (ctx.user_themes / slug).is_dir() or (repo / "omarchy" / "themes" / slug).is_dir()
    )
    return {
        "slug": slug,
        "display": theme_display_name(slug) or "—",
        "local_slug": local_slug,
        "repo_slug": repo_slug,
        "custom": custom,
    }


def git_status_fields(repo: Path, fetch_error: str | None = None) -> dict[str, Any]:
    branch = git_out(repo, "rev-parse", "--abbrev-ref", "HEAD") or "HEAD"
    head = git_out(repo, "rev-parse", "--short", "HEAD")
    head_full = git_out(repo, "rev-parse", "HEAD")
    subject = git_out(repo, "log", "-1", "--pretty=%s")
    head_committed_at = git_out(repo, "log", "-1", "--format=%cI")
    dirty = bool(git_out(repo, "status", "--porcelain"))
    ahead = 0
    behind = 0
    remote_head = ""
    remote_committed_at = ""
    upstream = git_out(repo, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
    if upstream:
        counts = git_out(repo, "rev-list", "--left-right", "--count", f"HEAD...{upstream}")
        if counts:
            parts = counts.split()
            if len(parts) == 2:
                ahead = int(parts[0])
                behind = int(parts[1])
        remote_head = git_out(repo, "rev-parse", "--short", upstream)
        remote_committed_at = git_out(repo, "log", "-1", "--format=%cI", upstream)
    conflicts = []
    merge_head = repo / ".git" / "MERGE_HEAD"
    if merge_head.exists() or (repo / ".git" / "rebase-merge").exists() or (repo / ".git" / "rebase-apply").exists():
        unmerged = "\n".join(p for p in git_out(repo, "diff", "-z", "--name-only", "--diff-filter=U").split("\0") if p)
        conflicts = [line for line in unmerged.splitlines() if line.strip()]
    remotes = git_out(repo, "remote", "get-url", "origin")
    return {
        "branch": branch,
        "head": head,
        "head_full": head_full,
        "head_subject": subject,
        "head_committed_at": head_committed_at,
        "dirty": dirty,
        "ahead": ahead,
        "behind": behind,
        "remote_head": remote_head,
        "remote_committed_at": remote_committed_at or head_committed_at,
        "upstream": upstream,
        "conflicts": conflicts,
        "origin_url": remotes,
        "fetch_error": fetch_error,
        "merge_error": None,
    }


def integrate_remote(repo: Path, git_fields: dict[str, Any]) -> dict[str, Any]:
    """Pull origin into the clone whenever git can do it without a decision.

    Two machines publishing in turn leaves the clone both ahead and behind, but
    they almost never touch the same lines, so the merge is mechanical. Only a
    real content conflict is worth asking the user about; anything git can settle
    on its own is settled here so Apply and Publish keep working.
    """
    if not git_fields["behind"] or git_fields["dirty"] or git_fields["conflicts"]:
        return git_fields
    target = git_fields["upstream"] or "FETCH_HEAD"
    if git_fields["ahead"]:
        ensure_git_identity(repo)
        args = ["merge", "--no-edit", target]
    else:
        args = ["merge", "--ff-only", target]
    result = run_git(repo, args, timeout=MERGE_TIMEOUT, disk_root=repo, network=True)
    if result.returncode == 0:
        return git_status_fields(repo, git_fields.get("fetch_error"))
    fresh = git_status_fields(repo, git_fields.get("fetch_error"))
    if fresh["conflicts"]:
        # Leave the merge in progress: the per-file resolve UI finishes it.
        return fresh
    run_git(repo, ["merge", "--abort"], timeout=20)
    git_fields = git_status_fields(repo, git_fields.get("fetch_error"))
    git_fields["merge_error"] = git_error_message(args, result)
    return git_fields


_GARBAGE_FREED = [0]


def fetch_repo(repo: Path, managed: bool = False) -> str | None:
    """Fetch origin with progress and a stall timeout instead of a fixed one.

    In the plugin-managed clone the fetch is blob-less (a partial clone): only
    commits and folder listings come down here, and file contents arrive when
    a merge or checkout needs them. A theme repo with hundreds of MB of
    wallpaper history then fetches in seconds and the clone does not carry old
    versions of every video. A user's own checkout is never converted."""
    _GARBAGE_FREED[0] += clean_git_garbage(repo)
    args = ["fetch", "--prune", "--progress"]
    if managed:
        args.append("--filter=blob:none")
    args.append("origin")
    result = run_git(repo, args, timeout=FETCH_TIMEOUT, disk_root=repo, network=True)
    if result.returncode != 0:
        return git_error_message(["fetch"], result)
    return None


def is_managed_clone(ctx: Context, repo: Path) -> bool:
    try:
        return repo.resolve() == ctx.default_clone.resolve()
    except OSError:
        return False


def default_apply_status(status: str) -> bool:
    return status in {"repo", "added-repo", "differs"}


def default_publish_status(status: str) -> bool:
    return status in {"local", "added-local", "differs"}


def annotate_diff(
    ctx: Context, repo: Path, state: dict[str, Any], skipped: list[dict[str, Any]] | None = None
) -> dict[str, Any]:
    stored = state.get("file_hashes") or {}
    hidden_keys = set(state.get("hidden") or [])
    progress("Comparing this machine with the repo…", phase="scan", force=True)
    files = []
    counts = {
        "identical": 0,
        "local": 0,
        "repo": 0,
        "both": 0,
        "added-local": 0,
        "added-repo": 0,
        "differs": 0,
        "machine": 0,
        "changed": 0,
        "hidden": 0,
        "not-picked": 0,
    }
    if skipped is None:
        skipped = []
    known_at_baseline = baseline_paths(repo, state) if stored else None
    for item in collect_inventory(ctx, repo, skipped=skipped):
        status = classify_file(item, stored.get(item["path"]))
        item["status"] = status
        item["hidden"] = is_hidden_item("f", item["path"], hidden_keys)
        # Already in the repo the last time this machine synced, yet never
        # brought here: the person left it out, so it is not news.
        item["not_picked"] = bool(
            status == "added-repo" and known_at_baseline is not None and item["path"] in known_at_baseline
        )
        plugin_id = plugin_id_from_path(item["path"])
        item["default_apply"] = (
            default_apply_status(status)
            and not item["not_picked"]
            and item["portable"]
            and item["repo_exists"]
            and not item.get("git_managed")
            and not item["hidden"]
            and not is_bundled_path(item["path"])
            and not is_executable_payload(item["path"])
        )
        item["default_publish"] = default_publish_status(status) and item["local_exists"] and not item["hidden"]
        # A tracked file gone from one side is a removal, not a one-sided edit:
        # publishing it deletes it from the repo, applying it deletes it here.
        # Never default-checked above — a delete is always an explicit tick.
        item["removal"] = (status == "local" and not item["local_exists"]) or (
            status == "repo" and not item["repo_exists"]
        )
        if status not in {"identical", "machine"}:
            item["preview"] = ""  # The panel uses semantic changes, not full file diffs.
            sem_summary, changes = summarize_file_diff(
                item["path"],
                Path(item["local_path"]),
                Path(item["repo_path"]),
                status,
                local_within=ctx.home,
                repo_within=repo,
            )
            item["semantic_summary"] = sem_summary
            item["changes"] = changes
            if sem_summary:
                item["summary"] = sem_summary
            if not item["hidden"] and not item["not_picked"]:
                counts["changed"] += 1
        else:
            item["preview"] = ""
            item["semantic_summary"] = ""
            item["changes"] = []
        if item["not_picked"] and not item["hidden"]:
            counts["not-picked"] = counts.get("not-picked", 0) + 1
        elif not item["hidden"]:
            counts[status] = counts.get(status, 0) + 1
        elif status not in {"identical", "machine"}:
            counts["hidden"] = counts.get("hidden", 0) + 1
        files.append(item)
    shortcuts = shortcut_diff(
        ctx.config_hypr / "bindings.lua",
        repo / "hypr" / "bindings.lua",
        stored.get("hypr/bindings.lua"),
        local_within=ctx.home,
        repo_within=repo,
    )
    for s in shortcuts:
        s["hidden"] = is_hidden_item("s", s["keys"], hidden_keys)
    drop_bindings_file_without_shortcut_diffs(files, counts, shortcuts)
    plugins = plugin_groups(files)
    for plugin in plugins:
        manifest = load_json(repo / "plugins" / plugin["id"] / "manifest.json", default=None, within=repo) or load_json(
            ctx.config_plugins / plugin["id"] / "manifest.json", default=None, within=ctx.home
        )
        if isinstance(manifest, dict) and manifest.get("name"):
            plugin["name"] = str(manifest.get("name"))
        plugin["hidden"] = is_hidden_item("p", plugin["id"], hidden_keys)
    bundles = file_bundles(files)
    names = {p["id"]: p["name"] for p in plugins}
    for bundle in bundles:
        if bundle["kind"] == "plugin" and bundle["plugin_id"] in names:
            bundle["name"] = names[bundle["plugin_id"]]
        bundle["hidden"] = is_hidden_item("g", bundle["id"], hidden_keys)
    theme_files = [f for f in files if f.get("group") == "theme"]
    theme_diff = None
    if any(f.get("status") not in {"identical", "machine"} for f in theme_files):
        name_item = next((f for f in theme_files if f["path"] == THEME_REL), None)
        statuses = [f.get("status") for f in theme_files if f.get("status") not in {"identical", "machine"}]
        unique = set(statuses)
        if "both" in unique or ("local" in unique and "repo" in unique) or ("added-local" in unique and "added-repo" in unique):
            status = "both"
        elif unique <= {"local", "added-local"}:
            status = "added-local" if "added-local" in unique else "local"
        elif unique <= {"repo", "added-repo"}:
            status = "added-repo" if "added-repo" in unique else "repo"
        else:
            status = "differs"
        local_slug = read_theme_slug(ctx.theme_name_path, within=ctx.home)
        repo_slug = read_theme_slug(repo / THEME_REL, within=repo)
        slug = repo_slug or local_slug
        theme_diff = {
            "id": "selected",
            "slug": slug,
            "display": theme_display_name(slug) or slug,
            "local_slug": local_slug,
            "repo_slug": repo_slug,
            "status": status,
            "files": [f["path"] for f in theme_files],
            "custom": any(f["path"].startswith("omarchy/themes/") for f in theme_files),
            "default_apply": (status in {"repo", "added-repo", "differs"} or (name_item or {}).get("default_apply")) and not is_hidden_item("t", "selected", hidden_keys),
            "default_publish": (status in {"local", "added-local", "differs"} or (name_item or {}).get("default_publish")) and not is_hidden_item("t", "selected", hidden_keys),
            "hidden": is_hidden_item("t", "selected", hidden_keys),
        }
    return {
        "files": files,
        "counts": counts,
        "shortcuts": shortcuts,
        "plugins": plugins,
        "bundles": bundles,
        "theme": theme_diff,
        "hidden": list(hidden_keys),
        "catalogue": build_catalogue(ctx, repo, files, shortcuts, hidden_keys),
        "skipped": skipped,
    }


def build_report(
    direction: str,
    done_paths: list[str],
    diff: dict[str, Any],
    left_out: list[dict[str, Any]],
    shortcut_keys: list[str] | None = None,
    preview: bool = False,
) -> dict[str, Any]:
    """What an apply or publish moved, grouped the way the catalogue is, and
    what it left out with the reason, for the panel's result card and the CLI.
    A preview (dry run) measures the side the files would come from."""
    by_path = {f["path"]: f for f in diff.get("files") or []}
    groups: dict[str, dict[str, Any]] = {}
    total_bytes = 0
    for rel in done_paths:
        entry_id, category, name = catalogue_key(rel)
        f = by_path.get(rel) or {}
        dest_key = "repo_path" if direction == "publish" else "local_path"
        source_key = "local_path" if direction == "publish" else "repo_path"
        size = _file_size(f.get(source_key if preview else dest_key) or "")
        total_bytes += size
        g = groups.setdefault(
            category, {"category": category, "title": CATEGORY_TITLES.get(category, category), "files": 0, "bytes": 0, "items": []}
        )
        g["files"] += 1
        g["bytes"] += size
        label = theme_display_name(entry_id[6:]) if entry_id.startswith("theme:") else name
        if entry_id.startswith("plugin:"):
            label = entry_id[7:]
        if label not in g["items"]:
            g["items"].append(label)
    if shortcut_keys:
        g = groups.setdefault(
            "shortcuts", {"category": "shortcuts", "title": CATEGORY_TITLES["shortcuts"], "files": 0, "bytes": 0, "items": []}
        )
        for k in shortcut_keys:
            if k not in g["items"]:
                g["items"].append(k)
    order = {c: i for i, c in enumerate(CATEGORY_ORDER)}
    moved = sorted(groups.values(), key=lambda g: order.get(g["category"], 99))
    unchanged = sum(1 for f in diff.get("files") or [] if f.get("status") == "identical")
    return {
        "direction": direction,
        "moved": moved,
        "files": len(done_paths),
        "bytes": total_bytes,
        "unchanged_files": unchanged,
        "left_out": left_out[:200],
        "left_out_count": len(left_out),
    }


HELD_BACK_UNSYNCED = (
    "the repo has a different version and this machine has not synced it before, "
    "so Send did not replace it; pick a side in Choose items"
)
HELD_BACK_REPO_NEWER = "the repo has a newer version from another machine; receive it, or pick a side in Choose items"


def full_send_outgoing() -> set[str]:
    """What Send this machine overwrites in the repo. Never a file that only
    differs with no common history (a never-synced machine's own copy): the
    repo stays the source of truth until the owner picks a side."""
    return {"local", "added-local", "both"}


def publish_left_out(
    diff: dict[str, Any], chosen_paths: set[str], include_machine: bool, full_send: bool = False
) -> list[dict[str, Any]]:
    """Local changes a publish did not send because of a rule, not a choice.
    After a full Send it also names what the repo kept because it is newer or
    because this machine never synced it."""
    out = list(diff.get("skipped") or [])
    if full_send:
        for f in diff.get("files") or []:
            if f["path"] in chosen_paths or f.get("hidden") or not (f.get("local_exists") and f.get("repo_exists")):
                continue
            if not (f.get("portable", True) or include_machine) or f.get("local_hash") == f.get("repo_hash"):
                continue
            if f.get("status") == "differs":
                out.append({"path": f["path"], "reason": HELD_BACK_UNSYNCED, "bytes": 0})
            elif f.get("status") == "repo":
                out.append({"path": f["path"], "reason": HELD_BACK_REPO_NEWER, "bytes": 0})
        for sc in diff.get("shortcuts") or []:
            if sc.get("hidden"):
                continue
            label = "hypr/bindings.lua: " + str(sc.get("keys") or "")
            if sc.get("status") == "differs":
                out.append({"path": label, "reason": HELD_BACK_UNSYNCED, "bytes": 0})
            elif sc.get("status") == "repo":
                out.append({"path": label, "reason": HELD_BACK_REPO_NEWER, "bytes": 0})
    for f in diff.get("files") or []:
        if f["path"] in chosen_paths or not f.get("local_exists"):
            continue
        differs_machine = f.get("status") == "machine" and f.get("local_hash") != f.get("repo_hash")
        if f.get("status") not in {"local", "added-local", "differs", "both"} and not differs_machine:
            continue
        if f.get("hidden"):
            out.append({"path": f["path"], "reason": "you chose to ignore it (Hidden list)", "bytes": 0})
        elif not f.get("portable", True) and not include_machine:
            out.append(
                {
                    "path": f["path"],
                    "reason": "display layout is machine-specific; tick Display layout in Choose items to send it",
                    "bytes": 0,
                }
            )
    return out


def drop_bindings_file_without_shortcut_diffs(
    files: list[dict[str, Any]], counts: dict[str, int], shortcuts: list[dict[str, Any]]
) -> None:
    """Ignore hypr/bindings.lua when every effective keybind already matches.

    Comment, order, and cherry-pick-section drift still change the file hash, but
    the Changes list is per-shortcut. Counting that file as incoming left the
    header on "Incoming updates" with an empty review list.
    """
    if any(not s.get("hidden") for s in shortcuts):
        return
    for item in files:
        if item.get("path") != "hypr/bindings.lua":
            continue
        status = str(item.get("status") or "identical")
        if status in {"identical", "machine"}:
            return
        hidden = bool(item.get("hidden"))
        item["status"] = "identical"
        item["preview"] = ""
        item["default_apply"] = False
        item["default_publish"] = False
        if hidden:
            counts["hidden"] = max(0, int(counts.get("hidden") or 0) - 1)
        else:
            counts["changed"] = max(0, int(counts.get("changed") or 0) - 1)
            counts[status] = max(0, int(counts.get(status) or 0) - 1)
            counts["identical"] = int(counts.get("identical") or 0) + 1
        return


def baseline_paths(repo: Path, state: dict[str, Any]) -> set[str] | None:
    """Paths the repo held when this machine last synced with it: at the
    commit it last applied or sent, or, for state written before that was
    recorded, the commit in place when it last published. None when no such
    commit can be found, so every repo-only item then counts as new."""
    commits: list[str] = []
    for key in ("baseline_commit", "last_applied_commit"):
        c = str(state.get(key) or "").strip()
        if c and c not in commits:
            commits.append(c)
    if state.get("last_publish_at"):
        c = git_out(repo, "rev-list", "-1", "--before=" + str(state["last_publish_at"]), "HEAD")
        if c and c not in commits:
            commits.append(c)
    found: set[str] | None = None
    for c in commits:
        # -z: names come back raw, NUL-separated. Without it git quotes and
        # octal-escapes non-ASCII names ("guia de a\303\247\303\243o.txt"), and
        # they never match the paths on disk.
        listing = git_out(repo, "ls-tree", "-r", "-z", "--name-only", "--full-tree", c, timeout=30)
        if listing:
            found = (found or set()) | {p for p in listing.split("\0") if p}
    return found


def _plural(n: int, word: str) -> str:
    return f"{n} {word}{'' if n == 1 else 's'}"


def sync_reason(
    sync_state: str,
    git_fields: dict[str, Any],
    diff: dict[str, Any],
    state: dict[str, Any],
) -> str:
    """One plain sentence on why the status says what it says, so the label
    never contradicts ahead/behind without an explanation."""
    counts = diff.get("counts") or {}
    head = str(git_fields.get("head") or "")
    ahead = int(git_fields.get("ahead") or 0)
    behind = int(git_fields.get("behind") or 0)
    last_applied = str(state.get("last_applied_commit") or "")[:7]
    visible = [f for f in diff.get("files") or [] if not f.get("hidden")]

    def names(statuses: set[str]) -> str:
        paths = [f["path"] for f in visible if f.get("status") in statuses and not f.get("not_picked")]
        shown = ", ".join(paths[:3])
        return shown + (f" and {len(paths) - 3} more" if len(paths) > 3 else "")

    not_picked = int(counts.get("not-picked") or 0)
    them = "it" if not_picked == 1 else "them"
    left_note = (
        f" {_plural(not_picked, 'file')} in the repo {'is' if not_picked == 1 else 'are'} not on this machine "
        f"because you did not pick {them}; tick {them} in Choose to bring {them} here."
        if not_picked
        else ""
    )
    newer = int(counts.get("repo") or 0)
    new = int(counts.get("added-repo") or 0)
    local_n = int(counts.get("local") or 0) + int(counts.get("added-local") or 0)
    if sync_state == "in-sync":
        return f"This machine matches the repo at {head}." + left_note if head else "This machine matches the repo." + left_note
    if sync_state == "conflicts":
        return f"Git could not merge {_plural(len(git_fields.get('conflicts') or []), 'file')}. Pick a side for each in Choose."
    if sync_state == "remote-ahead":
        if behind:
            return f"Origin has {_plural(behind, 'commit')} this clone has not merged yet. Refresh to take them."
        bits = []
        if newer:
            bits.append(f"{_plural(newer, 'file')} changed in the repo since this machine last synced")
        if new:
            bits.append(f"{_plural(new, 'file')} {'is' if new == 1 else 'are'} new in the repo")
        since = f" (last applied here: {last_applied})" if last_applied and last_applied != head else ""
        return (
            f"The clone is at {head}, the same commit as origin, but "
            + " and ".join(bits or ["the repo has files this machine has not taken"])
            + since
            + f": {names({'repo', 'added-repo'})}. Apply them from Choose."
            + left_note
        )
    if sync_state == "local-ahead":
        if ahead:
            return f"The clone has {_plural(ahead, 'commit')} not pushed to origin yet. Send to push them."
        if local_n:
            return (
                f"{_plural(local_n, 'file')} changed on this machine since it last synced: "
                f"{names({'local', 'added-local'})}. Send them from Choose."
            )
        if git_fields.get("dirty"):
            return "The clone has uncommitted changes. Send to commit and push them."
    if sync_state == "diverged":
        return (
            "This machine and the repo both changed since the last sync: "
            f"{names({'both', 'local', 'added-local', 'repo', 'added-repo'})}. Decide item by item in Choose."
        )
    if sync_state == "ready":
        differs = int(counts.get("differs") or 0)
        if not state.get("file_hashes"):
            return "Nothing has been synced on this machine yet. Choose what to apply or send."
        return (
            f"{_plural(differs, 'file')} differ{'s' if differs == 1 else ''} from the repo with no record of an earlier "
            f"sync: {names({'differs'})}. Pick a side for each in Choose." + left_note
        )
    return ""


def rollup_sync_state(git_fields: dict[str, Any], counts: dict[str, int], has_baseline: bool) -> str:
    if git_fields.get("conflicts"):
        return "conflicts"
    both = counts.get("both", 0)
    local_n = counts.get("local", 0) + counts.get("added-local", 0)
    repo_n = counts.get("repo", 0) + counts.get("added-repo", 0)
    differs = counts.get("differs", 0)
    if not has_baseline:
        if differs or local_n or repo_n or both:
            return "ready"
        if git_fields.get("behind"):
            return "remote-ahead"
        if git_fields.get("ahead") or git_fields.get("dirty"):
            return "local-ahead"
        return "in-sync"
    if both or (local_n and repo_n):
        return "diverged"
    if git_fields.get("behind") or repo_n:
        return "remote-ahead" if not local_n else "diverged"
    if local_n or git_fields.get("ahead") or git_fields.get("dirty"):
        return "local-ahead"
    if differs:
        return "ready"
    return "in-sync"


def build_snapshot(ctx: Context, fetch: bool = False, integrate: bool = True) -> dict[str, Any]:
    """Status, inventory and catalogue. With integrate=False (the background
    update check) origin is fetched but not merged: a slim clone then gets
    only commits and folder listings, and no file contents, until the owner
    refreshes, receives or applies."""
    state = load_state(ctx)
    if not state.get("clone_path"):
        return ok(
            {
                "configured": False,
                "sync_state": "not-configured",
                "status": {
                    "configured": False,
                    "sync_state": "not-configured",
                    "repo_url": "",
                    "clone_path": "",
                },
                "inspect": None,
                "diff": {"files": [], "counts": {}, "hidden": []},
                "hidden": [],
            }
        )
    repo = configured_repo(ctx, state)
    fetch_error = None
    _GARBAGE_FREED[0] += clean_git_garbage(repo)
    if fetch and state.get("repo_url") and not Path(state.get("repo_url", "")).exists():
        fetch_error = fetch_repo(repo, managed=is_managed_clone(ctx, repo))
    git_fields = git_status_fields(repo, fetch_error)
    if integrate:
        git_fields = integrate_remote(repo, git_fields)
    validation = validate_repo(repo)
    empty = is_seedable_empty(repo)
    inspect = inspect_repo(ctx, repo, prefer_local=empty)
    diff = annotate_diff(ctx, repo, state)
    sync_state = rollup_sync_state(git_fields, diff["counts"], has_baseline=bool(state.get("file_hashes")))
    if empty:
        sync_state = "empty"
    elif not validation["valid"]:
        sync_state = "invalid"
    reason = sync_reason(sync_state, git_fields, diff, state)
    status = {
        "configured": True,
        "sync_state": sync_state,
        "empty": empty,
        "repo_url": state.get("repo_url") or git_fields.get("origin_url") or "",
        "clone_path": str(repo),
        "using_existing_clone": bool(state.get("using_existing_clone")),
        "connected_at": state.get("connected_at"),
        "last_apply_at": state.get("last_apply_at"),
        "last_publish_at": state.get("last_publish_at"),
        "last_applied_commit": (state.get("last_applied_commit") or "")[:7],
        "hostname": socket.gethostname(),
        **git_fields,
        "valid": validation["valid"],
        "reasons": validation["reasons"],
        "counts": diff["counts"],
        "local_changes": diff["counts"].get("local", 0) + diff["counts"].get("added-local", 0),
        "repo_changes": diff["counts"].get("repo", 0) + diff["counts"].get("added-repo", 0),
        "both_changed": diff["counts"].get("both", 0),
        "unknown_differs": diff["counts"].get("differs", 0),
        "not_picked": diff["counts"].get("not-picked", 0),
        "sync_reason": reason,
        "baseline_commit": (state.get("baseline_commit") or "")[:7],
        "shortcut_changes": len([s for s in (diff.get("shortcuts") or []) if not s.get("hidden")]),
        "plugin_changes": len([p for p in (diff.get("plugins") or []) if not p.get("hidden")]),
        "hidden": state.get("hidden") or [],
        "hidden_count": len(state.get("hidden") or []),
        "plugin_version": PLUGIN_VERSION,
        "storage": storage_status(ctx, repo),
        "undo_available": bool(state.get("last_apply_backup")),
        "last_apply_backup": state.get("last_apply_backup") or "",
        "has_baseline": bool(state.get("file_hashes")),
        "receive_all": receive_all_preview(diff) if not state.get("file_hashes") else None,
    }
    return ok(
        {
            "configured": True,
            "sync_state": sync_state,
            "status": status,
            "inspect": inspect,
            "diff": diff,
            "hidden": state.get("hidden") or [],
        }
    )


def storage_status(ctx: Context, repo: Path) -> dict[str, Any]:
    worktree = repo_worktree_bytes(repo)
    git_dir = repo / ".git"
    history = _tree_disk_usage(git_dir) if git_dir.is_dir() and not git_dir.is_symlink() else 0
    partial = git_out(repo, "config", "--get", "remote.origin.promisor") == "true"
    limits = current_limits()
    try:
        free = shutil.disk_usage(repo).free
    except OSError:
        free = 0
    return {
        "worktree_bytes": worktree,
        "history_bytes": history,
        "clone_bytes": worktree + history,
        "partial_clone": partial,
        "managed": is_managed_clone(ctx, repo),
        "limits": limits,
        "limit_bytes": limits["max_clone_mib"] * MIB,
        "near_limit": (worktree + history) > 0.8 * limits["max_clone_mib"] * MIB,
        "free_bytes": free,
        "cleaned_bytes": _GARBAGE_FREED[0],
    }


def cmd_snapshot(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    return build_snapshot(ctx, fetch=bool(args.fetch), integrate=not getattr(args, "check_only", False))


def cmd_connect(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    source_raw = ""
    if getattr(args, "stdin", False):
        # Quickshell keeps the process stdin open after writing the URL.  Read
        # just that newline-terminated value instead of waiting forever for EOF.
        source_raw = sys.stdin.readline(MAX_URL_INPUT_BYTES).strip()
    if not source_raw:
        source_raw = " ".join(args.args).strip() or (args.url or "")
    kind, value = normalize_source(source_raw)
    ctx.state_dir.mkdir(parents=True, exist_ok=True)

    if kind == "path":
        repo = Path(value)
        if not (repo / ".git").exists() and not (repo / ".git").is_file():
            # allow worktrees / git files
            probe = run_git(repo, ["rev-parse", "--is-inside-work-tree"])
            if probe.returncode != 0:
                raise SyncError(f"{repo} is not a git repository.")
        return finish_connect(ctx, repo, git_out(repo, "remote", "get-url", "origin") or str(repo), using_existing=True, fetch=True)

    clean_url, cred_file = prepare_git_credentials(ctx, value)
    clone_path = ctx.default_clone
    existing_state = load_state(ctx)
    previous_clone: Path | None = None
    if clone_path.exists() and _clone_is_unfinished(clone_path):
        # Left by an interrupted first download in an older version.
        _remove_managed_clone(ctx, clone_path)
    if clone_path.exists() and (clone_path / ".git").exists():
        current_origin = git_out(clone_path, "remote", "get-url", "origin")
        same = (
            current_origin.rstrip("/") == clean_url.rstrip("/")
            or current_origin.rstrip("/").removesuffix(".git") == clean_url.rstrip("/").removesuffix(".git")
        )
        if same:
            persist_git_credential_helper(clone_path, cred_file)
            fetch_error = fetch_repo(clone_path, managed=True)
            if fetch_error:
                raise SyncError(fetch_error)
            result = run_git(clone_path, ["pull", "--ff-only"], timeout=MERGE_TIMEOUT, disk_root=clone_path, network=True)
            if result.returncode != 0 and "on-disk budget" in (result.stderr or ""):
                raise SyncError(git_error_message(["pull", "--ff-only"], result))
        else:
            # Different remote: move the old clone aside rather than deleting blindly.
            previous_clone = ctx.state_dir / f"repo.bak.{int(time.time())}"
            clone_path.rename(previous_clone)
            clone_path = ctx.default_clone
            try:
                _clone_managed(ctx, cred_file, clean_url, clone_path)
            except BaseException:
                if previous_clone.exists() and not ctx.default_clone.exists():
                    previous_clone.rename(ctx.default_clone)
                raise
            persist_git_credential_helper(clone_path, cred_file)
    else:
        _remove_managed_clone(ctx, clone_path)
        _clone_managed(ctx, cred_file, clean_url, clone_path)
        persist_git_credential_helper(clone_path, cred_file)

    try:
        snap = finish_connect(ctx, clone_path, clean_url, using_existing=False, fetch=False)
        snap["message"] = snap.get("message") or f"Linked {clean_url}"
        return snap
    except SyncError:
        if not existing_state.get("using_existing_clone"):
            _remove_managed_clone(ctx, clone_path)
        if previous_clone is not None and previous_clone.exists() and not ctx.default_clone.exists():
            previous_clone.rename(ctx.default_clone)
        raise


def _clone_managed(ctx: Context, cred_file: Path | None, clean_url: str, clone_path: Path) -> None:
    """Clone into the plugin-managed path. Any failure (git error, a stall,
    a timeout, a disk budget) removes whatever the clone left behind, so a
    Retry starts from nothing instead of a .git whose HEAD never got set."""
    try:
        result = run_git(
            None,
            [*git_cred_config_args(cred_file), "clone", "--progress", "--filter=blob:none", "--", clean_url, str(clone_path)],
            timeout=CLONE_TIMEOUT,
            cwd=ctx.state_dir,
            disk_root=clone_path,
            network=True,
        )
    except BaseException:
        _remove_managed_clone(ctx, clone_path)
        raise
    if result.returncode != 0:
        _remove_managed_clone(ctx, clone_path)
        raise SyncError(git_error_message(["clone", clean_url], result))


def _clone_is_unfinished(clone: Path) -> bool:
    """git clone writes HEAD as refs/heads/.invalid until it knows the remote's
    branch; a clone interrupted before then still has it."""
    try:
        head = (clone / ".git" / "HEAD").read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return False
    return head == "ref: refs/heads/.invalid"


def finish_connect(ctx: Context, repo: Path, repo_url: str, using_existing: bool, fetch: bool) -> dict[str, Any]:
    validation = validate_repo(repo)
    empty = is_seedable_empty(repo)
    if not validation["valid"] and not empty:
        raise SyncError(
            "That git repo is not an Omarchy config repo, and it is not empty either. "
            "Use a private repo that is empty (to seed from this machine) or one that already "
            "has hypr/ configs plus shell.json, plugins/, or apply.sh.",
            extra={"validation": validation},
        )
    state = {
        "repo_url": repo_url,
        "clone_path": str(repo),
        "using_existing_clone": using_existing,
        "connected_at": now_iso(),
        "file_hashes": {},
        "hostname": socket.gethostname(),
        "empty_seed": empty,
    }
    save_state(ctx, state)
    snap = build_snapshot(ctx, fetch=fetch)
    snap["connected"] = True
    snap["validation"] = validation
    snap["empty"] = empty
    if empty:
        snap["message"] = (
            "Linked an empty private repo. Review the Configs tab "
            "(this machine), then Publish to seed the repo. Keep it private."
        )
    return snap


def cmd_disconnect(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    deleted = purge_saved_settings(ctx)
    return ok({"disconnected": True, "deleted_clone": deleted})


def copy_mapped_file(
    item: dict[str, Any],
    direction: str,
    src_root: Path | None = None,
    dst_root: Path | None = None,
    budget: ByteBudget | None = None,
) -> None:
    src = Path(item["repo_path"] if direction == "apply" else item["local_path"])
    dst = Path(item["local_path"] if direction == "apply" else item["repo_path"])
    # Every check is bound to the inode actually touched: the source is opened
    # O_NOFOLLOW, S_ISREG/size run via fstat on that descriptor, containment
    # is rechecked through /proc/self/fd, and the bytes are read from the same
    # descriptor with a running budget. The destination side mirrors it: the
    # parent directory is reached by a descriptor-relative walk with
    # containment verified at every hop, and the temp file plus the final
    # rename are dir_fd-relative to that descriptor, so a symlinked parent
    # swapped in concurrently cannot redirect the write.
    flags = (
        os.O_RDONLY
        | getattr(os, "O_CLOEXEC", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    try:
        src_fd = os.open(str(src), flags)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise SyncError(f"Refusing to copy symlink: {src}") from exc
        raise SyncError(f"Missing source file: {src}") from exc
    dir_fd: int | None = None
    try:
        st = os.fstat(src_fd)
        if not stat.S_ISREG(st.st_mode):
            raise SyncError(f"Refusing to copy non-regular file: {src}")
        if st.st_size > MAX_SYNC_FILE_BYTES:
            raise SyncError(f"Refusing to copy oversized file: {src}")
        if src_root is not None:
            proc_link = f"/proc/self/fd/{src_fd}"
            if not os.path.lexists(proc_link):
                raise SyncError("Cannot verify copy containment without /proc; refusing to copy.")
            actual = Path(os.path.realpath(proc_link))
            if not actual.is_relative_to(src_root.resolve()):
                raise SyncError(f"Refusing to copy {src}: it resolves outside {src_root}")
        # Only helper-script and hook trees — both explicit opt-in — ever get the
        # executable bit; a script smuggled anywhere else lands non-executable.
        # A skill's own scripts keep the bit they had at the source, in both
        # directions, so git records it and the other machine gets it back.
        source_exec = bool(st.st_mode & stat.S_IXUSR)
        target_mode = (
            0o755
            if (
                direction == "apply"
                and (item["path"].startswith("bin/") or item["path"].startswith("omarchy/hooks/"))
            )
            or ((item["path"].startswith("bin/") or is_skill_payload(item["path"])) and source_exec)
            else 0o600
        )
        if dst_root is not None:
            try:
                rel = dst.relative_to(dst_root)
            except ValueError as exc:
                raise SyncError(f"Refusing to write {dst}: outside {dst_root}") from exc
            dir_fd = _open_dir_bound(dst_root, rel.parent)
            dst_name = rel.name
        else:
            ensure_parent(dst)
            dir_fd = os.open(str(dst.parent), os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_CLOEXEC", 0))
            dst_name = dst.name

        def body(tmp_fd: int) -> None:
            remaining = MAX_SYNC_FILE_BYTES + 1
            while True:
                chunk = os.read(src_fd, min(1024 * 1024, remaining))
                if not chunk:
                    break
                written = _write_all(tmp_fd, chunk)
                remaining -= written
                if budget is not None:
                    budget.consume(written)
                if remaining <= 0:
                    raise SyncError(f"Refusing to copy {src}: it grew past the size limit during the copy.")

        _replace_at(dir_fd, dst_name, target_mode, body)
    finally:
        os.close(src_fd)
        if dir_fd is not None:
            os.close(dir_fd)


def _prune_empty_parents(root: Path, rel_parent: Path) -> None:
    """Drop directories left empty by a removal, up to but never including root,
    so a removed plugin does not leave an empty plugins/<id>/ behind. Each rmdir
    is dir_fd-relative to a containment-verified parent, and a non-empty or
    vanished directory simply stops the walk."""
    parts = list(rel_parent.parts)
    while parts:
        try:
            dir_fd = _open_dir_bound(root, Path(*parts[:-1]), create=False)
        except SyncError:
            return
        try:
            os.rmdir(parts[-1], dir_fd=dir_fd)
        except OSError:
            return
        finally:
            os.close(dir_fd)
        parts.pop()


def remove_mapped_file(item: dict[str, Any], direction: str, dst_root: Path) -> bool:
    """Delete the file this item stands for on the receiving side.

    Anchored exactly like copy_mapped_file's destination: the parent is reached
    by a descriptor-relative walk with containment verified at every hop and the
    unlink is dir_fd-relative, so a symlinked parent swapped in concurrently
    cannot redirect the delete. Returns False when there was nothing to remove.
    """
    dst = Path(item["local_path"] if direction == "apply" else item["repo_path"])
    try:
        rel = dst.relative_to(dst_root)
    except ValueError as exc:
        raise SyncError(f"Refusing to delete {dst}: outside {dst_root}") from exc
    if not rel.parts:
        raise SyncError(f"Refusing to delete {dst}")
    try:
        dir_fd = _open_dir_bound(dst_root, rel.parent, create=False)
    except SyncError:
        return False
    try:
        try:
            st = os.lstat(rel.name, dir_fd=dir_fd)
        except FileNotFoundError:
            return False
        if not stat.S_ISREG(st.st_mode):
            raise SyncError(f"Refusing to delete non-regular file: {dst}")
        os.unlink(rel.name, dir_fd=dir_fd)
    finally:
        os.close(dir_fd)
    _prune_empty_parents(dst_root, rel.parent)
    return True


def backup_local(
    ctx: Context,
    files: list[dict[str, Any]],
    budget: ByteBudget | None = None,
    manifest: list[dict[str, Any]] | None = None,
) -> Path:
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    backup_dir = ctx.home / ".config" / f"omarchy-backup.{stamp}"
    n = 1
    while backup_dir.exists():
        n += 1
        backup_dir = ctx.home / ".config" / f"omarchy-backup.{stamp}-{n}"
    copied = 0
    for item in files:
        src = Path(item["local_path"])
        # The open is bound to $HOME: O_NOFOLLOW covers the leaf, and the
        # /proc/self/fd containment recheck covers symlinked parents, so a
        # path that resolves outside the home tree is skipped instead of
        # copying unrelated local data into the backup.
        src_fd = _open_bound(src, MAX_SYNC_FILE_BYTES, within=ctx.home)
        if src_fd is None:
            continue
        try:
            rel = Path(item["path"])
            # Map back into a backup tree that mirrors ~/.config and ~/.local/bin
            if item["path"].startswith("bin/"):
                dest = backup_dir / "local-bin" / rel.name
            elif item["path"].startswith("terminals/"):
                dest = backup_dir / "terminals" / rel.name
            elif item["path"].startswith("plugins/"):
                dest = backup_dir / "omarchy" / rel
            else:
                dest = backup_dir / rel

            def body(tmp_fd: int) -> None:
                # Hard byte budget during the copy itself: the fstat size
                # check bounds what the file was at open time, this bounds
                # what it becomes if it grows while being copied.
                remaining = MAX_SYNC_FILE_BYTES + 1
                while True:
                    chunk = os.read(src_fd, min(1024 * 1024, remaining))
                    if not chunk:
                        break
                    written = _write_all(tmp_fd, chunk)
                    remaining -= written
                    if budget is not None:
                        budget.consume(written)
                    if remaining <= 0:
                        raise SyncError(
                            f"Backup aborted: {src} grew past the size limit while it was being copied."
                        )

            mode = 0o600
            try:
                mode = stat.S_IMODE(os.fstat(src_fd).st_mode) or 0o600
            except OSError:
                pass
            _write_within(ctx.home, dest, 0o600, body)
        finally:
            os.close(src_fd)
        copied += 1
        if manifest is not None:
            manifest.append(
                {
                    "path": item["path"],
                    "local_path": str(src),
                    "backup": str(dest.relative_to(backup_dir)),
                    "mode": mode,
                }
            )
    backup_dir.mkdir(parents=True, exist_ok=True)
    atomic_write_text(
        backup_dir / "README.txt",
        f"Omarchy Sync Mesh backup of {copied} files at {now_iso()}\n",
        mode=0o600,
        within=ctx.home,
    )
    return backup_dir


def _check_operation_size(paths: list[str], what: str) -> None:
    """Upfront pathname estimate of an apply/publish selection so an oversized
    selection fails before any file is backed up or replaced. Only a
    pre-filter: the ByteBudget on the copies is the enforcement."""
    total = 0
    for raw in paths:
        try:
            st = os.lstat(raw)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode):
            total += st.st_size
    if total > MAX_SYNC_TOTAL_BYTES:
        limit_mib = MAX_SYNC_TOTAL_BYTES // MIB
        suggested = max(limit_mib * 2, (total // MIB) + 512)
        raise SyncError(
            f"Nothing was changed: this {what.lower()} would copy {human_bytes(total)}, above the "
            f"{limit_mib} MiB per-operation size limit. Select fewer items, or "
            + raise_limit_hint("max_operation_mib", suggested)
            + ".",
            extra={"limit": "max_operation_mib", "suggested_mib": suggested},
        )


def check_free_space(dest_root: Path, paths: list[str], what: str) -> None:
    """Refuse before touching anything when the destination disk cannot hold
    the selection plus a safety margin."""
    need = 0
    for raw in paths:
        try:
            st = os.lstat(raw)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode):
            need += st.st_size
    try:
        free = shutil.disk_usage(dest_root).free
    except OSError:
        return
    if need + FREE_SPACE_MARGIN_BYTES > free:
        raise SyncError(
            f"Nothing was changed: this {what.lower()} needs {human_bytes(need)} but only "
            f"{human_bytes(free)} is free on {dest_root}. Free some space, then press Retry.",
            extra={"retryable": True},
        )


def strip_plugin_git_dirs(repo: Path) -> None:
    """Drop accidental .git dirs copied along with plugins before committing.

    Deletion is anchored to a verified descriptor for the clone's plugins/
    tree and every plugin dir is opened O_NOFOLLOW, so a repo that commits
    plugins/<x> as a symlink cannot steer the rmtree at a .git directory
    elsewhere on the machine; the rmtree itself descends dir_fd-relative."""
    plugins_dir = repo / "plugins"
    if not plugins_dir.is_dir() or plugins_dir.is_symlink():
        return
    try:
        plugins_fd = _open_dir_bound(repo, Path("plugins"), create=False)
    except SyncError:
        return
    try:
        for name in os.listdir(plugins_fd):
            try:
                child_fd = os.open(
                    name,
                    os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0),
                    dir_fd=plugins_fd,
                )
            except OSError:
                continue  # symlinked or non-directory entry: leave it alone
            try:
                st = os.stat(".git", dir_fd=child_fd, follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    shutil.rmtree(".git", ignore_errors=True, dir_fd=child_fd)
            except OSError:
                pass
            finally:
                os.close(child_fd)
    finally:
        os.close(plugins_fd)


def selected_items(diff_files: list[dict[str, Any]], wanted: set[str] | None, include_machine: bool, direction: str) -> list[dict[str, Any]]:
    chosen = []
    for item in diff_files:
        rel = item["path"]
        if wanted is not None:
            if rel not in wanted:
                continue
        else:
            if item.get("hidden"):
                continue
            if direction == "apply" and not item.get("default_apply"):
                continue
            if direction == "publish" and not item.get("default_publish"):
                continue
        if not include_machine and not item["portable"]:
            continue
        if direction == "apply" and not item["repo_exists"] and wanted is None:
            continue
        if direction == "publish" and not item["local_exists"] and wanted is None:
            continue
        chosen.append(item)
    return chosen


def parse_files_arg(raw: str | None, explicit: bool = False) -> set[str] | None:
    if raw is None or raw == "":
        return set() if explicit else None
    parts = [p.strip() for p in raw.split(",") if p.strip() and validate_safe_rel_path(p.strip())]
    return set(parts)


def extract_widget_entry(shell_data: Any) -> tuple[str | None, dict[str, Any] | None, int]:
    if not isinstance(shell_data, dict):
        return None, None, -1
    bar = shell_data.get("bar") or {}
    layout = bar.get("layout") or {}
    for section in ("left", "center", "right"):
        entries = layout.get(section) or []
        for idx, entry in enumerate(entries):
            entry_id = entry.get("id") if isinstance(entry, dict) else entry
            if entry_id == PLUGIN_ID:
                saved = dict(entry) if isinstance(entry, dict) else {"id": PLUGIN_ID}
                return section, saved, idx
    return None, None, -1


def restore_widget_entry(
    shell_path: Path,
    section: str | None,
    entry: dict[str, Any] | None,
    index: int,
    within: Path | None = None,
) -> None:
    if not entry or not shell_path.is_file():
        return
    data = load_json(shell_path, default=None, within=within)
    if not isinstance(data, dict):
        return
    current_section, _, _ = extract_widget_entry(data)
    if current_section:
        return
    bar = data.setdefault("bar", {})
    layout = bar.setdefault("layout", {})
    target = section or "right"
    entries = list(layout.get(target) or [])
    insert_at = index if 0 <= index <= len(entries) else len(entries)
    # Prefer sitting next to the tray if we lost the original index.
    if index < 0:
        for i, existing in enumerate(entries):
            eid = existing.get("id") if isinstance(existing, dict) else existing
            if eid in {"gladimdim.tray", "omarchy.tray"}:
                insert_at = i + 1
                break
    entries.insert(insert_at, entry)
    layout[target] = entries
    write_json(shell_path, data, within=within)


def reload_desktop() -> dict[str, str]:
    notes = {}
    hypr = shutil.which("hyprctl")
    if hypr:
        result = run_bounded([hypr, "reload"], timeout=20)
        notes["hyprctl"] = "ok" if result.returncode == 0 else (result.stderr or result.stdout or "failed").strip()
    shell = shutil.which("omarchy-shell")
    if shell:
        for cmd in (["shell", "reloadConfig"], ["shell", "rescanPlugins"]):
            result = run_bounded([shell, *cmd], timeout=20)
            notes[" ".join(cmd)] = "ok" if result.returncode == 0 else (result.stderr or result.stdout or "failed").strip()
    return notes


def cmd_apply(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    state = load_state(ctx)
    repo = configured_repo(ctx, state)
    dry_run = bool(getattr(args, "dry_run", False))
    git_fields = refresh_clone(ctx, repo, dry_run)
    if git_fields["conflicts"]:
        raise SyncError(
            "The git clone has merge conflicts. Resolve them before applying.",
            extra={"conflicts": git_fields["conflicts"]},
        )
    if git_fields["behind"] and not dry_run:
        raise SyncError(
            git_fields.get("merge_error")
            or "The clone has uncommitted changes, so origin could not be merged in. Open the clone and clean it up, then Apply.",
            extra={"ahead": git_fields["ahead"], "behind": git_fields["behind"]},
        )
    diff = annotate_diff(ctx, repo, state)
    explicit = bool(getattr(args, "explicit", False))
    shortcut_keys = [s for s in (getattr(args, "shortcut", None) or []) if s]
    plugin_ids = [p for p in (getattr(args, "plugin", None) or []) if p]
    wanted = parse_files_arg(args.files, explicit=explicit)
    picked_items = [i for i in (getattr(args, "item", None) or []) if i]
    if picked_items:
        item_files, item_keys, item_machine = resolve_catalogue_items(diff["catalogue"], picked_items, "apply")
        wanted = set() if wanted is None else set(wanted)
        wanted |= item_files
        shortcut_keys = shortcut_keys + [k for k in item_keys if k not in shortcut_keys]
        if item_machine:
            args.include_machine = True
    if plugin_ids:
        extra = expand_plugin_paths(diff["files"], plugin_ids, "apply")
        wanted = set() if wanted is None else set(wanted)
        wanted |= extra
    if getattr(args, "theme", False) or (wanted is not None and THEME_REL in wanted):
        extra_theme = expand_theme_paths(diff["files"], "apply", read_theme_slug(repo / THEME_REL, within=repo))
        wanted = set() if wanted is None else set(wanted)
        wanted |= extra_theme
    if shortcut_keys and wanted is not None:
        wanted.discard("hypr/bindings.lua")
    unresolved_both = [
        i
        for i in diff["files"]
        if not i.get("hidden") and i["status"] == "both" and (i["portable"] or args.include_machine) and (wanted is None or i["path"] in wanted)
    ]
    if unresolved_both and wanted is None:
        raise SyncError(
            "Some files changed on both this machine and the repo. Pick Keep local or Take repo for each, then Apply.",
            extra={"both": [i["path"] for i in unresolved_both]},
        )
    chosen = selected_items(diff["files"], wanted, bool(args.include_machine), "apply")
    if shortcut_keys:
        chosen = [i for i in chosen if i["path"] != "hypr/bindings.lua"]
    if dry_run:
        # A preview: no backup, no file written, no state recorded, no reload.
        return dry_run_preview("apply", chosen, shortcut_keys, diff, [], git_fields)
    if not chosen and not shortcut_keys:
        snap = build_snapshot(ctx, fetch=False)
        snap["applied"] = []
        snap["removed"] = []
        snap["message"] = (
            "Nothing to apply: the items you picked are already the same on this machine."
            if picked_items
            else "Nothing to apply."
        )
        return snap

    shell_path = ctx.config_omarchy / "shell.json"
    section, widget_entry, widget_index = extract_widget_entry(load_json(shell_path, default={}, within=ctx.home))
    backup_targets = [i for i in chosen if i["local_exists"]]
    bindings_local = ctx.config_hypr / "bindings.lua"
    if shortcut_keys and bindings_local.is_file():
        backup_targets.append(
            {
                "path": "hypr/bindings.lua",
                "local_path": str(bindings_local),
                "local_exists": True,
            }
        )
    # Aggregate budget for the whole operation (backup + installed files), so
    # the per-file cap cannot be multiplied by the inventory cap. The upfront
    # estimate fails before anything is touched; the running budget is the
    # enforcement, decremented by bytes actually written.
    _check_operation_size(
        [i["repo_path"] for i in chosen if not i.get("removal")] + [i["local_path"] for i in backup_targets],
        "Apply",
    )
    check_free_space(ctx.home, [i["repo_path"] for i in chosen if not i.get("removal")], "Apply")
    budget = ByteBudget(MAX_SYNC_TOTAL_BYTES, "Apply")
    backed_up: list[dict[str, Any]] = []
    previous_hashes = dict(state.get("file_hashes") or {})
    previous_theme = read_theme_slug(ctx.theme_name_path, within=ctx.home)
    if backup_targets:
        progress(f"Backing up {len(backup_targets)} files before changing them…", phase="backup", force=True)
    backup_dir = backup_local(ctx, backup_targets, budget=budget, manifest=backed_up)
    created_before = [
        {"path": i["path"], "local_path": i["local_path"]}
        for i in chosen
        if not i["local_exists"] and not i.get("removal")
    ]
    if shortcut_keys and not bindings_local.is_file():
        created_before.append({"path": "hypr/bindings.lua", "local_path": str(bindings_local)})
    applied = []
    removed = []
    total_items = len(chosen)
    for n_item, item in enumerate(chosen, 1):
        progress(f"Applying {n_item} of {total_items}: {item['path']}", phase="apply")
        if item.get("removal"):
            # Backed up just above with the rest of the selection.
            if remove_mapped_file(item, "apply", ctx.home):
                removed.append(item["path"])
                applied.append(item["path"])
            continue
        if not Path(item["repo_path"]).is_file():
            continue
        copy_mapped_file(item, "apply", src_root=repo, dst_root=ctx.home, budget=budget)
        applied.append(item["path"])
    if shortcut_keys:
        if merge_shortcuts_file(
            bindings_local,
            repo / "hypr" / "bindings.lua",
            shortcut_keys,
            dest_within=ctx.home,
            source_within=repo,
        ):
            applied.append("hypr/bindings.lua")
    restore_widget_entry(shell_path, section, widget_entry, widget_index, within=ctx.home)

    # Refresh hashes for every tracked file after apply.
    post = collect_inventory(ctx, repo)
    hashes = dict(state.get("file_hashes") or {})
    applied_set = set(applied)
    for item in post:
        live = file_hash(Path(item["local_path"]), item["path"], within=ctx.home) if Path(item["local_path"]).is_file() else None
        if item["path"] in applied_set and live:
            hashes[item["path"]] = live
        elif not item["portable"]:
            # Machine-specific files were left alone; freeze the local copy
            # as the baseline so they stop looking like incoming diffs.
            if item["local_hash"]:
                hashes[item["path"]] = item["local_hash"]
        elif item["local_exists"] and item["repo_exists"] and item["local_hash"] == item["repo_hash"] and item["local_hash"]:
            hashes[item["path"]] = item["local_hash"]
    for rel in removed:
        hashes.pop(rel, None)
    state["file_hashes"] = hashes
    state["last_apply_at"] = now_iso()
    state["last_applied_commit"] = git_fields.get("head_full") or git_out(repo, "rev-parse", "HEAD")
    state["baseline_commit"] = state["last_applied_commit"]
    created = []
    for c in created_before:
        h = sha256_file(Path(c["local_path"]), within=ctx.home)
        if h:
            created.append({**c, "hash": h})
    write_json(
        backup_dir / "manifest.json",
        {
            "format": "omarchy-sync-mesh-backup",
            "version": 1,
            "created_at": now_iso(),
            "applied": applied,
            "restore": backed_up,
            "created": created,
            "previous_file_hashes": previous_hashes,
            "previous_theme": previous_theme,
            "undone": False,
        },
        within=ctx.home,
    )
    state["last_apply_backup"] = str(backup_dir)
    save_state(ctx, state)
    notes = {}
    if not args.dry_run and not getattr(args, "no_reload", False):
        notes = reload_desktop()
        if THEME_REL in applied:
            slug = read_theme_slug(ctx.theme_name_path, within=ctx.home)
            theme_note = apply_omarchy_theme(slug, dry_run=False)
            if theme_note:
                notes["theme"] = theme_note
    snap = build_snapshot(ctx, fetch=False)
    snap["applied"] = applied
    snap["backup_dir"] = str(backup_dir)
    snap["reload"] = notes
    theme_msg = ""
    if THEME_REL in applied:
        slug = read_theme_slug(ctx.theme_name_path, within=ctx.home)
        if slug:
            theme_msg = f" Theme set to {theme_display_name(slug)}."
    left_out = [s for s in (diff.get("skipped") or []) if "symbolic link" not in s["reason"] and "never copies itself" not in s["reason"]]
    snap["report"] = build_report("apply", [p for p in applied if p != "hypr/bindings.lua" or not shortcut_keys], diff, left_out, shortcut_keys)
    snap["undo_available"] = True
    snap["message"] = (
        f"Applied {len(applied)} file{'s' if len(applied) != 1 else ''} from the repo"
        + (f" ({len(removed)} removed from this machine)" if removed else "")
        + f".{theme_msg} Backup: {home_relative(ctx, backup_dir)}. Use Undo last apply to put things back."
    )
    snap["removed"] = removed
    return snap


def ensure_git_identity(repo: Path) -> None:
    name = git_out(repo, "config", "user.name") or git_out(None, "config", "--global", "user.name")
    email = git_out(repo, "config", "user.email") or git_out(None, "config", "--global", "user.email")
    if not name:
        run_git(repo, ["config", "user.name", os.environ.get("USER") or "omarchy"], check=True)
    if not email:
        host = socket.gethostname()
        user = os.environ.get("USER") or "omarchy"
        run_git(repo, ["config", "user.email", f"{user}@{host}"], check=True)


def refresh_clone(ctx: Context, repo: Path, dry_run: bool) -> dict[str, Any]:
    """Fetch origin and merge what git can settle on its own, or, for a dry
    run, only read the clone as it is: no fetch, no merge, no garbage cleanup,
    and no optional index refresh, so a preview never changes the clone."""
    if dry_run:
        os.environ["GIT_OPTIONAL_LOCKS"] = "0"
        return git_status_fields(repo, None)
    fetch_error = fetch_repo(repo, managed=is_managed_clone(ctx, repo))
    git_fields = git_status_fields(repo, fetch_error)
    return integrate_remote(repo, git_fields)


def dry_run_preview(
    direction: str,
    chosen: list[dict[str, Any]],
    shortcut_keys: list[str],
    diff: dict[str, Any],
    left_out: list[dict[str, Any]],
    git_fields: dict[str, Any],
) -> dict[str, Any]:
    """What a publish or apply would do, with nothing written anywhere."""
    paths = [i["path"] for i in chosen if not (shortcut_keys and i["path"] == "hypr/bindings.lua")]
    removals = [i["path"] for i in chosen if i.get("removal")]
    report = build_report(direction, paths, diff, left_out, shortcut_keys, preview=True)
    report["dry_run"] = True
    n = report["files"]
    verb, where = ("send", "to the repo") if direction == "publish" else ("apply", "to this machine")
    message = (
        f"Dry run, nothing was changed. A real run would {verb} {n} file{'s' if n != 1 else ''} "
        f"({human_bytes(report['bytes'])}) {where}"
        + (f", removing {len(removals)}" if removals else "")
        + "."
    )
    if not n and not removals:
        message = f"Dry run, nothing was changed. There is nothing to {verb}."
    if left_out:
        message += f" {len(left_out)} item{'s' if len(left_out) != 1 else ''} would be left out (see the report)."
    if git_fields.get("behind"):
        message += (
            f" The clone is {git_fields['behind']} commit{'s' if git_fields['behind'] != 1 else ''} behind origin; "
            "a real run fetches and merges first, which can change this list."
        )
    key = "published" if direction == "publish" else "applied"
    return ok(
        {
            "dry_run": True,
            "committed": False,
            "pushed": False,
            key: [],
            "would_" + ("publish" if direction == "publish" else "apply"): paths
            + (["hypr/bindings.lua"] if shortcut_keys else []),
            "removed": [],
            "report": report,
            "message": message,
            "ahead": git_fields.get("ahead", 0),
            "behind": git_fields.get("behind", 0),
            "head": git_fields.get("head", ""),
        }
    )


def cmd_publish(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    state = load_state(ctx)
    repo = configured_repo(ctx, state)
    dry_run = bool(getattr(args, "dry_run", False))
    if not dry_run:
        capture_package_profile(ctx)
    git_fields = refresh_clone(ctx, repo, dry_run)
    if git_fields["conflicts"]:
        raise SyncError(
            "The git clone has merge conflicts. Resolve them before publishing.",
            extra={"conflicts": git_fields["conflicts"]},
        )
    if git_fields["behind"] and not dry_run:
        raise SyncError(
            git_fields.get("merge_error")
            or "The clone has uncommitted changes, so origin could not be merged in. Open the clone and clean it up, then Publish.",
            extra={"ahead": git_fields["ahead"], "behind": git_fields["behind"]},
        )
    diff = annotate_diff(ctx, repo, state)
    explicit = bool(getattr(args, "explicit", False))
    shortcut_keys = [s for s in (getattr(args, "shortcut", None) or []) if s]
    plugin_ids = [p for p in (getattr(args, "plugin", None) or []) if p]
    wanted = parse_files_arg(args.files, explicit=explicit)
    picked_items = [i for i in (getattr(args, "item", None) or []) if i]
    if picked_items:
        item_files, item_keys, item_machine = resolve_catalogue_items(diff["catalogue"], picked_items, "publish")
        wanted = set() if wanted is None else set(wanted)
        wanted |= item_files
        shortcut_keys = shortcut_keys + [k for k in item_keys if k not in shortcut_keys]
        if item_machine:
            args.include_machine = True
    if plugin_ids:
        extra = expand_plugin_paths(diff["files"], plugin_ids, "publish")
        wanted = set() if wanted is None else set(wanted)
        wanted |= extra
    if getattr(args, "theme", False) or (wanted is not None and THEME_REL in wanted):
        extra_theme = expand_theme_paths(
            diff["files"], "publish", read_theme_slug(ctx.theme_name_path, within=ctx.home)
        )
        wanted = set() if wanted is None else set(wanted)
        wanted |= extra_theme
    if shortcut_keys and wanted is not None:
        wanted.discard("hypr/bindings.lua")
    unresolved_both = [
        i
        for i in diff["files"]
        if not i.get("hidden") and i["status"] == "both" and (i["portable"] or args.include_machine) and (wanted is None or i["path"] in wanted)
    ]
    if unresolved_both and wanted is None:
        raise SyncError(
            "Some files changed on both this machine and the repo. Pick Keep local or Take repo for each, then Publish.",
            extra={"both": [i["path"] for i in unresolved_both]},
        )
    chosen = selected_items(diff["files"], wanted, bool(args.include_machine), "publish")
    if shortcut_keys:
        chosen = [i for i in chosen if i["path"] != "hypr/bindings.lua"]
    if dry_run:
        # A preview: nothing is copied, committed, pushed or recorded.
        left_out = publish_left_out(diff, {i["path"] for i in chosen}, bool(args.include_machine), full_send=getattr(args, "side", None) == "local")
        return dry_run_preview("publish", chosen, shortcut_keys, diff, left_out, git_fields)
    if not chosen and not shortcut_keys:
        if args.push and git_fields["ahead"] and not git_fields["behind"]:
            result = run_git(repo, ["push", "--progress", "-u", "origin", "HEAD"], timeout=PUSH_TIMEOUT, network=True)
            snap = build_snapshot(ctx, fetch=False)
            if result.returncode != 0:
                snap["push_error"] = git_error_message(["push"], result)
                snap["message"] = "Nothing new to commit, and push failed: " + snap["push_error"]
            else:
                snap["pushed"] = True
                snap["published"] = []
                snap["message"] = "Pushed existing local commits to origin."
            snap["removed"] = []
            return snap
        snap = build_snapshot(ctx, fetch=False)
        snap["published"] = []
        snap["removed"] = []
        left_out = publish_left_out(diff, set(), bool(args.include_machine), full_send=getattr(args, "side", None) == "local")
        snap["report"] = build_report("publish", [], diff, left_out)
        snap["message"] = "Nothing to publish: the repo already has this machine's portable setup." + (
            f" {len(left_out)} item{'s' if len(left_out) != 1 else ''} left out on purpose (see the report)." if left_out else ""
        )
        return snap

    _check_operation_size([i["local_path"] for i in chosen if not i.get("removal")], "Publish")
    check_free_space(repo, [i["local_path"] for i in chosen if not i.get("removal")], "Publish")
    budget = ByteBudget(MAX_SYNC_TOTAL_BYTES, "Publish")
    write_marker(repo)
    published = []
    removed = []
    total_items = len(chosen)
    for n_item, item in enumerate(chosen, 1):
        progress(f"Copying {n_item} of {total_items} into the repo: {item['path']}", phase="copy")
        if item.get("removal"):
            # git add -A below stages the deletion; history is the backup here.
            if remove_mapped_file(item, "publish", repo):
                removed.append(item["path"])
                published.append(item["path"])
            continue
        if not Path(item["local_path"]).is_file():
            continue
        copy_mapped_file(item, "publish", src_root=ctx.home, dst_root=repo, budget=budget)
        published.append(item["path"])
    if shortcut_keys:
        if merge_shortcuts_file(
            repo / "hypr" / "bindings.lua",
            ctx.config_hypr / "bindings.lua",
            shortcut_keys,
            dest_within=repo,
            source_within=ctx.home,
        ):
            published.append("hypr/bindings.lua")

    strip_plugin_git_dirs(repo)

    ensure_git_identity(repo)
    progress("Saving the change in git…", phase="commit", force=True)
    run_git(repo, ["add", "-A"], check=True, timeout=600)
    porcelain = git_out(repo, "status", "--porcelain", timeout=120)
    committed = False
    if porcelain:
        host = socket.gethostname()
        removed_set = set(removed)
        listed = "\n".join(f"- {'removed ' if p in removed_set else ''}{p}" for p in published[:30])
        if len(published) > 30:
            listed += f"\n- … {len(published) - 30} more"
        message = args.message or f"Sync config from {host}\n\n{listed}\n"
        result = run_git(repo, ["commit", "-m", message], timeout=600)
        if result.returncode != 0:
            raise SyncError(git_error_message(["commit"], result))
        committed = True

    pushed = False
    push_error = None
    if args.push:
        result = run_git(repo, ["push", "--progress", "-u", "origin", "HEAD"], timeout=PUSH_TIMEOUT, network=True)
        if result.returncode != 0:
            push_error = git_error_message(["push"], result)
        else:
            pushed = True

    post = collect_inventory(ctx, repo)
    hashes = dict(state.get("file_hashes") or {})
    for item in post:
        if item["local_exists"] and item["repo_exists"] and item["local_hash"] == item["repo_hash"] and item["local_hash"]:
            hashes[item["path"]] = item["local_hash"]
        elif item["path"] == "hypr/bindings.lua" and shortcut_keys and item["local_hash"]:
            # Only some shortcuts were merged into the repo's file: this
            # machine agreed with it as its own file stands, so the repo's
            # other shortcuts read as incoming, not as a change made here.
            hashes[item["path"]] = item["local_hash"]
        elif item["path"] in published:
            live = sha256_file(Path(item["repo_path"]), within=repo)
            if live:
                hashes[item["path"]] = live
    for rel in removed:
        hashes.pop(rel, None)
    state["file_hashes"] = hashes
    state["last_publish_at"] = now_iso()
    # This machine and the repo agreed at this commit: the reference for
    # telling items it never picked from items added to the repo since.
    state["baseline_commit"] = git_out(repo, "rev-parse", "HEAD") or state.get("baseline_commit", "")
    save_state(ctx, state)
    snap = build_snapshot(ctx, fetch=False)
    snap["published"] = published
    snap["committed"] = committed
    snap["pushed"] = pushed
    left_out = publish_left_out(diff, {i["path"] for i in chosen}, bool(args.include_machine), full_send=getattr(args, "side", None) == "local")
    snap["report"] = build_report(
        "publish", [p for p in published if p != "hypr/bindings.lua" or not shortcut_keys], diff, left_out, shortcut_keys
    )
    left_note = (
        f" {len(left_out)} item{'s' if len(left_out) != 1 else ''} left out on purpose (see the report)." if left_out else ""
    )
    if push_error:
        snap["push_error"] = push_error
        snap["ok"] = True
        snap["retryable"] = True
        snap["message"] = (
            f"Saved {len(published)} file{'s' if len(published) != 1 else ''} in the local copy of the repo, "
            f"but the upload to GitHub failed: {push_error} Press Retry to upload again; nothing is lost."
        )
    else:
        snap["message"] = (
            f"Sent {len(published)} file{'s' if len(published) != 1 else ''} ({human_bytes(snap['report']['bytes'])}) to the repo"
            + (f", {len(removed)} removed" if removed else "")
            + (" and uploaded it." if pushed else ". The commit stays local until you push.")
            + left_note
        )
    snap["removed"] = removed
    return snap


HELD_RECEIVE_NEW = "new in the repo and not picked here; pick it in Choose items to take it"
HELD_RECEIVE_DIFFERS = "this machine has its own version and never synced it, so Receive kept it; pick a side in Choose items"


def receive_all_preview(diff: dict[str, Any]) -> dict[str, int]:
    """What the confirmed first-sync Receive (take every safe item) would
    bring, so its confirm can say it in numbers: items, files, bytes, and
    how many of this machine's own files it replaces."""
    items: set[str] = set()
    files = replaces = size = 0
    for item in diff.get("files") or []:
        if item.get("hidden") or not item.get("portable") or not item.get("repo_exists"):
            continue
        if item.get("status") not in {"repo", "added-repo", "differs"}:
            continue
        files += 1
        items.add(catalogue_key(item["path"])[0])
        if item.get("local_exists"):
            replaces += 1
        try:
            size += os.lstat(item["repo_path"]).st_size
        except OSError:
            pass
    return {"items": len(items), "files": files, "bytes": size, "replaces": replaces}


def receive_selection(
    diff: dict[str, Any], include_machine: bool
) -> tuple[list[str], list[str], bool, list[dict[str, Any]]]:
    """What Receive from repo takes on a machine that has synced before: the
    repo's changes to items this machine already has. Items it never picked
    and files it has in its own never-synced version stay as they are; they
    come back as left-out rows (one per item, not per file) for the report."""
    entries = {e["id"]: e for e in (diff.get("catalogue") or {}).get("entries") or []}
    held: list[dict[str, Any]] = []
    held_entries: set[str] = set()

    def hold_entry(entry_id: str, name: str) -> None:
        if entry_id not in held_entries:
            held_entries.add(entry_id)
            held.append({"path": name, "reason": HELD_RECEIVE_NEW, "bytes": 0})

    files: list[str] = []
    for item in diff.get("files") or []:
        if item.get("hidden") or not (item.get("portable") or include_machine) or not item.get("repo_exists"):
            continue
        status = item.get("status")
        entry_id, _cat, name = catalogue_key(item["path"])
        owned = bool((entries.get(entry_id) or {}).get("on_machine"))
        if status == "repo" or (status == "added-repo" and owned and not item.get("not_picked")):
            files.append(item["path"])
        elif status == "added-repo":
            hold_entry(entry_id, (entries.get(entry_id) or {}).get("name") or name)
        elif status == "differs":
            held.append({"path": item["path"], "reason": HELD_RECEIVE_DIFFERS, "bytes": 0})
    shortcuts: list[str] = []
    for sc in diff.get("shortcuts") or []:
        if sc.get("hidden"):
            continue
        status = sc.get("status")
        if status == "repo":
            shortcuts.append(str(sc.get("keys")))
        elif status == "added-repo":
            hold_entry("shortcut:" + str(sc.get("keys")), f"{sc.get('keys')} — {sc.get('label')}")
        elif status == "differs":
            held.append({"path": "hypr/bindings.lua: " + str(sc.get("keys")), "reason": HELD_RECEIVE_DIFFERS, "bytes": 0})
    if diff.get("shortcuts"):
        # Shortcuts are taken one by one; the whole file would bring the rest.
        files = [f for f in files if f != "hypr/bindings.lua"]
    theme = THEME_REL in files
    return files, shortcuts, theme, held


def cmd_resync(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """Make this machine match the repo, or publish this machine over the repo."""
    side = (args.side or "repo").strip().lower()
    if side in {"local", "ours", "this"}:
        side = "local"
    else:
        side = "repo"

    repo = configured_repo(ctx)
    dry_run = bool(getattr(args, "dry_run", False))
    if side == "local" and not dry_run:
        capture_package_profile(ctx)
    git_fields = refresh_clone(ctx, repo, dry_run)
    if git_fields["behind"] and side == "repo" and not dry_run:
        ensure_git_identity(repo)
        merge = run_git(repo, ["merge", "--no-edit", git_fields["upstream"] or "origin/" + (git_fields["branch"] or "main")], timeout=MERGE_TIMEOUT, disk_root=repo, network=True)
        if merge.returncode != 0:
            conflicts = git_status_fields(repo).get("conflicts") or []
            if conflicts:
                raise SyncError(
                    "Git merge conflicts. Resolve them, then Resync from repo again.",
                    extra={"conflicts": conflicts},
                )
            raise SyncError(git_error_message(["merge"], merge))

    state = load_state(ctx)
    diff = annotate_diff(ctx, repo, state)
    incoming = {"repo", "added-repo", "differs", "both"}
    wanted_status = incoming if side == "repo" else full_send_outgoing()

    files = [
        item["path"]
        for item in diff["files"]
        if not item.get("hidden")
        and item.get("status") in wanted_status
        and (item.get("portable") or args.include_machine)
        and (item.get("repo_exists") if side == "repo" else item.get("local_exists"))
    ]
    shortcuts = [
        item["keys"]
        for item in (diff.get("shortcuts") or [])
        if not item.get("hidden") and item.get("status") in wanted_status
    ]
    if side == "local" and diff.get("shortcuts"):
        # Shortcuts travel one by one through the merge; sending the whole
        # bindings.lua would drop the ones only the repo has.
        files = [f for f in files if f != "hypr/bindings.lua"]
    # Files are selected individually above; expanding plugin bundles here
    # would also include deletions that were never explicitly selected.
    plugins: list[str] = []
    theme = any(item["path"] == THEME_REL and not item.get("hidden") and item.get("status") in wanted_status for item in diff["files"])
    held_back: list[dict[str, Any]] = []
    if side == "repo" and getattr(args, "receive", False):
        files, shortcuts, theme, held_back = receive_selection(diff, bool(args.include_machine))

    nested = argparse.Namespace(
        explicit=True,
        files=",".join(files),
        shortcut=shortcuts,
        plugin=plugins,
        theme=theme,
        fetch=False,
        push=side == "local" or bool(getattr(args, "push", False)),
        include_machine=bool(getattr(args, "include_machine", False)),
        dry_run=bool(getattr(args, "dry_run", False)),
        message=getattr(args, "message", None),
        delete_clone=False,
        side=side,
        args=[],
        command="apply",
        url=None,
    )

    if dry_run:
        preview = (cmd_apply if side == "repo" else cmd_publish)(ctx, nested)
        preview["resync"] = side
        return preview

    if side == "repo":
        held_note = ""
        if held_back:
            n_new = sum(1 for h in held_back if h["reason"] == HELD_RECEIVE_NEW)
            n_own = len(held_back) - n_new
            bits = []
            if n_new:
                bits.append(f"{n_new} item{'s' if n_new != 1 else ''} new in the repo")
            if n_own:
                bits.append(f"{n_own} file{'s' if n_own != 1 else ''} with this machine's own version")
            held_note = " Not taken: " + " and ".join(bits) + " (see the report; pick them in Choose items)."
        if not files and not shortcuts and not plugins and not theme:
            snap = build_snapshot(ctx, fetch=False)
            snap["message"] = "Nothing from the repo to update here." + held_note
            if held_back:
                snap["report"] = build_report("apply", [], diff, held_back)
            return snap
        result = cmd_apply(ctx, nested)
        if held_back and isinstance(result.get("report"), dict):
            report = result["report"]
            merged = held_back + list(report.get("left_out") or [])
            report["left_out"] = merged[:200]
            report["left_out_count"] = len(merged)
        result["message"] = "Resynced this machine from the repo. " + str(result.get("message") or "") + held_note
        result["resync"] = "repo"
        return result

    nested.push = True
    if not files and not shortcuts and not plugins and not theme and not git_fields.get("ahead"):
        snap = build_snapshot(ctx, fetch=False)
        # Still say what was left out and why: a machine whose only new things
        # are a too-big video or a symlink must not hear just "nothing to do".
        left_out = publish_left_out(diff, set(), bool(args.include_machine), full_send=True)
        snap["published"] = []
        snap["report"] = build_report("publish", [], diff, left_out)
        snap["message"] = "Nothing new to send: the repo already has this machine's portable setup." + (
            f" {len(left_out)} item{'s' if len(left_out) != 1 else ''} left out on purpose (see the report)." if left_out else ""
        )
        return snap
    result = cmd_publish(ctx, nested)
    result["message"] = "Published this machine as the source of truth. " + str(result.get("message") or "")
    result["resync"] = "local"
    return result


def cmd_sync(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """Fetch the source of truth and apply it when no local decision is needed.

    This is the deliberately boring one-click path for secondary machines. A
    newly connected machine commonly has ``differs`` rows (there is no local
    baseline yet); those are safe to adopt from the repository. Conversely,
    genuine local edits and both-sided edits are never overwritten here: the
    UI switches to review mode and asks the owner what should win.
    """
    state = load_state(ctx)
    repo = configured_repo(ctx, state)
    if not state.get("file_hashes") and not getattr(args, "yes", False):
        # A machine that never synced has no baseline: "receive everything"
        # would overwrite its own configs wholesale. Send the owner to the
        # catalogue to pick items instead of doing it behind a right-click.
        if getattr(args, "dry_run", False):
            return ok({"dry_run": True, "needs_choice": True, "message": "Dry run, nothing was changed. First sync on this machine: open Choose to pick what to apply."})
        snap = build_snapshot(ctx, fetch=True)
        snap["needs_choice"] = True
        snap["message"] = (
            "First sync on this machine: nothing was changed. Open Choose to pick what to apply, "
            "or press Receive from repo and confirm to take every safe item."
        )
        return snap
    dry_run = bool(getattr(args, "dry_run", False))
    if dry_run:
        git_fields = refresh_clone(ctx, repo, True)
    else:
        fetch_error = fetch_repo(repo, managed=is_managed_clone(ctx, repo))
        remote_source = str(state.get("repo_url") or "")
        if fetch_error and not Path(remote_source).expanduser().exists():
            raise SyncError("Could not refresh the source repository: " + fetch_error)
        git_fields = git_status_fields(repo, fetch_error)
        git_fields = integrate_remote(repo, git_fields)
    if git_fields["conflicts"]:
        raise SyncError(
            "The sync clone has git conflicts. Choose a side for each conflict before refreshing.",
            extra={"conflicts": git_fields["conflicts"]},
        )
    if git_fields["behind"] and not dry_run:
        raise SyncError(
            git_fields.get("merge_error")
            or "The local clone cannot safely merge the remote updates. Review the changes before refreshing.",
            extra={"ahead": git_fields["ahead"], "behind": git_fields["behind"]},
        )

    diff = annotate_diff(ctx, repo, state)
    decision_statuses = {"local", "added-local", "both"}
    review_rows: list[str] = []
    for item in diff["files"]:
        if not item.get("hidden") and item.get("portable") and item.get("status") in decision_statuses:
            review_rows.append(item["path"])
    for item in diff.get("shortcuts") or []:
        if not item.get("hidden") and item.get("status") in decision_statuses:
            review_rows.append("shortcut:" + str(item.get("keys") or ""))
    for item in diff.get("bundles") or []:
        if not item.get("hidden") and item.get("status") in decision_statuses:
            review_rows.append(str(item.get("id") or item.get("path") or "bundle"))

    if review_rows and dry_run:
        return ok(
            {
                "dry_run": True,
                "needs_review": True,
                "review_rows": review_rows,
                "message": "Dry run, nothing was changed. Local edits were detected; a real sync would ask you to review them.",
            }
        )
    if review_rows:
        snap = build_snapshot(ctx, fetch=False)
        snap["needs_review"] = True
        snap["review_rows"] = review_rows
        snap["message"] = "Local edits were detected. Review them before choosing which side to keep."
        return snap

    nested = argparse.Namespace(
        side="repo",
        include_machine=bool(getattr(args, "include_machine", False)),
        dry_run=bool(getattr(args, "dry_run", False)),
        push=False,
        message=None,
        files=None,
        shortcut=None,
        plugin=None,
        theme=False,
        explicit=False,
        fetch=False,
        delete_clone=False,
        args=[],
        command="resync",
        url=None,
        # A machine that synced before takes updates to what it has; the
        # confirmed first-sync "take every safe item" takes everything.
        receive=bool(state.get("file_hashes")),
    )
    result = cmd_resync(ctx, nested)
    if dry_run:
        return result
    result["auto_applied"] = True
    result["message"] = "Refresh complete. " + str(result.get("message") or "")
    return result


def cmd_install_apps(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """Open a visible terminal to install the profile's apps (password-safe)."""
    repo = configured_repo(ctx)
    lists = {rel: package_names(["cat", str(repo / rel)]) if (repo / rel).is_file() else [] for rel in PACKAGE_RELS}
    commands: list[str] = []
    if lists["packages/pacman.txt"]:
        commands.append("omarchy pkg add " + " ".join(shlex.quote(p) for p in lists["packages/pacman.txt"]))
    if lists["packages/aur.txt"]:
        commands.append("omarchy pkg aur add " + " ".join(shlex.quote(p) for p in lists["packages/aur.txt"]))
    if lists["packages/flatpak.txt"] and shutil.which("flatpak"):
        commands.append("flatpak install --user -y flathub " + " ".join(shlex.quote(p) for p in lists["packages/flatpak.txt"]))
    if not commands:
        return ok({"message": "No application profile is available in this repository.", "install_started": False})
    script = "set -e; " + "; ".join(commands) + "; echo; echo 'Application setup complete.'; exec bash"
    for term, args_prefix in (("foot", ["-e", "bash", "-lc"]), ("kitty", ["-e", "bash", "-lc"]), ("alacritty", ["-e", "bash", "-lc"])):
        binary = shutil.which(term)
        if binary:
            subprocess.Popen([binary, *args_prefix, script], start_new_session=True, close_fds=True)
            return ok({"message": "Opened a terminal to install the application profile.", "install_started": True})
    raise SyncError("No supported terminal was found to run the application setup.")


def cmd_pull(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    repo = configured_repo(ctx)
    fetch_error = fetch_repo(repo, managed=is_managed_clone(ctx, repo))
    if fetch_error:
        raise SyncError(fetch_error)
    git_fields = git_status_fields(repo)
    if not git_fields["behind"] and not git_fields["conflicts"]:
        snap = build_snapshot(ctx, fetch=False)
        snap["message"] = "Already up to date with origin."
        snap["pulled"] = False
        return snap
    ensure_git_identity(repo)
    result = run_git(repo, ["merge", "--no-edit", git_fields["upstream"] or "origin/" + git_fields["branch"]], timeout=MERGE_TIMEOUT, disk_root=repo, network=True)
    if result.returncode != 0:
        conflicts = git_status_fields(repo).get("conflicts") or []
        if conflicts:
            return fail(
                "Merge conflicts. Keep local (ours) or take incoming (theirs) for each file.",
                conflicts=conflicts,
                sync_state="conflicts",
            )
        raise SyncError(git_error_message(["merge"], result))
    snap = build_snapshot(ctx, fetch=False)
    snap["pulled"] = True
    snap["message"] = "Pulled the latest commits from origin."
    return snap


def cmd_resolve(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    repo = configured_repo(ctx)
    if not args.args:
        raise SyncError("Pass the conflicted path to resolve.")
    rel = args.args[0]
    side = (args.side or (args.args[1] if len(args.args) > 1 else "") or "").strip().lower()
    if side in {"local", "ours"}:
        checkout = "--ours"
        label = "local (ours)"
    elif side in {"repo", "theirs", "incoming"}:
        checkout = "--theirs"
        label = "incoming (theirs)"
    else:
        raise SyncError("Side must be ours/local or theirs/repo.")
    result = run_git(repo, ["checkout", checkout, "--", rel], disk_root=repo)
    if result.returncode != 0:
        raise SyncError(git_error_message(["checkout", checkout, rel], result))
    run_git(repo, ["add", "--", rel], check=True)
    remaining = git_status_fields(repo).get("conflicts") or []
    if not remaining:
        # Finish the merge if one is in progress and everything is staged.
        if (repo / ".git" / "MERGE_HEAD").exists():
            ensure_git_identity(repo)
            run_git(repo, ["commit", "--no-edit"], timeout=20)
    snap = build_snapshot(ctx, fetch=False)
    snap["resolved"] = rel
    snap["side"] = label
    snap["remaining_conflicts"] = remaining
    snap["message"] = f"Resolved {rel} using {label}."
    return snap


def cmd_set_url(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    repo = configured_repo(ctx)
    source_raw = ""
    if getattr(args, "stdin", False):
        source_raw = sys.stdin.read(MAX_URL_INPUT_BYTES).strip()
    if not source_raw:
        source_raw = " ".join(args.args).strip() or (args.url or "")
    kind, value = normalize_source(source_raw)
    if kind != "url":
        raise SyncError("set-url expects a git remote URL.")
    clean_url, cred_file = prepare_git_credentials(ctx, value)
    result = run_git(repo, ["remote", "get-url", "origin"])
    if result.returncode != 0:
        run_git(repo, ["remote", "add", "origin", clean_url], check=True)
    else:
        run_git(repo, ["remote", "set-url", "origin", clean_url], check=True)
    persist_git_credential_helper(repo, cred_file)
    state = load_state(ctx)
    state["repo_url"] = clean_url
    save_state(ctx, state)
    snap = build_snapshot(ctx, fetch=True)
    snap["message"] = f"Origin set to {clean_url}"
    return snap


def open_in_file_manager(target_path: str | Path) -> bool:
    target = Path(target_path).expanduser().resolve()
    if not target.exists() and target.parent.exists():
        target = target.parent
    if not target.exists():
        return False

    uri = target.as_uri()
    devnull = subprocess.DEVNULL
    dbus = shutil.which("dbus-send")
    if dbus:
        try:
            res = subprocess.run(
                [
                    dbus,
                    "--session",
                    "--type=method_call",
                    "--dest=org.freedesktop.FileManager1",
                    "/org/freedesktop/FileManager1",
                    "org.freedesktop.FileManager1.ShowItems",
                    f"array:string:{uri}",
                    "string:",
                ],
                capture_output=True,
                timeout=3,
            )
            if res.returncode == 0:
                return True
        except (subprocess.TimeoutExpired, OSError):
            pass

    for fm, flag in [("nautilus", "--select"), ("dolphin", "--select"), ("nemo", "--no-desktop")]:
        binary = shutil.which(fm)
        if binary:
            try:
                subprocess.Popen(
                    [binary, flag, str(target)],
                    start_new_session=True,
                    stdin=devnull,
                    stdout=devnull,
                    stderr=devnull,
                    close_fds=True,
                )
                return True
            except OSError:
                pass

    xdg_open = shutil.which("xdg-open")
    if xdg_open:
        open_target = target if target.is_dir() else target.parent
        try:
            subprocess.Popen(
                [xdg_open, str(open_target)],
                start_new_session=True,
                stdin=devnull,
                stdout=devnull,
                stderr=devnull,
                close_fds=True,
            )
            return True
        except OSError:
            pass

    return False


def cmd_open(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    raw_path = args.args[0] if args.args else getattr(args, "files", None) or ""
    if not raw_path:
        raise SyncError("No path provided to open.")
    target = Path(raw_path).expanduser()
    if not target.is_absolute():
        try:
            repo = configured_repo(ctx)
        except Exception:
            repo = ctx.default_clone
        inv = collect_inventory(ctx, repo)
        mapped = next((i for i in inv if i["path"] == raw_path), None)
        if mapped and Path(mapped["local_path"]).exists():
            target = Path(mapped["local_path"])
        elif mapped and Path(mapped["repo_path"]).exists():
            target = Path(mapped["repo_path"])
        elif (ctx.home / ".config" / raw_path).exists():
            target = ctx.home / ".config" / raw_path
        elif (ctx.local_bin / raw_path.removeprefix("bin/")).exists():
            target = ctx.local_bin / raw_path.removeprefix("bin/")
        elif (repo / raw_path).exists():
            target = repo / raw_path

    success = open_in_file_manager(target)
    return ok({"opened": str(target), "success": success})


def open_in_terminal(target_path: str | Path) -> bool:
    target = Path(target_path).expanduser().resolve()
    directory = target if target.is_dir() else target.parent
    if not directory.exists() and directory.parent.exists():
        directory = directory.parent
    if not directory.exists():
        return False

    devnull = subprocess.DEVNULL

    # 1. Try omarchy / uwsm-app + xdg-terminal-exec
    if shutil.which("uwsm-app") and shutil.which("xdg-terminal-exec"):
        try:
            subprocess.Popen(
                ["uwsm-app", "--", "xdg-terminal-exec", f"--dir={directory}"],
                start_new_session=True,
                stdin=devnull,
                stdout=devnull,
                stderr=devnull,
                close_fds=True,
            )
            return True
        except OSError:
            pass

    if shutil.which("xdg-terminal-exec"):
        try:
            subprocess.Popen(
                ["xdg-terminal-exec", f"--dir={directory}"],
                start_new_session=True,
                stdin=devnull,
                stdout=devnull,
                stderr=devnull,
                close_fds=True,
            )
            return True
        except OSError:
            pass

    # 2. Try specific terminals
    for term, flag in [("foot", "-D"), ("ghostty", "--working-directory="), ("alacritty", "--working-directory"), ("kitty", "--directory")]:
        binary = shutil.which(term)
        if binary:
            try:
                cmd = [binary, f"{flag}{directory}"] if flag.endswith("=") else [binary, flag, str(directory)]
                subprocess.Popen(
                    cmd,
                    start_new_session=True,
                    stdin=devnull,
                    stdout=devnull,
                    stderr=devnull,
                    close_fds=True,
                )
                return True
            except OSError:
                pass

    return False


def cmd_terminal(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    raw_path = args.args[0] if args.args else getattr(args, "files", None) or ""
    if not raw_path:
        raise SyncError("No path provided to open in terminal.")
    target = Path(raw_path).expanduser()
    if not target.is_absolute():
        try:
            repo = configured_repo(ctx)
        except Exception:
            repo = ctx.default_clone
        inv = collect_inventory(ctx, repo)
        mapped = next((i for i in inv if i["path"] == raw_path), None)
        if mapped and Path(mapped["local_path"]).exists():
            target = Path(mapped["local_path"])
        elif mapped and Path(mapped["repo_path"]).exists():
            target = Path(mapped["repo_path"])
        elif (ctx.home / ".config" / raw_path).exists():
            target = ctx.home / ".config" / raw_path
        elif (ctx.local_bin / raw_path.removeprefix("bin/")).exists():
            target = ctx.local_bin / raw_path.removeprefix("bin/")
        elif (repo / raw_path).exists():
            target = repo / raw_path

    success = open_in_terminal(target)
    return ok({"opened_terminal": str(target), "success": success})


def cmd_hide(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    state = load_state(ctx)
    hidden = list(state.get("hidden") or [])
    keys = list(args.args)
    if args.files:
        keys.extend(p.strip() for p in args.files.split(",") if p.strip())
    if not keys:
        raise SyncError("Provide at least one item to hide.")
    for k in keys:
        if k not in hidden:
            hidden.append(k)
    state["hidden"] = hidden
    save_state(ctx, state)
    snap = build_snapshot(ctx, fetch=False)
    snap["hidden"] = hidden
    snap["message"] = f"Hidden {len(keys)} item{'s' if len(keys) != 1 else ''}."
    return snap


def cmd_unhide(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    state = load_state(ctx)
    hidden = list(state.get("hidden") or [])
    if getattr(args, "all", False) or "all" in args.args:
        count = len(hidden)
        state["hidden"] = []
        save_state(ctx, state)
        snap = build_snapshot(ctx, fetch=False)
        snap["hidden"] = []
        snap["message"] = f"Unhid all {count} item{'s' if count != 1 else ''}."
        return snap
    keys = list(args.args)
    if args.files:
        keys.extend(p.strip() for p in args.files.split(",") if p.strip())
    if not keys:
        raise SyncError("Provide at least one item to unhide, or use --all.")
    remove_set = set(keys)
    state["hidden"] = [
        k
        for k in hidden
        if k not in remove_set
        and f"f:{k}" not in remove_set
        and k.removeprefix("f:") not in remove_set
        and f"s:{k}" not in remove_set
        and k.removeprefix("s:") not in remove_set
        and f"g:{k}" not in remove_set
        and k.removeprefix("g:") not in remove_set
        and f"p:{k}" not in remove_set
        and k.removeprefix("p:") not in remove_set
        and f"t:{k}" not in remove_set
        and k.removeprefix("t:") not in remove_set
    ]
    save_state(ctx, state)
    snap = build_snapshot(ctx, fetch=False)
    snap["hidden"] = state["hidden"]
    snap["message"] = f"Unhid {len(keys)} item{'s' if len(keys) != 1 else ''}."
    return snap


def cmd_undo(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """Put back what the last apply changed on this machine, from its backup:
    overwritten and deleted files get their old content back, files the apply
    created are removed (unless edited since), the sync baseline and the
    active theme return to what they were."""
    state = load_state(ctx)
    raw = str(state.get("last_apply_backup") or "")
    if not raw:
        raise SyncError("There is no apply to undo on this machine yet.")
    backup_dir = Path(raw)
    try:
        backup_dir.resolve().relative_to(ctx.home.resolve())
    except (ValueError, OSError):
        raise SyncError("The last backup is outside your home folder; refusing to restore from it.")
    manifest = load_json(backup_dir / "manifest.json", default=None, within=ctx.home)
    if not isinstance(manifest, dict) or manifest.get("format") != "omarchy-sync-mesh-backup":
        raise SyncError(
            f"The backup {backup_dir} has no restore list (it was made by an older Sync Mesh). "
            "Copy files back from it by hand."
        )
    if manifest.get("undone"):
        raise SyncError("The last apply was already undone.")
    if getattr(args, "dry_run", False):
        would_restore = [str(e.get("path")) for e in manifest.get("restore") or [] if e.get("backup")]
        would_remove = [
            str(e.get("path"))
            for e in manifest.get("created") or []
            if Path(str(e.get("local_path") or "")).is_file()
        ]
        return ok(
            {
                "dry_run": True,
                "would_restore": would_restore,
                "would_remove": would_remove,
                "backup_dir": str(backup_dir),
                "message": (
                    f"Dry run, nothing was changed. Undo would put back {_plural(len(would_restore), 'file')}"
                    + (f" and remove {_plural(len(would_remove), 'new file')} (unless edited since)" if would_remove else "")
                    + "."
                ),
            }
        )
    restored: list[str] = []
    deleted: list[str] = []
    kept: list[dict[str, str]] = []
    for entry in manifest.get("restore") or []:
        rel_backup = str(entry.get("backup") or "")
        local = Path(str(entry.get("local_path") or ""))
        if not rel_backup or not validate_safe_rel_path(rel_backup):
            continue
        try:
            local.resolve().relative_to(ctx.home.resolve())
        except (ValueError, OSError):
            continue
        src = backup_dir / rel_backup
        fd = _open_bound(src, MAX_SYNC_FILE_BYTES, within=backup_dir)
        if fd is None:
            kept.append({"path": str(entry.get("path")), "reason": "its backup copy is missing"})
            continue
        try:
            mode = int(entry.get("mode") or 0o600) & 0o777

            def body(tmp_fd: int, src_fd: int = fd) -> None:
                while True:
                    chunk = os.read(src_fd, 1024 * 1024)
                    if not chunk:
                        break
                    _write_all(tmp_fd, chunk)

            _write_within(ctx.home, local, mode, body)
        finally:
            os.close(fd)
        restored.append(str(entry.get("path")))
    for entry in manifest.get("created") or []:
        local = Path(str(entry.get("local_path") or ""))
        try:
            rel = local.resolve().relative_to(ctx.home.resolve())
        except (ValueError, OSError):
            continue
        if not local.is_file():
            continue
        if sha256_file(local, within=ctx.home) != entry.get("hash"):
            kept.append({"path": str(entry.get("path")), "reason": "you changed it after the apply, so it was kept"})
            continue
        remove_mapped_file({"local_path": str(ctx.home / rel)}, "apply", ctx.home)
        deleted.append(str(entry.get("path")))
    previous = manifest.get("previous_file_hashes")
    if isinstance(previous, dict):
        state["file_hashes"] = previous
    state["last_apply_backup"] = ""
    save_state(ctx, state)
    manifest["undone"] = True
    manifest["undone_at"] = now_iso()
    write_json(backup_dir / "manifest.json", manifest, within=ctx.home)
    notes: dict[str, str] = {}
    if not args.dry_run and not getattr(args, "no_reload", False):
        notes = reload_desktop()
        prev_theme = str(manifest.get("previous_theme") or "")
        if prev_theme and THEME_REL in (manifest.get("applied") or []):
            note = apply_omarchy_theme(prev_theme, dry_run=False)
            if note:
                notes["theme"] = note
    snap = build_snapshot(ctx, fetch=False)
    snap["undone"] = {"restored": restored, "deleted": deleted, "kept": kept, "backup_dir": str(backup_dir)}
    snap["reload"] = notes
    snap["message"] = (
        f"Undid the last apply: {len(restored)} file{'s' if len(restored) != 1 else ''} put back"
        + (f", {len(deleted)} new file{'s' if len(deleted) != 1 else ''} removed" if deleted else "")
        + (f", {len(kept)} kept (see details)" if kept else "")
        + "."
    )
    return snap


def cmd_settings(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """Show or change the size limits. --set key=value (MiB), repeatable."""
    current = load_limits(ctx)
    changes = [c for c in (getattr(args, "set", None) or []) if c]
    if getattr(args, "reset", False):
        current = dict(DEFAULT_LIMITS)
    for change in changes:
        key, _, value = change.partition("=")
        key = key.strip().replace("-", "_")
        if key not in DEFAULT_LIMITS:
            raise SyncError(f"Unknown setting {key!r}. Use one of: {', '.join(DEFAULT_LIMITS)}.")
        try:
            number = int(value.strip().lower().removesuffix("mib").removesuffix("mb").strip())
        except ValueError:
            raise SyncError(f"{key} needs a whole number of MiB, for example {key}={DEFAULT_LIMITS[key] * 2}.")
        if number <= 0:
            raise SyncError(f"{key} must be more than 0.")
        if key == "max_file_mib" and number > MAX_FILE_MIB_CEILING:
            raise SyncError(f"max_file_mib can be at most {MAX_FILE_MIB_CEILING}: GitHub rejects files over 100 MB.")
        current[key] = number
    if changes or getattr(args, "reset", False):
        ctx.state_dir.mkdir(parents=True, exist_ok=True)
        write_json(settings_path(ctx), current, within=ctx.state_dir)
        apply_limits(current)
    return ok(
        {
            "settings": current,
            "defaults": DEFAULT_LIMITS,
            "message": "Limits saved." if changes or getattr(args, "reset", False) else "Current limits (MiB).",
        }
    )


def cmd_catalogue(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    """The repo's contents as pickable items. With --text, a readable list."""
    snap = build_snapshot(ctx, fetch=bool(args.fetch))
    cat = (snap.get("diff") or {}).get("catalogue") or {"entries": [], "categories": []}
    if getattr(args, "text", False):
        lines = []
        for c in cat["categories"]:
            lines.append(f"\n{c['title']} ({c['count']})")
            for e in cat["entries"]:
                if e["category"] != c["id"]:
                    continue
                lines.append(f"  [{e['state_label']}] {e['name']}  —  {e['detail']}  (id: {e['id']})")
        return ok({"text": "\n".join(lines).strip(), "catalogue": cat, "status": snap.get("status")})
    return ok({"catalogue": cat, "status": snap.get("status")})


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Omarchy Sync Mesh backend")
    parser.add_argument(
        "command",
        choices=[
            "snapshot",
            "connect",
            "disconnect",
            "apply",
            "publish",
            "pull",
            "resolve",
            "set-url",
            "inspect",
            "status",
            "resync",
            "sync",
            "install-apps",
            "hide",
            "unhide",
            "open",
            "terminal",
            "undo",
            "settings",
            "catalogue",
        ],
    )
    parser.add_argument("args", nargs="*")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument(
        "--check-only",
        action="store_true",
        help="snapshot --fetch: learn what is new without updating the clone (downloads no file contents)",
    )
    parser.add_argument("--push", action="store_true")
    parser.add_argument("--include-machine", action="store_true")
    parser.add_argument("--files", default=None)
    parser.add_argument("--explicit", action="store_true")
    parser.add_argument("--shortcut", action="append", default=None)
    parser.add_argument("--plugin", action="append", default=None)
    parser.add_argument(
        "--item",
        action="append",
        default=None,
        help="Catalogue item id to apply/publish (repeatable); see the catalogue command",
    )
    parser.add_argument("--theme", action="store_true")
    parser.add_argument("--message", default=None)
    parser.add_argument("--delete-clone", action="store_true")
    parser.add_argument("--side", default=None)
    parser.add_argument("--url", default=None)
    parser.add_argument("--stdin", action="store_true", help="Read input URL from stdin")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--yes", action="store_true", help="sync: confirm taking every safe item on a first sync")
    parser.add_argument("--set", action="append", default=None, help="settings: key=MiB (repeatable)")
    parser.add_argument("--reset", action="store_true", help="settings: back to the default limits")
    parser.add_argument("--text", action="store_true", help="catalogue: print a readable list")
    return parser


def dispatch(ctx: Context, args: argparse.Namespace) -> dict[str, Any]:
    command = args.command
    if command in {"snapshot", "status", "inspect"}:
        return cmd_snapshot(ctx, args)
    if command == "connect":
        return cmd_connect(ctx, args)
    if command == "disconnect":
        return cmd_disconnect(ctx, args)
    if command == "apply":
        return cmd_apply(ctx, args)
    if command == "publish":
        return cmd_publish(ctx, args)
    if command == "pull":
        return cmd_pull(ctx, args)
    if command == "resync":
        return cmd_resync(ctx, args)
    if command == "sync":
        return cmd_sync(ctx, args)
    if command == "install-apps":
        return cmd_install_apps(ctx, args)
    if command == "resolve":
        return cmd_resolve(ctx, args)
    if command == "set-url":
        return cmd_set_url(ctx, args)
    if command == "hide":
        return cmd_hide(ctx, args)
    if command == "unhide":
        return cmd_unhide(ctx, args)
    if command == "open":
        return cmd_open(ctx, args)
    if command == "terminal":
        return cmd_terminal(ctx, args)
    if command == "undo":
        return cmd_undo(ctx, args)
    if command == "settings":
        return cmd_settings(ctx, args)
    if command == "catalogue":
        return cmd_catalogue(ctx, args)
    raise SyncError(f"Unknown command: {command}")


UNLOCKED_COMMANDS = {"open", "terminal"}
LOCK_WAIT_SECONDS = 3.0


def acquire_lock(ctx: Context) -> Any:
    """One Sync Mesh operation at a time per user: two git processes in the
    same clone (a panel refresh and a right-click sync) corrupt each other's
    transfers and leave tmp_pack garbage behind."""
    import fcntl

    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    handle = open(ctx.state_dir / ".lock", "a+")
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    while True:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return handle
        except OSError:
            if time.monotonic() >= deadline:
                handle.close()
                raise SyncError(
                    "Another Sync Mesh operation is still running (for example a large download). "
                    "Wait for it to finish, then press Retry.",
                    extra={"retryable": True, "busy": True},
                )
            time.sleep(0.2)


def failure_status(ctx: Context) -> dict[str, Any] | None:
    """A minimal status for a failed command on a linked machine, so the panel
    keeps showing the linked repo (with Retry / Raise limit) instead of falling
    back to the first-time setup screen."""
    try:
        state = load_state(ctx)
        raw = state.get("clone_path") or ""
        if not raw:
            return None
        repo = Path(raw)
        status: dict[str, Any] = {
            "configured": True,
            "sync_state": "error",
            "repo_url": state.get("repo_url") or "",
            "clone_path": raw,
            "connected_at": state.get("connected_at"),
            "last_apply_at": state.get("last_apply_at"),
            "last_publish_at": state.get("last_publish_at"),
            "hostname": socket.gethostname(),
            "plugin_version": PLUGIN_VERSION,
            "hidden": state.get("hidden") or [],
            "hidden_count": len(state.get("hidden") or []),
            "undo_available": bool(state.get("last_apply_backup")),
            "last_apply_backup": state.get("last_apply_backup") or "",
            "has_baseline": bool(state.get("file_hashes")),
        }
        if repo.is_dir():
            status["storage"] = storage_status(ctx, repo)
        return status
    except Exception:  # noqa: BLE001 — best effort, never mask the real error
        return None


def main(argv: list[str] | None = None) -> int:
    global _PROGRESS_ENABLED
    parser = build_parser()
    args = parser.parse_args(argv)
    ctx = Context.from_env()
    _PROGRESS_ENABLED = True
    lock = None
    try:
        apply_limits(load_limits(ctx))
        if args.command not in UNLOCKED_COMMANDS:
            lock = acquire_lock(ctx)
        load_hash_cache(ctx)
        result = dispatch(ctx, args)
    except SyncError as exc:
        result = fail(str(exc), **exc.extra)
    except Exception as exc:  # noqa: BLE001 — CLI must never print a traceback to QML
        result = fail(str(exc) or exc.__class__.__name__)
    finally:
        try:
            save_hash_cache(ctx)
        except Exception:  # noqa: BLE001
            pass
        if lock is not None:
            lock.close()
        _PROGRESS_ENABLED = False
    if not result.get("ok") and "status" not in result and args.command in {"snapshot", "status"}:
        fallback = failure_status(ctx)
        if fallback:
            result["status"] = fallback
    payload = json.dumps(result, ensure_ascii=False)
    if len(payload.encode("utf-8")) > MAX_RESPONSE_BYTES:
        # Enforce the bound before writing, not after the panel has buffered it all.
        result = fail("Sync response exceeded the maximum size (5MB); the repo has too much changed data to display safely.")
        payload = json.dumps(result, ensure_ascii=False)
    sys.stdout.write(payload + "\n")
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
