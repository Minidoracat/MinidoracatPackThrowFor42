-- Pack & Throw: where a capsule may land and the ground its vehicle needs. Shared by the landing cursor (client)
-- and the throw / landing checks (server), so both judge the same squares.
-- addVehicleDebug puts the vehicle centre on the target square's north-west corner and turns it up to 0.2 rad off
-- the asked direction (LuaManager.java:10806-10815). It only refuses indoor squares outside vehicle zones
-- (IsoChunk.java:1254-1256): its vehicle overlap test reads the new vehicle's physics transform, not set yet there, so
-- it never fires (E2E unplaced-mp). Other vehicles, walls, fences, trees, furniture and people are checked here.
require "MinidoracatPackThrow/Core"
local M = MinidoracatPackThrow
local Footprint = {}
M.Footprint = Footprint

local SLACK = math.sin(0.2) -- spawn angle jitter
local MARGIN = 0.1          -- tiles around the body; more would cover the square beside a pressed capsule

-- Facing for a throw from (0, 0) along (dx, dy) (x east, y south): the nearest of N/E/S/W.
function Footprint.dirOf(dx, dy)
    if math.abs(dx) >= math.abs(dy) then return dx >= 0 and "E" or "W" end
    return dy >= 0 and "S" or "N"
end

-- Half width and half length of a physics box turned r degrees: Bullet turns it about z, then x, then y
-- (btQuaternion::setEuler in libPZBullet64.so).
local function turned(size, r)
    local x, y, z = math.rad(r:x()), math.rad(r:y()), math.rad(r:z())
    local sx, cx, sy, cy, sz, cz = math.sin(x), math.cos(x), math.sin(y), math.cos(y), math.sin(z), math.cos(z)
    local w, h, l = size:x() / 2, size:y() / 2, size:z() / 2
    return math.abs(cy * cz + sy * sx * sz) * w + math.abs(sy * sx * cz - cy * sz) * h + math.abs(sy * cx) * l,
        math.abs(cy * sx * sz - sy * cz) * w + math.abs(cy * sx * cz + sy * sz) * h + math.abs(cy * cx) * l
end

