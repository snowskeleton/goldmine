// Flip desk: plan a buy-out-and-repost on one item from its open listings, then track it stack by
// stack (buy, post, sold / undercut / expired) with reminders. Prices are copper per unit. The math
// runs here; the server stores flips (/web/flips) and serves item data (/web/flip/item). No dependencies.
(function () {
  const root = document.getElementById("flipdesk");
  if (!root) return;
  const CUT = 0.05;  // the AH's cut of every sale
  const $ = (id) => document.getElementById(id);
  const esc = (t) => String(t ?? "").replace(/[&<>"]/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[ch]));
  const now = () => Math.floor(Date.now() / 1000);
  const store = {
    get(k, d) { try { const v = localStorage.getItem("flip." + k); return v == null ? d : JSON.parse(v); } catch (e) { return d; } },
    set(k, v) { try { localStorage.setItem("flip." + k, JSON.stringify(v)); } catch (e) { /* private window */ } },
  };

  // ---- money: copper <-> "1g 05s", "3s 74c"; typed bare numbers are silver ("3.74" = 3s 74c)
  function plain(c) {
    if (c == null || isNaN(c)) return "";
    const a = Math.abs(Math.round(c)), sign = c < 0 ? "-" : "";
    const g = Math.floor(a / 10000), s = Math.floor(a / 100) % 100, cu = a % 100;
    const parts = [];
    if (g) parts.push(`${g.toLocaleString()}g`);
    if (s) parts.push(`${g ? String(s).padStart(2, "0") : s}s`);
    if (cu || !parts.length) parts.push(`${(g || s) ? String(cu).padStart(2, "0") : cu}c`);
    return sign + parts.join(" ");
  }
  function money(c, signed) {
    if (c == null || isNaN(c)) return '<span class="muted">–</span>';
    c = Math.round(c);
    const a = Math.abs(c), sign = c < 0 ? "−" : (signed && c > 0 ? "+" : "");
    const g = Math.floor(a / 10000), s = Math.floor(a / 100) % 100, cu = a % 100;
    let body;
    if (g >= 100) body = `${g.toLocaleString()}<i class="g">g</i>`;
    else if (g) body = `${g}<i class="g">g</i> ${String(s).padStart(2, "0")}<i class="s">s</i>`;
    else if (s) body = `${s}<i class="s">s</i> ${String(cu).padStart(2, "0")}<i class="c">c</i>`;
    else body = `${cu}<i class="c">c</i>`;
    const cls = signed ? (c < 0 ? " neg" : c > 0 ? " pos" : "") : "";
    return `<span class="money${cls}" title="${esc(plain(c))}">${sign}${body}</span>`;
  }
  function parseMoney(text) {
    const t = String(text ?? "").trim().toLowerCase().replace(/,/g, "");
    if (!t) return null;
    if (/^\d+(\.\d+)?$/.test(t)) return Math.round(parseFloat(t) * 100);
    let total = 0, rest = t;
    rest = rest.replace(/(\d+(?:\.\d+)?)\s*([gsc])/g, (_, n, u) => { total += parseFloat(n) * { g: 10000, s: 100, c: 1 }[u]; return ""; });
    return rest.trim() ? NaN : Math.round(total);
  }
  const ago = (t) => {
    const d = Math.max(0, now() - t);
    if (d < 60) return `${d}s`;
    if (d < 3600) return `${Math.floor(d / 60)} min`;
    if (d < 172800) return `${Math.floor(d / 3600)} h ${Math.floor(d / 60) % 60 ? (Math.floor(d / 60) % 60) + " min" : ""}`.trim();
    return `${Math.floor(d / 86400)} days`;
  };
  const clock = (t) => new Date(t * 1000).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
  const n0 = (v) => (v == null ? "–" : Math.round(v).toLocaleString());
  const pct = (v) => (v == null || !isFinite(v) ? "–" : `${v >= 0 ? "+" : ""}${(v * 100).toFixed(0)}%`);

  // ---- state
  const markets = JSON.parse(root.dataset.markets || "[]");
  let item = null;               // /web/flip/item for the loaded item
  let flips = [];
  let selected = null;           // id of the flip being tracked
  let showDone = false;
  let form = {};                 // planner inputs, as typed
  let undercutFor = null;
  let bookRows = 25;        // post id whose undercut form is open
  const itemCache = {};          // "market|item_id" -> {data, at}
  const lastAlert = {};          // flip id -> unix s
  const alertedUndercut = {};    // post id -> as_of already alerted

  // ---- server
  async function getJSON(url) {
    const res = await fetch(url, { headers: { Accept: "application/json" }, credentials: "same-origin" });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    return data;
  }
  async function fetchItem(market, query) {
    const data = await getJSON(`/web/flip/item?${new URLSearchParams({ market, item: query })}`);
    itemCache[`${market}|${data.item_id}`] = { data, at: now() };
    return data;
  }
  async function loadFlips() {
    flips = (await getJSON("/web/flips?limit=200")).flips;
    renderList();
  }
  async function saveFlip(f) {
    const saved = await postJSON("/web/flips", f);
    const i = flips.findIndex((x) => x.id === saved.id);
    if (i >= 0) flips[i] = saved; else flips.unshift(saved);
    return saved;
  }
  function showError(err) {
    const e = $("ferror");
    e.textContent = err ? (err.message || String(err)) : "";
    e.hidden = !err;
  }

  // ---- planning math
  // Buy every auction priced <= buyMax, cheapest first, skipping any that would break the budget;
  // whatever is left is what you'll be posting against.
  function buyPlan(listings, buyMax, budget) {
    let units = 0, cost = 0, auctions = 0;
    const left = [];
    for (const g of listings) {
      let bought = 0;
      if (g.unit_price <= buyMax) {
        for (let k = 0; k < g.auctions; k++) {
          const c = g.unit_price * g.stack;
          if (budget && cost + c > budget) break;
          cost += c; units += g.stack; auctions++; bought++;
        }
      }
      if (bought < g.auctions) left.push({ ...g, auctions: g.auctions - bought, units: (g.auctions - bought) * g.stack });
    }
    return { units, cost, auctions, avg: units ? cost / units : null, left, wall: left.length ? left[0].unit_price : null };
  }
  function highOf(it) {
    const p = (it.daily || []).map((d) => d.p10).filter((v) => v);
    return p.length ? Math.max(...p) : null;
  }
  function typicalOf(it) {
    const p = (it.daily || []).map((d) => d.p10).filter((v) => v).sort((a, b) => a - b);
    return p.length ? p[Math.floor(p.length / 2)] : it.current.p10;
  }
  // Just under the cheapest listing you leave up, but no higher than its usual daily P10: a reset
  // can stick, but the plan shouldn't count on it (type a sell price to plan for one).
  function autoSell(it, bp, undercut) {
    const ceiling = typicalOf(it);
    let s = bp.wall != null ? bp.wall - undercut : (typicalOf(it) || null);
    if (s != null && ceiling && s > ceiling) s = ceiling;
    return s;
  }
  function evaluate(it, f) {
    const bp = buyPlan(it.listings, f.buyMax ?? -1, f.budget);
    const sell = f.sell ?? autoSell(it, bp, f.undercut);
    const r = { ...bp, sell };
    if (!bp.units || !sell) return r;
    r.gross = bp.units * sell;
    r.cut = r.gross * CUT;
    r.net = r.gross - r.cut;
    r.profit = r.net - bp.cost;
    r.roi = r.profit / bp.cost;
    r.breakEven = Math.ceil(bp.cost / (bp.units * (1 - CUT)));
    r.breakEvenUnits = Math.ceil(bp.cost / (sell * (1 - CUT)));
    r.stacks = Math.ceil(bp.units / Math.max(1, f.stack));
    r.perStack = Math.min(f.stack, bp.units) * sell * (1 - CUT);
    r.behind = bp.left.filter((g) => g.unit_price < sell).reduce((a, g) => a + g.units, 0);
    const spd = it.tsm?.region?.sold_per_day;
    r.hours = spd ? (bp.units / spd) * 24 : null;
    return r;
  }
  // Profit if you buy up to each price level (selling at autoSell).
  function ladder(it, f) {
    return it.listings.map((g) => {
      const r = evaluate(it, { ...f, buyMax: g.unit_price, sell: null });
      return { price: g.unit_price, sell: r.sell, profit: r.profit, units: r.units, cost: r.cost };
    });
  }
  function bestCap(it, f) {
    let best = null;
    for (const row of ladder(it, f)) if (row.profit > 0 && (!best || row.profit > best.profit)) best = row;
    return best ? best.price : (it.listings[0] ? it.listings[0].unit_price : null);
  }

  // ---- tracking math: replay a flip's events
  function summarize(flip) {
    const plan = flip.plan || {};
    const s = { bought: 0, cost: 0, posted: 0, soldUnits: 0, gross: 0, net: 0, depositsLost: 0, returned: 0,
                posts: {}, open: [], lastT: flip.created, lastPost: null };
    for (const e of flip.events) {
      s.lastT = Math.max(s.lastT, e.t || 0);
      if (e.kind === "buy") { s.bought += e.qty; s.cost += e.qty * e.price; }
      else if (e.kind === "post") { s.posts[e.id] = { ...e, open: true }; s.posted += e.qty; s.lastPost = s.posts[e.id]; }
      else if (s.posts[e.post] && s.posts[e.post].open) {
        const p = s.posts[e.post];
        p.open = false; p.end = e.kind; p.endT = e.t;
        if (e.kind === "sold") { s.soldUnits += p.qty; s.gross += p.qty * p.price; s.net += p.qty * p.price * (1 - CUT); }
        else { s.returned += p.qty; s.depositsLost += p.deposit || 0; }
      }
    }
    s.open = Object.values(s.posts).filter((p) => p.open).sort((a, b) => b.t - a.t);
    s.onAH = s.open.reduce((a, p) => a + p.qty, 0);
    s.held = s.bought - s.posted + s.returned;
    s.remaining = s.held + s.onAH;
    s.avg = s.bought ? s.cost / s.bought : (plan.planned_units ? plan.planned_cost / plan.planned_units : null);
    s.price = s.open[0]?.price ?? s.lastPost?.price ?? plan.sell;
    s.realized = s.net - (s.avg || 0) * s.soldUnits - s.depositsLost;
    s.expected = s.realized + s.remaining * ((s.price || 0) * (1 - CUT) - (s.avg || 0));
    s.breakEven = s.remaining ? Math.ceil((s.cost + s.depositsLost - s.net) / (s.remaining * (1 - CUT))) : null;
    s.phase = !s.bought ? "buy" : s.onAH ? "up" : s.held > 0 ? "post" : "sold";
    s.since = s.phase === "up" ? s.open[0].t : s.lastT;
    s.nextQty = Math.min(plan.stack || s.held, s.held);
    return s;
  }
  // Listings in the latest snapshot priced under our open post, seen after we posted it.
  function undercutOf(flip, s) {
    const c = itemCache[`${flip.market}|${flip.item_id}`];
    if (!c || !s.open.length) return null;
    const p = s.open[0];
    if (!c.data.as_of || c.data.as_of < p.t) return null;
    const below = c.data.listings.filter((g) => g.unit_price < p.price);
    return below.length ? { price: below[0].unit_price, units: below.reduce((a, g) => a + g.units, 0), as_of: c.data.as_of, post: p.id } : null;
  }

  // ---- rendering helpers
  function kv(label, value, sub) {
    return `<div class="fkv"><span class="label">${label}</span><span class="value">${value}</span>${sub ? `<span class="muted small">${sub}</span>` : ""}</div>`;
  }
  function moneyInput(name, value, placeholder, title) {
    return `<input class="fmoney" name="${name}" value="${esc(value == null ? "" : plain(value))}" placeholder="${esc(placeholder || "")}" title="${esc(title || "")}" inputmode="decimal">`;
  }
  function chart(it, lines) {
    const pts = (it.daily || []).filter((d) => d.min_price || d.p10);
    if (pts.length < 2) return '<p class="muted small">Not enough history for a chart yet.</p>';
    const W = Math.max(300, Math.min(1100, ($("fview").clientWidth || 600) - 40)), H = 170, L = 56, R = 8, T = 14, B = 20;
    const vals = pts.flatMap((d) => [d.min_price, d.p10]).concat(lines.map((l) => l.v)).filter((v) => v);
    let lo = Math.min(...vals), hi = Math.max(...vals);
    const pad = (hi - lo) * 0.08 || hi * 0.05 || 1;
    lo = Math.max(0, lo - pad); hi += pad;
    const t0 = pts[0].time, t1 = pts[pts.length - 1].time;
    const x = (t) => L + ((t - t0) / (t1 - t0 || 1)) * (W - L - R);
    const y = (v) => T + (1 - (v - lo) / (hi - lo)) * (H - T - B);
    const path = (k) => pts.filter((d) => d[k]).map((d, i) => `${i ? "L" : "M"}${x(d.time).toFixed(1)},${y(d[k]).toFixed(1)}`).join("");
    let svg = `<svg viewBox="0 0 ${W} ${H}" width="${W}" height="${H}" class="fchart" role="img" aria-label="Daily lowest listing and P10 over ${pts.length} days">`;
    for (let i = 0; i <= 3; i++) {
      const v = lo + ((hi - lo) * i) / 3;
      svg += `<line x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}" class="grid"/><text x="${L - 6}" y="${y(v) + 4}" text-anchor="end">${esc(plain(v))}</text>`;
    }
    pts.forEach((d, i) => {
      if (i % Math.ceil(pts.length / 7) === 0) svg += `<text x="${x(d.time)}" y="${H - 4}" text-anchor="middle">${esc(new Date(d.time * 1000).toLocaleDateString(undefined, { month: "short", day: "numeric" }))}</text>`;
    });
    svg += `<path d="${path("p10")}" class="l-p10"/><path d="${path("min_price")}" class="l-min"/>`;
    lines.forEach((l, i) => {
      if (l.v) svg += `<line x1="${L}" x2="${W - R}" y1="${y(l.v)}" y2="${y(l.v)}" class="${l.cls}"/><text x="${i ? W - R : L + 4}" y="${y(l.v) - 4}" text-anchor="${i ? "end" : "start"}" class="${l.cls}-t">${esc(l.label)} ${esc(plain(l.v))}</text>`;
    });
    svg += "</svg>";
    return `${svg}<div class="legend-row"><span><span class="sw" style="background:var(--s1)"></span>Daily lowest</span><span><span class="sw" style="background:var(--s2)"></span>Daily P10</span></div>`;
  }
  function itemHead(it, extra) {
    const age = it.as_of ? now() - it.as_of : null;
    const t = it.tsm?.region || {};
    return `<header class="sect">
        <h2><a class="iname" href="${esc(it.wowhead)}" target="_blank" rel="noopener" data-wowhead="item=${it.item_id}">${esc(it.name || "Item " + it.item_id)}</a></h2>
        <span class="muted small">#${it.item_id} · ${esc(it.market)}</span>
        ${extra || ""}
        <span class="muted small grow-r ${age > 7200 ? "bad" : ""}">prices from ${it.as_of ? clock(it.as_of) + " (" + ago(it.as_of) + " ago)" : "never"}
          <button class="link small" data-act="refresh">refresh</button></span>
      </header>
      <div class="fkvs">
        ${kv("Lowest", money(it.current.min_price))}
        ${kv("P10 / median", `${money(it.current.p10)} <span class="muted">/</span> ${money(it.current.median)}`)}
        ${kv("Listed", n0(it.units), `${n0(it.current.auctions)} auctions`)}
        ${kv("TSM sold / day", t.sold_per_day != null ? n0(t.sold_per_day) : '<span class="muted">–</span>', t.sale_rate != null ? `${(t.sale_rate * 100).toFixed(0)}% of posts sell` : "no TSM sales data")}
        ${kv(`${(it.daily || []).length}-day P10`, `${money(typicalOf(it))}`, highOf(it) ? `typical; high ${plain(highOf(it))}` : "typical")}
      </div>`;
  }

  // ---- plan view
  function readForm() {
    const v = (n) => root.querySelector(`[name="${n}"]`);
    const m = (n) => { const x = parseMoney(v(n)?.value); return x == null || isNaN(x) ? null : x; };
    const budgetG = parseFloat(v("budget")?.value);
    return { buyMax: m("buyMax"), sell: m("sell"), budget: isFinite(budgetG) && budgetG > 0 ? Math.round(budgetG * 10000) : null,
             stack: Math.max(1, parseInt(v("stack")?.value, 10) || 1), deposit: m("deposit") || 0, undercut: Math.max(1, m("undercut") || 1),
             paper: !!v("paper")?.checked, toGame: !!v("toGame")?.checked };
  }
  function defaultForm(it) {
    const stacks = {};
    for (const g of it.listings) stacks[g.stack] = (stacks[g.stack] || 0) + g.auctions;
    const common = Object.entries(stacks).sort((a, b) => b[1] - a[1])[0];
    const f = { sell: null, budget: store.get("budget", null), stack: common ? Number(common[0]) : (it.meta?.stack_size || 20),
                deposit: 0, undercut: store.get("undercut", 1), paper: store.get("paper", true),
                toGame: store.get("toGame", false) };
    f.buyMax = bestCap(it, f);
    return f;
  }
  function renderPlan() {
    const it = item, f = form;
    const r = evaluate(it, f);
    const rows = ladder(it, f);
    const maxProfit = Math.max(1, ...rows.map((x) => Math.abs(x.profit || 0)));
    const warn = [];
    if (it.as_of && now() - it.as_of > 7200) warn.push(`These prices are ${ago(it.as_of)} old; check the AH before buying.`);
    if (!it.listings.length) warn.push("Nothing is listed right now.");
    if (f.budget && !r.units && it.listings.length) warn.push("Your budget doesn't cover a single auction at this price.");
    if (r.profit != null && r.profit <= 0) warn.push(`At ${plain(r.sell)} this loses money: you need at least ${plain(r.breakEven)} a unit after the 5% cut.`);
    const high = highOf(it);
    if (r.sell && high && r.sell > high) warn.push(`${plain(r.sell)} is above its highest daily P10 in ${it.daily.length} days (${plain(high)}).`);
    const spd = it.tsm?.region?.sold_per_day;
    if (spd == null) warn.push("TSM has no sales numbers for this item, so there's no telling how fast it sells.");
    else if (r.hours > 72) warn.push(`At TSM's ${n0(spd)} a day, selling ${n0(r.units)} takes about ${(r.hours / 24).toFixed(1)} days, and that's if every sale is yours.`);
    if (it.tsm?.region?.sale_rate != null && it.tsm.region.sale_rate < 0.15) warn.push(`Only ${(it.tsm.region.sale_rate * 100).toFixed(0)}% of TSM users' posts of this sell.`);
    if (r.behind) warn.push(`${n0(r.behind)} units you aren't buying are listed below ${plain(r.sell)}; they sell before yours.`);

    $("fview").innerHTML = `
      <section class="card report">
        ${itemHead(it)}
        ${chart(it, [{ v: f.buyMax, label: "buy ≤", cls: "l-buy" }, { v: r.sell, label: "sell", cls: "l-sell" }])}
      </section>
      <div class="fplan">
        <section class="card report fbook">
          <header class="sect"><h2>Listings</h2><span class="muted small">click a row to buy up to that price</span></header>
          <div class="tscroll"><table>
            <thead><tr><th class="num">Unit price</th><th class="num">Stack × n</th><th class="num">Units</th><th class="num">Cost</th>
              <th class="num" title="Just under the cheapest listing you'd leave up, but no higher than its typical daily P10">Sell at</th><th class="num">Profit</th></tr></thead>
            <tbody>${it.listings.slice(0, bookRows).map((g, i) => {
              const row = rows[i], on = f.buyMax != null && g.unit_price <= f.buyMax;
              return `<tr class="${on ? "on" : ""}" data-act="cap" data-price="${g.unit_price}" title="first posted ${g.first_seen ? ago(g.first_seen) + " ago" : "?"}">
                <td class="num">${money(g.unit_price)}</td><td class="num">${g.stack}${g.auctions > 1 ? ` × ${g.auctions}` : ""}</td>
                <td class="num">${n0(g.cum_units)}</td><td class="num">${money(g.cum_cost)}</td><td class="num">${money(row.sell)}</td>
                <td class="num">${row.units ? money(row.profit, true) : '<span class="muted">over budget</span>'}${row.units ? `<span class="cellbar${row.profit < 0 ? " neg" : ""}"><span style="width:${Math.min(100, (Math.abs(row.profit) / maxProfit) * 100).toFixed(1)}%"></span></span>` : ""}</td></tr>`;
            }).join("")}</tbody>
          </table></div>
          ${it.listings.length > bookRows ? `<button class="link small" data-act="morebook">Show ${it.listings.length - bookRows} more price levels</button>` : ""}
        </section>
        <section class="card fcalc">
          <h2>Plan</h2>
          <form id="fplanform" class="fgrid" onsubmit="return false">
            <label>Buy at or below (per unit) ${moneyInput("buyMax", f.buyMax)}</label>
            <label>Budget, gold <input name="budget" value="${f.budget ? f.budget / 10000 : ""}" placeholder="no limit" inputmode="decimal"></label>
            <label>Sell at (per unit) ${moneyInput("sell", f.sell, r.sell != null ? "auto: " + plain(r.sell) : "", "Blank = just under the cheapest listing you leave up")}</label>
            <label>Post stacks of <input name="stack" type="number" min="1" value="${f.stack}"></label>
            <label>Undercut by ${moneyInput("undercut", f.undercut)}</label>
            <label title="What posting one stack costs; you lose it when you cancel or it expires">Deposit per stack ${moneyInput("deposit", f.deposit || null, "0")}</label>
          </form>
          <div class="fkvs">
            ${kv("Buy", r.units ? `${n0(r.units)} for ${money(r.cost)}` : "–", r.units ? `${r.auctions} auctions, avg ${plain(r.avg)}` : "")}
            ${kv("Sell for", r.net != null ? money(r.net) : "–", r.net != null ? `after the 5% cut (${plain(r.cut)})` : "")}
            ${kv("Profit", r.profit != null ? money(r.profit, true) : "–", r.roi != null ? pct(r.roi) + " on cost" : "")}
            ${kv("Break-even", r.breakEven ? money(r.breakEven) : "–", r.breakEvenUnits ? `or sell ${n0(r.breakEvenUnits)} of ${n0(r.units)} to get your gold back` : "")}
            ${kv("Stacks to post", r.stacks ? `${r.stacks} × ${f.stack}` : "–", r.perStack ? `${plain(r.perStack)} net each` : "")}
            ${kv("Time to sell", r.hours != null ? (r.hours < 48 ? `${r.hours.toFixed(r.hours < 10 ? 1 : 0)} h` : `${(r.hours / 24).toFixed(1)} days`) : "–", spd != null ? `at TSM's ${n0(spd)} a day` : "")}
          </div>
          ${warn.length ? `<ul class="fwarn">${warn.map((w) => `<li>${esc(w)}</li>`).join("")}</ul>` : ""}
          <div class="row">
            <label class="check"><input type="checkbox" name="paper" ${f.paper ? "checked" : ""} form="fplanform"> Paper (not real gold)</label>
            <label class="check" title="Adds a buy task to the addon's queue: at the AH, each click buys one listing at or below your price"><input type="checkbox" name="toGame" ${f.toGame ? "checked" : ""} form="fplanform"> Send the buy to the game</label>
            <button class="primary grow-r" data-act="start" ${r.units ? "" : "disabled"}>Start this flip</button>
          </div>
        </section>
      </div>`;
  }

  // ---- track view
  function eventText(e, s) {
    if (e.kind === "buy") return `Bought ${n0(e.qty)} at ${money(e.price)} (${money(e.qty * e.price)})${e.note ? ` <span class="muted">${esc(e.note)}</span>` : ""}`;
    if (e.kind === "post") return `Posted ${n0(e.qty)} at ${money(e.price)}`;
    const p = s.posts[e.post];
    const what = p ? `${n0(p.qty)} at ${money(p.price)}` : "a stack";
    if (e.kind === "sold") return `Sold ${what}${p ? ` (${money(p.qty * p.price * (1 - CUT))} after the cut)` : ""}`;
    if (e.kind === "cancel") return `Cancelled ${what}${e.note ? ` (${esc(e.note)})` : ""}`;
    if (e.kind === "expired") return `${what} expired`;
    return esc(e.note || e.kind);
  }
  function nextStep(flip, s, under) {
    const plan = flip.plan || {};
    if (flip.status === "done") return `<div class="fstep done"><b>Finished.</b> ${s.remaining ? `${n0(s.remaining)} left over.` : ""}</div>`;
    if (s.phase === "buy") return `<div class="fstep"><b>Buy</b> up to ${n0(plan.planned_units)} at ${money(plan.buy_max)} or less (about ${money(plan.planned_cost)}), then log it below.</div>`;
    if (s.phase === "post") {
      const late = now() - s.since >= settings().postDelay;
      return `<div class="fstep ${late ? "alarm" : "go"}"><b>Post now:</b> one stack of
        <input class="fqty" name="postQty" type="number" min="1" max="${s.held}" value="${s.nextQty}"> at
        ${moneyInput("postPrice", s.price)}
        <button class="primary" data-act="posted">Posted</button>
        <span class="muted small">${n0(s.held)} in your bags · waiting ${ago(s.since)}</span></div>`;
    }
    if (s.phase === "up") {
      const p = s.open[0];
      return `<div class="fstep ${under ? "alarm" : "wait"}">
        ${under ? `<b>Undercut:</b> the ${clock(under.as_of)} snapshot has ${n0(under.units)} listed below you, from ${money(under.price)}.<br>` : ""}
        <b>Up:</b> ${n0(p.qty)} at ${money(p.price)} for ${ago(p.t)}. Wait for it to sell or get undercut.
        <span class="row fbtns">
          <button class="primary" data-act="sold" data-post="${esc(p.id)}">Sold</button>
          <button data-act="undercut" data-post="${esc(p.id)}">Undercut, repost</button>
          <button data-act="expired" data-post="${esc(p.id)}">Expired</button>
        </span>
        ${undercutFor === p.id ? `<div class="row fundercut">Their price ${moneyInput("theirPrice", under ? under.price : p.price - (plan.undercut || 1))}
          <button class="primary" data-act="repost" data-post="${esc(p.id)}">Cancel mine and repost under it</button>
          <button data-act="cancelonly" data-post="${esc(p.id)}">Just cancel</button></div>` : ""}
        ${s.held ? `<span class="muted small">${n0(s.held)} more in your bags, posted one stack at a time.</span>` : ""}</div>`;
    }
    return `<div class="fstep go"><b>All sold.</b> <button class="primary" data-act="finish">Finish this flip</button></div>`;
  }
  function orderBox(flip, s) {
    const plan = flip.plan || {}, o = plan.order, g = flip.game || { qty: 0, paid: 0 };
    if (flip.status === "done") return "";
    const left = Math.max(0, (plan.planned_units || 0) - s.bought);
    if (flip.paper) return `<h2>In-game buy</h2><p class="muted small">Paper flips stay out of the game.</p>`;
    const inputs = `<div class="row">
        <input class="fqty" name="oQty" type="number" min="1" placeholder="Units" value="${o ? o.qty : (left || plan.planned_units || "")}">
        at or below ${moneyInput("oMax", o ? o.max_unit : plan.buy_max, "per unit")}
        <button class="${o ? "" : "primary"}" data-act="sendorder">${o ? "Update order" : "Send to the game"}</button>
        ${o ? '<button class="link danger" data-act="cancelorder">Cancel order</button>' : ""}</div>`;
    const unlogged = g.qty - (o?.logged_qty || 0);
    return `<h2>In-game buy</h2>
      ${o ? `<div class="fstep ${unlogged > 0 ? "go" : "wait"}"><b>Order:</b> up to ${n0(o.qty)} at ${money(o.max_unit)} or less, sent ${ago(o.sent)} ago.
        ${g.qty ? `The game bought <b>${n0(g.qty)}</b> for ${money(g.paid)}${g.last ? ` (as of ${clock(g.last)})` : ""}.` : "Nothing bought in game yet (as of your last sync)."}
        ${unlogged > 0 ? `<button class="primary" data-act="logorder">Add ${n0(unlogged)} to the log</button>` : ""}</div>` : ""}
      ${inputs}
      <p class="muted small">It reaches the game with the app's next push: <code>/reload</code> so the app syncs, then <code>/reload</code>
      again to load it. At the AH the task queue opens with it; each click buys one listing, and only at or below your price
      (checked live).</p>`;
  }
  function renderTrack() {
    const flip = flips.find((f) => f.id === selected);
    if (!flip) { selected = null; return render(); }
    const s = summarize(flip), plan = flip.plan || {};
    const c = itemCache[`${flip.market}|${flip.item_id}`];
    const it = c?.data;
    const under = undercutOf(flip, s);
    const chip = `<span class="chip">${flip.paper ? "paper" : "real"}</span>${flip.status === "done" ? '<span class="chip">finished</span>' : ""}`;
    const head = it ? itemHead(it, chip) : `<header class="sect"><h2>${esc(flip.name)}</h2>${chip}<span class="muted small">loading prices…</span></header>`;
    const avgBuy = plan.planned_units ? Math.round(plan.planned_cost / plan.planned_units) : plan.buy_max;
    $("fview").innerHTML = `
      <section class="card report">
        ${head}
        ${nextStep(flip, s, under)}
        <div class="fkvs">
          ${kv("Bought", `${n0(s.bought)} for ${money(s.cost)}`, s.bought ? `avg ${plain(s.avg)}` : `planned ${n0(plan.planned_units)}`)}
          ${kv("On the AH", n0(s.onAH), s.open.length ? `at ${plain(s.open[0].price)}` : "")}
          ${kv("In bags", n0(s.held))}
          ${kv("Sold", n0(s.soldUnits), s.soldUnits ? `${plain(s.net)} after the cut` : "")}
          ${kv("Profit so far", money(s.realized, true), s.depositsLost ? `incl. ${plain(s.depositsLost)} lost deposits` : "on what's sold")}
          ${kv("If the rest sells", s.bought ? money(s.expected, true) : "–", s.price ? `at ${plain(s.price)}` : "")}
          ${kv("Break-even for the rest", s.breakEven != null && s.remaining ? money(Math.max(0, s.breakEven)) : "–", s.remaining ? `per unit, ${n0(s.remaining)} left` : "")}
        </div>
        ${it ? chart(it, [{ v: s.avg, label: "cost", cls: "l-buy" }, { v: s.price, label: "selling", cls: "l-sell" }]) : ""}
      </section>
      <div class="fplan">
        <section class="card">
          ${orderBox(flip, s)}
          <h2>Log a buy</h2>
          <div class="row">
            <input class="fqty" name="buyQty" type="number" min="1" placeholder="Units" value="${s.bought ? "" : (plan.planned_units || "")}">
            at ${moneyInput("buyPrice", s.bought ? null : avgBuy, "per unit")}
            <button data-act="buy" class="${s.bought ? "" : "primary"}">Add</button>
          </div>
          <p class="muted small">Log each buy, or one line with the total units and the average price.</p>
          <h2>Plan</h2>
          <form class="fgrid" onsubmit="return false">
            <label>Sell at ${moneyInput("pSell", plan.sell)}</label>
            <label>Post stacks of <input name="pStack" type="number" min="1" value="${plan.stack || 1}"></label>
            <label>Undercut by ${moneyInput("pUndercut", plan.undercut || 1)}</label>
            <label>Deposit per stack ${moneyInput("pDeposit", plan.deposit || null, "0")}</label>
          </form>
          <div class="row"><button data-act="saveplan">Save plan</button>
            <span class="grow-r"></span>
            ${flip.status === "done" ? '<button data-act="reopen">Reopen</button>' : '<button data-act="finish">Finish</button>'}
            <button class="link danger" data-act="delete">Delete</button></div>
        </section>
        <section class="card">
          <h2>Log</h2>
          ${flip.events.length ? `<table class="flog"><tbody>${flip.events.map((e, i) => `<tr><td class="muted small">${clock(e.t)}</td><td>${eventText(e, s)}</td>
            <td class="num">${i === flip.events.length - 1 ? '<button class="link small" data-act="undo">undo</button>' : ""}</td></tr>`).reverse().join("")}</tbody></table>`
            : '<p class="muted small">Nothing logged yet.</p>'}
          ${it ? `<h3>Cheapest listings now</h3><table class="flog"><tbody>${it.listings.slice(0, 8).map((g) => {
            const mine = s.open.some((p) => p.price === g.unit_price);
            return `<tr class="${mine ? "on" : ""}"><td class="num">${money(g.unit_price)}</td><td class="num">${g.stack}${g.auctions > 1 ? " × " + g.auctions : ""}</td><td class="muted small">${mine ? "your price" : ""}</td></tr>`;
          }).join("")}</tbody></table>` : ""}
        </section>
      </div>`;
  }

  function renderList() {
    const shown = flips.filter((f) => showDone || f.status !== "done");
    $("fshowdone").textContent = showDone ? "Hide finished" : "Show finished";
    if (!shown.length) {
      $("flist").innerHTML = `<p class="muted small">${flips.length ? "No active flips." : "No flips yet. Load an item and start one."}</p>`;
      return;
    }
    $("flist").innerHTML = shown.map((f) => {
      const s = summarize(f);
      const under = undercutOf(f, s);
      const st = f.status === "done" ? "finished" : under ? "undercut" : { buy: "to buy", post: "post now", up: `stack up ${ago(s.since)}`, sold: "all sold" }[s.phase];
      const hot = f.status !== "done" && (under || s.phase === "post");
      const sold = s.bought ? s.soldUnits / s.bought : 0, up = s.bought ? s.onAH / s.bought : 0;
      return `<button class="fitem ${f.id === selected ? "on" : ""} ${hot ? "hot" : ""}" data-act="select" data-id="${f.id}">
        <span class="row between"><b>${esc(f.name || "Item " + f.item_id)}</b><span class="small ${hot ? "bad" : "muted"}">${esc(st)}</span></span>
        <span class="fprog"><span class="s" style="width:${(sold * 100).toFixed(1)}%"></span><span class="u" style="width:${(up * 100).toFixed(1)}%"></span></span>
        <span class="row between small muted"><span>${n0(s.soldUnits)}/${n0(s.bought)} sold${f.paper ? " · paper" : ""}</span><span>${money(s.realized, true)}</span></span>
      </button>`;
    }).join("");
  }

  function render() {
    renderList();
    if (selected) return renderTrack();
    if (item) return renderPlan();
  }

  // ---- reminders
  function settings() {
    return { postDelay: Math.max(10, Number($("fpostdelay").value) || 60), checkEvery: Math.max(1, Number($("fcheckevery").value) || 10) * 60,
             sound: $("fsound").checked };
  }
  let audio = null;
  function beep() {
    if (!settings().sound) return;
    try {
      audio = audio || new (window.AudioContext || window.webkitAudioContext)();
      [0, 0.18].forEach((d) => {
        const o = audio.createOscillator(), g = audio.createGain();
        o.frequency.value = 880; o.connect(g); g.connect(audio.destination);
        g.gain.setValueAtTime(0.0001, audio.currentTime + d);
        g.gain.exponentialRampToValueAtTime(0.25, audio.currentTime + d + 0.02);
        g.gain.exponentialRampToValueAtTime(0.0001, audio.currentTime + d + 0.15);
        o.start(audio.currentTime + d); o.stop(audio.currentTime + d + 0.16);
      });
    } catch (e) { /* no audio */ }
  }
  function alertUser(flip, title, body) {
    lastAlert[flip.id] = now();
    beep();
    if (window.Notification && Notification.permission === "granted") {
      try {
        const n = new Notification(title, { body, tag: `flip-${flip.id}`, renotify: true });
        n.onclick = () => { window.focus(); selected = flip.id; render(); n.close(); };
      } catch (e) { /* some browsers only notify from a service worker */ }
    }
  }
  function tick() {
    const cfg = settings();
    let hot = 0;
    for (const f of flips) {
      if (f.status === "done") continue;
      const s = summarize(f), name = f.name || `Item ${f.item_id}`;
      const under = undercutOf(f, s);
      const since = Math.max(s.since, lastAlert[f.id] || 0);
      if (under && alertedUndercut[under.post] !== under.as_of) {
        alertedUndercut[under.post] = under.as_of;
        alertUser(f, `Undercut: ${name}`, `${n0(under.units)} listed below your ${plain(s.open[0].price)}, from ${plain(under.price)}`);
      } else if (s.phase === "post" && now() - since >= cfg.postDelay) {
        alertUser(f, `Post your next stack: ${name}`, `${s.nextQty} at ${plain(s.price)} · ${n0(s.held)} in bags`);
      } else if (s.phase === "up" && now() - since >= cfg.checkEvery) {
        alertUser(f, `Check your stack: ${name}`, `${n0(s.open[0].qty)} at ${plain(s.open[0].price)}, up ${ago(s.open[0].t)}. Sold or undercut?`);
      }
      if (under || (s.phase === "post" && now() - s.since >= cfg.postDelay)) hot++;
    }
    document.title = (hot ? `(${hot}) ` : "") + "Flip · Goldmine";
  }
  // Keep prices fresh for flips with a stack up (undercut checks) and for the item on screen.
  async function refreshPrices(force) {
    const want = new Map();
    for (const f of flips) if (f.status !== "done" && (summarize(f).onAH || f.id === selected)) want.set(`${f.market}|${f.item_id}`, f);
    for (const [k, f] of want) {
      if (!force && itemCache[k] && now() - itemCache[k].at < 300) continue;
      try { await fetchItem(f.market, String(f.item_id)); } catch (e) { /* try again next round */ }
    }
    if (item && !selected && (force || now() - (itemCache[`${item.market}|${item.item_id}`]?.at || 0) >= 300)) {
      try { item = await fetchItem(item.market, String(item.item_id)); } catch (e) { /* keep the old one */ }
    }
    if (!document.activeElement || !root.contains(document.activeElement) || document.activeElement.tagName === "BUTTON") render();
  }

  // ---- actions
  async function mutate(flip, change) {
    const copy = JSON.parse(JSON.stringify(flip));
    change(copy);
    try {
      await saveFlip(copy);
      showError(null);
    } catch (e) { showError(e); }
    render();
  }
  const val = (n) => root.querySelector(`[name="${n}"]`)?.value;
  // Add what the game reported buying for the flip's order (and not logged yet) as a buy event.
  function logGameBuys(f) {
    const g = f.game, o = f.plan.order;
    if (!g || !o) return;
    const qty = g.qty - (o.logged_qty || 0), paid = g.paid - (o.logged_paid || 0);
    if (qty <= 0) return;
    f.events.push({ kind: "buy", t: g.last || now(), qty, price: Math.round(paid / qty), note: "bought in game" });
    o.logged_qty = g.qty; o.logged_paid = g.paid;
  }
  // A new task id per send, so what earlier orders bought doesn't count against this one.
  function newOrder(flip, qty, maxUnit) {
    const n = (flip.plan.order_n || 0) + 1;
    flip.plan.order_n = n;
    return { task: `f${flip.id}o${n}`, qty, max_unit: maxUnit, sent: now(), logged_qty: 0, logged_paid: 0 };
  }
  const newId = () => Math.random().toString(36).slice(2, 10);

  async function loadItem(market, query) {
    showError(null);
    try {
      item = await fetchItem(market, query);
      selected = null;
      form = defaultForm(item);
      store.set("market", market);
      history.replaceState(null, "", `/flip?${new URLSearchParams({ market, item: item.item_id })}`);
      render();
    } catch (e) { showError(e); }
  }

  root.addEventListener("click", async (ev) => {
    const t = ev.target.closest("[data-act]");
    if (!t || !root.contains(t)) return;
    const act = t.dataset.act;
    const flip = flips.find((f) => f.id === selected);
    const s = flip && summarize(flip);
    if (act === "cap") { form = { ...readForm(), buyMax: Number(t.dataset.price) }; renderPlan(); return; }
    if (act === "refresh") { refreshPrices(true); return; }
    if (act === "morebook") { bookRows = 1000; renderPlan(); return; }
    if (act === "select") {
      selected = Number(t.dataset.id); undercutFor = null;
      const f = flips.find((x) => x.id === selected);
      render();
      if (f && !itemCache[`${f.market}|${f.item_id}`]) refreshPrices(false);
      return;
    }
    if (act === "start") {
      const f = readForm(), r = evaluate(item, f);
      store.set("budget", f.budget); store.set("undercut", f.undercut); store.set("paper", f.paper); store.set("toGame", f.toGame);
      try {
        const saved = await saveFlip({ market: item.market, item_id: item.item_id, name: item.name, status: "active", paper: f.paper,
          plan: { buy_max: f.buyMax, sell: r.sell, stack: f.stack, deposit: f.deposit, undercut: f.undercut, budget: f.budget,
                  planned_units: r.units, planned_cost: r.cost, profit: Math.round(r.profit || 0) }, events: [] });
        selected = saved.id;
        if (f.toGame && !f.paper) {
          const order = newOrder(saved, r.units, f.buyMax);
          await saveFlip({ ...saved, plan: { ...saved.plan, order } });
        }
        render();
      } catch (e) { showError(e); }
      return;
    }
    if (!flip) return;
    const ok = (x) => x != null && !isNaN(x) && x > 0;
    if (act === "buy") {
      const qty = parseInt(val("buyQty"), 10), price = parseMoney(val("buyPrice"));
      if (!(qty > 0) || !ok(price)) return showError(new Error("Enter the units and the price per unit you paid."));
      return mutate(flip, (f) => f.events.push({ kind: "buy", t: now(), qty, price }));
    }
    if (act === "posted") {
      const qty = parseInt(val("postQty"), 10), price = parseMoney(val("postPrice"));
      if (!(qty > 0) || qty > s.held || !ok(price)) return showError(new Error(`Post between 1 and ${s.held} units, at a price.`));
      lastAlert[flip.id] = now();
      return mutate(flip, (f) => f.events.push({ kind: "post", id: newId(), t: now(), qty, price, deposit: flip.plan.deposit || 0 }));
    }
    if (act === "sold" || act === "expired") {
      lastAlert[flip.id] = 0;  // the next post reminder counts from now
      return mutate(flip, (f) => f.events.push({ kind: act, post: t.dataset.post, t: now() }));
    }
    if (act === "undercut") { undercutFor = undercutFor === t.dataset.post ? null : t.dataset.post; renderTrack(); return; }
    if (act === "repost" || act === "cancelonly") {
      const p = s.posts[t.dataset.post], their = parseMoney(val("theirPrice"));
      if (act === "repost" && !ok(their)) return showError(new Error("Enter the price that undercut you."));
      const price = their - (flip.plan.undercut || 1);
      if (act === "repost" && s.breakEven && price < s.breakEven && !confirm(`${plain(price)} is below your break-even of ${plain(s.breakEven)}. Repost anyway?`)) return;
      undercutFor = null;
      lastAlert[flip.id] = now();
      return mutate(flip, (f) => {
        f.events.push({ kind: "cancel", post: p.id, t: now(), note: act === "repost" ? `undercut at ${plain(their)}` : null });
        if (act === "repost") f.events.push({ kind: "post", id: newId(), t: now(), qty: p.qty, price, deposit: flip.plan.deposit || 0 });
      });
    }
    if (act === "undo") return mutate(flip, (f) => { f.events.pop(); });
    if (act === "sendorder") {
      const qty = parseInt(val("oQty"), 10), max = parseMoney(val("oMax"));
      if (!(qty > 0) || !ok(max)) return showError(new Error("Enter how many to buy and the most to pay per unit."));
      return mutate(flip, (f) => {
        logGameBuys(f);  // what the old order bought, before its numbers stop showing
        f.plan.order = newOrder(f, qty, max);
      });
    }
    if (act === "cancelorder") return mutate(flip, (f) => { logGameBuys(f); delete f.plan.order; });
    if (act === "logorder") return mutate(flip, logGameBuys);
    if (act === "saveplan") {
      const sell = parseMoney(val("pSell")), dep = parseMoney(val("pDeposit")), uc = parseMoney(val("pUndercut"));
      return mutate(flip, (f) => {
        if (ok(sell)) f.plan.sell = sell;
        f.plan.stack = Math.max(1, parseInt(val("pStack"), 10) || 1);
        f.plan.deposit = dep > 0 ? dep : 0;
        f.plan.undercut = uc > 0 ? uc : 1;
      });
    }
    if (act === "finish") return mutate(flip, (f) => { f.status = "done"; });
    if (act === "reopen") return mutate(flip, (f) => { f.status = "active"; });
    if (act === "delete") {
      if (!confirm(`Delete the ${flip.name} flip and its log?`)) return;
      try { await postJSON(`/web/flips/${flip.id}/delete`); } catch (e) { return showError(e); }
      flips = flips.filter((f) => f.id !== flip.id);
      selected = null;
      render();
    }
  });
  // Planner inputs recalculate as you type (on change for text so typing "3s 7" doesn't jump around).
  root.addEventListener("change", (ev) => {
    if (!selected && item && ev.target.closest("#fplanform, .fcalc")) { form = readForm(); renderPlan(); }
  });
  root.addEventListener("keydown", (ev) => {
    if (ev.key === "Enter" && ev.target.matches(".fcalc input")) { ev.preventDefault(); form = readForm(); renderPlan(); }
  });
  root.addEventListener("focusout", (ev) => {  // show what a typed price was read as
    if (ev.target.matches("input.fmoney")) {
      const c = parseMoney(ev.target.value);
      if (c != null && !isNaN(c)) ev.target.value = plain(c);
    }
  });

  $("fload").addEventListener("submit", (ev) => {
    ev.preventDefault();
    loadItem($("fmarket").value, $("fitem").value);
  });
  // A pasted link loads right away.
  $("fitem").addEventListener("paste", () => setTimeout(() => {
    if (/\|Hitem:\d+/.test($("fitem").value)) loadItem($("fmarket").value, $("fitem").value);
  }, 0));
  $("fshowdone").addEventListener("click", () => { showDone = !showDone; renderList(); });
  $("fnotify").addEventListener("click", async () => {
    if (!window.Notification) return alert("This browser can't show notifications; you'll still get the beep and the tab title.");
    await Notification.requestPermission();
    syncNotifyButton();
    beep();
  });
  function syncNotifyButton() {
    const b = $("fnotify");
    if (!window.Notification) { b.textContent = "Notifications unavailable"; b.disabled = true; return; }
    b.textContent = Notification.permission === "granted" ? "Notifications on" : Notification.permission === "denied" ? "Notifications blocked in the browser" : "Turn on notifications";
    b.disabled = Notification.permission !== "default";
  }
  for (const id of ["fpostdelay", "fcheckevery", "fsound"]) {
    const el = $(id), saved = store.get(id, null);
    if (saved != null) { if (el.type === "checkbox") el.checked = saved; else el.value = saved; }
    el.addEventListener("change", () => store.set(id, el.type === "checkbox" ? el.checked : el.value));
  }

  // ---- start
  const mine = new Set(JSON.parse(root.dataset.mine || "[]"));
  $("fmarket").innerHTML = markets.map((m) => `<option value="${esc(m.name)}">${esc(m.name)}${mine.has(m.name) ? " ★" : ""} (${esc(m.game)})</option>`).join("");
  const pick = root.dataset.market || store.get("market", null);
  if (pick && markets.some((m) => m.name === pick)) $("fmarket").value = pick;
  syncNotifyButton();
  loadFlips().then(() => {
    const active = flips.filter((f) => f.status !== "done");
    if (!root.dataset.item && active.length) { selected = active[0].id; render(); }
    refreshPrices(false);
  }).catch(showError);
  if (root.dataset.item) { $("fitem").value = root.dataset.item; loadItem($("fmarket").value, root.dataset.item); }
  let resizing = null;  // charts are drawn at the page's width
  window.addEventListener("resize", () => { clearTimeout(resizing); resizing = setTimeout(() => { if (!root.contains(document.activeElement)) render(); }, 250); });
  setInterval(tick, 5000);
  setInterval(() => refreshPrices(false), 60000);
  setInterval(() => { if (selected && !root.contains(document.activeElement)) renderTrack(); else renderList(); }, 15000);
})();
