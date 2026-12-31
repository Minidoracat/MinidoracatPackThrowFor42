-- Pack & Throw (client): cargo inside a loaded capsule stays there until the vehicle is unpacked. This is the
-- player-facing side only; the server puts back anything that leaves (server/MinidoracatPackThrow/Guard.lua).
--   * every vanilla way of taking an item out (drag, loot all, grab, eat/drink/equip/reload/craft, which all move the
--     item into the main inventory first) is an ISInventoryTransferAction: refuse it and say why;
--   * the context menu of cargo shows only that hint;
--   * capsule containers are not offered to crafting and building (ISInventoryPaneContextMenu.getContainers);
--   * refuelling, siphoning, filling cans at a gas pump, working on a vehicle (repairs, parts, tires, washing, burnt
--     wrecks), the world menu's jobs (tools, materials, lights, fires, water, soap, fishing, farming, soil, graves,
--     windows, cleaning), animals, furniture, painting and what the inventory menu starts (reloading, sewing, smoking,
--     weapon parts) neither offer nor pick anything inside a capsule (M.hideCargo, below).
-- Sandbox AllowCargoTakeOut opens the first two for a capsule whose record is a confirmed PACKED one (Rules.cargoOpen);
-- the last two still use nothing inside a capsule, and nothing can be put in (MaxItemSize).
-- The inventory and loot windows show no container button for a loaded capsule or sphere whose container is empty.
require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/HideCargo"
require "MinidoracatPackThrow/Rules"
require "MinidoracatPackThrow/Info"
require "TimedActions/ISInventoryTransferAction"
require "ISUI/ISInventoryPaneContextMenu"
require "XpSystem/ISUI/ISCharacterScreen"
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

-- Why an option that needs cargo is greyed out: with take-out on, taking it out first is enough
local function lockedText()
    return getText(takeOut() and "IGUI_MinidoracatPackThrow_CargoTakeOutFirst" or "IGUI_MinidoracatPackThrow_CargoLocked")
end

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

-- A tool of this kind outside capsules
local function tool(tag)
    return function(inv) return inv:getFirstTagEvalRecurse(tag, whole) end
end
-- The option's k-th argument after its target is the tool the engine found: one's own instead of a capsule's
local function carries(k, tag)
    return function(inv, option, first)
        local key = "param" .. (first + k - 1)
        if M.inCapsule(option[key]) then option[key] = inv:getFirstTagEvalRecurse(tag, whole) end
        return option[key]
    end
end
local sledge = carries(2, ItemTag.SLEDGEHAMMER)
-- One option per item (its k-th argument): the capsule's own cannot be picked
local function listed(k)
    return function(_, option, first) return notCargo(option["param" .. (first + k - 1)]) end
end
local function torch(inv)
    return inv:getFirstTypeEvalRecurse("BlowTorch", function(item) return item:getCurrentUses() >= 1 and notCargo(item) end)
end
local function rods(inv)
    local list, uses = inv:getAllTypeEvalRecurse("Base.WeldingRods", notCargo), 0
    for i = 0, list:size() - 1 do uses = uses + list:get(i):getCurrentUses() end
    return uses
end
-- What the three barricades take, by the sprite the option carries (:3056-3088)
local barricades = {
    carpentry_01_8 = function(inv)
        return inv:getFirstTagEvalRecurse(ItemTag.HAMMER, whole) and inv:getFirstTypeEvalRecurse("Base.Plank", whole)
            and inv:getCountTypeEvalRecurse("Base.Nails", notCargo) >= 2
    end,
    constructedobjects_01_24 = function(inv)
        return torch(inv) and inv:getFirstTypeEvalRecurse("Base.SheetMetal", whole) and rods(inv) >= 1
    end,
    constructedobjects_01_55 = function(inv)
        return torch(inv) and rods(inv) >= 3 and (inv:getCountTypeEvalRecurse("Base.MetalBar", notCargo) >= 3
            or inv:getCountTypeEvalRecurse("Base.IronBar", notCargo) >= 3)
    end,
}

