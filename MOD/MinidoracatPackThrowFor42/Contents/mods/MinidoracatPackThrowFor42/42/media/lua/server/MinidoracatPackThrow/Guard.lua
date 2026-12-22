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
--   * Record retention (Index.prune) right after start, then every PRUNE_MS, and only right after a pass that left no
--     capsule waiting: a stale record nobody has judged yet may be the only copy.
--   * Record files are read and written on the server's one thread, so this is spread: a pass that has used the tick's
--     allowance (Store.spare) leaves the rest of its capsules to the following ticks, in turn (`wanted`). A player
--     joining with 63 capsules in 53 record files used to stop the server for 2-3 s.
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
Guard.PRUNE_BUCKETS = 1  -- buckets rewritten per pass while a retention backlog lasts
Guard.STEP_MS = 100      -- a sighting is written at most this often: each works on a whole record file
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

-- Capsules a pass met but had no time for, in turn, and what each waits for (queued): "read" (its record was not read
-- yet) or "work" (its bucket has to be rewritten).
local wanted, queued = {}, {}
local granted           -- the capsule whose turn it is: the next pass does its work, however busy the tick is
local passAgain = false -- that pass comes on the next tick

local function wait(capsuleId, what)
    if not queued[capsuleId] then wanted[#wanted + 1] = capsuleId end
    if queued[capsuleId] ~= "work" then queued[capsuleId] = what end
    return false
end

-- Whether a pass may look at this capsule now.
local function ready(capsuleId)
    return Store.known(capsuleId) or Store.spare() or wait(capsuleId, "read")
end

-- Whether a check may read and rewrite this capsule's bucket now: one capsule a pass once some have to wait.
local function turn(capsuleId)
    if granted == capsuleId or (not granted and Store.spare()) then return true end
    return wait(capsuleId, "work")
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

-- Whether a stale record's cargo is a second copy. An unpack the world save does not know yet (no ModData mark: the
-- world went back to an older save, by a crash or a rollback) is one only when its spawned car is loaded here;
-- otherwise the car may have gone back with the world and the cargo is the only copy: an admin checks (Store.suspect).
local function secondCopy(player, capsuleId, snap)
    if snap.state ~= "UNPACKED" or Store.marked(capsuleId) then return true end
    if Store.findRecorded(snap) then
        Store.mark(capsuleId)
        return true
    end
    if not Store.suspect(capsuleId, snap, player) then wait(capsuleId, "work") end -- not written: retention holds off
    return false
end

