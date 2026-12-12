"""The flip desk's saved flips, in the user's game DB.

A flip is one item in one market: the plan (buy-up-to price, sell price, stack size, ...) and an
append-only list of events the player logs as they go (buy, post, sold, undercut, expired). The
page does the math from those; the server only stores them, so a flip survives a reload and shows
up on another device. Prices are copper per unit, times unix seconds.
"""

from __future__ import annotations

import json
import re
import time

STATUSES = ("active", "done")
EVENT_KINDS = ("buy", "post", "sold", "cancel", "expired", "note")
MAX_EVENTS = 500
MAX_FLIPS = 200

SCHEMA = """
CREATE TABLE IF NOT EXISTS {s}flips (
    id       INTEGER PRIMARY KEY,
    market   TEXT NOT NULL,
    item_id  INTEGER NOT NULL,
    name     TEXT,
    status   TEXT NOT NULL,           -- active | done
    paper    INTEGER NOT NULL DEFAULT 0,
    plan     TEXT NOT NULL,           -- JSON object
    events   TEXT NOT NULL,           -- JSON list
    created  INTEGER NOT NULL,
    updated  INTEGER NOT NULL
);
"""


def ensure(conn) -> str:
    s = "u." if any(r[1] == "u" for r in conn.execute("PRAGMA database_list")) else ""
    conn.executescript(SCHEMA.format(s=s))
    return s


def _row(r) -> dict:
    id_, market, item_id, name, status, paper, plan, events, created, updated = r
    return {"id": id_, "market": market, "item_id": item_id, "name": name, "status": status, "paper": bool(paper),
            "plan": json.loads(plan), "events": json.loads(events), "created": created, "updated": updated}


COLS = "id, market, item_id, name, status, paper, plan, events, created, updated"


def _schema(conn) -> str | None:
    """The schema prefix holding the flips table, or None before the first save (reads work on
    read-only connections, so they don't create it)."""
    s = "u." if any(r[1] == "u" for r in conn.execute("PRAGMA database_list")) else ""
    found = conn.execute(f"SELECT 1 FROM {s}sqlite_master WHERE type = 'table' AND name = 'flips'").fetchone()
    return s if found else None


def list_flips(conn, status: str | None = None, limit: int = 50) -> list[dict]:
    if status is not None and status not in STATUSES:
        raise ValueError(f"status must be one of {', '.join(STATUSES)}")
    s = _schema(conn)
    if s is None:
        return []
    where, args = ("WHERE status = ?", [status]) if status else ("", [])
    out = [_row(r) for r in conn.execute(f"SELECT {COLS} FROM {s}flips {where} ORDER BY status = 'done', updated DESC "
                                         "LIMIT ?", (*args, max(1, min(int(limit), MAX_FLIPS))))]
    for f in out:
        task = (f["plan"].get("order") or {}).get("task")
        f["game"] = game_buys(conn, task) if isinstance(task, str) else None
    return out


def _int(v, what: str, lo: int = 0) -> int:
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v != int(v) or v < lo:
        raise ValueError(f"{what} must be a whole number >= {lo}")
    return int(v)


def _clean_events(events) -> list[dict]:
    if not isinstance(events, list):
        raise ValueError("events must be a list")
    if len(events) > MAX_EVENTS:
        raise ValueError(f"at most {MAX_EVENTS} events per flip")
    out = []
    for e in events:
        if not isinstance(e, dict) or e.get("kind") not in EVENT_KINDS:
            raise ValueError(f"each event needs a kind: {', '.join(EVENT_KINDS)}")
        c = {"kind": e["kind"], "t": _int(e.get("t", 0), "event t")}
        for k in ("id", "post"):  # post events carry an id; sold/cancel/expired name the post
            if e.get(k) is not None:
                c[k] = str(e[k])[:40]
        if e["kind"] in ("buy", "post"):
            c["qty"] = _int(e.get("qty"), f"{e['kind']} qty", 1)
            c["price"] = _int(e.get("price"), f"{e['kind']} price")
        if e.get("deposit") is not None:
            c["deposit"] = _int(e["deposit"], "deposit")
        if e.get("note"):
            c["note"] = str(e["note"])[:500]
        out.append(c)
    return out


