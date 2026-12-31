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
require "TimedActions/ISWashClothing"
require "TimedActions/ISWashYourself"
require "TimedActions/ISEatFoodAction"
require "TimedActions/ISTakePillAction"
require "TimedActions/ISCutHair"
require "TimedActions/ISReloadWeaponAction"
require "TimedActions/ISChamberRound"
require "TimedActions/ISDestroyStuffAction"
require "BuildingObjects/TimedActions/ISWallpaperAction"
require "Moveables/ISMoveableSpriteProps"
local M = MinidoracatPackThrow

local function notCargo(item) return not M.inCapsule(item) end
local function whole(item) return not item:isBroken() and notCargo(item) end

-- The predicate comes first, or after a type or tag. The engine takes only `true` for a yes, and passes the predicate
-- the argument of an "EvalArg" search as well.
local function byPredicate(search, inv, predicate, ...)
    return search(inv, function(...) return predicate(...) == true and notCargo((...)) end, ...)
end
local function byWhatAndPredicate(search, inv, what, predicate, ...)
    return search(inv, what, function(...) return predicate(...) == true and notCargo((...)) end, ...)
end

-- The engine's yes-or-no search for a type skips broken items (ItemContainer.java:800-837).
local function hasWhole(inv, what) return inv:getFirstTypeEvalRecurse(what, whole) ~= nil end

local function countOf(_, inv, what) return inv:getCountTypeEvalRecurse(what, notCargo) end
-- (what, search bags too): without the second it never leaves the main inventory, so it cannot meet cargo
local function bagsToo(answer)
    return function(search, inv, ...)
        local what, recurse = ...
        if recurse ~= true then return search(inv, ...) end
        return answer(search, inv, what)
    end
end
-- (what, skip broken ones, search bags too), the only way vanilla's Lua asks
local function firstOf(name)
    return function(search, inv, ...)
        local what, skipBroken, recurse = ...
        if recurse ~= true then return search(inv, ...) end
        return inv[name](inv, what, skipBroken and whole or notCargo)
    end
end

-- The best of a list by compare(a, b) > 0, the first one of equals (ItemContainer.getBestRecurse)
local function best(list, compare)
    local top
    for i = 0, list:size() - 1 do
        local item = list:get(i)
        if not top or compare(item, top) > 0 then top = item end
    end
    return top
end

local function withoutCargo(list)
    local kept = ArrayList.new()
    for i = 0, (list and list:size() or 0) - 1 do
        if notCargo(list:get(i)) then kept:add(list:get(i)) end
    end
    return kept
