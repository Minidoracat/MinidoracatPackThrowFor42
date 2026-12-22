-- Pack & Throw: loaded capsules traded through Minidoracat Economy (market listings, auctions), cargo included.
-- Economy (API rev 6, unique item types) keeps a snapshot of the capsule and builds a new item when it hands it over,
-- which would come back with a new id, away from its record, and empty. Economy keeps only `ext`: the capsule id and
-- what the listing shows (view). The cargo goes into the record (snap.escrow) through Economy's own codec
-- (v1.snapshotItem) when Economy takes the capsule; when Economy hands a new capsule over (rebuilt: before it puts it
-- anywhere) the cargo is rebuilt into it (v1.rebuildItem) and the capsule and every cargo item get their old ids back
-- (InventoryItem.setID, as vanilla does when it swaps a world item: IsoWorldInventoryObject.java:125). The record, its
-- cargo map (part per item id), the sealed list and the duplicate-capsule rules then hold as before. A light record's
-- cargo (sandbox CargoWeight off at packing) goes through the container for the codec and back into the cargo store.
-- The escrowed cargo stays in the record until the next listing or state change: a delivery Economy repeats after a
-- crash rolled the world back gets the same capsule again, and of two copies only one can ever unpack.
if isClient() then return end
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/Store"
require "MinidoracatPackThrow/Query"
require "MinidoracatPackThrow/Condition"
require "MinidoracatPackThrow/Snapshot"
local M = MinidoracatPackThrow
local Store = M.Store
local Trade = {}
M.Trade = Trade

Trade.MAX_CARGO = 300 -- items at any depth (bag contents, keys on a ring, weapon parts): the record carries them

local function economy()
    local e = MinidoracatEconomy
    return e and e.v1
end

-- Minidoracat Vehicle Manager (optional): a car claimed there changes hands with the capsule. Only its owner may
-- offer it (canTransferStored); when the capsule Economy delivered reaches the player it was built for, VM moves the
-- claim to them, or drops it when they have no slot left (transferStored). The claim's witness sits in part modData,
-- which the record keeps (snap.parts[*].modData): VM edits those tables in place, so writing the record keeps the new
-- witness. A VM without these calls cannot move a claim: claimed cars stay off the market (canTrackKeyId tells them
-- apart; a VM older than that cannot, and every car stays off).
local function vehicleManager()
    local vm = MinidoracatVehicleManagerAPI
    return type(vm) == "table" and vm or nil
end

local function vmStored(snap)
    local parts = {}
    for id, ps in pairs(snap.parts or {}) do
        if type(ps) == "table" and type(ps.modData) == "table" then parts[id] = ps.modData end
    end
    return { script = snap.script, keyId = snap.keyId, parts = parts }
end

-- nil plus whether the claim moves with the capsule, or a refusal detail (client Info.refusalText).
local function vmOffer(id, snap, player)
    local vm = vehicleManager()
    if not vm or snap.kind == "animal" then return nil, false end
    if type(vm.canTransferStored) == "function" then
        local ok, allowed, why = pcall(vm.canTransferStored, player, vmStored(snap))
        if not ok then
            M.log("VM_CHECK_ERROR capsule=" .. tostring(id) .. " by=" .. tostring(player and player:getUsername())
                .. " " .. tostring(allowed))
            return { code = "VM_BLOCKED", why = "ERROR" }
        end
        if allowed then return nil, why ~= "UNCLAIMED" end
        if why == "NOT_OWNER" then return { code = "VM_OWNER" } end
        return { code = "VM_BLOCKED", why = tostring(why) }
    end
    if type(vm.canTrackKeyId) == "function" then
        local ok, allowed, why = pcall(vm.canTrackKeyId, player, snap.keyId, snap.script)
        if ok and allowed and why == "UNCLAIMED" then return nil, false end
    end
    return { code = "VM_OLD" }
end

