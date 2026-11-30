"""Read-only market data for tools and assistants: markets, item search, current prices, price
history, and the pricing.py outputs (market values, deals, crafts) as JSON.

Everything here runs on a read-only connection to market.sqlite (mode=ro + query_only), so
these paths can never write to it. Prices are copper per unit; times are unix seconds, with an
ISO 8601 UTC copy next to each one (`*_iso`).

The functions take plain arguments and return dicts, so the HTTP routes below (/api/v1/market/*)
and the MCP tools (mcp_server.py) share them.
"""

from __future__ import annotations

import datetime as dt
import json
import sqlite3
import time
from urllib.request import pathname2url

from fastapi import APIRouter, Depends, HTTPException, Query

from . import archive, auth, db, ledger, pricing, region, services, settings, store, tsm
from .auth import User
from .collector import load_config

MAX_ITEMS = 100          # items per current/values request
MAX_SEARCH = 100
MAX_ROWS = 1000          # history rows per page
MAX_WINDOW_DAYS = 90
RESOLUTIONS = ("raw", "hourly", "daily")


def iso(ts: int | None) -> str | None:
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts else None


def _ro_uri(path) -> str:
    return f"file:{pathname2url(str(path))}?mode=ro"


def ro_conn(user_id: int | None = None) -> sqlite3.Connection:
    """market.sqlite opened read-only; with user_id, that user's game DB attached as "u" (also
    read-only), the same layout reports use."""
    if not settings.MARKET_DB.exists():
        raise HTTPException(503, "no market data yet")
    conn = sqlite3.connect(_ro_uri(settings.MARKET_DB), uri=True, timeout=30, check_same_thread=False)
    conn.execute("PRAGMA query_only = 1")
    if user_id is not None:
        path = db.user_db_path(user_id)
        ledger.connect(str(path)).close()  # create the user's (empty) game tables on first use
        conn.execute("ATTACH DATABASE ? AS u", (_ro_uri(path),))
    return conn


def _clamp(v: int | None, lo: int, hi: int, default: int) -> int:
    return default if v is None else max(lo, min(int(v), hi))


def _market_mid(conn, market: str) -> int:
    row = conn.execute("SELECT mid FROM markets WHERE name = ? AND mid IS NOT NULL", (market,)).fetchone()
    if not row:
        names = [r[0] for r in conn.execute("SELECT name FROM markets ORDER BY name")]
        raise HTTPException(404, f"unknown market {market!r}; markets: {', '.join(names)}")
    return row[0]


def _latest(conn, market: str) -> int | None:
    return conn.execute("SELECT MAX(last_modified) FROM snapshots WHERE market = ?", (market,)).fetchone()[0]


def _table(conn, market: str, hours: int) -> tuple[dict, int | None]:
    """pricing.price_table for one market (API snapshots only, no in-game scans), over the
    `hours` ending at the market's latest snapshot (so a stalled collector still answers)."""
    end = _latest(conn, market)
    return (pricing.price_table(conn, hours, [market], now=end + 1, scan_chars=[]) if end else {}), end


def _names(conn, ids) -> dict[int, str | None]:
    ids = list(set(ids))
    out: dict[int, str | None] = {i: None for i in ids}
    for i in range(0, len(ids), 500):
        chunk = ids[i:i + 500]
        out.update(conn.execute(f"SELECT item_id, name FROM items WHERE item_id IN ({','.join('?' * len(chunk))})",
                                chunk))
    return _game_names(conn, out)


def _game_names(conn, out: dict) -> dict:
    """Fill names the item API hasn't given yet from what the game client reported (item_meta)."""
    missing = [i for i, n in out.items() if not n]
    for i in range(0, len(missing), 500):
        chunk = missing[i:i + 500]
        try:
            out.update((k, n) for k, n in conn.execute(
                f"SELECT item_id, name FROM item_meta WHERE name IS NOT NULL AND item_id IN ({','.join('?' * len(chunk))})",
                chunk))
        except sqlite3.OperationalError:  # no game DB attached
            break
    missing = [i for i, n in out.items() if not n]  # then TSM's (Forever's item API lacks many)
    for i in range(0, len(missing), 500):
        chunk = missing[i:i + 500]
        try:
            out.update((k, n) for k, n in conn.execute(
                f"SELECT id, MAX(name) FROM tsm_prices WHERE kind = 'items' AND name IS NOT NULL "
                f"AND id IN ({','.join('?' * len(chunk))}) GROUP BY id", chunk))
        except sqlite3.OperationalError:  # older database: no TSM table
            break
    return out