end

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
    getFirstTypeEvalArgRecurse = byWhatAndPredicate,
    getCountTypeEvalRecurse = byWhatAndPredicate,
    getCountEvalRecurse = byPredicate,
    getBestEvalRecurse = byPredicate,
    getBestEvalArgRecurse = byPredicate,
    getAllTypeRecurse = function(_, inv, what, ...) return inv:getAllTypeEvalRecurse(what, notCargo, ...) end,
    getAllTagRecurse = function(_, inv, tag, ...) return inv:getAllTagEvalRecurse(tag, notCargo, ...) end,
    containsTagRecurse = function(_, inv, tag) return inv:getFirstTagEvalRecurse(tag, notCargo) ~= nil end,
    getItemCountRecurse = countOf,
    getCountTypeRecurse = countOf,
    getItemCount = bagsToo(countOf),
    getItemsFromType = bagsToo(function(_, inv, what) return inv:getAllTypeEvalRecurse(what, notCargo) end),
    getItemFromType = firstOf("getFirstTypeEvalRecurse"),
    getItemFromTag = firstOf("getFirstTagEvalRecurse"),
    -- The main inventory only, where the reload menus put the rounds first: the caller tells the client that the item left
    -- the main inventory, so one taken out of a bag would stay on the player's screen (ISChamberRound.lua:53-56)
    RemoveOneOf = function(search, inv, what) return search(inv, what, false) end,
    -- of the class HandWeapon: the fullest magazine that fits (HandWeapon.java:2073-2075, which searches in Java)
    getBestMagazine = function(_, gun, chr)
        local what = gun:getMagazineType()
        if not what or what == "" then return nil end
        return best(chr:getInventory():getAllTypeEvalRecurse(what, notCargo),
            function(a, b) return a:getCurrentAmmoCount() - b:getCurrentAmmoCount() end)
    end,
    -- of the class InventoryContainer: a loop that opens every bag it meets walks past a loaded capsule
    IsInventoryContainer = function(search, bag) return not M.isLoaded(bag) and search(bag) end,
    getFirstTagRecurse = function(_, inv, tag) return inv:getFirstTagEvalRecurse(tag, notCargo) end,
    getFirstTypeRecurse = function(_, inv, what) return inv:getFirstTypeEvalRecurse(what, notCargo) end,
    contains = function(search, inv, ...)
        local what, recurse, more = ...
        if type(what) ~= "string" or recurse ~= true or more ~= nil then return search(inv, ...) end
        return hasWhole(inv, what)
    end,
    containsTypeRecurse = function(_, inv, what) return hasWhole(inv, what) end,
    getBestTypeEvalRecurse = function(_, inv, what, compare)
        return best(inv:getAllTypeEvalRecurse(what, notCargo), compare)
    end,
    -- The two searches of ISRepairEngine, for its engine parts only: AnyCar runs its own jobs inside that action, counts
    -- their materials another way and takes them with getSomeTypeRecurse; skipping cargo there would repair for free.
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
    engineParts = function(search, inv, what, ...)
        if what ~= "EngineParts" then return search(inv, what, ...) end
        return inv:getSomeTypeEvalRecurse(what, notCargo, ...)
    end,
    getSomeTypeRecurse = function(_, inv, what, ...) return inv:getSomeTypeEvalRecurse(what, notCargo, ...) end,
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

-- `...`: what the function returned, however many (none too), or the error and its trace
local function restore(methods, saved, ok, ...)
    for key, search in pairs(saved) do methods[key] = search end
    if not ok then error(...) end
    return ...
end

-- `searches`: the methods of `class` (ItemContainer mostly) that owner[name] searches with; `method = "answer"` where
-- the answer in `skipping` has another name than the method. Never for a timed action's `new`: to send the action to the
-- server, the engine reads the names of its parameters (NetTimedAction.java:41-51), and this wrapper has none.
function M.hideCargo(class, owner, name, searches)
    local original = owner[name]
    owner[name] = function(...)
        local methods, saved = __classmetatables[class.class].__index, {}
        for key, how in pairs(searches) do
            if type(key) == "number" then key = how end
            local search, answer = methods[key], skipping[how]
            saved[key] = search
            methods[key] = function(object, ...) return answer(search, object, ...) end
        end
        return restore(methods, saved, pcall(original, ...))
    end
end