-- VM moves the claim to `player`, the one Economy delivered the capsule to: a buyer, or the seller getting it back
-- (SAME_OWNER). Returns the note for the record, the message for the player (nil: none), VM's final result (nil: not
-- moved yet; for a buyer it is tried again when they unpack or offer it, the seller owns it already), VM's reason, and
-- whether VM is installed at all (without it nobody can move the claim: that counts as final).
local function handOver(id, snap, e, player, first)
    local vm, result, why = vehicleManager(), nil, nil
    if not vm then return "vm=KEPT NO_VM", nil, nil, nil, false end
    if type(vm.transferStored) ~= "function" then
        why = "NO_API"
    else
        local ok, r, w = pcall(vm.transferStored, vmStored(snap), player, { mod = M.MOD_ID })
        if ok then
            result, why = r, w
        else
            M.log("VM_TRANSFER_ERROR capsule=" .. tostring(id) .. " " .. tostring(r))
            why = "ERROR"
        end
    end
    local msg
    if result == "TRANSFERRED" or result == "RELEASED" or (result == nil and first and player:getUsername() ~= e.by) then
        msg = { result = result or "KEPT", why = why and tostring(why), script = snap.script }
    end
    return "vm=" .. tostring(result or "KEPT") .. (why and (" " .. tostring(why)) or ""), msg, result, why, true
end

-- Claims VM already moved whose record could not be written; Trade.flush writes the new witness first thing next time.
-- VM answers the same old witness and recipient again with the same TRANSFERRED (its stored replay), but a RELEASED
-- only replays as UNCLAIMED and an admin restore needs the new witness, so it is kept here meanwhile. Lost on a
-- restart (VM_HANDOFF_UNSAVED in the log names it): the record still holds escrow.vm, so the next landing asks again.
local unsaved = {}

-- Economy's copy of a capsule carries the stamp of the delivery it was built for (Trade.rebuilt; escrow.last.n): only a
-- capsule Economy actually handed over has it, a try it dropped never reaches anyone, and older copies carry older
-- stamps. Random, so a client that rewrites its item's modData cannot make it up; it only ever matches the record.
local STAMP = "MinidoracatPackThrowTrade"

local function stampOf(item)
    return item:getModData()[STAMP]
end

-- Writes an unsaved claim's new witness into the record as it is now. false while the record cannot be read or
-- written; a record gone or no longer packed drops it (logged).
function Trade.flush(id, player)
    local p = unsaved[id]
    if not p then return true end
    local snap, why = Store.read(id)
    if not snap and why ~= "NO_SNAPSHOT" then return false end
    if not (snap and snap.state == "PACKED" and type(snap.escrow) == "table") then
        unsaved[id] = nil
        M.log("VM_HANDOFF_DROPPED capsule=" .. tostring(id) .. " state=" .. tostring(snap and snap.state))
        return true
    end
    for pid, md in pairs(p.parts) do
        local ps = type(snap.parts) == "table" and snap.parts[pid]
        if type(ps) == "table" then ps.modData = md end
    end
    snap.escrow.vm, snap.escrow.active = nil, nil
    if not Store.event(id, snap, p.ev, nil, p.info) then return false end
    unsaved[id] = nil
    if p.msg and player and player:getUsername() == p.to then M.Play.send(player, "vmHandoff", p.msg) end
    return true
end

-- What an item holds, as a Java list, and how it holds it: a bag's container, or a key ring's keys (KeyRing.java:36,
-- not an ItemContainer). nil for anything else.
local function inner(it)
    if instanceof(it, "InventoryContainer") then return it:getInventory():getItems(), "bag" end
    local keys = it.getKeys and it:getKeys()
    if keys then return keys, "keys" end
    return nil
end

local function weaponParts(it)
    local parts = it.getAllWeaponParts and it:getAllWeaponParts()
    return parts and parts:size() > 0 and parts or nil
end