def resolve_items(conn, items) -> list[int]:
    """Item ids, or names (exact match first, else the best partial match), in order."""
    if isinstance(items, (str, int)):
        items = [items]
    out = []
    for raw in items:
        for part in str(raw).split(","):
            part = part.strip()
            if not part:
                continue
            if part.isdigit():
                out.append(int(part))
                continue
            row = conn.execute("SELECT item_id FROM items WHERE name = ? COLLATE NOCASE ORDER BY item_id LIMIT 1",
                               (part,)).fetchone() or conn.execute(
                "SELECT item_id FROM items WHERE name LIKE ? ORDER BY length(name), item_id LIMIT 1",
                (f"%{part}%",)).fetchone()
            if not row:
                raise HTTPException(404, f"no known item named {part!r} (pass the item id instead)")
            out.append(row[0])
    if not out:
        raise HTTPException(400, "no items given")
    if len(out) > MAX_ITEMS:
        raise HTTPException(400, f"at most {MAX_ITEMS} items per request")
    return list(dict.fromkeys(out))


# ---------------------------------------------------------------------------
# Queries
# ---------------------------------------------------------------------------

def list_markets(conn) -> dict:
    rows = conn.execute("""
        SELECT m.name, m.kind, m.region, m.namespace, m.game, m.realms, COUNT(s.id), MIN(s.last_modified),
               MAX(s.last_modified), (SELECT COUNT(*) FROM item_current c WHERE c.market_id = m.mid)
        FROM markets m LEFT JOIN snapshots s ON s.market = m.name
        WHERE m.mid IS NOT NULL GROUP BY m.name ORDER BY m.name""").fetchall()
    return {"markets": [
        {"name": name, "kind": kind, "region": region, "namespace": ns, "game": game,
         "realms": json.loads(realms or "[]"), "snapshots": n, "first_snapshot": first,
         "first_snapshot_iso": iso(first), "last_snapshot": last, "last_snapshot_iso": iso(last),
         "items_listed": items}
        for name, kind, region, ns, game, realms, n, first, last, items in rows]}


def search_items(conn, query: str, limit: int | None = None, offset: int = 0) -> dict:
    """Items by id or (partial, case-insensitive) name. Only names the server has cached are
    searchable; ids always work."""
    query = (query or "").strip()
    if not query:
        raise HTTPException(400, "query is required")
    limit, offset = _clamp(limit, 1, MAX_SEARCH, 25), max(0, int(offset or 0))
    if query.isdigit():
        row = conn.execute("SELECT item_id, name, quality FROM items WHERE item_id = ?", (int(query),)).fetchone()
        rows, total = [row or (int(query), None, None)], 1
    else:
        like = f"%{query}%"
        total = conn.execute("SELECT COUNT(*) FROM items WHERE name LIKE ?", (like,)).fetchone()[0]
        rows = conn.execute("""SELECT item_id, name, quality FROM items WHERE name LIKE ?
                               ORDER BY name = ? COLLATE NOCASE DESC, name LIKE ? DESC, length(name), item_id
                               LIMIT ? OFFSET ?""", (like, query, f"{query}%", limit, offset)).fetchall()
    nxt = offset + len(rows)
    return {"query": query, "total": total, "offset": offset, "next_offset": nxt if nxt < total else None,
            "items": [{"item_id": i, "name": n, "quality": q} for i, n, q in rows]}


STATE_KEYS = store.STATE_FIELDS  # min_price, p10, median, quantity, auctions, depth5, depth10, depth25


