-- Goldmine data browser: one window (/goldmine) that shows everything the addon has stored in
-- GoldmineDB, a tab per kind of data, plus the market data `goldmine.py push` delivered.
-- Read-only. Rows are formatted only when they're drawn (or searched), so a ledger with tens of
-- thousands of entries still opens instantly. Hovering a row shows every column in full.

local _, ns = ...

local ROWS, ROW_H, MAX_COLS, GAP = 20, 16, 8, 6
local WIDTH, HEIGHT = 840, 480
local INNER = WIDTH - 52 -- table width; the rest is margins and the scroll bar

local B = { tab = "overview", offset = 0, query = "", shown = {}, cache = {} }
ns.Browser = B

local function Safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c = pcall(fn, ...)
    if ok then return a, b, c end
end

local function Money(c, signed)
    return type(c) == "number" and ns.FormatMoney(c, signed) or ""
end

local function When(t)
    return t and date("%m-%d %H:%M", t) or ""
end

local function Ago(t)
    if not t then return "never" end
    local s = math.max(time() - t, 0)
    if s < 3600 then return math.floor(s / 60) .. "m ago" end
    if s < 2 * 86400 then return math.floor(s / 3600) .. "h ago" end
    return math.floor(s / 86400) .. "d ago"
end

local function ItemName(id)
    if not id or id == 0 then return "" end
    local info = ns.db.itemInfo and ns.db.itemInfo[id]
    if info and info.n then return info.n end
    return (C_Item and Safe(C_Item.GetItemNameByID, id)) or ("item " .. id)
end