-- The capsule Economy handed over is in the world again: Guard sees it (scan "inv" on a player, "ground" next to one),
-- or someone unpacks it or offers it again (scan nil). Any of these ends the trade. A Vehicle Manager claim offered with
-- it (escrow.vm = true) moves only once the player Economy delivered it to has it, told by the delivery stamp: never
-- from the ground, never for a copy (a rollback leaves one with the seller) or a try Economy dropped. When VM cannot
-- move it to a buyer yet, escrow.vm names the buyer: VM is asked again each time they unpack or offer it, and until
-- then nobody unpacks or offers the capsule (back with the seller there is nothing to move). Returns true, or false
-- plus why: WRITE_FAILED (the record could not be written; the caller holds off) or VM_WAIT (plus VM's reason for that
-- player, nil for anyone else).
function Trade.landed(capsule, player, scan)
    local id, name = capsule:getID(), player and player:getUsername()
    if not Trade.flush(id, player) then return false, "WRITE_FAILED" end
    if scan then -- every Guard pass: the cached status spares it a read
        local st = Store.status(id)
        if not (st and (st.trade or (scan == "inv" and st.vmN ~= nil and st.vmTo == name and stampOf(capsule) == st.vmN))) then
            return true
        end
    end
    local snap = Store.read(id)
    local e = snap and type(snap.escrow) == "table" and snap.escrow
    if not (e and (e.active or e.vm)) then return true end
    local last = type(e.last) == "table" and e.last or {}
    local first = e.vm == true and scan ~= "ground" and name ~= nil and name == last.to and last.n ~= nil
        and stampOf(capsule) == last.n
    local again = scan == nil and type(e.vm) == "string" and e.vm == name
    if scan == nil and type(e.vm) == "string" and not again then return false, "VM_WAIT" end
    local note, msg, result, why, installed
    if first or again then
        note, msg, result, why, installed = handOver(id, snap, e, player, first)
        if result or not installed or name == e.by then e.vm = nil else e.vm = name end
        if again and e.vm then return false, "VM_WAIT", tostring(why) end -- nothing new to write or say
    elseif not e.active then
        return true
    end
    local ev = e.active and "TRADED" or "VM_HANDOFF"
    e.active = nil
    local info = { why = tostring(last.kind) .. " " .. tostring(last.ref), note = note, by = name }
    if not Store.event(id, snap, ev, player, info) then
        if result == "TRANSFERRED" or result == "RELEASED" then
            unsaved[id] = { parts = vmStored(snap).parts, ev = ev, info = info, to = name, msg = msg }
            local line = M.LOG_PREFIX .. "VM_HANDOFF_UNSAVED capsule=" .. tostring(id) .. " " .. note .. " parts="
                .. tostring(M.Json.encode(unsaved[id].parts))
            writeLog("PackThrow", line)
            print(line)
        end
        return false, "WRITE_FAILED"
    end
    if msg then M.Play.send(player, "vmHandoff", msg) end
    if type(e.vm) == "string" then return false, "VM_WAIT", tostring(why) end
    return true
end

-- true (plus whether a Vehicle Manager claim goes with it), or false plus the detail the seller's client words
-- (Info.refusalText). Economy asks when it lists the seller's items and again right before it takes the capsule
-- (escrow). Cargo is tried with the same codec call the escrow makes; weapon parts count as items of their own (taken
-- off first, or carried in their weapon's snapshot). A capsule still marked as in a trade is out of it: its holder is
-- offering it (Trade.landed).
function Trade.check(item, player)
    local eco = economy()
    if not eco then return false, { code = "OTHER" } end
    local id = item:getID()
    local snap = Store.peek(id) -- the market asks about every capsule the seller carries; the escrow reads for real
    if not snap then return false, { code = "NO_RECORD" } end
    if snap.state ~= "PACKED" then return false, { code = "NOT_PACKED" } end
    if snap.settled ~= true then return false, { code = Store.uncertain(id, snap) and "UNCERTAIN" or "NOT_READY" } end
    if type(snap.escrow) == "table" and (snap.escrow.active or snap.escrow.vm) then
        local ok, why, detail = Trade.landed(item, player, nil)
        if not ok then
            if why ~= "VM_WAIT" then return false, { code = "OTHER" } end
            return false, detail and { code = "VM_BLOCKED", why = detail } or { code = "VM_OWNER" }
        end
        snap = Store.read(id) -- the claim may have just moved: VM checks the new witness
        if not snap then return false, { code = "OTHER" } end
    end
    local refused, vm = vmOffer(id, snap, player)
    if refused then return false, refused end
    local n, bad = 0, nil
    local function try(it)
        n = n + 1
        if bad then return end
        local s, why = eco.snapshotItem(it, { contents = true })
        if not s then bad = { code = "CARGO", type = it:getFullType(), why = tostring(why) } end
        return s
    end
    local walk
    local function visit(it)
        local s, parts = try(it), weaponParts(it)
        -- parts carried in the weapon's own snapshot (s.parts) were checked there, as parts on it (a favourite mark
        -- cannot come off a fitted part); only parts Economy takes off are tried as items
        if type(s) == "table" and type(s.parts) == "table" then
            n = n + (parts and parts:size() or 0)
        else
            for j = 0, (parts and parts:size() or 0) - 1 do try(parts:get(j)) end
        end
        local kids = inner(it)
        if kids then walk(kids) end
    end
    walk = function(list)
        for i = 0, list:size() - 1 do visit(list:get(i)) end
    end
    for _, it in ipairs(M.cargoItems(item)) do visit(it) end
    if bad then return false, bad end
    if n > Trade.MAX_CARGO then return false, { code = "TOO_MANY", n = n, max = Trade.MAX_CARGO } end
    return true, nil, vm
