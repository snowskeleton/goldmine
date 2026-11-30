-- Goldmine flips: a window beside the auction house for flipping. You keep a list of items, each
-- with a buy-below price, how many to buy in all, the price to sell at and a stack size. One
-- button (also a key binding, "Goldmine: flip next step") does the next thing for the selected
-- item, one AH call per press:
--   search -> buy the cheapest listing at or under your price (until you have enough) ->
--   cancel your auction if someone undercut it -> post one stack at your price -> search again.
-- Posting one stack at a time keeps you at the front; pressing again picks up new cheap listings.
--
-- One press is one protected action, by a human: nothing here searches, buys, posts or cancels
-- on its own, on a timer or from an event. Prices are copper per unit.

local _, ns = ...

local STALE = 15            -- seconds before search results are too old to buy from
local ERROR_GRACE = 5       -- seconds an AH error can undo the press before it
local DURATIONS = { [12] = 1, [24] = 2, [48] = 3 }
local ROWS = 7
local CUT = 0.05

local F = { ctx = {}, live = {} }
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
        e = { item = item, bought = 0, paid = 0, posted = 0, stack = 20, undercut = 1, added = time() }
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

-- Post price: your sell price, or just under a cheaper listing that isn't yours, never below the
-- floor (default: break-even, else your buy price). nil when the cheaper listing is under the floor.
function F.PostPrice(e, lowOther)
    local floor = e.floor or F.BreakEven(e) or e.buy or 1
    local p = e.sell
    if not p then return nil, "set a sell price" end
    if lowOther and lowOther <= p then p = lowOther - (e.undercut or 1) end
    if p < floor then return nil, ("cheapest is %s, under your floor %s"):format(Money(lowOther), Money(floor)) end
    return p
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

-- What one press does now for entry e: { label, run = fn | nil, why = text }.
function F.Next(e)
    local L = Live(e.item)
    if not F.ctx.ah then return { label = "Open the auction house" } end
    if L.buying then return { label = ("Buying %d..."):format(L.buying.qty) } end
    if L.quote then
        local q = L.quote
        if not q.total then return { label = "Waiting for quote..." } end
        if q.total <= q.qty * e.buy then return { label = ("Confirm %d for %s"):format(q.qty, Money(q.total)), run = "confirm" } end
        return { label = "Release quote (price moved)", run = "release" }
    end
    local now = GetTime()
    if not L.rows or now - (L.at or 0) > STALE then
        return { label = L.searching and "Searching..." or "Search", run = not L.searching and "search" or nil }
    end
    -- Buy: the cheapest listing at or under your price, while you still want more.
    local want = Remaining(e)
    if want > 0 and e.buy then
        if L.market == "commodity" then
            local n = 0
            for _, r in ipairs(L.rows) do if r.unit <= e.buy then n = n + r.other end end
            n = math.min(n, want)
            if n > 0 then return { label = ("Buy %d at <= %s"):format(n, Money(e.buy)), run = "quote", qty = n } end
        else
            for _, r in ipairs(L.rows) do
                if r.other > 0 and r.auctionID and r.buyout then
                    if r.unit <= e.buy and r.qty <= want then
                        return { label = ("Buy %d for %s (%s each)"):format(r.qty, Money(r.buyout), Money(r.unit)), run = "bid", row = r }
                    end
                    if r.unit <= e.buy then
                        return { label = "Search again", run = "search",
                                 why = ("Cheapest is a stack of %d, more than the %d you still want."):format(r.qty, want) }
                    end
                    break
                end
            end
        end
    end
    -- Undercut: cancel yours so the next press can repost under them.
    local low, mine = LowestOther(L.rows), LowestMine(L.rows)
    if mine and low and low < mine.unit then
        local price = F.PostPrice(e, low)
        if price then
            if mine.auctionID then
                return { label = ("Cancel mine at %s (undercut at %s)"):format(Money(mine.unit), Money(low)), run = "cancel", row = mine }
            end
            if L.owned then
                local a = L.owned[1]
                if a then return { label = ("Cancel mine at %s (undercut at %s)"):format(Money(a.unit), Money(low)), run = "cancelOwned" } end
            else
                return { label = "Undercut: find my auctions", run = "owned" }
            end
        end
    end
    -- Post one stack when none of yours is up front.
    local _, have = Stacks(e.item)
    if have > 0 and not (mine and (not low or mine.unit <= low)) then
        local price, why = F.PostPrice(e, low)
        if price then
            local n = math.min(e.stack or have, have)
            return { label = ("Post %d at %s"):format(n, Money(price)), run = "post", price = price, qty = n }
        end
        return { label = "Search again", run = "search", why = why }
    end
    local why
    if mine then why = ("Yours is up front at %s."):format(Money(mine.unit))
    elseif have == 0 and (e.bought or 0) > (e.posted or 0) then why = "Buys and cancelled auctions come by mail: take them out to post."
    elseif have == 0 and want == 0 then why = "Nothing left to buy or post." end
    return { label = ("Search again (%ds ago)"):format(math.floor(now - (L.at or now))), run = "search", why = why }