def current_prices(conn, market: str, items) -> dict:
    """Latest state per item (and variant) in one market. `changed` is when that state was first
    seen; it holds through `as_of`, the market's latest snapshot."""
    mid = _market_mid(conn, market)
    ids = resolve_items(conn, items)
    last = _latest(conn, market)
    rows = conn.execute(f"""
        SELECT c.item_id, c.variant, s.last_modified, {', '.join('c.' + k for k in STATE_KEYS)}
        FROM item_current c JOIN snapshots s ON s.id = c.snap
        WHERE c.market_id = ? AND c.item_id IN ({','.join('?' * len(ids))})
        ORDER BY c.item_id, c.variant""", (mid, *ids)).fetchall()
    names = _names(conn, ids)
    labels = store.variant_labels(conn, [r[1] for r in rows])
    found: dict[int, list] = {}
    for item, variant, changed, *state in rows:
        found.setdefault(item, []).append({"item_id": item, "variant": variant,
                                           "variant_label": labels[variant], "name": names.get(item),
                                           "listed": True, **dict(zip(STATE_KEYS, state)),
                                           "changed": changed, "changed_iso": iso(changed)})
    out = []
    for i in ids:
        out += found.get(i) or [{"item_id": i, "variant": 0, "name": names.get(i), "listed": False,
                                 **{k: None for k in STATE_KEYS}, "quantity": 0, "auctions": 0}]
    return {"market": market, "as_of": last, "as_of_iso": iso(last), "items": out}


def region_prices(conn, market: str, items) -> dict:
    """One realm's prices next to the region's for the same items: expected = what other realms
    charge, adjusted to this realm's size; raw = their plain median; ratio = this realm's p10 over
    expected (about 1 = normal here, well under = cheap even allowing for size)."""
    mid = _market_mid(conn, market)
    ids = resolve_items(conn, items)
    view = region.expected(conn, market, None)
    if not view:
        raise HTTPException(400, f"{market} has no region baseline (commodities, or too few realms collected)")
    rows = conn.execute(f"""SELECT item_id, variant, min_price, p10, quantity FROM item_current
                            WHERE market_id = ? AND item_id IN ({','.join('?' * len(ids))})""", (mid, *ids)).fetchall()
    here = {(i, v): (mn, p10, q) for i, v, mn, p10, q in rows}
    keys = sorted({k for k in view if k[0] in ids} | set(here), key=lambda k: (k[0], k[1] < 0, k[1]))
    names = _names(conn, ids)
    labels = store.variant_labels(conn, [v for _, v in keys])
    out = []
    for item, variant in keys:
        mn, p10, qty = here.get((item, variant), (None, None, 0))
        v = view.get((item, variant), {})
        out.append({"item_id": item, "variant": variant, "variant_label": labels[variant], "name": names.get(item),
                    "min_price": mn, "p10": p10, "quantity": qty, "region_expected": v.get("expected"),
                    "region_raw": v.get("raw"), "region_realms": v.get("realms"),
                    "ratio": round(p10 / v["expected"], 3) if p10 and v.get("expected") else None})
    return {"market": market, "items": out}


def _bucket(t: int, resolution: str) -> int:
    return t // 3600 * 3600 if resolution == "hourly" else t // 86400 * 86400


def _aggregate(rows: list[dict], resolution: str) -> list[dict]:
    """Per bucket: lowest min_price, mean p10/median/quantity/auctions/depth over the snapshots
    in it, summed sold/gone, and the state at the bucket's last snapshot (close_*)."""
    groups: dict[int, list[dict]] = {}
    for r in rows:
        groups.setdefault(_bucket(r["time"], resolution), []).append(r)
    out = []
    for t, rs in groups.items():
        def mean(k):
            vals = [r[k] for r in rs if r[k] is not None]
            return round(sum(vals) / len(vals)) if vals else None
        mins = [r["min_price"] for r in rs if r["min_price"] is not None]
        out.append({"time": t, "time_iso": iso(t), "samples": len(rs), "min_price": min(mins) if mins else None,
                    **{k: mean(k) for k in STATE_KEYS if k != "min_price"},
                    "close_min_price": rs[-1]["min_price"], "close_quantity": rs[-1]["quantity"],
                    "sold": sum(r["sold"] for r in rs), "gone": sum(r["gone"] for r in rs)})
    return out