-- A stale record seen with its capsule. Returns true when the capsule was cleared.
function Guard.stale(player, capsule, capsuleId, snap, why)
    if not secondCopy(player, capsuleId, snap) then return false end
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
-- holding the capsule and items the player does not carry are only logged. False when that has to wait (turn).
local function lock(player, capsule, capsuleId, sealed)
    local here = idsIn(M.cargoItems(capsule), {})
    local inv, box = player:getInventory(), capsule:getInventory()
    local back, gone = {}, {}
    local snap
    for _, itemId in ipairs(sealed) do
        if not here[itemId] then
            local item = inv:getItemWithIDRecursiv(itemId)
            local stuck = item and ((player:isEquipped(item) or player:isAttachedItem(item)) and "#equipped#"
                or holds(item, capsule) and "#holds#")
            local loose = item and not stuck
            if item and M.inCapsule(item) then
                -- already back: it came inside a bag that was put back above (sealed lists bags before contents)
            elseif loose or not reported[capsuleId .. ":" .. itemId] then
                if not snap then -- before anything moves: the status may come from a damaged bucket
                    if not turn(capsuleId) then return false end
                    snap = Store.read(capsuleId)
                    if not snap then return end
                end
                if loose then
                    local from = item:getContainer()
                    from:Remove(item)
                    sendRemoveItemFromContainer(from, item)
                    box:AddItem(item)
                    sendAddItemToContainer(box, item)
                    back[#back + 1] = item:getFullType() .. "#" .. itemId
                    idsIn({ item }, here)
                else
                    reported[capsuleId .. ":" .. itemId] = true
                    gone[#gone + 1] = (item and (item:getFullType() .. stuck) or "#") .. itemId
                end
            end
        end
    end
    if #back > 0 then Store.event(capsuleId, snap, "CARGO_LOCK", player, { why = "returned", items = table.concat(back, ",") }) end
    if #gone > 0 then Store.event(capsuleId, snap, "CARGO_LOCK", player, { why = "missing", items = table.concat(gone, ",") }) end
end

-- Taking out is allowed: drop what left from the record. sealed keeps the ids still inside (any depth), manifest is
-- counted again from the top level like Snapshot.capture; the history names what left (fullType when the player
-- carries it, "#id" when it went elsewhere). False when that has to wait (turn).
local function sync(player, capsule, capsuleId, sealed)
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
    if not turn(capsuleId) then return false end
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

-- Reads the waiting records while the tick has time, always at least one, up to the first that needs work: the next
-- pass does that. A stale record is judged here, since its capsule may have left the pass's sight while it waited.
local function takeTurns()
    local taken = false
    while #wanted > 0 and not granted and (Store.spare() or not taken) do
        taken = true
        local id = table.remove(wanted, 1)
        local work = queued[id] == "work"
        queued[id] = nil
        local st = Store.status(id)
        if st and Store.isStale(st) then
            work = true
            local snap = Store.read(id)
            if snap and Store.isStale(snap) then secondCopy(nil, id, snap) end
        end
        if work then granted = id end
    end
    if taken and (granted or #wanted == 0) then passAgain = true end
end

-- One loaded capsule seen by a pass (`ground`: next to the player, not on them): clear it when stale, otherwise keep
-- its cargo inside, or follow what was taken when the server lets cargo out. A capsule out of an Economy trade ends that
-- trade, and a Vehicle Manager claim that goes with it moves once its buyer holds it (Trade.landed). A light record's
-- cargo store is never walked (no vanilla transfer reaches it). Other cargo is walked when its fingerprint or its sealed
-- count differs from the last walk's (sync drops what was taken from sealed), or FULL_MS after that walk. A capsule's
-- first walk starts its clock at an offset of its own (its id), so capsules seen together walk apart later. What has
-- to rewrite the record waits for its turn.
function Guard.check(player, capsule, ground)
    local capsuleId = capsule:getID()
    local st = Store.status(capsuleId)
    if not st then return end
    if Store.isStale(st) then
        if not turn(capsuleId) then return end
        local snap = Store.read(capsuleId)
        if snap and Store.isStale(snap) then Guard.stale(player, capsule, capsuleId, snap, "scan") end
        return
    end
    local Trade, scan = M.Trade, ground and "ground" or "inv"
    if Trade and Trade.due(capsule, player, scan) then
        -- not written, or a claim waiting on VM: retried next pass
        if not turn(capsuleId) or not Trade.landed(capsule, player, scan) then return end
    end
    if st.light or not st.sealed or #st.sealed == 0 then return end
    local sign, now, mark = fingerprint(capsule), getTimestampMs(), marks[capsuleId]
    if mark and mark.sign == sign and mark.sealed == #st.sealed and now - mark.walked < Guard.FULL_MS then return end
    if (M.Rules.cargoOpen(st) and sync or lock)(player, capsule, capsuleId, st.sealed) == false then return end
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
        local ok, err = pcall(function() if Index then Index.load() end end)
        if not ok then M.log("index load failed: " .. tostring(err)) end
    end
    Store.settleDue(now)
    if Query then Query.drain() end -- first: somebody is looking at these capsules
    local swept = false
    if now >= nextPass or passAgain then
        nextPass, passAgain, swept = now + Guard.PASS_MS, false, true
        for _, p in ipairs(players()) do
            local ok, err = pcall(Guard.pass, p)
            if not ok then
                swept = false
                M.log("guard pass failed: " .. tostring(err))
            end
        end
        granted = nil
        swept = swept and #wanted == 0
    end
    takeTurns()
    if Index and swept and now >= nextPrune then
        local ok, done = pcall(Index.prune, now, retentionDays(), Guard.PRUNE_BUCKETS)
        if not ok then M.log("record retention failed: " .. tostring(done)) end
        if not ok or done then nextPrune = now + Guard.PRUNE_MS end
    elseif now < lastStep or now - lastStep >= (Store.spare() and Guard.STEP_MS or Guard.STARVE_MS) then
        if Store.writeSighting() then lastStep = now end
    end
end

function Guard.tick()
    local ok, err = pcall(work, getTimestampMs())
    Store.tickDone()
    if not ok then M.log("guard tick failed: " .. tostring(err)) end
end
Events.OnTickEvenPaused.Add(Guard.tick)

return Guard
