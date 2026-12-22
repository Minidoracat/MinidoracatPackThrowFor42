-- Pack & Throw: server guards over loaded capsules, driven by one OnTickEvenPaused handler.
--   * Store.settleDue every tick (every other one while commands use the ticks up). OnTick stops on an empty
--     dedicated server with PauseEmpty; OnTickEvenPaused fires at the top of IngameState.updateInternal, before the
--     pause check (IngameState.java:1347 vs 1517-1520).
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
--   * Record retention (Index.prune) right after start, then every PRUNE_MS: one bucket in the very tick a pass was
--     listed, and never a record whose capsule that pass met. A stale record nobody has judged yet may be the only copy.
--   * Record files are read and written on the server's one thread, so this is spread: a pass is a list of jobs, one per
--     player and capsule, done in order over as many ticks as they need (Store.spare); the next pass is listed when the
--     list is empty. A player joining with 63 capsules in 53 record files used to stop the server for 2-3 s.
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

local jobs, done = {}, 0 -- the pass being done: { id, player, capsule, ground } in order, and how many are done
-- capsuleId -> the pass in which its check failed or its record could not be written. The next pass asks again, wherever
-- the capsule is by then, and retention leaves its record alone.
local doubt, pass = {}, 0
Guard.doubt = doubt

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
    if not Store.suspect(capsuleId, snap, player) then doubt[capsuleId] = pass end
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
-- holding the capsule and items the player does not carry are only logged.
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
                snap = snap or Store.read(capsuleId) -- before anything moves: the status may come from a damaged bucket
                if not snap then return end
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
-- carries it, "#id" when it went elsewhere). Moves nothing. Returns false when the record could not be written.
function Guard.sync(player, capsule, capsuleId, sealed)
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
    if #kept == #sealed then return true end
    local snap = Store.read(capsuleId)
    if not snap then return false end
    local manifest = {}
    for _, it in ipairs(cargo) do manifest[it:getFullType()] = (manifest[it:getFullType()] or 0) + 1 end
    local parts = {}
    for name, n in pairs(taken) do parts[#parts + 1] = name .. "*" .. n end
    snap.sealed, snap.manifest = kept, manifest
    return Store.event(capsuleId, snap, "CARGO_TAKEN", player, { items = table.concat(parts, ",") }) == true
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
    if Store.isStale(st) then
        local snap = Store.read(capsuleId)
        if snap and Store.isStale(snap) then Guard.stale(player, capsule, capsuleId, snap, "scan") end
        return
    end
    if M.Trade then
        local ended, why = M.Trade.landed(capsule, player, ground and "ground" or "inv")
        if why == "WRITE_FAILED" then doubt[capsuleId] = pass end
        if not ended then return end -- unwritten, or a claim waiting on VM: retried next pass
    end
    if st.light or not st.sealed or #st.sealed == 0 then return end
    local sign, now, mark = fingerprint(capsule), getTimestampMs(), marks[capsuleId]
    if mark and mark.sign == sign and mark.sealed == #st.sealed and now - mark.walked < Guard.FULL_MS then return end
    if not M.Rules.cargoOpen(st) then
        lock(player, capsule, capsuleId, st.sealed)
    elseif not Guard.sync(player, capsule, capsuleId, st.sealed) then
        doubt[capsuleId] = pass
        return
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

-- Adds a job to `list` for every loaded capsule on the player (any depth) and on the ground around them.
function Guard.jobs(player, list)
    -- one recursive engine search for the player's containers: loaded capsules and spheres are containers
    local found = player:getInventory():getAllCategoryRecurse("Container", ArrayList.new())
    for i = 0, found:size() - 1 do
        local capsule = found:get(i)
        if M.isLoaded(capsule) then list[#list + 1] = { id = capsule:getID(), player = player, capsule = capsule } end
    end
    for _, capsule in ipairs(groundCapsules(player, {})) do
        list[#list + 1] = { id = capsule:getID(), player = player, capsule = capsule, ground = true }
    end
    return list
end

-- The sighting (Store.seen) of a job's capsule where the pass met it, on the player or on the ground; nil when it is
-- there no more. Not M.carries: that follows a bag's old owner and stops at 16 bags, the search above does neither.
local function met(job)
    local player, capsule = job.player, job.capsule
    if job.ground then
        -- a capsule deleted from the map, or whose chunk was unloaded, keeps both links (IsoChunk.java:3282-3298 leaves
        -- even the old square's list): it is there when it lies on the square loaded at that place now
        local wo = capsule:getWorldItem()
        local sq = wo and wo:getSquare()
        if not sq or wo:getWorldObjectIndex() < 0 then return nil end
        local at = { where = "ground", x = sq:getX(), y = sq:getY(), z = sq:getZ() }
        return getCell():getGridSquare(at.x, at.y, at.z) == sq and at or nil
    end
    local inv, c = player:getInventory(), capsule:getContainer()
    while c and c ~= inv do
        local holder = c:getContainingItem()
        c = holder and holder:getContainer()
    end
    return c and { where = "player", by = player:getUsername(), x = math.floor(player:getX()),
        y = math.floor(player:getY()), z = math.floor(player:getZ()) }
end

-- Checks the job's capsule and notes its sighting (where the admin panel's "go to the last sighting" leads). When it
-- moved on, or its player left (`there` = false), before its turn came, the record alone is judged: nobody else may look
-- at that capsule before retention does. A record that failed in this pass is left for the next one: a capsule on the
-- ground has a job for each player around it.
function Guard.run(job, there)
    local id = job.id
    if doubt[id] == pass then return end
    doubt[id] = nil
    if there and met(job) then
        Guard.check(job.player, job.capsule, job.ground)
        local at = met(job) -- nil once it was cleared
        if at then Store.seen(id, at) end
        return
    end
    local st = Store.status(id)
    local snap = st and Store.isStale(st) and Store.read(id)
    if snap and Store.isStale(snap) then secondCopy(job.player, id, snap) end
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

-- The next pass: its jobs, the ids it met (retention leaves those records alone), and whether every player was searched.
local function listPass()
    local list, held, complete = {}, {}, true
    pass = pass + 1
    for _, p in ipairs(players()) do
        local ok, err = pcall(Guard.jobs, p, list)
        if not ok then
            complete = false
            M.log("guard pass failed: " .. tostring(err))
        end
    end
    for _, job in ipairs(list) do held[job.id] = true end
    for id in pairs(doubt) do
        if not held[id] then
            held[id] = true
            list[#list + 1] = { id = id }
        end
    end
    return list, held, complete
end

-- Does the pass's jobs in order while the tick has time, and in any case up to the first that works on a record file.
-- Walking cargo is no record work but takes time as well: BUDGET_MS by the clock ends the turn too.
-- fresh: the pass was listed in this tick. Returns whether that was enough for this tick.
local function runJobs(fresh)
    local start, before, player, there = getTimestampMs(), Store.spent(), nil, false
    while done < #jobs and (Store.spare() or Store.spent() == before) and getTimestampMs() - start < Store.BUDGET_MS do
        done = done + 1
        local job = jobs[done]
        if job.player ~= player then
            player = job.player
            there = player ~= nil and (fresh or M.isOnline(player))
        end
        local ok, err = pcall(Guard.run, job, there)
        if not ok then
            doubt[job.id] = pass
            M.log("guard check of capsule " .. tostring(job.id) .. " failed: " .. tostring(err))
        end
    end
    if done == #jobs then jobs, done = {}, 0 end
    return Store.spent() > before or getTimestampMs() - start >= Store.BUDGET_MS
end

-- gave: the last tick's work was no job though there was no time for one as well. This tick is the pass's turn.
local nextPass, nextPrune, lastStep, gave = 0, nil, 0, false

local function work(now)
    local Index, Query = M.Index, M.Query -- loaded with the other server files, after this one
    if not nextPrune then
        nextPrune = now
        -- at the start, not when the first player waits for it (about 0.5 s for 4000 records)
        local ok, err = pcall(function() if Index then Index.load() end end)
        if not ok then M.log("index load failed: " .. tostring(err)) end
    end
    -- commands may have used up this tick already: then a record that is due and the pass take turns, one a tick
    local busy, passTurn = not Store.spare(), gave
    gave = false
    if not (busy and passTurn) and Store.settleDue(now) and busy then
        gave = true
        return
    end
    if Query then Query.drain() end -- first: somebody is looking at these capsules
    local fresh = #jobs == 0 and now >= nextPass
    if fresh then
        local held, complete
        nextPass = now + Guard.PASS_MS
        jobs, held, complete = listPass()
        if Index and complete and now >= nextPrune then
            local ok, over = pcall(Index.prune, now, retentionDays(), Guard.PRUNE_BUCKETS, held)
            if not ok then M.log("record retention failed: " .. tostring(over)) end
            if not ok or over then nextPrune = now + Guard.PRUNE_MS end
            return -- one bucket is enough for a tick: the jobs start in the next
        end
    end
    local since = now < lastStep and Guard.STARVE_MS or now - lastStep
    -- jobs that work on a file in every tick never leave time for a sighting: once in STARVE_MS it takes their place,
    -- never in two ticks in a row (a server may be slower than one tick in STARVE_MS)
    if not passTurn and since >= Guard.STARVE_MS and Store.writeSighting() then
        lastStep, gave = now, true
        return
    end
    if runJobs(fresh) or since < Guard.STEP_MS or not Store.spare() then return end
    if Store.writeSighting() then lastStep = now end
end

function Guard.tick()
    local ok, err = pcall(work, getTimestampMs())
    Store.tickDone()
    if not ok then M.log("guard tick failed: " .. tostring(err)) end
end
Events.OnTickEvenPaused.Add(Guard.tick)

return Guard
