-- Pack & Throw: read a live animal into a plain table (the record's `animal`, JSON-storable) and build it again.
-- Nothing of the animal travels in the capsule: a vanilla Base.Animal item would weigh the animal (a cow ~104), and a
-- container item always weighs its contents (AGENTS.md). Ported from the feasibility spike vcap-animal-*-1012b.
-- Not written back (no Lua setter; reset or recomputed): lastMilkTimer, eggsToday, clutchSize, petTimer,
-- lastPregnancyTime, lastImpregnateTime, milkRemoved, migrationGroup. In MP every client rolls its own coat colour
-- (vanilla); the server keeps the stored one. A baby's link to its mother (motherId, attachBackToMother: neither readable
-- nor writable from Lua) travels as the mother's animal id in modData (MOTHER) and goes back through waitingFor. Every
-- game minute markSome leaves that id on some of the animals in the world.
if isClient() then return end
require "MinidoracatPackThrow/Core"
local M = MinidoracatPackThrow
local Animal = {}
M.Animal = Animal
local MOTHER = "MinidoracatPackThrowMother" -- modData key on a baby: its mother's animal id

local function allele(x)
    return { v = x:getCurrentValue(), r = x:getTrueRatioValue(), dom = x:isDominant(), used = x:isUsed(),
        gd = x:getGeneticDisorder() }
end

local function genome(a)
    local out, list = {}, a:getFullGenomeList()
    for i = 0, list:size() - 1 do
        local g = list:get(i)
        out[g:getName()] = { a1 = allele(g:getAllele1()), a2 = allele(g:getAllele2()) }
    end
    return out
end

