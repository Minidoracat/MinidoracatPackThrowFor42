-- Pack & Throw: vanilla actions that pick what they use themselves skip cargo inside a loaded capsule (client, SP,
-- server). They search every bag the player carries, so they could pick cargo: the cargo lock then refuses to move it and
-- nobody can use their own item while carrying such a capsule (issue #11), or the action takes it without moving it at all.
-- While a function wrapped here runs, the searches named for it skip cargo; they are vanilla's again when it ends, also
-- after an error, so nothing else searches differently. A search swapped by two functions, one calling the other, still
-- answers right: each one below gives the same result over itself as over vanilla's.
-- The menus are wrapped in client/MinidoracatPackThrow/CargoLock.lua. The actions at the end search again while they run,
-- and use items up on the server in MP.
require "MinidoracatPackThrow/Core"
require "Vehicles/TimedActions/ISRepairEngine"
require "Vehicles/TimedActions/ISWashVehicle"
require "TimedActions/ISFixGenerator"
require "TimedActions/ISCleanBlood"
require "TimedActions/ISCleanGraffiti"
local M = MinidoracatPackThrow

local function notCargo(item) return not M.inCapsule(item) end

-- The predicate comes first, or after a type or tag. The engine takes only `true` for a yes.
local function byPredicate(search, inv, predicate, ...)
    return search(inv, function(item) return predicate(item) == true and notCargo(item) end, ...)
end
local function byWhatAndPredicate(search, inv, what, predicate, ...)
    return search(inv, what, function(item) return predicate(item) == true and notCargo(item) end, ...)
end

-- The engine's yes-or-no search for a type skips broken items (ItemContainer.java:800-837).
local function hasWhole(inv, what)
    return inv:getFirstTypeEvalRecurse(what, function(item) return not item:isBroken() and notCargo(item) end) ~= nil
end

-- getSomeTypeRecurse is answered without cargo for these names only (see there)
local SOME = { EngineParts = true, Rope = true, SheetRope = true }

-- What a repair would use, by vanilla's rule (Fixing.java:131-178, which searches in Java): items of the fixer's type in
-- search order until they have uses enough. Fills `list`; returns how many uses, and whether that is enough.
local function gather(chr, fixer, broken, list)
    local name, need, uses = fixer:getFixerName(), fixer:getNumberOfUse(), 0
    chr:getInventory():getAllTypeEvalRecurse(name, function(item)
        if uses >= need or item == broken or item:getFullType() ~= name or M.inCapsule(item) then return false end
        local n = instanceof(item, "DrainableComboItem") and item:getCurrentUses() or 1
        if n <= 0 then return false end -- a torch that is kept when empty can go below 0
        uses = uses + n
        return true
    end, list)
    return uses, uses >= need
end

local function firstFixer(chr, fixer, broken)
    local list = ArrayList.new()
    local _, enough = gather(chr, fixer, broken, list)
    return enough and list:get(0) or nil
end

-- search name -> how it is answered without cargo: function(vanilla's method, object, ...)
local skipping = {
    containsEvalRecurse = byPredicate,
    getAllEvalRecurse = byPredicate,
    getFirstEvalRecurse = byPredicate,
    getFirstTagEvalRecurse = byWhatAndPredicate,
    getFirstTypeEvalRecurse = byWhatAndPredicate,
    getAllTagEvalRecurse = byWhatAndPredicate,
    getAllTypeEvalRecurse = byWhatAndPredicate,
    containsTagEvalRecurse = byWhatAndPredicate,
    containsTagEval = byWhatAndPredicate, -- goes into bags too, whatever its name says (ItemContainer.java:1206,1567)
    getFirstTagRecurse = function(_, inv, tag) return inv:getFirstTagEvalRecurse(tag, notCargo) end,
    getFirstTypeRecurse = function(_, inv, what) return inv:getFirstTypeEvalRecurse(what, notCargo) end,
    contains = function(search, inv, ...)
        local what, recurse, more = ...
        if type(what) ~= "string" or recurse ~= true or more ~= nil then return search(inv, ...) end
        return hasWhole(inv, what)
    end,
    containsTypeRecurse = function(_, inv, what) return hasWhole(inv, what) end,
    getBestTypeEvalRecurse = function(_, inv, what, compare)
        local list, best = inv:getAllTypeEvalRecurse(what, notCargo), nil
        for i = 0, list:size() - 1 do
            local item = list:get(i)
            if not best or compare(item, best) > 0 then best = item end
        end
        return best
    end,
    -- The two searches of ISRepairEngine, for its engine parts only (the second also for the ropes of onAddSheetRope):
    -- AnyCar runs its own jobs inside that action, counts their materials another way and takes them with
    -- getSomeTypeRecurse; skipping cargo there would repair for free.
    -- The count goes one bag deep, like vanilla's (ItemContainer.java:492-510).
    getNumberOfItem = function(search, inv, ...)
        local what, _, inBags = ...
        if what ~= "EngineParts" or inBags ~= true then return search(inv, ...) end
        local n, items = search(inv, what), inv:getItems()
        for i = 0, items:size() - 1 do
            local item = items:get(i)
            if instanceof(item, "InventoryContainer") and not M.isLoaded(item) then n = n + search(item:getInventory(), what) end
        end
        return n
    end,
    getSomeTypeRecurse = function(search, inv, what, ...)
        if not SOME[what] then return search(inv, what, ...) end
        return inv:getSomeTypeEvalRecurse(what, notCargo, ...)
    end,
    -- of the class Fixing
    haveThisFixer = function(_, _, chr, fixer, broken) return firstFixer(chr, fixer, broken) end,
    haveGlobalItem = function(_, fixing, chr)
        local global = fixing:getGlobalItem()
        return global and firstFixer(chr, global, nil) or nil
    end,
    countUses = function(_, _, chr, fixer, broken)
        local uses = gather(chr, fixer, broken, ArrayList.new())
        return uses
    end,
    getRequiredItems = function(_, fixing, chr, fixer, broken)
        local list = ArrayList.new()
        for _, each in ipairs({ fixer, fixing:getGlobalItem() }) do -- the global one may be nil
            local _, enough = gather(chr, each, broken, list)
            if not enough then return nil end
        end
        return list
    end,
}

-- `searches`: the methods of `class` (ItemContainer or Fixing) that owner[name] searches with.
function M.hideCargo(class, owner, name, searches)
    local original = owner[name]
    owner[name] = function(...)
        local methods, saved = __classmetatables[class.class].__index, {}
        for _, key in ipairs(searches) do
            local search, answer = methods[key], skipping[key]
            saved[key] = search
            methods[key] = function(object, ...) return answer(search, object, ...) end
        end
        local ok, res, trace = pcall(original, ...)
        for key, search in pairs(saved) do methods[key] = search end
        if not ok then error(res, trace) end
        return res
    end
end

-- Repairing an engine counts and removes the parts itself, and washing a vehicle empties the bottles (ISRepairEngine.lua
-- complete; ISWashVehicle.lua getWaterItems): no transfer, so the cargo lock never saw the cargo they used up (issue #14).
M.hideCargo(ItemContainer, ISRepairEngine, "complete", { "getNumberOfItem", "getSomeTypeRecurse" })
M.hideCargo(ItemContainer, ISWashVehicle, "getWaterAmountForPlayer", { "getAllEvalRecurse" })
M.hideCargo(ItemContainer, ISWashVehicle, "useWater", { "getAllEvalRecurse" })
-- Fixing a generator looks for the scrap to use up when it is done, then for the next one (ISFixGenerator.lua:36-77);
-- cleaning asks on every tick whether there is still something to clean with (issue #16).
M.hideCargo(ItemContainer, ISFixGenerator, "isValid", { "containsTypeRecurse" })
M.hideCargo(ItemContainer, ISFixGenerator, "continueFixing", { "getFirstTypeRecurse" })
M.hideCargo(ItemContainer, ISFixGenerator, "complete", { "getFirstTypeRecurse" })
M.hideCargo(ItemContainer, ISCleanBlood, "isValid", { "containsEvalRecurse", "containsTagEval" })
M.hideCargo(ItemContainer, ISCleanGraffiti, "isValid", { "containsEvalRecurse", "containsTagEval" })