end

-- Parts Economy takes off a weapon (ECCodec detachParts) go into the weapon's container, and the record follows them
-- (sealed; a top-level part goes back to the vehicle part its weapon came from). Economy leaves on the parts of a type
-- that comes with them (its snapshot carries them, Economy 8490c30), so only the parts that left the weapon are
-- recorded. Told apart by object, not id: two parts may share an id (ItemContainer.AddItem refuses the second,
-- ItemContainer.java:521-523, and Economy fits it back on).
local function detachAll(container, top, eco, snap)
    local weapons, bags = {}, {}
    local items = container:getItems()
    for i = 0, items:size() - 1 do
        local it = items:get(i)
        if weaponParts(it) then weapons[#weapons + 1] = it end
        if instanceof(it, "InventoryContainer") then bags[#bags + 1] = it end
    end
    for _, w in ipairs(weapons) do
        local parts, list = weaponParts(w), {}
        for j = 0, parts:size() - 1 do list[#list + 1] = parts:get(j) end
        eco.detachParts(w, container)
        local kept, still = {}, weaponParts(w)
        for j = 0, (still and still:size() or 0) - 1 do kept[still:get(j)] = true end
        for _, p in ipairs(list) do
            if not kept[p] then
                snap.sealed = snap.sealed or {}
                snap.sealed[#snap.sealed + 1] = p:getID()
                if container == top then
                    snap.cargo = snap.cargo or {}
                    snap.cargo[p:getID()] = snap.cargo[w:getID()]
                    snap.manifest = snap.manifest or {}
                    snap.manifest[p:getFullType()] = (snap.manifest[p:getFullType()] or 0) + 1
                end
            end
        end
    end
    for _, b in ipairs(bags) do detachAll(b:getInventory(), top, eco, snap) end
end

-- { { id, s = codec snapshot, c = children, k = "bag" / "keys" }, ... } for a Java list of items.
local function pack(list, eco)
    local out = {}
    for i = 0, list:size() - 1 do
        local it = list:get(i)
        local s, why = eco.snapshotItem(it, { contents = true })
        if not s then return nil, { code = "CARGO", type = it:getFullType(), why = tostring(why) } end
        local node = { id = it:getID(), s = s }
        local kids, kind = inner(it)
        if kids and kids:size() > 0 then
            local sub, err = pack(kids, eco)
            if not sub then return nil, err end
            node.c, node.k = sub, kind
        end
        out[#out + 1] = node
    end
    return out
end

-- Rebuilds nodes into container (or onto keyRing), every item with its old id. Lost ones: "type:reason".
local function refill(container, nodes, eco, lost, keyRing)
    for _, node in ipairs(nodes) do
        local it, why = eco.rebuildItem(node.s)
        if it then
            it:setID(node.id)
            -- AddItem refuses an item whose id an enclosing item holds (ItemContainer.java:413-422, 515-523)
            if keyRing then keyRing:addKey(it) elseif container:AddItem(it) ~= it then
                lost[#lost + 1] = tostring(node.s.type) .. ":refused"
            elseif node.c and node.k == "keys" then
                refill(nil, node.c, eco, lost, it)
            elseif node.c and instanceof(it, "InventoryContainer") then
                refill(it:getInventory(), node.c, eco, lost)
            elseif node.c then
                lost[#lost + 1] = tostring(node.s.type) .. ":not_a_container"
            end
        else
            lost[#lost + 1] = tostring(type(node.s) == "table" and node.s.type) .. ":" .. tostring(why)
        end
    end
end

-- A build Economy will not hand over: AddItem queued every cargo item for the cell's updates
-- (ItemContainer.java:538-541), and one that never finishes updating (an alarm set) would stay queued.
local function unqueue(container)
    container:removeItemsFromProcessItems()
    local items = container:getItems()
    for i = 0, items:size() - 1 do
        local it = items:get(i)
        if instanceof(it, "InventoryContainer") then unqueue(it:getInventory()) end
    end
end

-- What the listing shows under the capsule (client Info.viewLines): the vehicle and the tooltip's numbers, or for an
-- animal record the capsule type (`style`, M.TYPES id) and the animal (Animal.view without breeding: every buyer sees
-- it). Small: Economy sends it with every listing row.
function Trade.view(capsuleId, snap, style)
    if snap.kind == "animal" then
        return { kind = "animal", style = style, animal = M.Animal.view(snap.animal, false) }
    end
    local s = M.Query.summary(capsuleId, snap)
    local c = M.Condition.of(s.parts)
    local n = 0
    for _, e in ipairs(s.manifest or {}) do n = n + (tonumber(e.n) or 0) end
    return { script = snap.script, name = snap.name, engine = c.engine, body = c.body, fuel = c.fuel, fuelCap = c.fuelCap,
        battery = c.battery, missing = #c.missing, cargo = n }
end

-- Economy takes the capsule (listed or put up for auction) in this tick. Returns ext, or nil plus a refusal detail.
-- An animal capsule carries nothing (the animal is the record): no cargo goes into the escrow.
function Trade.escrow(item, player, channel, ref)
    local ok, detail, vm = Trade.check(item, player)
    if not ok then return nil, detail end
    local eco, id = economy(), item:getID()
    -- the listing counts cargo by the record: what was taken out since the last pass is dropped from it first
    local st = Store.status(id)
    if player and st and st.sealed and M.Rules.cargoOpen(st) and not M.Guard.sync(player, item, id, st.sealed) then
        return nil, { code = "OTHER" }
    end
    local snap = Store.read(id)
    if not snap then return nil, { code = "NO_RECORD" } end
    -- The capsule's own weight comes from its script: on a dedicated server this mod's items have no display name (the
    -- name is the full type) and such an item weighs 0 (InventoryItem.getActualWeightUnmodded, InventoryItem.java:2740-
    -- 2742), so getUnequippedWeight left the capsule out (an animal capsule was listed at 0.0, vcap-tam-1012c). Read
    -- before a light capsule's cargo leaves its store below: the rebuilt one puts it back there.
    local weight = item:getScriptItem():getActualWeight() + item:getContentsWeight()
    local cargo, moved = nil, 0
    if snap.kind ~= "animal" then
        local box = item:getInventory()
        moved = M.Snapshot.unstoreCargo(item)
        detachAll(box, box, eco, snap)
        local err
        cargo, err = pack(box:getItems(), eco)
        if not cargo then
            if moved > 0 then M.Snapshot.storeCargo(item) end
            return nil, err
        end
    end
    local now, by = getTimestampMs(), player and player:getUsername() or "-"
    snap.escrow = { active = true, t = now, by = by, channel = tostring(channel), ref = tostring(ref), cargo = cargo,
        vm = vm or nil }
    Store.seen(id, { where = "economy", by = by }) -- written along with the event
    if not Store.event(id, snap, "ESCROW", player, { why = tostring(channel) .. " " .. tostring(ref) }) then
        local at = player and M.Query.near(player, id)
        if at then Store.seen(id, at) end -- not in the market after all
        if moved > 0 then M.Snapshot.storeCargo(item) end
        return nil, { code = "OTHER" }
    end
    local t = M.typeOf(item)
    return { capsuleId = id, view = Trade.view(id, snap, t and t.id), weight = weight }
end

-- Economy built a capsule from its snapshot to hand over (buyer, auction winner, the seller on a cancel or an expiry):
-- the record's id and cargo go into it before Economy puts it anywhere. Economy may build more than once for one
-- delivery and drop the extra item, so this only fills the item and stamps it with this delivery (escrow.last); the
-- trade ends when the capsule shows up in the world (Trade.landed). When this raises, Economy drops this build
-- (ECCodec uniqueCall): a letter stays ready to claim again, a market buy stops before anyone pays. It raises for a
-- record no longer packed in a trade (a copy unpacked, an admin restore), when any cargo item cannot be rebuilt (its
-- mod gone: nobody gets a capsule short of cargo, user ruling 2026-12-13), and when the stamp cannot be written to the
-- record; the cargo is rebuilt before the stamp, so a refused build leaves the record as it was. snap.built counts
-- builds per record, so a new escrow never reuses an older copy's stamp.
function Trade.rebuilt(ext, item, player, ctx)
    local id = type(ext) == "table" and tonumber(ext.capsuleId)
    local snap = id and Store.read(id)
    local to = player and player:getUsername() or "-"
    if not (snap and snap.state == "PACKED" and type(snap.escrow) == "table") then
        M.log("TRADE_ORPHAN capsule=" .. tostring(id) .. " to=" .. to .. " state=" .. tostring(snap and snap.state))
        error("record " .. tostring(id) .. " is not in a trade")
    end
    ctx = type(ctx) == "table" and ctx or {}
    -- the capsule takes its own id before the cargo goes in: a new item's random id may be a cargo item's
    local box, lost, tmp = item:getInventory(), {}, item:getID()
    item:setID(id)
    -- a cargo item that no longer fits its node (a key ring rebuilt as something else) raises: refused like a lost one
    local ok, err = pcall(refill, box, snap.escrow.cargo or {}, economy(), lost)
    if not ok then lost[#lost + 1] = "error:" .. tostring(err) end
    if #lost > 0 then
        unqueue(box)
        item:setID(tmp)
        M.log("TRADE_LOST capsule=" .. id .. " to=" .. to .. " refused items=" .. table.concat(lost, ","))
        error("record " .. tostring(id) .. " cargo not rebuilt: " .. table.concat(lost, ","))
    end
    snap.built = (tonumber(snap.built) or 0) + 1
    local stamp = snap.built .. ":" .. ZombRand(1000000) .. ":" .. ZombRand(1000000)
    snap.escrow.last = { kind = ctx.kind, ref = ctx.ref, to = to, t = getTimestampMs(), n = stamp }
    if not Store.write(id, snap, true) then
        unqueue(box)
        item:setID(tmp)
        error("record " .. tostring(id) .. " not written")
    end
    item:getModData()[STAMP] = stamp
    if snap.light then M.Snapshot.storeCargo(item) end
end

-- Economy stopped after escrow returned (the capsule stayed with the seller).
function Trade.aborted(ext, player, ref)
    local id = type(ext) == "table" and tonumber(ext.capsuleId)
    local snap = id and Store.read(id)
    if not (snap and type(snap.escrow) == "table" and snap.escrow.active) then return end
    snap.escrow = nil
    Store.event(id, snap, "ESCROW_ABORTED", player, { why = tostring(ref) })
end

Trade.handler = {
    check = function(item, player) return Trade.check(item, player) end,
    escrow = Trade.escrow,
    rebuilt = Trade.rebuilt,
    aborted = Trade.aborted,
}

return Trade
