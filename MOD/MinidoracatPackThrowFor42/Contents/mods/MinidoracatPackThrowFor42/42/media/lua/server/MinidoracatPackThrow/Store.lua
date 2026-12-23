-- Pack & Throw: the server's capsule records, the only source of truth for a capsule. States:
--   PACKED   -> UNPACKED (unpack) | RESTORED (admin restore) | VOID (admin: the original car is still there)
--   UNPACKED -> PACKED (spawn failed, or admin: the new car is gone) | RESTORED (admin, uncertain records only)
-- Every change that touched vehicles.db is marked `settled` SETTLE_MS later. A record without it that is not
-- pending in this server run was cut short by a crash: "uncertain", unpack refuses it until an admin resolves it.
--
-- MinidoracatPackThrow/<world>/ (Store.dir) is relative to the mod's storage; files 42.22 wrote under Lua/ are still
-- read per filename, so an upgraded world can have one side in each root. Never delete a file to expose an older record.
-- Records live in BUCKETS fixed bucket files
-- (capsule id mod BUCKETS) and dropping a record means writing its bucket without it. Each bucket has two copies,
-- b<NNN>a.txt and b<NNN>b.txt, written in turn:
--   MVC1 <gen>
--   <capsuleId> <record json>          one line per record
--   END <gen> <record count>
-- A write replaces the older side and is read back. Opening a file truncates it, so an interrupted write leaves an
-- empty side or one without its footer: the complete other side is used instead, unless the index recorded a newer
-- generation for the bucket (Store.committed: that write was confirmed, the file was damaged later). Ambiguous or
-- unreadable pairs stay untouched. Server Lua runs on one thread.
--
-- Decoding a whole bucket is the expensive part (tens of ms on a busy server), and a player's capsules sit in as many
-- buckets as they have capsules. So there are two ways to look at a record:
--   Store.read  proves every record of its bucket readable first. Whatever moves, deletes, hands over or writes
--               anything rests on this one.
--   Store.peek  decodes that record alone (Store.status, the summaries players see).
-- What can wait shares BUDGET_MS a tick (Store.spare); sightings are written one step at a time (Store.writeSighting).
--
-- Global ModData (saved with the world, so it goes back with a world rollback; the files do not) keeps `ended`
-- marks for unpacks: a stale record without its mark is newer than the world save (Guard.stale).
if isClient() then return end
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/Json"
local M = MinidoracatPackThrow
local Json = M.Json
local Store = {}
M.Store = Store

Store.ROOT = "MinidoracatPackThrow/"
Store.BUCKETS = 256
-- vehicles.db INSERT/UPDATE/DELETE commit on the SPV thread about every 500 ms (VehiclesDB2.java:327-331,879-889).
Store.SETTLE_MS = 5000
Store.SEEN_MS = 3600000 -- a sighting is written at most once an hour unless the place or the holder changed
Store.BUDGET_MS = 20    -- record work per tick after which whatever can wait does
Store.MODDATA = "MinidoracatPackThrow"

local pending = {} -- capsuleId -> ms when it settles; this server run only
local status = {}  -- capsuleId -> { state, settled, sealed, seen } or false (no readable record); kept fresh
local warned = {}  -- capsuleId -> true once its uncertain record was logged in this server run
-- bucket -> { gen, side, checked = every record decoded once } once looked at ({ corrupt = true }: no safe copy known)
local buckets = {}
local sightings, sightQueue = {}, {} -- capsuleId -> last sighting not written yet; those ids in turn
local spent = 0    -- ms of record work since Store.tickDone
local dir          -- resolved on first use: the world name is known once the game loaded
local storage, privateRoot, legacyRoot

local function clean(s)
    s = string.gsub(tostring(s or ""), "[^%w%-_]", "_")
    return s ~= "" and s or "unknown"
end

-- Work on records since `since` (ms) counts against this tick. Work nobody can wait for is counted, never held back.
function Store.spend(since) spent = spent + math.max(0, getTimestampMs() - since) end
function Store.spare() return spent < Store.BUDGET_MS end
function Store.spent() return spent end
function Store.tickDone() spent = 0 end