def price_history(conn, market: str, item, variant: int = 0, since: int | None = None, until: int | None = None,
                  resolution: str = "hourly", limit: int | None = None, offset: int = 0) -> dict:
    """One item's state at every snapshot in [since, until], rebuilt from item_states: a state
    row holds until the item's next row, so unchanged snapshots repeat it. sold/gone belong to
    the snapshot that recorded them (0 elsewhere). `hourly`/`daily` aggregate per UTC bucket."""
    if resolution not in RESOLUTIONS:
        raise HTTPException(400, f"resolution must be one of {', '.join(RESOLUTIONS)}")
    mid = _market_mid(conn, market)
    item_id = resolve_items(conn, item)[0]
    now = int(time.time())
    until = now if until is None else int(until)
    since = until - 7 * 86400 if since is None else int(since)
    if until - since > MAX_WINDOW_DAYS * 86400:
        raise HTTPException(400, f"window is limited to {MAX_WINDOW_DAYS} days")
    limit, offset = _clamp(limit, 1, MAX_ROWS, 500), max(0, int(offset or 0))
    snaps = conn.execute("SELECT id, last_modified FROM snapshots WHERE market = ? AND last_modified BETWEEN ? AND ? "
                         "ORDER BY id", (market, since, until)).fetchall()
    rows: list[dict] = []
    if snaps:
        prior = archive.last_state(conn, mid, item_id, variant, snaps[0][0] - 1)
        states = [r[2:] for r in archive.states(conn, mid, [item_id], variant, snaps[0][0], snaps[-1][0])]
        state, i = prior[2:] if prior else None, 0
        for sid, lm in snaps:
            changed = False
            while i < len(states) and states[i][0] <= sid:
                state, changed = states[i], states[i][0] == sid
                i += 1
            if state is None:
                continue  # not seen in this market yet
            rows.append({"time": lm, "time_iso": iso(lm), "snapshot": sid, **dict(zip(STATE_KEYS, state[1:9])),
                         "sold": state[9] if changed else 0, "gone": state[10] if changed else 0,
                         "changed": changed})
    if resolution != "raw":
        rows = _aggregate(rows, resolution)
    total = len(rows)
    page = rows[offset:offset + limit]
    nxt = offset + len(page)
    return {"market": market, "item_id": item_id, "variant": variant,
            "variant_label": store.variant_labels(conn, [variant])[variant], "name": _names(conn, [item_id])[item_id],
            "since": since, "since_iso": iso(since), "until": until, "until_iso": iso(until),
            "resolution": resolution, "total": total, "offset": offset,
            "next_offset": nxt if nxt < total else None, "rows": page}


def _price_dict(p: pricing.Price, name: str | None, labels: dict, extra: dict | None = None) -> dict:
    return {"item_id": p.item_id, "variant": p.variant, "variant_label": labels.get(p.variant), "name": name,
            "market_value": p.market_value,
            "current_min": p.current_min, "current_p10": p.current_p10, "buy": p.buy, "sell": p.sell,
            "sold_per_day": round(p.sold_per_day, 2), "definite_sold_per_day": round(p.bought_per_day, 2),
            "as_of": p.as_of, "as_of_iso": iso(p.as_of), **(extra or {})}


def _turnover_dict(t: pricing.Turnover | None) -> dict:
    """Listing turnover over pricing.TURNOVER_DAYS: is it 50 posted a day and 5 sold, or 5000?"""
    if t is None or not t.days:
        return {"listed_per_day": None, "posts_per_day": None, "sell_through": None, "avg_sold_price": None}
    return {"listed_per_day": round(t.listed_per_day, 2), "posts_per_day": round(t.posts / t.days, 2),
            "sell_through": None if t.sell_through is None else round(t.sell_through, 3),
            "avg_sold_price": t.avg_sold_price}


def _market_game(conn, market: str) -> tuple[str, str]:
    row = conn.execute("SELECT COALESCE(game, 'retail'), region FROM markets WHERE name = ?", (market,)).fetchone()
    return (row[0], row[1]) if row else ("retail", "")


SORTS = ("sold", "listed", "sell_through")