-- A flat { id, count, id, count, ... } list as "Name x2, Other x5".
local function ItemList(flat)
    local out = {}
    for i = 1, #(flat or {}), 2 do
        out[#out + 1] = ItemName(flat[i]) .. " x" .. tostring(flat[i + 1])
    end
    return table.concat(out, ", ")
end

local function Count(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
end

local function Reversed(list)
    local out = {}
    for i = #(list or {}), 1, -1 do out[#out + 1] = list[i] end
    return out
end

local function Num(n)
    if type(n) ~= "number" then return n and tostring(n) or "" end
    if n == math.floor(n) then return tostring(n) end
    return ("%.1f"):format(n)
end

-- Every recipe name any character has catalogued, for craft results.
local function RecipeNames()
    local names = {}
    for _, ch in pairs(ns.db.chars or {}) do
        for _, prof in pairs(ch.professions or {}) do
            for id, r in pairs(prof.recipes or {}) do names[id] = r.n end
        end
    end
    return names
end

---------------------------------------------------------------------------
-- Views: each returns { cols = { { header, width, justify? } }, items, cells(item) -> strings,
-- item(item) -> itemID for the tooltip (optional), note (optional) }. The last column fills.
---------------------------------------------------------------------------

local VIEWS = {}
local function Identity(row) return row end

function VIEWS.overview()
    local db = ns.db
    local rows, total = {}, 0
    local function add(a, b, c, tab) rows[#rows + 1] = { a or "", b or "", c or "", tab = tab } end
    local keys = {}
    for k in pairs(db.chars or {}) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return (db.chars[a].money or 0) > (db.chars[b].money or 0) end)
    for _, k in ipairs(keys) do
        local ch = db.chars[k]
        total = total + (ch.money or 0)
        local profs = {}
        for name, p in pairs(ch.profInfo or {}) do profs[#profs + 1] = name .. " " .. (p.rank or "?") end
        table.sort(profs)
        add(k, Money(ch.money or 0), ((ch.class or "?"):lower() .. ", seen " .. Ago(ch.lastSeen)
            .. (#profs > 0 and (" - " .. table.concat(profs, ", ")) or "")), "ledger")
    end
    local wb = db.warbandMoney
    if wb then
        total = total + (wb.m or 0)
        add("Warband bank", Money(wb.m), "as of " .. Ago(wb.t) .. " (" .. (wb.by or "?") .. ")", "inventory")
    end
    table.insert(rows, 1, { "|cffffd100All gold|r", Money(total), #keys .. " characters" })

    local s = ns.session
    if s then
        local elapsed = math.max(GetTime() - s.start, 1)
        add("")
        add("|cffffd100This session|r", Money(s.net, true), ("%s/hr over %d min, %d changes, in %s, out %s"):format(
            Money(math.floor(s.net / elapsed * 3600), true), math.floor(elapsed / 60), s.count,
            Money(s.gained), Money(-s.spent)), "ledger")
    end

    add("")
    add("|cffffd100Stored|r", "", "click a row to open its tab")
    local log = db.log or {}
    add("Ledger entries", tostring(#log), log[1] and ("since " .. date("%Y-%m-%d", log[1].t)) or "", "ledger")
    local scans = db.scans or {}
    add("AH scans", tostring(#scans), scans[1] and ("newest " .. Ago(scans[#scans].t)) or "", "scans")
    local owned, invChars = 0, 0
    for _, ch in pairs(db.chars or {}) do
        owned = owned + #((ch.auctions and ch.auctions.list) or {})
        if ch.inventory then invChars = invChars + 1 end
    end
    add("Your auctions", tostring(owned), "as of the last time each character opened the AH", "auctions")
    add("Inventory", invChars .. " chars", db.warband and ("warband bank seen " .. Ago(db.warband.t)) or "", "inventory")
    local recipes = 0
    for _, ch in pairs(db.chars or {}) do
        for _, p in pairs(ch.professions or {}) do recipes = recipes + Count(p.recipes) end
    end
    add("Recipes", tostring(recipes), "", "recipes")
    local crafts = db.crafts or {}
    add("Craft results", tostring(#crafts), crafts[1] and ("newest " .. Ago(crafts[#crafts].t)) or "", "crafts")
    add("AH mail", tostring(#(db.mail or {})), "", "mail")
    add("Crafting orders", tostring(Count(db.craftOrders)), "", "orders")
    add("Items catalogued", tostring(db.itemInfoCount or Count(db.itemInfo)), "names, stack sizes, vendor prices")
    local loaded = db.tasksLoaded
    add("Task results", tostring(#(db.taskResults or {})),
        loaded and ("plan " .. tostring(loaded.plan) .. " loaded " .. Ago(loaded.t)) or "", "tasks")
    local info = ns.MarketInfo and { ns.MarketInfo() }
    if info then add("Market data", "", info[3] .. ", pushed " .. info[4], "market") end
    return { cols = { { "", 170 }, { "", 130, "RIGHT" }, { "", 0 } }, items = rows, cells = Identity }
end

local META_ORDER = { "item", "qty", "quest", "dest", "npc", "from", "to", "buyer", "partner", "subject" }
local function Details(e)
    local parts, m = {}, e.m or {}
    for _, k in ipairs(META_ORDER) do
        local v = m[k]
        if v ~= nil and v ~= "" then
            if k == "qty" then parts[#parts + 1] = "x" .. tostring(v)
            elseif k == "item" or k == "quest" or k == "dest" then parts[#parts + 1] = tostring(v)
            else parts[#parts + 1] = k .. " " .. tostring(v) end
        end
    end
    if not m.item and m.item_id then table.insert(parts, 1, ItemName(m.item_id)) end
    local where = e.zone or ""
    if e.sub and e.sub ~= "" and e.sub ~= where then where = where .. ", " .. e.sub end
    if where ~= "" then parts[#parts + 1] = "@ " .. where end
    return table.concat(parts, "  ")
end

function VIEWS.ledger()
    return {
        cols = { { "When", 78 }, { "Character", 130 }, { "Amount", 100, "RIGHT" }, { "Balance", 110, "RIGHT" },
                 { "Source", 100 }, { "Details", 0 } },
        items = Reversed(ns.db.log),
        cells = function(e) return { When(e.t), e.c, Money(e.d, true), Money(e.b), e.src, Details(e) } end,
        item = function(e) return e.m and e.m.item_id end,
    }
end

function VIEWS.scans()
    return {
        cols = { { "When", 78 }, { "Character", 130 }, { "Kind", 70 }, { "Item", 220 }, { "Lowest", 100, "RIGHT" },
                 { "Quantity", 70, "RIGHT" }, { "Levels", 0, "RIGHT" } },
        items = Reversed(ns.db.scans),
        cells = function(s)
            local rows, low, qty, item, levels = s.rows or {}, nil, 0, nil, 0
            if s.kind == "browse" then
                for i = 1, #rows, 4 do
                    if not low or rows[i + 2] < low then low = rows[i + 2] end
                    qty, levels = qty + (rows[i + 3] or 0), levels + 1
                end
                item = "browse: " .. levels .. " items"
            else
                low = rows[1]
                for i = 2, #rows, 2 do qty, levels = qty + (rows[i] or 0), levels + 1 end
                item = ItemName(s.item)
            end
            return { When(s.t), s.c, s.kind, item, Money(low), tostring(qty), tostring(levels) }
        end,
        item = function(s) return s.kind ~= "browse" and s.item or nil end,
    }
end

local AUCTION_STATUS = { [0] = "active", [1] = "sold" }
function VIEWS.auctions()
    local items = {}
    for key, ch in pairs(ns.db.chars or {}) do
        local a = ch.auctions
        for _, x in ipairs((a and a.list) or {}) do items[#items + 1] = { c = key, t = a.t, a = x } end
    end
    table.sort(items, function(x, y)
        if x.c ~= y.c then return x.c < y.c end
        return ItemName(x.a.item) < ItemName(y.a.item)
    end)
    return {
        cols = { { "Character", 130 }, { "Item", 220 }, { "Qty", 50, "RIGHT" }, { "Buyout", 120, "RIGHT" },
                 { "Bid", 90, "RIGHT" }, { "Left", 50, "RIGHT" }, { "Status", 60 }, { "As of", 0 } },
        items = items,
        cells = function(r)
            local a = r.a
            local buyout = Money(a.b)
            if a.b and a.cm == 1 then buyout = buyout .. " ea" end
            local left = a.tl and (math.floor(a.tl / 3600) .. "h") or ""
            return { r.c, ItemName(a.item), tostring(a.q or 1), buyout, Money(a.bid), left,
                     AUCTION_STATUS[a.st] or tostring(a.st or ""), Ago(r.t) }
        end,
        item = function(r) return r.a.item end,
    }
end

function VIEWS.inventory()
    local items, total = {}, 0
    local function add(who, where, counts, t)
        for id, n in pairs(counts or {}) do
            local p = ns.Price and ns.Price(id)
            local value = p and p[1] and p[1] * n
            total = total + (value or 0)
            items[#items + 1] = { c = who, w = where, id = id, n = n, v = value, t = t }
        end
    end
    for key, ch in pairs(ns.db.chars or {}) do
        local inv = ch.inventory or {}
        add(key, "bags", inv.bags, inv.bagsAt)
        add(key, "bank", inv.bank, inv.bankAt)
    end
    local wb = ns.db.warband
    if wb then add("Warband", "warband bank", wb.items, wb.t) end
    table.sort(items, function(x, y)
        if (x.v or 0) ~= (y.v or 0) then return (x.v or 0) > (y.v or 0) end
        return ItemName(x.id) < ItemName(y.id)
    end)
    return {
        cols = { { "Character", 130 }, { "Where", 90 }, { "Item", 240 }, { "Count", 60, "RIGHT" },
                 { "Market value", 130, "RIGHT" }, { "As of", 0 } },
        items = items,
        cells = function(r) return { r.c, r.w, ItemName(r.id), tostring(r.n), Money(r.v), Ago(r.t) } end,
        item = function(r) return r.id end,
        note = "worth " .. Money(total) .. " at market",
    }
end

function VIEWS.recipes()
    local items = {}
    for key, ch in pairs(ns.db.chars or {}) do
        local seen = {}
        for prof, p in pairs(ch.professions or {}) do
            seen[prof] = true
            local info = ch.profInfo and ch.profInfo[prof]
            local label = prof .. (info and (" " .. (info.rank or "?") .. "/" .. (info.max or "?")) or "")
            for id, r in pairs(p.recipes or {}) do
                items[#items + 1] = { c = key, p = label, id = id, r = r, t = p.t }
            end
        end
        for prof, info in pairs(ch.profInfo or {}) do
            if not seen[prof] then
                items[#items + 1] = { c = key, p = prof .. " " .. (info.rank or "?") .. "/" .. (info.max or "?"),
                                      missing = true }
            end
        end
    end
    table.sort(items, function(x, y)
        if x.c ~= y.c then return x.c < y.c end
        if x.p ~= y.p then return x.p < y.p end
        return ((x.r and x.r.n) or "") < ((y.r and y.r.n) or "")
    end)
    return {
        cols = { { "Character", 130 }, { "Profession", 120 }, { "Recipe", 190 }, { "Makes", 60, "RIGHT" },
                 { "Skill", 70, "RIGHT" }, { "Reagents", 0 } },
        items = items,
        cells = function(x)
            if x.missing then return { x.c, x.p, "|cff999999open the profession window to catalogue|r", "", "", "" } end
            local r, op = x.r, x.r.op
            local skill = op and op.sk and ((op.sk + (op.bsk or 0)) .. "/" .. (op.df or "?")) or ""
            return { x.c, x.p, r.n or ("recipe " .. x.id), "x" .. Num(r.q), skill, ItemList(r.r) }
        end,
        item = function(x) return x.r and x.r.o end,
    }
end

function VIEWS.crafts()
    local names = RecipeNames()
    return {
        cols = { { "When", 78 }, { "Character", 130 }, { "Recipe", 180 }, { "Made", 170 }, { "Quality", 50, "RIGHT" },
                 { "Procs", 110 }, { "Reagents", 0 } },
        items = Reversed(ns.db.crafts),
        cells = function(c)
            local procs = {}
            if (c.mc or 0) > 0 then procs[#procs + 1] = "multi +" .. c.mc end
            if c.rs and #c.rs > 0 then procs[#procs + 1] = "returned" end
            if (c.cs or 0) > 0 then procs[#procs + 1] = "conc " .. c.cs end
            if c.ing then procs[#procs + 1] = "ingenuity" end
            if c.ord then procs[#procs + 1] = "order" end
            return { When(c.t), c.c, names[c.r] or (c.r and ("recipe " .. c.r)) or "",
                     ItemName(c.item) .. " x" .. tostring(c.q or 1), c.ql and tostring(c.ql) or "",
                     table.concat(procs, ", "), ItemList(c.rg) }
        end,
        item = function(c) return c.item end,
    }
end

function VIEWS.mail()
    local items = {}
    for _, m in ipairs(ns.db.mail or {}) do items[#items + 1] = m end
    table.sort(items, function(a, b) return (a.arr or 0) > (b.arr or 0) end)
    return {
        cols = { { "Arrived", 78 }, { "Character", 130 }, { "Kind", 70 }, { "Item", 200 }, { "Who", 110 },
                 { "Money", 100, "RIGHT" }, { "Deposit / cut", 0 } },
        items = items,
        cells = function(m)
            local amount = (m.money and m.money > 0) and m.money or m.bid
            local fees = {}
            if m.dep and m.dep > 0 then fees[#fees + 1] = "dep " .. Money(m.dep) end
            if m.cut and m.cut > 0 then fees[#fees + 1] = "cut " .. Money(m.cut) end
            return { When(m.arr), m.c, m.kind or m.inv or "", (m.item or "") .. (m.n and (" x" .. m.n) or ""),
                     m.who or m.from or "", Money(amount), table.concat(fees, ", ") }
        end,
        item = function(m) return m.iid end,
    }
end

local ORDER_TYPES = { [0] = "public", [1] = "guild", [2] = "personal", [3] = "patron" }
function VIEWS.orders()
    local items = {}
    for id, o in pairs(ns.db.craftOrders or {}) do items[#items + 1] = { id = id, o = o } end
    table.sort(items, function(a, b) return (a.o.seen or 0) > (b.o.seen or 0) end)
    return {
        cols = { { "Seen", 78 }, { "Character", 130 }, { "Type", 60 }, { "Item", 190 }, { "Tip", 100, "RIGHT" },
                 { "Customer", 110 }, { "Rewards", 0 } },
        items = items,
        cells = function(x)
            local o = x.o
            return { When(o.seen), o.c, ORDER_TYPES[o.type] or tostring(o.type or ""), ItemName(o.item),
                     Money(o.tip), o.who or (o.npc and "NPC") or "", ItemList(o.rw) }
        end,
        item = function(x) return x.o.item end,
    }
end

function VIEWS.tasks()
    return {
        cols = { { "When", 78 }, { "Character", 130 }, { "Plan", 110 }, { "Task", 60 }, { "Status", 80 },
                 { "Qty", 40, "RIGHT" }, { "Paid", 100, "RIGHT" }, { "Reason / price seen", 0 } },
        items = Reversed(ns.db.taskResults),
        cells = function(r)
            local why = r.reason or (r.seen and ("seen " .. Money(r.seen))) or ""
            return { When(r.t), r.c or "", tostring(r.plan or ""), tostring(r.task or ""), r.status or "",
                     r.qty and tostring(r.qty) or "", Money(r.paid), why }
        end,
    }
end

function VIEWS.market()
    local items = {}
    local realm, commodities, describe, age = nil, nil, "no market data", "never"
    if ns.MarketInfo then realm, commodities, describe, age = ns.MarketInfo() end
    for _, c in ipairs((realm and realm.crafts) or {}) do
        local _, name, output, cost, revenue, sold, crafters = unpack(c)
        items[#items + 1] = { "craft", name or ItemName(output), Money(cost), Money(revenue),
                              Money(revenue - cost, true), Num(sold), crafters or "", id = output }
    end
    for _, set in ipairs({ realm or {}, commodities or {} }) do
        for _, d in ipairs(set.deals or {}) do
            local id, min, mv, sold = unpack(d)
            items[#items + 1] = { "deal", ItemName(id), Money(min), Money(mv),
                                  math.floor((1 - min / mv) * 100 + 0.5) .. "% off", Num(sold), "", id = id }
        end
    end
    return {
        cols = { { "Kind", 50 }, { "Item", 220 }, { "Cost / listed", 110, "RIGHT" }, { "Sells / market", 110, "RIGHT" },
                 { "Profit", 100, "RIGHT" }, { "Per day", 60, "RIGHT" }, { "Crafter", 0 } },
        items = items,
        cells = Identity,
        item = function(r) return r.id end,
        note = describe .. ", pushed " .. age,
    }
end

local TABS = {
    { "overview", "Overview" }, { "ledger", "Ledger" }, { "scans", "AH scans" }, { "auctions", "Auctions" },
    { "inventory", "Inventory" }, { "recipes", "Recipes" }, { "crafts", "Crafts" }, { "mail", "AH mail" },
    { "orders", "Orders" }, { "tasks", "Tasks" }, { "market", "Market" },
}
B.VIEWS, B.TABS = VIEWS, TABS -- for tests

---------------------------------------------------------------------------
-- Filtering and drawing
---------------------------------------------------------------------------

local ui

local function Cells(item)
    local c = B.cache[item]
    if not c then
        c = B.view.cells(item)
        for i = 1, #B.view.cols do c[i] = c[i] ~= nil and tostring(c[i]) or "" end
        B.cache[item] = c
    end
    return c
end

local function Plain(s)
    return (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|H.-|h", ""):gsub("|h", ""):lower())
end

local function Filter()
    local view, q = B.view, B.query
    if q == "" then
        B.shown = view.items
        return
    end
    local out = {}
    for _, item in ipairs(view.items) do
        if Plain(table.concat(Cells(item), " ")):find(q, 1, true) then out[#out + 1] = item end
    end
    B.shown = out
end

local function Layout()
    local cols, x = B.view.cols, 0
    for i = 1, MAX_COLS do
        local col, header = cols[i], ui.headers[i]
        if col then
            local w = (i == #cols) and math.max(INNER - x, 40) or col[2]
            local justify = col[3] or "LEFT"
            header:ClearAllPoints()
            header:SetPoint("TOPLEFT", ui.grid, "TOPLEFT", x, 0)
            header:SetWidth(w)
            header:SetJustifyH(justify)
            header:SetText(col[1])
            header:Show()
            for _, row in ipairs(ui.rows) do
                local cell = row.cells[i]
                cell:ClearAllPoints()
                cell:SetPoint("LEFT", row, "LEFT", x, 0)
                cell:SetWidth(w)
                cell:SetJustifyH(justify)
                cell:Show()
            end
            x = x + w + GAP
        else
            header:Hide()
            for _, row in ipairs(ui.rows) do row.cells[i]:Hide() end
        end
    end
    for _, b in ipairs(ui.tabs) do
        if b.key == B.tab then b:LockHighlight() else b:UnlockHighlight() end
    end
end

function B.Draw()
    if not ui then return end
    local list = B.shown
    local max = math.max(#list - ROWS, 0)
    B.offset = math.max(0, math.min(B.offset, max))
    for i, row in ipairs(ui.rows) do
        local item = list[i + B.offset]
        row.item = item
        if item then
            local c = Cells(item)
            for j = 1, #B.view.cols do row.cells[j]:SetText(c[j]) end
            row:Show()
        else
            row:Hide()
        end
    end
    local total = #B.view.items
    local status
    if #list == 0 then
        status = (B.query ~= "") and "Nothing matches." or "Nothing recorded yet."
    else
        status = ("%d-%d of %d"):format(B.offset + 1, math.min(B.offset + ROWS, #list), #list)
        if #list ~= total then status = status .. (" (%d before searching)"):format(total) end
    end
    if B.view.note then status = status .. "   |cffaaaaaa" .. B.view.note .. "|r" end
    ui.status:SetText(status)
    ui.slider:SetMinMaxValues(0, max)
    ui.slider:SetValue(B.offset)
    if max > 0 then ui.slider:Show() else ui.slider:Hide() end
end

-- Re-read GoldmineDB for the current tab.
function B.Rebuild()
    if not ui then return end
    local fn = VIEWS[B.tab] or VIEWS.overview
    B.cache = {}
    B.view = fn()
    Layout()
    Filter()
    B.Draw()
end

function B.SetTab(key)
    if not VIEWS[key] then return end
    B.tab, B.offset = key, 0
    B.Rebuild()
end

function B.SetQuery(text)
    B.query = ((text or ""):gsub("^%s+", ""):gsub("%s+$", "")):lower()
    B.offset = 0
    Filter()
    B.Draw()
end

local function Scroll(delta)
    B.offset = B.offset - delta * 3
    B.Draw()
end

---------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------

local function ShowTooltip(row)
    local item = row.item
    if not (item and GameTooltip) then return end
    GameTooltip:SetOwner(row, "ANCHOR_CURSOR")
    local id = B.view.item and B.view.item(item)
    if id and GameTooltip.SetItemByID then
        Safe(GameTooltip.SetItemByID, GameTooltip, id)
        GameTooltip:AddLine(" ")
    end
    local c = Cells(item)
    for i, col in ipairs(B.view.cols) do
        if c[i] ~= "" then
            if col[1] == "" then GameTooltip:AddLine(c[i], 1, 1, 1, true)
            else GameTooltip:AddDoubleLine(col[1], c[i], 1, 0.82, 0, 1, 1, 1) end
        end
    end
    GameTooltip:Show()
end

local function Build()
    local f = CreateFrame("Frame", "GoldmineBrowser", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(WIDTH, HEIGHT)
    f:SetFrameStrata("HIGH")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, rel, x, y = self:GetPoint()
        ns.db.settings.browserPos = { point, rel, x, y }
    end)
    local pos = ns.db.settings.browserPos
    if pos then f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) else f:SetPoint("CENTER") end
    if type(f.TitleText) == "table" then f.TitleText:SetText("Goldmine") end
    if UISpecialFrames then table.insert(UISpecialFrames, "GoldmineBrowser") end

    f.tabs = {}
    local tabW = math.floor((WIDTH - 24 - (#TABS - 1) * 2) / #TABS)
    for i, spec in ipairs(TABS) do
        local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        b:SetSize(tabW, 22)
        b:SetPoint("TOPLEFT", 12 + (i - 1) * (tabW + 2), -28)
        b:SetText(spec[2])
        b.key = spec[1]
        b:SetScript("OnClick", function() B.SetTab(spec[1]) end)
        f.tabs[i] = b
    end

    local label = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("TOPLEFT", 16, -60)
    label:SetText("Search")
    f.search = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    f.search:SetSize(220, 20)
    f.search:SetAutoFocus(false)
    f.search:SetPoint("LEFT", label, "RIGHT", 10, 0)
    f.search:SetScript("OnTextChanged", function(self) B.SetQuery(self:GetText()) end)
    f.search:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    f.search:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)

    f.refresh = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    f.refresh:SetSize(80, 22)
    f.refresh:SetPoint("TOPRIGHT", -14, -56)
    f.refresh:SetText("Refresh")
    f.refresh:SetScript("OnClick", function() B.Rebuild() end)

    f.grid = CreateFrame("Frame", nil, f)
    f.grid:SetPoint("TOPLEFT", 16, -86)
    f.grid:SetSize(INNER, (ROWS + 1) * ROW_H)
    f.headers = {}
    for i = 1, MAX_COLS do
        local h = f.grid:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h:SetWordWrap(false)
        f.headers[i] = h
    end
    f.rows = {}
    for r = 1, ROWS do
        local row = CreateFrame("Button", nil, f.grid)
        row:SetSize(INNER, ROW_H)
        row:SetPoint("TOPLEFT", 0, -r * ROW_H)
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row.cells = {}
        for i = 1, MAX_COLS do
            local c = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            c:SetWordWrap(false)
            row.cells[i] = c
        end
        row:SetScript("OnEnter", ShowTooltip)
        row:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        row:SetScript("OnClick", function(self)
            if self.item and self.item.tab then B.SetTab(self.item.tab) end -- overview rows open their tab
        end)
        f.rows[r] = row
    end

    f.slider = CreateFrame("Slider", nil, f)
    f.slider:SetOrientation("VERTICAL")
    f.slider:SetWidth(16)
    f.slider:SetPoint("TOPRIGHT", -12, -86 - ROW_H)
    f.slider:SetPoint("BOTTOMRIGHT", -12, 34)
    f.slider:SetThumbTexture("Interface\\Buttons\\UI-ScrollBar-Knob")
    f.slider:SetValueStep(1)
    f.slider:SetObeyStepOnDrag(true)
    local track = f.slider:CreateTexture(nil, "BACKGROUND")
    track:SetAllPoints()
    track:SetColorTexture(0, 0, 0, 0.35)
    f.slider:SetScript("OnValueChanged", function(_, value)
        value = math.floor(value + 0.5)
        if value ~= B.offset then
            B.offset = value
            B.Draw()
        end
    end)
    f:EnableMouseWheel(true)
    f:SetScript("OnMouseWheel", function(_, delta) Scroll(delta) end)

    f.status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.status:SetPoint("BOTTOMLEFT", 16, 14)
    f.status:SetPoint("BOTTOMRIGHT", -16, 14)
    f.status:SetJustifyH("LEFT")
    f:Hide()
    return f
end

function B.Show(tab)
    ui = ui or Build()
    B.ui = ui
    if tab and VIEWS[tab] then B.tab, B.offset = tab, 0 end
    ui:Show()
    B.Rebuild()
end

function B.Toggle()
    if ui and ui:IsShown() then ui:Hide() else B.Show() end
end