-- Everything restore writes back, plus what the tooltip shows. modData keeps string keys with primitive values only.
-- accept: the animal's acceptance of `player` (the one packing it).
function Animal.capture(a, player)
    local d = a:getData()
    local dis, gl = {}, a:getGeneticDisorder()
    for i = 0, gl:size() - 1 do dis[#dis + 1] = tostring(gl:get(i)) end
    local md = {}
    for k, v in pairs(a:getModData()) do
        local t = type(v)
        if type(k) == "string" and (t == "string" or t == "number" or t == "boolean") then md[k] = v end
    end
    local mom = a:getMother()
    if mom then md[MOTHER] = mom:getAnimalID() end -- no link (mother away since the world was loaded): the id left on it
    local vis = a:getAnimalVisual()
    return {
        type = a:getAnimalType(), breed = a:getBreed():getName(), female = a:isFemale(),
        age = d:getAge(), hours = a:getHoursSurvived(), size = d:getSize(), weight = d:getWeight(),
        health = a:getHealth(), hunger = a:getStats():get(CharacterStat.HUNGER),
        thirst = a:getStats():get(CharacterStat.THIRST), stress = a:getStress(),
        name = a:getCustomName(), animalId = a:getAnimalID(), wild = a:isWild(),
        milkCan = d:canHaveMilk(), milk = d:getMilkQuantity(), milkMax = d:getMaxMilkActual(),
        wool = d:getWoolQuantity(), pregnant = d:isPregnant(), pregTime = d:getPregnancyTime(),
        fert = d:isFertilized(), fertTime = d:getFertilizedTime(),
        skin = vis and vis:getSkinTexture() or nil,
        accept = player and a:getAcceptanceLevel(player) or nil,
        genome = genome(a), disorders = dis, modData = md,
    }
end

-- Leaves the mother's id on a baby: once the world is loaded again a baby whose mother is away has no getMother() to read
-- when it is caught. It goes when the baby grows up (AnimalData.java:1380-1442).
local function noteMother(a)
    local mom = a:getMother()
    if mom then a:getModData()[MOTHER] = mom:getAnimalID() end
end

-- When a mother goes into a sphere.
function Animal.markBabies(mom)
    local list = mom:getBabies()
    for i = 0, (list and list:size() or 0) - 1 do noteMother(list:get(i)) end
end

-- For a mother that leaves in a trailer or in somebody's arms no event tells: every game minute the next BATCH animals.
-- getAnimals() copies the loaded ones into a list of our own, in no order (IsoCell.java:2495-2505): it is taken once per
-- round and used up from the front, so nobody is skipped when animals come and go. A round takes n / BATCH minutes.
local BATCH, left = 50, nil
function Animal.markSome()
    if not left or left:isEmpty() then left = getCell():getAnimals() end
    for _ = 1, math.min(BATCH, left:size()) do noteMother(left:poll()) end
end
Events.EveryOneMinute.Add(Animal.markSome)

-- What a released baby copies (copyFrom) to wait for the mother with this animal id, like one vanilla has just put down:
-- the engine links the two once both are loaded (IsoAnimal.reattachBackToMom, IsoAnimal.java:552-597). The id it waits
-- for (attachBackToMother) has no Lua setter. Putting an animal into the vanilla animal item sets it from its mother
-- object (AnimalInventoryItem.java:91-121), so this stand-in is its own mother; copyFrom hands on the id, not the mother
-- (IsoAnimal.java:2077-2095). With no cell and at 0, 0, 0 the constructor puts it on no square and in no object list
-- (IsoGameCharacter.java:806-808, 839-842). What would hold on to it until the world closes is undone first, before
-- anything can go wrong: its sound emitters (FMODSoundEmitter.java:63-64), its descriptor (IsoPlayer.java:567) and on a
-- server its online id (IsoAnimal.java:1487-1489); remove() keeps it for 5 more seconds (AnimalPopulationManager.java:97-115).
-- No remove() in SP: there it would take out whatever is listed under the default online id.
local function waitingFor(id, s)
    local item = instanceItem("Base.Animal")
    if not item then -- another mod took it away; the id stays on the baby for the next sphere
        M.log("no Base.Animal item, baby released without its mother " .. id)
        return
    end
    local standIn = IsoAnimal.new(nil, 0, 0, 0, s.type, s.breed)
    standIn:getEmitter():unregister()
    standIn:getDescriptor():setInstance(nil)
    if isServer() then standIn:remove() end
    standIn:setAnimalID(id)
    standIn:setMother(standIn)
    item:setAnimal(standIn)
    return standIn
end

local function setAllele(x, s)
    if not s then return end
    x:setCurrentValue(s.v)
    x:setTrueRatioValue(s.r)
    x:setDominant(s.dom == true)
    x:setUsed(s.used == true)
    x:setGeneticDisorder(s.gd)
end

-- "ANIMAL_MISSING" for an animal record whose kind or breed this server does not have (its mod is gone), else nil.
-- IsoAnimal.new puts the animal in the world before it finds out it cannot build it (IsoAnimal.java:219-244), and a
-- half-built one stops the whole world. Asked before the record changes (Store.claim, Admin.restore), so the same
-- sphere works once the mod is back.
function Animal.missing(snap)
    local s = snap.kind == "animal" and snap.animal
    if type(s) ~= "table" or type(s.type) ~= "string" or type(s.breed) ~= "string" then return nil end -- Unpack.spawn: CORRUPT
    local def = AnimalDefinitions.getDef(s.type)
    if def and def:getBreedByName(s.breed) then return nil end
    M.log("no animal " .. s.type .. "/" .. s.breed .. " on this server, not spawning")
    return "ANIMAL_MISSING"
end

-- Builds the animal on square sq and puts it in the world in this tick, so a client's first request already gets the
-- whole state. Returns the animal, or nil plus "BLOCKED" (water, asked before anything is built: see Animal.missing).
-- Order matters: genome before age (data.init uses genes); age before size and weight (setAgeDebug re-inits both,
-- IsoAnimal.java:1608-1612); wild before stress (setWild(true) rolls stress 50-80, IsoAnimal.java:3214-3225);
-- maxMilkActual before milk (setMilkQuantity clamps to it, and lowering milk while canHaveMilk stamps the last
-- milking, AnimalData.java:1536-1549). No time passes in a capsule: nothing is simulated for the time away.
function Animal.restore(s, sq, player)
    if sq:isWaterSquare() then return nil, "BLOCKED" end -- IsoAnimal.checkForWater, IsoAnimal.java:295-297
    -- Before the animal itself: IsoAnimal.new already puts it on its square, and an error after that would leave it there
    -- with the sphere still full. The engine never links the id 0 (IsoAnimal.java:564-568).
    local mother = s.modData and s.modData[MOTHER]
    local waiting = type(mother) == "number" and mother > 0 and waitingFor(mother, s)
    local a = IsoAnimal.new(getCell(), sq:getX(), sq:getY(), sq:getZ(), s.type, s.breed)
    if not a:getAnimalType() then return nil, "BLOCKED" end
    if waiting then a:copyFrom(waiting) end -- replaces its data, genome and modData: before anything is written
    a:setFemale(s.female == true)
    local list = a:getFullGenomeList()
    for i = 0, list:size() - 1 do
        local g = list:get(i)
        local gs = s.genome and s.genome[g:getName()]
        if gs then
            setAllele(g:getAllele1(), gs.a1)
            setAllele(g:getAllele2(), gs.a2)
        end
    end
    -- The disorder list: IsoAnimal.new already rolled a random genome and listed its disorders (IsoAnimal.java:1513-1514),
    -- and checkGeneticDisorder only adds, never removes (AnimalGene.java:250-259), so a disorder of that throwaway
    -- genome would stay on the released animal. Start empty, put back the stored list, then add what the stored alleles
    -- give (the same disorders; it also covers records without the list).
    local dl = a:getGeneticDisorder()
    dl:clear()
    for _, name in ipairs(s.disorders or {}) do
        if not dl:contains(name) then dl:add(name) end
    end
    AnimalGene.checkGeneticDisorder(a)
    a:setAgeDebug(s.age)
    a:setHoursSurvived(s.hours)
    local d = a:getData()
    d:setSize(s.size)
    d:setWeight(s.weight)
    a:setHealth(s.health)
    a:getStats():set(CharacterStat.HUNGER, s.hunger)
    a:getStats():set(CharacterStat.THIRST, s.thirst)
    a:setWild(s.wild == true)
    a:setDebugStress(s.stress)
    d:setCanHaveMilk(false)
    d:setMaxMilkActual(s.milkMax)
    d:setMilkQuantity(s.milk)
    d:setMaxMilkActual(s.milkMax)
    d:setCanHaveMilk(s.milkCan == true)
    d:setWoolQuantity(s.wool, true)
    d:setPregnant(s.pregnant == true)
    d:setPregnancyTime(s.pregTime)
    d:setFertilized(s.fert == true)
    d:setFertilizedTime(s.fertTime)
    if s.name then a:setCustomName(s.name) end
    a:setAnimalID(s.animalId)
    if s.skin then a:getAnimalVisual():setSkinTextureName(s.skin) end
    local md = a:getModData()
    for k, v in pairs(s.modData or {}) do md[k] = v end
    if player and s.accept then a:setDebugAcceptance(player, s.accept) end
    a:addToWorld()
    return a
end

-- What clients may see of a recorded animal (tooltip, admin panel, Economy listing). Pregnancy and fertilization only
-- with `breeding` (vanilla sends them to Husbandry > 2 only, NetworkPlayerAI.java:212-222).
function Animal.view(s, breeding)
    if type(s) ~= "table" then return nil end
    local v = { type = s.type, breed = s.breed, name = s.name, female = s.female, age = s.age, weight = s.weight,
        health = s.health, wild = s.wild, wool = s.wool }
    if s.milkCan then v.milk, v.milkMax = s.milk, s.milkMax end
    if breeding then v.pregnant, v.fert = s.pregnant, s.fert end
    return v
end

return Animal