def market_values(conn, market: str, items=None, hours: int = 72, min_sold: float = 0.0,
                  limit: int | None = None, offset: int = 0, sort: str = "sold", min_listed: float = 0.0) -> dict:
    """Goldmine's price model (see _table) for one market, plus each item's historical value (the
    same model over pricing.HISTORICAL_DAYS), its listing turnover over pricing.TURNOVER_DAYS and,
    where TSM publishes it, TSM's numbers. With `items`, just those, with a row per pet breed /
    gear bonus set after the item-wide one; otherwise every item (item-wide rows only), sorted by
    `sort`: sold (sold/day, the default), listed (units posted/day) or sell_through."""
    _market_mid(conn, market)
    hours = _clamp(hours, 1, 24 * 30, 72)
    if sort not in SORTS:
        raise HTTPException(400, f"sort must be one of {', '.join(SORTS)}")
    table, end = _table(conn, market, hours)
    turn = pricing.cached_turnover(conn, market, end - pricing.TURNOVER_DAYS * 86400) if end else {}
    if items:
        ids = resolve_items(conn, items)
        by_item: dict[int, list] = {}
        for (i, _), p in sorted(table.items()):
            by_item.setdefault(i, []).append(p)
        prices = [p for i in ids for p in by_item.get(i) or [pricing.Price(i)]]
        total, offset = len(prices), 0
    else:
        limit, offset = _clamp(limit, 1, MAX_ITEMS, 50), max(0, int(offset or 0))
        empty = pricing.Turnover()
        rank = {"sold": lambda p: -p.sold_per_day,
                "listed": lambda p: -turn.get((p.item_id, p.variant), empty).listed_per_day,
                "sell_through": lambda p: -(turn.get((p.item_id, p.variant), empty).sell_through or 0)}[sort]
        ranked = sorted((p for p in table.values() if p.variant >= 0 and p.sold_per_day >= min_sold
                         and (p.market_value or p.current_min)
                         and turn.get((p.item_id, p.variant), empty).listed_per_day >= min_listed),
                        key=lambda p: (rank(p), p.item_id))
        total, prices = len(ranked), ranked[offset:offset + limit]
    names = _names(conn, [p.item_id for p in prices])
    labels = store.variant_labels(conn, [p.variant for p in prices])
    hist = pricing.cached_market_stats(conn, market, end - pricing.HISTORICAL_DAYS * 86400) if end else {}
    game, reg = _market_game(conn, market)
    their = tsm.lookup(conn, game, reg, [p.item_id for p in prices], tsm.realm_slug(load_config(), market))
    nxt = offset + len(prices)
    return {"market": market, "window_hours": hours, "turnover_days": pricing.TURNOVER_DAYS,
            "historical_days": pricing.HISTORICAL_DAYS, "as_of": end, "as_of_iso": iso(end), "total": total,
            "offset": offset, "next_offset": nxt if nxt < total else None,
            "items": [_price_dict(p, names.get(p.item_id), labels, {
                "historical": (hist.get((p.item_id, p.variant)) or (None,))[0],
                **_turnover_dict(turn.get((p.item_id, p.variant))),
                "tsm": their.get(p.item_id) if p.variant >= 0 else None}) for p in prices]}


def deals(conn, market: str, hours: int = 72, max_ratio: float = 0.7, min_sold: float = 1.0,
          limit: int | None = None) -> dict:
    """pricing.deal_report for one market: listed at <= max_ratio of market value, selling at
    least min_sold units/day. profit_per_unit is after the 5% AH cut."""
    _market_mid(conn, market)
    hours, limit = _clamp(hours, 1, 24 * 30, 72), _clamp(limit, 1, MAX_ITEMS, 40)
    table, end = _table(conn, market, hours)
    found = region.annotate(conn, market, pricing.deal_report(table, max_ratio, min_sold))
    names = _names(conn, [d.item_id for d in found[:limit]])
    labels = store.variant_labels(conn, [d.variant for d in found[:limit]])
    return {"market": market, "window_hours": hours, "as_of": end, "as_of_iso": iso(end),
            "max_ratio": max_ratio, "min_sold": min_sold,
            "total": len(found),
            "deals": [_deal_dict(d, names, labels) for d in found[:limit]]}


def _deal_dict(d: pricing.Deal, names, labels: dict) -> dict:
    return {"item_id": d.item_id, "variant": d.variant, "variant_label": labels.get(d.variant),
            "name": names.get(d.item_id), "current_min": d.current_min,
            "region_expected": d.region_expected, "region_raw": d.region_raw, "region_realms": d.region_realms,
            "region_ratio": round(d.region_ratio, 3) if d.region_ratio else None, "verdict": d.verdict,
            "market_value": d.market_value, "discount": round(d.discount, 3), "profit_per_unit": d.profit_per_unit,
            "sold_per_day": round(d.sold_per_day, 2)}