-- The body of a VehicleScript's vehicle in tiles from its centre (the point it spawns on): half its width, its reach
-- backwards and its reach ahead. Everything counts: the outline (the squares a vehicle covers, VehiclePoly.java:52-110)
-- and what collides, the chassis and the physics shapes (VehicleScript.java:592-640). On some trailers those shapes
-- reach 3-6 tiles ahead of the outline: judged by the outline alone they land tilted on a wall or a tree (issue #12).
-- shortcut: a "mesh" shape is skipped (its points cannot be read from Lua), upgrade when a vehicle has one: 0 of the
-- 1191 vehicles in vanilla and the local Workshop cache (2026-12-28).
function Footprint.size(script)
    local e = script and script:getExtents()
    if not e then return nil end
    local half, back, front = 0, 0, 0
    local function add(at, hx, hz)
        half = math.max(half, math.abs(at:x()) + hx)
        back, front = math.max(back, hz - at:z()), math.max(front, hz + at:z())
    end
    local centre = script:getCenterOfMassOffset()
    add(centre, e:x() / 2, e:z() / 2)
    if script:useChassisPhysicsCollision() then -- 0 x 0 when the script gives none
        local c = script:getPhysicsChassisShape()
        add(centre, c:x() / 2, c:z() / 2)
    end
    for i = 0, script:getPhysicsShapeCount() - 1 do
        local s = script:getPhysicsShape(i)
        local kind = s:getTypeString()
        if kind == "box" then
            local hx, hz = turned(s:getExtents(), s:getRotate())
            add(s:getOffset(), hx, hz)
        elseif kind == "sphere" then
            add(s:getOffset(), s:getRadius(), s:getRadius())
        end
    end
    return half, back, front
end

-- Inclusive tile box { x1, y1, x2, y2 } covered by a body (half, back, front: Footprint.size) with its centre on point
-- (x, y), facing dir.
function Footprint.box(x, y, dir, half, back, front)
    local side = half + math.max(back, front) * SLACK + MARGIN
    back, front = back + half * SLACK + MARGIN, front + half * SLACK + MARGIN
    local n, e, s, w = side, side, side, side
    if dir == "S" then n, s = back, front
    elseif dir == "E" then w, e = back, front
    elseif dir == "W" then w, e = front, back
    else n, s = front, back end
    return { x1 = math.floor(x - w), y1 = math.floor(y - n), x2 = math.ceil(x + e) - 1, y2 = math.ceil(y + s) - 1 }
end

local function squareWhy(sq, leaving)
    if not sq then return "UNLOADED" end
    if sq:getVehicleContainer() then return "VEHICLE" end
    local movers = sq:getMovingObjects()
    if movers and movers:size() > 0 and not (leaving and movers:size() == 1 and movers:get(0) == leaving) then
        return "PERSON"
    end
    if not sq:isFree(false) then
        if sq:HasTree() then return "TREE" end
        if not sq:has(IsoFlagType.solidfloor) then return "NO_FLOOR" end
        return "SOLID"
    end
    return nil
end

-- First reason the box is not clear, or nil. getSquare(x, y, z) -> IsoGridSquare or nil.
-- Walls, fences, doors and windows between two squares of the box block too.
function Footprint.blocked(getSquare, box, z, leaving)
    for x = box.x1, box.x2 do
        for y = box.y1, box.y2 do
            local sq = getSquare(x, y, z)
            local why = squareWhy(sq, leaving)
            if why then return why, x, y end
            local east = x < box.x2 and getSquare(x + 1, y, z)
            local south = y < box.y2 and getSquare(x, y + 1, z)
            if (east and sq:isBlockedTo(east)) or (south and sq:isBlockedTo(south)) then return "WALL", x, y end
        end
    end
    return nil
end

local function cellSquare(x, y, z) return getCell():getGridSquare(x, y, z) end

-- Can a capsule sent from point (ox, oy, oz) land on square (x, y, z)? Reason or nil: TOO_FAR (range in tiles, same
-- floor only), NO_SIGHT (sight = the sender must see the square).
function Footprint.reach(ox, oy, oz, x, y, z, range, sight)
    local dx, dy = x - ox, y - oy
    if math.floor(oz) ~= z or dx * dx + dy * dy > range * range then return "TOO_FAR" end
    if sight then
        local res = LosUtil.lineClear(getCell(), math.floor(ox), math.floor(oy), z, x, y, z, false)
        if tostring(res) == "Blocked" then return "NO_SIGHT" end
    end
    return nil
end

-- Is the ground at (x, y, z) clear for the vehicle of `script` facing dir? Reason or nil (INDOORS, see squareWhy,
-- WALL), then the box. Vehicles need the centre square outside (vehicle zones aside, IsoChunk.java:1254-1256).
function Footprint.clear(script, x, y, z, dir, leaving)
    local half, back, front = Footprint.size(script)
    if not half then return "NO_SCRIPT" end
    local box = Footprint.box(x, y, dir, half, back, front)
    local centre = cellSquare(x, y, z)
    if centre and not centre:isOutside() then return "INDOORS", box end
    return Footprint.blocked(cellSquare, box, z, leaving), box
end

-- The one square an animal lands on: loaded, not water (IsoAnimal.new skips its init there; asked the way it asks, by the
-- floor's FloorMaterial, IsoGridSquare.java:10456-10463), not under a vehicle and free (isFree(false): no solid object,
-- tree or missing floor; people and other animals may stand there). Indoors is fine. Reason or nil, then the one-square
-- box (the cursor draws it). Shared by the cursor and every landing check.
function Footprint.animalClear(x, y, z)
    local box = { x1 = x, y1 = y, x2 = x, y2 = y }
    local sq = cellSquare(x, y, z)
    if not sq then return "UNLOADED", box end
    if sq:isWaterSquare() then return "WATER", box end
    if sq:getVehicleContainer() then return "VEHICLE", box end
    if not sq:isFree(false) then
        if sq:HasTree() then return "TREE", box end
        if not sq:has(IsoFlagType.solidfloor) then return "NO_FLOOR", box end
        return "SOLID", box
    end
    return nil, box
end

-- The loaded squares of box on floor z, as a list.
function Footprint.squares(box, z)
    local out = {}
    for x = box.x1, box.x2 do
        for y = box.y1, box.y2 do
            local sq = cellSquare(x, y, z)
            if sq then out[#out + 1] = sq end
        end
    end
    return out
end

-- A box around a parked vehicle that holds every square vehicle:isIntersectingSquare names, whatever way it faces or
-- leans: packing asks about those. They lie under its outline, not its physics shapes: the farthest corner of the
-- outline, two of them half its height up (VehiclePoly.java:52-85), plus a square because the engine keeps an outline
-- that is up to 0.01 tiles old (WorldSimulation.java:271-280).
function Footprint.bodyBox(vehicle)
    local script, r = vehicle:getScript(), 1
    if script then
        local e, c = script:getExtents(), script:getCenterOfMassOffset()
        local w, h, l = e:x() / 2 + math.abs(c:x()), e:y() / 2, e:z() / 2 + math.abs(c:z())
        r = math.ceil(math.sqrt(w * w + h * h + l * l)) + 1
    end
    local x, y = math.floor(vehicle:getX()), math.floor(vehicle:getY())
    return { x1 = x - r, y1 = y - r, x2 = x + r, y2 = y + r }
end

-- What an empty capsule thrown at square (x, y, z) captures (spec B): an animal on that square, else a vehicle over
-- it, else the nearest animal on the eight squares around it, else a vehicle over one of them. Returns thing, isAnimal
-- or nil. Dead animals and animals on a hook are not on a square's list (IsoGridSquare.getAnimals).
function Footprint.target(x, y, z)
    local best, bestScore, animal
    for dx = -1, 1 do
        for dy = -1, 1 do
            local sq = cellSquare(x + dx, y + dy, z)
            if sq then
                local far = (dx ~= 0 or dy ~= 0) and 2 or 0
                local list = sq:getAnimals()
                for i = 0, list:size() - 1 do
                    local a = list:get(i)
                    local ax, ay = a:getX() - x - 0.5, a:getY() - y - 0.5
                    local score = far + math.min(ax * ax + ay * ay, 0.9)
                    if not bestScore or score < bestScore then best, bestScore, animal = a, score, true end
                end
                local v = sq:getVehicleContainer()
                if v and (not bestScore or far + 1 < bestScore) then best, bestScore, animal = v, far + 1, false end
            end
        end
    end
    return best, animal
end

-- The target a capture named, if it is still on or next to square (x, y, z) (the landing re-finds it there), or nil.
-- cap = { kind = "animal" | "vehicle", tid = its online id (animal) or vehicle id: MP, what the client saw } or
-- { kind, thing = the object itself: SP, where the throw never crossed the network }. An animal's own position counts,
-- not only the square list it is on: one moved this tick still sits on its old square's list (vcap-capture-1013b).
function Footprint.find(cap, x, y, z)
    local function named(o)
        if cap.thing ~= nil then return o == cap.thing end
        return (cap.kind == "animal" and o:getOnlineID() or o:getId()) == cap.tid
    end
    local function near(a)
        return math.abs(math.floor(a:getX()) - x) <= 1 and math.abs(math.floor(a:getY()) - y) <= 1
    end
    for dx = -1, 1 do
        for dy = -1, 1 do
            local sq = cellSquare(x + dx, y + dy, z)
            if sq and cap.kind == "animal" then
                local list = sq:getAnimals()
                for i = 0, list:size() - 1 do
                    local a = list:get(i)
                    if named(a) and near(a) then return a end
                end
            elseif sq then
                local v = sq:getVehicleContainer()
                if v and named(v) then return v end
            end
        end
    end
    return nil
end

return Footprint
