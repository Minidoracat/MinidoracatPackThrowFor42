-- Pack & Throw: capsule summaries for the tooltip and the 3D preview (server authority).
-- The capsule item only carries its id; the vehicle, its condition and the cargo list come from its record (Store).
-- Replies are raw data (script, parts, manifest, history times): the client words them in the player's language.
-- A regular player may only ask about capsules on them or within LOOK_RANGE (ground, containers, vehicle parts);
-- admins (Capability.ManipulateVehicle) about any. When a record is written every client drops its cached copy.
if isClient() then return end
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/Animal"
require "MinidoracatPackThrow/Rules"
require "MinidoracatPackThrow/Store"
local M = MinidoracatPackThrow
local Store = M.Store
local Query = {}
M.Query = Query

Query.MAX_IDS = 20       -- ids per request
Query.QUEUE_MAX = 80     -- ids per player waiting for an answer; more are dropped (the client asks again)
Query.LOOK_RANGE = 3     -- squares around the player (the loot window shows containers within ~1-2)
Query.MIN_GAP_MS = 100   -- per player; faster requests are dropped (the client retries what it still needs)

local function inContainer(c, capsuleId)
    return c ~= nil and c:getItemWithIDRecursiv(capsuleId) ~= nil
end

-- Where the capsule is when it is on the player or near enough to hover in the loot window, as a sighting for
-- Store.seen: { where = "player" | "ground" | "container" | "vehicle", by, x, y, z }; nil when it is not.
function Query.near(player, capsuleId)
    local px, py, pz = math.floor(player:getX()), math.floor(player:getY()), math.floor(player:getZ())
    if inContainer(player:getInventory(), capsuleId) then
        return { where = "player", by = player:getUsername(), x = px, y = py, z = pz }
    end
    local cell, r = getCell(), Query.LOOK_RANGE
    for dx = -r, r do
        for dy = -r, r do
            local sq = cell:getGridSquare(px + dx, py + dy, pz)
            if sq then
                local at = { x = px + dx, y = py + dy, z = pz }
                local wobs = sq:getWorldObjects()
                for i = 0, wobs:size() - 1 do
                    local it = wobs:get(i):getItem()
                    if it and it:getID() == capsuleId then at.where = "ground"; return at end
                    if it and instanceof(it, "InventoryContainer") and inContainer(it:getInventory(), capsuleId) then
                        at.where = "container"
                        return at
                    end
                end
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    for k = 0, o:getContainerCount() - 1 do
                        if inContainer(o:getContainerByIndex(k), capsuleId) then at.where = "container"; return at end
                    end
                end
                local v = sq:getVehicleContainer()
                if v then
                    for k = 0, v:getPartCount() - 1 do
                        if inContainer(v:getPartByIndex(k):getItemContainer(), capsuleId) then at.where = "vehicle"; return at end
                    end
                end
            end
        end
    end
    return nil
end