-- The other options the engine adds by its own search, cargo included: what each needs outside capsules, by the
-- engine's rule (ISWorldObjectContextMenuLogic.java:463,1140-1220,1295,1430,1567,1792,1850-1984,2250,2320-2352,2462,2573,
-- 2620,2818,2870,2885,3056-3156,3362-3392,4066-4147,4503-4612). Short of it the option stays, greyed out with the reason.
-- `first`: which param of the option holds the handler's first argument after its target.
local needs = {
    onRemovePlant = tool(ItemTag.CUT_PLANT),
    onChopTree = tool(ItemTag.CHOP_TREE),
    onForceOpen = tool(ItemTag.CROWBAR),
    onUnbarricade = tool(ItemTag.REMOVE_BARRICADE),
    onUnbarricadeMetal = torch,
    onUnbarricadeMetalBar = torch,
    onTakeThing = tool(ItemTag.TAKE_DIRT), -- ISInventoryBuildMenu's: soil, sand, gravel, clay
    onClearAshes = tool(ItemTag.CLEAR_ASHES),
    onRemoveGroundCoverItemStump = tool(ItemTag.REMOVE_STUMP),
    onRemoveGroundCoverItemHammerOrPickAxe = function(inv) -- ore
        return inv:getFirstTagEvalRecurse(ItemTag.PICK_AXE, whole) or inv:getFirstTagEvalRecurse(ItemTag.STONE_MAUL, whole)
            or inv:getFirstTagEvalRecurse(ItemTag.SLEDGEHAMMER, whole) or inv:getFirstTagEvalRecurse(ItemTag.CLUB_HAMMER, whole)
    end,
    onScytheGrass = carries(1, ItemTag.SCYTHE),
    onRakeDung = carries(1, ItemTag.TAKE_DUNG),
    onDigGraves = carries(2, ItemTag.DIG_GRAVE),
    onFillGrave = carries(2, ItemTag.DIG_GRAVE),
    -- the cheat keeps the tool it was given: the cursor asks for its type if the cheat is turned off meanwhile
    onDestroy = function(inv, option, first) return option["param" .. first]:isBuildCheat() or sledge(inv, option, first) end,
    onFishingNet = listed(2),
    onAddBaitToWater = listed(1),
    onAddBaitToFishingNet = listed(3),
    onBarricade = function(inv, option)
        return option.param3:isBuildCheat() or not barricades[option.param2] or barricades[option.param2](inv)
    end,
    -- (worldobjects, sink, list, item, player): "fill all" has only the list, "fill one" of several alike an empty list
    -- and the first of them, a single one no list
    onTakeWater = function(inv, option, first)
        local listKey, itemKey = "param" .. (first + 1), "param" .. (first + 2)
        local list, item, sink = option[listKey], option[itemKey], option["param" .. first]
        if not item then
            local kept = 0
            for i = 1, #list do
                local each = list[i]
                list[i] = nil
                if notCargo(each) then
                    kept = kept + 1
                    list[kept] = each
                end
            end
            return kept > 0
        end
        if list and M.inCapsule(item) then
            option[itemKey] = inv:getFirstEvalRecurse(function(other)
                local fluid = other:getFluidContainer()
                return fluid ~= nil and other:getName() == item:getName() and not fluid:isFull()
                    and fluid:canAddFluid(Fluid.Water) and sink:canTransferFluidTo(fluid) and notCargo(other)
            end)
            return option[itemKey]
        end
        return notCargo(item)
    end,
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
            local handler = ISWorldObjectContextMenu[name] or ISInventoryBuildMenu[name]
            -- addGetUpOption makes the handler the option's first argument and its target the second
            local first = option.param1 == handler and 3 or option.onSelect == handler and 1
            if handler and first and not option.notAvailable and not has(inv, option, first) then
                option.notAvailable = true
                option.toolTip = ISWorldObjectContextMenu.addToolTip()
                option.toolTip.description = lockedText()
            end
        end
        local sub = option.subOption and context:getSubMenu(option.subOption) -- nil when another mod's submenu is not registered
        if sub then greyOut(sub, inv) end
    end
end

Events.OnFillWorldObjectContextMenu.Add(function(playerNum, context, _, test)
    if not test then greyOut(context, getSpecificPlayer(playerNum):getInventory()) end
end)

local function hideAll(owner, list)
    for name, searches in pairs(list) do M.hideCargo(ItemContainer, owner, name, searches) end
end

-- Hair and beard. Not at game start: the character window's buttons, made before that, keep the function they got.
hideAll(ISCharacterScreen, {
    hairMenu = { "containsEvalRecurse", "containsTypeRecurse", "containsTagEvalRecurse" },
    beardMenu = { "containsEvalRecurse" },
    onCutHair = { "getFirstEvalRecurse" },
    onTrimBeard = { "getFirstEvalRecurse" },
})

-- Vanilla's menus pick the can, tool or material to use at any depth of what the player carries (issues #11, #14, #16
-- and #17), so each of them searches without cargo (M.hideCargo, with the searches it makes).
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
    hideAll(ISWorldObjectContextMenu, {
        equip = { "getFirstEvalRecurse", "getFirstTypeEvalRecurse" }, -- most jobs take their tool in hand with this one
        handleCompost = { "getAllTypeEvalRecurse", "getAllEvalRecurse", "getAllTypeRecurse" },
        doChopTree = { "getAllEvalRecurse" },
        doRemovePlant = { "getFirstEvalRecurse" },
        onForceOpen = { "getFirstTagEvalRecurse" },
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
    })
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
    M.hideCargo(ItemContainer, ISBBQMenu, "FindPropaneTank", { "getFirstTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ContextMenuCode, "AddDispenserBottle", { "getAllTypeRecurse" })
    -- farming; the key that works the ground sows with the seed in hand, then takes the next one
    hideAll(ISFarmingMenu, {
        getShovel = { "getFirstEvalRecurse" },
        doFarmingMenu2 = { "containsTagRecurse", "containsTypeRecurse", "getFirstTypeEvalArgRecurse" },
        doSeedMenu = { "getCountTypeEvalRecurse" },
        isSeedValid = { "getCountTypeEvalRecurse" },
        onSeed = { "getFirstTypeEvalRecurse" },
        onSeedSquareSelected = { "getFirstTypeEvalRecurse" },
        onFertilize = { "containsTypeRecurse" },
        isFertilizeValid = { "containsTagRecurse", "containsTypeRecurse" },
        onFertilizeSquareSelected = { "containsTypeRecurse" },
        onCompost = { "containsTypeRecurse" },
        isCompostValid = { "containsTypeRecurse" },
        onCompostSquareSelected = { "containsTypeRecurse" },
        onMildewCureSquareSelected = { "getFirstTypeEvalArgRecurse" },
        onFliesCureSquareSelected = { "getFirstTypeEvalArgRecurse" },
        onSlugsCureSquareSelected = { "getFirstTypeEvalArgRecurse" },
        onAphidsCureSquareSelected = { "getFirstTypeEvalArgRecurse" },
    })
    local sow = CFarming_Interact.onContextKey
    M.hideCargo(ItemContainer, CFarming_Interact, "onContextKey", { "getFirstTypeEvalRecurse" })
    Events.OnContextKey.Remove(sow)
    Events.OnContextKey.Add(CFarming_Interact.onContextKey)
    -- soil, painting, wallpaper and building
    M.hideCargo(ItemContainer, ISShovelGroundCursor, "GetEmptyItemCounts", { "getCountEvalRecurse", "getCountTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ISShovelGroundCursor, "GetEmptyItem", { "getBestEvalArgRecurse", "getFirstEvalRecurse" })
    M.hideCargo(ItemContainer, ISRemovePlantCursor, "isValid", { "containsEvalRecurse" })
    M.hideCargo(ItemContainer, ISPaintCursor, "create", { "getFirstTagRecurse", "getFirstTypeRecurse" })
    M.hideCargo(ItemContainer, ISPaintCursor, "hasItems", { "getFirstTagRecurse", "getFirstTypeRecurse" })
    M.hideCargo(ItemContainer, ISPaperCursor, "create", { "getFirstTypeRecurse", "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISPaperCursor, "hasItems", { "getFirstTagRecurse", "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISBuildPanel, "createBuildIsoEntity", { "getAllTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ISBuildingObject, "haveMaterial", { "getCountTypeEvalRecurse", "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISBuildingObject, "tryBuild",
        { "getFirstTagEvalRecurse", "getFirstTypeEvalArgRecurse", "getItemFromType" })
    -- animals
    hideAll(AnimalContextMenu, {
        doMenu = { "getAllTagRecurse" },
        showRadialMenu = { "getAllTagRecurse" },
        doFeedFromHandMenu = { "getAllEvalRecurse" },
        doAnimalBodyMenu = { "getFirstTagEvalRecurse" },
        doAnimalBodyMenuFromInv = { "getFirstTagEvalRecurse" },
    })
    M.hideCargo(ItemContainer, ISButcherHookUI, "updateLabelAndButtons", { "getFirstTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISHutchRoostParentPanel, "render", { "containsTagEvalRecurse" })
    M.hideCargo(ItemContainer, ISHutchUI, "onCleanFloor", { "getFirstTagEvalRecurse" })
    -- bandages (their action looks again, one bag deep, when it starts)
    M.hideCargo(InventoryContainer, HealthPanelAction, "isValid", { "IsInventoryContainer" })
    M.hideCargo(InventoryContainer, HealthPanelAction, "perform", { "IsInventoryContainer" })
    -- lights: the wheel, and the key that takes the brightest one in hand
    M.hideCargo(ItemContainer, ISLightSourceRadialMenu, "fillMenu", { "getAllEvalRecurse" })
    M.hideCargo(ItemContainer, ItemBindingHandler, "toggleLight", { "getBestEvalRecurse" })
    -- the inventory menu: sewing, smoking, weapon parts, fishing rods, loading
    local sewing = { "getItemFromType", "getItemFromTag", "getFirstTagRecurse" }
    hideAll(ISInventoryPaneContextMenu, {
        doClothingPatchMenu = sewing,
        repairClothing = { "getItemFromType" },
        repairAllClothing = { "getItemsFromType", "getItemCount" },
        doEatOption = { "getFirstTypeEvalRecurse" },
        eatItem = { "getFirstTypeRecurse" },
        doPillsMenu = { "getFirstTypeEvalRecurse" },
        onUpgradeWeapon = { "getFirstTagEvalRecurse" },
        onRemoveUpgradeWeapon = { "getFirstTagEvalRecurse" },
        addFishRodOptions = { "getAllEvalRecurse" },
        doReloadMenuForBullets = { "getItemCountRecurse" },
        doBulletMenu = { "getItemCountRecurse" },
        doMagazineMenu = { "getItemCountRecurse" },
        transferBullets = { "getItemCountRecurse", "getSomeTypeRecurse" },
        onLoadBulletsInMagazine = { "getSomeTypeRecurse" },
    })
    M.hideCargo(HandWeapon, ISInventoryPaneContextMenu, "doReloadMenuForWeapon", { "getBestMagazine" })
    M.hideCargo(ItemContainer, ISInventoryPane, "doContextualDblClick", { "getFirstTypeEvalRecurse" })
    M.hideCargo(ItemContainer, ISGarmentUI, "doContextMenu", sewing)
    M.hideCargo(ItemContainer, ISGarmentUI, "doPatch", { "getItemCount" })
    -- the firearm wheel: what it lists, and what each slice looks for again when it is picked
    local loading = { "getBestEvalArgRecurse", "getCountTypeRecurse" }
    M.hideCargo(ItemContainer, ISFirearmRadialMenu, "fillMenu", loading)
    M.hideCargo(HandWeapon, ISFirearmRadialMenu, "fillMenu", { "getBestMagazine" })
    local fill = ISFirearmRadialMenu.fillMenu
    ISFirearmRadialMenu.fillMenu = function(self, ...)
        local res = fill(self, ...)
        for _, slice in ipairs(getPlayerRadialMenu(self.playerNum).slices) do
            if slice.command[1] then
                M.hideCargo(ItemContainer, slice.command, 1, loading)
                M.hideCargo(HandWeapon, slice.command, 1, { "getBestMagazine" })
            end
        end
        return res
    end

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

local function lockMenu(playerNum, context, items)
    local locked = false
    for _, item in ipairs(ISInventoryPane.getActualItems(items)) do
        if M.inCapsule(item) and not CargoLock.open(item:getContainer()) then locked = true; break end
    end
    if not locked then return end
    context:clear()
    local option = context:addOption(getText("IGUI_MinidoracatPackThrow_CargoLocked"))
    option.notAvailable = true
end
-- Added once every mod is loaded, so that it runs last: what a later handler adds would stay in the cleared menu
Events.OnGameStart.Add(function() Events.OnFillInventoryObjectContextMenu.Add(lockMenu) end)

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
