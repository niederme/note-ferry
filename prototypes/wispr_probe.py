#!/usr/bin/env python3
"""Throwaway, read-only probe of Wispr Flow's local meeting data.

Phase 2 of the Wispr Flow import plan. It answers questions the production
import depends on: the full schema, which field is the true meeting start,
how long a meeting takes to become final, what a resume does, and whether
speaker corrections show up locally.

Read-only: the database is opened with SQLite's mode=ro, and transcript files
are only read. Nothing in Wispr Flow is changed.

Private by design: reports contain no titles, notes, summaries, transcript
text or speaker names. Meetings are identified by a short hash of their ID.

Usage (Python 3.9+, standard library only):
  python3 prototypes/wispr_probe.py report            # schema + recent meetings -> wispr-probe-report.md
  python3 prototypes/wispr_probe.py watch             # log changes until Ctrl-C -> wispr-probe-watch.jsonl + summary
Options: --dir PATH (default ~/Library/Application Support/Wispr Flow), --limit N, --interval SECONDS
"""

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import signal
import sqlite3
import sys
import time
from typing import Any, Dict, List, Optional

DEFAULT_DIR = os.path.expanduser("~/Library/Application Support/Wispr Flow")
LOCAL = dt.datetime.now().astimezone().tzinfo
HINT_WORDS = ("cal", "event", "start", "begin", "attend", "partic", "invite", "sched", "time", "date", "end", "final", "record", "pause", "resume")
DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(\.\d+)?\s*(Z|[+-]\d{2}:?\d{2})?$")
SPEAKER_SOURCES = ("user", "consensus", "mic", "dom", "llm")


# ---------- helpers ----------

def tag(meeting_id: Any) -> str:
    return hashlib.sha256(str(meeting_id).encode()).hexdigest()[:8]


def digest(data: Any) -> Optional[str]:
    if data is None:
        return None
    if not isinstance(data, bytes):
        data = str(data).encode()
    return hashlib.sha256(data).hexdigest()[:12]