-- Compact snapshot for display. parts: { id, c = condition, i = item, ic = item condition, u = uses, a = amount,
-- m = item's own capacity (absent: packed by 0.5.29 or earlier) }.
-- An animal record (kind "animal") carries `animal` (Animal.view) instead of the vehicle fields; pregnancy and
-- fertilization only when `breeding` (the asking player's Husbandry is above 2, the vanilla rule).
function Query.summary(capsuleId, snap, breeding)
    local h = snap.history or {}
    local first, last = h[1] or {}, h[#h] or {}
    local out = {
        ok = true, id = capsuleId, state = snap.state, settled = snap.settled == true,
        uncertain = Store.uncertain(capsuleId, snap), by = snap.packedBy,
        t = first.t, last = { ev = last.ev, t = last.t, by = last.by },
    }
    if snap.kind == "animal" then
        out.kind, out.animal = "animal", M.Animal.view(snap.animal, breeding)
        return out
    end
    local parts = {}
    for id, ps in pairs(snap.parts or {}) do
        parts[#parts + 1] = { id = id, c = ps.cond, i = ps.item, ic = ps.icond, u = ps.uses, a = ps.amount, m = ps.max }
    end
    local manifest = {}
    for ft, n in pairs(snap.manifest or {}) do manifest[#manifest + 1] = { ft = ft, n = n } end
    out.script, out.name, out.skin, out.parts, out.manifest = snap.script, snap.name, snap.skin, parts, manifest
    return out
end

-- Vanilla shows (and sends) an animal's pregnancy only to Husbandry > 2 (NetworkPlayerAI.java:212-222).
local function breeding(player)
    return Perks ~= nil and player:getPerkLevel(Perks.Husbandry) > 2
end

-- Summary, or { ok = false, id, why = "FAR" | "NO_SNAPSHOT" | "CORRUPT" }. A capsule near the player is a sighting
-- (Store.seen), also when an admin asks.
local function answer(player, id)
    local t0 = getTimestampMs()
    local at = Query.near(player, id)
    Store.spend(t0)
    if not at and not M.isAdmin(player) then return { ok = false, id = id, why = "FAR" } end
    local snap, why = Store.peek(id)
    if not snap then return { ok = false, id = id, why = why } end
    if at then
        Store.seen(id, at)
        -- it may be put away before the next pass lists it: retention has to wait until the record was judged
        if Store.isStale(snap) then M.Guard.doubt[id] = M.Guard.doubt[id] or 0 end
    end
    return Query.summary(id, snap, breeding(player))
end

-- Answers every id at once (SP, one capsule at a time).
function Query.query(player, ids)
    local out = {}
    if type(ids) ~= "table" then return { items = out } end
    for i = 1, math.min(#ids, Query.MAX_IDS) do
        local id = tonumber(ids[i])
        if id then out[#out + 1] = answer(player, id) end
    end
    return { items = out }
end

-- MP: a request joins its player's waiting ids and is answered as far as this tick's record work allows
-- (Store.spare) and at most MAX_IDS, the rest over the next ticks (Guard.tick), one id per player in turn. An answer
-- looks at where the capsule is when it is given, not when it was asked; who left the server gets none.
local asks, turn = {}, {} -- username -> { name, player, ids, has = { id = true }, out }; those with ids left, in turn

function Query.ask(player, ids)
    if type(ids) ~= "table" then return end
    local name = player:getUsername()
    local a = asks[name] or { name = name, ids = {}, has = {} }
    if a.player ~= player then a.player, a.ids, a.has = player, {}, {} end -- back under the same name: asks afresh
    for i = 1, math.min(#ids, Query.MAX_IDS) do
        local id = tonumber(ids[i])
        if id and not a.has[id] and #a.ids < Query.QUEUE_MAX then
            a.has[id] = true
            a.ids[#a.ids + 1] = id
        end
    end
    if not asks[name] and #a.ids > 0 then
        asks[name] = a
        turn[#turn + 1] = a
    end
end

function Query.drain()
    local replies, n = {}, 0
    while #turn > 0 and n < Query.MAX_IDS and Store.spare() do
        local a = table.remove(turn, 1)
        if #a.ids == 0 or not M.isOnline(a.player) then -- no ids: back under the same name, asking for nothing
            a.ids = {}
        else
            n = n + 1
            local id = table.remove(a.ids, 1)
            a.has[id] = nil
            local ok, res = pcall(answer, a.player, id)
            if ok then
                if not a.out then
                    a.out = {}
                    replies[#replies + 1] = a
                end
                a.out[#a.out + 1] = res
            else
                M.log("query failed: " .. tostring(res))
            end
        end
        if #a.ids > 0 then turn[#turn + 1] = a else asks[a.name] = nil end
    end
    for _, a in ipairs(replies) do
        sendServerCommand(a.player, M.MODULE, "query", { items = a.out })
        a.out = nil
    end
end

local lastAsk = {} -- username -> ms
Events.OnClientCommand.Add(function(module, command, player, args)
    if module ~= M.MODULE or command ~= "query" or not player then return end
    local name, now = player:getUsername(), getTimestampMs()
    local prev = lastAsk[name]
    if prev and now >= prev and now - prev < Query.MIN_GAP_MS then return end
    lastAsk[name] = now
    Query.ask(player, type(args) == "table" and args.ids or nil)
    Query.drain()
end)

-- A written record changed what clients may have cached (state, settled). Quiet writes (a sighting) change nothing
-- they show. `open` says whether cargo may be taken out now: the new summary can take a while, and a client goes by the
-- old one until then. SP has no clients to tell: the client cache there is cleared by the same listener through
-- M.QueryChanged (client Info.lua).
Store.listeners[#Store.listeners + 1] = function(capsuleId, snap, written, quiet)
    if not written or quiet then return end
    local open = M.Rules.cargoOpen(snap)
    if isServer() then
        sendServerCommand(M.MODULE, "queryChanged", { id = capsuleId, open = open })
    elseif M.QueryChanged then
        M.QueryChanged(capsuleId, open)
    end
end

return Query
