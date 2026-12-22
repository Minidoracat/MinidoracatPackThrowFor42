-- Pack & Throw: server guards over loaded capsules, driven by one OnTickEvenPaused handler.
--   * Store.settleDue every tick. OnTick stops on an empty dedicated server with PauseEmpty; OnTickEvenPaused fires
--     at the top of IngameState.updateInternal, before the pause check (IngameState.java:1347 vs 1517-1520).
--   * Every PASS_MS, for loaded capsules in online players' inventories (any depth, one engine search) and on the
--     ground around them: a stale record (UNPACKED and settled, or VOID) means the cargo is a second copy -> replace
--     with an empty capsule (Guard.stale: an unpack newer than the world save is cleared only when its car is loaded,
--     else an admin checks); otherwise sealed cargo that left the capsule is put back when the player carries it
--     (cargo lock). Vanilla item transfers are pure Java (ItemTransactionPacket -> TransactionManager.isConsistent/
--     Transaction.update, no Lua hook on the source), so the server can only undo them, not refuse them.
--     Each capsule's sighting is noted (Store.seen). Cargo is inside when it is in the capsule's container or in its
--     cargo store (M.cargoItems). A light record keeps it all in the store, where no vanilla transfer reaches, so its
--     cargo is never walked. Walking costs about 1 ms per 1000 items (vcap-lag-*-1022b): the other capsules are
--     walked when their fingerprint changed, and otherwise every FULL_MS (Guard.check).
--   * Sandbox AllowCargoTakeOut and a confirmed PACKED record (Rules.cargoOpen): cargo that left stays out; the
--     record drops it (sealed, manifest) so the tooltip, the preview and the admin panel list what is still inside.
--   * Record retention (Index.prune) right after start, then every PRUNE_MS.
--   * Record files are read and written on the server's one thread, so this is spread: a pass that has used the tick's
--     allowance (Store.spare) leaves the capsules it has not read yet to the following ticks (`wanted`), and the next
--     pass checks them. A player joining with 63 capsules in 53 record files used to stop the server for 2-3 s.
if isClient() then return end
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/Rules"
require "MinidoracatPackThrow/Store"
local M = MinidoracatPackThrow
local Store = M.Store
local Guard = {}
M.Guard = Guard

Guard.PASS_MS = 1000
Guard.FULL_MS = 30000 -- a capsule whose fingerprint did not change is still walked this often (equal swaps)
Guard.GROUND_RANGE = 2 -- squares around each player searched for capsules on the ground
Guard.PRUNE_MS = 3600000 -- record retention runs right after start, then hourly
Guard.PRUNE_BUCKETS = 1  -- buckets rewritten per step while a retention backlog lasts
Guard.STEP_MS = 100      -- one sighting or retention step at most this often: each works on a whole record file
Guard.STARVE_MS = 1000   -- ... and at least this often on a server that never has time to spare