def save(conn, flip: dict) -> dict:
    """Create (no id) or replace a flip; returns it as stored."""
    if not isinstance(flip, dict):
        raise ValueError("flip must be an object")
    s = ensure(conn)
    market = str(flip.get("market") or "").strip()
    if not market:
        raise ValueError("market is required")
    item_id = _int(flip.get("item_id"), "item_id", 1)
    status = flip.get("status") or "active"
    if status not in STATUSES:
        raise ValueError(f"status must be one of {', '.join(STATUSES)}")
    plan = flip.get("plan") or {}
    if not isinstance(plan, dict):
        raise ValueError("plan must be an object")
    plan_json = json.dumps(plan, separators=(",", ":"))
    if len(plan_json) > 8000:
        raise ValueError("plan is too large")
    events = json.dumps(_clean_events(flip.get("events") or []), separators=(",", ":"))
    now = int(time.time())
    vals = (market, item_id, (flip.get("name") or None) and str(flip["name"])[:120], status,
            int(bool(flip.get("paper"))), plan_json, events)
    if flip.get("id"):
        fid = _int(flip["id"], "id", 1)
        cur = conn.execute(f"UPDATE {s}flips SET market = ?, item_id = ?, name = ?, status = ?, paper = ?, plan = ?, "
                           "events = ?, updated = ? WHERE id = ?", (*vals, now, fid))
        if not cur.rowcount:
            raise LookupError(f"no flip {fid}")
    else:
        if conn.execute(f"SELECT COUNT(*) FROM {s}flips").fetchone()[0] >= MAX_FLIPS:
            raise ValueError(f"at most {MAX_FLIPS} flips; delete some finished ones")
        fid = conn.execute(f"INSERT INTO {s}flips (market, item_id, name, status, paper, plan, events, created, "
                           "updated) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", (*vals, now, now)).lastrowid
    conn.commit()
    out = _row(conn.execute(f"SELECT {COLS} FROM {s}flips WHERE id = ?", (fid,)).fetchone())
    task = (out["plan"].get("order") or {}).get("task")
    out["game"] = game_buys(conn, task) if isinstance(task, str) else None
    return out


# In-game buy orders: a real (not paper) active flip with plan.order = {task, qty, max_unit} becomes
# a buy task in Tasks.lua, so the addon's queue buys it one listing per click with a live price
# check. The task id changes whenever the order is re-sent, so earlier buys don't count against it.
ORDER_TASK = re.compile(r"^f\d+o\d+$")


def game_orders(conn, plan_id: str) -> list[dict]:
    """Buy tasks for Tasks.lua under plan `plan_id`. qty is the order less what the game already
    bought for that task under other plans (the addon counts this plan's own buys itself)."""
    s = _schema(conn)
    if s is None:
        return []
    out = []
    for fid, item_id, name, plan in conn.execute(
            f"SELECT id, item_id, name, plan FROM {s}flips WHERE status = 'active' AND paper = 0 ORDER BY id"):
        order = json.loads(plan).get("order") or {}
        task, qty, max_unit = order.get("task"), order.get("qty"), order.get("max_unit")
        if not (isinstance(task, str) and ORDER_TASK.match(task) and isinstance(qty, int) and qty > 0
                and isinstance(max_unit, int) and max_unit > 0):
            continue
        bought = conn.execute(f"SELECT COALESCE(SUM(qty), 0) FROM {s}task_results WHERE task = ? AND plan != ?",
                              (task, plan_id)).fetchone()[0]
        if qty - bought > 0:
            out.append({"id": task, "kind": "buy", "item": item_id, "qty": qty - bought, "max_unit": max_unit,
                        "est_min": 1, "why": f"Flip desk: {name or item_id} at or below your buy price"[:200]})
    return out


def game_buys(conn, task: str) -> dict:
    """What the addon reported buying for an order task, summed over every plan it shipped in."""
    s = _schema(conn)
    row = conn.execute(f"SELECT COALESCE(SUM(qty), 0), COALESCE(SUM(paid), 0), MAX(ts) FROM {s}task_results "
                       "WHERE task = ?", (task,)).fetchone() if s is not None else (0, 0, None)
    return {"qty": row[0], "paid": row[1], "last": row[2]}


def delete(conn, flip_id: int) -> bool:
    s = _schema(conn)
    if s is None:
        return False
    n = conn.execute(f"DELETE FROM {s}flips WHERE id = ?", (int(flip_id),)).rowcount
    conn.commit()
    return bool(n)