end

---------------------------------------------------------------------------
-- Actions: each runs from one press and makes at most one AH call.
---------------------------------------------------------------------------

local SORTS = { { sortOrder = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0, reverseSort = false } }

local function Log(e, kind, qty, price)
    ns.db.flipLog = ns.db.flipLog or {}
    local log = ns.db.flipLog
    log[#log + 1] = { t = time(), c = ns.charKey, item = e.item, kind = kind, qty = qty, price = price }
    while #log > 2000 do table.remove(log, 1) end
end

local ACT = {}

function ACT.search(e)
    local L = Live(e.item)
    L.rows, L.owned, L.searching = nil, nil, true
    C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(e.item), SORTS, true)
end

function ACT.bid(e, step)
    local L, r = Live(e.item), step.row
    for i, row in ipairs(L.rows) do if row == r then table.remove(L.rows, i) break end end
    e.bought, e.paid = e.bought + r.qty, e.paid + r.buyout
    L.undo = { at = GetTime(), qty = r.qty, paid = r.buyout }
    Log(e, "buy", r.qty, r.unit)
    C_AuctionHouse.PlaceBid(r.auctionID, r.buyout)
end

function ACT.quote(e, step)
    Live(e.item).quote = { qty = step.qty }
    C_AuctionHouse.StartCommoditiesPurchase(e.item, step.qty)
end

function ACT.confirm(e)
    local L = Live(e.item)
    local q = L.quote
    if not (q and q.total and q.total <= q.qty * e.buy) then return end -- re-checked at press time
    L.buying, L.quote, L.rows = q, nil, nil
    C_AuctionHouse.ConfirmCommoditiesPurchase(e.item, q.qty)
end

function ACT.release(e)
    Live(e.item).quote = nil
    C_AuctionHouse.CancelCommoditiesPurchase()
end

function ACT.cancel(e, step)
    local L = Live(e.item)
    L.rows = nil -- search again to see the result
    Log(e, "cancel", step.row.qty, step.row.unit)
    C_AuctionHouse.CancelAuction(step.row.auctionID)
end

function ACT.owned(e)
    local L = Live(e.item)
    L.owned, L.querying = nil, true
    C_AuctionHouse.QueryOwnedAuctions({})
end

function ACT.cancelOwned(e)
    local L = Live(e.item)
    local a = table.remove(L.owned, 1)
    L.rows, L.owned = nil, nil
    Log(e, "cancel", a.qty, a.unit)
    C_AuctionHouse.CancelAuction(a.auctionID)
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

-- The press: works out the next step at press time and runs it. Also the key binding.
function F.Press()
    local e = F.Selected()
    if not e then return end
    local step = F.Next(e)
    if step.run and ACT[step.run] then ACT[step.run](e, step) end
    F.Refresh()
end
GoldmineFlip_Next = F.Press
BINDING_HEADER_GOLDMINE = "Goldmine"
BINDING_NAME_GOLDMINE_FLIP_NEXT = "Flip: next step"

---------------------------------------------------------------------------
-- Events: only read results. Nothing here calls a protected function.
---------------------------------------------------------------------------

local events = {}

local function Watched(item) return item and F.Get(item) and Live(item) end

local function GotRows(item, market, rows)
    local L = Live(item)
    L.rows, L.market, L.searching, L.at = rows, market, false, GetTime()
end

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
    local _, L = Quoting()
    if L and L.quote then L.quote.unit, L.quote.total = unit, total end
end

function events.COMMODITY_PRICE_UNAVAILABLE()
    local _, L = Quoting()
    if L then L.quote = nil end
end

function events.COMMODITY_PURCHASE_SUCCEEDED()
    local e, L = Quoting()
    if not (e and L.buying) then return end
    e.bought, e.paid = e.bought + L.buying.qty, e.paid + (L.buying.total or 0)
    Log(e, "buy", L.buying.qty, L.buying.unit)
    L.buying = nil
end

