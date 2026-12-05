#!/usr/bin/env python3
"""
squad-tui.py — Live TUI dashboard for squad-devkit.
Reads .squad/messages.db (SQLite) and renders a flow-style orchestration view
inspired by the Claude Code subagent/swarm diagram.

Usage:
  python3 scripts/squad-tui.py [--db .squad/messages.db] [--interval 1.0] [--snapshot] [--layout classic|dash]

Keys: q quit, r refresh, ↑/↓ scroll, l toggle the classic/dash layout.

Environment: NO_COLOR (non-empty) or TERM=dumb disables colour; SQUAD_ASCII=1 forces ASCII
glyphs (default: ASCII when the locale is not UTF-8), SQUAD_ASCII=0 forces Unicode.
Without a usable terminal (not a tty, TERM unset/dumb, curses fails) the live view
falls back to printing a text snapshot every --interval seconds.
"""

import argparse
import curses
import datetime
import json
import locale
import re
import os
import shutil
import signal
import sqlite3
import sys
import time
import unicodedata
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

MIN_WIDTH = 20


def locale_is_utf8() -> bool:
    try:
        locale.setlocale(locale.LC_ALL, "")
    except locale.Error:
        pass
    # The C library's codeset is the answer, but Python coerces a C/POSIX locale by setting
    # LC_CTYPE=C.UTF-8 (PEP 538), so a C.UTF-8 LC_CTYPE with no LC_ALL and a C/unset LANG
    # is taken as coerced: the user asked for nothing, so stay ASCII. A user's own
    # LC_CTYPE=UTF-8 (macOS Terminal.app default) is not coerced and counts as UTF-8.
    lc_all, lc_ctype, lang = (os.environ.get(name, "") for name in ("LC_ALL", "LC_CTYPE", "LANG"))
    if not lc_all and lc_ctype in ("C.UTF-8", "C.utf8") and lang in ("", "C", "POSIX"):
        return False
    try:
        codeset = locale.nl_langinfo(locale.CODESET)
    except (AttributeError, ValueError):
        return False
    return bool(re.search(r"utf-?8", codeset or "", re.IGNORECASE))


def detect_ascii() -> bool:
    forced = os.environ.get("SQUAD_ASCII", "")
    if forced in ("0", "1"):
        return forced == "1"
    return not locale_is_utf8()


ASCII = detect_ascii()
# Width-preserving ASCII replacements (one column each) for the glyphs the canvases draw.
ASCII_GLYPHS = str.maketrans({
    "┌": "+", "┐": "+", "└": "+", "┘": "+", "├": "+", "┬": "+", "┴": "+", "─": "-", "│": "|",
    "✓": "v", "✗": "x", "↑": "^", "↓": "v", "→": ">", "·": "-", "—": "-", "≈": "~", "»": ">", "«": "<",
    "■": "#", "●": "*", "█": "#", "░": ".", "▏": "#", "…": ".",
    "❄": "*", "✦": "+", "★": "*", "▲": "^",
})


def resolve_christmas(mode: Optional[str] = None, *, live: bool = False) -> bool:
    raw = (os.environ.get("SQUAD_THEME", "auto") if mode is None else mode).strip().lower()
    if raw in ("christmas", "xmas", "on", "1"):
        return True
    if raw in ("off", "none", "0"):
        return False
    if not live:
        return False
    override = os.environ.get("SQUAD_THEME_MONTH", "").strip()
    if override.isdigit():
        return int(override) == 12
    return datetime.date.today().month == 12


def _xmas_sky_runs(sky_w: int, step: int, row: int, sleigh_pos: Optional[int] = None,
                   sleigh_runs: Optional[List[Tuple[str, int]]] = None, sleigh_w: int = 0) -> List[Tuple[str, int]]:
    """Build deterministic snow + optional sleigh runs occupying exact width sky_w (O(sky_w), zero state)."""
    runs: List[Tuple[str, int]] = []
    col = 0
    while col < sky_w:
        if sleigh_pos is not None and sleigh_runs is not None and col == sleigh_pos and sky_w >= sleigh_w:
            runs.extend(sleigh_runs)
            col += sleigh_w
            continue
        h = (col * 7 + row * 11 + step * 5) % 23
        if h == 0:
            runs.append(("*" if ASCII else "❄", 3))
        elif h == 9:
            runs.append(("." if ASCII else "·", 5))
        elif h == 17:
            runs.append(("+" if ASCII else "✦", 2))
        else:
            if runs and runs[-1][1] == 0:
                runs[-1] = (runs[-1][0] + " ", 0)
            else:
                runs.append((" ", 0))
        col += 1
    return runs


def christmas_header(width: int, frame: int = 0) -> List[List[Tuple[str, int]]]:
    """Compact 1- or 2-line animated Christmas banner (trees, twinkling lights, snow, reindeer & Santa)."""
    if width < 24:
        return []
    step = frame % 16
    twinkle_c = (2, 6, 5, 4)[step % 4]
    alt_c = (6, 2, 4, 5)[step % 4]
    light = ("*", "+", "*", "o")[step % 4] if ASCII else ("★", "✦", "*", "✦")[step % 4]

    if ASCII:
        if width < 38:
            left, right, side_w = [("/^\\", 4)], [("/^\\", 4)], 3
            sleigh_runs, sleigh_w = [("<o", 2), ("=:D", 6)], 5
            sky_w = max(0, width - side_w * 2)
            span = max(0, sky_w - sleigh_w)
            pos = span - (span * step) // 15 if span > 0 else 0
            return [left + _xmas_sky_runs(sky_w, step, 0, pos, sleigh_runs, sleigh_w) + right]
        # 2-line ASCII festive header
        sleigh_runs, sleigh_w = [("<o<", 2), ("==:D", 6)], 7
        sky_w = width - 10
        span = max(0, sky_w - sleigh_w)
        pos = span - (span * step) // 15 if span > 0 else 0
        row0 = [(" ", 0), (light, twinkle_c), ("   ", 0)] + _xmas_sky_runs(sky_w, step, 0, pos, sleigh_runs, sleigh_w) + [("   ", 0), (light, alt_c), (" ", 0)]
        row1 = [("/^\\", 4), (light, alt_c), (" ", 0)] + _xmas_sky_runs(sky_w, step, 1) + [(" ", 0), (light, twinkle_c), ("/^\\", 4)]
        return [row0, row1]

    if width < 40:
        left, right, side_w = [("🎄 ", 4)], [(" 🎄", 4)], 3
        sleigh_runs, sleigh_w = [("🦌🎅", 6)], 4
        sky_w = max(0, width - side_w * 2)
        span = max(0, sky_w - sleigh_w)
        pos = span - (span * step) // 15 if span > 0 else 0
        return [left + _xmas_sky_runs(sky_w, step, 0, pos, sleigh_runs, sleigh_w) + right]

    # 2-line Unicode + Emoji festive header (exact width accounting via disp_width)
    sleigh_runs, sleigh_w = [("🦌🦌🛷🎅", 6)], 8
    sky_w = width - 10
    span = max(0, sky_w - sleigh_w)
    pos = span - (span * step) // 15 if span > 0 else 0
    row0 = [(" ", 0), (light, twinkle_c), (" ", 0), ("▲", 4), (" ", 0)] + _xmas_sky_runs(sky_w, step, 0, pos, sleigh_runs, sleigh_w) + [(" ", 0), ("▲", 4), (" ", 0), (light, alt_c), (" ", 0)]
    row1 = [("🎄", 4), (light, alt_c), ("▲", 4), (" ", 0)] + _xmas_sky_runs(sky_w, step, 1) + [(" ", 0), ("▲", 4), (light, twinkle_c), ("🎄", 4)]
    return [row0, row1]


