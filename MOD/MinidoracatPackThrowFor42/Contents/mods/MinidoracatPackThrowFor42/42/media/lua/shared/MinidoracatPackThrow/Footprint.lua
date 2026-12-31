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
local TOUCH = 0.002         -- less than this is rounding, not contact: a world position is a float, in steps of 0.001
                            -- from 8192 on and 0.002 from 16384 on

-- Facing for a throw from (0, 0) along (dx, dy) (x east, y south): the nearest of N/E/S/W.
function Footprint.dirOf(dx, dy)
    if math.abs(dx) >= math.abs(dy) then return dx >= 0 and "E" or "W" end
    return dy >= 0 and "S" or "N"
end

-- The three half edges { x, y, z } of a box turned r degrees (nil: not turned): Bullet turns it about z, then x, then y
-- (btQuaternion::setEuler in libPZBullet64.so).
local function halfEdges(size, r)
    local x, y, z = r and math.rad(r:x()) or 0, r and math.rad(r:y()) or 0, r and math.rad(r:z()) or 0
    local sx, cx, sy, cy, sz, cz = math.sin(x), math.cos(x), math.sin(y), math.cos(y), math.sin(z), math.cos(z)
    local w, h, l = size:x() / 2, size:y() / 2, size:z() / 2
    return { { (cy * cz + sy * sx * sz) * w, cx * sz * w, (cy * sx * sz - sy * cz) * w },
        { (sy * sx * cz - cy * sz) * h, cx * cz * h, (cy * sx * cz + sy * sz) * h },
        { sy * cx * l, -sx * l, cy * cx * l } }
end