-- Repairing an engine counts and removes the parts itself, and washing a vehicle empties the bottles (ISRepairEngine.lua
-- complete; ISWashVehicle.lua getWaterItems): no transfer, so the cargo lock never saw the cargo they used up (issue #14).
M.hideCargo(ItemContainer, ISRepairEngine, "complete", { "getNumberOfItem", getSomeTypeRecurse = "engineParts" })
M.hideCargo(ItemContainer, ISWashVehicle, "getWaterAmountForPlayer", { "getAllEvalRecurse" })
M.hideCargo(ItemContainer, ISWashVehicle, "useWater", { "getAllEvalRecurse" })
-- Fixing a generator looks for the scrap to use up when it is done, then for the next one (ISFixGenerator.lua:36-77);
-- cleaning asks on every tick whether there is still something to clean with (issue #16).
M.hideCargo(ItemContainer, ISFixGenerator, "isValid", { "containsTypeRecurse" })
M.hideCargo(ItemContainer, ISFixGenerator, "continueFixing", { "getFirstTypeRecurse" })
M.hideCargo(ItemContainer, ISFixGenerator, "complete", { "getFirstTypeRecurse" })
M.hideCargo(ItemContainer, ISCleanBlood, "isValid", { "containsEvalRecurse", "containsTagEval" })
M.hideCargo(ItemContainer, ISCleanGraffiti, "isValid", { "containsEvalRecurse", "containsTagEval" })

-- issue #17. Washing takes the soap when it is done, from the list its `new` makes. Only washing asks for that list, so it
-- leaves cargo out for good. The engine counts the soap for the menu itself and passes its own list on
-- (ISWorldObjectContextMenuLogic.java:4697-4785,4848).
local items = __classmetatables[ItemContainer.class].__index
local getSoapList = items.getSoapList
items.getSoapList = function(...) return withoutCargo(getSoapList(...)) end
for _, class in ipairs({ ISWashClothing, ISWashYourself }) do
    local remaining = class.GetSoapRemaining
    class.GetSoapRemaining = function(soaps) return remaining(withoutCargo(soaps)) end
end
-- A spoon or fork makes eating faster and more pleasant. `new` finds them and asks here which one to use.
local getSecondItem = ISEatFoodAction.getSecondItem
function ISEatFoodAction:getSecondItem()
    local inv = self.character:getInventory()
    if M.inCapsule(self.spoon) then
        self.spoon = inv:getFirstTagEvalRecurse(ItemTag.SPOON, whole) or inv:getFirstTypeEvalRecurse("Base.Spoon", whole)
    end
    if M.inCapsule(self.fork) then
        self.fork = inv:getFirstTagEvalRecurse(ItemTag.FORK, whole) or inv:getFirstTypeEvalRecurse("Base.Fork", whole)
    end
    return getSecondItem(self)
end
-- Smoking uses up the lighter where it lies, hair gel and wallpaper paste go the same way.
M.hideCargo(ItemContainer, ISEatFoodAction, "getRequiredItem", { "getFirstTypeEvalRecurse" })
M.hideCargo(ItemContainer, ISTakePillAction, "getRequiredItem", { "getFirstTypeEvalRecurse" })
M.hideCargo(ItemContainer, ISCutHair, "complete", { "getItemFromType", "getFirstTagRecurse" })
M.hideCargo(ItemContainer, ISWallpaperAction, "complete", { "getFirstTagRecurse" })
-- Reloading: the loose rounds counted, the round taken, and the magazine picked by the reload key.
M.hideCargo(ItemContainer, ISReloadWeaponAction, "initVars", { "getItemCountRecurse" })
M.hideCargo(ItemContainer, ISChamberRound, "chamberRound", { "RemoveOneOf" })
M.hideCargo(HandWeapon, ISReloadWeaponAction, "BeginAutomaticReload", { "getBestMagazine" })
M.hideCargo(HandWeapon, ISReloadWeaponAction, "ReloadBestMagazine", { "getBestMagazine" })
-- Demolishing asks again for a sledgehammer when it is done, on the server too.
M.hideCargo(ItemContainer, ISDestroyStuffAction, "hasSledgehammerInRange", { "getFirstEvalRecurse" })
-- Picking up, taking apart and repairing furniture: the tools, and the parts a repair counts and removes on the server.
for name, searches in pairs({
    hasTool = { "getFirstTypeRecurse" },
    hasScrapTool = { "getFirstTypeEvalRecurse", "getFirstTypeRecurse" },
    hasRepairTool = { "getFirstTypeEvalRecurse", "getFirstTypeRecurse" },
    checkForRepairPart = { "getFirstTypeEvalRecurse", "getItemCountRecurse" },
    consumeRepairPart = { "getFirstTypeEvalRecurse", "getItemCountRecurse" },
}) do
    M.hideCargo(ItemContainer, ISMoveableSpriteProps, name, searches)
end
M.hideCargo(ItemContainer, ISThumpableSpriteProps, "getInfoPanelDescription", { "containsTagEvalRecurse" })
M.hideCargo(ItemContainer, ISThumpableSpriteProps, "walkToAndEquip", { "getFirstTagEvalRecurse" })