-- This world's folder: one per dedicated (or hosted) server, one per single-player save.
function Store.dir()
    if not dir then
        local world = getWorld():getWorld()
        local name = isServer() and ("MP_" .. clean(world)) or ("SP_" .. clean(getCore():getGameMode()) .. "_" .. clean(world))
        storage = getModStorage()
        privateRoot = getMyDocumentFolder() .. "/mod_storage/" .. string.lower(M.MOD_ID) .. "/"
        legacyRoot = getMyDocumentFolder() .. "/Lua/"
        dir = Store.ROOT .. name .. "/"
    end
    return dir
end

-- Kahlua's % truncates toward zero (pitfalls.md): fold negative ids back into 0..BUCKETS-1.
function Store.bucketOf(capsuleId)
    local b = math.floor(capsuleId) % Store.BUCKETS
    if b < 0 then b = b + Store.BUCKETS end
    return b
end

function Store.path(b, side)
    local n = tostring(b)
    while #n < 3 do n = "0" .. n end
    return Store.dir() .. "b" .. n .. side .. ".txt"
end

-- Kahlua returns one nil at EOF but no values on a Java read error, even inside pcall.
local function checkedLine(...)
    if select("#", ...) ~= 1 then return false end
    return (...)
end

local function linesOf(r, headOnly)
    if headOnly then return checkedLine(r:readLine()) or false end -- empty file is not a missing file
    local lines = {}
    while true do
        local line = checkedLine(r:readLine())
        if line == false then return false end
        if not line then return lines end
        lines[#lines + 1] = line
    end
end

-- nil means confirmed absent. The reader can also be nil for an existing file.
local function readFile(path, headOnly)
    local r = storage:reader(path)
    if not r then
        if storage:exists(path) == false then return nil end
        return false
    end
    local ok, result = pcall(linesOf, r, headOnly)
    local closed = pcall(function() r:close() end)
    if not ok or not closed then return false end
    return result
end

-- Whole file as one string; nil when it does not exist, false when it could not be read.
function Store.readText(path)
    local lines = readFile(path, false)
    return lines and table.concat(lines, "\n")
end

-- PrintWriter can fail silently, so pcall alone never confirms a commit. Returns ok, and whether the file may now
-- hold something else (an error, or it could not be read back).
function Store.writeText(path, text)
    local w = storage:writer(path)
    if not w then return false end
    local ok = pcall(function() w:write(text) end)
    local closed = pcall(function() w:close() end)
    local actual = Store.readText(path)
    return ok and closed and actual == text, not ok or not closed or actual == false
end

local function generation(head)
    local g = head and tonumber(string.match(head, "^MVC1 (%d+)$"))
    if g and g > 0 and g < 1e14 then return g end -- Kahlua prints larger numbers in scientific notation
end

-- A header without a footer is recoverable only alongside its complete predecessor.
local function readCopy(b, side, headOnly)
    local lines = readFile(Store.path(b, side), headOnly)
    if not lines then return lines end
    if not headOnly and #lines == 0 then return { side = side } end -- empty: a write that never landed
    local gen = generation(headOnly and lines or lines[1])
    -- Kahlua's % casts the quotient to a Java int.
    if not gen or (gen - math.floor(gen / 2) * 2 == 1) ~= (side == "a") then return false end
    if headOnly then return { gen = gen, side = side } end
    local tail = lines[#lines]
    local fgen, n = string.match(tail, "^END (%d+) (%d+)$")
    if not fgen then
        -- An earlier footer or a malformed tail is not evidence of an interrupted write.
        for j = 2, #lines do
            if not string.match(lines[j], "^%-?%d+ {") then return false end
        end
        return { gen = gen, side = side }
    end
    if tonumber(fgen) ~= gen or tonumber(n) ~= #lines - 2 then return false end
    lines[#lines] = nil
    table.remove(lines, 1)
    return { gen = gen, side = side, lines = lines }
end

-- Each line carries an id of this bucket, and each id once: all that a look at one record needs from the others.
local function idsOk(b, lines)
    local seen = {}
    for _, line in ipairs(lines) do
        local key = string.match(line, "^(%-?%d+) ")
        local id = tonumber(key)
        if not id or tostring(id) ~= key or Store.bucketOf(id) ~= b or seen[id] then return false end
        seen[id] = true
    end
    return true
end

-- One record from its JSON, or nil when it is not a record.
local function record(text)
    local snap = Json.decode(text)
    if type(snap) ~= "table" or type(snap.state) ~= "string" then return nil end
    local h = snap.history
    if h ~= nil then
        if type(h) ~= "table" then return nil end
        local count = 0
        for k, event in pairs(h) do
            if type(k) ~= "number" or k < 1 or k > #h or k ~= math.floor(k) or type(event) ~= "table" then return nil end
            count = count + 1
        end
        if count ~= #h then return nil end
    end
    return snap
end

local function decode(b, lines)
    if not idsOk(b, lines) then return nil end
    local out = {}
    for _, line in ipairs(lines) do
        local key, text = string.match(line, "^(%-?%d+) (.*)$")
        local snap = record(text)
        if not snap then return nil end
        out[tonumber(key)] = snap
    end
    return out
end

local function block(b, ...)
    local why = ... -- optional reason; Kahlua does not pad missing parameters with nil
    buckets[b] = { corrupt = true }
    M.log("bucket " .. b .. ": " .. (why or "cannot establish a safe copy; check both storage roots before restarting"))
    if Store.onBlock then
        local ok, err = pcall(Store.onBlock, b)
        if not ok then M.log("bucket " .. b .. ": index update after blocking failed: " .. tostring(err)) end
    end
    return nil, "CORRUPT"
end

-- Highest generation the index saw confirmed for bucket b (0: no evidence). Only ever used to refuse a fall-back.
local function committed(b) return Store.committed and Store.committed(b) or 0 end
local NEWER = "index.json recorded a newer generation than the newest complete copy; restore the missing file, "
    .. "or delete index.json (in both storage roots; every bucket of this world loses this check) to accept the older one"
local ORPHAN = "index.json recorded a write to this bucket but its only copy is incomplete; restore the missing file, "
    .. "or delete index.json (in both storage roots; every bucket of this world loses this check) to start it empty"

-- The index fast path and a full read must reject the same header conflicts.
local function latest(b, headOnly)
    local a, c = readCopy(b, "a", headOnly), readCopy(b, "b", headOnly)
    if a == false or c == false then return false end
    if not a or not c then
        local single = a or c
        if not single then return nil end
        if not single.gen then single.gen = single.side == "a" and 1 or 0 end
        if single.gen ~= 1 then return false end
        if headOnly or single.lines then return single end
        -- an unfinished first write: an empty bucket, unless it hides a legacy file or the index saw it confirmed
        local p = Store.path(b, "a")
        if fileExists(privateRoot .. p) and fileExists(legacyRoot .. p) then return false end
        if committed(b) > 0 then return false, ORPHAN end
        return nil
    end
    if not a.gen and not c.gen then return false end
    if not a.gen then a.gen = c.gen + 1 elseif not c.gen then c.gen = a.gen + 1 end
    if a.gen < c.gen then a, c = c, a end
    if a.gen ~= c.gen + 1 then return false end
    -- A private write cannot precede the other, still-legacy side in an uninterrupted upgrade.
    if fileExists(privateRoot .. Store.path(b, c.side))
        and not fileExists(privateRoot .. Store.path(b, a.side)) then return false end
    if headOnly then return a end
    if not c.lines then return false end
    if a.lines then return a end
    if committed(b) > c.gen then return false, NEWER end
    return c
end

-- The bucket's safe copy, and its record lines when this call had to read them. Its records are not decoded: see
-- checked.
local function state(b)
    local bk = buckets[b]
    if bk then
        if bk.corrupt then return nil, "CORRUPT" end
        return bk
    end
    local a, why = latest(b, false)
    if buckets[b] then return state(b) end -- the index load behind Store.committed read (and maybe blocked) it already
    if a == false or (a and not (a.lines and idsOk(b, a.lines))) then return block(b, why) end
    bk = a and { gen = a.gen, side = a.side } or { gen = 0 }
    buckets[b] = bk
    return bk, nil, a and a.lines
end

local function currentLines(b, bk)
    if not bk.side then return {} end
    local copy = readCopy(b, bk.side, false)
    if not copy or not copy.lines or copy.gen ~= bk.gen then return block(b) end
    return copy.lines
end

-- The same bucket with every record in it decoded once: before any of them is replaced, removed or acted on. Also
-- returns the lines and the records when this call had to read them.
local function checked(b)
    local bk, why, lines = state(b)
    if not bk or bk.checked then return bk, why, lines end
    lines = lines or currentLines(b, bk)
    if not lines then return nil, "CORRUPT" end
    local records = decode(b, lines)
    if not records then return block(b) end
    bk.checked = true
    return bk, nil, lines, records
end

local function find(lines, capsuleId)
    local prefix = tostring(capsuleId) .. " "
    for _, line in ipairs(lines) do
        if string.sub(line, 1, #prefix) == prefix then return string.sub(line, #prefix + 1) end
    end
    return nil
end

-- Writes bucket b with `changes` (capsuleId -> record json, or false to drop it) into the older copy and reads it
-- back. Returns true, or nil plus "CORRUPT" / "WRITE_FAILED" (the writer swallows I/O errors).
local function rewrite(b, changes)
    local bk, why, lines = checked(b)
    if not bk then return nil, why end
    lines = lines or currentLines(b, bk)
    if not lines then return nil, "CORRUPT" end
    local gen = bk.gen + 1
    if gen >= 1e14 then return block(b) end
    local out, done = { "MVC1 " .. gen }, {}
    for _, line in ipairs(lines) do
        local id = tonumber(string.match(line, "^(%-?%d+) "))
        local change = id and changes[id]
        if change == nil then
            out[#out + 1] = line
        else
            done[id] = true
            if change then out[#out + 1] = tostring(id) .. " " .. change end
        end
    end
    for id, change in pairs(changes) do
        if change and not done[id] then out[#out + 1] = tostring(id) .. " " .. change end
    end
    out[#out + 1] = "END " .. gen .. " " .. (#out - 1)
    local text = table.concat(out, "\n")
    local side = bk.side == "a" and "b" or "a"
    local file = Store.path(b, side)
    local ok, unknown = Store.writeText(file, text)
    if unknown then block(b) end
    if not ok then return nil, "WRITE_FAILED" end
    bk.gen, bk.side = gen, side
    for id in pairs(changes) do sightings[id] = nil end -- written along (Store.write), or gone with its record
    return true
end

-- fn(capsuleId, snap, written, quiet) after every successful read (written = false) and write (written = true): the
-- admin index follows both, the query cache invalidation only loud writes (quiet: a sighting, nothing players see).
-- A failing listener never breaks the Store.
Store.listeners = {}

-- vmTo, vmN: a Vehicle Manager claim that goes with the capsule waits for the player Economy delivered it to and the
-- stamp of that delivery (Trade.landed).
local function note(capsuleId, snap)
    local e = type(snap.escrow) == "table" and snap.escrow or {}
    local last = e.vm == true and type(e.last) == "table" and e.last or nil
    status[capsuleId] = { state = snap.state, settled = snap.settled == true, sealed = snap.sealed, seen = snap.seen,
        light = snap.light == true, trade = e.active == true, vmTo = last and last.to, vmN = last and last.n }
end

local function remember(capsuleId, snap, written, quiet)
    note(capsuleId, snap)
    for _, fn in ipairs(Store.listeners) do
        local ok, err = pcall(fn, capsuleId, snap, written, quiet)
        if not ok then M.log("store listener failed: " .. tostring(err)) end
    end
end

-- Unsettled and not waiting to settle in this run: written right before a crash. VOID is final either way.
-- Works on a snapshot and on a Store.status entry.
function Store.uncertain(capsuleId, snap)
    return snap.state ~= "VOID" and snap.settled ~= true and pending[capsuleId] == nil
end

-- The capsule's cargo is a second copy: the spawned car was committed with it (UNPACKED, settled) or the original
-- car never left (VOID). Works on a snapshot and on a Store.status entry.
function Store.isStale(snap)
    return snap.state == "VOID" or (snap.state == "UNPACKED" and snap.settled == true)
end

-- `from` = state or checked: how much of the bucket has to be sound.
local function load(capsuleId, from)
    local b = Store.bucketOf(capsuleId)
    local bk, why, lines, records = from(b)
    if not bk then return nil, why end
    if records then
        if not records[capsuleId] then return nil, "NO_SNAPSHOT" end
        return records[capsuleId]
    end
    lines = lines or currentLines(b, bk)
    if not lines then return nil, "CORRUPT" end
    local text = find(lines, capsuleId)
    if not text then return nil, "NO_SNAPSHOT" end
    local snap = record(text)
    if not snap then return block(b, "record " .. tostring(capsuleId) .. " unreadable") end
    return snap
end

-- The first uncertain look of a run is logged for admins. A record whose last event is newer than two settle windows is
-- being written right now (the index loads inside Store.write before the caller schedules the settle), not a crash
-- leftover: no log for it.
local function warnUncertain(capsuleId, snap)
    if Store.uncertain(capsuleId, snap) and not warned[capsuleId] then
        local h = snap.history
        local last = h and h[#h] and tonumber(h[#h].t) or 0
        if getTimestampMs() - last > 2 * Store.SETTLE_MS then
            warned[capsuleId] = true
            local line = M.LOG_PREFIX .. "UNCERTAIN capsule=" .. tostring(capsuleId) .. " state=" .. tostring(snap.state)
                .. " (written right before a crash; an admin has to resolve it)"
            writeLog("PackThrow", line)
            print(line)
        end
    end
end

-- Returns snap, or nil plus "NO_SNAPSHOT" / "CORRUPT" (also when another record of its bucket cannot be read).
function Store.read(capsuleId)
    local t0 = getTimestampMs()
    local snap, why = load(capsuleId, checked)
    if snap then
        remember(capsuleId, snap)
        warnUncertain(capsuleId, snap)
    end
    Store.spend(t0)
    return snap, why
end

-- The same for a scan or a display, at a fraction of the cost: the other records of the bucket stay undecoded, and the
-- index is not told. Nothing that cannot be taken back may rest on it.
function Store.peek(capsuleId)
    local t0 = getTimestampMs()
    local snap, why = load(capsuleId, state)
    if snap then
        note(capsuleId, snap)
        warnUncertain(capsuleId, snap)
    end
    Store.spend(t0)
    return snap, why
end

-- Cached { state, settled, sealed, seen, light, trade, vmTo, vmN } for the guard's scans: the record is peeked at once,
-- then every read and write refreshes it. false when there is no readable record, or its bucket turned out damaged.
function Store.status(capsuleId)
    local bk = buckets[Store.bucketOf(capsuleId)]
    if (bk and bk.corrupt) or (status[capsuleId] == nil and not Store.peek(capsuleId)) then status[capsuleId] = false end
    return status[capsuleId]
end

-- Writes the record into its bucket and reads it back. Returns true, or nil plus a reason ("MODDATA_UNSUPPORTED"
-- with the bad path, "WRITE_FAILED", "CORRUPT"). A sighting still waiting for its turn goes along: it is always the
-- latest word on where the capsule is.
-- quiet: see Store.listeners.
function Store.write(capsuleId, snap, quiet)
    local t0 = getTimestampMs()
    snap.seen = sightings[capsuleId] or snap.seen
    local text, bad = Json.encode(snap)
    if not text then return nil, "MODDATA_UNSUPPORTED", bad end
    local ok, why = rewrite(Store.bucketOf(capsuleId), { [capsuleId] = text })
    Store.spend(t0)
    if not ok then
        M.log("record " .. tostring(capsuleId) .. " not written: " .. tostring(why))
        return nil, why
    end
    remember(capsuleId, snap, true, quiet)
    return true
end

-- Drops records (retention), one rewrite per bucket. Returns the ids that are gone; their status, pending settle and
-- ModData mark go with them.
function Store.drop(ids)
    local byBucket = {}
    for _, id in ipairs(ids) do
        local b = Store.bucketOf(id)
        byBucket[b] = byBucket[b] or {}
        byBucket[b][id] = false
    end
    local gone = {}
    for b, changes in pairs(byBucket) do
        if rewrite(b, changes) then
            for id in pairs(changes) do
                status[id], warned[id], pending[id] = nil, nil, nil
                Store.unmark(id)
                gone[#gone + 1] = id
            end
        end
    end
    return gone
end

-- Bucket b's current generation as this run knows it (0: nothing written), nil when the bucket is unreadable.
function Store.gen(b)
    local bk = checked(b)
    return bk and bk.gen
end

-- Highest generation in the headers of bucket b's copies (first lines only); nil when the headers conflict, a side is
-- empty or unreadable, or the bucket is blocked. Completeness is checked when the bucket is read; the index only uses
-- this to see which buckets changed since its last flush (nil always means "read it again").
function Store.headGen(b)
    if buckets[b] and buckets[b].corrupt then return nil end
    local copy = latest(b, true)
    if copy == false then return nil end
    return copy and copy.gen or 0
end

-- Every record in bucket b, decoded: { [capsuleId] = snap }, and the bucket's generation; or nil plus "CORRUPT".
function Store.records(b)
    local bk, why, lines, records = checked(b)
    if not bk then return nil, why end
    if records then return records, bk.gen end
    lines = lines or currentLines(b, bk)
    if not lines then return nil, "CORRUPT" end
    local out = decode(b, lines)
    if not out then return block(b) end
    return out, bk.gen
end

-- The record settles SETTLE_MS from now (pack, unpack, restore, release).
function Store.schedule(capsuleId)
    pending[capsuleId] = getTimestampMs() + Store.SETTLE_MS
end

-- Writes settled = true (read back). It leaves `pending` either way: a record that could not be marked is uncertain.
function Store.settle(capsuleId)
    local snap, why = Store.read(capsuleId)
    pending[capsuleId] = nil
    if not snap then
        M.log("settle " .. tostring(capsuleId) .. " failed: " .. tostring(why))
        return nil, why
    end
    if snap.settled == true then return true end
    snap.settled = true
    local ok, werr = Store.write(capsuleId, snap)
    if not ok then
        M.log("settle " .. tostring(capsuleId) .. " failed: " .. tostring(werr))
        return nil, werr
    end
    print(M.LOG_PREFIX .. "SETTLED capsule=" .. tostring(capsuleId) .. " state=" .. tostring(snap.state))
    return true
end

-- Settles the records that are due: one, and more while the tick has time (Store.spare). Guard.lua calls it.
-- Returns whether any was due.
function Store.settleDue(now)
    local due
    for id, at in pairs(pending) do
        if at <= now then
            due = due or {}
            due[#due + 1] = id
        end
    end
    if not due then return false end
    for i, id in ipairs(due) do
        if i > 1 and not Store.spare() then break end
        Store.settle(id)
    end
    return true
end

-- ---------------------------------------------------------------- unpack marks (ModData)

local function marks()
    local md = ModData.getOrCreate(Store.MODDATA)
    if type(md.ended) ~= "table" then md.ended = {} end
    return md.ended
end

function Store.mark(capsuleId) marks()[capsuleId] = true end
function Store.unmark(capsuleId) marks()[capsuleId] = nil end
function Store.marked(capsuleId) return marks()[capsuleId] == true end

-- ---------------------------------------------------------------- cars and sightings

-- Events that put a car somewhere. RESOLVED also names the car, but its x/y/z are where the admin stood
-- (vcap-admin-1010s restored the car at the admin's square after a "missing" verdict).
local PLACES_CAR = { PACKED = true, UNPACKED = true, RESTORED = true }

-- The last history entry that placed the record's vehicle (`car`, vehicles.db id) or animal (`animal`, its animal id):
-- PACKED -> the original, UNPACKED/RESTORED -> the spawned one.
function Store.recordedCar(snap)
    local h = snap.history or {}
    for i = #h, 1, -1 do
        if PLACES_CAR[h[i].ev] and (h[i].car ~= nil or h[i].animal ~= nil) then return h[i] end
    end
    return {}
end

Store.ANIMAL_RADIUS = 30 -- squares around the recorded spot searched for the record's animal (it wanders off)

-- A loaded animal by animal id within `radius` squares of (x, y) on floor z (default 0). Animal ids are not unique
-- (Rand.Next(10000) at birth, IsoAnimal.java:1509) and kept by restore, so this only answers "is that animal still
-- around here"; unloaded squares are skipped. SP has no AnimalInstanceManager, so squares are scanned on both.
function Store.findLoadedAnimal(animalId, x, y, radius, z)
    if type(animalId) ~= "number" or type(x) ~= "number" or type(y) ~= "number" then return nil end
    local cell = getCell()
    for dx = -radius, radius do
        for dy = -radius, radius do
            local sq = cell:getGridSquare(x + dx, y + dy, z or 0)
            local list = sq and sq:getAnimals()
            for i = 0, (list and list:size() or 0) - 1 do
                local a = list:get(i)
                if a:getAnimalID() == animalId and not a:isDead() then return a end
            end
        end
    end
    return nil
end

-- The record's vehicle or animal when the server has it loaded (where the history last placed it), or nil.
function Store.findRecorded(snap)
    local e = Store.recordedCar(snap)
    if snap.kind == "animal" then
        local id = type(snap.animal) == "table" and snap.animal.animalId or e.animal
        return Store.findLoadedAnimal(id, e.x, e.y, Store.ANIMAL_RADIUS, e.z)
    end
    return Store.findLoadedVehicle(e.car, snap.script)
end

-- A loaded vehicle by vehicles.db id (cell scan, like the towing code: BaseVehicle.java:10346-10351). The script
-- has to match too: vehicles.db reuses the ids of deleted or crash-lost rows (crash-mp vcap-crashc1-1010d: the car
-- thrown after the crash got the packed car's 60).
function Store.findLoadedVehicle(sqlId, script)
    if type(sqlId) ~= "number" or sqlId < 0 then return nil end
    local it = getCell():getVehicles():iterator()
    while it:hasNext() do
        local v = it:next()
        if v:getSqlId() == sqlId and (script == nil or v:getScriptName() == script) then return v end
    end
    return nil
end

-- Last sighting { t, where = "player" | "ground" | "container" | "vehicle", by, x, y, z }. Written (quietly, no
-- history entry) at most every SEEN_MS unless the holder or the kind of place changed, or a capsule off a player
-- moved to another square (a player's own square changes with every step). It only takes its turn here: a player's
-- capsules all come due together, and each one rewrites a bucket (Store.writeSighting).
function Store.seen(capsuleId, at)
    local st = Store.status(capsuleId)
    if not st then return end
    local now, prev = getTimestampMs(), st.seen
    if prev and now - (tonumber(prev.t) or 0) < Store.SEEN_MS and prev.where == at.where and prev.by == at.by
        and (at.where == "player" or (prev.x == at.x and prev.y == at.y and prev.z == at.z)) then
        sightings[capsuleId] = nil -- back to where the record has it
        return
    end
    if not sightings[capsuleId] then sightQueue[#sightQueue + 1] = capsuleId end
    sightings[capsuleId] = { t = now, where = at.where, by = at.by, x = at.x, y = at.y, z = at.z }
end

-- One step of the waiting sightings: check the next one's bucket, or, once it is checked, write the sighting. False when
-- none waits. What is still waiting at a server stop is lost: the next start sees the capsule again.
-- shortcut: a step is one whole bucket, about 40 ms for 300 KB; decode it in slices if buckets grow several times that.
function Store.writeSighting()
    local id = sightQueue[1]
    while id and not sightings[id] do
        table.remove(sightQueue, 1)
        id = sightQueue[1]
    end
    if not id then return false end
    local t0, b = getTimestampMs(), Store.bucketOf(id)
    if not (buckets[b] and (buckets[b].checked or buckets[b].corrupt)) then
        checked(b)
        Store.spend(t0)
        return true
    end
    table.remove(sightQueue, 1)
    local at, snap = sightings[id], Store.read(id)
    sightings[id] = nil
    if snap then
        snap.seen = at
        Store.write(id, snap, true)
    end
    return true
end

-- ---------------------------------------------------------------- events and states

local function where(player, info)
    local e = { t = getTimestampMs(), by = player and player:getUsername() or "-" }
    if info then
        for k, v in pairs(info) do e[k] = v end
    end
    if e.x == nil and player then
        e.x, e.y, e.z = math.floor(player:getX()), math.floor(player:getY()), math.floor(player:getZ())
    end
    return e
end

local function logEvent(capsuleId, e, state)
    local line = M.LOG_PREFIX .. e.ev .. " capsule=" .. tostring(capsuleId) .. " state=" .. tostring(state)
        .. " by=" .. tostring(e.by) .. " x=" .. tostring(e.x) .. " y=" .. tostring(e.y) .. " z=" .. tostring(e.z)
        .. " car=" .. tostring(e.car)
    for _, k in ipairs({ "animal", "why", "verdict", "items", "note" }) do
        if e[k] ~= nil then line = line .. " " .. k .. "=" .. tostring(e[k]) end
    end
    writeLog("PackThrow", line)
    print(line)
end

-- Appends a history entry to snap (in memory) and writes the record. info: x, y, z, car, why, verdict, items, note.
function Store.event(capsuleId, snap, ev, player, info)
    local e = where(player, info)
    e.ev = ev
    snap.history = snap.history or {}
    snap.history[#snap.history + 1] = e
    local ok, why = Store.write(capsuleId, snap)
    logEvent(capsuleId, e, snap.state)
    return ok, why
end

local ALLOWED = {
    PACKED = { UNPACKED = true, RESTORED = true, VOID = true },
    UNPACKED = { PACKED = true, RESTORED = true },
}

-- Allowed transitions only; anything else is refused without touching the record. The history entry is `info.ev`
-- or the new state. The new state settles in SETTLE_MS unless `settled` (an admin verdict moves no vehicle).
function Store.setState(capsuleId, snap, to, player, info, settled)
    if not (ALLOWED[snap.state] and ALLOWED[snap.state][to]) then return nil, "BAD_TRANSITION" end
    snap.state = to
    snap.settled = settled and true or nil
    local ok, why = Store.event(capsuleId, snap, info and info.ev or to, player, info)
    if ok then
        if settled then pending[capsuleId] = nil else Store.schedule(capsuleId) end
        if to == "PACKED" then Store.unmark(capsuleId) end
    end
    return ok, why
end

-- Unpack may only start from a PACKED record that is not uncertain; it is marked UNPACKED before the vehicle exists.
-- Returns snap, or nil plus a reason:
--   "STALE" (+ snap): the capsule's cargo is a second copy, the caller hands it to Guard.stale;
--   "UNCERTAIN" / "NOT_PACKED": REJECTED event, the capsule is left alone (its cargo may be the only copy);
--   what `refuse(snap)` answers (asked last, optional): the record stays as it was, `settled` and escrow included.
function Store.claim(capsuleId, player, refuse)
    local snap, why = Store.read(capsuleId)
    if not snap then return nil, why end
    if Store.isStale(snap) then return nil, "STALE", snap end
    local uncertain = Store.uncertain(capsuleId, snap)
    if snap.state ~= "PACKED" or uncertain then
        why = uncertain and "UNCERTAIN" or "NOT_PACKED"
        Store.event(capsuleId, snap, "REJECTED", player, { why = why })
        return nil, why
    end
    why = refuse and refuse(snap)
    if why then return nil, why end
    snap.state = "UNPACKED"
    snap.settled = nil
    snap.escrow = nil -- an Economy trade's cargo copy (Trade.lua) ends with the capsule
    local ok, werr = Store.write(capsuleId, snap)
    if not ok then return nil, werr end
    Store.schedule(capsuleId)
    Store.mark(capsuleId)
    return snap
end

-- A spawn that did not happen is undone: state and settled go back to `prev` = { state, settled, uncertain }, with
-- event `ev` and the reason in history. An uncertain record stays uncertain; a pending one settles again.
function Store.undo(capsuleId, snap, prev, player, ev, why)
    snap.state = prev.state
    snap.settled = prev.settled and true or nil
    pending[capsuleId] = nil
    local ok, werr = Store.event(capsuleId, snap, ev, player, { why = why })
    if ok and not prev.settled and not prev.uncertain then Store.schedule(capsuleId) end
    if ok and prev.state == "PACKED" then Store.unmark(capsuleId) end
    return ok, werr
end

-- Unpack spawn failed after claim: back to PACKED with the reason in history.
function Store.release(capsuleId, snap, player, why)
    if snap.state ~= "UNPACKED" then return nil, "BAD_TRANSITION" end
    return Store.undo(capsuleId, snap, { state = "PACKED" }, player, "UNPACK_FAILED", why)
end

-- A stale UNPACKED record the world save does not know about (no mark: a crash or a rollback since the unpack) whose
-- spawned car is not loaded: back to uncertain, so an admin checks on site before any cargo is cleared.
function Store.suspect(capsuleId, snap, player)
    snap.settled = nil
    pending[capsuleId] = nil
    return Store.event(capsuleId, snap, "SUSPECT", player, { why = "WORLD_OLDER" })
end

-- Test hook: forget what this run cached about the files (the next look reads them again).
function Store._resetForTests()
    buckets, status, warned, dir = {}, {}, {}, nil
    sightings, sightQueue, spent = {}, {}, 0
end

return Store