-- The body of a VehicleScript's vehicle, in tiles from its centre (the point it spawns on; x across, y up, z ahead):
-- parts, what collides: { x, y, z, edges (halfEdges) | r (a sphere) }, all (the outline as a box, then those),
-- look (Footprint.under) and half, back, front (Footprint.size), reach (the farthest anything gets, whichever way the
-- vehicle leans), long, far. The numbers count everything: the outline (the squares a vehicle covers, VehiclePoly.java:52-110)
-- and what collides, the chassis and the physics shapes, or the outline as a
-- box when there are none (VehicleScript.java:592-640). On some trailers those shapes reach 3-6 tiles ahead of the
-- outline: judged by the outline alone they land tilted on a wall or a tree (issue #12).
-- long: the engine's own question, which vehicle stands on this square, misses part of it. It knows the outline only,
-- not a shape past it (a trailer's nose, but also a vanilla pickup's bumper, 0.02-0.03 tiles: anything that touches
-- counts, user decision 2026-12-30, issue #15), and it looks at the chunks within 4 tiles of the square's corner only
-- (IsoGridSquare.java:9144-9164), so it can miss an end more than 3 tiles from the centre (far: the outline gets there,
-- its height counted, half the vehicle's: VehiclePoly.java:62-86, which a lean turns into length).
-- Kept per script: its shapes never change in a running game.
-- shortcut: a "mesh" shape is skipped (its points cannot be read from Lua), upgrade when a vehicle has one: 0 of the
-- 1191 vehicles in vanilla and the local Workshop cache (2026-12-28).
local bodies = {}
local function bodyOf(script)
    if not script or bodies[script] then return script and bodies[script] end
    local e, centre = script:getExtents(), script:getCenterOfMassOffset()
    if not e then return nil end
    local body = { all = {}, parts = {}, half = 0, back = 0, front = 0, reach = 0 }
    local function add(at, edges, r)
        local x, y, z = at:x(), at:y(), at:z()
        local h = { r, r, r }
        if edges then
            for i = 1, 3 do h[i] = math.abs(edges[1][i]) + math.abs(edges[2][i]) + math.abs(edges[3][i]) end
        end
        body.half = math.max(body.half, math.abs(x) + h[1])
        body.back, body.front = math.max(body.back, h[3] - z), math.max(body.front, h[3] + z)
        local fx, fy, fz = math.abs(x) + h[1], math.abs(y) + h[2], math.abs(z) + h[3]
        body.reach = math.max(body.reach, math.sqrt(fx * fx + fy * fy + fz * fz))
        body.long = body.long or fx * fx + fz * fz > 9 or math.abs(x - centre:x()) + h[1] > e:x() / 2 + TOUCH
            or math.abs(z - centre:z()) + h[3] > e:z() / 2 + TOUCH
        body.all[#body.all + 1] = { x = x, y = y, z = z, edges = edges, r = r }
    end
    add(centre, halfEdges(e, nil), nil)
    body.far = body.half ^ 2 + math.max(body.back, body.front) ^ 2 + (e:y() / 2) ^ 2 > 8.9 -- only the outline is in
    -- yet; not 9: the engine's is up to 0.01 tiles old (WorldSimulation.java:271-280)
    local chassis = script:getPhysicsChassisShape()
    if script:useChassisPhysicsCollision() and chassis:x() > 0 then -- 0 x 0 when the script gives none
        add(centre, halfEdges(chassis, nil), nil)
    end
    for i = 0, script:getPhysicsShapeCount() - 1 do
        local s = script:getPhysicsShape(i)
        local kind = s:getTypeString()
        if kind == "box" then
            add(s:getOffset(), halfEdges(s:getExtents(), s:getRotate()), nil)
        elseif kind == "sphere" then
            add(s:getOffset(), nil, s:getRadius())
        end
    end
    for i = 2, #body.all do body.parts[i - 1] = body.all[i] end
    if #body.all == 1 then body.parts = body.all end -- the outline collides only when nothing else does
    -- the engine's outline stands from the wheels to half the height, not around the centre of mass (VehiclePoly.java:65-86)
    body.look = { { x = centre:x(), y = e:y() / 4, z = centre:z(),
        edges = { { e:x() / 2, 0, 0 }, { 0, e:y() / 4, 0 }, { 0, 0, e:z() / 2 } } } }
    if body.long then
        for i, p in ipairs(body.parts) do body.look[i + 1] = p end
    end
    bodies[script] = body
    return body
end

-- Half the width of a VehicleScript's vehicle, its reach backwards and its reach ahead, in tiles from its centre; nil
-- without a script.
function Footprint.size(script)
    local body = bodyOf(script)
    if not body then return nil end
    return body.half, body.back, body.front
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

-- These parts (bodyOf) of a vehicle in the world as they stand now, seen from above: { x, y, hx, hy (how far it gets
-- along x and y), r } or { x, y, hx, hy, sides = { { x, y, ax, ay (across one of the box's edges, 1 long; the same without
-- sign), half (how far the box gets that way) } } }. Each TOUCH smaller than it is, so that touching does not count.
local function standing(vehicle, parts)
    local at, axes = BaseVehicle.allocVector3f(), {}
    vehicle:getWorldPos(0, 0, 0, at)
    local ox, oy = at:x(), at:y()
    for i = 1, 3 do -- 100 tiles along each axis: world positions are floats, good to 0.001 at x 12000
        vehicle:getWorldPos(i == 1 and 100 or 0, i == 2 and 100 or 0, i == 3 and 100 or 0, at)
        axes[i] = { x = (at:x() - ox) / 100, y = (at:y() - oy) / 100 }
    end
    BaseVehicle.releaseVector3f(at)
    local function flat(x, y, z)
        return axes[1].x * x + axes[2].x * y + axes[3].x * z, axes[1].y * x + axes[2].y * y + axes[3].y * z
    end
    local out = {}
    for i, p in ipairs(parts) do
        local x, y = flat(p.x, p.y, p.z)
        local r = (p.r or 0) - TOUCH
        local part, edges = { x = ox + x, y = oy + y, hx = r, hy = r, r = p.r and r, sides = {} }, {}
        for j, e in ipairs(p.edges or {}) do
            local ex, ey = flat(e[1], e[2], e[3])
            edges[j] = { x = ex, y = ey }
            part.hx, part.hy = part.hx + math.abs(ex), part.hy + math.abs(ey)
        end
        for _, e in ipairs(edges) do
            local length = math.sqrt(e.x * e.x + e.y * e.y)
            if length > 0 then -- an upright edge is a point from above
                local nx, ny, half = -e.y / length, e.x / length, -TOUCH
                for _, o in ipairs(edges) do half = half + math.abs(o.x * nx + o.y * ny) end
                part.sides[#part.sides + 1] = { x = nx, y = ny, ax = math.abs(nx), ay = math.abs(ny), half = half }
            end
        end
        out[i] = part
    end
    return out
end

-- Whether a box (its sides, standing) and ground hx, hy wide each way, dx, dy from its middle, lie apart across one of
-- the box's own edges.
local function apart(sides, dx, dy, hx, hy)
    for _, n in ipairs(sides) do
        if math.abs(dx * n.x + dy * n.y) >= hx * n.ax + hy * n.ay + n.half then return true end
    end
    return false
end

-- Whether any of these parts (standing) lies over the ground from (x1, y1) to (x2, y2).
-- Most ground is out of a part's reach along x or y: asked first, as `under` asks for every square around a vehicle.
local function covers(parts, x1, y1, x2, y2)
    local mx, my, hx, hy = (x1 + x2) / 2, (y1 + y2) / 2, (x2 - x1) / 2, (y2 - y1) / 2
    for _, p in ipairs(parts) do
        local dx, dy = p.x - mx, p.y - my
        local gx, gy = math.abs(dx) - hx, math.abs(dy) - hy
        if gx < p.hx and gy < p.hy then
            if p.r then
                gx, gy = math.max(gx, 0), math.max(gy, 0)
                if gx * gx + gy * gy < p.r * p.r then return true end
            elseif not apart(p.sides, dx, dy, hx, hy) then
                return true
            end
        end
    end
    return false
end

-- Whether the vehicle's outline, as the engine has it, lies over a square of box. The engine compares the floor with
-- getZ(), which is not always the floor (Rules.vehicleFloor), so it gets its own back.
local function outlineOver(vehicle, box)
    local floor = math.floor(vehicle:getZ())
    for x = box.x1, box.x2 do
        for y = box.y1, box.y2 do
            if vehicle:isIntersectingSquare(x, y, floor) then return true end
        end
    end
    return false
end

-- Whether a long vehicle (bodyOf) standing on floor z lies over box, or any vehicle made a moment ago: without a current
-- square yet, the engine finds it on none, so its outline counts as a box. Asked once for the whole box, after the
-- squares: the cursor asks every frame, so most of a full car park is passed over by its distance. The outline is asked
-- again only where the squares cannot have found it: an end far away, or a height (getZ) that is not the floor.
local function longOver(box, z)
    local hx, hy = (box.x2 + 1 - box.x1) / 2, (box.y2 + 1 - box.y1) / 2
    local list = getCell():getVehicles():iterator()
    while list:hasNext() do
        local v = list:next()
        local body = bodyOf(v:getScript())
        if body and math.abs(v:getX() - box.x1 - hx) < hx + body.reach
            and math.abs(v:getY() - box.y1 - hy) < hy + body.reach then
            local fresh = not v:getCurrentSquare()
            if (body.long or fresh) and M.Rules.vehicleFloor(v) == z
                and (covers(standing(v, fresh and body.all or body.parts), box.x1, box.y1, box.x2 + 1, box.y2 + 1)
                    or (body.far or math.floor(v:getZ()) ~= z) and outlineOver(v, box)) then
                return true
            end
        end
    end
    return false
end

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
-- A parked vehicle is in the way with its whole body, the way it stands (longOver).
function Footprint.clear(script, x, y, z, dir, leaving)
    local half, back, front = Footprint.size(script)
    if not half then return "NO_SCRIPT" end
    local box = Footprint.box(x, y, dir, half, back, front)
    local centre = cellSquare(x, y, z)
    if centre and not centre:isOutside() then return "INDOORS", box end
    return Footprint.blocked(cellSquare, box, z, leaving) or (longOver(box, z) and "VEHICLE" or nil), box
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

-- The squares under a vehicle parked on floor z, the way it faces and leans: packing asks about those, the capture cursor
-- colours them. Under its outline as the engine has it, plus, for a long one (bodyOf), under its whole body. No room
-- around it: a vehicle parked beside a safehouse is not in it. Where floor z has no square (a nose over the edge of a
-- roof) the ground's stands for it: a safehouse holds every floor. Looks no farther than the vehicle gets, and one square
-- more around: the engine's outline is up to 0.01 tiles old (WorldSimulation.java:271-280). Asked every tick while packing
-- (ISPackVehicleAction.isValid).
function Footprint.under(vehicle, z)
    local body = bodyOf(vehicle:getScript())
    local parts = body and standing(vehicle, body.look) or {}
    local x1, y1 = vehicle:getX(), vehicle:getY()
    local x2, y2 = x1, y1
    for _, p in ipairs(parts) do
        x1, y1 = math.min(x1, p.x - p.hx), math.min(y1, p.y - p.hy)
        x2, y2 = math.max(x2, p.x + p.hx), math.max(y2, p.y + p.hy)
    end
    table.remove(parts, 1) -- the outline: the engine's own is asked
    local floor = math.floor(vehicle:getZ())
    local out = {}
    for x = math.floor(x1) - 1, math.floor(x2) + 1 do
        for y = math.floor(y1) - 1, math.floor(y2) + 1 do
            if covers(parts, x, y, x + 1, y + 1) or vehicle:isIntersectingSquare(x, y, floor) then
                out[#out + 1] = cellSquare(x, y, z) or cellSquare(x, y, 0)
            end
        end
    end
    return out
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
