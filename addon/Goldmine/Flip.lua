-- Goldmine flips: a window beside the auction house for flipping. You keep a list of items, each
-- with a buy-below price, how many to buy in all, the price to sell at and a stack size. Three
-- buttons that never change jobs (each also a key binding) work on the selected item, one AH call
-- per press: Search; Buy the cheapest listing at or under your price (until you have enough);
-- Sell one stack at your sell price, whatever else is listed. The listings
-- show beside them like the AH's own list.
-- Posting one stack at a time keeps you at the front; pressing again picks up new cheap listings.
--
-- One press is one protected action, by a human: nothing here searches, buys, posts or cancels
-- on its own, on a timer or from an event. Prices are copper per unit.

local _, ns = ...

local STALE = 15            -- seconds before search results are too old to buy from
local ERROR_GRACE = 5       -- seconds an AH error can undo the press before it
local DURATIONS = { [12] = 1, [24] = 2, [48] = 3 }
local ROWS = 7
local LIST_ROWS = 24        -- listings shown at once in the AH-style list (scroll for more)
local CUT = 0.05

local F = { ctx = {}, live = {}, scan = { items = {} } }
ns.Flip = F

local function Safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c = pcall(fn, ...)
    if ok then return a, b, c end
end

local function Money(c) return c and ns.FormatMoney(math.floor(c + 0.5)) or "?" end

local function ItemName(id)
    local name = C_Item and Safe(C_Item.GetItemNameByID, id)
    return name or Safe(GetItemInfo, id) or ("item " .. id)
end

---------------------------------------------------------------------------
-- List and parsing (pure; tested directly)
---------------------------------------------------------------------------

local function DB()
    ns.db.flips = ns.db.flips or { list = {} }
    return ns.db.flips
end

function F.List() return DB().list end

function F.Get(item)
    for _, e in ipairs(F.List()) do if e.item == item then return e end end
end

function F.Selected()
    local sel = DB().sel
    return sel and F.Get(sel) or F.List()[1]
end

-- "8s", "1g 20s", "8s50c", "3.74" (bare numbers are silver), "374c".
function F.ParseMoney(text)
    local t = tostring(text or ""):lower():gsub(",", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    if t:match("^%d+%.?%d*$") then return math.floor(tonumber(t) * 100 + 0.5) end
    t = t:gsub("(%d)s%s*(%d%d?)$", "%1s%2c"):gsub("(%d)g%s*(%d%d?)$", "%1g%2s") -- "1s50", "2g20"
    local total, found = 0, false
    local rest = t:gsub("(%d+%.?%d*)%s*([gsc])", function(n, u)
        total, found = total + tonumber(n) * ({ g = 10000, s = 100, c = 1 })[u], true
        return ""
    end)
    if not found or rest:match("%S") then return nil end
    return math.floor(total + 0.5)
end

-- An item link (shift-click), an id, or a name the client knows.
function F.ParseItem(text)
    text = tostring(text or "")
    local id = text:match("[Ii]tem:(%d+)") or text:match("^%s*(%d+)%s*$")
    if id then return tonumber(id) end
    local name = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):match("^%s*%[?(.-)%]?%s*$")
    if not name or name == "" then return nil end
    local instant = C_Item and Safe(C_Item.GetItemInfoInstant, name)
    if type(instant) == "number" then return instant end
    local link = select(2, Safe(GetItemInfo, name))
    return link and tonumber(link:match("item:(%d+)"))
end

-- Break-even sell price for what you paid, after the AH cut.
function F.BreakEven(e)
    if not (e.bought and e.bought > 0 and e.paid) then return nil end
    return math.ceil(e.paid / e.bought / (1 - CUT))
end

function F.Add(item, fields)
    local e = F.Get(item)
    if not e then
        e = { item = item, bought = 0, paid = 0, posted = 0, stack = 20, added = time() }
        local p = ns.Price and ns.Price(item) -- Data.lua from the server: {market value, lowest, sold/day}
        if p and p[1] then e.sell = p[1] end
        table.insert(F.List(), e)
    end
    for k, v in pairs(fields or {}) do e[k] = v end
    e.name = e.name or ItemName(item)
    DB().sel = item
    return e
end

function F.Remove(item)
    local list = F.List()
    for i, e in ipairs(list) do
        if e.item == item then table.remove(list, i) break end
    end
    if DB().sel == item then DB().sel = list[1] and list[1].item end
    F.live[item] = nil
end

local function Remaining(e) return math.max((e.want or 0) - (e.bought or 0), 0) end

---------------------------------------------------------------------------
-- Bags
---------------------------------------------------------------------------