def parse_date(value: Any) -> Optional[dt.datetime]:
    """Wispr strings look like '2026-08-05 06:09:15.012 +00:00'. Numbers are epoch s or ms."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        if 1e12 < value < 1e14:
            return dt.datetime.fromtimestamp(value / 1000, tz=dt.timezone.utc)
        if 1e9 < value < 1e11:
            return dt.datetime.fromtimestamp(value, tz=dt.timezone.utc)
        return None
    m = DATE_RE.match(str(value).strip())
    if not m:
        return None
    day, clock, frac, zone = m.groups()
    text = f"{day}T{clock}{(frac or '')[:7]}"
    if zone in (None, "Z"):
        zone = "+00:00"
    elif ":" not in zone:
        zone = zone[:3] + ":" + zone[3:]
    try:
        return dt.datetime.fromisoformat(text + zone)
    except ValueError:
        return None


def local(value: Any) -> str:
    d = parse_date(value)
    return d.astimezone(LOCAL).strftime("%Y-%m-%d %H:%M:%S %Z") if d else ("" if value is None else f"unparsed:{type(value).__name__}")


def seconds_between(a: Any, b: Any) -> Optional[float]:
    da, db_ = parse_date(a), parse_date(b)
    return round((db_ - da).total_seconds(), 1) if da and db_ else None


def offset_seconds(value: Any) -> Optional[float]:
    """Segment timestamps look like '00:09' or '01:02:03'; numbers are taken as given."""
    if isinstance(value, (int, float)):
        return float(value)
    if not isinstance(value, str) or not value:
        return None
    try:
        parts = [float(p) for p in value.split(":")]
    except ValueError:
        return None
    total = 0.0
    for p in parts:
        total = total * 60 + p
    return total


def connect(base: str) -> sqlite3.Connection:
    path = os.path.join(base, "flow.sqlite")
    if not os.path.exists(path):
        sys.exit(f"No database at {path}. Is Wispr Flow installed? Use --dir to point elsewhere.")
    # mode=ro: never writes. Unlike immutable=1 it still reads the WAL, so recent changes are visible.
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
    con.row_factory = sqlite3.Row
    return con


def meeting_columns(con: sqlite3.Connection) -> List[str]:
    return [r["name"] for r in con.execute("PRAGMA table_info(Meetings)")]


def date_order_column(cols: List[str]) -> str:
    return "createdAt" if "createdAt" in cols else "rowid"


# ---------- transcript files ----------

def scan_ndjson(path: str) -> Dict[str, Any]:
    info: Dict[str, Any] = {"exists": os.path.exists(path)}
    if not info["exists"]:
        return info
    st = os.stat(path)
    with open(path, "rb") as f:
        raw = f.read()
    info.update(bytes=st.st_size, mtime=dt.datetime.fromtimestamp(st.st_mtime, tz=dt.timezone.utc).isoformat(), sha=digest(raw))
    lines = raw.decode("utf-8", "replace").split("\n")
    info["ends_with_newline"] = raw.endswith(b"\n")
    segments = markers = bad = 0
    meta: List[Any] = []
    speakers = set()
    first = last = None
    segment_keys = set()
    marker_values = set()
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            bad += 1
            continue
        if not isinstance(obj, dict):
            bad += 1
            continue
        if obj.get("meta") is not None:
            m = obj["meta"]  # header: format version and clock. Keep short scalars only.
            meta.append({k: v for k, v in m.items() if isinstance(v, (int, float, bool)) or (isinstance(v, str) and len(v) <= 40)} if isinstance(m, dict) else type(m).__name__)
            continue
        if not isinstance(obj.get("text"), str):
            if obj.get("marker") is not None:
                markers += 1
                marker_values.add(str(obj.get("marker"))[:40])
            else:
                bad += 1
            continue
        segments += 1
        segment_keys.update(obj.keys())
        sp = obj.get("speaker")
        if isinstance(sp, dict) and sp.get("id") is not None:
            speakers.add(sp.get("id"))
        off = offset_seconds(obj.get("timestamp"))
        if off is not None:
            first = off if first is None else min(first, off)
            last = off if last is None else max(last, off)
    info.update(segments=segments, markers=markers, marker_kinds=sorted(marker_values), unparseable_lines=bad,
                meta=meta, speaker_ids=sorted(speakers, key=str), segment_fields=sorted(segment_keys),
                first_offset_s=first, last_offset_s=last)
    return info


def file_state(base: str, meeting_id: Any, name: str) -> Optional[List[Any]]:
    path = os.path.join(base, "meetings", str(meeting_id), name)
    try:
        st = os.stat(path)
    except OSError:
        return None
    return [st.st_size, round(st.st_mtime, 3)]


# ---------- speakers ----------

def speaker_summary(raw: Any) -> Dict[str, Any]:
    """Structure only: which sources named each speaker. No names."""
    if not raw:
        return {"present": False}
    try:
        parsed = json.loads(raw)
    except ValueError:
        return {"present": True, "parse": "failed"}
    if not isinstance(parsed, dict):
        return {"present": True, "parse": f"not an object ({type(parsed).__name__})"}
    people = parsed.get("people") or {}
    assignments = parsed.get("assignments") or {}
    per_speaker = {}
    winners: Dict[str, int] = {}
    for sid, a in (assignments.items() if isinstance(assignments, dict) else []):
        if not isinstance(a, dict):
            continue
        per_speaker[str(sid)] = sorted(k for k, v in a.items() if v)
        for src in SPEAKER_SOURCES:
            pid = a.get(src)
            if isinstance(pid, str) and pid and isinstance(people, dict) and isinstance((people.get(pid) or {}).get("name"), str):
                winners[src] = winners.get(src, 0) + 1
                break
        else:
            winners["unnamed"] = winners.get("unnamed", 0) + 1
    person_fields = set()
    if isinstance(people, dict):
        for p in people.values():
            if isinstance(p, dict):
                person_fields.update(p.keys())
    return {"present": True, "top_level_keys": sorted(parsed.keys()), "people": len(people) if isinstance(people, dict) else None,
            "person_fields": sorted(person_fields), "sources_per_speaker": per_speaker, "named_by": winners}


# ---------- report ----------

def report(args: argparse.Namespace) -> None:
    con = connect(args.dir)
    out: List[str] = [f"# Wispr Flow probe report", "", f"Run {dt.datetime.now(LOCAL).strftime('%Y-%m-%d %H:%M %Z')}, read-only. No titles, notes, text or names.", ""]

    out += ["## Database", ""]
    for pragma in ("journal_mode", "user_version", "page_size"):
        try:
            out.append(f"- {pragma}: {con.execute(f'PRAGMA {pragma}').fetchone()[0]}")
        except sqlite3.Error as e:
            out.append(f"- {pragma}: error {e}")
    for suffix in ("", "-wal", "-shm"):
        p = os.path.join(args.dir, "flow.sqlite" + suffix)
        out.append(f"- flow.sqlite{suffix}: {os.path.getsize(p) if os.path.exists(p) else 'absent'} bytes")
    out.append("")

    out += ["## Tables", ""]
    objects = con.execute("SELECT type, name, tbl_name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").fetchall()
    for o in objects:
        if o["type"] != "table":
            continue
        try:
            count = con.execute(f'SELECT COUNT(*) FROM "{o["name"]}"').fetchone()[0]
        except sqlite3.Error:
            count = "?"
        cols = con.execute(f'PRAGMA table_info("{o["name"]}")').fetchall()
        out.append(f"### {o['name']} ({count} rows)")
        for c in cols:
            hint = "  <- time or calendar hint" if any(w in c["name"].lower() for w in HINT_WORDS) else ""
            out.append(f"- {c['name']} {c['type']}{' NOT NULL' if c['notnull'] else ''}{' PK' if c['pk'] else ''}{hint}")
        fks = con.execute(f'PRAGMA foreign_key_list("{o["name"]}")').fetchall()
        for fk in fks:
            out.append(f"- foreign key {fk['from']} -> {fk['table']}.{fk['to']}")
        out.append("")
    others = [f"{o['type']} {o['name']} on {o['tbl_name']}" for o in objects if o["type"] != "table"]
    if others:
        out += ["### Indexes, views and triggers", ""] + [f"- {x}" for x in others] + [""]

    out += ["## Files", ""]
    for entry in sorted(os.listdir(args.dir)):
        p = os.path.join(args.dir, entry)
        out.append(f"- {entry}{'/' if os.path.isdir(p) else ''}")
    names: Dict[str, int] = {}
    mdir = os.path.join(args.dir, "meetings")
    if os.path.isdir(mdir):
        folders = os.listdir(mdir)
        for folder in folders:
            fp = os.path.join(mdir, folder)
            if os.path.isdir(fp):
                for n in os.listdir(fp):
                    names[n] = names.get(n, 0) + 1
        out += ["", f"meetings/ has {len(folders)} folders. File names seen across them:"] + [f"- {n}: {c}" for n, c in sorted(names.items())]
    out.append("")

    cols = meeting_columns(con)
    order = date_order_column(cols)
    rows = con.execute(f'SELECT rowid AS _rowid, * FROM Meetings ORDER BY {order} DESC LIMIT ?', (args.limit,)).fetchall()
    private = {"title", "notes", "summary", "speakerMap"}
    out += [f"## Recent meetings ({len(rows)})", "", "Times are converted to this Mac's time zone. Offsets are seconds.", ""]
    for r in rows:
        row = dict(r)
        mid = row.get("id", row["_rowid"])
        out.append(f"### {tag(mid)}")
        for c in cols:
            v = row.get(c)
            if c == "id":
                continue
            if c in private:
                out.append(f"- {c}: {'empty' if not v else f'{len(str(v))} chars'}")
            elif parse_date(v):
                out.append(f"- {c}: {local(v)}  (raw type {type(v).__name__})")
            elif isinstance(v, (int, float)) or v is None:
                out.append(f"- {c}: {v}")
            else:
                out.append(f"- {c}: {type(v).__name__}, {len(str(v))} chars")
        refined = scan_ndjson(os.path.join(mdir, str(mid), "refined.ndjson"))
        live = scan_ndjson(os.path.join(mdir, str(mid), "live.ndjson"))
        for name, info in (("refined", refined), ("live", live)):
            out.append(f"- {name}.ndjson: {json.dumps(info, default=str)}")
        out.append(f"- speakerMap structure: {json.dumps(speaker_summary(row.get('speakerMap')))}")
        created, ended, modified = row.get("createdAt"), row.get("endedAt"), row.get("modifiedAt")
        span = seconds_between(created, ended)
        last = refined.get("last_offset_s") or live.get("last_offset_s")
        derived = {
            "endedAt - createdAt": span,
            "last segment offset": last,
            "gap (span - last offset), likely pre-start wait or pauses": round(span - last, 1) if span is not None and last is not None else None,
            "modifiedAt - endedAt": seconds_between(ended, modified),
            "refined mtime - endedAt": seconds_between(ended, refined.get("mtime")) if refined.get("exists") else None,
        }
        out.append(f"- derived: {json.dumps(derived)}")
        out.append("")

    path = os.path.abspath(args.out or "wispr-probe-report.md")
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")
    print(f"Wrote {path}. Read it over, then send it back. It holds no titles, text or names.")


# ---------- watch ----------

def snapshot(con: sqlite3.Connection, base: str, cols: List[str]) -> Dict[str, Dict[str, Any]]:
    wanted = [c for c in ("id", "createdAt", "modifiedAt", "endedAt", "finalized", "isDeleted") if c in cols]
    extra = [c for c in cols if c not in wanted and c not in ("title", "notes", "summary", "speakerMap")]
    rows = con.execute(f'SELECT {", ".join(wanted + extra)}, speakerMap, length(title) AS titleLen FROM Meetings').fetchall()
    state = {}
    for r in rows:
        row = dict(r)
        mid = row.pop("id")
        row["speakerMapHash"] = digest(row.pop("speakerMap"))
        recent = row.get("finalized") in (0, None) or (seconds_between(row.get("modifiedAt"), dt.datetime.now(dt.timezone.utc).isoformat()) or 1e9) < 6 * 3600
        if recent:
            row["refined"] = file_state(base, mid, "refined.ndjson")
            row["live"] = file_state(base, mid, "live.ndjson")
        state[str(mid)] = row
    return state


def watch(args: argparse.Namespace) -> None:
    con = connect(args.dir)
    cols = meeting_columns(con)
    log_path = os.path.abspath(args.out or "wispr-probe-watch.jsonl")
    log = open(log_path, "a")
    stopping = {"now": False}
    signal.signal(signal.SIGINT, lambda *_: stopping.__setitem__("now", True))

    def emit(kind: str, mid: str, **data: Any) -> None:
        rec = {"at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds"), "event": kind, "meeting": "-" if mid == "-" else tag(mid), **data}
        log.write(json.dumps(rec, default=str) + "\n")
        log.flush()
        print(f"{dt.datetime.now(LOCAL).strftime('%H:%M:%S')} {tag(mid)} {kind} {json.dumps(data, default=str)[:160]}")

    prev = snapshot(con, args.dir, cols)
    print(f"Watching {len(prev)} meetings every {args.interval}s. Logging to {log_path}. Ctrl-C to stop and summarize.")
    emit("start", "-", meetings=len(prev))
    while not stopping["now"]:
        time.sleep(args.interval)
        try:
            cur = snapshot(con, args.dir, cols)
        except sqlite3.Error as e:
            emit("db_error", "-", error=str(e))
            continue
        for mid, row in cur.items():
            old = prev.get(mid)
            if old is None:
                emit("new_meeting", mid, **{k: v for k, v in row.items()})
                continue
            changes = {k: [old.get(k), v] for k, v in row.items() if old.get(k) != v and not (k in ("refined", "live") and v is None and k not in old)}
            if changes:
                if "refined" in changes and row.get("refined"):
                    info = scan_ndjson(os.path.join(args.dir, "meetings", mid, "refined.ndjson"))
                    changes["refined_parse"] = {k: info.get(k) for k in ("segments", "unparseable_lines", "ends_with_newline", "last_offset_s", "sha")}
                emit("change", mid, **changes)
        for mid in set(prev) - set(cur):
            emit("row_gone", mid)
        prev = cur
    emit("stop", "-")
    log.close()
    summarize(log_path)


def summarize(log_path: str) -> None:
    events: Dict[str, List[Dict[str, Any]]] = {}
    with open(log_path) as f:
        for line in f:
            rec = json.loads(line)
            if rec["meeting"] != "-":
                events.setdefault(rec["meeting"], []).append(rec)
    out = ["# Wispr Flow watch summary", "", f"From {os.path.basename(log_path)}. Seconds are wall-clock time on this Mac.", ""]
    for m, evs in events.items():
        def first_time(pred):
            for e in evs:
                if pred(e):
                    return e["at"]
            return None

        def changed(e, key, new=None):
            c = e.get(key)
            return isinstance(c, list) and len(c) == 2 and (new is None or c[1] == new)

        ended_set = first_time(lambda e: changed(e, "endedAt") and e["endedAt"][1] is not None)
        ended_values = [e["endedAt"][1] for e in evs if changed(e, "endedAt") and e["endedAt"][1] is not None]
        finalized = first_time(lambda e: changed(e, "finalized", 1))
        unfinalized = first_time(lambda e: changed(e, "finalized", 0))
        refined_changes = [e["at"] for e in evs if changed(e, "refined")]
        ended_changes = [e for e in evs if changed(e, "endedAt") and e["endedAt"][0] is not None]
        speaker_changes = [e for e in evs if changed(e, "speakerMapHash")]
        speaker_without_modified = [e["at"] for e in speaker_changes if not changed(e, "modifiedAt")]
        refined_without_modified = [e["at"] for e in evs if changed(e, "refined") and not changed(e, "modifiedAt")]
        out.append(f"## {m}")
        out.append(f"- events: {len(evs)}")
        out.append(f"- endedAt first set: {ended_set}")
        out.append(f"- finalized became 1: {finalized}  ({seconds_between(ended_set, finalized)} s after endedAt was first seen, "
                   f"{seconds_between(ended_values[0], finalized) if ended_values else None} s after the recorded endedAt)")
        out.append(f"- finalized went back to 0: {unfinalized}")
        out.append(f"- endedAt moved after being set (resume?): {len(ended_changes)}")
        out.append(f"- refined file changes: {len(refined_changes)}, last {refined_changes[-1] if refined_changes else None}")
        if finalized and refined_changes:
            after = [t for t in refined_changes if t > finalized]
            out.append(f"- refined changes after finalized: {len(after)}, last {seconds_between(finalized, after[-1]) if after else None} s after")
        out.append(f"- speakerMap changes: {len(speaker_changes)}; of those without a modifiedAt change: {len(speaker_without_modified)}")
        out.append(f"- refined changes without a modifiedAt change: {len(refined_without_modified)}")
        out.append("")
    path = log_path.rsplit(".", 1)[0] + "-summary.md"
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")
    print(f"Wrote {path}.")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=("report", "watch", "summarize"))
    p.add_argument("--dir", default=DEFAULT_DIR)
    p.add_argument("--limit", type=int, default=15)
    p.add_argument("--interval", type=float, default=1.0)
    p.add_argument("--out")
    args = p.parse_args()
    if args.command == "report":
        report(args)
    elif args.command == "watch":
        watch(args)
    else:
        summarize(os.path.abspath(args.out or "wispr-probe-watch.jsonl"))


if __name__ == "__main__":
    main()
