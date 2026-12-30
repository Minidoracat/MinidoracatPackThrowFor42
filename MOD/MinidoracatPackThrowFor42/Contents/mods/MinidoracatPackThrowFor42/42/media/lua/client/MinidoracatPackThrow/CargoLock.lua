-- Pack & Throw (client): cargo inside a loaded capsule stays there until the vehicle is unpacked. This is the
-- player-facing side only; the server puts back anything that leaves (server/MinidoracatPackThrow/Guard.lua).
--   * every vanilla way of taking an item out (drag, loot all, grab, eat/drink/equip/reload/craft, which all move the
--     item into the main inventory first) is an ISInventoryTransferAction: refuse it and say why;
--   * the context menu of cargo shows only that hint;
--   * capsule containers are not offered to crafting and building (ISInventoryPaneContextMenu.getContainers);
--   * refuelling, siphoning, filling cans at a gas pump, working on a vehicle (repairs, parts, tires, washing, burnt
--     wrecks) and the world menu's jobs (battery charger, generator, lamps, plumbing, burning a corpse, campfires, sheets
--     and ropes on windows, cleaning) neither offer nor pick anything inside a capsule (M.hideCargo, below).
-- Sandbox AllowCargoTakeOut opens the first two for a capsule whose record is a confirmed PACKED one (Rules.cargoOpen);
-- the last two still use nothing inside a capsule, and nothing can be put in (MaxItemSize).
-- The inventory and loot windows show no container button for a loaded capsule or sphere whose container is empty.
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/HideCargo"
require "MinidoracatPackThrow/Rules"
require "MinidoracatPackThrow/Info"
require "TimedActions/ISInventoryTransferAction"
require "ISUI/ISInventoryPaneContextMenu"
local M = MinidoracatPackThrow
local CargoLock = { notices = 0 }
M.CargoLock = CargoLock

local lastHalo = 0
function CargoLock.notify(player)
    CargoLock.notices = CargoLock.notices + 1
    local now = getTimestampMs()
    if player and now - lastHalo > 1500 then
        lastHalo = now
        HaloTextHelper.addBadText(player, getText("IGUI_MinidoracatPackThrow_CargoLocked"))
    end
end

local function takeOut() return M.Rules.sandbox().AllowCargoTakeOut == true end

-- capsuleId -> may its cargo leave, from the last answer. Kept while Info asks again after the server rewrote the
-- record (every take does), so a loot-all queue is not cut off halfway; a write that ends it closes it (Info.drop).
local open = {}

function CargoLock.close(capsuleId) open[capsuleId] = nil end

-- True when every loaded capsule around `container` lets its cargo out. Closed until the first answer arrives.
function CargoLock.open(container)
    if not takeOut() then return false end
    local holder = container and container:getContainingItem()
    while holder do
        if M.isLoaded(holder) then
            local id = holder:getID()
            local r = M.Info.get(id)
            if r then open[id] = r.ok == true and M.Rules.cargoOpen(r) end
            if open[id] ~= true then return false end
        end
        local c = holder:getContainer()
        holder = c and c:getContainingItem()
    end
    return true
end

local isValid = ISInventoryTransferAction.isValid
function ISInventoryTransferAction:isValid()
    if self.srcContainer and M.isCapsuleContainer(self.srcContainer) and not CargoLock.open(self.srcContainer) then
        CargoLock.notify(self.character)
        return false
    end
    return isValid(self)
end

local getContainers = ISInventoryPaneContextMenu.getContainers
ISInventoryPaneContextMenu.getContainers = function(character)
    return M.withoutCapsules(getContainers(character))
end

-- The engine asks whether the player carries a can to fill before it calls doFillFuelMenu (below), with this same test
-- (ISWorldObjectContextMenuLogic.java:534-537, predicateStoreFuel). With one in a capsule only, the menu would leave out
-- vanilla's "no container" line.
local function canFill(item)
    local fluid = item:getFluidContainer()
    if not fluid or M.inCapsule(item) then return false end
    return fluid:isEmpty() or (fluid:contains(Fluid.Petrol) and fluid:getAmount() < fluid:getCapacity() and not item:isBroken())