def listings(conn, market: str, item) -> dict:
    """The item's open listings as of the market's latest snapshot, cheapest first, grouped by unit
    price and stack size: what buying out "everything up to X" would take, one auction at a time."""
    mid = _market_mid(conn, market)
    item_id = resolve_items(conn, item)[0]
    rows = conn.execute("""SELECT unit_price, qty_last, COUNT(*), MIN(first_snap) FROM auctions
                           WHERE market_id = ? AND item_id = ? AND ended_snap IS NULL AND unit_price IS NOT NULL
                           GROUP BY unit_price, qty_last ORDER BY unit_price, qty_last""", (mid, item_id)).fetchall()
    snaps = sorted({r[3] for r in rows})
    first = dict(conn.execute(f"SELECT id, last_modified FROM snapshots WHERE id IN ({','.join('?' * len(snaps))})",
                              snaps).fetchall()) if snaps else {}
    out, units, cost = [], 0, 0
    for price, qty, n, snap in rows:
        units += qty * n
        cost += price * qty * n
        out.append({"unit_price": price, "stack": qty, "auctions": n, "units": qty * n,
                    "cum_units": units, "cum_cost": cost, "first_seen": first.get(snap)})
    last = _latest(conn, market)
    return {"market": market, "item_id": item_id, "name": _names(conn, [item_id])[item_id], "as_of": last,
            "as_of_iso": iso(last), "units": units, "listings": out}


def parse_item_input(text: str) -> str:
    """An item as typed or pasted: an in-game link (|Hitem:1710:...|h[Name]|h), "[Name]", a name or an id."""
    text = (text or "").strip()
    item_id, name = ledger.parse_item(text)
    if item_id:
        return str(item_id)
    return (name or "").strip().strip("[]").strip()


def flip_item(conn, market: str, item: str, days: int = 14) -> dict:
    """Everything the flip desk needs about one item in one market, without building the whole
    market's price table: latest state, open listings, daily history and TSM's numbers."""
    query = parse_item_input(item)
    if not query:
        raise HTTPException(400, "paste an item link, or type a name or id")
    book = listings(conn, market, query)
    item_id = book["item_id"]
    now = current_prices(conn, market, [item_id])["items"][0]
    hist = price_history(conn, market, item_id, since=(book["as_of"] or int(time.time())) - days * 86400,
                         until=book["as_of"], resolution="daily", limit=days + 2)["rows"] if book["as_of"] else []
    game, reg = _market_game(conn, market)
    their = tsm.lookup(conn, game, reg, [item_id], tsm.realm_slug(load_config(), market)).get(item_id) or {}
    meta = None
    try:
        row = conn.execute("SELECT stack_size, sell_price FROM item_meta WHERE item_id = ?", (item_id,)).fetchone()
        meta = {"stack_size": row[0], "vendor_price": row[1]} if row else None
    except sqlite3.OperationalError:  # no game DB attached
        pass
    return {**book, "game": game, "current": {k: now.get(k) for k in STATE_KEYS},
            "daily": [{k: r[k] for k in ("time", "min_price", "p10", "median", "close_min_price", "quantity",
                                         "sold")} for r in hist],
            "tsm": their, "meta": meta}


MAX_CRAFTS = 1000  # crafts per market set per request


def craft_row(c, names: dict) -> dict:
    return {"recipe_id": c.recipe_id, "name": c.name or names.get(c.output_item), "profession": c.profession,
            "crafters": c.crafters, "output_item": c.output_item, "output_name": names.get(c.output_item),
            "output_qty": c.output_qty, "cost": c.cost, "revenue": c.revenue, "profit": c.profit,
            "listed": c.listed, "sold_per_day": round(c.sold_per_day, 2),
            "definite_sold_per_day": round(c.bought_per_day, 2), "cooldown": c.cooldown,
            "ready_at": c.ready_at, "ready_at_iso": iso(c.ready_at), "other_ranks": c.ranks,
            "missing_prices": [{"item_id": m, "name": names.get(m)} for m in c.missing]}