local function Stacks(item)
    local stacks, total = {}, 0
    local cont = C_Container
    if not cont then return stacks, 0 end
    for bag = 0, (NUM_BAG_SLOTS or 4) + 1 do
        for slot = 1, (Safe(cont.GetContainerNumSlots, bag) or 0) do
            local info = Safe(cont.GetContainerItemInfo, bag, slot)
            if info and info.itemID == item and not info.isLocked then
                stacks[#stacks + 1] = { bag = bag, slot = slot, count = info.stackCount or 1 }
                total = total + (info.stackCount or 1)
            end
        end
    end
    -- Post the stack closest to the wanted size first.
    table.sort(stacks, function(a, b) return a.count > b.count end)
    return stacks, total
end

---------------------------------------------------------------------------
-- Search results -> rows { unit, qty, other (units not mine), auctionID?, buyout? }
---------------------------------------------------------------------------

local function Live(item)
    F.live[item] = F.live[item] or {}
    return F.live[item]
end

local function LowestOther(rows)
    for _, r in ipairs(rows or {}) do if r.other > 0 then return r.unit end end
end

local function LowestMine(rows)
    for _, r in ipairs(rows or {}) do if r.mine then return r end end
end

-- What each of the three buttons does now for entry e: { search = step, buy = step, sell = step },
-- each step { text, run = action name | nil, why = text }. The buttons never swap jobs: Search only
-- searches, Buy only buys (quote, confirm, release), Sell only posts, at your price.
function F.Steps(e)
    local L = Live(e.item)
    if not F.ctx.ah then
        local s = { text = "Open the auction house" }
        return { search = s, buy = s, sell = s, snipe = s }
    end
    local now = GetTime()
    local fresh = L.rows and now - (L.at or 0) <= STALE
    local out = {}
    out.search = F.SearchStep(e, L, fresh)
    out.buy = F.BuyStep(e, L, fresh)
    out.sell = F.SellStep(e, L)
    -- Search & Buy: whichever of the two has something to do, Buy first. Still one call per press.
    out.snipe = out.buy.run and out.buy or out.search
    return out
end

-- Several items on the list: one browse query looks at all of them at once (lowest price and
-- quantity each). When it shows the selected item at or under your buy price, Search looks at that
-- item's own listings, which Buy needs; otherwise Search scans them all again.
-- The scan can be turned off (DB().noScan), and each item left out of it (e.noScan).
function F.Scanned()
    local out = {}
    for _, e in ipairs(F.List()) do if not e.noScan then out[#out + 1] = e end end
    return out
end

function F.CanScan()
    return not DB().noScan and #F.Scanned() > 1 and C_AuctionHouse and C_AuctionHouse.SearchForItemKeys ~= nil
end

function F.ScanFresh() return F.scan.at and not F.scan.busy and GetTime() - F.scan.at <= STALE end

function F.ScanCheap(e)
    local r = F.ScanFresh() and F.scan.items[e.item]
    return r and r.min and e.buy and r.min <= e.buy and Remaining(e) > 0 and r or nil
end

function F.SearchStep(e, L, fresh)
    local now = GetTime()
    if L.searching or F.scan.busy then return { text = "Searching..." } end
    local ago = L.rows and ("; listings %ds old"):format(math.floor(now - (L.at or now))) or ""
    if not F.CanScan() then
        return { text = L.rows and ("Search again" .. ago) or "Search this item", run = "search" }
    end
    local cheap = F.ScanCheap(e)
    if cheap and not fresh then
        return { text = ("Look at its listings (from %s)"):format(Money(cheap.min)), run = "search" }
    end
    return { text = ("Scan %d items%s"):format(#F.Scanned(), ago), run = "scan" }
end

function F.BuyStep(e, L, fresh)
    if L.buying then return { text = ("Buying %d..."):format(L.buying.qty) } end
    if L.quote then
        local q = L.quote
        if not q.total then return { text = "Waiting for quote..." } end
        if F.QuoteOK(e, q) then return { text = ("Confirm %d for %s"):format(q.qty, Money(q.total)), run = "confirm" } end
        return { text = "Price moved: release the quote", run = "release" }
    end
    local want = Remaining(e)
    if want <= 0 then return { text = "Bought all you want" } end
    if not e.buy then return { text = "Set a buy price" } end
    if not fresh then return { text = "Search first" } end
    if L.market == "commodity" then
        local n = 0
        for _, r in ipairs(L.rows) do if r.unit <= e.buy then n = n + r.other end end
        n = math.min(n, want)
        if n > 0 then
            -- What those n should cost: the cheapest others at or under your price, as listed now.
            local left, cost = n, 0
            for _, r in ipairs(L.rows) do
                if left <= 0 or r.unit > e.buy then break end
                local take = math.min(r.other, left)
                cost, left = cost + take * r.unit, left - take
            end
            return { text = ("%d at <= %s"):format(n, Money(e.buy)), run = "quote", qty = n, expect = cost }
        end
        return { text = "None at or under " .. Money(e.buy) }
    end
    for _, r in ipairs(L.rows) do
        if r.other > 0 and r.auctionID and r.buyout then
            if r.unit <= e.buy and r.qty <= want then
                return { text = ("%d for %s (%s each)"):format(r.qty, Money(r.buyout), Money(r.unit)), run = "bid", row = r }
            end
            if r.unit <= e.buy then
                return { text = ("Cheapest is a stack of %d, more than the %d you want"):format(r.qty, want) }
            end
            break
        end
    end
    return { text = "None at or under " .. Money(e.buy) }
end

-- Sell posts one stack at your sell price, whatever else is listed: no undercutting, no cancelling,
-- and no search needed first.
function F.SellStep(e, L)
    if not e.sell then return { text = "Set a sell price" } end
    local _, have = Stacks(e.item)
    if have == 0 then
        if (e.bought or 0) > (e.posted or 0) then return { text = "Nothing in bags: buys come by mail" } end
        return { text = "Nothing in bags to post" }
    end
    local n = math.min(e.stack or have, have)
    return { text = ("%d at %s"):format(n, Money(e.sell)), run = "post", price = e.sell, qty = n }
end

---------------------------------------------------------------------------
-- Actions: each runs from one press and makes at most one AH call.
---------------------------------------------------------------------------

local SORTS = { { sortOrder = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0, reverseSort = false } }

-- Everything the window does and sees goes in GoldmineDB.flipLog, which the client uploads (the
-- server keeps it; assistants read it with get_flip_log). extra: more fields for that kind.
local function Log(e, kind, qty, price, extra)
    if not ns.db then return end
    ns.db.flipLog = ns.db.flipLog or {}
    ns.db.flipSeq = (ns.db.flipSeq or 0) + 1
    local log = ns.db.flipLog
    local entry = { id = (ns.charKey or "?") .. ":f" .. ns.db.flipSeq, t = time(), c = ns.charKey, item = e and e.item,
                    kind = kind, qty = qty, price = price }
    for k, v in pairs(extra or {}) do entry[k] = v end
    if e then entry.buy, entry.sell = e.buy, e.sell end
    log[#log + 1] = entry
    while #log > 5000 do table.remove(log, 1) end
end
F.Log = Log

local ACT = {}

function ACT.search(e)
    local L = Live(e.item)
    L.rows, L.searching = nil, true
    C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(e.item), SORTS, true)
end

function ACT.scan()
    local keys = {}
    F.scan = { items = {}, busy = true, keys = {} }
    for _, e in ipairs(F.Scanned()) do
        keys[#keys + 1] = C_AuctionHouse.MakeItemKey(e.item)
        F.scan.items[e.item] = { qty = 0 } -- not in the results = nothing listed
    end
    C_AuctionHouse.SearchForItemKeys(keys, SORTS)
end

function ACT.bid(e, step)
    local L, r = Live(e.item), step.row
    for i, row in ipairs(L.rows) do if row == r then table.remove(L.rows, i) break end end
    e.bought, e.paid = e.bought + r.qty, e.paid + r.buyout
    L.undo = { at = GetTime(), qty = r.qty, paid = r.buyout }
    Log(e, "buy", r.qty, r.unit, { total = r.buyout })
    C_AuctionHouse.PlaceBid(r.auctionID, r.buyout)
end

-- A quote only gets confirmed on the terms it was asked on: the same quantity, still no more than
-- you want, no unit over your buy price, and a total no higher than the listings showed when you
-- asked. Anything else is dropped as soon as it arrives, so the next Buy asks again.
function F.QuoteOK(e, q)
    if not (q and q.total and q.qty and e.buy) then return false end
    if q.qty > Remaining(e) then return false end
    if q.unit and q.unit > e.buy then return false end
    if q.total > q.qty * e.buy then return false end
    if q.expect and q.total > q.expect then return false end
    return true
end

function ACT.quote(e, step)
    Live(e.item).quote = { qty = step.qty, expect = step.expect }
    Log(e, "quote", step.qty, nil, { expect = step.expect })
    C_AuctionHouse.StartCommoditiesPurchase(e.item, step.qty)
end

function ACT.confirm(e)
    local L = Live(e.item)
    local q = L.quote
    if not F.QuoteOK(e, q) then L.quote = nil Log(e, "ignored", q and q.qty, q and q.unit, { total = q and q.total }) return end
    L.buying, L.quote, L.rows = q, nil, nil
    C_AuctionHouse.ConfirmCommoditiesPurchase(e.item, q.qty)
end

function ACT.release(e)
    Live(e.item).quote = nil
    C_AuctionHouse.CancelCommoditiesPurchase()
end

function ACT.post(e, step)
    local L = Live(e.item)
    local stacks = Stacks(e.item)
    local s = stacks[1]
    if not s then return end
    local loc = ItemLocation:CreateFromBagAndSlot(s.bag, s.slot)
    local status = Safe(C_AuctionHouse.GetItemCommodityStatus, loc)
    local commodity = L.market == "commodity"
    if status and Enum and Enum.ItemCommodityStatus then commodity = status == Enum.ItemCommodityStatus.Commodity end
    local duration = DURATIONS[e.duration or 24] or 2
    L.rows = nil -- search again to see yours up
    if commodity then
        e.posted = (e.posted or 0) + step.qty
        Log(e, "post", step.qty, step.price)
        C_AuctionHouse.PostCommodity(loc, duration, step.qty, step.price)
    else
        e.posted = (e.posted or 0) + s.count
        Log(e, "post", s.count, step.price)
        C_AuctionHouse.PostItem(loc, duration, 1, nil, step.price * s.count)
    end
end

-- A press of one button: works out that button's step at press time and runs it. Also the key bindings.
function F.Press(which)
    local e = F.Selected()
    if not e then return end
    local step = F.Steps(e)[which]
    if step and step.run and ACT[step.run] then ACT[step.run](e, step) end
    F.Refresh()
end
function GoldmineFlip_Search() F.Press("search") end
function GoldmineFlip_Buy() F.Press("buy") end
function GoldmineFlip_Sell() F.Press("sell") end
function GoldmineFlip_SearchBuy() F.Press("snipe") end
BINDING_HEADER_GOLDMINE = "Goldmine"
BINDING_NAME_GOLDMINE_FLIP_SEARCH = "Flip: search"
BINDING_NAME_GOLDMINE_FLIP_BUY = "Flip: buy"
BINDING_NAME_GOLDMINE_FLIP_SELL = "Flip: sell"
BINDING_NAME_GOLDMINE_FLIP_SEARCHBUY = "Flip: search & buy"

---------------------------------------------------------------------------
-- Events: only read results. Nothing here calls a protected function.
---------------------------------------------------------------------------

local events = {}

local function Watched(item) return item and F.Get(item) and Live(item) end

local function GotRows(item, market, rows)
    local L = Live(item)
    L.rows, L.market, L.searching, L.at = rows, market, false, GetTime()
    local e, units, cheap = F.Get(item), 0, 0
    for _, r in ipairs(rows) do
        units = units + r.qty
        if e and e.buy and r.unit <= e.buy then cheap = cheap + r.other end
    end
    local mine = LowestMine(rows)
    Log(e, "search", units, LowestOther(rows), { rows = #rows, cheap = cheap, mine = mine and mine.unit, market = market })
end

-- Browse results from a scan of the whole list. Only ours: the AH's own browsing fires these too.
local function GotBrowse(added)
    local scan = F.scan
    if not (scan.busy or (added and scan.at and GetTime() - scan.at < 5)) then return end
    for _, r in ipairs(Safe(C_AuctionHouse.GetBrowseResults) or {}) do
        local id = r.itemKey and r.itemKey.itemID
        if id and scan.items[id] then
            scan.items[id] = { min = r.minPrice, qty = r.totalQuantity or 0, mine = r.containsOwnerItem }
        end
    end
    scan.busy, scan.at = false, GetTime()
    -- Select the first item that's at or under its buy price, unless the selected one is.
    local sel, cheapList = F.Selected(), {}
    for _, e in ipairs(F.List()) do
        if F.ScanCheap(e) then cheapList[#cheapList + 1] = e.item end
    end
    if not (sel and F.ScanCheap(sel)) and cheapList[1] then DB().sel = cheapList[1] end
    if not added then
        local seen = {}
        for id, r in pairs(scan.items) do seen[#seen + 1] = id .. "=" .. (r.min or "-") .. "x" .. (r.qty or 0) end
        table.sort(seen)
        Log(nil, "scan", #seen, nil, { items = table.concat(seen, ","), cheap = table.concat(cheapList, ",") })
    end
end
function events.AUCTION_HOUSE_BROWSE_RESULTS_UPDATED() GotBrowse(false) end
function events.AUCTION_HOUSE_BROWSE_RESULTS_ADDED() GotBrowse(true) end

function events.COMMODITY_SEARCH_RESULTS_UPDATED(item)
    if not Watched(item) then return end
    local rows = {}
    for i = 1, (Safe(C_AuctionHouse.GetNumCommoditySearchResults, item) or 0) do
        local r = Safe(C_AuctionHouse.GetCommoditySearchResultInfo, item, i)
        if r and r.unitPrice then
            local mine = r.containsOwnerItem and (r.numOwnerItems or r.quantity) or 0
            if r.containsAccountItem and not r.containsOwnerItem then mine = r.quantity end
            rows[#rows + 1] = { unit = r.unitPrice, qty = r.quantity, other = math.max(r.quantity - mine, 0), mine = mine > 0 }
        end
    end
    GotRows(item, "commodity", rows)
end

function events.ITEM_SEARCH_RESULTS_UPDATED(key)
    local item = type(key) == "table" and key.itemID
    if not Watched(item) then return end
    local rows = {}
    for i = 1, (Safe(C_AuctionHouse.GetNumItemSearchResults, key) or 0) do
        local r = Safe(C_AuctionHouse.GetItemSearchResultInfo, key, i)
        if r and r.buyoutAmount then
            local qty = math.max(r.quantity or 1, 1)
            local mine = (r.containsOwnerItem or r.containsAccountItem) and true or false
            rows[#rows + 1] = { unit = math.floor(r.buyoutAmount / qty), qty = qty, buyout = r.buyoutAmount,
                                auctionID = r.auctionID, other = mine and 0 or qty, mine = mine }
        end
    end
    table.sort(rows, function(a, b) return a.unit < b.unit end)
    GotRows(item, "item", rows)
end

local function Quoting()
    for item, L in pairs(F.live) do if L.quote or L.buying then return F.Get(item), L end end
end

function events.COMMODITY_PRICE_UPDATED(unit, total)
    local e, L = Quoting()
    if not (L and L.quote) then return end
    L.quote.unit, L.quote.total = unit, total
    local ok = F.QuoteOK(e, L.quote)
    Log(e, ok and "quoted" or "ignored", L.quote.qty, unit, { total = total, expect = L.quote.expect })
    if not ok then
        L.quote, L.rows = nil, nil -- off terms: ignore it; the server lets an unconfirmed quote lapse
        if DEFAULT_CHAT_FRAME then
            DEFAULT_CHAT_FRAME:AddMessage(("|cffffd100Goldmine|r: flip quote of %s was off your terms; ignored, search again."):format(Money(total or 0)))
        end
    end
    if F.Refresh then F.Refresh() end
end

function events.COMMODITY_PRICE_UNAVAILABLE()
    local _, L = Quoting()
    if L then L.quote = nil end
end

function events.COMMODITY_PURCHASE_SUCCEEDED()
    local e, L = Quoting()
    if not (e and L.buying) then return end
    e.bought, e.paid = e.bought + L.buying.qty, e.paid + (L.buying.total or 0)
    Log(e, "buy", L.buying.qty, L.buying.unit, { total = L.buying.total })
    L.buying = nil
end

function events.COMMODITY_PURCHASE_FAILED()
    local e, L = Quoting()
    if L then
        if L.buying then Log(e, "failed", L.buying.qty, L.buying.unit) end
        L.buying = nil
    end
end

function events.AUCTION_HOUSE_SHOW_ERROR()
    for item, L in pairs(F.live) do
        local u, e = L.undo, F.Get(item)
        if u and e and GetTime() - u.at <= ERROR_GRACE then
            e.bought, e.paid, L.undo = e.bought - u.qty, e.paid - u.paid, nil
            Log(e, "failed", u.qty, nil, { total = u.paid })
        end
    end
end

---------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------

local ui
local addFocusLost = -10 -- when the add box last lost focus (see F.TakeLink)
local TakeDrag, HookLinks

local function Text(parent, template)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlightSmall")
    fs:SetJustifyH("LEFT")
    return fs
end

-- A scroll bar for a list pane, plus the mouse wheel over the pane. get/set read and change the
-- list's offset; the bar's range is set on each refresh (SetRange).
local function Scroller(pane, get, set)
    local s = CreateFrame("Slider", nil, pane)
    s:SetOrientation("VERTICAL")
    s:SetWidth(10)
    s:SetPoint("TOPRIGHT", 0, 0)
    s:SetPoint("BOTTOMRIGHT", 0, 0)
    s:SetThumbTexture("Interface\\Buttons\\UI-ScrollBar-Knob")
    s:SetValueStep(1)
    s:SetObeyStepOnDrag(true)
    local track = s:CreateTexture(nil, "BACKGROUND")
    track:SetAllPoints()
    track:SetColorTexture(0, 0, 0, 0.35)
    s:SetScript("OnValueChanged", function(_, v)
        v = math.floor(v + 0.5)
        if v ~= get() then set(v) F.Refresh() end
    end)
    pane:EnableMouseWheel(true)
    pane:SetScript("OnMouseWheel", function(_, delta)
        set(math.max(0, math.min(get() - delta * 3, s.max or 0)))
        F.Refresh()
    end)
    function s.SetRange(self, max)
        self.max = max
        self:SetMinMaxValues(0, max)
        self:SetValue(get())
        if max > 0 then self:Show() else self:Hide() end
    end
    return s
end

local function Button(parent, w, h, label)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, h)
    b:SetText(label)
    return b
end

local function Edit(parent, w)
    local b = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    b:SetSize(w, 20)
    b:SetAutoFocus(false)
    b:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return b
end

-- Field editors for the selected item: { key, label, money? }.
local FIELDS = {
    { "buy", "Buy at or below", true }, { "want", "Buy up to (units)" }, { "sell", "Sell at", true },
    { "stack", "Post stacks of" },
}

local function SaveField(box)
    local e = F.Selected()
    if not e then return end
    local text = box:GetText()
    if box.money then
        e[box.key] = F.ParseMoney(text)
    else
        local n = tonumber(text)
        e[box.key] = n and n > 0 and math.floor(n) or nil
    end
    if box.key == "stack" and not e.stack then e.stack = 1 end
    F.Refresh()
end

local function AddFromBox()
    local text = ui.add:GetText()
    local item = F.ParseItem(text)
    if not item then
        ns.Print("flip: couldn't find that item. Shift-click it into the box, or type its id.")
        return
    end
    F.Add(item, { name = text:match("%[(.-)%]") })
    ui.add:SetText("")
    ui.add:ClearFocus()
    F.Refresh()
end

local function Anchor(f)
    f:ClearAllPoints()
    local pos = ns.db.settings.flipPos
    if AuctionHouseFrame and AuctionHouseFrame.IsShown and AuctionHouseFrame:IsShown() and not pos then
        f:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 4, 0)
    elseif pos then
        f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4])
    else
        f:SetPoint("CENTER", UIParent, "CENTER", 320, 0)
    end
end

local function Build()
    local f = CreateFrame("Frame", "GoldmineFlip", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(580, 540)
    f:SetFrameStrata("HIGH")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, rel, x, y = self:GetPoint()
        ns.db.settings.flipPos = { point, rel, x, y }
    end)
    if type(f.TitleText) == "table" then f.TitleText:SetText("Goldmine flips") end

    f.add = Edit(f, 140)
    f.add:SetPoint("TOPLEFT", 16, -32)
    f.add:SetScript("OnEnterPressed", AddFromBox)
    f.add:SetScript("OnEditFocusLost", function() addFocusLost = GetTime() end)
    f.add:SetScript("OnReceiveDrag", function() TakeDrag() end)
    f.add:SetScript("OnMouseUp", function() TakeDrag() end)
    f:SetScript("OnReceiveDrag", function() TakeDrag() end)
    f.addButton = Button(f, 50, 22, "Add")
    f.addButton:SetPoint("LEFT", f.add, "RIGHT", 6, 0)
    f.addButton:SetScript("OnClick", AddFromBox)
    -- Scan the list (ticked items) in one query, or search only the selected item.
    f.scanToggle = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    f.scanToggle:SetSize(20, 20)
    f.scanToggle:SetPoint("LEFT", f.addButton, "RIGHT", 8, 0)
    f.scanToggle:SetScript("OnClick", function()
        DB().noScan = not DB().noScan or nil
        F.Refresh()
    end)
    f.scanLabel = Text(f)
    f.scanLabel:SetPoint("LEFT", f.scanToggle, "RIGHT", 0, 0)
    f.scanLabel:SetText("Scan list")
    f.addHint = Text(f)
    f.addHint:SetPoint("TOPLEFT", 14, -54)
    f.addHint:SetText("|cff999999Click the box and shift-click an item, drag one on, or type an id.|r")

    f.itemPane = CreateFrame("Frame", nil, f)
    f.itemPane:SetPoint("TOPLEFT", 12, -70)
    f.itemPane:SetSize(298, ROWS * 16)
    f.rows, f.rowOffset = {}, 0
    for i = 1, ROWS do
        local row = CreateFrame("Button", nil, f.itemPane)
        row:SetSize(284, 16)
        row:SetPoint("TOPLEFT", 2, -(i - 1) * 16)
        row.bg = row:CreateTexture(nil, "BACKGROUND")
        row.bg:SetAllPoints()
        row.check = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
        row.check:SetSize(16, 16)
        row.check:SetPoint("LEFT", -2, 0)
        row.check:SetScript("OnClick", function(self)
            local e = row.item and F.Get(row.item)
            if e then e.noScan = not e.noScan or nil end
            F.Refresh()
        end)
        row.text = Text(row)
        row.text:SetPoint("LEFT", 16, 0)
        row.text:SetWidth(166)
        row.text:SetWordWrap(false)
        row.right = Text(row)
        row.right:SetPoint("RIGHT", -2, 0)
        row.right:SetWidth(104)
        row.right:SetJustifyH("RIGHT")
        row:SetScript("OnClick", function(self)
            if self.item then DB().sel = self.item F.Refresh() end
        end)
        f.rows[i] = row
    end
    f.itemBar = Scroller(f.itemPane, function() return f.rowOffset end, function(v) f.rowOffset = v end)

    local y = -70 - ROWS * 16 - 8
    f.title = Text(f, "GameFontNormalLarge")
    f.title:SetPoint("TOPLEFT", 14, y)
    f.title:SetWidth(230)
    f.remove = Button(f, 64, 20, "Remove")
    f.remove:SetPoint("TOPRIGHT", -12, y + 2)
    f.remove:SetScript("OnClick", function()
        local e = F.Selected()
        if e then F.Remove(e.item) F.Refresh() end
    end)
    f.fields = {}
    for i, spec in ipairs(FIELDS) do
        local col, rowN = (i - 1) % 2, math.floor((i - 1) / 2)
        local label = Text(f)
        label:SetPoint("TOPLEFT", 16 + col * 150, y - 24 - rowN * 40)
        label:SetText(spec[2])
        local box = Edit(f, 130)
        box:SetPoint("TOPLEFT", 20 + col * 150, y - 36 - rowN * 40)
        box.key, box.money = spec[1], spec[3]
        box:SetScript("OnEnterPressed", function(self) SaveField(self) self:ClearFocus() end)
        box:SetScript("OnEditFocusLost", SaveField)
        f.fields[i] = box
    end

    f.info = Text(f)
    f.info:SetPoint("TOPLEFT", 14, y - 150)
    f.info:SetWidth(292)

    f.buttons = {}
    for i, which in ipairs({ "search", "buy", "sell" }) do
        local b = Button(f, 94, 34, ({ search = "Search", buy = "Buy", sell = "Sell" })[which])
        b:SetPoint("BOTTOMLEFT", 14 + (i - 1) * 99, 12)
        b:SetScript("OnClick", function() F.Press(which) end)
        f.buttons[which] = b
    end
    f.buttons.snipe = Button(f, 292, 30, "Search & Buy")
    f.buttons.snipe:SetPoint("BOTTOMLEFT", 14, 50)
    f.buttons.snipe:SetScript("OnClick", function() F.Press("snipe") end)

    -- The listings, like the AH's own list: cheapest first, yours and the ones you'd buy marked.
    local x0 = 322
    local div = f:CreateTexture(nil, "ARTWORK")
    div:SetColorTexture(1, 1, 1, 0.12)
    div:SetPoint("TOPLEFT", x0 - 6, -30)
    div:SetSize(1, 460)
    f.listHead = Text(f, "GameFontNormal")
    f.listHead:SetPoint("TOPLEFT", x0, -32)
    f.listHead:SetWidth(246)
    local COLS = { { "Price", 0, 92, "RIGHT" }, { "Qty", 96, 44, "RIGHT" }, { "Total", 144, 44, "RIGHT" }, { "", 196, 54, "LEFT" } }
    for _, c in ipairs(COLS) do
        local h = Text(f)
        h:SetPoint("TOPLEFT", x0 + c[2], -52)
        h:SetWidth(c[3])
        h:SetJustifyH(c[4])
        h:SetText("|cff999999" .. c[1] .. "|r")
    end
    f.listPane = CreateFrame("Frame", nil, f)
    f.listPane:SetPoint("TOPLEFT", x0 - 2, -66)
    f.listPane:SetSize(258, LIST_ROWS * 17)
    f.listRows, f.listOffset = {}, 0
    for i = 1, LIST_ROWS do
        local row = CreateFrame("Frame", nil, f.listPane)
        row:SetSize(244, 16)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * 17)
        row.bg = row:CreateTexture(nil, "BACKGROUND")
        row.bg:SetAllPoints()
        row.cols = {}
        for j, c in ipairs(COLS) do
            local fs = Text(row)
            fs:SetPoint("LEFT", c[2] + 2, 0)
            fs:SetWidth(c[3])
            fs:SetJustifyH(c[4])
            row.cols[j] = fs
        end
        f.listRows[i] = row
    end
    f.listBar = Scroller(f.listPane, function() return f.listOffset end, function(v) f.listOffset = v end)
    f.listMore = Text(f)
    f.listMore:SetPoint("TOPLEFT", x0, -66 - LIST_ROWS * 17 - 2)
    f:Hide()
    return f
end

-- The listings for the selected item as display rows: { unit, qty, total, note, color }.
function F.ListRows(e, steps)
    local L = Live(e.item)
    local out, total = {}, 0
    local next = steps and steps.buy.run == "bid" and steps.buy.row
    for _, r in ipairs(L.rows or {}) do
        total = total + r.qty
        local note, color
        if r.mine then note, color = "Yours", { 0.4, 0.75, 1, 0.18 }
        elseif r == next then note, color = "> Buy", { 0.2, 1, 0.2, 0.35 }
        elseif e.buy and r.unit <= e.buy then note, color = "Cheap", { 0.2, 1, 0.2, 0.15 } end
        out[#out + 1] = { unit = r.unit, qty = r.qty, total = total, note = note or "", color = color }
    end
    return out
end

local function RefreshList(sel, steps)
    local L = sel and Live(sel.item) or {}
    local rows = sel and F.ListRows(sel, steps) or {}
    if not sel then ui.listHead:SetText("Listings")
    elseif L.searching then ui.listHead:SetText("Listings: searching...")
    elseif not L.rows then ui.listHead:SetText("Listings: press Search")
    else
        local age = math.floor(GetTime() - (L.at or GetTime()))
        ui.listHead:SetText(("Listings: %d  %s%ds ago|r"):format(#rows, age > STALE and "|cffff6060" or "|cff999999", age))
    end
    ui.listOffset = math.min(ui.listOffset, math.max(#rows - LIST_ROWS, 0))
    ui.listBar:SetRange(math.max(#rows - LIST_ROWS, 0))
    for i, row in ipairs(ui.listRows) do
        local r = rows[i + ui.listOffset]
        if r then
            row.cols[1]:SetText(Money(r.unit))
            row.cols[2]:SetText(tostring(r.qty))
            row.cols[3]:SetText("|cff999999" .. r.total .. "|r")
            row.cols[4]:SetText(r.note)
            if r.color then row.bg:SetColorTexture(unpack(r.color)) else row.bg:SetColorTexture(0, 0, 0, 0) end
            row:Show()
        else
            row:Hide()
        end
    end
    local below = #rows - LIST_ROWS - ui.listOffset
    ui.listMore:SetText(below > 0 and ("|cff999999%d more below|r"):format(below) or "")
end

local function MoneyText(c) return c and ns.FormatMoney(c):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or "" end

function F.Refresh()
    if not (ui and ui:IsShown()) then return end
    local list, sel = F.List(), F.Selected()
    ui.scanToggle:SetChecked(not DB().noScan)
    ui.rowOffset = math.min(ui.rowOffset, math.max(#list - ROWS, 0))
    ui.itemBar:SetRange(math.max(#list - ROWS, 0))
    for i, row in ipairs(ui.rows) do
        local e = list[i + ui.rowOffset]
        row.item = e and e.item
        if e then
            row.check:SetChecked(not e.noScan)
            if DB().noScan then row.check:Hide() else row.check:Show() end
            local mark = (sel and e.item == sel.item) and "|cffffd100> |r" or "  "
            row.text:SetText(("%s%s |cff999999%d/%s|r"):format(mark, e.name or ItemName(e.item), e.bought or 0, e.want or "?"))
            -- The last scan's lowest price for it (green when at or under your buy price).
            local r = F.ScanFresh() and F.scan.items[e.item]
            if r and r.min then
                local cheap = F.ScanCheap(e)
                row.right:SetText((cheap and "|cff40ff40" or "|cffbbbbbb") .. MoneyText(r.min) .. "|r")
                if cheap then row.bg:SetColorTexture(0.2, 1, 0.2, 0.15) else row.bg:SetColorTexture(0, 0, 0, 0) end
            else
                row.right:SetText(r and "|cff999999none up|r" or ("|cff999999<= " .. (e.buy and MoneyText(e.buy) or "?") .. "|r"))
                row.bg:SetColorTexture(0, 0, 0, 0)
            end
            row:Show()
        else
            row:Hide()
        end
    end
    if not sel then
        ui.title:SetText("Add an item to flip")
        ui.info:SetText("")
        for _, box in ipairs(ui.fields) do box:Hide() end
        ui.remove:Hide()
        for _, b in pairs(ui.buttons) do b:Disable() end
        RefreshList(nil)
        return
    end
    ui.title:SetText(sel.name or ItemName(sel.item))
    ui.remove:Show()
    for _, box in ipairs(ui.fields) do
        box:Show()
        if not (box.HasFocus and box:HasFocus()) then
            local v = sel[box.key]
            box:SetText(v and (box.money and MoneyText(v) or tostring(v)) or "")
        end
    end
    local L, info = Live(sel.item), {}
    local steps = F.Steps(sel)
    local _, have = Stacks(sel.item)
    info[#info + 1] = ("Bought %d of %s for %s%s. In bags: %d."):format(sel.bought or 0, sel.want or "?", Money(sel.paid or 0),
        F.BreakEven(sel) and (" (break-even " .. Money(F.BreakEven(sel)) .. ")") or "", have)
    if L.rows then
        local low, mine = LowestOther(L.rows), LowestMine(L.rows)
        info[#info + 1] = ("Cheapest other: %s.  Yours: %s.  (%ds ago)"):format(low and Money(low) or "none",
            mine and Money(mine.unit) or "none up", math.floor(GetTime() - (L.at or GetTime())))
    end
    local p = ns.Price and ns.Price(sel.item)
    if p and p[1] then info[#info + 1] = ("|cff999999Server: market %s, %s sold/day (Goldmine's count runs high)|r"):format(Money(p[1]), p[3] or "?") end
    for _, which in ipairs({ "search", "buy", "sell" }) do
        local st = steps[which]
        local name = ({ search = "Search", buy = "Buy", sell = "Sell" })[which]
        info[#info + 1] = ("%s%s:|r %s"):format(st.run and "|cffffd100" or "|cff999999", name, st.text)
        if st.run then ui.buttons[which]:Enable() else ui.buttons[which]:Disable() end
    end
    if steps.snipe.run then ui.buttons.snipe:Enable() else ui.buttons.snipe:Disable() end
    info[#info + 1] = "|cff999999Bind keys: Esc > Options > Keybindings > Goldmine.|r"
    ui.info:SetText(table.concat(info, "\n"))
    RefreshList(sel, steps)
end

function F.Show()
    HookLinks()
    ui = ui or Build()
    F.ui = ui
    Anchor(ui)
    ui:Show()
    F.Refresh()
end

function F.Toggle()
    if ui and ui:IsShown() then ui:Hide() else F.Show() end
end

-- /goldmine flip [item link | id] [buy price] [qty] [sell price]: open the window, optionally adding an item.
ns.commands.flip = function(arg)
    arg = arg or ""
    if arg ~= "" then
        local item = F.ParseItem(arg)
        if not item then ns.Print("flip: couldn't find that item.") return end
        local rest = arg:find("|h") and arg:gsub("^.*|h", ""):gsub("^|r", "") or arg:gsub("^%s*%d+", "")
        local words = {}
        for w in rest:gmatch("%S+") do words[#words + 1] = w end
        F.Add(item, { buy = F.ParseMoney(words[1]), want = tonumber(words[2]), sell = F.ParseMoney(words[3]) or nil })
    end
    F.Show()
end

-- A shift-clicked item goes into the add box while it has focus.
-- Shift-clicked items: newer clients send links through ChatFrameUtil.InsertLink and may not call
-- the old ChatEdit_InsertLink global at all, so hook every route there is. The box takes a link
-- while it has focus, or just lost it (the click that made the link can take it away).
function F.TakeLink(link)
    if not (ui and ui:IsShown() and type(link) == "string" and link:find("item:")) then return false end
    local focused = ui.add.HasFocus and ui.add:HasFocus()
    if not focused and GetTime() - addFocusLost > 1 then return false end
    ui.add:SetText(link)
    if ui.add.SetFocus then ui.add:SetFocus() end
    return true
end

local hooked = false
function HookLinks()
    if hooked or not hooksecurefunc then return end
    hooked = true
    if ChatEdit_InsertLink then hooksecurefunc("ChatEdit_InsertLink", F.TakeLink) end
    if ChatFrameUtil and ChatFrameUtil.InsertLink then hooksecurefunc(ChatFrameUtil, "InsertLink", F.TakeLink) end
    if HandleModifiedItemClick then
        hooksecurefunc("HandleModifiedItemClick", function(link)
            if IsModifiedClick == nil or IsModifiedClick("CHATLINK") then F.TakeLink(link) end
        end)
    end
end

-- Dragging an item from your bags onto the box (or the window) works too.
function TakeDrag()
    if not GetCursorInfo then return end
    local kind, _, link = GetCursorInfo()
    if kind == "item" and link then
        ClearCursor()
        ui.add:SetText(link)
        AddFromBox()
    end
end
F.TakeDrag = TakeDrag

local frame = CreateFrame("Frame")
frame:SetScript("OnEvent", function(_, event, ...)
    if event == "AUCTION_HOUSE_SHOW" then
        F.ctx.ah = true
        if ns.db and ns.db.flips and #ns.db.flips.list > 0 then F.Show() end
    elseif event == "AUCTION_HOUSE_CLOSED" then
        F.ctx.ah = false
        for _, L in pairs(F.live) do L.quote, L.searching, L.rows = nil, false, nil end
        F.scan = { items = {} }
        if ui then ui:Hide() end
    elseif events[event] then
        events[event](...)
        F.Refresh()
    end
end)
for event in pairs(events) do pcall(frame.RegisterEvent, frame, event) end
pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_SHOW")
pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_CLOSED")
