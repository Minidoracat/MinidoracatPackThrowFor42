-- Ground capsules: the cursor may plan a move. The action and landing only accept the player's actual position.
require "MinidoracatPackThrow/Rules"
local M = MinidoracatPackThrow
local Rules, Footprint = M.Rules, M.Footprint
local Press = {}
M.Press = Press

function Press.ground(item)
    local wo = item and item:getWorldItem()
    return wo and wo:getSquare()
end

local function outside(box, x, y)
    return x < box.x1 or x > box.x2 or y < box.y1 or y > box.y2
end

-- Prefer staying put, otherwise walk to the closest clear contact square. Pathfinding runs only on click.
local function station(player, ground, box, preview)
    local here = player:getCurrentSquare()
    local z = ground:getZ()
    if not here or here:getZ() ~= z or player:getVehicle() then return nil end
    if outside(box, here:getX(), here:getY()) and here:canReachTo(ground) then return here end
    if not preview then return nil end
    local cx, cy = ground:getX(), ground:getY()
    local px, py = player:getX(), player:getY()
    local best, distance
    for x = cx - 1, cx + 1 do
        for y = cy - 1, cy + 1 do
            if outside(box, x, y) then
                local dx, dy = x + 0.5 - px, y + 0.5 - py
                local d = dx * dx + dy * dy
                if not distance or d < distance then
                    local sq = getCell():getGridSquare(x, y, z)
                    if sq and sq:isFree(true) and not sq:getVehicleContainer() and sq:canReachTo(ground) then
                        best, distance = sq, d
                    end
                end
            end
        end
    end
    return best
end

-- Only a 6 x 8 or larger reserved box covers every contact square at every aim within three tiles.
local function rangeOf(box, dir)
    local w, l = box.x2 - box.x1 + 1, box.y2 - box.y1 + 1
    if dir == "E" or dir == "W" then w, l = l, w end
    if w >= 6 and l >= 8 then return math.min(Rules.THROW_RANGE, l / 2 + 1) end
    return Rules.PRESS_RANGE
end

-- Returns reason, footprint, facing, station. Never trust a client-supplied station, direction or range.
function Press.check(player, ground, rec, x, y, z, preview)
    if not ground then return "NO_CAPSULE" end
    if not rec then return "NO_SNAPSHOT" end
    if rec.kind == "animal" then return "WRONG_ITEM" end
    local gx, gy = ground:getX(), ground:getY()
    if type(x) ~= "number" or type(y) ~= "number" or x ~= math.floor(x) or y ~= math.floor(y)
        or z ~= ground:getZ() then return "TOO_FAR" end
    local dx, dy = x - gx - 0.5, y - gy - 0.5
    local dist = dx * dx + dy * dy
    if dist > Rules.THROW_RANGE * Rules.THROW_RANGE then return "TOO_FAR" end
    local dir = Footprint.dirOf(dx, dy)
    local sc = rec.script and getScriptManager():getVehicle(rec.script)
    if not sc then return "SCRIPT_MISSING" end
    local why, box = Footprint.clear(sc, x, y, z, dir, preview and player or nil)
    if not box then return "SCRIPT_MISSING" end
    local range = rangeOf(box, dir)
    if dist > range * range then return "TOO_FAR", box end
    if dist > Rules.PRESS_RANGE * Rules.PRESS_RANGE then
        local sight = tostring(LosUtil.lineClear(getCell(), gx, gy, z, x, y, z, false))
        if sight == "Blocked" then return "NO_SIGHT", box end
        -- A window or a closed door can let light through but not the capsule.
        if (sight ~= "Clear" and sight ~= "ClearThroughOpenDoor") or LosUtil.lineClearCollide(x, y, z, gx, gy, z, false) then
            return "WALL", box
        end
    end
    if outside(box, gx, gy) and Rules.safehouseWhyNot(player, { x1 = gx, x2 = gx, y1 = gy, y2 = gy }, z, nil) then
        return "CAPSULE_SAFEHOUSE", box
    end
    why = Rules.safehouseWhyNot(player, box, z, nil) or why
    if why then return why, box end
    local stand = station(player, ground, box, preview)
    if not stand then return "PRESS_STAND", box end
    return nil, box, dir, stand
end

return Press