end

local function notCargo(item) return not M.inCapsule(item) end
local function whole(item) return not item:isBroken() and notCargo(item) end
local function petrol(litres)
    return function(item)
        local fluid = item:getFluidContainer()
        return fluid ~= nil and fluid:contains(Fluid.Petrol) and fluid:getAmount() > litres and notCargo(item)
    end
end

-- The same for cleaning: the engine looked for the liquid and the tool (:514-519). canCleanBlood repeats its test;
-- canCleanGraffiti leaves out how much petrol that takes.
Events.OnPreFillWorldObjectContextMenu.Add(function(playerNum)
    local fetch, player = ISWorldObjectContextMenu.fetchVars, getSpecificPlayer(playerNum)
    local inv = player:getInventory()
    if fetch.haveFuel and not inv:containsEvalRecurse(canFill) then fetch.haveFuel = nil end
    if fetch.haveBlood and not ISWorldObjectContextMenu.canCleanBlood(player, fetch.haveBlood) then fetch.haveBlood = nil end
    if fetch.haveGraffiti and not (ISWorldObjectContextMenu.canCleanGraffiti(player, fetch.haveGraffiti)
        and inv:containsEvalRecurse(petrol(ZomboidGlobals.CleanGraffitiPetrolAmount))) then
        fetch.haveGraffiti = nil
    end
end)

-- The other options the engine adds by its own search, cargo included: what each needs outside capsules, by the
-- engine's rule (ISWorldObjectContextMenuLogic.java:1295,1567,1792,2250,2352,2620,2870,2885). Short of it the option
-- stays, greyed out with the reason.
local needs = {
    onFixGenerator = function(inv) return inv:getFirstTypeEvalRecurse("ElectronicsScrap", whole) end,
    onPlumbItem = function(inv)
        return inv:getFirstTypeEvalRecurse("PipeWrench", whole) or inv:getFirstTagEvalRecurse(ItemTag.PIPE_WRENCH, whole)
    end,
    onBurnCorpse = function(inv)
        return inv:containsEvalRecurse(petrol(0.5)) and (inv:getFirstTagEvalRecurse(ItemTag.START_FIRE, notCargo)
            or inv:getFirstTypeEvalRecurse("Lighter", whole) or inv:getFirstTypeEvalRecurse("Matches", whole))
    end,
    onAddSheet = function(inv) return inv:getFirstTypeEvalRecurse("Sheet", whole) end,
    -- (worldobjects, window, player, sheetRope). doSheetRopeOptions adds this one, but the engine tells it about hammers.
    onAddSheetRope = function(inv, option)
        local window = option.param3
        local function enough(what) return inv:getCountTypeEvalRecurse(what, notCargo) >= window:countAddSheetRope() end
        -- a window frame gets one option, for sheet ropes when there are enough: without the cargo's it is for ropes
        if option.param5 and instanceof(window, "IsoWindowFrame") and not enough("SheetRope") and enough("Rope") then
            option.param5, option.name = false, getText("ContextMenu_Add_escape_rope")
        end
        if not enough(option.param5 and "SheetRope" or "Rope") then return false end
        if window:getSprite():getProperties():has("TieSheetRope") then return true end
        -- the engine offers a frame without any hammer: that is not the cargo's fault
        return inv:getFirstTypeEvalRecurse("Nails", whole) and (inv:getFirstTagEvalRecurse(ItemTag.HAMMER, whole)
            or not inv:getFirstTagEvalRecurse(ItemTag.HAMMER, function(item) return not item:isBroken() end))
    end,
}

local function greyOut(context, inv)
    for _, option in ipairs(context.options) do
        for name, has in pairs(needs) do
            if option.param1 == ISWorldObjectContextMenu[name] and not option.notAvailable and not has(inv, option) then
                option.notAvailable = true
                option.toolTip = ISWorldObjectContextMenu.addToolTip()
                option.toolTip.description = getText("IGUI_MinidoracatPackThrow_CargoLocked")
            end
        end
        local sub = option.subOption and context:getSubMenu(option.subOption) -- nil when another mod's submenu is not registered
        if sub then greyOut(sub, inv) end
    end