def crafts(conn, hours: int = 72, limit: int | None = None, offset: int = 0, profession: str | None = None,
           min_sold: float = 0.0, priced_only: bool = False) -> dict:
    """The user's craft report per market set (needs `conn` from ro_conn(user_id)): every recipe
    their characters know, reagents costed at what buying CRAFT_BATCH crafts' worth costs now,
    sold at min(market value, lowest listing) after the AH cut. Same numbers as `goldmine.py crafts`."""
    hours, limit = _clamp(hours, 1, 24 * 30, 72), _clamp(limit, 1, MAX_CRAFTS, 40)
    offset = max(0, int(offset or 0))
    exports = ledger.set_reports(conn, services.cli_args(conn, hours=hours))
    sets = []
    for ex in exports:
        found = [c for c in ex.crafts
                 if (not profession or (c.profession or "").lower() == profession.lower())
                 and c.bought_per_day >= (min_sold or 0) and (not priced_only or c.profit is not None)]
        if not found:
            continue
        top = found[offset:offset + limit]
        names = _names(conn, {c.output_item for c in top} | {m for c in top for m in c.missing})
        st = ex.set
        nxt = offset + limit
        sets.append({"set": {"kind": st.kind, "game": st.game, "region": st.region, "name": st.name,
                             "markets": st.markets, "realms": st.realms, "characters": st.chars},
                     "total": len(found), "offset": offset, "next_offset": nxt if nxt < len(found) else None,
                     "professions": sorted({c.profession for c in ex.crafts if c.profession}),
                     "crafts": [craft_row(c, names) for c in top]})
    return {"window_hours": hours, "batch": pricing.CRAFT_BATCH, "sets": sets}


# ---------------------------------------------------------------------------
# HTTP routes (client-key auth, like the rest of /api/v1)
# ---------------------------------------------------------------------------

router = APIRouter(prefix="/api/v1/market")


def _run(fn, *args, user_id: int | None = None, **kw):
    conn = ro_conn(user_id)
    try:
        return fn(conn, *args, **kw)
    finally:
        conn.close()


@router.get("/markets")
def api_markets(user: User = Depends(auth.market_user)):
    return _run(list_markets)


@router.get("/items")
def api_items(q: str, limit: int | None = None, offset: int = 0, user: User = Depends(auth.market_user)):
    return _run(search_items, q, limit=limit, offset=offset)


@router.get("/current")
def api_current(market: str, item: list[str] = Query(...), user: User = Depends(auth.market_user)):
    return _run(current_prices, market, item)


@router.get("/listings")
def api_listings(market: str, item: str, user: User = Depends(auth.market_user)):
    return _run(listings, market, parse_item_input(item))


@router.get("/region")
def api_region(market: str, item: list[str] = Query(...), user: User = Depends(auth.market_user)):
    return _run(region_prices, market, item)


@router.get("/history")
def api_history(market: str, item: str, variant: int = 0, since: int | None = None, until: int | None = None,
                resolution: str = "hourly", limit: int | None = None, offset: int = 0,
                user: User = Depends(auth.market_user)):
    return _run(price_history, market, item, variant=variant, since=since, until=until, resolution=resolution,
                limit=limit, offset=offset)


@router.get("/values")
def api_values(market: str, item: list[str] | None = Query(None), hours: int = 72, min_sold: float = 0.0,
               limit: int | None = None, offset: int = 0, sort: str = "sold", min_listed: float = 0.0,
               user: User = Depends(auth.market_user)):
    return _run(market_values, market, item, hours=hours, min_sold=min_sold, limit=limit, offset=offset,
                sort=sort, min_listed=min_listed)


@router.get("/deals")
def api_deals(market: str, hours: int = 72, max_ratio: float = 0.7, min_sold: float = 1.0, limit: int | None = None,
              user: User = Depends(auth.market_user)):
    return _run(deals, market, hours=hours, max_ratio=max_ratio, min_sold=min_sold, limit=limit)


@router.get("/crafts")
def api_crafts(hours: int = 72, limit: int | None = None, offset: int = 0, profession: str | None = None,
               min_sold: float = 0.0, priced_only: bool = False, user: User = Depends(auth.market_user)):
    return _run(crafts, hours=hours, limit=limit, offset=offset, profession=profession, min_sold=min_sold,
                priced_only=priced_only, user_id=user.id)