-- "full.Type*n,..." of a capsule's whole cargo (container and cargo store, any depth), for logs and history.
local function listing(capsule)
    local counts = {}
    local function walk(it)
        counts[it:getFullType()] = (counts[it:getFullType()] or 0) + 1
        if instanceof(it, "InventoryContainer") then
            local items = it:getInventory():getItems()
            for i = 0, items:size() - 1 do walk(items:get(i)) end
        end
    end
    for _, it in ipairs(M.cargoItems(capsule)) do walk(it) end
    local parts = {}
    for ft, n in pairs(counts) do parts[#parts + 1] = ft .. "*" .. n end
    return #parts > 0 and table.concat(parts, ",") or "-"
end

-- Puts an empty capsule of the same type where `capsule` is (same container, or the same square) and deletes it with
-- its cargo.
local function replaceWithEmpty(player, capsule)
    local empty = instanceItem((M.typeOf(capsule) or M.TYPES[1]).empty)
    local wo = capsule:getWorldItem()
    if wo and wo:getSquare() then
        local sq = wo:getSquare()
        sq:transmitRemoveItemFromSquare(wo)
        capsule:setWorldItem(nil)
        if empty then sq:AddWorldInventoryItem(empty, 0.5, 0.5, 0) end
        return
    end
    local c = capsule:getContainer()
    if not c then return end
    if player then player:removeFromHands(capsule) end
    c:DoRemoveItem(capsule)
    sendRemoveItemFromContainer(c, capsule)
    if empty then
        c:AddItem(empty)
        sendAddItemToContainer(c, empty)
    end
end

-- The capsule's cargo is a second copy (Store.isStale): swap the capsule for an empty one and record what went.
function Guard.clear(player, capsule, capsuleId, snap, why)
    local items = listing(capsule)
    replaceWithEmpty(player, capsule)
    Store.event(capsuleId, snap, "CLEARED", player, { why = why, items = items })
end

-- A stale record seen with its capsule. An unpack the world save does not know yet (no ModData mark: the world went
-- back to an older save, by a crash or a rollback) clears only when its spawned car is loaded here; otherwise the
-- car may have gone back with the world and the cargo is the only copy: an admin checks (Store.suspect).
-- Returns true when the capsule was cleared.
function Guard.stale(player, capsule, capsuleId, snap, why)
    if snap.state == "UNPACKED" and not Store.marked(capsuleId) then
        if not Store.findRecorded(snap) then
            Store.suspect(capsuleId, snap, player)
            return false
        end
        Store.mark(capsuleId)
    end
    Guard.clear(player, capsule, capsuleId, snap, why)
    return true
end

-- Ids of every item in `list` (a Lua array) and inside it, any depth.
local function idsIn(list, set)
    for _, it in ipairs(list) do
        set[it:getID()] = true
        if instanceof(it, "InventoryContainer") then
            local items, kids = it:getInventory():getItems(), {}
            for i = 0, items:size() - 1 do kids[#kids + 1] = items:get(i) end
            idsIn(kids, set)
        end
    end
    return set
end

-- True when `item` holds the capsule (any depth), as when the capsule went into a bag taken out of it. Putting such an
-- item back would nest the capsule inside itself: 42.22 refuses that AddItem (ItemContainer.chainContainsContainingItem)
-- after the Remove below has run, so both would vanish; 42.21 made the loop.
local function holds(item, capsule)
    local c = capsule:getContainer()
    while c do
        local holder = c:getContainingItem()
        if holder == item then return true end
        c = holder and holder:getContainer()
    end
    return false
end

local reported = {} -- "capsuleId:itemId" -> true: cargo that left and could not be put back, logged once per run

-- Puts sealed cargo the player took out back into the capsule (top level). Equipped, worn or attached items, items
-- holding the capsule and items the player does not carry are only logged.
local function lock(player, capsule, capsuleId, sealed)
    if not sealed or #sealed == 0 then return end
    local here = idsIn(M.cargoItems(capsule), {})
    local inv, box = player:getInventory(), capsule:getInventory()
    local back, gone = {}, {}
    local snap
    for _, itemId in ipairs(sealed) do
        if not here[itemId] then
            snap = snap or Store.read(capsuleId) -- before anything moves: the status may come from a damaged bucket
            if not snap then return end
            local item = inv:getItemWithIDRecursiv(itemId)
            local stuck = item and ((player:isEquipped(item) or player:isAttachedItem(item)) and "#equipped#"
                or holds(item, capsule) and "#holds#")
            if item and M.inCapsule(item) then
                -- already back: it came inside a bag that was put back above (sealed lists bags before contents)
            elseif item and not stuck then
                local from = item:getContainer()
                from:Remove(item)
                sendRemoveItemFromContainer(from, item)
                box:AddItem(item)
                sendAddItemToContainer(box, item)
                back[#back + 1] = item:getFullType() .. "#" .. itemId
                idsIn({ item }, here)
            elseif not reported[capsuleId .. ":" .. itemId] then
                reported[capsuleId .. ":" .. itemId] = true
                gone[#gone + 1] = (item and (item:getFullType() .. stuck) or "#") .. itemId
            end
        end
    end
    if #back > 0 then Store.event(capsuleId, snap, "CARGO_LOCK", player, { why = "returned", items = table.concat(back, ",") }) end
    if #gone > 0 then Store.event(capsuleId, snap, "CARGO_LOCK", player, { why = "missing", items = table.concat(gone, ",") }) end
end

-- Taking out is allowed: drop what left from the record. sealed keeps the ids still inside (any depth), manifest is
-- counted again from the top level like Snapshot.capture; the history names what left (fullType when the player
-- carries it, "#id" when it went elsewhere).
local function sync(player, capsule, capsuleId, sealed)
    if not sealed or #sealed == 0 then return end
    local cargo = M.cargoItems(capsule)
    local here = idsIn(cargo, {})
    local kept, taken = {}, {}
    for _, itemId in ipairs(sealed) do
        if here[itemId] then
            kept[#kept + 1] = itemId
        else
            local item = player:getInventory():getItemWithIDRecursiv(itemId)
            local name = item and item:getFullType() or ("#" .. itemId)
            taken[name] = (taken[name] or 0) + 1
        end
    end
    if #kept == #sealed then return end
    local snap = Store.read(capsuleId)
    if not snap then return end
    local manifest = {}
    for _, it in ipairs(cargo) do manifest[it:getFullType()] = (manifest[it:getFullType()] or 0) + 1 end
    local parts = {}
    for name, n in pairs(taken) do parts[#parts + 1] = name .. "*" .. n end
    snap.sealed, snap.manifest = kept, manifest
    Store.event(capsuleId, snap, "CARGO_TAKEN", player, { items = table.concat(parts, ",") })
end

-- What moving cargo in or out changes, read without touching each item: how many items the capsule's container holds
-- at any depth (one size() per container; the engine's recursive search finds the bags) and what they weigh (summed
-- by the engine, ItemContainer.getContentsWeight). A swap of equal count and weight shows only at the FULL_MS walk.
local function fingerprint(capsule)
    local box = capsule:getInventory()
    local n, bags = box:getItems():size(), box:getAllCategoryRecurse("Container", ArrayList.new())
    for i = 0, bags:size() - 1 do n = n + bags:get(i):getInventory():getItems():size() end
    return n .. "/" .. tostring(box:getContentsWeight())
end

-- capsuleId -> { sign, sealed = #sealed, walked = ms }: what the capsule's last walk saw. Kept here, not on the cached
-- status, which every read of the record replaces. ponytail: one small entry per capsule walked this run, never
-- pruned; prune them with the record if a server ever walks millions.
local marks = {}

local wanted, queued = {}, {} -- capsules a pass met but had no time to read, in turn; id -> true while waiting
local passAgain = false       -- a pass left a stale or traded capsule for the next tick
local lastRewrite = 0         -- ms when a pass last took one of those

-- Whether a pass may look at this capsule now. One whose record is not read yet waits its turn once the tick is used up.
local function ready(capsuleId)
    if Store.known(capsuleId) or Store.spare() then return true end
    if not queued[capsuleId] then
        queued[capsuleId] = true
        wanted[#wanted + 1] = capsuleId
    end
    return false
end

-- Reads the waiting records while the tick has time, always at least one. The pass after the last one checks them.
local function readWanted()
    if #wanted == 0 then return end
    local read = false
    while #wanted > 0 and (Store.spare() or not read) do
        local id = table.remove(wanted, 1)
        queued[id] = nil
        read = read or not Store.known(id)
        Store.status(id)
    end
    if #wanted == 0 then passAgain = true end
end

-- One loaded capsule seen by a pass (`ground`: next to the player, not on them): clear it when stale, otherwise keep
-- its cargo inside, or follow what was taken when the server lets cargo out. A capsule out of an Economy trade ends that
-- trade, and a Vehicle Manager claim that goes with it moves once its buyer holds it (Trade.landed). A light record's
-- cargo store is never walked (no vanilla transfer reaches it). Other cargo is walked when its fingerprint or its sealed
-- count differs from the last walk's (sync drops what was taken from sealed), or FULL_MS after that walk. A capsule's
-- first walk starts its clock at an offset of its own (its id), so capsules seen together walk apart later.
function Guard.check(player, capsule, ground)
    local capsuleId = capsule:getID()
    local st = Store.status(capsuleId)
    if not st then return end
    -- these read and rewrite whole record files: the rest of them next tick, but one every STARVE_MS however busy it is
    if Store.isStale(st) or st.trade or st.vmN ~= nil then
        local now = getTimestampMs()
        if not Store.spare() and now - lastRewrite < Guard.STARVE_MS then
            passAgain = true
            return
        end
        lastRewrite = now
    end
    if Store.isStale(st) then
        local snap = Store.read(capsuleId)
        if snap and Store.isStale(snap) then Guard.stale(player, capsule, capsuleId, snap, "scan") end
        return
    end
    -- unwritten, or a claim waiting on VM: retried next pass
    if M.Trade and not M.Trade.landed(capsule, player, ground and "ground" or "inv") then return end
    if st.light or not st.sealed or #st.sealed == 0 then return end
    local sign, now, mark = fingerprint(capsule), getTimestampMs(), marks[capsuleId]
    if mark and mark.sign == sign and mark.sealed == #st.sealed and now - mark.walked < Guard.FULL_MS then return end
    if M.Rules.cargoOpen(st) then
        sync(player, capsule, capsuleId, st.sealed)
    else
        lock(player, capsule, capsuleId, st.sealed)
    end
    local cur = Store.status(capsuleId) -- lock may have put cargo back, sync rewritten the record
    marks[capsuleId] = { sign = fingerprint(capsule), sealed = cur and cur.sealed and #cur.sealed or 0,
        walked = mark and now or now - math.abs(capsuleId) % Guard.FULL_MS }
end

local function groundCapsules(player, out)
    local cell, r = getCell(), Guard.GROUND_RANGE
    local px, py, pz = math.floor(player:getX()), math.floor(player:getY()), math.floor(player:getZ())
    for dx = -r, r do
        for dy = -r, r do
            local sq = cell:getGridSquare(px + dx, py + dy, pz)
            local objs = sq and sq:getWorldObjects()
            for i = 0, (objs and objs:size() or 0) - 1 do
                local it = objs:get(i):getItem()
                if it and M.isLoaded(it) then out[#out + 1] = it end
            end
        end
    end
    return out
end

-- Every loaded capsule on the player (any depth) and on the ground around them: checked, and its sighting noted
-- (where the admin panel's "go to the last sighting" leads).
function Guard.pass(player)
    local px, py, pz = math.floor(player:getX()), math.floor(player:getY()), math.floor(player:getZ())
    local held = { where = "player", by = player:getUsername(), x = px, y = py, z = pz }
    -- one recursive engine search for the player's containers: loaded capsules and spheres are containers
    local found = player:getInventory():getAllCategoryRecurse("Container", ArrayList.new())
    for i = 0, found:size() - 1 do
        local capsule = found:get(i)
        if M.isLoaded(capsule) and ready(capsule:getID()) then
            Guard.check(player, capsule, false)
            Store.seen(capsule:getID(), held)
        end
    end
    for _, capsule in ipairs(groundCapsules(player, {})) do
        if ready(capsule:getID()) then
            Guard.check(player, capsule, true)
            local sq = capsule:getWorldItem() and capsule:getWorldItem():getSquare()
            if sq then Store.seen(capsule:getID(), { where = "ground", x = sq:getX(), y = sq:getY(), z = sq:getZ() }) end
        end
    end
end

local function players()
    local out = {}
    if isServer() then
        local online = getOnlinePlayers()
        for i = 0, (online and online:size() or 0) - 1 do out[#out + 1] = online:get(i) end
    else
        for i = 0, getNumActivePlayers() - 1 do
            local p = getSpecificPlayer(i)
            if p then out[#out + 1] = p end
        end
    end
    return out
end

local function retentionDays()
    local d = math.floor(tonumber(M.Rules.sandbox().RecordRetentionDays) or 30)
    return math.max(1, math.min(90, d))
end

local nextPass, nextPrune, lastStep = 0, nil, 0

local function work(now)
    local Index, Query = M.Index, M.Query -- loaded with the other server files, after this one
    if not nextPrune then
        nextPrune = now
        -- at the start, not when the first player waits for it (about 0.5 s for 4000 records)
        if Index then pcall(Index.load) end
    end
    Store.settleDue(now)
    if Query then Query.drain() end -- first: somebody is looking at these capsules
    if now >= nextPass or passAgain then
        nextPass, passAgain = now + Guard.PASS_MS, false
        for _, p in ipairs(players()) do
            local ok, err = pcall(Guard.pass, p)
            if not ok then M.log("guard pass failed: " .. tostring(err)) end
        end
    end
    readWanted()
    if now - lastStep < (Store.spare() and Guard.STEP_MS or Guard.STARVE_MS) then return end
    lastStep = now
    if Store.writeSighting() then return end
    -- retention: not while a capsule is unread or unchecked, a stale one may still be the only copy (Guard.stale)
    if Index and now >= nextPrune and #wanted == 0 and not passAgain then
        local ok, done = pcall(Index.prune, now, retentionDays(), Guard.PRUNE_BUCKETS)
        if not ok then M.log("record retention failed: " .. tostring(done)) end
        if not ok or done then nextPrune = now + Guard.PRUNE_MS end
    end
end

function Guard.tick()
    local ok, err = pcall(work, getTimestampMs())
    Store.tickDone()
    if not ok then M.log("guard tick failed: " .. tostring(err)) end
end
Events.OnTickEvenPaused.Add(Guard.tick)

return Guard