def _falling_snow_map(width: int, height: int, frame: int) -> Dict[int, Dict[int, Tuple[str, int]]]:
    """O(flakes) deterministic top-to-bottom falling snow map (2 parallax layers, zero persistent state)."""
    if width < 10 or height < 3:
        return {}
    n_flakes = max(16, min(48, width // 3))
    snow: Dict[int, Dict[int, Tuple[str, int]]] = {}
    for i in range(n_flakes):
        # Foreground flakes fall 1 row/frame; background flakes fall 0.5 row/frame for depth.
        speed_div = 1 if i % 2 == 0 else 2
        y = ((frame // speed_div) + i * 7 + (i % 5) * 3) % height
        base_x = (i * 19 + 5) % width
        sway = ((y + i) // 3) % 3 - 1
        x = (base_x + sway) % width
        if i % 3 == 0:
            flake = ("*" if ASCII else "❄", 3)
        elif i % 5 == 0:
            flake = ("+" if ASCII else "✦", 2)
        else:
            flake = ("." if ASCII else "·", 5)
        snow.setdefault(y, {})[x] = flake
    return snow


def _inject_row_snow(row: List[Tuple[str, int]], width: int, flakes: Dict[int, Tuple[str, int]]) -> List[Tuple[str, int]]:
    """Place falling flakes only into safe empty spaces ('   ') or trailing whitespace beyond row end."""
    # Expand only rows that actually have a flake this frame (~20-35 rows max).
    cells: List[Tuple[str, int, int]] = []  # (char, color, disp_w)
    col = 0
    for text, color in row:
        for ch in text:
            w = disp_width(ch)
            cells.append((ch, color, w))
            col += w
    # Extend trailing empty space up to the rightmost flake on this row.
    need_w = min(width, max(flakes.keys()) + 1)
    if col < need_w:
        cells.extend((" ", 0, 1) for _ in range(need_w - col))

    # Build column -> cell index lookup for single-width spaces, checking left/right neighbours.
    pos = 0
    n = len(cells)
    for idx in range(n):
        ch, color, w = cells[idx]
        if w == 1 and ch == " " and pos in flakes:
            left_space = idx == 0 or cells[idx - 1][0] == " "
            right_space = idx + 1 >= n or cells[idx + 1][0] == " "
            if left_space and right_space:
                glyph, fcolor = flakes[pos]
                cells[idx] = (glyph, fcolor, 1)
        pos += w

    out: List[Tuple[str, int]] = []
    for ch, color, _ in cells:
        if out and out[-1][1] == color:
            out[-1] = (out[-1][0] + ch, color)
        else:
            out.append((ch, color))
    return out


def apply_christmas(canvas: List[List[Tuple[str, int]]], width: int, frame: int = 0,
                    min_height: int = 0) -> List[List[Tuple[str, int]]]:
    """Prepend festive sky/sleigh/trees header and overlay top-to-bottom falling snow across the screen."""
    header = christmas_header(width, frame)
    if not header:
        return canvas
    decorated: List[List[Tuple[str, int]]] = list(header) + list(canvas)
    total_h = max(len(decorated), min_height)
    while len(decorated) < total_h:
        decorated.append([(" " * width, 0)])
    start_y = len(header)
    snow_h = total_h - start_y
    if snow_h <= 0:
        return decorated
    snow_map = _falling_snow_map(width, snow_h, frame)
    for dy, flakes in snow_map.items():
        decorated[start_y + dy] = _inject_row_snow(decorated[start_y + dy], width, flakes)
    return decorated


def disp_width(s: str) -> int:
    if s.isascii():
        return len(s)
    return sum(0 if unicodedata.combining(ch) else 2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in s)


def cut(s: str, width: int) -> str:
    """Longest prefix of s whose display width is at most width."""
    if disp_width(s) <= width:
        return s
    used = 0
    for i, ch in enumerate(s):
        used += disp_width(ch)
        if used > width:
            return s[:i]
    return s


def pad(s: str, width: int) -> str:
    return s + " " * max(0, width - disp_width(s))


def ellipsize(s: str, width: int) -> str:
    if width <= 0:
        return ""
    if disp_width(s) <= width:
        return s
    mark = "..." if ASCII else "…"
    return cut(s, width) if width <= len(mark) else cut(s, width - len(mark)) + mark


def asciify(text: str) -> str:
    """In ASCII mode, make text ASCII-only without changing its display width."""
    if not ASCII or text.isascii():
        return text
    text = text.translate(ASCII_GLYPHS)
    return "".join(ch if ch.isascii() else "?" * disp_width(ch) for ch in text)


def connect_db(db_path: str) -> Optional[sqlite3.Connection]:
    if not os.path.exists(db_path):
        return None
    conn = sqlite3.connect(f"{Path(db_path).resolve().as_uri()}?mode=rw", uri=True, timeout=1.0)
    conn.execute("PRAGMA query_only=ON")
    conn.row_factory = sqlite3.Row
    return conn


def read_manager_context(project_dir: Path) -> Optional[int]:
    try:
        slug = re.sub(r"[^A-Za-z0-9]", "-", str(project_dir.resolve()))
        directory = Path(os.environ.get("CLAUDE_CONFIG_DIR", "~/.claude")).expanduser() / "projects" / slug
        transcript = max(directory.glob("*.jsonl"), key=lambda path: path.stat().st_mtime)
        with transcript.open("rb") as source:
            source.seek(0, os.SEEK_END)
            size = source.tell()
            source.seek(max(0, size - 256 * 1024))
            data = source.read().splitlines()
        if size > 256 * 1024:
            data = data[1:]
        for line in reversed(data):
            try:
                usage = json.loads(line).get("message", {}).get("usage")
                if isinstance(usage, dict):
                    return sum(int(usage.get(key, 0) or 0) for key in
                               ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
            except (ValueError, TypeError, AttributeError):
                continue
    except (OSError, ValueError):
        pass
    return None


def run_details(run: Dict[str, Any]) -> None:
    try:
        details = json.loads(run.get("details") or "{}")
        if not isinstance(details, dict):
            details = {}
    except (ValueError, TypeError):
        details = {}
    fallback = {}
    try:
        with open(run.get("status_file") or "", encoding="utf-8") as source:
            fallback = dict(line.rstrip("\n").split("=", 1) for line in source if "=" in line)
    except (OSError, UnicodeError, ValueError):
        pass
    for key in ("role", "model", "model_tier", "started", "finished", "verify", "verify_exit", "report", "merged", "discarded", "scope_violation"):
        value = details.get(key) or fallback.get(key)
        run[key] = str(value) if isinstance(value, (str, int, float)) and value != "" else None


def result_line(run: Dict[str, Any]) -> str:
    try:
        with open(run.get("report") or "", "rb") as source:
            for line in source.read(4096).decode("utf-8", errors="replace").splitlines():
                line = line.strip()
                if not line or line.startswith(("[", "squad-worker:")):
                    continue
                line = re.sub(r"^(?:(?:[-*] |\d+\. |\*\*|#+\s*)+)", "", line).strip()
                if line and not re.match(r"^(?:Plan|Verify|Base|Diff|Changed|Scope|Worktree|Review|Merge|Discard): ", line):
                    return line.removesuffix("**").rstrip()
    except OSError:
        pass
    return run.get("verdict") or "—"


def timestamp(value: Any) -> Optional[int]:
    try:
        return int(value) if value is not None and str(value).strip() else None
    except (TypeError, ValueError, OverflowError):
        return None


def events(state: Dict[str, Any]) -> List[Tuple[int, str, str, str]]:
    result = []
    for run in state["runs"]:
        who = run.get("worker_id") or run.get("run_name") or "?"
        started, finished = timestamp(run.get("started")), timestamp(run.get("finished"))
        if started is not None:
            result.append((started, who, "started", "run"))
        if finished is not None:
            failed = (run.get("state") or "").lower() in ("failed", "stopped", "lost", "error")
            result.append((finished, who, run.get("state") or "finished", "fail" if failed else "done"))
            if run.get("verify"):
                passed = str(run.get("verify_exit")) == "0"
                result.append((finished, who, "Verify: " + ("pass" if passed else "FAIL"), "verify ✓" if passed else "verify ✗"))
    for message in state["messages"]:
        ts = timestamp(message.get("created_at"))
        if ts is not None:
            result.append((ts, message.get("from_agent") or "?", f"→ {message.get('to_agent') or '?'}: {message.get('content') or ''}", "msg"))
    return sorted(result, key=lambda event: event[0])[-12:]


def fetch_state(db_path: str) -> Dict[str, Any]:
    state: Dict[str, Any] = {
        "exists": False,
        "agents": [],
        "runs": [],
        "review_runs": [],
        "tasks": [],
        "messages": [],
        "tokens_in": 0,
        "tokens_out": 0,
        "tokens_cached": 0,
        "manager_context": read_manager_context(Path(db_path).resolve().parent.parent),
    }
    conn = connect_db(db_path)
    if conn is None:
        return state

    state["exists"] = True
    try:
        cur = conn.cursor()
        cur.execute(
            "SELECT id, role, status, client_type, last_seen FROM agents "
            "WHERE archived_at IS NULL ORDER BY joined_at DESC LIMIT 20"
        )
        state["agents"] = [dict(r) for r in cur.fetchall()]

        cur.execute(
            "SELECT workspace, run_name, worker_id, engine, state, verdict, "
            "COALESCE(tokens_in, 0) AS tokens_in, COALESCE(tokens_out, 0) AS tokens_out, "
            "COALESCE(tokens_cached, 0) AS tokens_cached, worktree, status_mtime, status_file, details "
            "FROM worker_runs ORDER BY status_mtime DESC LIMIT 12"
        )
        state["runs"] = [dict(r) for r in cur.fetchall()]
        for run in state["runs"]:
            run_details(run)

        cur.execute(
            "SELECT workspace, run_name, worker_id, engine, state, verdict, "
            "COALESCE(tokens_in, 0) AS tokens_in, COALESCE(tokens_out, 0) AS tokens_out, "
            "COALESCE(tokens_cached, 0) AS tokens_cached, worktree, status_mtime, status_file, details "
            "FROM worker_runs WHERE worktree IS NOT NULL AND worktree != '' ORDER BY status_mtime DESC LIMIT 200"
        )
        state["review_runs"] = [dict(r) for r in cur.fetchall()]
        for run in state["review_runs"]:
            run_details(run)

        cur.execute(
            "SELECT COALESCE(SUM(tokens_in), 0), COALESCE(SUM(tokens_out), 0), COALESCE(SUM(tokens_cached), 0) FROM worker_runs"
        )
        row = cur.fetchone()
        if row:
            state["tokens_in"] = row[0] or 0
            state["tokens_out"] = row[1] or 0
            state["tokens_cached"] = row[2] or 0

        cur.execute(
            "SELECT id, title, status, assigned_to, updated_at FROM tasks "
            "ORDER BY updated_at DESC LIMIT 20"
        )
        state["tasks"] = [dict(r) for r in cur.fetchall()]

        cur.execute(
            "SELECT id, from_agent, to_agent, content, created_at FROM messages "
            "ORDER BY id DESC LIMIT 12"
        )
        state["messages"] = list(reversed([dict(r) for r in cur.fetchall()]))
    except sqlite3.Error as exc:
        state["error"] = str(exc)
    finally:
        conn.close()
    return state


def fmt_tokens(n: int) -> str:
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1_000:
        return f"{n // 1_000}k"
    return str(n)


def fmt_ts(ts: int) -> str:
    try:
        return datetime.datetime.fromtimestamp(ts).strftime("%H:%M:%S")
    except Exception:
        return "--:--:--"


def trunc(s: str, width: int) -> str:
    return ellipsize(" ".join((s or "").split()), width)


def dashboard_lines(state: Dict[str, Any], db_path: str) -> List[Tuple[str, int]]:
    lines: List[Tuple[str, int]] = [("SQUAD-DEVKIT ORCHESTRATION", 0)]
    if not state["exists"]:
        return lines + [(f"Database not found: {db_path}", 2)]

    def section(title: str, rows: List[str], color: int) -> None:
        lines.append(("", 0))
        lines.append((title, color))
        lines.extend(("  " + row, color) for row in rows or ["(none recorded)"])

    agents = state["agents"]
    leaders = [a for a in agents if any(role in (a["role"] or "").lower() for role in ("manager", "advisor"))]
    section("MANAGER / ADVISOR", [f"{a['id']}  |  {a['role'] or 'unknown'}  |  {a['status'] or 'unknown'}  |  {a['client_type'] or 'unknown'}" for a in leaders], 1)
    section("TASKS", [f"{t['title'] or t['id']}  |  {t['status'] or 'unknown'}  |  {t['assigned_to'] or 'unassigned'}  |  {t['id']}" for t in state["tasks"]], 4)
    section("WORKTREES / WORKERS", [f"{r['run_name'] or r['worker_id']}  |  {r['state'] or 'unknown'}  |  {r['engine'] or 'unknown'}  |  {r['worktree'] or 'no worktree'}  |  verdict: {r['verdict'] or 'none'}  |  tokens: {fmt_tokens(r['tokens_in'])} in / {fmt_tokens(r['tokens_out'])} out" for r in state["runs"]], 3)
    others = [a for a in agents if a not in leaders]
    section("AGENTS", [f"{a['id']}  |  {a['role'] or 'unknown'}  |  {a['status'] or 'unknown'}  |  {a['client_type'] or 'unknown'}" for a in others], 3)
    section("SESSION LOG", [f"{fmt_ts(m['created_at'])}  {m['from_agent'] or '?'} → {m['to_agent'] or '?'}  {m['content'] or ''}" for m in state["messages"]], 5)
    if state.get("error"):
        lines.append((f"Database error: {state['error']}", 2))
    return lines


def build_canvas(state: Dict[str, Any], db_path: str, width: int, frame: int = 0, layout: str = "classic",
                 christmas: bool = False, min_height: int = 0) -> List[List[Tuple[str, int]]]:
    if width < MIN_WIDTH:
        return [[(cut("terminal too narrow", max(0, width)), 0)]]
    canvas = dash_canvas if layout == "dash" else dashboard_canvas
    rows = canvas(state, db_path, width, frame)
    return apply_christmas(rows, width, frame, min_height=min_height) if christmas else rows


def render_snapshot(state: Dict[str, Any], width: int = 92, db_path: str = ".squad/messages.db", layout: str = "classic",
                    christmas: bool = False, frame: int = 0) -> str:
    return "\n".join(asciify("".join(text for text, _ in row).rstrip()) for row in build_canvas(state, db_path, width, frame=frame, layout=layout, christmas=christmas))


def safe_add(stdscr: Any, y: int, x: int, text: str, attr: int = 0) -> None:
    height, width = stdscr.getmaxyx()
    if 0 <= y < height and 0 <= x < width - 1:
        try:
            stdscr.addstr(y, x, asciify(cut(text, width - x - 1)), attr)
        except curses.error:
            pass


def panel(title: str, rows: List[Tuple[str, int]], w: int) -> List[List[Tuple[str, int]]]:
    rows = rows or [("(none recorded)", 0)]
    top = "┌ " + trunc(title, w - 4) + " "
    result = [[(top + "─" * max(0, w - disp_width(top) - 1) + "┐", 1)]]
    for text, color in rows:
        text = text if disp_width(text) <= w - 4 else trunc(text, w - 4)
        result.append([("│ ", 1), (text, color), (" " * (w - 3 - disp_width(text)) + "│", 1)])
    result.append([("└" + "─" * (w - 2) + "┘", 1)])
    return result


def combine(panels: List[List[List[Tuple[str, int]]]], widths: List[int]) -> List[List[Tuple[str, int]]]:
    height = max(map(len, panels))
    return [sum((p[y] if y < len(p) else [(" " * w, 0)] for p, w in zip(panels, widths)), []) for y in range(height)]


RUNNING_STATES = ("running", "active", "in_progress")
FINISHED_STATES = ("done", "completed", "success", "passed", "failed", "error", "lost", "stopped", "cancelled")
FAILED_STATES = ("failed", "error", "lost", "stopped", "cancelled")
ROLE_ORDER = ("scout", "researcher", "dev", "ui-ux", "tester", "reviewer", "security", "other")
ROLE_COLORS = {"manager": 1, "scout": 3, "researcher": 3, "dev": 2, "ui-ux": 2, "security": 2, "tester": 4, "reviewer": 4, "other": 5}
SPINNER = "|/-\\"
VERBS = (("spawn", r"\b(?:spawn|start)"), ("read", r"\b(?:read|grep|search)"), ("patch", r"\b(?:patch|edit|diff)"),
         ("verify", r"\b(?:verif|test)"), ("done", r"\b(?:done|complete|merged)"), ("fail", r"\bfail"))


def role_key(role: Any) -> str:
    value = str(role or "").lower()
    if "scout" in value:
        return "scout"
    if "research" in value:
        return "researcher"
    if value.startswith(("ui", "ux")):
        return "ui-ux"
    if "dev" in value:
        return "dev"
    if "test" in value or value == "verify":
        return "tester"
    if "review" in value:
        return "reviewer"
    if "secur" in value:
        return "security"
    return "other"


def clip(text: str, width: int) -> str:
    return ellipsize(text, width)


def fit(runs: List[Tuple[str, int]], width: int) -> List[Tuple[str, int]]:
    result, used = [], 0
    for text, color in runs:
        text = clip(text, width - used)
        if not text:
            break
        result.append((text, color))
        used += disp_width(text)
    return result


def box(title: str, rows: List[List[Tuple[str, int]]], w: int, color: int = 1) -> List[List[Tuple[str, int]]]:
    rows = rows or [[("(none recorded)", 0)]]
    frame = panel(title, [("", 0)] * len(rows), w)
    result = [[(frame[0][0][0], color)]]
    for runs in rows:
        body = fit(runs, w - 4)
        result.append([("│ ", color)] + body + [(" " * (w - 3 - sum(disp_width(t) for t, _ in body)) + "│", color)])
    result.append([(frame[-1][0][0], color)])
    return result


def bar(value: float, total: float, w: int) -> str:
    if w <= 0:
        return ""
    filled = round(w * min(1.0, value / total)) if total > 0 and value > 0 else 0
    if value > 0 and filled == 0:
        return "▏" + " " * (w - 1)
    return "█" * filled + "░" * (w - filled)


def report_text_tokens(run: Dict[str, Any]) -> int:
    status_file = str(run.get("status_file") or "")
    path = status_file[: -len(".status")] + ".md" if status_file.endswith(".status") else str(run.get("report") or "")
    if not path:
        return 0
    try:
        with open(path, "rb") as source:
            text = source.read(256 * 1024).decode("utf-8", errors="replace")
    except OSError:
        return 0
    return len("".join(text.splitlines(keepends=True)[:40]).encode("utf-8")) // 4


def dash_canvas(state: Dict[str, Any], db_path: str, width: int, frame: int = 0) -> List[List[Tuple[str, int]]]:
    width = max(MIN_WIDTH, width)
    stacked = width < 80  # narrow terminals stack the roster above the manager panel
    spin = SPINNER[frame % len(SPINNER)]
    agents, tasks, runs = state.get("agents") or [], state.get("tasks") or [], state.get("runs") or []
    is_running = lambda run: str(run.get("state") or "").lower() in RUNNING_STATES

    canvas: List[List[Tuple[str, int]]] = [fit([("SQUAD-DEVKIT · MANAGER DECIDES · WORKERS DIG", 1)], width)]
    legend = [("■ manager · plans", 1), ("■ scout · searches", 3), ("■ dev · fixes", 2), ("■ tester/reviewer · verifies", 4)]
    sep = "  " if sum(disp_width(t) for t, _ in legend) + 2 * (len(legend) - 1) <= width else " "
    canvas.append(fit(sum(([(sep, 0), item] for item in legend), [])[1:], width))
    if not state.get("exists"):
        canvas += panel("DATABASE", [(f"Database not found: {db_path}", 2)], width)

    # Roster and manager panel side by side.
    roster, seen = [], set()
    for run in runs:
        model = run.get("model") or run.get("actual_model") or "?"
        key = (role_key(run.get("role")), run.get("engine") or "?", model)
        if key not in seen:
            seen.add(key)
            roster.append((run.get("role"), key))
    left_w = width if stacked else max(30, width * 2 // 5)
    right_w = width if stacked else width - left_w - 1
    left_rows = []
    for i, (raw, (key, engine, model)) in enumerate(roster):
        name = raw if key == "other" and raw else key
        left_rows.append([("└ " if i == len(roster) - 1 else "├ ", 1), (f"{name:<7} ", ROLE_COLORS[key]), (f"{engine}/{model}", 0)])
    left_rows = left_rows or [[("no workers yet", 0)]]

    leaders = [a for a in agents if "manager" in str(a.get("role") or "").lower()]
    leader = leaders[0].get("id") if leaders else "manager"
    any_running = any(is_running(run) for run in runs)
    manager_state = "orchestrating" if any_running else "idle"
    inner = right_w - 4
    right_rows = [[(manager_state, 1)] + ([(f" [{spin}]", 1)] if any_running else [])]
    for task in tasks[:6]:
        status = str(task.get("status") or "").lower()
        if status in ("done", "completed"):
            mark, color = "✓", 4
        elif status in ("in_progress", "running", "assigned"):
            mark, color = spin, 2
        else:
            mark, color = " ", 0
        arrow = clip(f"-> {task.get('assigned_to') or '(unassigned)'}", max(4, inner // 2))
        title_room = max(4, inner - 4 - disp_width(arrow) - 1)
        title = clip(" ".join(str(task.get("title") or task.get("id") or "?").split()), title_room)
        right_rows.append([(f"[{mark}] ", color), (pad(title, title_room) + " ", 0), (arrow, color)])
    if len(tasks) > 6:
        right_rows.append([(f"+{len(tasks) - 6} more tasks", 0)])
    context = state.get("manager_context")
    suffix = f" {fmt_tokens(context) if context is not None else 'n/a'} tok"
    right_rows.append([("main context ", 0), (bar(context or 0, 200_000, max(0, inner - 13 - len(suffix))), 1), (suffix, 0)])
    if stacked:
        canvas += box("workers", left_rows, width) + box(f"{leader} · main session", right_rows, width)
    else:
        height = max(len(left_rows), len(right_rows))
        left_rows += [[("", 0)]] * (height - len(left_rows))
        right_rows += [[("", 0)]] * (height - len(right_rows))
        canvas += combine([box("workers", left_rows, left_w), [], box(f"{leader} · main session", right_rows, right_w)], [left_w, 1, right_w])

    # Lanes: latest run per worker, grouped by role.
    latest: Dict[Any, Dict[str, Any]] = {}
    for run in runs:
        latest.setdefault(run.get("worker_id") or run.get("run_name"), run)
    lane_runs: Dict[str, List[Dict[str, Any]]] = {}
    for run in latest.values():
        lane_runs.setdefault(role_key(run.get("role")), []).append(run)
    canvas.append([(clip(f"» {len(latest)} workers · each in its own context window «", width).center(width).rstrip(), 3)])
    lane_bar = 14 if not stacked else max(3, min(14, width // 6))
    for key in ROLE_ORDER:
        group = list(reversed(lane_runs.get(key, [])))
        if not group:
            continue
        models = list(dict.fromkeys(f"{r.get('engine') or '?'}/{r.get('model') or r.get('actual_model') or '?'}" for r in group))
        def run_failed(run: Dict[str, Any]) -> bool:
            value = str(run.get("state") or "").lower()
            verify_failed = bool(run.get("verify")) and str(run.get("verify_exit")) != "0"
            return value in FAILED_STATES or (value in FINISHED_STATES and verify_failed)

        boxes = []
        for run in group:
            value = str(run.get("state") or "").lower()
            if run_failed(run):
                boxes.append(("[✗]", 6))
            elif value in FINISHED_STATES:
                boxes.append(("[✓]", 4))
            elif value in RUNNING_STATES:
                boxes.append((f"[{spin}]", ROLE_COLORS[key]))
            else:
                boxes.append(("[ ]", 0))
        finished = [r for r in group if str(r.get("state") or "").lower() in FINISHED_STATES]
        percent = len(finished) * 100 // len(group)
        if finished:
            last = max(finished, key=lambda r: timestamp(r.get("finished")) or 0)
            name = last.get("worker_id") or last.get("run_name") or "?"
            exit_code = last.get("verify_exit")
            if str(last.get("state") or "").lower() in FAILED_STATES:
                summary = [(f"✗ failed · {name}", 6)]
            elif run_failed(last) or (exit_code not in (None, "") and str(exit_code) != "0"):
                summary = [(f"✗ verify failed · {name}", 6)]
            else:
                summary = [("✓ ", 4), (result_line(last), 0)]
        else:
            summary = [("waiting" if any(is_running(r) for r in group) else "queued", 0)]
        row = boxes + [("  ", 0), (bar(len(finished), len(group), lane_bar), ROLE_COLORS[key]), (f" {percent:>3}%  ", 0)] + summary
        who = " · ".join(f"{r.get('worker_id') or r.get('run_name') or '?'} {r.get('state') or '?'}" for r in group)
        canvas += box(f"{key} · {', '.join(models)}", [row, [(who, 5)]], width, ROLE_COLORS[key])

    # Ratio of what workers read to what the manager receives.
    workers_read = sum(int(r.get("tokens_in") or 0) + int(r.get("tokens_cached") or 0) for r in runs)
    received = sum(report_text_tokens(r) for r in runs)
    bar_w = max(0, width - 4 - 29)
    ratio_rows = [[(f"{'workers read':<17} {fmt_tokens(workers_read) + ' tok':<10} ", 0), (bar(workers_read, workers_read, bar_w), 3)],
                  [(f"{'manager received':<17} {fmt_tokens(received) + ' tok':<10} ", 0), (bar(received, workers_read, bar_w), 1)]]
    if workers_read > 0 and received > 0:
        ratio_rows.append([(f"≈ {round(workers_read / received)}x less in the manager's context than the workers read (est.)", 4)])
    else:
        ratio_rows.append([("no token data yet", 0)])
    canvas += box("back to manager · summaries only", ratio_rows, width)

    # Session log.
    log = []
    for ts, who, message, _ in events(state):
        text = str(message).lower()
        verb = next((name for name, pattern in VERBS if re.search(pattern, text)), "")
        room = max(0, width - 4 - 7)
        content = clip(f"{fmt_ts(ts)}  {str(who):<11} {' '.join(str(message).split())}", room)
        log.append([(pad(content, room), 5),(verb.rjust(7), 6 if verb == "fail" else 3 if verb else 0)])
    if state.get("error"):
        log.append([(f"Database error: {state['error']}", 6)])
    canvas += box("session log [stream: live]", log or [[("no events yet", 0)]], width)

    # Status line.
    verified = [r for r in runs if r.get("verify")]
    passed = sum(1 for r in verified if str(r.get("verify_exit")) == "0")
    status_line = [("manager ", 0), (f"[ {manager_state} ]", 1), ("  agents ", 0), (f"[ {sum(map(is_running, runs))} live ]", 2),
                   ("  ctx ", 0), (f"[ {fmt_tokens(context) if context is not None else 'n/a'} ]", 3),
                   ("  tests ", 0), (f"[ {passed}/{len(verified)} ✓ ]", 4 if passed == len(verified) else 6)]
    canvas.append(fit(status_line, width))
    return canvas


def dashboard_canvas(state: Dict[str, Any], db_path: str, width: int, frame: int = 0) -> List[List[Tuple[str, int]]]:
    width = max(4, width)
    agents, tasks, runs = state["agents"], state["tasks"], state["runs"]
    leaders = [a for a in agents if any(role in (a["role"] or "").lower() for role in ("manager", "advisor"))]
    others = [a for a in agents if a not in leaders]

    def status(value: Any) -> int:
        value = (value or "unknown").lower()
        if value in ("failed", "error", "blocked", "cancelled"):
            return 6
        if value in ("done", "completed", "success", "passed", "active", "running", "in_progress"):
            return 4
        return 2

    def review_rows(runs: List[Dict[str, Any]]) -> List[Tuple[str, int]]:
        rows = []
        seen = set()
        for run in runs:
            worker = run.get("worker_id")
            if worker in seen:
                continue
            seen.add(worker)
            state = run.get("state") or ""
            worktree = run.get("worktree")
            if (state.lower() not in ("completed", "failed") or not worktree or
                    not os.path.isdir(worktree) or run.get("merged") or run.get("discarded")):
                continue
            verify_exit = run.get("verify_exit")
            verify = "✓" if str(verify_exit) == "0" else "✗" if verify_exit else "—"
            scope = "violation" if run.get("scope_violation") and str(run["scope_violation"]) != "0" else "ok"
            rows.append((f"{worker} · {state} · verify {verify} · scope {scope}", status(state)))
        return rows[:4] + [(f"+{len(rows) - 4} more", 0)] if len(rows) > 4 else rows or [("nothing to review", 0)]

    context = state.get("manager_context")
    tier_colors = {"fast": 3, "balanced": 2, "strong": 1, "manager": 1, "other": 5}
    header = [f"workers (all runs): {fmt_tokens(state['tokens_in'])} in · {fmt_tokens(state['tokens_cached'])} cached · {fmt_tokens(state['tokens_out'])} out",
              f"manager context: {fmt_tokens(context) if context is not None else 'n/a'} · kept out of manager: {fmt_tokens(state['tokens_in'] + state['tokens_out'])}"]
    canvas = [fit([(" SQUAD-DEVKIT ORCHESTRATION", 1)], width)]
    canvas += [[(trunc(line, width), 0)] for line in header]
    canvas += [fit([(f"■ {tier}" + ("  " if tier != "manager" else ""), tier_colors[tier]) for tier in ("fast", "balanced", "strong", "manager")], width)]
    if not state["exists"]:
        return canvas + panel("DATABASE", [(f"Database not found: {db_path}", 2)], width)
    leader_rows = []
    now = int(time.time())
    for a in leaders:
        idle = now - a['last_seen'] if a.get('last_seen') else 0
        duration = f"{idle // 60}m" if idle < 3600 else f"{idle // 3600}h{idle % 3600 // 60:02d}m" if idle < 86400 else f"{idle // 86400}d"
        label = f"{a['status'] or 'unknown'} · {a['client_type'] or 'unknown'}"
        if idle >= 300:
            label += f" · idle {duration}"
        leader_rows.extend([(f"{a['id']} · {a['role'] or 'unknown'}", 1), (label, status(a['status']))])
    task_rows = []
    for t in tasks:
        task_rows.extend([(f"{t['title'] or t['id']} ({t['id']})", 0), (f"{t['status'] or 'unknown'} · {t['assigned_to'] or 'unassigned'}", status(t['status']))])
    for r in runs:
        task_rows.append((f"{r['worker_id'] or r['run_name']}: {Path(r['worktree']).name if r['worktree'] else 'no worktree'}", 3))
    seen_workers = set()
    worker_rows = []
    for run in runs:
        if run.get("worker_id") not in seen_workers:
            seen_workers.add(run.get("worker_id"))
            worker_rows.append(run)
    worker_rows.sort(key=lambda r: (r["state"] or "").lower() not in ("running", "active", "in_progress"))

    def worker_panel(run: Dict[str, Any], w: int) -> List[List[Tuple[str, int]]]:
        value = (run.get("state") or "").lower()
        running = value in ("running", "active", "in_progress")
        done = value in ("done", "completed", "success", "passed")
        failed = value in ("failed", "error", "lost")
        stopped = value in ("stopped", "cancelled")
        label = "RUN" if running else "DONE" if done else "FAIL" if failed else "STOP" if stopped else "?"
        tier = tier_colors.get((run.get("model_tier") or "").lower(), tier_colors["other"])
        heading = f"{run.get('role') or 'unknown'} · {run.get('model') or run.get('engine') or 'unknown'} "
        heading = trunc(heading, max(0, w - 4 - len(label) - 3)) + " "
        available = max(0, w - 4)
        started = timestamp(run.get("started"))
        elapsed = max(0, int(time.time()) - started) if started is not None else 0
        clock = f" {elapsed // 60:02d}:{elapsed % 60:02d}" if running else ""
        bar_width = max(0, available - len(clock))
        if running:
            block = min(4, bar_width)
            start = frame % max(1, bar_width - block + 1)
            bar = "░" * start + "█" * block + "░" * (bar_width - start - block)
        else:
            bar = ("█" if done or failed or stopped else "░") * bar_width
        result = result_line(run)
        tokens = run['tokens_in'] + run['tokens_out']
        suffix = f" · {fmt_tokens(tokens)} tok" if tokens > 0 else " · tokens at turn end" if running else ""
        if tokens == 0 and (failed or stopped) and result == "—":
            result = "no model usage"
        if disp_width(result) + len(suffix) <= available:
            result += suffix
        rows = panel(run.get('worker_id') or run.get('run_name') or 'unknown', [("", 0), (bar + clock, 4 if done else 6 if failed or stopped else tier), (result, 0)], w)
        tag = f"[{label}]"
        rows[1] = [("│ ", 1), (heading, tier), (tag, 6 if failed or stopped else tier), (" " * max(0, w - 3 - disp_width(heading) - len(tag)) + "│", 1)]
        return rows
    preview, remaining = task_rows[:4], task_rows[4:]
    if width >= 90:
        left = max(22, width // 5, min(width // 3, max((disp_width(text) + 4 for text, _ in leader_rows if " · idle " in text), default=0)))
        flow_width = width - left
        center = flow_width // 2
        def centered(title: str, rows: List[Tuple[str, int]]) -> List[List[Tuple[str, int]]]:
            w = max(24, flow_width * 2 // 3)
            padding = (flow_width - w) // 2
            return [[(" " * padding, 0)] + row + [(" " * (flow_width - w - padding), 0)] for row in panel(title, rows, w)]
        flow = centered("MANAGER", [(a['id'], 1) for a in leaders if 'manager' in (a['role'] or '').lower()])
        def stem(moving: bool = False) -> None:
            for row in range(2 if moving else 1):
                flow.append([(" " * center + ("●" if moving and frame % 2 == row else "│"), 3)])
        stem()
        flow.extend(centered("TASK & WORKTREE LAYER", preview))
        columns = max(1, flow_width // 26)
        cards = worker_rows[:columns * 3]
        groups = [cards[i:i + columns] for i in range(0, len(cards), columns)]
        centered_active = bool(groups) and len(groups[0]) % 2 == 1 and (groups[0][len(groups[0]) // 2]["state"] or "").lower() in ("running", "active", "in_progress")
        stem(centered_active)
        if cards:
            def layout(group: List[Dict[str, Any]]) -> Tuple[List[int], List[int]]:
                widths = [flow_width // len(group)] * len(group)
                widths[-1] += flow_width - sum(widths)
                return widths, [sum(widths[:i]) + w // 2 for i, w in enumerate(widths)]
            def rail(branch: str, centers: List[int], group: List[Dict[str, Any]]) -> None:
                line = [' '] * flow_width
                for x in range(min(centers + [center]), max(centers + [center]) + 1):
                    line[x] = '─'
                for x in centers:
                    line[x] = '┬' if branch == 'down' else '┴'
                line[center] = '┴' if branch == 'down' else '┬'
                if branch == 'down':
                    for run, x in zip(group, centers):
                        active = (run['state'] or '').lower() in ('running', 'active', 'in_progress')
                        distance = abs(x - center)
                        if active and distance > 1:
                            line[center + (1 if x > center else -1) * (1 + frame % (distance - 1))] = '●'
                flow.append([(''.join(line), 3)])
            widths, centers = layout(groups[0])
            rail('down', centers, groups[0])
            for i, group in enumerate(groups):
                if i:
                    stem()
                widths, centers = layout(group)
                flow.extend(combine([worker_panel(run, w) for run, w in zip(group, widths)], widths))
            rail('up', centers, groups[-1])
            if len(worker_rows) > len(cards):
                flow.append([(f"+{len(worker_rows) - len(cards)} more workers".center(flow_width), 0)])
        else:
            flow.extend(panel("WORKERS", [], flow_width))
        stem()
        flow.extend(centered("MANAGER REVIEW", review_rows(state.get("review_runs") or runs)))
        side = panel("MANAGER / ADVISOR", leader_rows, left)
        side[-1:-1] = [[("│" + " " * (left - 2) + "│", 1)] for _ in range(max(0, len(flow) - len(side)))]
        canvas += combine([side, flow], [left, flow_width])
        worker_rows = []
    else:
        canvas += panel("MANAGER / ADVISOR", leader_rows, width)
        canvas += panel("TASKS & WORKTREES", preview, width)
    log = []
    for ts, who, message, tag in events(state):
        content = f"{fmt_ts(ts)}  {who}  {message}"
        room = max(0, width - 4 - disp_width(tag) - 1)
        content = trunc(content, room)
        log.append((content + " " * max(1, room + 1 - disp_width(content)) + tag, 5))
    if state.get("error"):
        log.append((f"Database error: {state['error']}", 6))
    canvas += panel("SESSION LOG", log, width)
    run_ids = {run.get("worker_id") for run in runs}
    joined = [agent for agent in others if agent["id"] not in run_ids]
    if worker_rows or joined:
        canvas.append([(" WORKERS", 3)])
        worker_rows += joined
        columns = min(len(worker_rows), max(1, width // 26))
        for i in range(0, len(worker_rows), columns):
            group = worker_rows[i:i + columns]
            widths = [width // columns] * len(group)
            panels = []
            for item, w in zip(group, widths):
                if item in joined:
                    panels.append(panel(item["id"], [(f"{item['role'] or 'unknown'} · {item['client_type'] or 'unknown'} [{item['status'] or 'unknown'}]", tier_colors["other"]), ("░" * max(0, w - 4), tier_colors["other"]), ("joined agent", 0)], w))
                else:
                    panels.append(worker_panel(item, w))
            for row in combine(panels, widths):
                canvas.append(row + [(" " * (width - sum(widths)), 0)])
    elif width < 90:
        canvas += panel("WORKERS", [], width)
    if remaining:
        canvas += panel("MORE TASKS & WORKTREES", remaining, width)
    return canvas


def draw_tui(stdscr: Any, state: Dict[str, Any], db_path: str, offset: int, frame: int = 0, layout: str = "classic",
             christmas: bool = False) -> int:
    stdscr.erase()
    height, width = stdscr.getmaxyx()
    visible = max(0, height - 1)
    lines = build_canvas(state, db_path, width - 1, frame, layout, christmas=christmas, min_height=visible)
    offset = min(max(0, offset), max(0, len(lines) - visible))
    for y, row in enumerate(lines[offset:offset + visible]):
        x = 0
        for text, color in (rep_safe(row) if REP_FIX else row):
            attr = curses.color_pair(color) if color and COLOR else 0
            safe_add(stdscr, y, x, text, attr)
            x += disp_width(text)
    safe_add(stdscr, height - 1, 0, f"{offset + 1}-{min(offset + visible, len(lines))}/{len(lines)}  q: quit  r: refresh  l: layout  x: xmas  ↑/↓: scroll")
    stdscr.refresh()
    return offset


def manager_alive(pid: int) -> bool:
    if not pid:
        return True
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


COLOR = False

# Old ncurses (< 6.1, e.g. macOS's libncurses 6.0) sends a run of one repeated cell through
# the terminfo `rep` capability but emits only the last byte of a multibyte glyph, so a bar
# of █ arrives as mojibake (seen with TERM=xterm-ghostty). When that bug is present the
# curses path never lets two adjacent cells hold the same non-ASCII glyph and attribute:
#   "twin":  alternate colour pair N with twin pair N + TWIN (same colours, so invisible);
#   "ascii": no colour pairs to alternate, so draw repeated glyphs with their ASCII form.
REP_FIX = ""
TWIN = 8  # twin of pair N (0-6) is pair N + TWIN


def buggy_rep() -> bool:
    """True when ncurses may emit a broken `rep` for this terminal (call after initscr)."""
    try:
        return curses.ncurses_version < (6, 1) and bool(curses.tigetstr("rep"))
    except (AttributeError, curses.error):
        return False


def setup_rep_fix(color: bool) -> str:
    """Choose the REP_FIX mode; init the twin pairs for "twin"."""
    if ASCII or not buggy_rep():
        return ""
    if color and curses.COLOR_PAIRS > TWIN + 6:
        try:
            for pair in range(1, 7):
                curses.init_pair(pair + TWIN, *curses.pair_content(pair))
            # Twin of pair 0 (no colour): the terminal default when use_default_colors worked.
            default = curses.pair_content(1)[1] == -1
            curses.init_pair(TWIN, *((-1, -1) if default else (curses.COLOR_WHITE, curses.COLOR_BLACK)))
            return "twin"
        except curses.error:
            pass
    return "ascii"


def rep_safe(row: List[Tuple[str, int]]) -> List[Tuple[str, int]]:
    """Re-split a canvas row so no two adjacent cells repeat a non-ASCII glyph and pair (see REP_FIX)."""
    cells = [(ch, color if COLOR else 0) for text, color in row for ch in text]
    out: List[Tuple[str, int]] = []
    for i, (ch, pair) in enumerate(cells):
        if not ch.isascii():
            if REP_FIX == "twin":
                if out and out[-1] == (ch, pair):
                    pair += TWIN
            elif (i and cells[i - 1][0] == ch) or (i + 1 < len(cells) and cells[i + 1][0] == ch):
                ch = ch.translate(ASCII_GLYPHS)
        out.append((ch, pair))
    result: List[Tuple[str, int]] = []
    for ch, pair in out:
        if result and result[-1][1] == pair:
            result[-1] = (result[-1][0] + ch, pair)
        else:
            result.append((ch, pair))
    return result


def color_allowed() -> bool:
    return not os.environ.get("NO_COLOR") and os.environ.get("TERM", "") not in ("", "dumb")


def setup_colors() -> bool:
    """Initialise the colour pairs; False means draw everything with attribute 0."""
    if not color_allowed():
        return False
    try:
        if not curses.has_colors():
            return False
        curses.start_color()
        if curses.COLORS < 8:
            return False
        try:
            curses.use_default_colors()
            background = -1
        except curses.error:
            background = curses.COLOR_BLACK
        for pair, color in enumerate((curses.COLOR_MAGENTA, curses.COLOR_YELLOW, curses.COLOR_CYAN, curses.COLOR_GREEN, curses.COLOR_WHITE, curses.COLOR_RED), 1):
            curses.init_pair(pair, color, background)
        return True
    except curses.error:
        return False


def manager_wrapper_pid() -> int:
    manager = os.environ.get("SQUAD_DEVKIT_MANAGER_WRAPPER_PID", "")
    if manager and (not manager.isascii() or not manager.isdigit() or int(manager) <= 0):
        raise ValueError("invalid manager wrapper PID")
    return int(manager) if manager else 0


def mark_ready() -> None:
    ready = os.environ.get("SQUAD_WORKER_MONITOR_READY")
    if ready:
        with open(ready, "w", encoding="utf-8") as marker:
            marker.write(f"{os.getpid()}\n")


def terminal_width() -> int:
    return shutil.get_terminal_size((92, 24)).columns


def _sigterm_to_interrupt(signum: int, frame: Any) -> None:
    raise KeyboardInterrupt


def install_stop_handlers() -> None:
    """Make Ctrl-C and SIGTERM stop the live view cleanly.

    A process started as a background job inherits SIGINT ignored, and Python then
    skips its KeyboardInterrupt handler, so install it explicitly. SIGTERM raises
    KeyboardInterrupt too, so curses.wrapper restores the terminal before exit 0.
    """
    signal.signal(signal.SIGINT, signal.default_int_handler)
    signal.signal(signal.SIGTERM, _sigterm_to_interrupt)


def run_plain(db_path: str, interval: float, layout: str = "classic", christmas: bool = False) -> None:
    """Live view without curses: print a snapshot every interval, frames separated by a blank line."""
    install_stop_handlers()
    manager_pid = manager_wrapper_pid()
    first = True
    frame = 0
    try:
        while manager_alive(manager_pid):
            text = render_snapshot(fetch_state(db_path), terminal_width(), db_path, layout, christmas=christmas, frame=frame)
            sys.stdout.write(("" if first else "\n") + text + "\n")
            sys.stdout.flush()
            if first:
                mark_ready()
                first = False
            frame += 1
            time.sleep(interval)
    except KeyboardInterrupt:
        pass
    except BrokenPipeError:
        # The reader went away; point stdout at /dev/null so the exit-time flush stays quiet.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


def run_curses(stdscr: Any, db_path: str, interval: float, layout: str = "classic", christmas: bool = False) -> None:
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    stdscr.keypad(True)
    global COLOR, REP_FIX
    COLOR = setup_colors()
    REP_FIX = setup_rep_fix(COLOR)
    manager_pid = manager_wrapper_pid()
    state = fetch_state(db_path)
    offset = 0
    last_fetch = time.monotonic()
    last_frame = int(last_fetch * 4)
    if not manager_alive(manager_pid):
        return
    offset = draw_tui(stdscr, state, db_path, offset, layout=layout, christmas=christmas)
    mark_ready()
    while manager_alive(manager_pid):
        has_running = any((r['state'] or '').lower() in ('running', 'active', 'in_progress') for r in state['runs'])
        # Adaptive timeout: 4 FPS while workers run, 2 FPS for gentle idle snow, minimal wakeups otherwise.
        tick_ms = 250 if has_running else 500
        until_fetch = max(50, int((interval - (time.monotonic() - last_fetch)) * 1000))
        stdscr.timeout(min(tick_ms, until_fetch))
        ch = stdscr.getch()
        if ch in (ord("q"), ord("Q"), 27):
            break
        redraw = False
        now = time.monotonic()
        if ch in (ord("r"), ord("R")) or now - last_fetch >= interval:
            state = fetch_state(db_path)
            last_fetch = now
            redraw = True
        if ch in (curses.KEY_DOWN, ord("j")):
            offset += 1
            redraw = True
        elif ch in (curses.KEY_UP, ord("k")):
            offset -= 1
            redraw = True
        elif ch in (ord("l"), ord("L")):
            layout = "classic" if layout == "dash" else "dash"
            offset = 0
            redraw = True
        elif ch in (ord("x"), ord("X")):
            christmas = not christmas
            redraw = True
        elif ch == curses.KEY_RESIZE:
            redraw = True
        has_running = any((r['state'] or '').lower() in ('running', 'active', 'in_progress') for r in state['runs'])
        fps = 4 if has_running else 2
        frame = int(now * fps)
        if frame != last_frame and (has_running or christmas):
            redraw = True
        last_frame = frame
        if redraw:
            offset = draw_tui(stdscr, state, db_path, offset, frame, layout, christmas=christmas)


def main() -> int:
    parser = argparse.ArgumentParser(description="Live TUI dashboard for squad-devkit")
    parser.add_argument("--db", default=".squad/messages.db", help="Path to messages.db")
    parser.add_argument("--interval", type=float, default=1.0, help="Refresh interval in seconds")
    parser.add_argument("--snapshot", action="store_true", help="Print a single text snapshot and exit")
    parser.add_argument("--layout", choices=("classic", "dash"), default="classic", help="Dashboard layout (key l toggles it live)")
    parser.add_argument("--theme", choices=("auto", "christmas", "off"), default=None, help="Seasonal theme (default: $SQUAD_THEME or auto; active in Dec)")
    args = parser.parse_args()

    if args.interval <= 0:
        parser.error("--interval must be positive")

    if args.snapshot:
        state = fetch_state(args.db)
        columns = os.environ.get("COLUMNS", "")
        # An explicit COLUMNS sets the width; otherwise keep the wide default so pipes get full lines.
        width = int(columns) if columns.isascii() and columns.isdigit() and int(columns) > 0 else max(92, len(args.db) + 28)
        christmas = resolve_christmas(args.theme, live=False)
        print(render_snapshot(state, width=width, db_path=args.db, layout=args.layout, christmas=christmas))
        return 0

    term = os.environ.get("TERM", "")
    if term in ("", "dumb") or not (sys.stdin.isatty() and sys.stdout.isatty()):
        christmas = resolve_christmas(args.theme, live=False)
        run_plain(args.db, args.interval, args.layout, christmas=christmas)
        return 0
    christmas = resolve_christmas(args.theme, live=True)
    install_stop_handlers()
    try:
        curses.wrapper(run_curses, args.db, args.interval, args.layout, christmas)
    except curses.error:
        run_plain(args.db, args.interval, args.layout, christmas=christmas)
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