function events.COMMODITY_PURCHASE_FAILED()
    local _, L = Quoting()
    if L then L.buying = nil end
end

function events.AUCTION_HOUSE_SHOW_ERROR()
    for item, L in pairs(F.live) do
        local u, e = L.undo, F.Get(item)
        if u and e and GetTime() - u.at <= ERROR_GRACE then
            e.bought, e.paid, L.undo = e.bought - u.qty, e.paid - u.paid, nil
        end
    end
end

function events.OWNER_AUCTIONS_UPDATED()
    for item, L in pairs(F.live) do
        if L.querying then
            local e, owned = F.Get(item), {}
            local low = LowestOther(L.rows)
            for i = 1, (Safe(C_AuctionHouse.GetNumOwnedAuctions) or 0) do
                local a = Safe(C_AuctionHouse.GetOwnedAuctionInfo, i)
                local unit = a and (a.buyoutAmount or a.bidAmount)
                if a and a.status == 0 and a.itemKey and a.itemKey.itemID == item and unit and (not low or unit > low) then
                    owned[#owned + 1] = { auctionID = a.auctionID, unit = unit, qty = a.quantity }
                end
            end
            table.sort(owned, function(a, b) return a.unit > b.unit end)
            L.owned, L.querying = e and owned or nil, false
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
    { "stack", "Post stacks of" }, { "floor", "Never post under", true },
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
    f:SetSize(320, 470)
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

    f.add = Edit(f, 220)
    f.add:SetPoint("TOPLEFT", 16, -32)
    f.add:SetScript("OnEnterPressed", AddFromBox)
    f.add:SetScript("OnEditFocusLost", function() addFocusLost = GetTime() end)
    f.add:SetScript("OnReceiveDrag", function() TakeDrag() end)
    f.add:SetScript("OnMouseUp", function() TakeDrag() end)
    f:SetScript("OnReceiveDrag", function() TakeDrag() end)
    f.addButton = Button(f, 60, 22, "Add")
    f.addButton:SetPoint("LEFT", f.add, "RIGHT", 6, 0)
    f.addButton:SetScript("OnClick", AddFromBox)
    f.addHint = Text(f)
    f.addHint:SetPoint("TOPLEFT", 14, -54)
    f.addHint:SetText("|cff999999Click the box, then shift-click an item; or drag one onto it; or type an id.|r")

    f.rows = {}
    for i = 1, ROWS do
        local row = CreateFrame("Button", nil, f)
        row:SetSize(290, 16)
        row:SetPoint("TOPLEFT", 14, -70 - (i - 1) * 16)
        row.text = Text(row)
        row.text:SetPoint("LEFT")
        row.text:SetWidth(290)
        row:SetScript("OnClick", function(self)
            if self.item then DB().sel = self.item F.Refresh() end
        end)
        f.rows[i] = row
    end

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

    f.action = Button(f, 292, 34, "")
    f.action:SetPoint("BOTTOMLEFT", 14, 12)
    f.action:SetScript("OnClick", F.Press)
    f:Hide()
    return f
end

local function MoneyText(c) return c and ns.FormatMoney(c):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or "" end

function F.Refresh()
    if not (ui and ui:IsShown()) then return end
    local list, sel = F.List(), F.Selected()
    for i, row in ipairs(ui.rows) do
        local e = list[i]
        row.item = e and e.item
        if e then
            local mark = (sel and e.item == sel.item) and "|cffffd100> |r" or "  "
            row.text:SetText(("%s%s  |cff999999<= %s -> %s  %d/%s|r"):format(mark, e.name or ItemName(e.item),
                e.buy and Money(e.buy) or "?", e.sell and Money(e.sell) or "?", e.bought or 0, e.want or "?"))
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
        ui.action:SetText("Nothing selected")
        ui.action:Disable()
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
    local step = F.Next(sel)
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
    if step.why then info[#info + 1] = "|cffffd100" .. step.why .. "|r" end
    info[#info + 1] = "|cff999999Bind a key: Esc > Options > Keybindings > Goldmine.|r"
    ui.info:SetText(table.concat(info, "\n"))
    ui.action:SetText(step.label)
    if step.run then ui.action:Enable() else ui.action:Disable() end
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
        for _, L in pairs(F.live) do L.quote, L.searching, L.querying, L.rows = nil, false, false, nil end
        if ui then ui:Hide() end
    elseif events[event] then
        events[event](...)
        F.Refresh()
    end
end)
for event in pairs(events) do pcall(frame.RegisterEvent, frame, event) end
pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_SHOW")
pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_CLOSED")