end

Events.OnFillWorldObjectContextMenu.Add(function(playerNum, context, _, test)
    if not test then greyOut(context, getSpecificPlayer(playerNum):getInventory()) end
end)

-- Vanilla's menus pick the can, tool or material to use at any depth of what the player carries (issues #11, #14 and
-- #16), so each of them searches without cargo (M.hideCargo, with the searches it makes).
-- Wrapped at game start, so it is outside the wrapper tsarslib puts on FillPartMenu when its file loads (its tank
-- trailers ask VehicleUtils.getItems for a can). FillPartMenu and FillMenuOutsideVehicle never call getAllEvalRecurse
-- themselves, and rSemiTruck's wrapper lists the containers for its water tanks with it, so that one stays as it is
-- there. onAddGasoline and onTakeGasoline get their can from getGasCanNotEmpty and getGasCanNotFull.
Events.OnGameStart.Add(function()
    M.hideCargo(ItemContainer, ISVehicleMenu, "FillPartMenu", { "containsEvalRecurse", "getFirstTagRecurse" })
    for _, name in ipairs({ "getGasCanNotEmpty", "getGasCanNotFull", "doAddFuelMenu", "doSiphonFuelMenu" }) do
        M.hideCargo(ItemContainer, ISVehiclePartMenu, name,
            { "containsEvalRecurse", "getAllEvalRecurse", "getFirstEvalRecurse", "getFirstTagRecurse" })
    end
    -- the pump of a gas station
    M.hideCargo(ItemContainer, ISWorldObjectContextMenu, "doFillFuelMenu", { "getAllEvalRecurse" })
    -- the mechanics window: tools, engine parts, tire pump
    M.hideCargo(ItemContainer, ISVehicleMechanics, "getWrench", { "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISVehicleMechanics, "getScrewdriver", { "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISVehicleMechanics, "getTirePump", { "getFirstTypeRecurse" })
    M.hideCargo(ItemContainer, ISVehicleMechanics, "doPartContextMenu", { "getNumberOfItem" })
    M.hideCargo(ItemContainer, ISVehicleMechanics, "onRepairEngine", { "getFirstTypeRecurse" })
    M.hideCargo(ItemContainer, ISVehiclePartMenu, "onInflateTire", { "contains", "getFirstTypeEvalRecurse" })
    -- repairs with materials (vehicle parts, and any other item: it is the same menu)
    M.hideCargo(Fixing, ISInventoryPaneContextMenu, "buildFixingMenu", { "haveThisFixer", "haveGlobalItem", "countUses" })
    M.hideCargo(Fixing, ISInventoryPaneContextMenu, "onFix", { "getRequiredItems" })
    -- burnt vehicles: torch and mask. How much water there is to wash with comes from ISWashVehicle
    M.hideCargo(ItemContainer, ISVehicleMenu, "FillMenuOutsideVehicle", { "containsEvalRecurse", "getBestTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ISVehicleMenu, "onRemoveBurntVehicle", { "getFirstEvalRecurse" })
    -- the world menu: what it lists, then what the option picks
    for name, searches in pairs({
        handleCarBatteryCharger = { "getAllTypeEvalRecurse", "getAllTagEvalRecurse" },
        onAddFuelGenerator = { "getAllEvalRecurse" },
        onFixGenerator = { "getFirstTypeRecurse" },
        doLightSwitchOption = { "containsTagEvalRecurse", "containsTypeRecurse", "getAllTypeEvalRecurse", "getAllEvalRecurse" },
        onLightModify = { "getFirstTagEvalRecurse", "getFirstTypeRecurse" },
        onPlumbItem = { "getFirstTypeEvalRecurse", "getFirstTagEvalRecurse" },
        onBurnCorpse = { "getFirstTagRecurse", "getFirstTypeRecurse", "getFirstEvalRecurse" },
        onAddSheet = { "getFirstTypeRecurse" },
        onAddSheetRope = { "getSomeTypeRecurse", "getFirstTagEvalRecurse", "getFirstTypeRecurse" },
        canCleanBlood = { "containsEvalRecurse", "containsTagEvalRecurse" },
        doCleanBlood = { "getFirstEvalRecurse", "getFirstTagEvalRecurse" },
        canCleanGraffiti = { "containsEvalRecurse", "containsTagEvalRecurse" },
        doCleanGraffiti = { "getFirstEvalRecurse", "getFirstTagEvalRecurse" },
    }) do
        M.hideCargo(ItemContainer, ISWorldObjectContextMenu, name, searches)
    end
    -- One's own wrench may be gone by the time the option runs. The cargo's used to be refused by the lock; with none
    -- found vanilla goes on, with an engine error and no tool in hand (ISWorldObjectContextMenu.lua:1530-1536).
    local plumb = ISWorldObjectContextMenu.onPlumbItem
    ISWorldObjectContextMenu.onPlumbItem = function(objects, playerNum, sink)
        if needs.onPlumbItem(getSpecificPlayer(playerNum):getInventory()) then plumb(objects, playerNum, sink) end
    end
    -- campfires, and the fireplaces and barbecues that share these two: getContainers leaves the capsules out, the
    -- search in the main inventory still goes down into them
    M.hideCargo(ItemContainer, ISCampingMenu, "onAddFuel", { "getFirstTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ISCampingMenu, "onLightFromLiterature", { "getFirstTypeEvalRecurse" })

    -- Every other tool and part (installing, uninstalling, taking engine parts, the siphon hose) comes from the containers
    -- this lists. Filtered for good, not per function: the engine calls the install tests by name.
    local getAll = VehicleUtils.getContainers
    VehicleUtils.getContainers = function(playerNum)
        local kept = {}
        for _, c in ipairs(getAll(playerNum)) do
            if not M.isCapsuleContainer(c) then kept[#kept + 1] = c end
        end
        return kept
    end
end)

Events.OnFillInventoryObjectContextMenu.Add(function(playerNum, context, items)
    local locked = false
    for _, item in ipairs(ISInventoryPane.getActualItems(items)) do
        if M.inCapsule(item) and not CargoLock.open(item:getContainer()) then locked = true; break end
    end
    if not locked then return end
    context:clear()
    local option = context:addOption(getText("IGUI_MinidoracatPackThrow_CargoLocked"))
    option.notAvailable = true
end)

-- The windows' container buttons (ISInventoryPage.refreshBackpacks): vanilla gives one to every container item held in
-- the hands, lying on the floor around the player, or in a vehicle's seats and trunk. A loaded capsule or sphere whose
-- own container is empty gets none: a sphere never holds anything there, and a capsule packed with sandbox CargoWeight
-- off keeps its cargo in its cargo store (M.cargoStore); the tooltip and the preview list the cargo either way. A
-- capsule with cargo in its container keeps its button. Dropped at "buttonsAdded", before the window picks the shown
-- container and sizes the button column from this list. The buttons after a dropped one move into the slots before
-- them: each takes the place the button with its new index had, so any layout keeps working (vanilla's column,
-- CleanUI's padded one- or two-column grid, whose drag-sort later reuses whatever slots the buttons hold).
Events.OnRefreshInventoryWindowContainers.Add(function(page, state)
    if state ~= "buttonsAdded" then return end
    local list, kept, xs, ys = page.backpacks, {}, {}, {}
    for i, button in ipairs(list) do
        xs[i], ys[i] = button:getX(), button:getY()
        local inv = button.inventory
        local holder = inv and inv:getContainingItem()
        if holder and M.isLoaded(holder) and inv:isEmpty() then
            page.containerButtonPanel:removeChild(button)
            table.insert(page.buttonPool, button)
        else
            kept[#kept + 1] = button
        end
    end
    if #kept == #list then return end
    for i = 1, #list do
        local button = kept[i]
        list[i] = button
        if button then
            button:setX(xs[i])
            button:setY(ys[i])
        end
    end
end)

return CargoLock
