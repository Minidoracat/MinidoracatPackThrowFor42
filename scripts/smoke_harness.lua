--[[
煙霧測試骨架：用假的 PZ 全域載入**真正的** MOD Lua，跑行為情境並斷言結果。

    lua scripts/smoke_harness.lua        （repo 根目錄執行；標準 Lua 5.x 即可）

為什麼需要（兩類 luac -p 抓不到的錯誤，皆為正式服實際事故）：
- 改函式簽章漏改呼叫點：語法完全合法，要等該路徑真的執行才炸
  （實例：hotspotKey 兩參數改三參數，刪除成功後的 log 聚合路徑必崩）
- 邏輯回歸：安全把關（範圍／阻隔／保護規則）被改壞時，「執行到並斷言」是唯一防線

限制（必須誠實面對）：這是標準 Lua，不是遊戲的 Kahlua。
- 標準 Lua 有 next/xpcall，Kahlua 沒有——本 harness **測不出**誤用，
  那由 scripts/verify_mod.py 的靜態掃描負責（發版前兩者都要跑）
- Kahlua 專屬行為（table.sort 遞迴深度、Java instance field 不暴露、rawget 呼叫形式、
  每個 table 都是 LinkedHashMap 的記憶體成本）只能靠反編譯查證與實機測試

寫情境的原則：
- 情境要「執行到會炸的路徑」——刪除後的收尾、跨 tick 的第二輪、聚合輸出，都是重災區
- 安全邊界要有**反面**斷言（範圍外／被阻隔／受保護的對象必須存活），不是只測 happy path
- 新防線寫完先「植入違規證明它會抓」再信任它——測不出來的測試等於沒有測試
]]

-- 家族佈局固定，直接填死最省事；scaffold 時由模板替換佔位符
local MEDIA = "MOD/MinidoracatPackThrowFor42/Contents/mods/MinidoracatPackThrowFor42/42/media/lua"

-- ===== 假的 PZ 全域（依 MOD 實際用到的 API 增補）=====
local nowMs = 5000000
local logLines = {}

function getTimestampMs() return nowMs end
function isClient() return false end
function isServer() return true end
function writeLog(_, text) logLines[#logLines + 1] = text end
function getText(key) return key end
function getTextOrNull() return nil end
local realPrint = print
local quiet = false
function print(...) if not quiet then realPrint(...) end end

Events = setmetatable({}, { __index = function() return { Add = function() end, Remove = function() end } end })
-- 自訂事件（Unpack 的 OnMinidoracatPackThrowVehicleRestored）：要看觸發的測試自己換 triggerEvent
LuaEventManager = { AddEvent = function() end }
function triggerEvent() end
function getWorld() return { getWorld = function() return "harness world" end } end
-- 全域 ModData（跟世界存檔一起存）：Store 的展開標記；ModData.tables 讓測試看得到、也能清掉模擬回溯
ModData = { tables = {} }
function ModData.getOrCreate(key)
    ModData.tables[key] = ModData.tables[key] or {}
    return ModData.tables[key]
end

-- 假物品／容器：只做 Store、Guard、Admin 用到的方法。AddItem 刻意不從舊容器移除（漏呼叫 Remove 會被抓到）
local nextItemId = 1000
BaseVehicle = { allocVector3f = function() return { x = function(v) return v[1] end, y = function(v) return v[2] end } end,
    releaseVector3f = function() end }
local function javaList(l)
    return { size = function() return #l end, get = function(_, i) return l[i + 1] end }
end
local function newContainer(holder)
    -- 假重量（引擎的 getUnequippedWeight；背包另加內容物）：Guard 的指紋拿件數與重量判斷貨物動過沒有。
    -- 放在函式裡：主程式的 local 已到 200 個上限
    local WEIGHT = { ["Base.WaterBottle"] = 1, ["Base.Bag_Schoolbag"] = 0.5, ["Base.Key1"] = 0 }
    local c = { list = {}, holder = holder }
    function c:getItems() return javaList(self.list) end
    function c:removeItemsFromProcessItems() self.unqueued = true end
    function c:getContainingItem() return self.holder end
    function c:isEmpty() return #self.list == 0 end
    -- 42.22 拒收裝著這個容器的物品（ItemContainer.chainContainsContainingItem），回 nil、不放進去
    function c:AddItem(it)
        local h = self.holder
        while h do
            if h == it then return nil end
            h = h.container and h.container.holder
        end
        self.list[#self.list + 1] = it; it.container = self; return it
    end
    function c:Remove(it)
        for i, x in ipairs(self.list) do
            if x == it then table.remove(self.list, i); it.container = nil; return end
        end
    end
    c.DoRemoveItem = c.Remove
    function c:getItemWithIDRecursiv(id)
        for _, x in ipairs(self.list) do
            if x.id == id then return x end
            local r = x.inv and x.inv:getItemWithIDRecursiv(id)
            if r then return r end
        end
    end
    -- 引擎的 getCharacter：沿容器鏈往外最多看 16 個容器，找到拿著它的角色（ItemContainer.java:3327-3345）。刻意不做
    -- containsID：它不遞迴（ItemContainer.java:3175），舊 harness 把它補成遞迴，所以「袋子裡的膠囊丟不出去」一直抓不到
    function c:getCharacter()
        local cc = self
        for _ = 1, 16 do
            if cc.owner then return cc.owner end
            cc = cc.holder and cc.holder.container
            if not cc then break end
        end
        return nil
    end
    function c:getCountTypeRecurse(t) return self:getAllTypeRecurse(t):size() end
    function c:getFirstTypeRecurse(t) return self:getAllTypeRecurse(t):get(0) end
    -- 引擎的 TypeEvalArgPredicate：先比型別才叫 Lua，回 true 才算（ItemContainer.java:4074-4077）；走訪順序是先這一層、
    -- 再依序進每個袋子，first 找到就停（getFirstRecurse／getAllRecurse，ItemContainer.java:1265-1295、1364-1390）
    local function evalWalk(self, t, fn, arg, out, first)
        for _, x in ipairs(self.list) do
            if x.type == t and fn(x, arg) == true then
                out[#out + 1] = x
                if first then return out end
            end
        end
        for _, x in ipairs(self.list) do
            if x.inv and #evalWalk(x.inv, t, fn, arg, out, first) > 0 and first then return out end
        end
        return out
    end
    function c:getFirstTypeEvalArgRecurse(t, fn, arg) return evalWalk(self, t, fn, arg, {}, true)[1] end
    function c:getCountTypeEvalArgRecurse(t, fn, arg) return #evalWalk(self, t, fn, arg, {}) end
    function c:getAllTypeRecurse(t)
        local out = {}
        local function walk(cc)
            for _, x in ipairs(cc.list) do
                if x.type == t then out[#out + 1] = x end
                if x.inv then walk(x.inv) end
            end
        end
        walk(self)
        return javaList(out)
    end
    -- 裝了東西的膠囊、帕魯球與袋子都是容器物品（getCategory "Container"）；引擎的遞迴搜尋會進每一個容器
    function c:getItemsFromCategory(cat)
        local out = {}
        for _, x in ipairs(self.list) do if x.inv and cat == "Container" then out[#out + 1] = x end end
        return javaList(out)
    end
    function c:getAllCategoryRecurse(cat, out)
        local function walk(cc)
            for _, x in ipairs(cc.list) do
                if x.inv then
                    if cat == "Container" then out:add(x) end
                    walk(x.inv)
                end
            end
        end
        walk(self)
        return out
    end
    function c:getContentsWeight()
        local w = 0
        for _, x in ipairs(self.list) do w = w + (WEIGHT[x.type] or 0.1) + (x.inv and x.inv:getContentsWeight() or 0) end
        return w
    end
    return c
end
-- 膠囊的貨物倉（物品腳本的 Resources 元件，M.cargoStore）：只做用到的方法。引擎的 offerItem 遇到還在容器裡的物品會自己移除並
-- 逐件送封包（ResourceItem.java:328-346），這裡記下每次呼叫的參數與物品在不在容器裡，讓測試抓「沒先 Remove」與同步
ComponentType = { Resources = "Resources" }
ArrayList = { new = function()
    local l = {}
    return { add = function(_, x) l[#l + 1] = x end, size = function() return #l end, get = function(_, i) return l[i + 1] end,
        clear = function() l = {} end }
end }
local function newStore()
    local s = { list = {}, offers = {} }
    function s:getStoredItems() return javaList(self.list) end
    function s:isEmpty() return #self.list == 0 end
    function s:offerItem(it, _, force, sync)
        self.offers[#self.offers + 1] = { force = force, sync = sync, inContainer = it.container ~= nil }
        if it.container then it.container:Remove(it) end
        self.list[#self.list + 1] = it
        return nil
    end
    function s:removeAllItems(out)
        for _, it in ipairs(self.list) do out:add(it) end
        self.list = {}
        return out
    end
    return s
end
local function newItem(fullType, isContainer)
    nextItemId = nextItemId + 1
    local it = { id = nextItemId, type = fullType }
    function it:getID() return self.id end
    function it:setID(n) self.id = n end
    function it:getModData() self.md = self.md or {}; return self.md end
    function it:getFullType() return self.type end
    function it:getContainer() return self.container end
    function it:getWorldItem() return nil end
    function it:getFluidContainer() return nil end
    if isContainer then
        it.inv = newContainer(it)
        function it:getInventory() return self.inv end
    end
    -- only loaded capsules carry the component (items script); other items answer nil like the engine
    if fullType:find("^MinidoracatPackThrow%.LoadedCapsule") then it.store = newStore() end
    function it:getComponent(t)
        if t ~= ComponentType.Resources or not self.store then return nil end
        local store = self.store
        return { getResource = function(_, id) return id == "cargo" and store or nil end }
    end
    return it
end
function instanceof(o, cls) return cls == "InventoryContainer" and type(o) == "table" and o.inv ~= nil end
function instanceItem(t)
    return newItem(t, t:find("^MinidoracatPackThrow%.Loaded") ~= nil or t == "Base.Bag_Schoolbag")
end
function sendAddItemToContainer() end
function sendRemoveItemFromContainer() end
Capability = { ManipulateVehicle = "ManipulateVehicle" }
-- the lowest roll: a wild animal is caught at any chance above 0 (wildCases forces both outcomes)
function ZombRand() return 0 end
local function newPlayer(name, admin)
    local p = { admin = admin, inv = newContainer(nil) }
    p.inv.owner = p
    function p:getUsername() return name end
    function p:getX() return 100.5 end
    function p:getY() return 200.7 end
    function p:getZ() return 0 end
    function p:getInventory() return self.inv end
    function p:removeFromHands() end
    function p:isEquipped(it) return it.equipped == true end
    function p:isAttachedItem() return false end
    function p:isSneaking() return self.sneak == true end
    function p:getForwardDirectionX() return self.fx or 0 end
    function p:getForwardDirectionY() return self.fy or 1 end
    function p:getVehicle() return self.vehicle end
    function p:getRole() return { hasCapability = function() return self.admin == true end } end
    return p
end
-- 一位玩家的整次盤點，當場做完（正式碼把同一串工作分到各 tick：Guard.tick）
function guardPass(p)
    local G = MinidoracatPackThrow.Guard
    for _, job in ipairs(G.jobs(p, {})) do G.run(job, true) end
    for id in pairs(G.doubt) do G.doubt[id] = -1 end -- 這次盤點失敗的，下一次盤點再試
end
-- 假世界：已載入的車（sqlId）與已載入的格子
local loadedCars, loadedSquares = {}, {}
function getCell()
    return {
        getVehicles = function()
            return { iterator = function()
                local i = 0
                return { hasNext = function() return i < #loadedCars end,
                    next = function() i = i + 1; return loadedCars[i] end }
            end }
        end,
        getGridSquare = function(_, x, y) return loadedSquares[tostring(x) .. "," .. tostring(y)] end,
    }
end
local function fakeCar(sqlId, script)
    return { getSqlId = function() return sqlId end, getScriptName = function() return script or "Base.PickUpTruck" end }
end
function getScriptManager()
    return { getVehicle = function(_, s)
        return s == "Base.PickUpTruck" and { getName = function() return "PickUpTruck" end, getCarModelName = function() return nil end,
            getSkinCount = function() return 4 end } or nil
    end }
end
function getOnlinePlayers() return javaList({}) end

-- 假檔案系統：照 getFileWriter 的副檔名白名單（LuaManager.java:1035），且可植入「靜默丟寫」與「寫壞」
local files, dropWrites, corruptWrites = {}, false, false
local WHITELIST = { ini = true, cfg = true, txt = true, log = true, json = true }
function getFileWriter(path, _, append)
    if path:find("%.%.") or not WHITELIST[path:match("%.(%w+)$") or ""] then return nil end
    local buf = append and files[path] or ""
    if not append then files[path] = "" end -- FileOutputStream truncates on open (ModStorage.java:180)
    return {
        write = function(_, s) buf = buf .. s end,
        close = function()
            if dropWrites then return end -- PrintWriter 吞掉 I/O 錯誤：呼叫端什麼都看不到
            files[path] = corruptWrites and buf:sub(1, #buf - 1) or buf
        end,
    }
end
function getFileReader(path, _)
    local text = files[path]
    if not text then return nil end
    local lines, i = {}, 0
    for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
    if text:sub(-1) == "\n" then lines[#lines] = nil end
    if text == "" then lines = {} end -- BufferedReader: an empty file's first readLine is null
    return {
        readLine = function() i = i + 1; return lines[i] end,
        close = function() end,
    }
end
-- 42.23 的 ModStorage（相對檔名）；預設只有私有根，雙根情境另換一份（全域：主程式區塊的 local 已到 200 上限）
fakeModStorage = { PREFIX = "C:/test/mod_storage/minidoracatpackthrowfor42/" }
fakeModStorage.disk = {
    reader = function(_, path) return getFileReader(path, false) end,
    writer = function(_, path) return getFileWriter(path, true, false) end,
    exists = function(_, path) return files[path] ~= nil end,
}
function fakeModStorage.install()
    local prefix = fakeModStorage.PREFIX
    function getModStorage() return fakeModStorage.disk end
    function getMyDocumentFolder() return "C:/test" end
    function fileExists(path) return path:sub(1, #prefix) == prefix and files[path:sub(#prefix + 1)] ~= nil end
end
fakeModStorage.install()

-- ===== 載入受測程式碼 =====
local loaded = {}
function require(name)
    if loaded[name] then return true end
    loaded[name] = true
    for _, dir in ipairs({ "shared", "server", "client" }) do
        local chunk = loadfile(MEDIA .. "/" .. dir .. "/" .. name .. ".lua")
        if chunk then chunk() return true end
    end
    error("require 找不到: " .. name)
end

require "MinidoracatPackThrow/Core"
require "MinidoracatPackThrow/Json"
require "MinidoracatPackThrow/Store"
require "MinidoracatPackThrow/Guard"
require "MinidoracatPackThrow/Admin"
local M = MinidoracatPackThrow
local Json, Store, Guard, Admin = M.Json, M.Store, M.Guard, M.Admin

-- ===== 測試工具 =====
local failures = 0
local function check(ok, label)
    if ok then print("  PASS  " .. label)
    else failures = failures + 1; realPrint("  FAIL  " .. label) end
end

-- 逐值比對（型別也要一樣：數字 key 不能變字串）；回傳第一個不同的路徑
local function diff(a, b, path)
    path = path or "$"
    if type(a) ~= type(b) then return path .. " type " .. type(a) .. "/" .. type(b) end
    if type(a) ~= "table" then
        if a ~= b then return path .. " " .. tostring(a) .. "~=" .. tostring(b) end
        return nil
    end
    for k, v in pairs(a) do
        local d = diff(v, b[k], path .. "[" .. type(k) .. ":" .. tostring(k) .. "]")
        if d then return d end
    end
    for k in pairs(b) do
        if a[k] == nil then return path .. " extra key " .. type(k) .. ":" .. tostring(k) end
    end
    return nil
end

local function roundTrip(v)
    local text, bad = Json.encode(v)
    if not text then return nil, "encode failed at " .. tostring(bad) end
    local back, err = Json.decode(text)
    if err then return nil, "decode failed: " .. err end
    return back, text
end

local player = {
    getUsername = function() return "tester" end,
    getX = function() return 100.5 end, getY = function() return 200.7 end, getZ = function() return 0 end,
}

-- ===== 情境 =====
print("Json：往返保留型別與數值")
local nasty = {
    nested = { a = { b = { c = { d = "deep" } } } },
    [1] = "one", [2] = "two", [10] = "ten", [-3] = "neg", [1.5] = "half",
    ["1"] = "string one", ["#tag"] = "hash", ["##x"] = "double hash", ["#5"] = "hash five",
    unicode = "中文 日本語 한국어 é ✓",
    escapes = 'quote " backslash \\ newline \n cr \r tab \t ctrl \1 del \127 slash /',
    empty = {},
    emptyStr = "",
    floats = { 0.1, 0.1 + 0.2, 1 / 3, 1e-300, 1e300, -2.5, 123456789.125, 2 ^ 53, -(2 ^ 53), 1e14, 1e15 + 0.5 },
    bools = { t = true, f = false },
    ints = { 0, -0, 7, 4294967296, 99999999999 },
}
local back, text = roundTrip(nasty)
check(back ~= nil, "巢狀刁鑽值可編碼並解碼（" .. tostring(text and #text) .. " bytes）")
check(back and diff(nasty, back) == nil, "逐值相等，型別不變：" .. tostring(back and diff(nasty, back)))
check(back and back[1] == "one" and back["1"] == "string one", "數字 key 1 與字串 key \"1\" 不互相覆蓋")
check(back and back["#tag"] == "hash" and back["##x"] == "double hash" and back["#5"] == "hash five", "# 開頭字串 key 原樣保留")
check(text and not text:find("\n"), "輸出單行（讀回比對逐行串接）")
check(Json.encode({}) == "{}", "空表編成 {}")
check(select(2, Json.decode("{} x")) ~= nil, "尾端垃圾拒收")
check(select(2, Json.decode('{"#abc":1}')) ~= nil, "壞數字 key 拒收")
check(Json.decode('{"a":"\\u0041\\u00e9"}').a == "A\195\169", "\\u 跳脫解碼（標準 Lua 轉 UTF-8）")

print("Json：拒收不能存的值並回傳路徑")
local function rejects(v, want, label)
    local text2, path = Json.encode(v)
    check(text2 == nil and path == want, label .. "（path=" .. tostring(path) .. "）")
end
rejects({ modData = { foo = { bar = function() end } } }, "modData.foo.bar", "function")
rejects({ modData = { foo = { bar = io.stdout } } }, "modData.foo.bar", "userdata")
rejects({ x = { y = 0 / 0 } }, "x.y", "NaN")
rejects({ x = { y = math.huge } }, "x.y", "inf")
rejects({ x = { [true] = 1 } }, "x.<boolean key>", "boolean key")
local loop = {}; loop.self = loop
check(Json.encode(loop) == nil, "循環參照不會無限遞迴")

print("Json.storable：照引擎存檔規則跳過 userdata/function/NaN/inf/布林 key，其餘逐值保留")
local mixed = {
    keep = nasty,
    foo = { bar = io.stdout, fn = function() end, ok = 1 },
    _vehicle = io.stdout,
    nan = 0 / 0, inf = math.huge,
    [true] = "bool key",
}
local skipped = {}
local clean = Json.storable(mixed, "modData", skipped)
local want = {
    ["modData.foo.bar"] = true, ["modData.foo.fn"] = true, ["modData._vehicle"] = true,
    ["modData.nan"] = true, ["modData.inf"] = true, ["modData.<boolean key>"] = true,
}
local got = {}
for _, p in ipairs(skipped) do got[p] = true end
check(diff(want, got) == nil and #skipped == 6, "skipped 正好列出 6 條路徑：" .. table.concat(skipped, ","))
check(diff(nasty, clean.keep) == nil and clean.foo.ok == 1 and clean.foo.bar == nil, "可存的值逐值保留")
local cleanBack = roundTrip(clean)
check(cleanBack and diff(clean, cleanBack) == nil, "storable 結果一定能 JSON 往返")
local deep = {}; deep.self = deep
local dskip = {}
Json.storable(deep, "m", dskip)
check(#dskip == 1, "循環參照在深度上限處截斷並記一條路徑")

print("Store：寫後讀回、狀態只轉一次")
local snap = { v = 1, state = "PACKED", settled = true, script = "Base.PickUpTruck", modData = nasty, history = {} }
check(Store.write(42, snap) == true, "寫入並讀回一致")
check(Store.dir() == "MinidoracatPackThrow/MP_harness_world/" and files[Store.path(42, "a")] ~= nil
    and files[Store.path(42, "a")]:find("\n42 {", 1, true) ~= nil, "落在這個世界的資料夾、42 號桶的 a 份（MP_<伺服器>）")
local r = Store.read(42)
check(r and diff(snap, r) == nil, "read 讀回與寫入相同")
check(select(2, Store.read(43)) == "NO_SNAPSHOT", "沒有檔案回 NO_SNAPSHOT")
files[Store.path(44, "a")] = "MVC1 1\n44 {broken\nEND 1 1" -- 桶檔完整，只有這一筆壞掉
check(select(2, Store.read(44)) == "CORRUPT", "壞掉的一筆回 CORRUPT")
files[Store.path(44, "a")] = nil
Store._resetForTests()
Store.write(45, { state = "PACKED", settled = true, history = {} })
check(Store.claim(45, player) ~= nil and Store.marked(45) and Store.release(45, Store.read(45), player, "x") == true
    and not Store.marked(45), "claim 在 ModData 標記展開，生車失敗退回 PACKED 時拿掉標記")

local claimed = Store.claim(42, player)
check(claimed and claimed.state == "UNPACKED", "claim：PACKED -> UNPACKED")
check(Store.read(42).state == "UNPACKED", "claim 已落盤（生車前）")
local again, why = Store.claim(42, player)
check(again == nil and why == "NOT_PACKED", "第二次 claim 被拒 NOT_PACKED")
local h = Store.read(42).history
check(#h == 1 and h[1].ev == "REJECTED" and h[1].by == "tester", "被拒記 REJECTED（by=" .. tostring(h[1] and h[1].by) .. "）")
check(#logLines >= 1 and logLines[#logLines]:find("REJECTED capsule=42", 1, true) ~= nil, "REJECTED 寫進 writeLog")
check(Store.read(42).settled == nil, "claim 清掉 settled（新狀態要重新落盤）")

Store.write(50, { state = "PACKED", settled = true, history = {} })
local s50 = Store.claim(50, player)
check(Store.release(50, s50, player, "BLOCKED") == true and Store.read(50).state == "PACKED", "生車失敗 release 回 PACKED")
check(Store.read(50).history[1].ev == "UNPACK_FAILED" and Store.read(50).history[1].why == "BLOCKED", "release 記 UNPACK_FAILED 與原因")
check(Store.setState(50, Store.read(50), "RESTORED", player, { car = 7 }) == true, "PACKED -> RESTORED")
check(select(2, Store.claim(50, player)) == "NOT_PACKED", "RESTORED 後 claim 被拒")
check(select(2, Store.release(50, Store.read(50), player, "x")) == "BAD_TRANSITION", "RESTORED 不能 release")

print("Store：寫入失敗要被發現（植入違規）")
dropWrites = true
quiet = true
local ok1, why1 = Store.write(60, { state = "PACKED" })
quiet = false
dropWrites = false
check(ok1 == nil and why1 == "WRITE_FAILED", "靜默丟寫 -> WRITE_FAILED")
Store.write(61, { state = "PACKED", settled = true, history = {} })
corruptWrites = true
quiet = true
local c61, cwhy = Store.claim(61, player)
quiet = false
corruptWrites = false
check(c61 == nil and cwhy == "WRITE_FAILED", "claim 寫壞 -> WRITE_FAILED，不回快照")
local ok2, why2, path2 = Store.write(62, { modData = { bad = function() end } })
check(ok2 == nil and why2 == "MODDATA_UNSUPPORTED" and path2 == "modData.bad", "存不成 JSON -> MODDATA_UNSUPPORTED＋路徑")
check(files[Store.path(62, "a")] == nil and files[Store.path(62, "b")] == nil, "被拒時不寫桶檔")

print("Store：狀態轉換表（只有表上的 5 條箭頭）")
local STATES = { "PACKED", "UNPACKED", "RESTORED", "VOID" }
local ARROWS = { ["PACKED>UNPACKED"] = true, ["PACKED>RESTORED"] = true, ["PACKED>VOID"] = true,
    ["UNPACKED>PACKED"] = true, ["UNPACKED>RESTORED"] = true }
local tid, badArrows = 100, {}
quiet = true
for _, from in ipairs(STATES) do
    for _, to in ipairs(STATES) do
        tid = tid + 1
        Store.write(tid, { state = from, settled = true, history = {} })
        local ok = Store.setState(tid, Store.read(tid), to, player) == true
        local after = Store.read(tid)
        local want = ARROWS[from .. ">" .. to] == true
        if ok ~= want or after.state ~= (ok and to or from) or (ok and after.history[1].ev ~= to) then
            badArrows[#badArrows + 1] = from .. ">" .. to
        end
    end
end
quiet = false
check(#badArrows == 0, "16 組只有表上的允許，其餘 BAD_TRANSITION 且不動檔案：" .. table.concat(badArrows, ","))

print("Store：落盤標記 settled 與 uncertain")
local t0 = nowMs
Store.write(200, { state = "PACKED", history = {} })
Store.schedule(200)
check(not Store.uncertain(200, Store.read(200)), "剛收車（pending）不是 uncertain")
nowMs = t0 + Store.SETTLE_MS - 1
Store.settleDue(nowMs)
check(Store.read(200).settled == nil, "未滿 5 秒不寫 settled")
nowMs = t0 + Store.SETTLE_MS
quiet = true
Store.settleDue(nowMs)
quiet = false
check(Store.read(200).settled == true and not Store.uncertain(200, Store.read(200)), "滿 5 秒寫上 settled（含讀回）")
Store.write(201, { state = "UNPACKED", history = {} })
local logBefore = #logLines
quiet = true
check(Store.uncertain(201, Store.read(201)), "沒有 settled 又不在 pending＝uncertain（當機留下的）")
Store.read(201)
quiet = false
local warns = 0
for i = logBefore + 1, #logLines do
    if logLines[i]:find("UNCERTAIN capsule=201", 1, true) then warns = warns + 1 end
end
check(warns == 1, "開服後第一次讀到 uncertain 寫一行 log，之後不重複（" .. warns .. "）")
Store.write(202, { state = "PACKED", history = {} })
Store.schedule(202)
dropWrites, quiet = true, true
nowMs = nowMs + Store.SETTLE_MS
Store.settleDue(nowMs)
dropWrites, quiet = false, false
check(Store.read(202).settled == nil and Store.uncertain(202, Store.read(202)), "settle 寫不進去：離開 pending，變 uncertain")
check(Store.uncertain(203, { state = "VOID" }) == false, "VOID 不算 uncertain")

-- history: PACKED with the original car 7 at (1, 2); UNPACKED/RESTORED add the new car 8 at (x or 1, 2)
local function rec(id, state, settled, x)
    local h = { { ev = "PACKED", car = 7, x = 1, y = 2, z = 0 } }
    if state ~= "PACKED" then h[2] = { ev = state, car = 8, x = x or 1, y = 2, z = 0 } elseif x then h[1].x = x end
    Store.write(id, { state = state, settled = settled, script = "Base.PickUpTruck",
        manifest = { ["Base.WaterBottle"] = 2 }, history = h })
end

print("Store.claim：只接受 PACKED 且不是 uncertain；舊膠囊依狀態處理")
quiet = true
local claimCases = {
    { 301, "PACKED", true, nil }, { 302, "PACKED", nil, "UNCERTAIN" }, { 303, "UNPACKED", nil, "UNCERTAIN" },
    { 304, "UNPACKED", true, "STALE" }, { 305, "VOID", nil, "STALE" }, { 306, "RESTORED", true, "NOT_PACKED" },
}
local claimResults = {}
for _, c in ipairs(claimCases) do
    rec(c[1], c[2], c[3])
    local s, w, stale = Store.claim(c[1], player)
    local after = Store.read(c[1])
    local ev = after.history[#after.history]
    local good
    if c[4] == nil then
        good = s ~= nil and after.state == "UNPACKED"
    elseif c[4] == "STALE" then
        good = s == nil and w == "STALE" and stale ~= nil and after.state == c[2] and ev.ev ~= "REJECTED"
    else
        good = s == nil and w == c[4] and after.state == c[2] and ev.ev == "REJECTED" and ev.why == c[4]
    end
    claimResults[#claimResults + 1] = { good, c[2] .. (c[3] and "+settled" or "+unsettled") .. " -> "
        .. tostring(c[4] or "UNPACKED") .. "（得到 " .. tostring(w or (s and s.state)) .. "）" }
end
rec(307, "PACKED", nil)
Store.schedule(307)
local quick = Store.claim(307, player)
quiet = false
for _, cr in ipairs(claimResults) do check(cr[1], cr[2]) end
check(quick ~= nil, "同一次開服收車後馬上展開（pending）照常成功")

print("Admin.resolve：只處理 uncertain，分支照判定")
local admin, nobody = newPlayer("admin", true), newPlayer("bob", false)
loadedSquares["1,2"] = {}
local function resolve(id, verdict, checked) return Admin.resolve(admin, id, verdict, "note", checked) end
quiet = true
rec(401, "PACKED", nil)
local rNo = Admin.resolve(nobody, 401, "present")
rec(402, "PACKED", true)
local rSettled = resolve(402, "present")
loadedCars = { fakeCar(7) }
local r401 = resolve(401, "present")
local s401 = Store.read(401)
rec(403, "PACKED", nil)
local r403exists = resolve(403, "missing")
loadedCars = {}
local r403site = resolve(403, "present")
local r403checked = resolve(403, "present", true)
rec(404, "PACKED", nil)
local r404 = resolve(404, "missing")
rec(405, "UNPACKED", nil)
loadedCars = { fakeCar(7) } -- only the original car is loaded; the record's car is the new one (8)
local r405 = resolve(405, "missing")
local s405 = Store.read(405)
local claim405 = Store.claim(405, player)
loadedCars = { fakeCar(8) }
rec(406, "UNPACKED", nil)
local r406 = resolve(406, "present")
loadedCars = {}
rec(407, "PACKED", nil, 900)
local r407 = resolve(407, "missing")
local r407checked = resolve(407, "missing", true)
rec(408, "PACKED", nil)
local r408 = resolve(408, "maybe")
loadedCars = { fakeCar(7, "Base.CarNormal") } -- sqlId reused by another model after a crash
rec(409, "PACKED", nil)
local r409 = resolve(409, "missing")
loadedCars = {}
quiet = false
check(rNo.why == "NOT_ADMIN", "非管理員 NOT_ADMIN")
check(rSettled.why == "NOT_UNCERTAIN", "已落盤的紀錄不必判定 NOT_UNCERTAIN")
check(r401.ok and s401.state == "VOID" and s401.history[#s401.history].ev == "RESOLVED"
    and s401.history[#s401.history].verdict == "present", "PACKED＋原車找得到，判「車在」-> VOID，記 RESOLVED")
check(r403exists.why == "CAR_EXISTS", "伺服器找得到車時「車不在」被拒 CAR_EXISTS")
check(r403site.why == "CHECK_SITE", "找不到車又沒到現場確認，「車在」-> CHECK_SITE")
check(r403checked.ok and Store.read(403).state == "VOID", "到現場確認車在 -> VOID")
check(r404.ok and Store.read(404).state == "PACKED" and Store.read(404).settled == true, "PACKED＋車不在 -> 寫上 settled（照常可補回）")
check(r405.ok and s405.state == "PACKED" and s405.settled == true, "UNPACKED＋新車不在 -> 改回 PACKED 並 settled")
check(claim405 ~= nil, "改回 PACKED 後玩家可以再丟一次")
check(r406.ok and Store.isStale(Store.read(406)), "UNPACKED＋新車在 -> settled，舊膠囊之後會被清空")
check(r407.why == "CHECK_SITE" and r407checked.ok, "紀錄位置沒載入：「車不在」要 checked")
check(r408.why == "BAD_ARGS", "不認得的判定 BAD_ARGS")
check(r409.ok, "同 sqlId 但車種不同（sqlId 被重用）不算紀錄的車")
local placed = Store.recordedCar({ history = {
    { ev = "PACKED", x = 10, y = 10, z = 0, car = 7 },
    { ev = "RESOLVED", verdict = "missing", x = 20, y = 20, z = 0, car = 7 },
} })
check(placed.ev == "PACKED" and placed.x == 10 and placed.y == 10,
    "紀錄位置取最後一次放車的事件，判定（RESOLVED）時管理員站的位置不算")

print("Unpack.spawn：快照缺欄位時不生車（CORRUPT）")
local spawnedCount = 0
local savedAdd = addVehicleDebug
addVehicleDebug = function() spawnedCount = spawnedCount + 1; return nil end
local fullSnap = { script = "Base.PickUpTruck", keyId = 1, rust = 0, parts = {}, hsv = { 0.1, 0.2, 0.3 }, engine = { 50, 40, 60 } }
check(M.Snapshot.missing(fullSnap) == nil, "完整的快照沒有缺欄位")
local brokenHsv = Json.copy(fullSnap); brokenHsv.hsv = { 0.1, 0.2 }
local noEngine = Json.copy(fullSnap); noEngine.engine = nil
local noKey = Json.copy(fullSnap); noKey.keyId = nil
check(M.Snapshot.missing(brokenHsv) == "hsv" and M.Snapshot.missing(noEngine) == "engine"
    and M.Snapshot.missing(noKey) == "keyId", "缺 hsv／engine／keyId 各自指出欄位")
quiet = true
local v1, why1 = M.Unpack.spawn(brokenHsv, {}, "N")
quiet = false
check(v1 == nil and why1 == "CORRUPT" and spawnedCount == 0, "缺欄位的快照回 CORRUPT，而且沒有呼叫 addVehicleDebug")
do -- SP 在 addVehicleDebug 裡同步跑 damnlib 客戶端 Init：空槽的隨機補件要停掉，生完再換回原函式
    local damnCalls, savedDirs = 0, IsoDirections
    IsoDirections = { N = "N" }
    local damnDefaults = function() damnCalls = damnCalls + 1 end
    DAMN = { Parts = { processDefaults = damnDefaults } }
    addVehicleDebug = function() DAMN.Parts:processDefaults(); return nil end
    local v2, why2 = M.Unpack.spawn(fullSnap, {}, "N")
    check(v2 == nil and why2 == "BLOCKED" and damnCalls == 0 and DAMN.Parts.processDefaults == damnDefaults,
        "addVehicleDebug 期間 damnlib 的空槽隨機補件不動作，之後換回原函式")
    DAMN, IsoDirections = nil, savedDirs
end
print("Unpack.spawn：生車當下原版換車表沒有這款、生完原樣放回；生車就帶快照的外觀編號（issue #10）")
do (function()
    local savedDirs = IsoDirections
    IsoDirections = { N = "N" }
    local truck, step = { General = { "Base.PickUpTruckLightsFire" }, Alternate = { "Base.PickUpTruck" } }, { General = { "Base.StepVanMail" } }
    local swapFn, regions = function() end, {}
    local swaps = { PickUpTruck = truck, StepVan = step, General = regions, CheckSwap = swapFn }
    ProfessionVehicles = swaps
    local function intact()
        local n = 0
        for _ in pairs(ProfessionVehicles) do n = n + 1 end
        return n == 4 and ProfessionVehicles == swaps and swaps.PickUpTruck == truck and ProfessionVehicles.StepVan == step
            and ProfessionVehicles.General == regions and ProfessionVehicles.CheckSwap == swapFn
    end
    local during, skins = {}, {}
    local function spawnAs(result)
        addVehicleDebug = function(_, _, skin)
            during[#during + 1] = ProfessionVehicles and ProfessionVehicles.PickUpTruck == nil and ProfessionVehicles.StepVan == step
                and ProfessionVehicles.General == regions and ProfessionVehicles.CheckSwap == swapFn
            skins[#skins + 1] = skin == nil and "nil" or skin
            return result()
        end
        quiet = true
        local v, why = M.Unpack.spawn(fullSnap, {}, "N")
        quiet = false
        return v == nil and why == "BLOCKED"
    end
    fullSnap.skin = 3
    local none, noneBack = spawnAs(function() return nil end), intact()
    local out, outBack = spawnAs(function() return { getSqlId = function() return -1 end } end), intact()
    fullSnap.skin = 0
    local threw, threwBack = spawnAs(function() error("addVehicleDebug threw") end), intact()
    check(during[1] and during[2] and during[3], "生車當下換車表沒有這款，別的車款和函式都在")
    check(none and noneBack and out and outBack, "沒生出車、車沒放進世界：換車表逐項同原本（同一個表）")
    check(threw and threwBack, "生車函式丟錯：回 BLOCKED，換車表仍完整放回")
    fullSnap.skin = -1
    spawnAs(function() return nil end)
    for _, n in ipairs({ 4, 5 }) do -- the fake script has 4 skins
        fullSnap.skin = n
        spawnAs(function() return nil end)
    end
    fullSnap.skin = nil
    spawnAs(function() return nil end)
    check(skins[1] == 3 and skins[3] == 0 and skins[4] == "nil" and skins[5] == "nil" and skins[6] == "nil" and skins[7] == "nil",
        "生車就帶快照的外觀編號（0 和最後一種都算）；沒有編號、-1、或這款已經沒有那種外觀，照舊讓引擎抽")
    ProfessionVehicles = { StepVan = step }
    local unlisted = spawnAs(function() return nil end)
    check(unlisted and ProfessionVehicles.PickUpTruck == nil and ProfessionVehicles.StepVan == step,
        "這款不在換車表：照常生車，表裡不會多出這一款")
    ProfessionVehicles = nil
    check(spawnAs(function() return nil end), "沒有換車表：照常生車，不出錯")
    IsoDirections = savedDirs
end)() end
addVehicleDebug = savedAdd

print("Unpack：addVehicleDebug 沒把車放進世界（sqlId -1）＝生車失敗，膠囊與紀錄不動（正式服 2026-10-19 有車整台消失）")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local S = M.Snapshot
    local saved = { add = addVehicleDebug, dirs = IsoDirections, restore = S.restore, cargo = S.restoreCargo }
    IsoDirections = { N = "N" }
    local restored = 0
    local cargo = 0
    S.restore = function(v) restored = restored + 1; v.key = 1 end
    S.restoreCargo = function() cargo = cargo + 1; return { home = 0, other = 0, ground = 0 } end
    local spot = { getX = function() return 3 end, getY = function() return 4 end, getZ = function() return 0 end }
    -- an invalid spot (indoors outside a vehicle zone) skips addToWorld and VehiclesDB2, yet the vehicle comes back
    -- (LuaManager.java:10817-10828); getSquare() is worked out from x, y, z (BaseVehicle.java:9769)
    local function spawned(sqlId)
        local v = { key = 555, written = false }
        v.getSqlId = function() return sqlId end
        v.getSquare = function() return spot end
        v.getId = function() return 9 end
        v.getKeyId = function() return v.key end
        v.getSkinIndex = function() return 0 end
        v.exit = function() v.written = true end
        v.updateTotalMass = function() v.mass = 500 + cargo * 1000 end -- the real one adds up what is in the containers now
        return v
    end
    local p = newPlayer("unpacker", false)
    local function capsule()
        local cap = p.inv:AddItem(instanceItem(M.TYPES[1].loaded))
        Store.write(cap.id, { state = "PACKED", settled = true, script = "Base.PickUpTruck", keyId = 1, rust = 0, parts = {},
            hsv = { 0.1, 0.2, 0.3 }, engine = { 50, 40, 60 }, history = { { ev = "PACKED", car = 7 } } })
        return cap
    end
    local lost, kept = capsule(), capsule()
    local fired, savedTrigger = {}, triggerEvent
    triggerEvent = function(name, v, spawnKey)
        fired[#fired + 1] = { name = name, v = v, key = spawnKey, restored = restored, nowKey = v:getKeyId(), cargo = cargo,
            written = v.written, mass = v.mass }
    end
    quiet = true
    addVehicleDebug = function() return spawned(-1) end
    local refused = M.Unpack.unpack(p, lost, spot, "N", {})
    local refusedRec, restoredRefused, firedRefused = Store.read(lost.id), restored, #fired
    local car
    addVehicleDebug = function() car = spawned(41); return car end
    local placed = M.Unpack.unpack(p, kept, spot, "N", {})
    local placedCar = car
    cargo = 0 -- an admin restore: no capsule, no cargo
    local back = M.Unpack.spawn(Store.read(kept.id), spot, "N")
    quiet = false
    triggerEvent = savedTrigger
    check(#fired == 2 and fired[1].mass == 1500 and fired[2].mass == 500 and fired[2].v == back,
        "車重：貨物放回之後、車已還原事件之前重算一次（含貨物）；管理員補回沒有貨物也重算（issue #9）")
    check(firedRefused == 0 and #fired == 2 and fired[1].name == "OnMinidoracatPackThrowVehicleRestored" and fired[1].v == placedCar
        and fired[1].key == 555 and fired[1].nowKey == 1 and fired[1].restored == 1 and fired[1].cargo == 1
        and fired[1].written == false and placedCar.written,
        "車已還原事件：放進世界的車在 restore、restoreCargo 之後、寫庫（exit）之前觸發一次，帶車與生車時的 keyId；沒放進世界的不觸發")
    check(refused.ok == false and refused.why == "BLOCKED" and restoredRefused == 0 and refusedRec.state == "PACKED"
        and refusedRec.history[#refusedRec.history].ev == "UNPACK_FAILED" and p.inv:getItemWithIDRecursiv(lost.id) == lost,
        "車沒放進世界：BLOCKED、快照不寫進那台車、紀錄退回 PACKED、膠囊留在背包")
    check(placed.ok and placed.sqlId == 41 and Store.read(kept.id).state == "UNPACKED" and p.inv:getItemWithIDRecursiv(kept.id) == nil,
        "車放進世界（有 sqlId）：照常展開")
    addVehicleDebug, IsoDirections, S.restore, S.restoreCargo = saved.add, saved.dirs, saved.restore, saved.cargo
end)() end

print("Snapshot.restore：改裝 hook 照 part modData 決定留不留零件（Autotsar tsarslib Tuning2；正式服 2026-10-18 展開後改裝件不見）")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { add = addVehicleDebug, dirs = IsoDirections, utils = VehicleUtils, inst = instanceItem }
    IsoDirections = { N = "N" }
    VehicleUtils = { callLua = function(fn, ...) return fn(...) end }
    local Item, Part, Car = {}, {}, {}
    Item.__index, Part.__index, Car.__index = Item, Part, Car
    local function item(fullType, cond) return setmetatable({ type = fullType, cond = cond or 100, md = {} }, Item) end
    function Item:getFullType() return self.type end
    function Item:getCondition() return self.cond end
    function Item:setConditionNoSound(c) self.cond = c end
    function Item:hasModData() return next(self.md) ~= nil end
    function Item:getModData() return self.md end
    function Item:IsDrainable() return false end
    function Item:getMaxCapacity() return self.max or -1 end -- InventoryItem.java:253
    function Item:setMaxCapacity(n) self.max = n end
    local sizes = { ["Base.TankS"] = 39, ["Base.TankB"] = 59, ["Base.Rack"] = 35, ["Base.TrunkS"] = 70, ["Base.TireOld"] = 30 }
    instanceItem = function(t) local it = item(t); it.max = sizes[t]; return it end
    function Part:getContainerCapacity() return self.item and self.item:getMaxCapacity() or self.scriptCap or 0 end -- VehiclePart.java:349-361
    function Part:getId() return self.id end
    function Part:getCondition() return self.cond end
    function Part:setCondition(c) self.cond = c; if self.item then self.item.cond = c end end -- VehiclePart.java:870-886
    function Part:getInventoryItem() return self.item end
    function Part:setInventoryItem(it) self.item, self.holds = it, it and it:getMaxCapacity() end -- its container is sized now (VehiclePart.java:184-219)
    function Part:hasModData() return next(self.md) ~= nil end
    function Part:getModData() return self.md end
    function Part:getTable(name) return self.tables and self.tables[name] end
    function Part:getItemType() return { isEmpty = function() return false end } end
    function Part:getItemContainer() return nil end
    function Part:isContainer() return false end
    function Part:getDoor() return nil end
    function Part:getWindow() return nil end
    function Part:getLight() return nil end
    for _, f in ipairs({ "setSkinIndex", "updateSkin", "setColorHSV", "setRust", "setBloodIntensity", "setEngineFeature",
        "setHotwired", "setAlarmed", "setHeadlightsOn", "updatePartStats", "updateBulletStats", "updateTotalMass",
        "doDamageOverlay", "exit" }) do
        Car[f] = function() end
    end
    function Car:getScriptName() return "Base.PickUpTruck" end
    function Car:getScript() return getScriptManager():getVehicle("Base.PickUpTruck") end
    function Car:getSkinIndex() return 0 end
    function Car:getColorHue() return 0.1 end
    function Car:getColorSaturation() return 0.2 end
    function Car:getColorValue() return 0.3 end
    function Car:getRust() return 0 end
    function Car:getBloodIntensity() return 0 end
    function Car:getEngineQuality() return 50 end
    function Car:getEngineLoudness() return 40 end
    function Car:getEnginePower() return 60 end
    function Car:getKeyId() return self.keyId or 7 end
    function Car:isHotwired() return false end
    function Car:isAlarmed() return false end
    function Car:getHeadlightsOn() return false end
    function Car:hasModData() return false end
    function Car:getModData() return self.md end
    function Car:getPartCount() return #self.list end
    function Car:getPartByIndex(i) return self.list[i + 1] end
    function Car:getPartById(id) return self.byId[id] end
    function Car:getSqlId() return 1 end -- placed: VehiclesDB2 numbered it
    -- the ignition (BaseVehicle.ignitionSwitch): getCurrentKey reads its first item, setCurrentKey adds one (nil adds
    -- nothing), BaseVehicle.java:9673-9680; createVehicleKey names it after the vehicle (BaseVehicle.java:1145-1157)
    local Key = {}
    Key.__index = Key
    local function key(keyId, name, custom) return setmetatable({ keyId = keyId, name = name, custom = custom == true }, Key) end
    function Key:getKeyId() return self.keyId end
    function Key:getName() return self.name end
    function Key:setName(n) self.name = n end
    function Key:isCustomName() return self.custom end
    function Key:setCustomName(b) self.custom = b end
    function Key:getContainer() return self.box end
    local function ignition(c)
        c.ign = c.ign or { list = {}, Remove = function(box, k)
            for i, x in ipairs(box.list) do if x == k then table.remove(box.list, i); k.box = nil; return end end
        end }
        return c.ign
    end
    function Car:setKeyId(k) self.keyId = k end
    function Car:getCurrentKey() return ignition(self).list[1] end
    function Car:setCurrentKey(k)
        if not k then return end
        local box = ignition(self)
        box.list[#box.list + 1] = k
        k.box = box
    end
    function Car:createVehicleKey() return key(self.keyId, "Car Key - " .. self:getScriptName()) end
    -- the tsarslib Tuning2 hooks, the parts that matter here (ATATuning2.lua): install drops the item of a slot whose
    -- tuning2 names no model (ModelByModData :451-452); a guard parks the condition of the part it protects in that
    -- part's modData and shows 100 (InstallComplete.Tuning :571-600); uninstall gives the parked condition back
    local function install(car, part)
        local t2 = part:getModData().tuning2
        if not (t2 and part:getInventoryItem()) then return end
        if not t2.model then part:setInventoryItem(nil) return end
        for _, id in ipairs(t2.protection or {}) do
            local guarded = car:getPartById(id)
            local g = guarded:getModData()
            g.tuning2 = g.tuning2 or {}
            if guarded:getInventoryItem() then
                g.tuning2.health = guarded:getCondition()
                guarded:setCondition(100)
            end
        end
    end
    local function uninstall(car, part)
        local t2 = part:getModData().tuning2
        for _, id in ipairs(t2 and t2.protection or {}) do
            local g = car:getPartById(id):getModData().tuning2
            if g and g.health then car:getPartById(id):setCondition(g.health); g.health = nil end
        end
    end
    local hooks = { install = { complete = install }, uninstall = { complete = uninstall } }
    -- parts in script order: the guarded headlight comes before its bull bar (ATA Jeep and Samara windows, headlights)
    local function car(parts)
        local c = setmetatable({ list = {}, byId = {}, md = {} }, Car)
        for _, s in ipairs(parts) do
            local p = setmetatable({ id = s[1], item = s[2] and item(s[2], s[3]), cond = s[3] or 100, md = s[4],
                tables = s[5] }, Part)
            c.list[#c.list + 1] = p
            c.byId[p.id] = p
        end
        return c
    end
    local bulb = "Base.LightBulb"
    local packed = car({
        { "Headlight", bulb, 86, { tuning2 = { health = 60, protectionRequireUninstalled = { Bullbar = true } } } },
        { "Bullbar", bulb, 90, { tuning2 = { model = "Bar2", protection = { "Headlight" } } }, hooks },
        { "Spoiler", bulb, 100, { tuning2 = { model = "Rear1" } }, hooks },
        { "Skirts", nil, 100, { tuning2 = {} }, hooks },
    })
    -- a fresh spawn as ATATuning2.Create.Tuning leaves it: slots tuning2 = {}, one slot rolled a random part
    local fresh = car({
        { "Headlight", bulb, 77, {} },
        { "Bullbar", nil, 100, { tuning2 = {} }, hooks },
        { "Spoiler", nil, 100, { tuning2 = {} }, hooks },
        { "Skirts", bulb, 100, { tuning2 = { model = "Rand" } }, hooks },
    })
    addVehicleDebug = function() return fresh end
    local v = M.Unpack.spawn(M.Snapshot.capture(packed), {}, "N")
    local bar, spoiler, light, skirts = fresh.byId.Bullbar, fresh.byId.Spoiler, fresh.byId.Headlight, fresh.byId.Skirts
    check(v == fresh and bar.item ~= nil and spoiler.item ~= nil and bar.md.tuning2.model == "Bar2"
        and spoiler.md.tuning2.model == "Rear1" and bar.cond == 90 and bar.item.cond == 90,
        "快照裡裝著的改裝件都裝回去、型號照快照（新車那槽的 tuning2 沒有型號，hook 會把物品拿掉）")
    check(light.cond == 86 and light.item.cond == 86 and light.md.tuning2.health == 60
        and light.md.tuning2.protectionRequireUninstalled.Bullbar == true,
        "排在護槓前面、被它保護的大燈：狀況與停著的真實狀況照快照（護槓的 hook 後跑也蓋不掉）")
    check(skirts.item == nil and next(skirts.md.tuning2) == nil, "快照裡空著的改裝槽維持空的（新車隨機抽到的拿掉）")

    print("零件物品自己的容量跟著車走：安瑞斯鎮直升機的油箱 1300 升（issue #18）")
    -- a car with one part, its item at `max` litres, on a vehicle whose script asks for `script`
    local function one(id, t, max, script)
        local c = car({ { id, t, 100, {} } })
        c.list[1].item.max, c.list[1].scriptCap = max, script
        return c
    end
    -- packs it, sends the record through its file format, unpacks it into a new car that rolled `rolled`
    local function trip(id, t, max, script, rolled, old)
        local s = M.Snapshot.capture(one(id, t, max, script))
        if old then s.parts[id].max = nil end -- packed by 0.5.29 or earlier
        s = M.Json.decode(M.Json.encode(s))
        local f = one(id, rolled, script or sizes[rolled], script)
        addVehicleDebug = function() return f end
        M.Unpack.spawn(s, {}, "N")
        local it, holds = f.list[1].item, f.list[1].holds
        return string.format("%s %d", string.sub(it.type, 6), it:getMaxCapacity()) .. (holds == it:getMaxCapacity() and "" or " holds " .. tostring(holds))
    end
    local S, B = "Base.TankS", "Base.TankB"
    check(trip("GasTank", B, 1300, 1300, S) == "TankB 1300" and trip("GasTank", B, 1300, 1300, B) == "TankB 1300",
        "1300 升的油箱：新車抽到別種或同一種，放出來都是 1300")
    check(trip("GasTank", B, 1300, 1300, S, true) == "TankB 1300" and trip("GasTank", B, 1300, 1300, B, true) == "TankB 1300",
        "還在膠囊裡的舊紀錄（沒記容量）：照車輛腳本的 1300")
    check(trip("GasTank", B, 59, 1300, S) == "TankB 1300" and trip("GasTank", B, 59, 1300, B) == "TankB 1300",
        "已經被弄成普通油箱大小的：收放一次補回 1300")
    check(trip("GasTank", B, 200, 1300, S) == "TankB 200" and trip("GasTank", B, 200, 1300, B) == "TankB 200",
        "別的來源改的容量（200）：照紀錄，不補也不縮")
    check(trip("GasTank", B, 59, nil, S) == "TankB 59" and trip("GasTank", B, 59, nil, S, true) == "TankB 59"
        and trip("GasTank", B, 59, 20, S) == "TankB 59" and trip("GasTank", B, 59, 20, S, true) == "TankB 59"
        and trip("GasTank", B, 20, 20, S) == "TankB 20",
        "腳本沒寫容量或寫得比油箱小（原版車）：維持油箱自己的 59；腳本改小的 20 也照舊")
    check(trip("ATA2RoofRack", "Base.Rack", 65, nil, "Base.TankS") == "Rack 65" and trip("TruckBed", "Base.TrunkS", 70, 130, "Base.Rack") == "TrunkS 70"
        and trip("TruckBed", "Base.TrunkS", 70, 130, "Base.TrunkS") == "TrunkS 70" and trip("TireFrontLeft", "Base.TireOld", 30, 400, "Base.Rack") == "TireOld 30"
        and trip("TireFrontLeft", "Base.TireOld", 400, 400, "Base.Rack") == "TireOld 400",
        "車頂架、換過的小後車廂、輪胎：照自己的容量，腳本寫得更大也不補大")
    check(trip("TruckBed", "Base.TrunkS", 70, 130, "Base.Rack", true) == "TrunkS 70",
        "油箱以外的舊紀錄：照物品自己的，和以前一樣")
    check(trip("Headlight", bulb, nil, nil, S) == "LightBulb -1", "沒有容量的零件：不寫容量")
    check(M.Snapshot.capture(one("Headlight", bulb)).parts.Headlight.max == nil, "沒有容量的零件：紀錄不多存")

    print("Snapshot.restore：外觀編號設好、零件裝回之後才重新貼圖；W900 貨櫃請它自己的函式重畫（issue #10）")
    local function repaint(visual, n, count)
        local f, steps = car({ { "TruckBedContainer_1", nil, 100, {} } }), {}
        f.skin = "engine"
        f.getScript = function() return { getSkinCount = function() return count or 4 end } end
        f.setSkinIndex = function(_, n) f.skin = n; steps[#steps + 1] = "skin" .. n end
        f.updateSkin = function() steps[#steps + 1] = "paint" .. tostring(f.skin) end
        W900ContainerVisual = visual and { applyForVehicle = function(c, force)
            steps[#steps + 1] = "box" .. tostring(c == f and force == true and f.byId.TruckBedContainer_1.item ~= nil and f.skin)
            visual()
        end }
        local swap = {}
        local swaps = { PickUpTruck = swap }
        ProfessionVehicles = swaps
        addVehicleDebug = function() return swaps.PickUpTruck == nil and f end
        local s = M.Snapshot.capture(car({ { "TruckBedContainer_1", bulb, 90, {} } }))
        s.skin = n or 2
        quiet = true
        local ok, got = pcall(M.Unpack.spawn, s, {}, "N")
        quiet = false
        local same = ProfessionVehicles == swaps and swaps.PickUpTruck == swap
        W900ContainerVisual, ProfessionVehicles = nil, nil
        return ok and got == f and same and table.concat(steps, " ")
    end
    check(repaint(nil) == "skin2 paint2", "沒裝 rSemiTruck：設好編號後重新貼圖一次，不出錯；換車表生車時沒有這款、放好車後是原本那個表")
    check(repaint(nil, 3) == "skin3 paint3" and repaint(nil, 4) == "paintengine" and repaint(nil, 5) == "paintengine"
        and repaint(nil, 0, 0) == "paintengine",
        "車輛 MOD 少了那種外觀（編號等於或超過總數）：留著引擎抽的，不寫越界編號（寫了重新貼圖會變成沒有貼圖）")
    check(repaint(function() end) == "skin2 box2 paint2", "裝了 rSemiTruck：貨櫃零件裝回、編號設好之後強制重畫一次，再重新貼圖")
    check(repaint(function() error("another mod's bug") end) == "skin2 box2 paint2", "它的重畫丟錯：車照樣放好、照樣重新貼圖")

    print("Snapshot：點火開關上的鑰匙跟著車走（正式服 2026-10-28：收車時鑰匙退回背包，被當成多的刪掉）")
    local named, plain, none, long = car({}), car({}), car({}), car({})
    named.keyId, plain.keyId, long.keyId = 42, 43, 44
    named:setCurrentKey(key(42, "My truck", true))
    plain:setCurrentKey(key(43, "Car Key - Base.PickUpTruck"))
    long:setCurrentKey(key(44, string.rep("x", 200), true))
    local sNamed, sPlain, sNone = M.Snapshot.capture(named), M.Snapshot.capture(plain), M.Snapshot.capture(none)
    check(sNamed.ignition == true and sNamed.keyName == "My truck" and sPlain.ignition == true and sPlain.keyName == nil
        and sNone.ignition == false and sNone.keyName == nil and #M.Snapshot.capture(long).keyName == 64,
        "收車：記下點火開關上有沒有鑰匙，玩家改過名的另記名稱（最多 64 字）")
    local function spawnFrom(snap, stray)
        local f = car({})
        if stray then f:setCurrentKey(stray) end
        addVehicleDebug = function() return f end
        return M.Unpack.spawn(snap, {}, "N")
    end
    local old = M.Json.copy(sPlain)
    old.ignition = nil -- packed before this change: the key went to the packer then
    local vNamed, vPlain, vNone, vOld = spawnFrom(sNamed), spawnFrom(sPlain), spawnFrom(sNone), spawnFrom(old)
    local vStray = spawnFrom(sPlain, key(999, "Car Key - random"))
    local function only(v) local l = ignition(v).list; return #l == 1 and l[1] or nil end
    local kNamed, kPlain, kStray = only(vNamed), only(vPlain), only(vStray)
    check(kNamed and kNamed.keyId == 42 and kNamed.name == "My truck" and kNamed.custom == true,
        "展開：新車點火開關上有一把同 keyId 的鑰匙，名稱照玩家改的")
    check(kPlain and kPlain.keyId == 43 and kPlain.name == "Car Key - Base.PickUpTruck" and not kPlain.custom,
        "沒改過名的照原版命名")
    check(kStray and kStray.keyId == 43, "新車點火開關已有別的 MOD 放的鑰匙（keyId 不對）：換成這台車的，只留一把")
    check(vNone:getCurrentKey() == nil and vOld:getCurrentKey() == nil,
        "收車時點火開關是空的、舊紀錄（沒有 ignition）：新車點火開關也是空的")
    addVehicleDebug, IsoDirections, VehicleUtils, instanceItem = saved.add, saved.dirs, saved.utils, saved.inst
end)() end

print("Admin.restore：可補的狀態、CAR_EXISTS、checked、先改 RESTORED 再生車")
local spawnFails, restoringId, fileAtSpawn = false, nil, {}
M.Unpack.spawn = function(s)
    fileAtSpawn[restoringId] = s.state .. "/" .. tostring(Store.read(restoringId).state)
    if spawnFails then return nil, "BLOCKED" end
    local sq = { getX = function() return 1 end, getY = function() return 2 end, getZ = function() return 0 end }
    return { getSquare = function() return sq end, getSqlId = function() return 99 end, getId = function() return 5 end }, {}
end
local function restore(id, x, checked)
    restoringId = id
    return Admin.restore(admin, id, x or 1, 2, 0, "gave water back", checked)
end
quiet = true
local notRestorable = {}
for id, st in pairs({ [501] = { "VOID", true }, [502] = { "RESTORED", true }, [503] = { "UNPACKED", true } }) do
    rec(id, st[1], st[2])
    notRestorable[#notRestorable + 1] = restore(id, 1, true).why
end
rec(504, "PACKED", true)
loadedCars = { fakeCar(7) }
local r504 = restore(504)
loadedCars = {}
rec(505, "PACKED", nil)
local r505 = restore(505)
local r505checked = restore(505, 1, true)
rec(506, "PACKED", true)
local r506 = restore(506)
local s506 = Store.read(506)
local claim506, why506 = Store.claim(506, player)
rec(507, "UNPACKED", nil)
local r507 = restore(507, 1, true)
rec(508, "UNPACKED", nil)
spawnFails = true
local r508 = restore(508, 1, true)
spawnFails = false
nowMs = nowMs + Store.SETTLE_MS
Store.settleDue(nowMs)
local s508 = Store.read(508)
rec(509, "PACKED", true)
local r509 = restore(509, 900)
quiet = false
check(table.concat(notRestorable, ",") == "NOT_RESTORABLE,NOT_RESTORABLE,NOT_RESTORABLE", "VOID、RESTORED、已落盤 UNPACKED 不能補：" .. table.concat(notRestorable, ","))
check(r504.why == "CAR_EXISTS", "紀錄的車找得到 -> CAR_EXISTS")
check(r505.why == "CHECK_SITE" and r505checked.ok, "uncertain 的 PACKED 要 checked 才補")
check(r506.ok and r506.sqlId == 99 and fileAtSpawn[506] == "RESTORED/RESTORED", "生車時快照與檔案已是 RESTORED（" .. tostring(fileAtSpawn[506]) .. "）")
local last506 = s506.history[#s506.history]
check(last506.ev == "RESTORED" and last506.car == 99 and last506.note == "gave water back" and last506.items == "Base.WaterBottle*2"
    and s506.history[#s506.history - 1].ev == "RESTORE_START", "記 RESTORE_START、RESTORED（新車、備註、貨物清單）")
check(claim506 == nil and why506 == "NOT_PACKED", "補回後原膠囊不能再展開")
check(r507.ok and Store.read(507).state == "RESTORED", "uncertain 的 UNPACKED 確認後可補")
check(r508.why == "BLOCKED" and s508.state == "UNPACKED" and s508.settled == nil and Store.uncertain(508, s508)
    and s508.history[#s508.history].ev == "RESTORE_FAILED", "生車失敗退回原狀態，仍是 uncertain（不會被 settle）")
check(r509.why == "BLOCKED" and Store.read(509).state == "PACKED", "補回位置沒載入 -> BLOCKED，不動狀態")

print("Guard：清空規則（哪些狀態清、哪些不動）與貨物鎖")
local owner = newPlayer("owner", false)
local function packedCapsule(state, settled, loaded)
    local cap = instanceItem(loaded or M.TYPES[1].loaded)
    local water, bag, pencil = newItem("Base.WaterBottle"), newItem("Base.Bag_Schoolbag", true), newItem("Base.Pencil")
    cap.inv:AddItem(water)
    cap.inv:AddItem(bag)
    bag.inv:AddItem(pencil)
    owner.inv:AddItem(cap)
    Store.write(cap.id, { state = state, settled = settled, script = "Base.PickUpTruck",
        sealed = { water.id, bag.id, pencil.id }, history = { { ev = "PACKED", car = 7 } } })
    return cap, water, bag, pencil
end
local function topLevel(type)
    local n = 0
    for _, x in ipairs(owner.inv.list) do if x.type == type then n = n + 1 end end
    return n
end
-- { state, settled, cleared?, marked? }：marked＝世界存檔已知道這次展開（ModData 標記）
local clearCases = {
    { "UNPACKED", true, true, true }, { "VOID", nil, true },
    { "PACKED", nil, false }, { "UNPACKED", nil, false }, { "RESTORED", true, false }, { "PACKED", true, false },
}
quiet = true
local clearResults = {}
for _, c in ipairs(clearCases) do
    local cap = packedCapsule(c[1], c[2])
    if c[4] then Store.mark(cap.id) end
    local empties = topLevel(M.TYPES[1].empty)
    guardPass(owner)
    local gone = owner.inv:getItemWithIDRecursiv(cap.id) == nil
    local h = Store.read(cap.id).history
    local cleared = gone and topLevel(M.TYPES[1].empty) == empties + 1 and h[#h].ev == "CLEARED"
        and h[#h].items:find("Base.Pencil*1", 1, true) ~= nil
    clearResults[#clearResults + 1] = { (c[3] and cleared) or (not c[3] and not gone and h[#h].ev ~= "CLEARED"),
        c[1] .. (c[2] and "+settled" or "+unsettled") .. (c[3] and " -> 換成空膠囊、記 CLEARED 與貨物" or " -> 不動") }
    if not gone then owner.inv:Remove(cap) end
end
do -- same type back: a cleared steam capsule becomes an empty steam capsule (checked with the others below)
    local steam = M.TYPE_BY_ID.Steam
    local steamCap = packedCapsule("VOID", nil, steam.loaded)
    local before = topLevel(steam.empty)
    guardPass(owner)
    clearResults[#clearResults + 1] = { owner.inv:getItemWithIDRecursiv(steamCap.id) == nil
        and topLevel(steam.empty) == before + 1, "清空時換成同一種空膠囊（蒸汽換蒸汽）" }
end
local stale = packedCapsule("UNPACKED", true)
Store.mark(stale.id)
local unpackRes = M.Unpack.unpack(owner, stale, nil, "N")
local staleGone = owner.inv:getItemWithIDRecursiv(stale.id) == nil
local cap, water, bag, pencil = packedCapsule("PACKED", true)
cap.inv:Remove(water)
owner.inv:AddItem(water)
cap.inv:Remove(bag)
owner.inv:AddItem(bag)
guardPass(owner)
local lockH = Store.read(cap.id).history
cap.inv:Remove(water)
owner.inv:AddItem(water)
water.equipped = true
guardPass(owner)
nowMs = nowMs + Guard.FULL_MS -- 第二次是全查：只記一次 missing 要靠去重，不是靠沒重查
guardPass(owner)
local missing = 0
for _, e in ipairs(Store.read(cap.id).history) do
    if e.why == "missing" and e.items:find("#equipped#", 1, true) then missing = missing + 1 end
end
quiet = false
for _, cr in ipairs(clearResults) do check(cr[1], cr[2]) end
check(unpackRes.why == "CLEARED" and staleGone, "展開時遇到已落盤的 UNPACKED：拒絕並清空（CLEARED）")
check(bag.container == cap.inv and pencil.container == bag.inv and topLevel("Base.Bag_Schoolbag") == 0,
    "搬出的背包連同裡面的鉛筆放回膠囊，玩家身上不留")
local lockEv = lockH[#lockH]
check(lockEv.ev == "CARGO_LOCK" and lockEv.why == "returned" and lockEv.items:find("Base.WaterBottle", 1, true) ~= nil
    and lockEv.items:find("Base.Bag_Schoolbag", 1, true) ~= nil, "記 CARGO_LOCK returned（水瓶、背包）：" .. tostring(lockEv.items))
check(water.container == owner.inv and missing == 1, "裝備中的物品不硬拿，只記一次 missing（#equipped#）")

do -- 拿出模式（AllowCargoTakeOut）：主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Guard：伺服器允許拿出貨物時，跟著紀錄、不放回；沒落盤的照樣放回")
        owner.inv:Remove(cap) -- 上面貨物鎖那顆（水瓶裝備中）不參與
        SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
        quiet = true
        local open, water, bag, pencil = packedCapsule("PACKED", true)
        local s0 = Store.read(open.id)
        s0.manifest = { ["Base.WaterBottle"] = 1, ["Base.Bag_Schoolbag"] = 1 }
        Store.write(open.id, s0)
        open.inv:Remove(water)
        owner.inv:AddItem(water)
        bag.inv:Remove(pencil)
        owner.inv:AddItem(pencil)
        guardPass(owner)
        guardPass(owner)
        local s1 = Store.read(open.id)
        local taken = 0
        for _, e in ipairs(s1.history) do if e.ev == "CARGO_TAKEN" then taken = taken + 1 end end
        local last = s1.history[#s1.history]
        owner.inv:Remove(open)
        local settling, water2 = packedCapsule("PACKED", nil)
        settling.inv:Remove(water2)
        owner.inv:AddItem(water2)
        guardPass(owner)
        local h2 = Store.read(settling.id).history
        owner.inv:Remove(settling)
        local R = M.Rules
        local only = R.cargoOpen({ state = "PACKED", settled = true }) and not R.cargoOpen({ state = "PACKED", settled = false })
            and not R.cargoOpen({ state = "UNPACKED", settled = true }) and not R.cargoOpen({ state = "VOID", settled = true })
            and not R.cargoOpen(nil)
        SandboxVars = nil
        local off = not R.cargoOpen({ state = "PACKED", settled = true })
        quiet = false
        check(water.container == owner.inv and pencil.container == owner.inv,
            "已落盤的膠囊：拿出的水瓶、背包裡拿出的鉛筆都留在玩家身上")
        check(#s1.sealed == 1 and s1.sealed[1] == bag.id and s1.manifest["Base.Bag_Schoolbag"] == 1
            and s1.manifest["Base.WaterBottle"] == nil, "紀錄只剩還在膠囊裡的背包（sealed、manifest）")
        check(taken == 1 and last.ev == "CARGO_TAKEN" and last.items:find("Base.WaterBottle*1", 1, true) ~= nil
            and last.items:find("Base.Pencil*1", 1, true) ~= nil, "記一次 CARGO_TAKEN（水瓶、鉛筆），第二輪不重記：" .. tostring(last.items))
        check(water2.container == settling.inv and h2[#h2].ev == "CARGO_LOCK" and h2[#h2].why == "returned",
            "剛收好、還沒落盤的膠囊照樣放回（CARGO_LOCK returned）")
        check(only and off, "Rules.cargoOpen：只有已落盤的 PACKED，而且沙盒開著")
    end)()
end

do -- 指紋快取：主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Guard：貨物沒動時只比件數與重量；動了照樣放回（包括袋子裡的），件數重量都一樣的調包等 FULL_MS 那次全查；身上任何深度的膠囊都找得到")
        quiet = true
        local cap, water, bag, pencil = packedCapsule("PACKED", true)
        local key = newItem("Base.Key1") -- 零重量（專用伺服器上本 MOD 的物品就讀成 0）：只有件數看得出它被拿走
        bag.inv:AddItem(key)
        local s = Store.read(cap.id)
        s.sealed[#s.sealed + 1] = key.id
        Store.write(cap.id, s)
        guardPass(owner) -- 第一次逐件核對，記下指紋
        bag.inv:Remove(key) -- 從膠囊裡的書包拿出鑰匙
        owner.inv:AddItem(key)
        guardPass(owner)
        local nestedBack = key.container == cap.inv
        cap.inv:Remove(water) -- 拿出水瓶、塞一支鉛筆進去：件數一樣，重量不一樣
        owner.inv:AddItem(water)
        cap.inv:AddItem(newItem("Base.Pencil"))
        guardPass(owner)
        local swapBack = water.container == cap.inv
        bag.inv:Remove(pencil) -- 從書包拿出鉛筆、塞一個一樣重的橡皮擦：件數、重量都一樣
        owner.inv:AddItem(pencil)
        bag.inv:AddItem(newItem("Base.Eraser"))
        nowMs = nowMs + Guard.FULL_MS
        guardPass(owner)
        local equalBack = pencil.container == cap.inv
        owner.inv:Remove(cap)
        local pouch = newItem("Base.Bag_Schoolbag", true) -- 作廢的膠囊放在身上的書包裡
        owner.inv:AddItem(pouch)
        local inner = instanceItem(M.TYPES[1].loaded)
        pouch.inv:AddItem(inner)
        Store.write(inner.id, { state = "VOID", script = "Base.PickUpTruck", sealed = {}, history = { { ev = "PACKED", car = 9 } } })
        guardPass(owner)
        local ih = Store.read(inner.id).history
        local innerCleared = pouch.inv:getItemWithIDRecursiv(inner.id) == nil and #pouch.inv.list == 1
            and pouch.inv.list[1].type == M.TYPES[1].empty and ih[#ih].ev == "CLEARED"
        owner.inv:Remove(pouch)
        quiet = false
        check(nestedBack, "記下指紋後才從膠囊裡的書包拿出零重量的鑰匙（只有件數變）：下一輪照樣放回膠囊")
        check(swapBack, "拿出水瓶、塞一支鉛筆（件數一樣、重量不一樣）：下一輪照樣放回")
        check(equalBack, "件數重量都一樣的調包：FULL_MS 那次全查放回")
        check(innerCleared, "身上書包裡的作廢膠囊也找得到：換成空膠囊、記 CLEARED")
    end)()
end

do -- 膠囊放進從它裡面拿出來的書包：主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Guard：拿出來的書包裝著膠囊時不放回（42.22 的 AddItem 拒收，先 Remove 會兩個一起不見）；膠囊拿出書包後照常放回")
        quiet = true
        local cap, _, bag, pencil = packedCapsule("PACKED", true)
        guardPass(owner)
        cap.inv:Remove(bag)
        owner.inv:AddItem(bag)
        owner.inv:Remove(cap)
        bag.inv:AddItem(cap)
        guardPass(owner)
        local h = Store.read(cap.id).history
        local held = bag.container == owner.inv and cap.container == bag.inv and h[#h].why == "missing"
            and h[#h].items:find("#holds#", 1, true) ~= nil
        local pencilBack = pencil.container == cap.inv
        bag.inv:Remove(cap)
        owner.inv:AddItem(cap)
        nowMs = nowMs + Guard.FULL_MS -- 膠囊裡的件數重量沒變：等下一次全查
        guardPass(owner)
        local h2 = Store.read(cap.id).history
        local bagBack = bag.container == cap.inv and h2[#h2].why == "returned"
        owner.inv:Remove(cap)
        -- 兩層：膠囊放進另一個袋子，那個袋子再放進拿出來的書包（holds 要往上走到書包）
        local cap2, _, bag2 = packedCapsule("PACKED", true)
        guardPass(owner)
        cap2.inv:Remove(bag2)
        owner.inv:AddItem(bag2)
        local pouch = newItem("Base.Bag_Schoolbag", true)
        bag2.inv:AddItem(pouch)
        owner.inv:Remove(cap2)
        pouch.inv:AddItem(cap2)
        guardPass(owner)
        local h3 = Store.read(cap2.id).history
        local deep = bag2.container == owner.inv and pouch.container == bag2.inv and cap2.container == pouch.inv
            and h3[#h3].why == "missing" and h3[#h3].items:find("#holds#", 1, true) ~= nil
        owner.inv:Remove(bag2)
        quiet = false
        check(held, "書包裝著膠囊：書包、膠囊都留在原處，記 missing（#holds#）")
        check(pencilBack, "書包裡的鉛筆照常放回膠囊")
        check(bagBack, "膠囊拿出書包後，下一次全查（FULL_MS）把書包放回膠囊")
        check(deep, "膠囊在書包裡的另一個袋子裡：書包、袋子、膠囊都留在原處，記 missing（#holds#）")
    end)()
end

do -- 回溯判斷：主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Guard.stale：世界存檔比展開舊（沒有 ModData 標記）時，車在才清空，車不在交給管理員")
        local function unpackedTo(car)
            local c = packedCapsule("UNPACKED", true)
            local s = Store.read(c.id)
            s.history[#s.history + 1] = { ev = "UNPACKED", car = car, x = 1, y = 1, z = 0 }
            Store.write(c.id, s)
            return c
        end
        quiet = true
        local lost = unpackedTo(4242) -- 車跟著世界回溯不見了
        guardPass(owner)
        local afterLost = Store.read(lost.id)
        local keptLost = owner.inv:getItemWithIDRecursiv(lost.id) ~= nil
        owner.inv:Remove(lost)
        local here = unpackedTo(4343) -- 當機：車已寫進 vehicles.db，膠囊跟著玩家存檔回來
        loadedCars[#loadedCars + 1] = fakeCar(4343)
        guardPass(owner)
        local hereGone = owner.inv:getItemWithIDRecursiv(here.id) == nil
        local hh = Store.read(here.id).history
        local thrown = unpackedTo(4444)
        local res = M.Unpack.unpack(owner, thrown, nil, "N")
        local thrownKept = owner.inv:getItemWithIDRecursiv(thrown.id) ~= nil
        owner.inv:Remove(thrown)
        local resolved = Admin.resolve(newPlayer("adm", true), thrown.id, "present", nil, true)
        quiet = false
        check(keptLost and afterLost.settled == nil and Store.uncertain(lost.id, afterLost)
            and afterLost.history[#afterLost.history].ev == "SUSPECT", "車不在：膠囊不動，紀錄改回當機前未確認（SUSPECT）")
        check(hereGone and hh[#hh].ev == "CLEARED" and Store.marked(here.id), "車在：清空重複的貨物並補上標記")
        check(res.ok == false and res.why == "UNCERTAIN" and thrownKept, "丟出時遇到同樣情況：拒絕（UNCERTAIN），膠囊不動")
        check(resolved.ok and Store.marked(thrown.id), "管理員判定「車在」後補上標記，下一輪照常清空")
    end)()
end

-- ===== Phase 3：落點範圍、收車權限、玩家身分（intent） =====
require "MinidoracatPackThrow/Footprint"
require "MinidoracatPackThrow/Rules"
local clientCommand
Events.OnClientCommand = { Add = function(fn) clientCommand = clientCommand or fn end } -- PlayerCommands' (the first)
require "MinidoracatPackThrow/PlayerCommands"
local Footprint, Rules, Play = M.Footprint, M.Rules, M.Play

print("Footprint：方向與範圍")
check(Footprint.dirOf(5, 1) == "E" and Footprint.dirOf(-5, 1) == "W" and Footprint.dirOf(1, 6) == "S"
    and Footprint.dirOf(0, -3) == "N" and Footprint.dirOf(3, 3) == "E", "丟出方向取最近的東南西北")
-- 假 VehicleScript（全域函式：主程式的 local 已接近 200 個上限）：外框 w×l；o.com＝重心往前移多少，
-- o.chassis＝{ 寬, 長 }（useChassisPhysicsCollision），o.shapes＝{ kind, size, at, turn, r }，都是乘過 scale 的格數
function vehicleScript(w, l, o)
    o = o or {}
    local function vec(t)
        return { x = function() return t[1] end, y = function() return t[2] end, z = function() return t[3] end }
    end
    local none = { 0, 0, 0 }
    return { getExtents = function() return vec({ w, o.h or 1, l }) end, neverSpawnKey = function() return false end,
        getCenterOfMassOffset = function() return vec({ 0, 0, o.com or 0 }) end,
        useChassisPhysicsCollision = function() return o.chassis ~= nil end,
        getPhysicsChassisShape = function() return vec(o.chassis and { o.chassis[1], 1, o.chassis[2] } or none) end,
        getPhysicsShapeCount = function() return #(o.shapes or {}) end,
        getPhysicsShape = function(_, i)
            local s = o.shapes[i + 1]
            return { getTypeString = function() return s.kind or "box" end, getExtents = function() return vec(s.size or none) end,
                getOffset = function() return vec(s.at or none) end, getRotate = function() return vec(s.turn or none) end,
                getRadius = function() return s.r or 0 end }
        end }
end
-- 車身繞中心最多偏 0.2 rad（addVehicleDebug）：四角在各角度都要落在 box 內
function bodyInside(x, y, dir, half, back, front)
    local b = Footprint.box(x, y, dir, half, back, front)
    local base = ({ N = 0, E = math.pi / 2, S = math.pi, W = -math.pi / 2 })[dir]
    for _, da in ipairs({ -0.2, -0.1, 0, 0.1, 0.2 }) do
        local a = base + da
        for _, c in ipairs({ { -half, -front }, { -half, back }, { half, -front }, { half, back } }) do
            local lx, ly = c[1], c[2] -- 寬沿 x、長沿 y（朝北：車頭在 -y）
            local px = x + lx * math.cos(a) - ly * math.sin(a)
            local py = y + lx * math.sin(a) + ly * math.cos(a)
            local tx, ty = math.floor(px), math.floor(py)
            if tx < b.x1 or tx > b.x2 or ty < b.y1 or ty > b.y2 then return false, b end
        end
    end
    return true, b
end
local inN, bN = bodyInside(10, 20, "N", 1.1, 2.5, 2.5)
local inE, bE = bodyInside(10, 20, "E", 1.1, 2.5, 2.5)
check(inN and inE, "皮卡（2.2×5）朝北／朝東轉 ±0.2 rad，四角都在 box 內")
check(bN.y2 - bN.y1 > bN.x2 - bN.x1 and bE.x2 - bE.x1 > bE.y2 - bE.y1, "朝北長邊沿 y、朝東長邊沿 x")

-- 假格子：預設空曠的戶外地面
IsoFlagType = { solidfloor = "solidfloor" }
for k in pairs(loadedSquares) do loadedSquares[k] = nil end
loadedCars = {}
local function fakeSquare(x, y)
    local s = { x = x, y = y, free = true, floor = true, outside = true, wallE = false, wallS = false }
    function s:getX() return self.x end
    function s:getY() return self.y end
    function s:getZ() return 0 end
    function s:getVehicleContainer() return self.vehicle end
    function s:getMovingObjects() return javaList(self.movers or {}) end
    function s:isFree(count) return self.free and self.floor and not self.tree and not (count and self.movers and #self.movers > 0) end
    function s:HasTree() return self.tree == true end
    function s:has(flag) return flag == "solidfloor" and self.floor end
    function s:isWaterSquare() return self.water == true end -- the floor's FloorMaterial, what IsoAnimal.new asks
    function s:getAnimals() return javaList(self.animals or {}) end
    function s:getWorldObjects() return javaList({}) end
    function s:isOutside() return self.outside end
    function s:isBlockedTo(o)
        return (o.x == self.x + 1 and self.wallE) or (o.y == self.y + 1 and self.wallS)
            or (o.x == self.x - 1 and o.wallE) or (o.y == self.y - 1 and o.wallS)
    end
    function s:canReachTo(o)
        return math.abs(o.x - self.x) <= 1 and math.abs(o.y - self.y) <= 1 and not self:isBlockedTo(o)
    end
    loadedSquares[x .. "," .. y] = s
    return s
end
for x = 0, 30 do for y = 0, 40 do fakeSquare(x, y) end end
local function sq(x, y) return loadedSquares[x .. "," .. y] end
local function getSq(x, y) return sq(x, y) end
local pickup = vehicleScript(2.2, 5.0)
local function clearAt(x, y, dir) return (Footprint.clear(pickup, x, y, 0, dir or "N")) end
check(clearAt(10, 20) == nil, "空地：放得下")
local function blockedBy(setup, undo, want, label)
    setup()
    local got = clearAt(10, 20)
    undo()
    check(got == want, label .. "（得到 " .. tostring(got) .. "）")
end
blockedBy(function() sq(9, 18).tree = true end, function() sq(9, 18).tree = nil end, "TREE", "車身範圍內有樹")
blockedBy(function() sq(10, 22).free = false end, function() sq(10, 22).free = true end, "SOLID", "車身範圍內有家具")
blockedBy(function() sq(11, 17).floor = false end, function() sq(11, 17).floor = true end, "NO_FLOOR", "沒有地面（水）")
blockedBy(function() sq(8, 22).vehicle = {} end, function() sq(8, 22).vehicle = nil end, "VEHICLE", "另一台車壓到範圍")
blockedBy(function() sq(10, 17).movers = { {} } end, function() sq(10, 17).movers = nil end, "PERSON", "範圍內有人或殭屍")
blockedBy(function() sq(10, 16).movers = { {} } end, function() sq(10, 16).movers = nil end, nil, "車頭前一格的人不算")
blockedBy(function() sq(9, 20).wallE = true end, function() sq(9, 20).wallE = false end, "WALL", "範圍內兩格之間有牆或圍欄")
blockedBy(function() sq(11, 20).wallE = true end, function() sq(11, 20).wallE = false end, nil, "範圍外緣的牆不算（不擋車身）")
blockedBy(function() sq(10, 20).outside = false end, function() sq(10, 20).outside = true end, "INDOORS", "中心在室內")
blockedBy(function() loadedSquares["12,21"] = nil end, function() fakeSquare(12, 21) end, nil, "範圍外的格子沒載入不影響")
blockedBy(function() loadedSquares["11,21"] = nil end, function() fakeSquare(11, 21) end, "UNLOADED", "範圍內的格子沒載入")
check(clearAt(10, 20, "E") == nil, "朝東也放得下")
-- 按按鈕：玩家站在膠囊旁邊，車放在另一側 3 格（中心＝落點格的西北角），玩家那一格不能在範圍內
local pb = Footprint.box(23, 30, "E", 1.1, 2.5, 2.5)
check(pb.x1 >= 20, "膠囊在 (20,30)、往東 3 格放車：站在膠囊西邊 (19,30) 的玩家不在範圍內（x1=" .. pb.x1 .. "）")
do -- 動物落點只看一格：水、車、樹、家具、沒地面擋；室內與有人站著可以
    local s = sq(10, 20)
    local function with(field, v, want, label)
        local old = s[field]
        s[field] = v
        local got = Footprint.animalClear(10, 20, 0)
        s[field] = old
        check(got == want, "動物落點：" .. label .. "（得到 " .. tostring(got) .. "）")
    end
    with("water", true, "WATER", "水上不行（IsoAnimal.new 在水上不初始化），和引擎一樣看地板材質，沒有水旗標也擋")
    with("vehicle", {}, "VEHICLE", "車底下不行")
    with("tree", true, "TREE", "樹不行")
    with("free", false, "SOLID", "家具不行")
    with("floor", false, "NO_FLOOR", "沒有地面不行")
    with("outside", false, nil, "室內可以")
    with("movers", { {} }, nil, "有人站著也可以（只看 isFree(false)）")
    local why, box = Footprint.animalClear(10, 20, 0)
    check(why == nil and box.x1 == 10 and box.x2 == 10 and box.y1 == 20 and box.y2 == 20
        and Footprint.animalClear(99, 99, 0) == "UNLOADED", "動物只占一格；沒載入的格子 UNLOADED")
end

print("Footprint：丟擲距離與視線")
local losBlocked = false
LosUtil = { lineClear = function() return losBlocked and "Blocked" or "Clear" end }
check(Footprint.reach(10.5, 10.5, 0, 17, 10, 0, 8, true) == nil, "7 格、看得到：可以丟")
check(Footprint.reach(10.5, 10.5, 0, 19, 10, 0, 8, true) == "TOO_FAR", "8.5 格：太遠")
check(Footprint.reach(10.5, 10.5, 1, 15, 10, 0, 8, true) == "TOO_FAR", "不同樓層：不行")
losBlocked = true
check(Footprint.reach(10.5, 10.5, 0, 15, 10, 0, 8, true) == "NO_SIGHT", "視線被擋：看不到")
check(Footprint.reach(10.5, 10.5, 0, 12, 10, 0, 3, false) == nil, "按按鈕不看視線，只看 3 格內")
losBlocked = false

print("Rules：膠囊種類、收車權限")
do
    local T1, T4, T6 = M.TYPES[1], M.TYPE_BY_ID.Steam, M.TYPE_BY_ID.Magic
    local kp = newPlayer("kinds", false)
    kp.inv:AddItem(instanceItem(T4.empty))
    kp.inv:AddItem(instanceItem(T4.empty))
    kp.inv:AddItem(instanceItem(T1.empty))
    kp.inv:AddItem(instanceItem(M.FIRST_SPHERE.empty))
    SandboxVars = { MinidoracatPackThrow = { TypeSteam = false } }
    local kinds, spheres = Rules.emptyTypes(kp), Rules.emptyTypes(kp, true)
    check(#kinds == 2 and kinds[1].type == T1 and kinds[1].n == 1 and kinds[1].on and kinds[2].type == T4
        and kinds[2].n == 2 and not kinds[2].on and #spheres == 1 and spheres[1].type == M.FIRST_SPHERE,
        "emptyTypes：照 M.TYPES 順序列出帶著的款式、數量與是否啟用；車輛選單只列膠囊、動物選單只列帕魯球")
    check(Rules.typeOn(T1) and not Rules.typeOn(T4) and not Rules.typeOn(nil), "typeOn：沙盒 Type<id> 關掉才算停用")
    local savedV, savedM = Rules.vehicleWhyNot, Rules.mayPack
    Rules.vehicleWhyNot, Rules.mayPack = function() return nil end, function() return true end
    check(Rules.packWhyNot(kp, {}, T4) == "TYPE_OFF" and Rules.packWhyNot(kp, {}, T6) == "NO_CAPSULE"
        and Rules.packWhyNot(kp, {}, nil) == "NO_CAPSULE" and Rules.packWhyNot(kp, {}, T1) == nil
        and Rules.packWhyNot(kp, {}, M.FIRST_SPHERE) == "WRONG_ITEM",
        "packWhyNot：停用的款式 TYPE_OFF、沒帶的或沒指定 NO_CAPSULE、帕魯球收不了車 WRONG_ITEM、帶著且啟用的放行")
    do -- an empty capsule among a loaded capsule's cargo is cargo: not counted, not picked, even ahead of the player's own
        local cp = newPlayer("cargoOnly", false)
        local cargo = cp.inv:AddItem(instanceItem(T6.loaded)).inv
        cargo:AddItem(instanceItem(T1.empty))
        cargo:AddItem(instanceItem("Base.Bag_Schoolbag")).inv:AddItem(instanceItem(T6.empty))
        local mine = cp.inv:AddItem(instanceItem("Base.Bag_Schoolbag")).inv:AddItem(instanceItem(T1.empty))
        local own = Rules.emptyTypes(cp)
        check(Rules.emptyCapsule(cp, T1) == mine and #own == 1 and own[1].type == T1 and own[1].n == 1
            and Rules.emptyCapsule(cp, T6) == nil and Rules.packWhyNot(cp, {}, T6) == "NO_CAPSULE",
            "裝車膠囊貨物裡的空膠囊不算自己的：選單不列、不計數，收車挑的是自己袋子裡那顆")
        mine.container:Remove(mine)
        check(Rules.emptyCapsule(cp, T1) == nil and #Rules.emptyTypes(cp) == 0 and Rules.packWhyNot(cp, {}, T1) == "NO_CAPSULE",
            "身上只剩貨物裡的空膠囊：選單沒有可用的款式（只剩灰色的收車選項），伺服器回 NO_CAPSULE")
        -- not on the player (MP: the bag's chain names someone else, as the server's item sync would see it): not theirs
        local theirs = cp.inv:AddItem(instanceItem("Base.Bag_Schoolbag"))
        local inTheirs = theirs.inv:AddItem(instanceItem(T1.empty))
        theirs.inv.owner = newPlayer("previousOwner", false)
        local mpPick, mpKinds = Rules.emptyCapsule(cp, T1), #Rules.emptyTypes(cp) -- the harness runs as a server
        local savedServer = isServer
        isServer = function() return false end
        local spPick = Rules.emptyCapsule(cp, T1)
        isServer = savedServer
        check(mpPick == nil and mpKinds == 0 and spPick == inTheirs,
            "多人時袋子指著別人（掛載過又轉手）：那裡面的空膠囊伺服器同步不到，不挑也不計數；單人照算")
    end
    Rules.vehicleWhyNot, Rules.mayPack = savedV, savedM
    SandboxVars = nil
    check(Rules.typeOn(T4), "沒有沙盒值＝啟用（預設七種全開）")
end
local car = { keyId = 4242, ignition = false }
function car:getKeyId() return self.keyId end
function car:isKeysInIgnition() return self.ignition end
function car:getCurrentKey() return nil end
function car:getId() return 4242 end
function car:getScript() return { neverSpawnKey = function() return self.never == true end } end
local keyHolder, stranger, admin3 = newPlayer("keyholder", false), newPlayer("stranger", false), newPlayer("boss", true)
keyHolder.inv.haveThisKeyId = function(_, id) return id == 4242 and {} or nil end
stranger.inv.haveThisKeyId = function() return nil end
admin3.inv.haveThisKeyId = function() return nil end
SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
check(Rules.mayPack(keyHolder, car) and not Rules.mayPack(stranger, car), "模式 1：有鑰匙才行（背包）")
check(Rules.mayPack(admin3, car) and select(2, Rules.mayPack(admin3, car)) == "ADMIN", "模式 1：管理員沒鑰匙也能收")
SandboxVars.MinidoracatPackThrow.PackPermission = 3
check(not Rules.mayPack(stranger, car) and not Rules.mayPack(keyHolder, car), "模式 3：有鑰匙的一般玩家也不行")
do -- VehicleManager 假實作：照玩家回答，記下問的是哪個權限（收車＝拖曳 TOW）
    local vmAsked
    local function vmStub(answers)
        return { canUse = function(p, _, action)
            vmAsked = action
            local a = answers[p] or { false, "NOT_AUTHORIZED" }
            return a[1], a[2]
        end }
    end
    MinidoracatVehicleManagerAPI = vmStub({})
    check(not Rules.mayPack(admin3, car) and vmAsked == "TOW", "VehicleManager 綁定的車：問拖曳權限；管理員沒開越權也不行")
    MinidoracatVehicleManagerAPI = nil
    SandboxVars.MinidoracatPackThrow.PackPermission = 1
    car.ignition = true
    check(Rules.mayPack(stranger, car), "模式 1：鑰匙插在點火孔，誰都能收")
    car.ignition = false
    SandboxVars.MinidoracatPackThrow.PackPermission = 2
    check(Rules.mayPack(stranger, car), "模式 2：任何人")
    SandboxVars.MinidoracatPackThrow.PackPermission = 3
    check(Rules.mayPack(admin3, car) and not Rules.mayPack(keyHolder, car), "模式 3：只有管理員")
    MinidoracatVehicleManagerAPI = vmStub({ [stranger] = { true, "OWNER" }, [keyHolder] = { true, "MEMBER" },
        [admin3] = { false, "RENT_LOCKED" } })
    local ownOk, ownMode = Rules.mayPack(stranger, car)
    local shOk, shMode = Rules.mayPack(keyHolder, car)
    local lkOk, lkMode, lkWhy = Rules.mayPack(admin3, car)
    check(ownOk and ownMode == "VM" and shOk and shMode == "SHARED",
        "VehicleManager 綁定的車：車主與被分享拖曳的人都能收（模式 3 的沙盒不看）")
    check(not lkOk and lkMode == "VM" and lkWhy == "RENT_LOCKED", "VehicleManager 擋下時帶回它的原因（租用到期鎖定）")
    MinidoracatVehicleManagerAPI = vmStub({ [admin3] = { true, "ADMIN" } })
    local ovOk, ovMode = Rules.mayPack(admin3, car)
    check(ovOk and ovMode == "ADMIN" and not Rules.mayPack(keyHolder, car),
        "VehicleManager 越權中的管理員算「管理員」；別人綁定的車，有鑰匙也不行")
    MinidoracatVehicleManagerAPI = { canUse = function() return true, "UNCLAIMED" end }
    SandboxVars.MinidoracatPackThrow.PackPermission = 1
    local unOk, unMode = Rules.mayPack(admin3, car)
    check(Rules.mayPack(keyHolder, car) and not Rules.mayPack(stranger, car) and unOk and unMode == "ADMIN",
        "VehicleManager 沒綁定的車照沙盒：模式 1 要鑰匙，管理員照常")
    MinidoracatVehicleManagerAPI = nil
    SandboxVars = nil
end
do -- Another Vehicle Claim System 替身：checkPermission 照 AVCS 的回傳（true＝沒認領；table＝認領了，permissions 是答案）
    local answer = {}
    local function avcs()
        return { checkPermission = function(p)
            local a = answer[p]
            if a == "err" then error("AVCS.dbByPlayerID[owner] is nil") end
            if a == nil then return true end
            return { permissions = a, reason = a and "owner" or "denied" }
        end }
    end
    AVCS = avcs()
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
    check(Rules.mayPack(keyHolder, car) and not Rules.mayPack(stranger, car), "AVCS 沒認領的車照沙盒：模式 1 要鑰匙")
    answer[keyHolder], answer[admin3] = false, false
    local thOk, thMode = Rules.mayPack(keyHolder, car)
    check(not thOk and thMode == "AVCS", "AVCS 認領給別人的車：有鑰匙也不行，原因是 AVCS")
    car.ignition = true
    SandboxVars.MinidoracatPackThrow.PackPermission = 2
    check(not Rules.mayPack(keyHolder, car) and not Rules.mayPack(admin3, car),
        "AVCS 認領給別人的車：鑰匙插在點火孔、模式 2（任何人）也不行；AVCS 不認的管理員（版主）也不行")
    car.ignition = false
    answer[keyHolder], answer[stranger], answer[admin3] = true, true, true
    SandboxVars.MinidoracatPackThrow.PackPermission = 1
    local owOk, owMode = Rules.mayPack(keyHolder, car)
    check(owOk and owMode == "KEY" and not Rules.mayPack(stranger, car), "AVCS 車主那邊的人：還要照沙盒（模式 1 要鑰匙）")
    SandboxVars.MinidoracatPackThrow.PackPermission = 3
    local adOk, adMode = Rules.mayPack(admin3, car)
    check(not Rules.mayPack(keyHolder, car) and adOk and adMode == "ADMIN", "AVCS 車主那邊的人：模式 3 只有管理員")
    answer[stranger] = "err"
    SandboxVars.MinidoracatPackThrow.PackPermission = 2
    local erOk, erMode, erWhy = Rules.mayPack(stranger, car)
    check(not erOk and erMode == "AVCS" and erWhy == "ERROR", "AVCS 的判斷出錯：擋下，不放行（原因標成 ERROR）")
    AVCS = {}
    check(Rules.mayPack(stranger, car), "裝了別的 AVCS 表、沒有 checkPermission：照舊")
    AVCS = avcs()
    answer[stranger], answer[keyHolder] = false, true
    MinidoracatVehicleManagerAPI = { canUse = function(p) if p == keyHolder then return false, "NOT_AUTHORIZED" end
        return true, "OWNER" end }
    local vaOk, vaMode = Rules.mayPack(stranger, car)
    local vbOk, vbMode = Rules.mayPack(keyHolder, car)
    check(not vaOk and vaMode == "AVCS" and not vbOk and vbMode == "VM",
        "同時裝 Vehicle Manager：VM 的車主被 AVCS 擋、AVCS 的車主被 VM 擋，兩邊都要過")
    AVCS, MinidoracatVehicleManagerAPI, SandboxVars = nil, nil, nil
end
do -- 原版不生鑰匙的車型（腳本 neverSpawnKey：小型拖車、燒燬車殼；issue #3）：模式 1 不看鑰匙，其他關卡照舊
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
    car.never = true
    local klOk, klMode = Rules.mayPack(stranger, car)
    local khOk, khMode = Rules.mayPack(keyHolder, car)
    local kaOk, kaMode = Rules.mayPack(admin3, car)
    SandboxVars = nil
    local kdOk, kdMode = Rules.mayPack(stranger, car)
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 2 } }
    local k2Ok, k2Mode = Rules.mayPack(stranger, car)
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
    AVCS = { checkPermission = function() return { permissions = true } end }
    local koOk, koMode = Rules.mayPack(stranger, car)
    AVCS = nil
    check(kdOk and kdMode == "KEYLESS" and k2Ok and k2Mode == "ANY" and koOk and koMode == "KEYLESS",
        "不生鑰匙的車型：沒設沙盒（預設模式 1）也是 KEYLESS；模式 2 照舊 ANY；AVCS 放行（車主那邊）之後照樣不看鑰匙")
    check(klOk and klMode == "KEYLESS" and khOk and khMode == "KEYLESS" and kaOk and kaMode == "ADMIN",
        "模式 1、不生鑰匙的車型：沒鑰匙的一般玩家也能收（KEYLESS）；管理員照舊算管理員")
    SandboxVars.MinidoracatPackThrow.PackPermission = 3
    local k3Ok, k3Mode = Rules.mayPack(stranger, car)
    check(not k3Ok and k3Mode == "ADMIN", "模式 3、不生鑰匙的車型：一般玩家照舊不行")
    SandboxVars.MinidoracatPackThrow.PackPermission = 1
    MinidoracatVehicleManagerAPI = { canUse = function() return false, "NOT_AUTHORIZED" end }
    local kvOk, kvMode = Rules.mayPack(stranger, car)
    MinidoracatVehicleManagerAPI = { canUse = function() return true, "UNCLAIMED" end }
    local kuOk, kuMode = Rules.mayPack(stranger, car)
    MinidoracatVehicleManagerAPI = nil
    AVCS = { checkPermission = function() return { permissions = false } end }
    local kcOk, kcMode = Rules.mayPack(stranger, car)
    AVCS = nil
    check(not kvOk and kvMode == "VM" and kuOk and kuMode == "KEYLESS" and not kcOk and kcMode == "AVCS",
        "不生鑰匙的車型：Vehicle Manager 綁定給別人、AVCS 認領給別人的照舊擋；VM 沒綁定的照沙盒放行")
    car.never = false
    local kkOk, kkMode = Rules.mayPack(stranger, car)
    check(not kkOk and kkMode == "KEY", "會生鑰匙的車型（牲畜拖車、馬拖車、一般車）：模式 1 照舊要鑰匙")
    SandboxVars = nil
end
do -- 管理面板三顆 chip 的說明照沙盒說明的行號取（AdminPanel buildSettings：第 v+1 行），第 1 行畫在選項下方
    local bad = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local h = assert(io.open(MEDIA .. "/shared/Translate/" .. lang .. "/Sandbox.json", "rb"))
        local sb = M.Json.decode(h:read("*a"))
        h:close()
        local lines = {}
        for para in string.gmatch(sb.Sandbox_MinidoracatPackThrow_PackPermission_tooltip .. "\n", "([^\n]*)\n") do
            lines[#lines + 1] = para
        end
        if (lines[1] or "") == "" then bad[#bad + 1] = lang .. ":0" end
        for v = 1, 3 do
            local name = sb["Sandbox_MinidoracatPackThrow_PackPermission_option" .. v]
            if string.sub(lines[v + 1] or "", 1, #name) ~= name then bad[#bad + 1] = lang .. ":" .. v end
        end
    end
    check(#bad == 0, "16 種語言：「誰能收車」說明第 1 行不是空的、第 2–4 行各以三個選項的名稱開頭（" .. table.concat(bad, ",", 1, math.min(#bad, 12)) .. "）")
end

print("Play：身分只認 OnClientCommand 的連線（intent）")
local alice, bob = newPlayer("alice", false), newPlayer("bob", false)
clientCommand(M.MODULE, "intent", alice, { kind = "pack", id = 77, type = "Steam" })
clientCommand(M.MODULE, "intent", alice, { kind = "nuke", id = 77 })
clientCommand(M.MODULE, "intent", alice, { kind = "pack", id = 78, type = "Rocket" })
check(Play.takeIntent(bob, "pack", 77) == nil, "別人的 intent 不能拿來用（bob 冒充 alice 的車）")
local it = Play.takeIntent(alice, "pack", 77)
check(it ~= nil and it.type == M.TYPE_BY_ID.Steam, "同一連線的 intent 可用，帶著要用的款式：" .. tostring(it and it.type and it.type.id))
do
    local it78 = Play.takeIntent(alice, "pack", 78)
    check(it78 ~= nil and it78.type == nil, "不認得的款式不帶（Play.pack 回 NO_CAPSULE）")
end
check(Play.takeIntent(alice, "pack", 77) == nil, "intent 用一次就沒了")
check(Play.takeIntent(alice, "nuke", 77) == nil, "不認得的種類不收")
clientCommand(M.MODULE, "intent", alice, { kind = "throw", id = 9 })
nowMs = nowMs + 61000
check(not Play.hasIntent(alice, "throw", 9), "60 秒後過期")
logLines = {}
local printed, savedPrint = {}, print
print = function(s) printed[#printed + 1] = tostring(s) end
local refused = Play.pack(alice, { getId = function() return 77 end }, "local")
local thrown = Play.throw({ character = alice, item = instanceItem(M.TYPES[1].loaded), x = 1, y = 1, z = 0 })
print = savedPrint
check(refused == false and printed[1] and printed[1]:find("pack refused by=alice why=NO_INTENT", 1, true) ~= nil,
    "沒有 intent 的收車被拒並記一行：" .. tostring(printed[1]))
check(thrown == false and printed[2] and printed[2]:find("why=NO_CAPSULE", 1, true) ~= nil,
    "膠囊不在背包裡的丟擲被拒 NO_CAPSULE：" .. tostring(printed[2]))
do -- 動作瞬間完成（管理員作弊）時沒有放手事件：complete 仍要先畫飛行，FLIGHT_MS 後落地
    (function()
        local Fx, Fp, Th = M.Fx, M.Footprint, M.Throw
        local kinds, at = {}, nil
        local saved = { Fx.broadcast, Fp.reach, Th.schedule }
        Fx.broadcast = function(kind) kinds[#kinds + 1] = kind end
        Fp.reach = function() return nil end
        Th.schedule = function(_, t) at = t end
        local cap = alice.inv:AddItem(instanceItem(M.TYPES[1].loaded))
        clientCommand(M.MODULE, "intent", alice, { kind = "throw", id = cap.id })
        local ok = Play.throw({ character = alice, item = cap, x = 1, y = 1, z = 0 })
        alice.inv:Remove(cap)
        Fx.broadcast, Fp.reach, Th.schedule = saved[1], saved[2], saved[3]
        check(ok == true and kinds[1] == "flight" and at == nowMs + Th.FLIGHT_MS,
            "沒有放手事件時 complete 先送飛行特效、FLIGHT_MS 後落地（" .. tostring(kinds[1]) .. "）")
    end)()
end
do -- 收動物：intent 種類 packAnimal（id＝動物的 onlineID），沒有 intent 的動作被拒並記一行
    (function()
        local carol = newPlayer("carol", false)
        local cow = { getOnlineID = function() return 31 end }
        local lines, saved = {}, print
        print = function(s) lines[#lines + 1] = tostring(s) end
        local noIntent = Play.packAnimal(carol, cow, "Cartoon")
        print = saved
        clientCommand(M.MODULE, "intent", carol, { kind = "packAnimal", id = 31, type = "Steam" })
        local it = Play.takeIntent(carol, "packAnimal", 31)
        check(noIntent == false and lines[1] ~= nil and lines[1]:find("packAnimal refused by=carol why=NO_INTENT", 1, true) ~= nil,
            "沒有 intent 的收動物被拒並記一行：" .. tostring(lines[1]))
        check(it ~= nil and it.type == M.TYPE_BY_ID.Steam and Play.takeIntent(carol, "pack", 31) == nil,
            "packAnimal intent 帶動物的 onlineID 與款式，不能拿去收車")
    end)()
end
-- ===== Phase 4：索引分頁、查詢權限、管理指令、戰利品權重 =====
-- 新的假全域：原生沙盒選項、server->client 指令
local sandbox = {}
function getSandboxOptions()
    return { getOptionByName = function(_, name)
        local k = name:match("^MinidoracatPackThrow%.(.+)$")
        if k == nil or sandbox[k] == nil then return nil end
        return { getValue = function() return sandbox[k] end }
    end }
end
local sent = {}
function sendServerCommand(...) sent[#sent + 1] = { ... } end

-- 把舊情境的紀錄清掉，Phase 4 從空的桶開始（Store 對桶檔的快取一起清）
for path in pairs(files) do files[path] = nil end
Store._resetForTests()
require "MinidoracatPackThrow/Index"
require "MinidoracatPackThrow/Query"
require "MinidoracatPackThrow/AdminCommands"
require "MinidoracatPackThrow/Loot"
local Index, Query, AdminCommands, Loot = M.Index, M.Query, M.AdminCommands, M.Loot

do
    (function()
        print("Store / Index：42.22.2 舊根 → 42.23 逐檔回讀，索引不是刪除憑據")
        local old, new, unreadable, interrupt = files, {}, nil, nil
        -- 升級前：只有 42.22 寫在舊根的檔，私有根什麼都沒有
        function fileExists() return false end
        local function boot()
            Store._resetForTests()
            Index._resetForTests()
        end
        local function packed(note)
            return { state = "PACKED", settled = true, note = note, history = { { t = 123, ev = "PACKED" } } }
        end
        local a, b, idx = Store.path(5, "a"), Store.path(5, "b"), Index.file()
        old[Store.path(6, "a")] = "garbage"
        check(select(2, Store.write(6, packed("bad"))) == "CORRUPT" and old[Store.path(6, "a")] == "garbage",
            "孤立的不明內容不當空桶")
        Store.write(5, packed("legacy"))
        Store.write(261, packed("other"))
        Index.flush(nowMs)
        local originalA, originalB, originalIndex = old[a], old[b], old[idx]
        local prefix = fakeModStorage.PREFIX
        function fileExists(path) return path:sub(1, #prefix) == prefix and rawget(new, path:sub(#prefix + 1)) ~= nil end
        local view = setmetatable(new, { __index = old })
        local disk = {
            reader = function(_, path)
                if path == unreadable then return nil end
                local r = getFileReader(path, false)
                if r and path == interrupt then
                    local read, first = r.readLine, true
                    r.readLine = function()
                        if first then first = false; return read() end
                        return -- Java exception, not EOF
                    end
                end
                return r
            end,
            writer = function(_, path) return getFileWriter(path, true, false) end,
            exists = function(_, path) return view[path] ~= nil end,
        }
        function getModStorage() return disk end
        files = view
        boot()
        check(Store.read(5).note == "legacy" and Index.page({}, 1).total == 2 and next(new) == nil,
            "升級純讀兩筆舊紀錄，不建新檔")
        Store.write(5, packed("new"))
        check(rawget(new, a) and not rawget(new, b) and Store.gen(5) == 3 and old[a] == originalA,
            "新 A3 與舊 B2 並存，舊 A1 原樣")
        boot()
        check(Index.page({}, 1).total == 2 and Store.read(5).note == "new" and Store.read(261).note == "other",
            "重開從新 A3 重建落後的舊索引，同桶另一顆與歷史都還在")
        Store.write(261, packed("next"))
        Index.flush(nowMs)
        local savedA, savedB = new[a], new[b]
        local stale = Json.decode(new[idx])
        stale.rows[5].state, stale.rows[5].lt = "VOID", 123
        new[idx] = Json.encode(stale)
        boot()
        Store.mark(5)
        Index.prune(40 * 86400000, 30, 1)
        check(Store.marked(5) and Index.page({ q = "5" }, 1).rows[1].state == "PACKED"
            and Store.gen(5) == 4 and (Store.read(5) or {}).note == "new", "同代錯索引不刪收起中的車、標記不丟，面板修正")
        Store.unmark(5)
        dropWrites = true
        Index.flush(nowMs)
        dropWrites = false
        Index.flush(nowMs + Index.FLUSH_MS)
        check(Json.decode(new[idx]).rows[5].state == "PACKED", "索引靜默丟寫保留 dirty，下一個間隔補寫")
        local function blocked(label)
            boot()
            local aa, bb = rawget(new, a), rawget(new, b)
            local _, why = Store.write(517, packed("refuse"))
            check(why == "CORRUPT" and not Store.records(5) and aa == rawget(new, a) and bb == rawget(new, b), label)
        end
        unreadable = b
        blocked("存在但開不了，即使另一份可讀也不覆寫")
        unreadable = nil
        interrupt = b
        blocked("最新完整 B4 讀到一半回零值，不可誤認為截尾、從 A3 覆寫")
        interrupt = nil
        new[b] = ""
        blocked("已提交的 B4 變零長（索引記 4）")
        new[b] = savedB .. "\n\n"
        blocked("完整尾碼後多空行不退回上一代")
        new[b] = savedB:gsub("END 4 2", "END 4 ?")
        blocked("尾碼毀損不是當機截尾")
        new[b] = savedB .. "\n517 {}"
        blocked("完整尾碼後又多一筆不退回上一代")
        new[b] = savedB:gsub("\n261 [^\n]+", '\n261 {"state":"PACKED","history":1}')
        blocked("歷史不是表，隔離問題桶")
        new[b] = savedB:gsub("\n261 [^\n]+", '\n261 {"state":"PACKED","history":{"#1":1}}')
        blocked("歷史事件不是表，隔離問題桶")
        local other = packed("expired")
        other.state = "VOID"
        Store.write(25, other)
        Index.prune(40 * 86400000, 30, 256)
        check(Store.gen(25) == 2 and not Store.read(25), "壞歷史不影響另一桶清理")
        local absent = Store.path(27, "a")
        new[absent] = "MVC1 3\nEND 3 0"
        boot()
        check(select(2, Store.write(27, packed("bad"))) == "CORRUPT", "孤立高代數、前一份不見時拒寫")
        new[absent] = nil
        new[b] = savedB:gsub("MVC1 4", "MVC1 3"):gsub("END 4", "END 3")
        blocked("同代不同內容不可選邊")
        new[b] = savedB:gsub("MVC1 4", "MVC1 8"):gsub("END 4", "END 8")
        blocked("非相鄰代數拒寫")
        new[a], new[b], new[idx] = originalA, nil, originalIndex
        boot()
        check(Store.headGen(5) == nil and Index.page({}, 1).total == 0, "索引代數吻合也要攔私有 A1 落後舊 B2")
        blocked("可見的私有 A1 落後於舊 B2，不用 B2 蓋掉 A")
        new[a] = ""
        boot()
        check(Store.headGen(5) == nil and Index.page({}, 1).total == 2 and Store.gen(5) == 2 and rawget(new, a) == "",
            "私有零長 a＋舊 B2（索引 2）：退回 B2、不動檔")
        new[a], new[b] = "MVC1 4294967297\nEND 4294967297 0", "MVC1 4294967296\nEND 4294967296 0"
        boot()
        check(Store.gen(5) == 4294967297, "大代數照樣區分奇偶")
        new[a], new[b] = savedA, savedB
        boot()
        check(Store.gen(5) == 4, "快取前完整")
        interrupt = b
        local _, readWhy = Store.read(5)
        interrupt = nil
        check(readWhy == "CORRUPT" and not Store.gen(5), "已快取的現行桶之後讀取中斷，停止後續寫入")
        local invalid = Json.decode(originalIndex)
        invalid.rows[5].who, invalid.rows[261].st = {}, "bad"
        new[idx] = Json.encode(invalid)
        new[a], new[b] = nil, nil
        boot()
        check(Index.page({ q = "other" }, 1).total == 0 and Index.page({}, 1).total == 2, "索引搜尋與時間欄位壞掉，可從紀錄重建")
        new[a], new[b] = savedA, savedB:gsub("261 {", "261 {broken")
        blocked("尾碼完整但其中一筆 JSON 壞掉，不回退或覆寫")
        new[a], new[b] = savedA, savedB:gsub("\n261 ", "\n5 ")
        blocked("重複編號不覆寫")
        new[b], new[idx] = savedB, ""
        boot()
        check(Index.page({}, 1).total == 2 and Store.read(261).note == "next", "新索引零長從雙新桶重建，不吃被遮蔽的舊索引")
        unreadable = a
        check(select(2, Store.write(5, packed("unclear"))) == "WRITE_FAILED"
            and select(2, Store.write(5, packed("retry"))) == "CORRUPT", "寫後讀失敗：不連續覆寫結果不明的副本")
        unreadable = nil
        new[a], new[b], new[idx] = savedA, savedB, nil
        boot()
        Store.drop({ 5, 261 })
        for pass = 1, 2 do
            boot()
            check(Store.gen(5) == 5 and select(2, Store.read(261)) == "NO_SNAPSHOT" and Index.page({}, 1).total == 0,
                "合法空桶不復活舊資料，重開 " .. pass)
        end
        check(old[a] == originalA and old[b] == originalB and old[idx] == originalIndex, "舊根未改動")
        files = {}
        fakeModStorage.install()
        boot()
    end)();
    (function()
        print("Store / Index：沒寫完的那份只在索引沒記過更新的代數時才退回（零長、失尾、孤立首寫、封桶與面板）")
        local P, L, failWrites, unreadable = {}, {}, false, nil -- private root, legacy (Lua/) root
        local failNext = {} -- path -> true: the next open of that file fails once (exists stays true)
        local function see(p) if P[p] ~= nil then return P[p] end return L[p] end
        local disk = {
            reader = function(_, p)
                local t = see(p)
                if failNext[p] then failNext[p] = nil; return nil end
                if not t or p == unreadable then return nil end
                local lines, i = {}, 0
                if t ~= "" then for l in (t .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end end
                return { readLine = function() i = i + 1; return lines[i] end, close = function() end }
            end,
            writer = function(_, p)
                P[p] = ""
                local buf = ""
                return { write = function(_, s) buf = buf .. s end, close = function() if not failWrites then P[p] = buf end end }
            end,
            exists = function(_, p) return see(p) ~= nil end,
        }
        function getModStorage() return disk end
        local pp, lp = fakeModStorage.PREFIX, "C:/test/Lua/"
        function fileExists(path)
            if path:sub(1, #pp) == pp then return P[path:sub(#pp + 1)] ~= nil end
            if path:sub(1, #lp) == lp then return L[path:sub(#lp + 1)] ~= nil end
            return false
        end
        local function boot() Store._resetForTests(); Index._resetForTests() end
        local function wipe() P, L = {}, {}; boot() end
        local DAY, T = 86400000, 0
        local function flush() T = T + 10000; Index.flush(T) end
        local function rec(state, settled, note) return { state = state, settled = settled, note = note, history = { { t = 123, ev = state } } } end
        local function noEND(s) return (s:gsub("\nEND [^\n]*$", "")) end
        local function why(...) return (select(2, ...)) end
        local a, b = Store.path(5, "a"), Store.path(5, "b")

        -- the committed successor loses its footer; the index kept the proof
        wipe()
        local idx = Index.file()
        Store.write(5, rec("UNPACKED", true)); Store.write(261, rec("VOID"))
        local sus = rec("UNPACKED", nil); sus.history[2] = { t = 124, ev = "SUSPECT" }
        Store.write(5, sus); flush()
        local fullA, fullB, fullIdx = P[a], P[b], P[idx]
        P[a] = noEND(fullA)
        local cutA = P[a]
        boot(); Index.prune(40 * DAY, 30, 256)
        check(why(Store.read(5)) == "CORRUPT" and P[a] == cutA and P[b] == fullB, "已提交 A3 失尾＋索引記 3：封桶，清理不刪、兩側位元組不變")
        check(Index.page({}, 1).total == 0, "封桶的列不出現在面板")
        flush(); boot()
        check(why(Store.write(517, rec("PACKED", true))) == "CORRUPT" and P[a] == cutA and Json.decode(P[idx]).gens[5] == -3,
            "flush＋重開後仍封（索引留 -3），寫入不覆寫")
        P[a] = fullA; boot()
        check(Store.read(5) and #Store.read(5).history == 2 and Index.page({}, 1).total == 2 and Store.gen(5) == 3,
            "補回完整 A3：重開自動解封、列回來")
        P[a] = cutA; boot(); Store.read(5); flush(); P[idx] = nil; boot()
        check(Store.read(5) and #Store.read(5).history == 1 and Store.gen(5) == 2, "刪 index.json＝接受較舊那份：退回 B2")
        P[a], P[b], P[idx] = cutA, fullB, fullIdx; boot()
        check(why(Store.write(517, rec("PACKED", true))) == "CORRUPT" and P[a] == cutA, "開服第一個動作就是寫入：照樣先看索引、不覆寫")

        -- a write that really was interrupted: the index never recorded it
        wipe(); Store.write(5, rec("PACKED", true, "v1")); Store.write(5, rec("PACKED", true, "v2")); flush()
        P[a] = 'MVC1 3\n5 {"state":"PACK'; boot()
        check(Store.read(5).note == "v2" and Store.gen(5) == 2 and Store.write(5, rec("PACKED", true, "v3")) and Store.gen(5) == 3,
            "真的寫到一半（索引停在 2）：退回 B2，下一寫蓋掉")

        -- disk full: opening truncated the side, nothing landed
        local a6 = Store.path(6, "a")
        wipe(); Store.write(6, rec("PACKED", true, "v1")); Store.write(6, rec("PACKED", true, "v2")); flush()
        failWrites = true
        local w = why(Store.write(6, rec("PACKED", true, "v3")))
        failWrites = false
        check(w == "WRITE_FAILED" and P[a6] == "" and Store.write(6, rec("PACKED", true, "v3")) and Store.gen(6) == 3,
            "磁碟滿：當輪 WRITE_FAILED、留下零長，同場重試成功")
        P[a6] = ""; boot()
        check(Store.read(6) and Store.read(6).note == "v2" and Store.gen(6) == 2 and Index.page({}, 1).total == 1, "零長＋完整 B2（索引 2）：重開退回 B2")
        check(Store.write(6, rec("PACKED", true, "v4")) and Store.gen(6) == 3 and P[a6]:find("^MVC1 3\n"), "下一寫落在零長那側")
        flush(); P[a6] = ""; boot()
        check(why(Store.read(6)) == "CORRUPT" and P[a6] == "" and Index.page({}, 1).total == 0, "已提交的 A3 變零長＋索引記 3：封桶")

        -- orphans
        wipe(); failWrites = true; Store.write(8, rec("PACKED", true)); failWrites = false; boot()
        check(P[Store.path(8, "a")] == "" and Store.write(8, rec("PACKED", true)) and Store.gen(8) == 1, "新桶第一次寫入丟失（零長 a）：重開當空桶")
        wipe(); P[Store.path(7, "a")] = 'MVC1 1\n7 {"state":"PACKED"'; boot()
        check(Store.write(7, rec("PACKED", true)) and Store.gen(7) == 1, "孤立截尾 gen 1：當空桶")
        wipe(); P[Store.path(7, "b")] = ""; boot()
        check(why(Store.write(7, rec("PACKED", true))) == "CORRUPT" and P[Store.path(7, "b")] == "", "只有零長 b：不是首寫，拒寫")
        wipe(); P[Store.path(7, "a")] = ""; P[Store.path(7, "b")] = ""; boot()
        check(why(Store.write(7, rec("PACKED", true))) == "CORRUPT", "兩側都零長：拒寫")
        wipe(); Store.write(7, rec("PACKED", true)); flush(); P[Store.path(7, "a")] = ""; boot()
        check(why(Store.read(7)) == "CORRUPT", "孤立零長 a 但索引記過 gen 1：不當空桶")

        -- two roots
        wipe(); Store.write(7, rec("PACKED", true, "v1")); Store.write(7, rec("PACKED", true, "v2")); flush()
        L, P = P, {}
        local LA, LB = L[Store.path(7, "a")], L[Store.path(7, "b")]
        boot(); failWrites = true; Store.write(7, rec("PACKED", true, "v3")); failWrites = false; boot()
        check(P[Store.path(7, "a")] == "" and Store.read(7).note == "v2" and Store.gen(7) == 2, "升級後第一次私有寫入丟失（私有零長 a＋舊根 B2）：退回 B2")
        check(Store.write(7, rec("PACKED", true, "v3")) and Store.gen(7) == 3 and L[Store.path(7, "a")] == LA and L[Store.path(7, "b")] == LB,
            "下一寫成私有 A3，舊根位元組不變")
        P = { [Store.path(7, "a")] = 'MVC1 3\n7 {"state":"PACK' }; boot()
        check(Store.read(7).note == "v2" and Store.gen(7) == 2, "私有 A3 無 END＋舊根 B2：退回 B2")
        P = {}; L[Store.path(7, "b")] = nil; L[Index.file()] = nil; P[Store.path(7, "a")] = ""; boot()
        check(why(Store.write(7, rec("PACKED", true))) == "CORRUPT" and P[Store.path(7, "a")] == "", "私有零長 a 遮住舊根 A1、沒有 b、沒有索引：不當空桶")

        -- blocked buckets and the admin panel
        wipe(); Store.write(9, rec("PACKED", true)); flush(); boot(); Index.page({}, 1)
        unreadable = Store.path(9, "a")
        check(why(Store.read(9)) == "CORRUPT" and Index.page({}, 1).total == 0, "索引載入後才封桶：面板列同步消失")
        flush(); unreadable = nil; boot()
        check(Json.decode(P[Index.file()]).gens[9] == -1 and Index.page({}, 1).total == 1 and Store.read(9), "暫時性讀取失敗：重開後列自動回來")
        flush()
        local back9 = Json.decode(P[Index.file()])
        check(back9.gens[9] == 1 and back9.rows[9] and back9.rows[9].id == 9 and back9.rows[9].state == "PACKED",
            "恢復後索引寫回 gens 1 與舊列")
        P[Store.path(9, "a")] = "MVC1 1\n9 {broken\nEND 1 1"; boot()
        check(why(Store.read(9)) == "CORRUPT" and Index.page({}, 1).total == 0, "先封桶（頭代數相符）後首次載入索引：不列舊列")
        wipe(); Store.write(9, rec("VOID")); Store.write(265, rec("PACKED", true)); flush(); boot(); Index.page({}, 1)
        check(Store.gen(9) == 2, "清理前桶 9 已讀成 B2")
        unreadable = Store.path(9, "a"); Index.prune(40 * DAY, 30, 256); unreadable = nil
        flush()
        check(P[Store.path(9, "a")]:find("^MVC1 3\n") and Index.page({}, 1).total == 0 and why(Store.read(265)) == "CORRUPT"
            and Json.decode(P[Index.file()]).gens[9] == -2, "清理改寫 A3 後讀不回：封桶、面板不留列、索引留 -2")

        -- the first index load happens inside a Store call and re-reads the same bucket
        local realHead = Store.headGen
        local function failAfterHead(bucket, path)
            Store.headGen = function(x)
                local r = realHead(x)
                if x == bucket and path then failNext[path], path = true, nil end
                return r
            end
        end
        wipe(); Store.write(5, rec("PACKED", true)); Store.write(261, rec("PACKED", true)); flush()
        P[a] = ""; boot(); failAfterHead(5, b)
        local w517 = why(Store.write(517, rec("PACKED", true)))
        Store.headGen = realHead
        check(w517 == "CORRUPT" and P[a] == "" and Index.page({}, 1).total == 0, "首寫時索引載入重讀同桶失敗：外層不解封、不寫 A3")
        flush()
        check(Json.decode(P[Index.file()]).gens[5] == -2, "同場封桶後索引留 -2")
        boot()
        check(Store.read(5) and Store.gen(5) == 2 and Index.page({}, 1).total == 2, "讀取恢復後重開：退回 B2、列回來")
        wipe(); Store.write(5, rec("PACKED", true)); Store.write(261, rec("PACKED", true)); flush(); boot(); failAfterHead(5, a)
        local ok517 = Store.write(517, rec("PACKED", true))
        Store.headGen = realHead
        check(ok517 and Index.page({}, 1).total == 0, "寫入通知載入索引時同桶被封：不補回列")
        flush()
        check(Json.decode(P[Index.file()]).gens[5] == -3, "寫入通知期間封桶：索引留這次確認寫入的 -3")
        boot()
        check(Store.read(517) and Store.gen(5) == 3 and Index.page({}, 1).total == 3, "重開後 A3 讀得到、三列回來")

        -- a generation in index.json that cannot be a real one is no evidence
        wipe(); Store.write(5, rec("PACKED", true, "v1")); Store.write(5, rec("PACKED", true, "v2")); flush()
        local fake = Json.decode(P[Index.file()]); fake.gens[5] = 2.5; P[Index.file()] = Json.encode(fake)
        P[b] = noEND(P[b]); boot()
        check(Store.read(5) and Store.read(5).note == "v1" and Store.gen(5) == 1, "索引代數 2.5 不算證據：照退回 A1")
        wipe(); Store.write(5, rec("PACKED", true)); flush()
        fake = Json.decode(P[Index.file()]); fake.gens[5] = 2.5; P[Index.file()] = Json.encode(fake)
        P[a], P[b] = nil, nil; boot()
        check(Index.page({}, 1).total == 0, "索引代數 2.5、桶檔都不在：照樣重讀，不留舊列")
        flush()
        check(Json.decode(P[Index.file()]).rows[5] == nil, "flush 後也不寫回舊列")
        wipe(); Store.write(5, rec("PACKED", true)); Store.write(5, rec("PACKED", true)); P[b] = ""; boot()
        check(Store.headGen(5) == nil, "零長側的 headGen 回 nil（索引會整桶重讀）")

        files = {}
        fakeModStorage.install()
        boot()
    end)()
end

print("Index：分頁 50 筆、搜尋編號與玩家、狀態篩選（含當機前未確認）")
-- 65 筆：60 筆 PACKED（玩家 p0..p5 輪流收）、2 筆 UNPACKED（ann 展開）、1 筆 RESTORED、1 筆 VOID、1 筆 uncertain
quiet = true
local base = nowMs
for i = 1, 60 do
    Store.write(70000 + i, { state = "PACKED", settled = true, script = "Base.PickUpTruck", name = "Pickup", packedBy = "P" .. (i % 6),
        history = { { t = base + i, ev = "PACKED", by = "P" .. (i % 6), x = i, y = 2, z = 0, car = i } } })
end
for i = 61, 62 do
    Store.write(70000 + i, { state = "UNPACKED", settled = true, packedBy = "p1", history = {
        { t = base + i, ev = "PACKED", by = "p1", car = i }, { t = base + 100 + i, ev = "UNPACKED", by = "Ann", car = 900 + i } } })
end
Store.write(70063, { state = "RESTORED", settled = true, packedBy = "p2", history = { { t = base + 63, ev = "PACKED", by = "p2" } } })
Store.write(70064, { state = "VOID", settled = true, packedBy = "p3", history = { { t = base + 64, ev = "PACKED", by = "p3" } } })
Store.write(70065, { state = "PACKED", packedBy = "p4", history = { { t = base + 65, ev = "PACKED", by = "p4" } } }) -- 沒有 settled＝uncertain
quiet = false
local p1 = Index.page({}, 1)
local p2 = Index.page({}, 2)
check(#p1.rows == 50 and p1.total == 65 and p1.pages == 2 and #p2.rows == 15, "65 筆分成 50＋15（" .. #p1.rows .. "+" .. #p2.rows .. "）")
check(p1.rows[1].id == 70065 and p2.rows[15].id == 70001, "新收的在前（第一筆 " .. tostring(p1.rows[1].id) .. "）")
check(p1.rows[1].uncertain == true and p1.counts.UNCERTAIN == 1, "沒有 settled 的紀錄標 uncertain 並計數")
check(p1.counts.PACKED == 61 and p1.counts.UNPACKED == 2 and p1.counts.RESTORED == 1 and p1.counts.VOID == 1,
    "各狀態計數 PACKED 61 / UNPACKED 2 / RESTORED 1 / VOID 1")
local unc = Index.page({ state = "UNCERTAIN" }, 1)
check(unc.total == 1 and unc.rows[1].id == 70065, "篩「當機前未確認」只剩那一筆")
check(Index.page({ state = "UNPACKED" }, 1).total == 2, "篩已展開 2 筆")
check(Index.page({ q = "70064" }, 1).total == 1, "搜尋完整編號")
check(Index.page({ q = "7006" }, 1).total == 6, "搜尋編號片段（70060..70065）")
check(Index.page({ q = "  ANN " }, 1).total == 2, "搜尋玩家不分大小寫、去空白，展開者也算")
check(Index.page({ q = "p1" }, 1).total == 12, "搜尋收車者 p1（10 筆 PACKED＋2 筆 UNPACKED）")
check(Index.page({}, 99).page == 2 and Index.page({}, -3).page == 1, "頁碼夾在 1..pages")
check(Index.page({ q = "nobody" }, 1).pages == 1 and #Index.page({ q = "nobody" }, 1).rows == 0, "沒有結果仍是 1 頁、0 列")

-- 序列化大小估算（TableNetworkUtils：鍵值各 1 byte 型別、字串 2 byte 長度＋UTF-8、數字 8 byte、每層 4 byte 筆數）
local function wireSize(v)
    if type(v) == "table" then
        local n = 4
        for k, x in pairs(v) do n = n + wireSize(k) + wireSize(x) end
        return n
    elseif type(v) == "string" then return 1 + 2 + #v
    elseif type(v) == "number" then return 1 + 8 end
    return 2
end
quiet = true
local longName = string.rep("W", 120)
for i = 1, 60 do
    Store.write(80000 + i, { state = "PACKED", settled = true, script = "Base." .. longName, name = longName, packedBy = longName,
        history = { { t = base + 1000 + i, ev = "PACKED", by = longName } } })
end
quiet = false
local worst = AdminCommands.handle(newPlayer("admin", true), "adminPage", { q = "", state = "ALL", page = 1 })
check(#worst.rows == 50 and wireSize(worst) < 64 * 1024, "一頁 50 筆、欄位 120 字也只有 " .. wireSize(worst) .. " bytes（遠低於 1 MB）")

print("Index：索引檔壞掉或落後時從桶重建，讀到紀錄就跟上")
Index.flush(nowMs + 10000)
check(files[Index.file()] ~= nil and Index.file() == Store.dir() .. "index.json", "flush 寫出這個世界的 index.json")
Index._resetForTests()
check(Index.page({}, 1).total == 125, "從 index.json 讀回 125 筆")
files[Index.file()] = "{broken"
Index._resetForTests()
quiet = true
local rebuilt = Index.page({}, 1).total
quiet = false
check(rebuilt == 125, "索引壞檔 -> 從桶重建 125 筆")
Index.flush(nowMs + 20000)
-- 索引沒跟上的寫入（寫完紀錄、下次 flush 之前當機）：先拔掉監聽器，模擬索引沒看到
local listeners = Store.listeners
Store.listeners = {}
Store.write(70066, { state = "PACKED", settled = true, packedBy = "late", history = { { t = base + 66, ev = "PACKED", by = "late" } } })
Store.drop({ 70001 })
Store.listeners = listeners
Index._resetForTests()
check(Index.page({ q = "late" }, 1).total == 1 and Index.page({ q = "70001" }, 1).total == 0,
    "桶的代數和索引記的不同：重讀那個桶，補進新紀錄、拿掉不在的")
local s70002 = Store.read(70002)
s70002.state = "VOID"
Store.write(70002, s70002)
check(Index.page({ q = "70002" }, 1).rows[1].state == "VOID", "寫入後索引同步（VOID）")

do -- 主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Index：flush 只重新編碼變動的列；整份索引分幾個 tick 編完才寫檔，內容和整份編碼相同")
        local Json = MinidoracatPackThrow.Json
        local realBatch = Index.ENCODE_ROWS
        Index.ENCODE_ROWS = 50
        Index._resetForTests()
        local total = Index.page({}, 1).total
        local ticks = math.ceil(total / Index.ENCODE_ROWS)
        local s = Store.read(70002)
        s.packedBy = "batch"
        Store.write(70002, s)
        local before = files[Index.file()]
        for _ = 1, ticks - 1 do Index.flush(nowMs + 30000) end
        check(ticks > 1 and files[Index.file()] == before,
            "讀回後第一次 flush：" .. total .. " 列每 tick 編 50 列，前 " .. (ticks - 1) .. " 個 tick 不寫檔")
        Index.flush(nowMs + 30000)
        local data = Json.decode(files[Index.file()])
        local n = 0
        for _ in pairs(data and data.rows or {}) do n = n + 1 end
        check(n == total and data.rows[70002].by == "batch", "第 " .. ticks .. " 個 tick 編完就寫：" .. n .. " 列、改過的那列是新的")
        local gensOk = data ~= nil and type(data.gens) == "table"
        for b = 0, Store.BUCKETS - 1 do
            if gensOk and Store.headGen(b) ~= (data.gens[b] or 0) then gensOk = false end
        end
        check(gensOk, "拼出來的 gens 和每個桶的檔頭代數相同（下次開服不必重讀桶）")

        -- 已經編好的列在寫檔前又被改：寫出的是新值
        Index.ENCODE_ROWS = total - 1
        Index._resetForTests()
        Index.page({}, 1)
        s.packedBy = "first"
        Store.write(70002, s)
        Index.flush(nowMs + 50000) -- 編了 total-1 列、還沒寫
        local s3 = Store.read(70003)
        local by3 = s3.packedBy
        s3.packedBy = "late3"
        Store.write(70003, s3)
        s.packedBy = "late2"
        Store.write(70002, s)
        Index.flush(nowMs + 50000)
        data = Json.decode(files[Index.file()])
        check(data and data.rows[70002].by == "late2" and data.rows[70003].by == "late3",
            "兩批之間改了已編好的列：寫出的是改後的值（至多一列還沒編，兩列裡至少一列已編過）")
        s3.packedBy = by3
        Store.write(70003, s3)

        Index.ENCODE_ROWS = 50
        Index.flush(nowMs + 60000)
        s.packedBy = "again"
        Store.write(70002, s)
        Index.flush(nowMs + 70000)
        data = Json.decode(files[Index.file()])
        check(data and data.rows[70002].by == "again", "之後只有一列變動：同一個 tick 就寫出")
        Index._resetForTests()
        check(Index.page({}, 1).total == total and Index.page({ q = "again" }, 1).total == 1, "拼出來的 index.json 讀得回來")

        print("Index：有一列編不出 JSON 時不寫檔，每 FLUSH_MS 才重試，只記一次 log")
        Index.ENCODE_ROWS = realBatch -- 一個 tick 就走得到 70002
        Index.page({}, 1)
        s.packedBy = "healed"
        Store.write(70002, s)
        local realEncode, realLog, logs, calls = Json.encode, MinidoracatPackThrow.log, {}, 0
        Json.encode = function(v)
            if type(v) == "table" and v[70002] then calls = calls + 1; return nil, "70002.t" end
            return realEncode(v)
        end
        MinidoracatPackThrow.log = function(m) logs[#logs + 1] = m end
        before = files[Index.file()]
        local seq = {}
        for _, t in ipairs({ 80000, 80001, 80000 + Index.FLUSH_MS }) do
            Index.flush(nowMs + t)
            seq[#seq + 1] = calls
        end
        Json.encode, MinidoracatPackThrow.log = realEncode, realLog
        local got = table.concat(seq, ",")
        check(files[Index.file()] == before and got == "1,1,2" and #logs == 1 and logs[1]:find("70002", 1, true) ~= nil,
            "沒寫檔；第 0／1 ms／FLUSH_MS 累計編了 " .. got .. " 次（同一秒內不重試）；log " .. #logs .. " 行")
        Index.flush(nowMs + 90000)
        check(Json.decode(files[Index.file()]).rows[70002].by == "healed", "恢復後照常寫出改後的值")
    end)()
end

do -- 桶檔、保留天數、最後看到：主程式的 local 已接近 200 個上限，放進函式
    (function()
        print("Store：桶檔兩份輪流寫，寫到一半的那份被略過，兩份都不完整就不動")
        local id = 999999
        local b = Store.bucketOf(id)
        local function headOf(side)
            local t = files[Store.path(b, side)]
            return t and tonumber(t:match("^MVC1 (%d+)"))
        end
        Store.write(id, { state = "PACKED", settled = true, note = "v1", history = {} })
        local g1 = Store.gen(b)
        local side1 = headOf("a") == g1 and "a" or "b"
        Store.write(id, { state = "PACKED", settled = true, note = "v2", history = {} })
        local side2 = headOf("a") == g1 + 1 and "a" or "b"
        files[Store.path(b, side2)] = files[Store.path(b, side2)]:gsub("\nEND [^\n]*$", "") -- 寫到一半當機：沒有結尾
        Store._resetForTests(); M.Index._resetForTests() -- the index of this run saw v2 confirmed
        local back = Store.read(id)
        local genBack = Store.gen(b)
        Store.write(id, { state = "PACKED", settled = true, note = "v3\nEND 1 1", history = {} }) -- 換行要逸出：一筆一行
        local v3 = Store.read(id)
        local saveA, saveB = files[Store.path(b, "a")], files[Store.path(b, "b")]
        files[Store.path(b, "a")], files[Store.path(b, "b")] = "MVC1 9\nbroken", "MVC1 8\nbroken"
        Store._resetForTests()
        quiet = true
        local _, rwhy = Store.read(id)
        local wok, wwhy = Store.write(id, { state = "PACKED", history = {} })
        quiet = false
        local untouched = files[Store.path(b, "a")] == "MVC1 9\nbroken" and files[Store.path(b, "b")] == "MVC1 8\nbroken"
        files[Store.path(b, "a")], files[Store.path(b, "b")] = saveA, saveB
        Store._resetForTests()
        check(side1 ~= side2 and headOf(side1) == g1, "第二次寫進另一份、代數加一（" .. side1 .. " -> " .. side2 .. "）")
        check(back and back.note == "v1" and genBack == g1, "比較新的那份沒寫完：改用上一份（v1）")
        check(v3 and v3.note == "v3\nEND 1 1", "之後的寫入蓋掉沒寫完的那份；欄位裡的換行原樣讀回")
        check(rwhy == "CORRUPT" and wok == nil and wwhy == "CORRUPT" and untouched, "兩份都不完整：讀寫都回 CORRUPT，檔案原樣留給管理員")
        check(Store.bucketOf(-5) == 251 and Store.bucketOf(256 * 7 + 3) == 3, "負的編號也落在 0..255")

        print("Index.prune：結束的紀錄超過保留天數就刪，收起中、未確認、還沒到期的留著")
        local day = 86400000
        local old = nowMs - 40 * day
        local function rec(cid, state, settled, t)
            Store.write(cid, { state = state, settled = settled, history = { { t = t, ev = state, by = "p" } } })
        end
        rec(990001, "UNPACKED", true, old)
        rec(990002, "RESTORED", true, old)
        rec(990003, "PACKED", true, old)
        rec(990004, "UNPACKED", nil, old) -- 當機前未確認
        rec(990006, "RESTORED", nil, old) -- 補回寫到一半當機：同樣未確認
        rec(990005, "VOID", true, nowMs - day)
        Store.mark(990001)
        quiet = true
        local done = Index.prune(nowMs, 30, 256)
        quiet = false
        check(done and select(2, Store.read(990001)) == "NO_SNAPSHOT" and select(2, Store.read(990002)) == "NO_SNAPSHOT",
            "40 天前結束的（已展開、已補回）刪掉")
        check(Store.read(990003) ~= nil and Store.read(990004) ~= nil and Store.read(990006) ~= nil and Store.read(990005) ~= nil,
            "收起中、當機前未確認（展開或補回）、昨天才作廢的留著")
        check(not Store.marked(990001) and Index.page({ q = "990001" }, 1).total == 0, "ModData 標記與索引列一起拿掉")
        rec(990011, "UNPACKED", true, old)
        rec(990012, "UNPACKED", true, old)
        rec(990013, "UNPACKED", true, old)
        quiet = true
        local first = Index.prune(nowMs, 30, 2)
        local second = Index.prune(nowMs, 30, 2)
        quiet = false
        check(first == false and second == true and Index.page({ q = "99001" }, 1).total == 0,
            "一次最多兩個桶，剩下的下一輪再刪")

        print("Index：收起中又 7 天沒人看到的膠囊")
        Store.write(990021, { state = "PACKED", settled = true, history = { { t = nowMs - 10 * day, ev = "PACKED", by = "u" } } })
        Store.write(990022, { state = "PACKED", settled = true, seen = { t = nowMs - day, where = "ground", x = 1, y = 2, z = 0 },
            history = { { t = nowMs - 10 * day, ev = "PACKED", by = "u" } } })
        local unseen = Index.page({ q = "99002", state = "UNSEEN" }, 1)
        check(unseen.total == 1 and unseen.rows[1].id == 990021 and unseen.counts.UNSEEN == 1,
            "10 天前收、之後沒被看到的算；昨天才看到的不算")
        local detail = AdminCommands.handle(newPlayer("admin", true), "adminDetail", { id = 990022 })
        check(detail.seen and detail.seen.where == "ground" and detail.seen.x == 1, "管理面板明細帶最後看到的位置")

        print("Store.seen：同一人同一處一小時內只寫一次；換人、換地方、地上的膠囊換格或過一小時才再寫；不記時間軸、不叫客戶端丟快取")
        Store.write(990031, { state = "PACKED", settled = true, history = { { t = nowMs, ev = "PACKED", by = "s" } } })
        local writes, sentBefore = 0, #sent
        local function count(cid, _, written, q) if cid == 990031 and written and q then writes = writes + 1 end end
        Store.listeners[#Store.listeners + 1] = count
        local function flush() while Store.writeSighting() do end end
        local function look(at) Store.seen(990031, at); flush() end
        look({ where = "player", by = "amy", x = 1, y = 1, z = 0 })
        look({ where = "player", by = "amy", x = 2, y = 2, z = 0 })
        look({ where = "player", by = "ben", x = 2, y = 2, z = 0 })
        nowMs = nowMs + Store.SEEN_MS
        look({ where = "player", by = "ben", x = 3, y = 3, z = 0 })
        local byPlayer = writes
        look({ where = "ground", x = 5, y = 5, z = 0 })
        look({ where = "ground", x = 5, y = 5, z = 0 })
        look({ where = "ground", x = 6, y = 5, z = 0 })
        local s = Store.read(990031)
        local byGround, history = writes, #s.history
        -- 排隊中：只寫最後一次看到的；換人又換回來就不寫；中間有別的寫入，舊的那次作廢（下一輪再看）；紀錄刪了不會寫回來
        Store.seen(990031, { where = "player", by = "cat", x = 1, y = 1, z = 0 })
        Store.seen(990031, { where = "player", by = "dan", x = 1, y = 1, z = 0 })
        flush()
        local latest = Store.read(990031).seen.by
        Store.seen(990031, { where = "player", by = "eve", x = 1, y = 1, z = 0 })
        Store.seen(990031, { where = "player", by = "dan", x = 1, y = 1, z = 0 })
        flush()
        local backAgain = writes
        Store.seen(990031, { where = "player", by = "eve", x = 1, y = 1, z = 0 })
        local listed = Store.read(990031)
        Store.seen(990031, { where = "economy", by = "dan" }) -- Trade.escrow
        Store.event(990031, listed, "ESCROW", nil, {})
        flush()
        local economy = Store.read(990031)
        Store.seen(990031, { where = "player", by = "eve", x = 1, y = 1, z = 0 })
        Store.drop({ 990031 })
        flush()
        local dropped = select(2, Store.read(990031))
        Store.listeners[#Store.listeners] = nil
        check(latest == "dan" and backAgain == byGround + 1, "排隊時換了兩次人只寫最後那次；換人又換回來不寫")
        check(economy.seen.where == "economy" and #economy.history == 2 and dropped == "NO_SNAPSHOT",
            "排隊期間上架：不蓋掉上架的位置與歷史；紀錄刪掉：不會寫回來")
        check(byPlayer == 3, "身上：寫了 3 次（第一次、換人、過一小時），走動不算")
        check(byGround == 5 and s.seen.where == "ground" and s.seen.x == 6 and s.seen.by == nil and history == 1,
            "地上：放下算一次、同一格不再寫、被移到隔壁格再寫")
        check(#sent == sentBefore + 1, "看到不算改變：沒有 queryChanged（只有上架那次）")
        local amy = newPlayer("amy", false)
        local held2 = instanceItem(M.TYPES[1].loaded)
        amy.inv:AddItem(held2)
        local at = Query.near(amy, held2.id)
        check(at and at.where == "player" and at.by == "amy" and at.x == 100 and at.y == 200, "Query.near 回傳在誰身上、站在哪")

        print("Store.dir：單機一個存檔一個資料夾（SP_<模式>_<存檔>），名稱裡的特殊字元換成底線")
        local realIsServer, realGetCore, realGetWorld = isServer, getCore, getWorld
        isServer = function() return false end
        -- 42.22: getGameMode() returns a GameMode object; tostring gives its id ("Apocalypse"), .. on it throws
        local gameMode = setmetatable({}, { __tostring = function() return "Apocalypse" end })
        getCore = function() return { getGameMode = function() return gameMode end } end
        getWorld = function() return { getWorld = function() return "10-10-2026_12-00/x" end } end
        Store._resetForTests()
        local spDir = Store.dir()
        isServer, getCore, getWorld = realIsServer, realGetCore, realGetWorld
        Store._resetForTests()
        check(spDir == "MinidoracatPackThrow/SP_Apocalypse_10-10-2026_12-00_x/" and Store.dir() ~= spDir, "單機：" .. spDir)

        print("Store：紀錄再多檔案數也固定（256 桶 × 兩份 + index.json）；刪紀錄是改寫桶，不會多出檔案")
        local many = {}
        for i = 1, 1200 do
            many[i] = 5000000 + i
            Store.write(many[i], { state = "VOID", settled = true, history = {} })
        end
        Index.flush(nowMs + 3600000)
        local prefix = Store.dir()
        local function fileCount()
            local n = 0
            for path in pairs(files) do
                if path:sub(1, #prefix) == prefix then n = n + 1 end
            end
            return n
        end
        local full = fileCount()
        local gone = Store.drop(many)
        check(full == 2 * Store.BUCKETS + 1, "寫了 1200 筆：" .. full .. " 個檔")
        check(#gone == 1200 and fileCount() == full and select(2, Store.read(5000001)) == "NO_SNAPSHOT",
            "刪掉 1200 筆：紀錄不在了，檔案數不變")
    end)()
end

print("Query：一般玩家只能查身上或附近的膠囊，管理員都能查")
local bob = newPlayer("bob", false)
local held = instanceItem(M.TYPES[1].loaded)
bob.inv:AddItem(held)
Store.write(held.id, { state = "PACKED", settled = true, script = "Base.PickUpTruck", packedBy = "bob", skin = 2,
    parts = { GasTank = { cond = 90, item = "Base.NormalGasTank", icond = 90, amount = 12.5 }, DoorRearRight = { cond = 0 } },
    manifest = { ["Base.WaterBottle"] = 6 }, history = { { t = base, ev = "PACKED", by = "bob", car = 1 } } })
local groundCap = instanceItem(M.TYPES[1].loaded)
Store.write(groundCap.id, { state = "UNPACKED", settled = true, history = { { t = base, ev = "PACKED" }, { t = base + 5, ev = "UNPACKED", by = "ann" } } })
local farCap = instanceItem(M.TYPES[1].loaded)
Store.write(farCap.id, { state = "PACKED", settled = true, history = {} })
local function emptyList() return javaList({}) end
loadedSquares["102,201"] = {
    getWorldObjects = function() return javaList({ { getItem = function() return groundCap end } }) end,
    getObjects = emptyList, getVehicleContainer = function() return nil end,
}
local q = Query.query(bob, { held.id, groundCap.id, farCap.id, 99999999 })
local byId = {}
for _, it in ipairs(q.items) do byId[it.id] = it end
local hs = byId[held.id]
check(hs and hs.ok and hs.script == "Base.PickUpTruck" and hs.by == "bob" and hs.skin == 2 and #hs.manifest == 1
    and hs.manifest[1].n == 6, "身上的膠囊：回車種、收車者、塗裝、貨物清單")
local gas
for _, p in ipairs(hs and hs.parts or {}) do if p.id == "GasTank" then gas = p end end
check(gas and gas.a == 12.5 and gas.i == "Base.NormalGasTank" and gas.ic == 90, "零件精簡欄位（油量、物品、物品狀況）")
check(byId[groundCap.id] and byId[groundCap.id].ok and byId[groundCap.id].state == "UNPACKED"
    and byId[groundCap.id].last.by == "ann", "附近地上的膠囊可查（已展開，最後事件 ann）")
check(byId[farCap.id] and byId[farCap.id].ok == false and byId[farCap.id].why == "FAR", "不在身上也不在附近 -> FAR，不回資料")
check(byId[99999999] and byId[99999999].why == "FAR", "不存在的編號對一般玩家也只回 FAR（不洩漏有沒有紀錄）")
local qa = Query.query(newPlayer("admin", true), { farCap.id, 99999999 })
check(qa.items[1].ok and qa.items[2].why == "NO_SNAPSHOT", "管理員可查任何膠囊；沒有紀錄回 NO_SNAPSHOT")
local many = {}
for i = 1, 50 do many[i] = held.id end
check(#Query.query(bob, many).items == Query.MAX_IDS, "一次最多 " .. Query.MAX_IDS .. " 個編號")
local before = #sent
Store.write(held.id, Store.read(held.id))
check(#sent == before + 1 and sent[#sent][2] == "queryChanged" and sent[#sent][3].id == held.id, "寫入快照後廣播 queryChanged")
Store.read(held.id)
check(#sent == before + 1, "只讀不廣播")

print("AdminCommands：一般玩家一律 NOT_ADMIN；明細只回最新 100 筆歷史")
quiet = true
local refused = {}
for _, cmd in ipairs({ "adminPage", "adminDetail", "adminResolve", "adminRestore" }) do
    refused[#refused + 1] = AdminCommands.handle(bob, cmd, { id = held.id }).why
end
check(AdminCommands.handle(bob, "handle", {}) == nil and AdminCommands.handle(bob, "debugPack", {}) == nil,
    "不是 admin* 的指令不處理")
local longH = {}
for i = 1, 130 do longH[i] = { t = base + i, ev = "REJECTED", by = "x" } end
Store.write(70100, { state = "PACKED", settled = true, history = longH })
local det = AdminCommands.handle(newPlayer("admin", true), "adminDetail", { id = 70100 })
quiet = false
check(table.concat(refused, ",") == "NOT_ADMIN,NOT_ADMIN,NOT_ADMIN,NOT_ADMIN", "四個管理指令對一般玩家都拒絕：" .. table.concat(refused, ","))
do -- 管理員的除錯收車（Commands.debugPack）也先問 AVCS：版主過得了 M.isAdmin，AVCS 卻把他當一般玩家；不問 VM（canUse 會記一筆拒絕）
    require "MinidoracatPackThrow/Commands"
    local savedGet, savedPack, vmAsked = getVehicleById, M.Pack.pack, 0
    getVehicleById = function() return car end
    M.Pack.pack = function() return { ok = true } end
    MinidoracatVehicleManagerAPI = { canUse = function() vmAsked = vmAsked + 1; return false, "NOT_AUTHORIZED" end }
    AVCS = { checkPermission = function() return { permissions = false, reason = "denied" } end }
    local mod = newPlayer("mod", true)
    local dbg = M.Commands.debugPack(mod, { vehicleId = 1 })
    AVCS.checkPermission = function() return true end
    local free = M.Commands.debugPack(mod, { vehicleId = 1 })
    AVCS, MinidoracatVehicleManagerAPI, getVehicleById, M.Pack.pack = nil, nil, savedGet, savedPack
    check(dbg.ok == false and dbg.why == "NOT_ALLOWED" and free.ok == true and vmAsked == 0,
        "管理員的除錯收車：AVCS 不讓收的車也擋（版主）；AVCS 放行就照舊收，不問 VM")
end
check(det.ok and #det.history == 100 and det.historyTotal == 130 and det.history[100].t == base + 130, "歷史只送最新 100 筆，另回總數")

print("Loot：開關與權重照沙盒寫進表，會掉的款式平分、總量不變，重排不疊加，其他物品保留")
local function fakeList()
    return { MechanicShelfTools = { items = { "Base.Wrench", 4 } }, CrateMechanics = { items = { "Base.Jack", 2 } },
        CarSupplyTools = { items = {} }, GasStorageMechanics = { items = { "Base.Funnel", 1 } }, GarageMechanics = { items = {} },
        BarnTools = { items = { "Base.Fleshing_Tool", 10 } }, CrateAnimalFeed = { items = {} }, PetShopShelf = { items = {} },
        CratePetSupplies = { items = {} }, HuntingLockers = { items = {} } }
end
-- Total capsule weight in a table (all types), and how many capsule entries it has.
local function weightIn(list, t)
    local items, w, n = list[t].items, nil, 0
    for i = 1, #items, 2 do
        if Loot.ITEMS[items[i]] then w, n = (w or 0) + items[i + 1], n + 1 end
    end
    return w and math.floor(w * 1000 + 0.5) / 1000, n
end
local L = fakeList()
Loot.apply(L, Loot.wanted())
check(weightIn(L, "MechanicShelfTools") == 0.5 and weightIn(L, "CrateMechanics") == 0.5 and weightIn(L, "CarSupplyTools") == 0.5
    and weightIn(L, "GasStorageMechanics") == 0.3 and weightIn(L, "GarageMechanics") == nil, "沒設沙盒＝預設值（住家車庫預設關）")
check(select(2, weightIn(L, "MechanicShelfTools")) == #M.TYPES - 4, "預設七種膠囊全開：每張表七筆（沒有帕魯球），總量仍是地點的權重")
sandbox = { LootEnabled = true, LootMechanic = true, LootMechanicWeight = 2.5, LootCarSupply = false, LootCarSupplyWeight = 9,
    LootGasStation = true, LootGasStationWeight = 0, LootGarage = true, LootGarageWeight = 1.2 }
Loot.apply(L, Loot.wanted())
Loot.apply(L, Loot.wanted())
check(weightIn(L, "MechanicShelfTools") == 2.5 and weightIn(L, "CrateMechanics") == 2.5, "修車廠兩張表都是 2.5，重排兩次不疊加")
check(weightIn(L, "CarSupplyTools") == nil, "關掉的汽車用品店不出現")
check(weightIn(L, "GasStorageMechanics") == nil, "權重 0 的加油站不出現")
check(weightIn(L, "GarageMechanics") == 1.2, "打開的住家車庫 1.2")
check(L.MechanicShelfTools.items[1] == "Base.Wrench" and L.MechanicShelfTools.items[2] == 4 and L.GasStorageMechanics.items[1] == "Base.Funnel"
    and #L.GasStorageMechanics.items == 2, "原版物品原樣保留")
sandbox.TypeMagicLoot, sandbox.TypeShock = false, false
Loot.apply(L, Loot.wanted())
do
    local w5, n5 = weightIn(L, "MechanicShelfTools")
    local dropped = false
    for i = 1, #L.MechanicShelfTools.items, 2 do
        local ft = L.MechanicShelfTools.items[i]
        if ft == M.TYPE_BY_ID.Magic.empty or ft == M.TYPE_BY_ID.Shock.empty then dropped = true end
    end
    check(w5 == 2.5 and n5 == #M.TYPES - 4 - 2 and not dropped,
        "魔法關戰利品、衝擊停用：兩種都不掉，剩下的平分 2.5（" .. tostring(n5) .. " 筆，共 " .. tostring(w5) .. "）")
end
sandbox.LootEnabled = false
Loot.apply(L, Loot.wanted())
local any = false
for t in pairs(L) do if weightIn(L, t) then any = true end end
check(not any, "總開關關掉：十張表都沒有膠囊或帕魯球")
check(Loot.signature(Loot.wanted()) ~= Loot.signature((function() sandbox.LootEnabled = true; return Loot.wanted() end)()),
    "設定改了簽章就不同（觸發重排）")
sandbox = {}
do (function() -- Pal Sphere places (BarnTools, CrateAnimalFeed, PetShopShelf, CratePetSupplies, HuntingLockers)
    local function share(list, name, ft)
        local items = list[name].items
        for i = 1, #items, 2 do if items[i] == ft then return math.floor(items[i + 1] * 10000 + 0.5) / 10000 end end
        return nil
    end
    local S = fakeList()
    Loot.apply(S, Loot.wanted())
    local basic, mega, giga, legend = M.TYPE_BY_ID.SphereBasic, M.TYPE_BY_ID.SphereMega, M.TYPE_BY_ID.SphereGiga,
        M.TYPE_BY_ID.SphereLegend
    local capsInBarn, spheresInShop = false, false
    for i = 1, #S.BarnTools.items, 2 do local t = M.EMPTY[S.BarnTools.items[i]]; if t and not t.sphere then capsInBarn = true end end
    for i = 1, #S.MechanicShelfTools.items, 2 do local t = M.EMPTY[S.MechanicShelfTools.items[i]]; if t and t.sphere then spheresInShop = true end end
    check(weightIn(S, "BarnTools") == 0.4 and weightIn(S, "CrateAnimalFeed") == 0.4 and weightIn(S, "PetShopShelf") == 0.4
        and weightIn(S, "CratePetSupplies") == 0.4 and weightIn(S, "HuntingLockers") == 0.3 and select(2, weightIn(S, "BarnTools")) == 4
        and not capsInBarn and not spheresInShop and S.BarnTools.items[1] == "Base.Fleshing_Tool",
        "帕魯球三個地點（穀倉、寵物店、獵人置物櫃）預設 0.4／0.4／0.3，每張表四級各一筆；膠囊地點沒有帕魯球、帕魯球地點沒有膠囊")
    check(share(S, "BarnTools", basic.empty) == 0.2133 and share(S, "BarnTools", mega.empty) == 0.1067
        and share(S, "BarnTools", giga.empty) == 0.0533 and share(S, "BarnTools", legend.empty) == 0.0267,
        "等級稀有度 8:4:2:1：穀倉 0.4 分成 0.2133／0.1067／0.0533／0.0267")
    sandbox = { TypeSphereLegendLoot = false, TypeSphereGiga = false, LootSpherePet = false, LootSphereHuntingWeight = 1.5 }
    Loot.apply(S, Loot.wanted())
    check(weightIn(S, "BarnTools") == 0.4 and share(S, "BarnTools", basic.empty) == 0.2667 and share(S, "BarnTools", legend.empty) == nil
        and share(S, "BarnTools", giga.empty) == nil and weightIn(S, "PetShopShelf") == nil and weightIn(S, "HuntingLockers") == 1.5
        and weightIn(S, "MechanicShelfTools") == 0.5,
        "傳奇關戰利品、優質停用：剩帕魯球 8、高級 4 分 0.4（0.2667／0.1333）；寵物店關掉不出現；獵人置物櫃 1.5；膠囊地點不受影響")
    sandbox = {}
end)() end

print("Admin.restore：指定位置（方向、車身範圍）、交易中的膠囊不能補")
do (function()
    local adm = newPlayer("admin", true)
    local savedClear, savedSpawn = M.Footprint.clear, M.Unpack.spawn
    local gotDir, blocked = nil, nil
    M.Footprint.clear = function() return blocked end
    M.Unpack.spawn = function(_, _, dir)
        gotDir = dir
        local s = { getX = function() return 30 end, getY = function() return 40 end, getZ = function() return 0 end }
        return { getSquare = function() return s end, getSqlId = function() return 77 end, getId = function() return 8 end }, {}
    end
    loadedSquares["30,40"] = {}
    local function packed(id, extra)
        local s = { state = "PACKED", settled = true, script = "Base.PickUpTruck",
            history = { { t = 1, ev = "PACKED", car = 3, x = 1, y = 2, z = 0 } } }
        for k, v in pairs(extra or {}) do s[k] = v end
        Store.write(id, s)
    end
    quiet = true
    packed(71001)
    blocked = "VEHICLE"
    local rBlocked = AdminCommands.handle(adm, "adminRestore", { id = 71001, x = 30, y = 40, z = 0, dir = "E" })
    local stillPacked = Store.read(71001).state
    blocked = nil
    local rBad = AdminCommands.handle(adm, "adminRestore", { id = 71001, x = 30, y = 40, z = 0, dir = "NE" })
    local rNoSpot = AdminCommands.handle(adm, "adminRestore", { id = 71001, note = "x", checked = true })
    local noSpotState = Store.read(71001).state
    local rOk = AdminCommands.handle(adm, "adminRestore", { id = 71001, x = 30.7, y = 40.2, z = 0, dir = "E" })
    local after, dirOk = Store.read(71001), gotDir
    packed(71002, { escrow = { active = true, cargo = {} } })
    local rTrade = AdminCommands.handle(adm, "adminRestore", { id = 71002, x = 30, y = 40, z = 0, dir = "N" })
    packed(71003, { escrow = { cargo = { { id = 5, s = { type = "Base.Axe" } } } } })
    local rDone = AdminCommands.handle(adm, "adminRestore", { id = 71003, x = 30, y = 40, z = 0, dir = "S" })
    quiet = false
    check(rBlocked.why == "PICK_BLOCKED" and stillPacked == "PACKED", "指定位置被擋 -> PICK_BLOCKED，紀錄不動")
    check(rBad.why == "BAD_SPOT", "方向不是東南西北 -> BAD_SPOT")
    check(rNoSpot.why == "BAD_SPOT" and noSpotState == "PACKED", "沒帶位置的補回 -> BAD_SPOT（紀錄位置只是游標的預設，沒有不選位置的補回）")
    check(rOk.ok and dirOk == "E" and after.state == "RESTORED" and after.history[#after.history].x == 30,
        "指定位置補回：照選的方向生車、紀錄 RESTORED")
    check(rTrade.why == "IN_TRADE", "交易中的膠囊（escrow.active）不能補 -> IN_TRADE")
    check(rDone.ok and gotDir == "S" and Store.read(71003).escrow == nil, "交易結束後留下的貨物副本在補回時清掉")
    M.Footprint.clear, M.Unpack.spawn = savedClear, savedSpawn
end)() end

print("Trade：Economy 交易（檢查、交出時把貨物存進紀錄、交回時改回原編號）")
do (function()
    local refuse, noBuild, plain, initHook = {}, {}, {}, nil
    local function keyRing(it)
        it.keys = {}
        function it:getKeys() return javaList(self.keys) end
        function it:addKey(k) self.keys[#self.keys + 1] = k end
        return it
    end
    local eco = {
        API_MAJOR = 1, API_REVISION = 6, CAPABILITIES = { uniqueItemTypes = true, blockItemType = true },
        snapshotItem = function(it, opts)
            if refuse[it.type] then return nil, refuse[it.type] end
            -- Economy 8490c30: a type that comes with its parts carries them in its own snapshot (checked as fitted)
            return { type = it.type, cond = it.cond, contents = opts and opts.contents, parts = it.carried and {} or nil }
        end,
        rebuildItem = function(s)
            if noBuild[s.type] then return nil, "no script" end
            if plain[s.type] then return newItem(s.type) end -- its mod changed it into a plain item
            local it = instanceItem(s.type)
            it.cond = s.cond
            if s.type == "Base.KeyRing" then keyRing(it) end
            return it
        end,
        detachParts = function(w, container)
            if w.carried then return 0, 0 end -- Economy 8490c30: a type that comes with its parts keeps them on
            -- w.stuck: a part AddItem refuses (another item holds its id), which Economy fits back on
            local n, failed, back = 0, 0, {}
            for _, p in ipairs(w.parts) do
                if p == w.stuck then back[#back + 1], failed = p, failed + 1 else container:AddItem(p); n = n + 1 end
            end
            w.parts = back
            return n, failed
        end,
    }
    MinidoracatEconomy = { v1 = eco }
    require "MinidoracatPackThrow/Trade"
    local Trade = M.Trade
    local seller, buyer = newPlayer("seller", false), newPlayer("buyer", false)
    local cap = instanceItem(M.TYPES[1].loaded)
    local water, rifle, scope = newItem("Base.WaterBottle"), newItem("Base.HuntingRifle"), newItem("Base.x2Scope")
    water.cond = 7
    rifle.parts = { scope }
    function rifle:getAllWeaponParts() return javaList(self.parts) end
    local bag, can = instanceItem("Base.Bag_Schoolbag"), newItem("Base.TinnedBeans")
    bag.inv:AddItem(can)
    local ring, key = keyRing(newItem("Base.KeyRing")), newItem("Base.Key1")
    ring:addKey(key)
    for _, it in ipairs({ water, rifle, bag, ring }) do cap.inv:AddItem(it) end
    -- a dedicated server weighs this mod's items at 0 (no display name, InventoryItem.java:2740-2742): the escrow adds
    -- the script weight to the contents
    function cap:getUnequippedWeight() return 12 end
    function cap:getContentsWeight() return 12 end
    function cap:getScriptItem() return { getActualWeight = function() return 0.5 end } end
    local id = cap.id
    local function record(extra)
        local s = { state = "PACKED", settled = true, script = "Base.PickUpTruck", name = "Truck",
            parts = { Engine = { cond = 63 }, Battery = { cond = 100, item = "Base.CarBattery1", uses = 0.37 },
                DoorFrontLeft = { cond = 80, item = "Base.FrontCarDoor1" }, TireFrontLeft = { cond = 0 } },
            cargo = { [water.id] = "TruckBed", [rifle.id] = "SeatFrontLeft", [bag.id] = "TruckBed", [ring.id] = "GloveBox" },
            manifest = { ["Base.WaterBottle"] = 1, ["Base.HuntingRifle"] = 1, ["Base.Bag_Schoolbag"] = 1, ["Base.KeyRing"] = 1 },
            sealed = { water.id, rifle.id, bag.id, can.id, ring.id }, history = { { t = 1, ev = "PACKED" } } }
        for k, v in pairs(extra or {}) do s[k] = v end
        Store.write(id, s)
    end
    quiet = true
    local noRec = select(2, Trade.check(instanceItem(M.TYPES[1].loaded)))
    record({ state = "UNPACKED" })
    local notPacked = select(2, Trade.check(cap))
    record({ settled = false })
    local uncertain = select(2, Trade.check(cap))
    Store.schedule(id)
    local notReady = select(2, Trade.check(cap))
    Store.settle(id)
    record()
    refuse["Base.TinnedBeans"] = "perishable"
    local cargoBad = select(2, Trade.check(cap))
    refuse["Base.TinnedBeans"] = nil
    Trade.MAX_CARGO = 3
    local tooMany = select(2, Trade.check(cap))
    Trade.MAX_CARGO = 300
    local okCheck = Trade.check(cap)
    local ext = Trade.escrow(cap, seller, "market", "L-1")
    local held = Store.read(id)
    quiet = false
    check(noRec.code == "NO_RECORD" and notPacked.code == "NOT_PACKED" and uncertain.code == "UNCERTAIN"
        and notReady.code == "NOT_READY", "沒有紀錄、已展開、當機前未確認、剛收好都擋，各回自己的原因")
    check(cargoBad.code == "CARGO" and cargoBad.type == "Base.TinnedBeans" and cargoBad.why == "perishable",
        "背包裡一件 Economy 帶不走的貨物（罐頭腐壞）也擋，回物品與 Economy 的原因")
    check(tooMany.code == "TOO_MANY" and tooMany.n == 7, "貨物件數含背包內容、鑰匙圈上的鑰匙、槍上配件（7 件）")
    check(okCheck == true and ext and ext.capsuleId == id and ext.weight == 12.5, "能交易：ext 帶膠囊編號與含貨物的重量")
    local v = ext and ext.view or {}
    check(v.script == "Base.PickUpTruck" and v.engine == 63 and v.battery == 37 and v.body == 80 and v.missing == 1
        and v.cargo == 5, "上架車況：引擎 63、電瓶 37、車身 80、缺件 1、貨物 5 件（含拆下的瞄準鏡）")
    check(cap.inv:getItemWithIDRecursiv(scope.id) ~= nil and held.cargo[scope.id] == "SeatFrontLeft"
        and held.manifest["Base.x2Scope"] == 1, "槍上配件先拆進膠囊，跟著槍回原本的車上位置")
    local tree = held.escrow and held.escrow.cargo or {}
    local byId = {}
    for _, n in ipairs(tree) do byId[n.id] = n end
    check(held.escrow and held.escrow.active == true and #tree == 5 and byId[bag.id].c[1].id == can.id
        and byId[ring.id].k == "keys" and byId[ring.id].c[1].id == key.id and byId[water.id].s.contents == true,
        "交出時貨物（含背包內容、鑰匙圈的鑰匙）照原編號存進紀錄")
    check(held.seen.where == "economy" and held.seen.by == "seller" and held.history[#held.history].ev == "ESCROW",
        "最後看到改成經濟系統，歷史記 ESCROW")
    quiet = true
    local fresh = instanceItem(M.TYPES[1].loaded)
    local freshId = fresh.id
    Trade.rebuilt(ext, fresh, buyer, { kind = "market", ref = "L-1" })
    local dropped = instanceItem(M.TYPES[1].loaded) -- Economy builds again for the same delivery and keeps one item
    Trade.rebuilt(ext, dropped, buyer, { kind = "market", ref = "L-1" })
    local built = Store.read(id)
    Guard.check(buyer, fresh)
    local got = Store.read(id)
    local traded = 0
    for _, e in ipairs(got.history) do if e.ev == "TRADED" then traded = traded + 1 end end
    Guard.check(buyer, fresh)
    local offered = Trade.check(fresh, buyer)
    local again = instanceItem(M.TYPES[1].loaded)
    Trade.rebuilt(ext, again, buyer, { kind = "market", ref = "M-9" })
    local orphan = instanceItem(M.TYPES[1].loaded)
    local orphanId = orphan.id
    local orphanOk = pcall(Trade.rebuilt, { capsuleId = 99999999 }, orphan, buyer, {})
    quiet = false
    local w2 = fresh.inv:getItemWithIDRecursiv(water.id)
    local b2 = fresh.inv:getItemWithIDRecursiv(bag.id)
    local r2 = fresh.inv:getItemWithIDRecursiv(ring.id)
    check(freshId ~= id and fresh.id == id and dropped.id == id, "Economy 做的新膠囊拿回原本的編號（每次重做都一樣）")
    check(#fresh.inv.list == 5 and w2 and w2.cond == 7 and b2 and b2.inv:getItemWithIDRecursiv(can.id)
        and r2 and #r2.keys == 1 and r2.keys[1].id == key.id and fresh.inv:getItemWithIDRecursiv(scope.id),
        "貨物照樹狀重建（背包內容、鑰匙圈的鑰匙），每件都是原編號、狀態照快照")
    check(built.escrow.active == true and built.escrow.last.to == "buyer" and built.history[#built.history].ev == "ESCROW",
        "Economy 做好新膠囊還不算交出（可能被丟掉重做）：仍是交易中、不記 TRADED")
    check(got.state == "PACKED" and got.escrow.active == nil and got.history[#got.history].ev == "TRADED"
        and got.history[#got.history].why == "market L-1" and got.history[#got.history].by == "buyer" and traded == 1,
        "膠囊出現在玩家身上（Guard 看到）才算交出：交易結束、記一筆 TRADED（通道與編號）")
    check(offered == true and #Store.read(id).history == #got.history, "交出後再看到或再拿來上架不再記 TRADED，可以再交易")
    check(again.id == id and #again.inv.list == 5, "當機回溯後 Economy 再交一次：一樣拿回原編號與整批貨物")
    check(orphanOk == false and orphan.id == orphanId and #orphan.inv.list == 0,
        "找不到紀錄的 ext：拋錯（Economy 不交付、不扣款），不動新物品")
    local claimed = Store.claim(id, buyer)
    check(claimed and claimed.escrow == nil and Store.read(id).escrow == nil, "展開時清掉紀錄裡的貨物副本")
    local late = instanceItem(M.TYPES[1].loaded)
    local lateId = late.id
    local lateOk = pcall(Trade.rebuilt, ext, late, buyer, { kind = "market", ref = "M-9" })
    check(lateOk == false and late.id == lateId and #late.inv.list == 0,
        "紀錄已展開（交易不在了）後 Economy 再建：拋錯、不動新物品")
    record({ escrow = { active = true, cargo = {} } })
    quiet = true
    Trade.aborted({ capsuleId = id }, seller, "L-2")
    quiet = false
    local ab = Store.read(id)
    check(ab.escrow == nil and ab.history[#ab.history].ev == "ESCROW_ABORTED", "Economy 中途放棄：清掉交易標記，歷史記一筆")
    -- a skateboard (third-party HandWeapon whose script fits Deck/Wheels on create): Economy carries its parts in the
    -- board's snapshot and leaves them on; only the parts it really took off are cargo of their own
    local cap2 = instanceItem(M.TYPES[1].loaded)
    function cap2:getContentsWeight() return 3 end
    function cap2:getScriptItem() return { getActualWeight = function() return 0.5 end } end
    local board, deck, wheels = newItem("SkateboardMod.Skateboard"), newItem("SkateboardMod.Deck"), newItem("SkateboardMod.Wheels")
    board.parts, board.carried = { deck, wheels }, true
    function board:getAllWeaponParts() return javaList(self.parts) end
    local gun, sight = newItem("Base.Pistol"), newItem("Base.RedDot")
    gun.parts = { sight }
    function gun:getAllWeaponParts() return javaList(self.parts) end
    -- two parts sharing an id: the first goes into the capsule, AddItem refuses the second and Economy fits it back on
    local gun2, sling, laser = newItem("Base.Shotgun"), newItem("Base.Sling"), newItem("Base.Laser")
    laser.id = sling.id
    gun2.parts, gun2.stuck = { sling, laser }, laser
    function gun2:getAllWeaponParts() return javaList(self.parts) end
    local bag2, can2 = instanceItem("Base.Bag_Schoolbag"), newItem("Base.TinnedBeans")
    bag2.inv:AddItem(can2)
    local ring2, key2 = keyRing(newItem("Base.KeyRing")), newItem("Base.Key1")
    ring2:addKey(key2)
    for _, it in ipairs({ board, gun, gun2, bag2, ring2 }) do cap2.inv:AddItem(it) end
    Store.write(cap2.id, { state = "PACKED", settled = true, script = "Base.PickUpTruck", name = "Truck", parts = {},
        cargo = { [board.id] = "TruckBed", [gun.id] = "GloveBox", [gun2.id] = "TruckBed", [bag2.id] = "TruckBed",
            [ring2.id] = "GloveBox" },
        manifest = { ["SkateboardMod.Skateboard"] = 1, ["Base.Pistol"] = 1, ["Base.Shotgun"] = 1,
            ["Base.Bag_Schoolbag"] = 1, ["Base.KeyRing"] = 1 },
        sealed = { board.id, gun.id, gun2.id, bag2.id, can2.id, ring2.id, key2.id }, history = { { t = 1, ev = "PACKED" } } })
    refuse["SkateboardMod.Deck"] = "favorite" -- a favourite part fitted on the board: Economy checks it as fitted
    local carriedOk = Trade.check(cap2, seller)
    Trade.MAX_CARGO = 11 -- board + 2 fitted parts, pistol + sight, shotgun + 2 parts, bag + can, ring + key = 12
    local carriedMany = select(2, Trade.check(cap2, seller))
    Trade.MAX_CARGO = 300
    refuse["SkateboardMod.Deck"], refuse["Base.RedDot"] = nil, "favorite"
    local looseBad = select(2, Trade.check(cap2, seller))
    refuse["Base.RedDot"] = nil
    quiet = true
    local ext2 = Trade.escrow(cap2, seller, "market", "L-3")
    quiet = false
    local h2 = Store.read(cap2.id)
    local sealedSet = {}
    for _, sid in ipairs(h2.sealed) do sealedSet[sid] = true end
    check(carriedOk == true and looseBad and looseBad.code == "CARGO" and looseBad.type == "Base.RedDot"
        and carriedMany and carriedMany.code == "TOO_MANY" and carriedMany.n == 12,
        "帶件型別的零件只隨板子檢查（最愛的零件不擋）、照樣算進件數；原版槍的零件照舊一件件檢查")
    check(ext2 and #board.parts == 2 and not sealedSet[deck.id] and not sealedSet[wheels.id] and h2.cargo[deck.id] == nil
        and h2.manifest["SkateboardMod.Deck"] == nil and h2.manifest["SkateboardMod.Wheels"] == nil
        and #h2.escrow.cargo == 7, "帶件型別（滑板）Economy 不拆：零件留在板上，不記進 sealed／cargo／manifest")
    check(sealedSet[sight.id] and h2.cargo[sight.id] == "GloveBox" and h2.manifest["Base.RedDot"] == 1,
        "同一顆膠囊裡的原版槍照舊拆件、零件照記")
    check(#gun2.parts == 1 and h2.manifest["Base.Sling"] == 1 and h2.manifest["Base.Laser"] == nil
        and h2.cargo[sling.id] == "TruckBed", "兩個零件同編號、一個被退回槍上：拆下的那個照記，退回的不記（看物件不看編號）")
    -- a cargo item Economy can no longer build (its mod gone while in escrow): no delivery, the record untouched
    noBuild["SkateboardMod.Skateboard"] = true
    local short = instanceItem(M.TYPES[1].loaded)
    local shortId = short.id
    quiet = true
    local shortOk, shortErr = pcall(Trade.rebuilt, ext2, short, buyer, { kind = "market", ref = "L-3" })
    quiet = false
    noBuild["SkateboardMod.Skateboard"] = nil
    local h3 = Store.read(cap2.id)
    local shortBag = short.inv:getItemWithIDRecursiv(bag2.id)
    check(shortOk == false and tostring(shortErr):find("cargo not rebuilt", 1, true) and h3.escrow.active == true
        and h3.built == h2.built and h3.escrow.last == nil and short.id == shortId
        and short:getModData().MinidoracatPackThrowTrade == nil and short.inv.unqueued == true
        and shortBag and shortBag.inv.unqueued == true,
        "有貨物重建不出來：拋錯不交付（Economy 保留信件），紀錄不動、仍在交易中，丟掉的那顆不改編號不蓋章、貨物（含袋內）移出更新清單")
    -- the new capsule refuses a cargo item (its random id is one the item's ancestors hold): same refusal
    local refusing = instanceItem(M.TYPES[1].loaded)
    local addItem = refusing.inv.AddItem
    function refusing.inv:AddItem(it) if it.type == "Base.Pistol" then return nil end return addItem(self, it) end
    quiet = true
    local refusedOk, refusedErr = pcall(Trade.rebuilt, ext2, refusing, buyer, { kind = "market", ref = "L-3" })
    quiet = false
    check(refusedOk == false and tostring(refusedErr):find("Base.Pistol:refused", 1, true)
        and Store.read(cap2.id).escrow.last == nil, "容器拒收一件貨物也算漏件：拋錯不交付、紀錄不動")
    plain["Base.Bag_Schoolbag"] = true
    local flat = instanceItem(M.TYPES[1].loaded)
    quiet = true
    local flatOk, flatErr = pcall(Trade.rebuilt, ext2, flat, buyer, { kind = "market", ref = "L-3" })
    quiet = false
    plain["Base.Bag_Schoolbag"] = nil
    check(flatOk == false and tostring(flatErr):find("Base.Bag_Schoolbag:not_a_container", 1, true) and flat.inv.unqueued,
        "袋子重建成不是容器（內容放不回去）也算漏件：拋錯不交付、移出更新清單")
    plain["Base.KeyRing"] = true
    local noRing = instanceItem(M.TYPES[1].loaded)
    quiet = true
    local noRingOk, noRingErr = pcall(Trade.rebuilt, ext2, noRing, buyer, { kind = "market", ref = "L-3" })
    quiet = false
    plain["Base.KeyRing"] = nil
    check(noRingOk == false and tostring(noRingErr):find("cargo not rebuilt: error:", 1, true) and noRing.inv.unqueued
        and Store.read(cap2.id).escrow.last == nil, "鑰匙圈重建成別的東西、掛鑰匙時出錯：一樣當漏件拒交、移出更新清單、紀錄不動")
    local whole = instanceItem(M.TYPES[1].loaded)
    quiet = true
    local wholeOk = pcall(Trade.rebuilt, ext2, whole, buyer, { kind = "market", ref = "L-3" })
    quiet = false
    check(wholeOk and whole.id == cap2.id and whole.inv:getItemWithIDRecursiv(board.id)
        and whole.inv:getItemWithIDRecursiv(sight.id) and whole.inv:getItemWithIDRecursiv(sling.id)
        and Store.read(cap2.id).escrow.last.ref == "L-3", "貨物建得出來後照常交付：原編號、整批貨物、記交付章")
    local savedEv = Events.OnInitGlobalModData
    Events.OnInitGlobalModData = { Add = function(fn) initHook = fn end }
    require "MinidoracatPackThrow/Economy"
    Events.OnInitGlobalModData = savedEv
    local calls = {}
    eco.registerUniqueItemType = function(t, mod, h) calls[#calls + 1] = "unique:" .. t .. ":" .. mod; return h == Trade.handler end
    eco.blockItemType = function(t) calls[#calls + 1] = "block:" .. t; return true end
    quiet = true
    initHook()
    eco.registerUniqueItemType = function() calls[#calls + 1] = "refused"; return false, "taken" end
    initHook()
    eco.API_REVISION = 5
    initHook()
    quiet = false
    local want = {}
    for _, t in ipairs(M.TYPES) do want[#want + 1] = "unique:" .. t.loaded .. ":" .. M.MOD_ID end
    for _, t in ipairs(M.TYPES) do
        want[#want + 1] = "refused"
        want[#want + 1] = "block:" .. t.loaded
    end
    for _, t in ipairs(M.TYPES) do want[#want + 1] = "block:" .. t.loaded end
    check(table.concat(calls, ",") == table.concat(want, ",")
        and table.concat(calls, ","):find("unique:MinidoracatPackThrow.LoadedSphereLegend:" .. M.MOD_ID, 1, true) ~= nil,
        "rev 6 七種膠囊與四級帕魯球（LoadedSphere<等級>）各註冊一次；被拒或只有 rev 5 時每種退回 blockItemType（"
        .. #calls .. " 次呼叫）")
    MinidoracatEconomy = nil
end)() end

print("Trade＋Vehicle Manager：綁定的車只有車主能上架，膠囊落到收件者手上時綁定跟著轉")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    MinidoracatEconomy = { v1 = { snapshotItem = function(it) return { type = it.type } end,
        rebuildItem = function(s) return instanceItem(s.type) end } }
    local Trade = M.Trade
    local seller, buyer, other = newPlayer("seller", false), newPlayer("buyer", false), newPlayer("other", false)
    local saved = { send = M.Play.send, spawn = M.Unpack.spawn }
    local msgs = {}
    M.Play.send = function(p, cmd, args) msgs[#msgs + 1] = { to = p:getUsername(), cmd = cmd, args = args } end
    -- Vehicle Manager stand-in: one claim (oid, owner) whose witness sits in the Engine part's modData; it takes only
    -- the contract's shape (parts[id] = the part's modData) and rewrites that table in place like the real one
    local WK = "MinidoracatVehicleManager"
    local claim, calls, opts = nil, {}, {}
    local function witness(parts)
        for _, md in pairs(parts) do
            if type(md) == "table" and type(md[WK]) == "table" then return md end
        end
    end
    local vm = {}
    function vm.canTransferStored(p, stored)
        calls[#calls + 1] = "can:" .. p:getUsername()
        if opts.checkThrows then error("boom") end
        local md = witness(stored.parts)
        if not (md and claim and md[WK].oid == claim.oid) then return true, "UNCLAIMED" end
        if opts.blocked then return false, opts.blocked end
        if p:getUsername() ~= claim.owner then return false, "NOT_OWNER" end
        return true, "OWNER"
    end
    function vm.transferStored(stored, to, ctx)
        calls[#calls + 1] = "transfer:" .. to:getUsername() .. ":" .. tostring(ctx and ctx.mod)
        if opts.throws then error("boom") end
        if opts.notReady then return nil, "NOT_READY" end
        local md = witness(stored.parts)
        if not (md and claim and md[WK].oid == claim.oid) then return "UNCLAIMED" end
        if to:getUsername() == claim.owner then return "SAME_OWNER" end
        if opts.full then
            md[WK], claim = nil, nil
            return "RELEASED", "QUOTA_EXCEEDED"
        end
        claim = { oid = claim.oid .. "+", owner = to:getUsername() }
        md[WK] = { oid = claim.oid, epoch = 2, owner = claim.owner }
        return "TRANSFERRED"
    end
    local function count(prefix)
        local n = 0
        for _, c in ipairs(calls) do if c:sub(1, #prefix) == prefix then n = n + 1 end end
        return n
    end
    -- a loaded capsule item Trade.escrow can weigh
    local function item()
        local cap = instanceItem(M.TYPES[1].loaded)
        function cap:getScriptItem() return { getActualWeight = function() return 0.5 end } end
        function cap:getContentsWeight() return 0 end
        return cap
    end
    -- a fresh claim by the seller (claimed = false: a car nobody claimed), a fresh capsule with its record
    local function capsule(claimed, extra)
        claim, calls, opts, msgs = claimed ~= false and { oid = "o1", owner = "seller" } or nil, {}, {}, {}
        local cap = item()
        local s = { state = "PACKED", settled = true, script = "Base.PickUpTruck", keyId = 77, name = "Truck",
            parts = { Engine = { cond = 60, modData = { [WK] = { oid = "o1", epoch = 1, owner = "seller" } } },
                Battery = { cond = 100 } },
            cargo = {}, manifest = {}, sealed = {}, history = { { t = 1, ev = "PACKED" } } }
        for k, v in pairs(extra or {}) do s[k] = v end
        Store.write(cap.id, s)
        return cap
    end
    -- `by` lists it, Economy builds the capsule for `to`; returns the built capsule and ext (nil plus the refusal)
    local function trade(cap, by, to, kind)
        local ext, detail = Trade.escrow(cap, by, "market", "L-1")
        if not ext then return nil, detail end
        local fresh = item()
        Trade.rebuilt(ext, fresh, to, { kind = kind or "market", ref = "L-1" })
        return fresh, ext
    end
    local function hist(id) return #Store.read(id).history end
    local function stampOf(it) return it:getModData().MinidoracatPackThrowTrade end
    -- the witness's owner in a record (snap.parts[id].modData)
    local function ownerIn(snap)
        for _, ps in pairs(snap.parts or {}) do
            local w = type(ps.modData) == "table" and ps.modData[WK]
            if w then return w.owner end
        end
    end
    local function owner(id) return ownerIn(Store.read(id)) end
    local function lastNote(id, ev)
        local h = Store.read(id).history
        for i = #h, 1, -1 do if h[i].ev == (ev or "TRADED") then return h[i].note end end
    end
    quiet = true
    MinidoracatVehicleManagerAPI = vm
    -- the owner sells to a buyer: Economy may build more than once before the purchase goes through (a try)
    local cap = capsule()
    local id = cap.id
    local fresh = trade(cap, seller, buyer)
    local listed = Store.read(id).escrow
    local transfersBefore = count("transfer:")
    Guard.check(buyer, fresh)
    Guard.check(buyer, fresh)
    local sold = { owner = owner(id), note = lastNote(id), escrow = Store.read(id).escrow, transfers = count("transfer:"),
        msg = msgs[1], nmsg = #msgs, call = calls[#calls] }
    local resell = { Trade.check(fresh, buyer) }
    local sellerAgain = select(2, Trade.check(fresh, seller))
    -- not the owner / VM says no / VM errors
    local notOwner = select(2, trade(capsule(), other, buyer))
    local nobody = Store.read(nextItemId).escrow
    cap = capsule()
    opts.blocked = "QUARANTINED"
    local blocked = select(2, Trade.check(cap, seller))
    opts.blocked, opts.checkThrows = nil, true
    local checkErr = select(2, Trade.check(cap, seller))
    -- cancelled: back to the seller
    cap = capsule()
    fresh = trade(cap, seller, seller, "return")
    Guard.check(seller, fresh)
    local back = { note = lastNote(cap.id), owner = owner(cap.id), nmsg = #msgs }
    -- the buyer has no slot left
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    opts.full = true
    Guard.check(buyer, fresh)
    local full = { note = lastNote(cap.id), owner = owner(cap.id), msg = msgs[1] }
    -- others see it first (a copy left with the seller after a rollback, someone else): that ends the trade, the claim
    -- waits for the capsule Economy delivered to the buyer
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    Guard.check(seller, cap, false)
    Guard.check(other, cap, false)
    local early2 = { owner = owner(cap.id), transfers = count("transfer:"), nmsg = #msgs, escrow = Store.read(cap.id).escrow }
    Guard.check(buyer, fresh, false)
    local waited = { owner = owner(cap.id), call = calls[#calls], msg = msgs[1], note = lastNote(cap.id, "VM_HANDOFF") }
    -- an admin restores a record whose trade a copy ended: not held up as IN_TRADE (no spot given: BAD_SPOT/BLOCKED)
    cap = capsule()
    trade(cap, seller, buyer)
    Guard.check(seller, cap, false)
    local copySeen = Admin.restore(admin, cap.id, nil, nil, nil, nil, nil, nil)
    -- the buyer offers it again before Guard saw it: the claim moves first, then goes along with the new listing
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    local again = trade(fresh, buyer, other)
    local relist = { transfers = count("transfer:"), vm = Store.read(cap.id).escrow.vm, owner = owner(cap.id) }
    Guard.check(other, again)
    relist.after, relist.transfers2 = owner(cap.id), count("transfer:")
    -- VM errors while moving it: the trade ends, the claim is tried again when the buyer unpacks
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    opts.throws = true
    Guard.check(buyer, fresh)
    local moveErr = { note = lastNote(cap.id), owner = owner(cap.id), msg = msgs[1], escrow = Store.read(cap.id).escrow }
    opts.throws = false
    local spawnOwner
    M.Unpack.spawn = function(snap)
        spawnOwner = ownerIn(snap)
        return nil, "NO_ROOM"
    end
    M.Unpack.unpack(buyer, fresh, nil, "N")
    moveErr.retryOwner, moveErr.retryNote, moveErr.spawnOwner = owner(cap.id), lastNote(cap.id, "VM_HANDOFF"), spawnOwner
    -- VM not ready: the same, tried again when the buyer offers it
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    opts.notReady = true
    Guard.check(buyer, fresh)
    local notReady = { note = lastNote(cap.id), vm = Store.read(cap.id).escrow.vm }
    opts.notReady = false
    notReady.ok = Trade.check(fresh, buyer)
    notReady.owner = owner(cap.id)
    -- the record cannot be written after VM moved the claim: Guard stops short, no listing, no unpack until the new
    -- witness is in the record as it is by then (another write meanwhile stays); VM is not asked again
    cap = capsule(true, { sealed = { 4242 } })
    fresh = trade(cap, seller, buyer)
    local gates = { open = 0, claim = 0 }
    local savedOpen, savedClaim = M.Rules.cargoOpen, Store.claim
    M.Rules.cargoOpen = function() gates.open = gates.open + 1 return false end
    Store.claim = function(...) gates.claim = gates.claim + 1 return savedClaim(...) end
    dropWrites = true
    Guard.check(buyer, fresh, false)
    Guard.check(buyer, fresh, false)
    local unsaved = { claim = claim.owner, owner = owner(cap.id), nmsg = #msgs, check = select(2, Trade.check(fresh, buyer)),
        unpack = M.Unpack.unpack(buyer, fresh, nil, "N").why }
    dropWrites = false
    M.Rules.cargoOpen, Store.claim = savedOpen, savedClaim
    local meanwhile = Store.read(cap.id)
    meanwhile.sealed, meanwhile.keep = {}, "newer"
    Store.write(cap.id, meanwhile)
    Guard.check(buyer, fresh, false)
    unsaved.after, unsaved.note, unsaved.transfers, unsaved.msg = owner(cap.id), lastNote(cap.id), count("transfer:"), msgs[1]
    unsaved.keep, unsaved.escrow = Store.read(cap.id).keep, Store.read(cap.id).escrow
    -- the same buyer gets a new copy back (listed again, cancelled) and still has the older one: only the new one counts
    cap = capsule()
    local f1 = trade(cap, seller, buyer)
    Guard.check(buyer, f1, false)
    local f2 = trade(f1, buyer, buyer, "return")
    local seq = { n0 = count("transfer:") }
    Guard.check(buyer, f1, false)
    seq.old = count("transfer:")
    Guard.check(buyer, f2, false)
    seq.new, seq.note, seq.built = count("transfer:"), lastNote(cap.id, "VM_HANDOFF"), Store.read(cap.id).built
    -- Economy's last build was a try for someone who never paid: their copies (no stamp, an older stamp) move nothing
    cap = capsule()
    local paid, ext = trade(cap, seller, buyer)
    Trade.rebuilt(ext, item(), other, { kind = "market", ref = "L-1" }) -- Economy drops this item
    local bare, older = item(), item()
    bare:setID(cap.id)
    older:setID(cap.id)
    older:getModData().MinidoracatPackThrowTrade = stampOf(paid)
    local try = { n0 = count("transfer:") }
    Guard.check(other, bare, false)
    Guard.check(other, older, false)
    try.check = select(2, Trade.check(older, other))
    M.Unpack.spawn = function() return nil, "NO_ROOM" end
    M.Unpack.unpack(other, older, nil, "N")
    try.n = count("transfer:")
    -- the record cannot take the stamp: rebuilt raises (Economy keeps the letter) and leaves the item alone; a later
    -- build stamps over whatever stamp the item came with
    cap = capsule()
    local ext4 = Trade.escrow(cap, seller, "market", "L-1")
    local it4 = item()
    dropWrites = true
    local okBuild = pcall(Trade.rebuilt, ext4, it4, buyer, { kind = "market", ref = "L-1" })
    dropWrites = false
    local noStamp = { ok = okBuild, id = it4:getID() ~= cap.id, stamp = stampOf(it4), unq = it4.inv.unqueued }
    local it5 = item()
    it5:getModData().MinidoracatPackThrowTrade = "old"
    Trade.rebuilt(ext4, it5, buyer, { kind = "market", ref = "L-1" })
    noStamp.stamped = stampOf(it5) == Store.read(cap.id).escrow.last.n and stampOf(it5) ~= "old"
    Guard.check(buyer, it5, false)
    noStamp.owner = owner(cap.id)
    -- on the ground next to the buyer: ends the trade, moves nothing; in their inventory: moves once
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    local savedCell = getCell
    local floor = { getX = function() return 100 end, getY = function() return 200 end, getZ = function() return 0 end }
    local onFloor = { getItem = function() return fresh end, getSquare = function() return floor end,
        getWorldObjectIndex = function() return 0 end }
    function floor:getWorldObjects() return javaList({ onFloor }) end
    function fresh:getWorldItem() return self.container == nil and onFloor or nil end
    getCell = function()
        return { getGridSquare = function(_, x, y) return x == 100 and y == 200 and floor or nil end }
    end
    guardPass(buyer)
    local ground = { transfers = count("transfer:"), escrow = Store.read(cap.id).escrow }
    floor = { getWorldObjects = function() return javaList({}) end }
    buyer.inv:AddItem(fresh)
    guardPass(buyer)
    guardPass(buyer)
    ground.after, ground.owner = count("transfer:"), owner(cap.id)
    buyer.inv:Remove(fresh)
    getCell = savedCell
    -- VM keeps saying not ready: the buyer is told once; until VM moves the claim nobody unpacks or offers the
    -- capsule, and asking again writes nothing and says nothing
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    opts.notReady = true
    Guard.check(buyer, fresh, false)
    local wait = { vm = Store.read(cap.id).escrow.vm, nmsg = #msgs, msg = msgs[1], h = hist(cap.id), n0 = count("transfer:") }
    Guard.check(buyer, fresh, false)
    Guard.check(buyer, fresh, false)
    wait.guardCalls = count("transfer:") - wait.n0
    wait.c1 = select(2, Trade.check(fresh, buyer))
    wait.c2 = select(2, Trade.check(fresh, buyer))
    wait.h2, wait.nmsg2 = hist(cap.id), #msgs
    local claims, spawns = 0, 0
    Store.claim = function(...) claims = claims + 1 return savedClaim(...) end
    M.Unpack.spawn = function(snap)
        spawns, spawnOwner = spawns + 1, ownerIn(snap)
        return nil, "NO_ROOM"
    end
    local n1 = count("transfer:")
    wait.unpack = M.Unpack.unpack(buyer, fresh, nil, "N").why
    local n2 = count("transfer:")
    wait.again = n2 - n1
    wait.otherUnpack = M.Unpack.unpack(other, fresh, nil, "N").why
    wait.otherCalls = count("transfer:") - n2
    wait.sellerCheck = select(2, Trade.check(cap, seller))
    wait.claims, wait.spawns, wait.escrow = claims, spawns, type(Store.read(cap.id).escrow) == "table"
    opts.notReady = false
    spawnOwner = nil
    wait.done = M.Unpack.unpack(buyer, fresh, nil, "N").why
    wait.spawnOwner = spawnOwner
    Store.claim = savedClaim
    -- VM moves it on a retry and that write fails: the new witness goes in first next time, also when an admin restores
    local function stage2()
        local c = capsule()
        local f = trade(c, seller, buyer)
        opts.notReady = true
        Guard.check(buyer, f, false)
        opts.notReady = false
        dropWrites = true
        local why = M.Unpack.unpack(buyer, f, nil, "N").why
        dropWrites = false
        return c, f, why
    end
    local c8, f8, why8 = stage2()
    local s8 = { why = why8, vm = Store.read(c8.id).escrow.vm, n0 = count("transfer:") }
    Guard.check(buyer, f8, false)
    s8.owner, s8.vm2, s8.n = owner(c8.id), Store.read(c8.id).escrow.vm, count("transfer:")
    local c9, f9 = stage2()
    local savedCars, spawned = loadedCars, nil
    loadedCars, loadedSquares["1,2"] = {}, {}
    M.Unpack.spawn = function(snap)
        spawned = ownerIn(snap)
        local sq = { getX = function() return 1 end, getY = function() return 2 end, getZ = function() return 0 end }
        return { getSquare = function() return sq end, getSqlId = function() return 98 end, getId = function() return 6 end }, {}
    end
    local r9 = Admin.restore(admin, c9.id, 1, 2, 0, nil, nil, nil)
    local s9 = { ok = r9.ok, why = r9.why, spawned = spawned, state = Store.read(c9.id).state }
    s9.landed = Trade.landed(f9, buyer, nil)
    s9.after = Store.read(c9.id).state
    loadedCars, loadedSquares["1,2"] = savedCars, nil
    -- VM gone by the time the buyer has it: nobody can move the claim, the trade just ends; a VM without
    -- transferStored cannot move it either, and the capsule waits
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    MinidoracatVehicleManagerAPI = nil
    Guard.check(buyer, fresh, false)
    local gone = { note = lastNote(cap.id), vm = Store.read(cap.id).escrow.vm, nmsg = #msgs }
    M.Unpack.spawn = function() return nil, "NO_ROOM" end
    gone.unpack = M.Unpack.unpack(buyer, fresh, nil, "N").why
    MinidoracatVehicleManagerAPI = vm
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    MinidoracatVehicleManagerAPI = { canTransferStored = vm.canTransferStored }
    Guard.check(buyer, fresh, false)
    local noApi = { note = lastNote(cap.id), vm = Store.read(cap.id).escrow.vm }
    noApi.unpack = M.Unpack.unpack(buyer, fresh, nil, "N").why
    MinidoracatVehicleManagerAPI = vm
    M.Unpack.spawn = function(snap)
        spawnOwner = ownerIn(snap)
        return nil, "NO_ROOM"
    end
    -- the first look by someone the claim does not move to (a copy, someone else, the buyer's own from the ground)
    -- just ends the trade: nothing is held up
    local look = {}
    cap = capsule()
    trade(cap, seller, buyer)
    look.copy = Trade.landed(cap, seller, nil)
    cap = capsule()
    trade(cap, seller, buyer)
    look.inv = Trade.landed(cap, other, "inv")
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    look.ground = Trade.landed(fresh, buyer, "ground")
    cap = capsule()
    trade(cap, seller, buyer)
    look.unpack = M.Unpack.unpack(other, cap, nil, "N").why
    cap = capsule()
    trade(cap, seller, buyer)
    look.check = Trade.check(cap, seller)
    -- back with the seller while VM is not ready: they own it already, nothing waits
    cap = capsule()
    local f0 = trade(cap, seller, seller, "return")
    opts.notReady = true
    Guard.check(seller, f0, false)
    local back2 = { vm = Store.read(cap.id).escrow.vm, nmsg = #msgs, note = lastNote(cap.id) }
    back2.unpack = M.Unpack.unpack(seller, f0, nil, "N").why
    opts.notReady = false
    -- unpacked before Guard saw it: the claim moves before the car comes back (the spawn fails here, the record stays)
    cap = capsule()
    fresh = trade(cap, seller, buyer)
    spawnOwner = nil
    local unpacked = M.Unpack.unpack(buyer, fresh, nil, "N")
    local early = { owner = owner(cap.id), note = lastNote(cap.id), state = Store.read(cap.id).state }
    -- a car nobody claimed, and an animal: no claim goes along
    cap = capsule(false)
    fresh = trade(cap, seller, buyer)
    local plainVm = Store.read(cap.id).escrow.vm
    Guard.check(buyer, fresh)
    local plain = { transfers = count("transfer:"), note = lastNote(cap.id) }
    cap = capsule(true, { kind = "animal", animal = { type = "cow" } })
    local animalOk = Trade.check(cap, other)
    local animalCalls = #calls
    -- a Vehicle Manager without these calls (only canTrackKeyId, or older), and none at all
    local oldSeen
    MinidoracatVehicleManagerAPI = { canTrackKeyId = function(p, keyId, script)
        oldSeen = p:getUsername() .. ":" .. tostring(keyId) .. ":" .. tostring(script)
        return true, "OWNER"
    end }
    cap = capsule()
    local oldClaimed = select(2, Trade.check(cap, seller))
    MinidoracatVehicleManagerAPI.canTrackKeyId = function() return true, "UNCLAIMED" end
    local oldFree = Trade.check(cap, seller)
    MinidoracatVehicleManagerAPI.canTrackKeyId = function() error("boom") end
    local oldErr = select(2, Trade.check(cap, seller))
    MinidoracatVehicleManagerAPI = {}
    local older = select(2, Trade.check(capsule(false), seller))
    MinidoracatVehicleManagerAPI = nil
    fresh = trade(cap, seller, buyer)
    local noVm = Store.read(cap.id).escrow.vm
    Guard.check(buyer, fresh)
    local noVmNote = lastNote(cap.id)
    quiet = false
    check(listed.vm == true and transfersBefore == 0,
        "車主上架：紀錄記下綁定要跟著走（escrow.vm）；Economy 做好膠囊（可能只是試買）時不轉")
    check(sold.owner == "buyer" and sold.transfers == 1 and sold.call == "transfer:buyer:" .. M.MOD_ID
        and sold.escrow.vm == nil and sold.note == "vm=TRANSFERRED",
        "膠囊落到買家身上（Guard 看到）：綁定只轉一次給買家，新見證寫進紀錄，TRADED 記 vm=TRANSFERRED")
    check(sold.nmsg == 1 and sold.msg.to == "buyer" and sold.msg.cmd == "vmHandoff" and sold.msg.args.result == "TRANSFERRED"
        and sold.msg.args.script == "Base.PickUpTruck", "買家收到一則通知（vmHandoff TRANSFERRED）")
    check(resell[1] == true and resell[3] == true and sellerAgain.code == "VM_OWNER",
        "轉過去之後買家是車主、可以再上架；原車主不行（VM_OWNER）")
    check(notOwner.code == "VM_OWNER" and nobody == nil, "不是車主上架 -> VM_OWNER，紀錄不記交易")
    check(blocked.code == "VM_BLOCKED" and blocked.why == "QUARANTINED" and checkErr.code == "VM_BLOCKED"
        and checkErr.why == "ERROR", "VM 不放行（隔離中）或檢查出錯 -> VM_BLOCKED 帶原因")
    check(back.note == "vm=SAME_OWNER" and back.owner == "seller" and back.nmsg == 0,
        "取消退回賣家：綁定不動（SAME_OWNER），不通知")
    check(full.note == "vm=RELEASED QUOTA_EXCEEDED" and full.owner == nil and full.msg.to == "buyer"
        and full.msg.args.result == "RELEASED" and full.msg.args.why == "QUOTA_EXCEEDED",
        "買家名額滿：綁定解除、見證清掉，通知買家原因")
    check(early2.owner == "seller" and early2.transfers == 0 and early2.nmsg == 0 and early2.escrow.active == nil
        and early2.escrow.vm == true and waited.owner == "buyer" and waited.call == "transfer:buyer:" .. M.MOD_ID
        and waited.msg.to == "buyer" and waited.note == "vm=TRANSFERRED",
        "賣家身上的舊副本、別人先看到：交易結束但綁定不轉；買家拿到 Economy 交付的那顆才轉給買家")
    check(copySeen.ok == false and copySeen.why ~= "IN_TRADE",
        "舊副本結束交易後，管理員補回不會卡在 IN_TRADE（" .. tostring(copySeen.why) .. "）")
    check(relist.transfers == 1 and relist.vm == true and relist.owner == "buyer" and relist.after == "other"
        and relist.transfers2 == 2, "買家在 Guard 之前就再上架：先轉給買家，新上架照樣帶綁定，賣出後轉給下一個買家")
    check(moveErr.note == "vm=KEPT ERROR" and moveErr.owner == "seller" and moveErr.escrow.active == nil
        and moveErr.escrow.vm == "buyer" and moveErr.msg.to == "buyer" and moveErr.msg.args.result == "KEPT"
        and moveErr.retryOwner == "buyer" and moveErr.retryNote == "vm=TRANSFERRED" and moveErr.spawnOwner == "buyer",
        "VM 轉移時出錯：交易結束、通知買家，綁定先留在賣家（escrow.vm 記買家）；買家展開時再轉一次，生車時已是買家的見證")
    check(notReady.note == "vm=KEPT NOT_READY" and notReady.vm == "buyer" and notReady.ok == true and notReady.owner == "buyer",
        "VM 還沒就緒：escrow.vm 記買家，買家再上架時轉過去")
    check(unsaved.claim == "buyer" and unsaved.owner == "seller" and unsaved.nmsg == 0 and unsaved.check.code == "OTHER"
        and unsaved.unpack == "WRITE_FAILED" and gates.open == 0 and gates.claim == 0 and unsaved.after == "buyer"
        and unsaved.note == "vm=TRANSFERRED" and unsaved.transfers == 1 and unsaved.msg.to == "buyer"
        and unsaved.keep == "newer" and unsaved.escrow.vm == nil and unsaved.escrow.active == nil,
        "VM 轉過去後紀錄寫不進去：不通知、Guard 停在貨物檢查前、不能上架（OTHER）、展開不碰 Store.claim；之後把新見證寫進當時的紀錄（期間別的寫入留著），不再問 VM，才通知買家")
    check(seq.old == seq.n0 and seq.new == seq.n0 + 1 and seq.note == "vm=SAME_OWNER" and seq.built == 2,
        "同一人再上架又取消、手上還有舊章的副本：舊的只結束交易不轉，新的那顆才算（SAME_OWNER）；建造次數不因重新上架歸零")
    check(try.n == try.n0 and try.check.code == "VM_OWNER",
        "Economy 最後一次只是試買給 other：other 手上的副本（沒章、舊章）被看到、上架、展開都不轉")
    check(noStamp.ok == false and noStamp.id and noStamp.stamp == nil and noStamp.unq and noStamp.stamped
        and noStamp.owner == "buyer",
        "紀錄寫不進交付章：rebuilt 拋錯（Economy 不交付）、物品沒被改、貨物移出更新清單；下一次重建蓋掉物品原本的章，照常轉")
    check(ground.transfers == 0 and ground.escrow.active == nil and ground.escrow.vm == true and ground.after == 1
        and ground.owner == "buyer", "買家腳邊地上的那顆：交易結束、不轉；放進背包後 Guard 才轉，只轉一次")
    check(wait.vm == "buyer" and wait.nmsg == 1 and wait.msg.args.result == "KEPT" and wait.msg.args.why == "NOT_READY"
        and wait.guardCalls == 0 and wait.c1.code == "VM_BLOCKED" and wait.c1.why == "NOT_READY"
        and wait.c2.code == "VM_BLOCKED" and wait.h2 == wait.h and wait.nmsg2 == 1,
        "VM 一直沒就緒：買家只收到一次通知；Guard 不重試，上架時重試但不寫紀錄、不再通知")
    check(wait.unpack == "VM_WAIT" and wait.again == 1 and wait.otherUnpack == "VM_WAIT" and wait.otherCalls == 0
        and wait.sellerCheck.code == "VM_OWNER" and wait.claims == 0 and wait.spawns == 0 and wait.escrow
        and wait.done == "NO_ROOM" and wait.spawnOwner == "buyer",
        "轉好之前：買家展開（重問 VM）、別人展開（不問 VM）都回 VM_WAIT，賣家的副本不能上架；VM 好了買家展開才轉，生車是買家的見證")
    check(s8.why == "WRITE_FAILED" and s8.vm == "buyer" and s8.owner == "buyer" and s8.vm2 == nil and s8.n == s8.n0,
        "重試時才轉成、寫入失敗：Guard 下一輪寫進新見證，不再問 VM")
    check(s9.ok == true and s9.spawned == "buyer" and s9.state == "RESTORED" and s9.landed == true and s9.after == "RESTORED",
        "同上，管理員先補回：補回前先寫進新見證，生車是買家的見證；之後不會被改回 PACKED（" .. tostring(s9.why) .. "）")
    check(gone.note == "vm=KEPT NO_VM" and gone.vm == nil and gone.nmsg == 0 and gone.unpack == "NO_ROOM"
        and noApi.note == "vm=KEPT NO_API" and noApi.vm == "buyer" and noApi.unpack == "VM_WAIT",
        "交付時 VM 已移除：交易照常結束、不擋展開；VM 沒有 transferStored：記下買家等著，不能展開")
    check(look.copy == true and look.inv == true and look.ground == true and look.unpack == "NO_ROOM" and look.check == true,
        "別人第一次看到（舊副本、別人身上、買家腳邊地上）：只結束交易，不擋展開、不擋上架")
    check(back2.vm == nil and back2.nmsg == 0 and back2.note == "vm=KEPT NOT_READY" and back2.unpack == "NO_ROOM",
        "退回賣家時 VM 沒就緒：賣家本來就是車主，不鎖膠囊、不通知")
    check(unpacked.ok == false and spawnOwner == "buyer" and early.owner == "buyer" and early.note == "vm=TRANSFERRED"
        and early.state == "PACKED", "Guard 還沒看到就展開：先結束交易、轉綁定，生車時已是買家的見證")
    check(plainVm == nil and plain.transfers == 0 and plain.note == nil, "沒綁定的車：不記 escrow.vm，落地不呼叫轉移")
    check(animalOk == true and animalCalls == 0, "動物紀錄不問 VM")
    check(oldClaimed.code == "VM_OLD" and oldSeen == "seller:77:Base.PickUpTruck" and oldFree == true
        and oldErr.code == "VM_OLD" and older.code == "VM_OLD",
        "舊版 VM：只有 canTrackKeyId 時綁定的車擋上架（VM_OLD）、沒綁定的放行、出錯也擋；更舊的一律擋")
    check(noVm == nil and noVmNote == nil, "沒裝 VM：照舊交易，不記 escrow.vm")
    M.Play.send, M.Unpack.spawn = saved.send, saved.spawn
    MinidoracatVehicleManagerAPI, MinidoracatEconomy = nil, nil
end)() end

print("CargoWeight：關掉時新收的車，貨物原物件放進膠囊的貨物倉（膠囊只算本身重量）；展開、Guard、清空、Economy 交易都認得；開著照舊")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    require "MinidoracatPackThrow/Pack"
    local S, Pack, R = M.Snapshot, M.Pack, M.Rules
    local saved = { whyNot = Pack.whyNot, capture = S.capture, fx = M.Fx.broadcast, sv = SandboxVars }
    Pack.whyNot = function() return nil end
    M.Fx.broadcast = function() end
    -- a truck with a bed and a glove box; loaded: water and a school bag (pencil inside) in the bed, a lighter in the box
    local function truck(loaded)
        local v = { parts = {} }
        for _, id in ipairs({ "TruckBed", "GloveBox" }) do
            local p = { id = id, inv = newContainer(nil) }
            function p:getId() return self.id end
            function p:getItemContainer() return self.inv end
            v.parts[#v.parts + 1] = p
        end
        local sq = { getX = function() return 10 end, getY = function() return 20 end, getZ = function() return 0 end }
        function sq:AddWorldInventoryItem(it) v.dropped = it; return it end
        function v:getSquare() return sq end
        function v:getSqlId() return 9 end
        function v:getPartCount() return #self.parts end
        function v:getPartByIndex(i) return self.parts[i + 1] end
        function v:getPartById(id) for _, p in ipairs(self.parts) do if p.id == id then return p end end end
        function v:getCurrentKey() return nil end
        function v:permanentlyRemove() self.removed = true end
        function v:exit() end -- exit(nil): saves the car
        if loaded then
            local c = { water = newItem("Base.WaterBottle"), bag = newItem("Base.Bag_Schoolbag", true),
                pencil = newItem("Base.Pencil"), lighter = newItem("Base.Lighter") }
            v.parts[1].inv:AddItem(c.water)
            v.parts[1].inv:AddItem(c.bag)
            c.bag.inv:AddItem(c.pencil)
            v.parts[2].inv:AddItem(c.lighter)
            v.cargo = c
        end
        return v
    end
    -- the cargo fields of Snapshot.capture (nothing else of the record is read here)
    S.capture = function(v)
        local snap = { script = "Base.PickUpTruck", parts = {}, cargo = {}, manifest = {}, sealed = {}, skipped = {} }
        for _, p in ipairs(v.parts) do
            for _, it in ipairs(p.inv.list) do
                snap.cargo[it.id] = p.id
                snap.manifest[it.type] = (snap.manifest[it.type] or 0) + 1
                snap.sealed[#snap.sealed + 1] = it.id
                for _, kid in ipairs(it.inv and it.inv.list or {}) do snap.sealed[#snap.sealed + 1] = kid.id end
            end
        end
        return snap
    end
    local packer = newPlayer("packer", false)
    local function pack(light)
        SandboxVars = light and { MinidoracatPackThrow = { CargoWeight = false } } or nil
        local v = truck(true)
        local res = Pack.pack(packer, v, {})
        return v.dropped, Store.read(res.capsuleId), v.cargo, res
    end
    quiet = true
    SandboxVars = nil
    local onByDefault = R.cargoWeighs()
    local heavy, heavySnap, _, heavyRes = pack(false)
    local light, lightSnap, c, lightRes = pack(true)
    local off = not R.cargoWeighs()
    local clean = #light.store.offers == 3
    for _, o in ipairs(light.store.offers) do clean = clean and o.force == true and o.sync == false and not o.inContainer end
    local fresh = truck(false)
    local packedLight = lightSnap.light == true and #light.inv.list == 0 and #light.store.list == 3
        and c.water.container == nil and c.pencil.container == c.bag.inv
    local back = S.restoreCargo(light, fresh, lightSnap)
    local bed, box = fresh.parts[1].inv.list, fresh.parts[2].inv.list
    quiet = false
    check(onByDefault and off, "Rules.cargoWeighs：預設算重量，沙盒 CargoWeight=false 才不算")
    check(heavyRes.ok and #heavy.inv.list == 3 and #heavy.store.list == 0 and heavySnap.light == nil,
        "開著（預設）：貨物照舊放進膠囊容器，紀錄沒有 light")
    check(lightRes.ok and packedLight,
        "關掉：三件貨物進貨物倉（背包連同鉛筆），膠囊容器是空的（引擎只算容器的重量），紀錄記 light")
    check(clean, "放進貨物倉前先從容器移除、不同步（force、sync=false：不會逐件送移除封包，混裝的清單也不走 saveSync）")
    check(back.home == 3 and back.other == 0 and back.ground == 0 and #light.store.list == 0
        and bed[#bed - 1] == c.water and bed[#bed] == c.bag and box[1] == c.lighter,
        "展開：貨物倉的貨物回到原本的車上位置（車斗：水瓶、背包；置物箱：打火機），貨物倉清空")

    quiet = true
    local keyed, ignition = truck(false), newContainer(nil)
    local carKey = ignition:AddItem(newItem("Base.CarKey"))
    function keyed:getCurrentKey() return ignition.list[1] end
    local keyRes = Pack.pack(packer, keyed, {})
    quiet = false
    check(keyRes.ok and keyed.removed and carKey.container == ignition and packer.inv:getCountTypeRecurse("Base.CarKey") == 0,
        "收車：點火開關上的鑰匙留在車上、跟著車走，不放進收車的人背包")

    -- Guard: the store counts as inside (no CARGO_LOCK; no CARGO_TAKEN with taking out allowed); clearing lists it
    quiet = true
    local g, gSnap = pack(true)
    local gid = g.id
    Store.settle(gid)
    packer.inv:AddItem(g)
    guardPass(packer)
    SandboxVars.MinidoracatPackThrow.AllowCargoTakeOut = true
    guardPass(packer)
    local evs = {}
    for _, e in ipairs(Store.read(gid).history) do evs[#evs + 1] = e.ev end
    local afterTake = Store.read(gid)
    local void = Store.read(gid)
    void.state = "VOID"
    Store.write(gid, void)
    guardPass(packer)
    local h = Store.read(gid).history
    quiet = false
    check(table.concat(evs, ","):find("CARGO", 1, true) == nil and #g.store.list == 3 and #afterTake.sealed == #gSnap.sealed,
        "Guard：貨物倉裡的貨物算在膠囊裡，不放回也不當成拿走（拿出模式開著也一樣，紀錄不變）：" .. table.concat(evs, ","))
    check(packer.inv:getItemWithIDRecursiv(gid) == nil and h[#h].ev == "CLEARED" and h[#h].items:find("Base.Pencil*1", 1, true)
        and h[#h].items:find("Base.Lighter*1", 1, true), "已作廢的輕量膠囊照樣清空，CLEARED 列出貨物倉裡的貨物：" .. tostring(h[#h].items))

    -- Economy: the cargo goes through the container for the codec and back into the store of the capsule handed over
    local eco = { API_MAJOR = 1, API_REVISION = 6, CAPABILITIES = { uniqueItemTypes = true },
        snapshotItem = function(it) return { type = it.type } end,
        rebuildItem = function(s) return instanceItem(s.type) end,
        detachParts = function() return 0 end }
    MinidoracatEconomy = { v1 = eco }
    require "MinidoracatPackThrow/Trade"
    local function listed()
        local cap = pack(true)
        Store.settle(cap.id)
        function cap:getContentsWeight() return #self.inv.list end -- the engine weighs the container only
        function cap:getScriptItem() return { getActualWeight = function() return 0.2 end } end
        return cap
    end
    quiet = true
    local t = listed()
    local ext = M.Trade.escrow(t, packer, "market", "L-7")
    local held = Store.read(t.id)
    local rebuilt = instanceItem(M.TYPES[1].loaded)
    M.Trade.rebuilt(ext, rebuilt, packer, { kind = "market", ref = "L-7" })
    local refused = listed()
    dropWrites = true -- the escrow record cannot be written: Economy keeps out, the cargo goes back into the store
    local noExt = M.Trade.escrow(refused, packer, "market", "L-8")
    dropWrites = false
    quiet = false
    check(ext and ext.weight == 0.2 and held.escrow and #held.escrow.cargo == 3 and held.escrow.cargo[2].c
        and held.escrow.cargo[2].c[1].s.type == "Base.Pencil", "Economy：輕量膠囊以本身重量上架；貨物（含背包裡的鉛筆）照樣存進紀錄")
    check(rebuilt.id == t.id and #rebuilt.inv.list == 0 and #rebuilt.store.list == 3,
        "Economy 交回的新膠囊：原編號，貨物放回貨物倉（還是只算本身重量）")
    check(noExt == nil and #refused.inv.list == 0 and #refused.store.list == 3, "交出時紀錄寫不進去：Economy 不收，貨物回到貨物倉")

    -- 16 languages: the option's label and tooltip
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local h2 = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/Sandbox.json", "rb")
        local sb = h2 and M.Json.decode(h2:read("*a")) or {}
        if h2 then h2:close() end
        for _, k in ipairs({ "Sandbox_MinidoracatPackThrow_CargoWeight", "Sandbox_MinidoracatPackThrow_CargoWeight_tooltip" }) do
            if not sb[k] then missing[#missing + 1] = lang .. ":" .. k:gsub("Sandbox_MinidoracatPackThrow_", "") end
        end
    end
    check(#missing == 0, "16 種語言都有 CargoWeight 的標籤與說明（" .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")

    MinidoracatEconomy, SandboxVars = nil, saved.sv
    Pack.whyNot, S.capture, M.Fx.broadcast = saved.whyNot, saved.capture, saved.fx
end)() end

-- ===== 介面版面：管理面板訊息依欄寬換行、詳情按鈕列放不下就換列（真框架 Text.wrap／fit，實際譯文）=====
print("UI：訊息換行不超出欄寬、行數有上限；按鈕列換列不出欄")
local function uiLayout() -- 獨立函式：主程式的 local 已接近 200 個上限
    local MUI = os.getenv("MUI_LUA_DIR") or "../MinidoracatUIFor42/MOD/MinidoracatUIFor42/Contents/mods/MinidoracatUIFor42/42/media/lua/client/MinidoracatUI/"
    local mui = io.open(MUI .. "V1.lua", "rb")
    if not mui then
        print("  SKIP  找不到框架 " .. MUI .. "（把 MinidoracatUIFor42 clone 在本 repo 同層，或設 MUI_LUA_DIR）")
        return
    end
    mui:close()
    -- 量字：每個字 7px（UTF-8 一個字元算一個字，俄文、法文重音字母不會被當成 2 個）
    local function width(s) return 7 * select(2, s:gsub("[^\128-\191]", "")) end
    UIFont = { Small = "Small", Medium = "Medium" }
    function getTextManager()
        return { MeasureStringX = function(_, _, s) return width(s) end, getFontHeight = function() return 16 end }
    end
    dofile(MUI .. "V1.lua")
    dofile(MUI .. "TextWrap.lua")
    local caps = MinidoracatUI.v1.CAPABILITIES
    caps.window, caps.controls, caps.virtualList, caps.slider = true, true, true, true -- widget 檔要遊戲 UI 類別；這裡只驗文字與排版
    caps.scrollPanel, caps.opaqueWindow = true, true
    require "MinidoracatPackThrow/UIKit"
    local Kit = M.UIKit
    check(Kit.ok and caps.textWrap == true, "UIKit 接上框架（含 Text.wrap）")
    local function ui(lang)
        local fh = assert(io.open(MEDIA .. "/shared/Translate/" .. lang .. "/UI.json", "rb"))
        local t = Json.decode(fh:read("*a"))
        fh:close()
        return t
    end
    local P = "UI_MinidoracatPackThrow_"
    local DW = 548 -- 980 寬面板的詳情欄
    local msgs = 0
    for _, lang in ipairs({ "EN", "FR", "RU" }) do
        local t = ui(lang)
        for k, s in pairs(t) do
            if k:find("^" .. P .. "Why_") or k == P .. "Restored" or k == P .. "WentTo" or k == P .. "WentToSeen" then
                msgs = msgs + 1
                for _, w in ipairs({ DW, 160 }) do
                    local lines = Kit.lines(s, w, 3)
                    local ok = #lines >= 1 and #lines <= 3
                    for _, line in ipairs(lines) do ok = ok and width(line) <= w end
                    local all = #Kit.wrap(s, w) <= 3
                    ok = ok and (all or lines[3]:sub(-3) == "...")
                    if not ok then check(false, lang .. " " .. k .. " 寬 " .. w .. " 超出或沒標省略") end
                end
                local whole = table.concat(Kit.lines(s, DW, 3), " ")
                if width(s) <= DW * 2 and whole:gsub("%s", "") ~= s:gsub("%s", "") then
                    check(false, lang .. " " .. k .. " 兩行內放得下卻少了字")
                end
            end
        end
    end
    check(msgs >= 30, "三語的拒絕原因與結果訊息都量過（" .. msgs .. " 則）")
    local items = { { width = 120 }, { width = 200 }, { width = 260 }, { width = 180 }, { width = 600 } }
    local rows = Kit.flow(items, DW, 8)
    local inside = true
    for i, it in ipairs(items) do
        if i < #items then inside = inside and it.flowX + it.width <= DW end
    end
    check(inside and rows == 3 and items[3].flowRow == 1 and items[3].flowX == 0 and items[4].flowX == 268
        and items[5].flowRow == 2 and items[5].flowX == 0, "按鈕列放不下就換到下一列、比欄還寬的自成一列（rows=" .. rows .. "）")
    local ru = ui("RU")
    local btns = {}
    for _, key in ipairs({ "GoTo", "GoSeen", "Restore", "VerdictPresent", "VerdictMissing" }) do
        btns[#btns + 1] = { width = width(ru[P .. key]) + 20 }
    end
    Kit.flow(btns, DW, 8)
    inside = true
    for _, b in ipairs(btns) do inside = inside and b.flowX + b.width <= DW end
    check(inside, "RU 五顆詳情按鈕都在詳情欄內")
end
uiLayout()

print("Types：七種膠囊與四級帕魯球的物品、模型、圖示、音效（膠囊全部不同，帕魯球用科幻款）、煙霧幀、沙盒與 12 種語言都對得上")
local function capsuleTypes() -- 獨立函式：主程式的 local 已接近 200 個上限
    local base = MEDIA .. "/.."
    local function read(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local function exists(path) return read(path) ~= nil end
    local items = read(base .. "/scripts/MinidoracatPackThrow_items.txt")
    local models = read(base .. "/scripts/MinidoracatPackThrow_models.txt")
    local sandboxTxt = read(base .. "/sandbox-options.txt")
    local sounds, used, bad = {}, {}, {}
    for name, file in read(base .. "/scripts/MinidoracatPackThrow_sounds.txt"):gmatch("sound%s+([%w_]+)%s*{[^}]-file%s*=%s*([^,%s]+)") do
        sounds[name] = file
    end
    for _, t in ipairs(M.TYPES) do
        local id, item, loaded, model = t.id, "Capsule" .. t.id, "LoadedCapsule" .. t.id, "PackThrow" .. t.id
        if t.sphere then item, loaded, model = id, "Loaded" .. id, t.icon end
        if not items:find("item " .. item .. "%s*{[^}]-Icon = " .. t.icon .. ",") then bad[#bad + 1] = id .. ".empty item" end
        if not items:find("item " .. loaded .. "%s*{[^}]-Icon = " .. t.icon .. "Loaded,") then bad[#bad + 1] = id .. ".loaded item" end
        if t.sphere and not items:find("item " .. loaded .. "%s*{[^}]-ItemType = base:container,") then
            bad[#bad + 1] = id .. ".loaded container"
        end
        for _, suffix in ipairs({ "", "Loaded", "Hand", "LoadedHand" }) do
            if not models:find("model " .. model .. suffix .. "%s*{") then bad[#bad + 1] = id .. ".model" .. suffix end
        end
        local world = t.sphere and ("WorldItems/" .. t.icon) or ("WorldItems/MinidoracatCapsule" .. id)
        for _, png in ipairs({ "textures/Item_" .. t.icon .. ".png", "textures/Item_" .. t.icon .. "Loaded.png",
            "textures/" .. world .. ".png", "textures/" .. world .. "Loaded.png" }) do
            if not exists(base .. "/" .. png) then bad[#bad + 1] = png end
        end
        for _, k in ipairs({ "throw", "pop", "pack", "button", "smoke" }) do
            if t.sphere then
                if t[k] ~= M.TYPE_BY_ID.SciFi[k] then bad[#bad + 1] = id .. "." .. k .. " not SciFi" end
            elseif k ~= "smoke" then
                local file = sounds[t[k]]
                if not (file and exists(base .. "/../" .. file)) then bad[#bad + 1] = id .. "." .. k .. "=" .. tostring(t[k]) end
                if used[t[k]] then bad[#bad + 1] = id .. "." .. k .. " shares " .. used[t[k]] end
                used[t[k]] = id .. "." .. k
            end
        end
        for i = 1, t.frames + 1 do
            local has = exists(base .. "/textures/MinidoracatPackThrow/" .. t.smoke .. i .. ".png")
            if has ~= (i <= t.frames) then bad[#bad + 1] = id .. " frame " .. i end
        end
        for _, opt in ipairs({ "Type" .. id, "Type" .. id .. "Loot" }) do
            if not sandboxTxt:find("option MinidoracatPackThrow%." .. opt .. "%s*{[^}]-page = MinidoracatPackThrowTypes") then
                bad[#bad + 1] = "sandbox " .. opt
            end
        end
    end
    if not exists(base .. "/models_X/WorldItems/MinidoracatSphere.fbx") then bad[#bad + 1] = "MinidoracatSphere.fbx" end
    local tiers = {}
    for _, t in ipairs(M.TYPES) do if t.sphere then tiers[#tiers + 1] = t.tier .. "+" .. t.bonus .. "/" .. t.rarity end end
    check(#bad == 0, "每種都有兩個物品、四個模型、四張圖；膠囊四段音效（28 段互不共用、檔案都在），帕魯球用科幻款的煙霧與音效；"
        .. "裝了動物的帕魯球是容器；煙霧幀、兩個沙盒選項（" .. table.concat(bad, ",") .. "）")
    check(table.concat(tiers, ",") == "Basic+0/8,Mega+15/4,Giga+30/2,Legend+50/1"
        and M.TYPE_BY_ID.SphereMega.empty == "MinidoracatPackThrow.SphereMega"
        and M.TYPE_BY_ID.SphereMega.loaded == "MinidoracatPackThrow.LoadedSphereMega" and M.TYPES[5].id == "SciFi",
        "帕魯球四級（等級加成／稀有度）寫死在 M.TYPES 尾端，物品 ID Sphere<等級>／LoadedSphere<等級>，膠囊的特效索引不變")
    check(not sandboxTxt:find("EffectStyle", 1, true), "沙盒不再有 EffectStyle")
    local missing = {}
    for _, lang in ipairs({ "CH", "CN", "DE", "EN", "ES", "FR", "JP", "KO", "PL", "PTBR", "RU", "TR" }) do
        local dir = MEDIA .. "/shared/Translate/" .. lang .. "/"
        local itemNames = M.Json.decode(read(dir .. "ItemName.json"))
        local sb = M.Json.decode(read(dir .. "Sandbox.json"))
        local tip = M.Json.decode(read(dir .. "Tooltip.json"))
        for _, t in ipairs(M.TYPES) do
            for _, k in ipairs({ t.empty, t.loaded }) do if not itemNames[k] then missing[#missing + 1] = lang .. ":" .. k end end
            for _, k in ipairs({ "Type" .. t.id, "Type" .. t.id .. "_tooltip", "Type" .. t.id .. "Loot", "Type" .. t.id .. "Loot_tooltip" }) do
                if not sb["Sandbox_MinidoracatPackThrow_" .. k] then missing[#missing + 1] = lang .. ":" .. k end
            end
            if not tip["Tooltip_MinidoracatPackThrow_Look_" .. t.id] then missing[#missing + 1] = lang .. ":Look_" .. t.id end
        end
        for k in pairs(sb) do if k:find("EffectStyle", 1, true) then missing[#missing + 1] = lang .. ":" .. k .. "(old)" end end
    end
    check(#missing == 0, "12 種語言都有七種的物品名、沙盒選項與效果說明，沒有舊的 EffectStyle（"
        .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")
end
capsuleTypes()

print("Animals：快照可存、寫回順序、規則、收進膠囊、展開、紀錄分 kind、管理員、Economy、16 種語言")
-- Wild catch chance (WildCaptureChance, WILD_OFF, ESCAPED, the tooltip rows), run inside animals(): live is its fake
-- animal, packer a player next to it (101.5, 201.5).
local function wildCases(live, packer)
    print("Wild：抓野生動物的成功率（WildCaptureChance、WILD_OFF、ESCAPED、提示框列）")
    local Pack, Ball = M.Pack, M.FIRST_SPHERE
    local savedRand, savedRoll = ZombRand, Rules.rollWild
    local function chance(v)
        SandboxVars = { MinidoracatPackThrow = { WildCaptureChance = v } }
        return Rules.wildChance()
    end
    check(chance(nil) == 50 and chance(0) == 0 and chance(100) == 100 and chance(150) == 100 and chance(-5) == 0
        and chance(33.7) == 33, "WildCaptureChance：預設 50，夾在 0–100、取整數")
    local function roll(c, v)
        ZombRand = function(n) return n == 100 and v or -1 end
        return Rules.rollWild(c)
    end
    check(roll(50, 49) and not roll(50, 50) and not roll(0, 0) and roll(100, 99) and roll(1, 0) and not roll(1, 1),
        "rollWild：ZombRand(100) 小於成功率才成功（0 一定失敗、100 一定成功）")
    ZombRand = savedRand

    local ground = {}
    local spot = { getX = function() return 101 end, getY = function() return 201 end, getZ = function() return 0 end,
        AddWorldInventoryItem = function(_, it) ground[#ground + 1] = it end }
    local function empty() return packer.inv:AddItem(instanceItem(Ball.empty)) end
    local rolls = {}
    local function forced(ok) Rules.rollWild = function(c) rolls[#rolls + 1] = c; return ok end end
    -- 0%: WILD_OFF on every path (menu, server, capture), nothing rolled; tame animals still go
    chance(0)
    forced(true)
    local hare, cap = live({ wild = true, square = spot }), empty()
    local off = Pack.packAnimal(packer, hare, { capsule = cap, typeId = "SphereBasic" })
    check(Rules.animalWhyNot(packer, hare) == "WILD_OFF" and Rules.packAnimalWhyNot(packer, hare, Ball) == "WILD_OFF"
        and Rules.captureWhyNot(packer, hare, true, Ball) == "WILD_OFF" and Rules.animalWhyNot(packer, live()) == nil
        and off.ok == false and off.why == "WILD_OFF" and #rolls == 0 and #hare.log == 0,
        "成功率 0：野生動物 WILD_OFF（選單、伺服器、抓取都擋，不擲骰）；家養的照收")
    -- a forced miss at 50%: ESCAPED with the chance; the animal, the capsule and the records untouched
    chance(50)
    forced(false)
    local before = { ground = #ground, empties = packer.inv:getCountTypeRecurse(Ball.empty) }
    quiet = true
    local miss = Pack.packAnimal(packer, hare, { capsule = cap, typeId = "SphereBasic" })
    quiet = false
    check(miss.ok == false and miss.why == "ESCAPED" and miss.chance == 50 and rolls[1] == 50 and #hare.log == 0
        and #ground == before.ground and packer.inv:getCountTypeRecurse(Ball.empty) == before.empties
        and packer.inv:getItemWithIDRecursiv(cap.id) == cap,
        "強制失敗：ESCAPED 帶成功率 50；動物沒被 setWild／remove，沒有紀錄、地上沒有膠囊，空膠囊沒用掉")
    -- a forced catch: packed as before and tamed
    forced(true)
    quiet = true
    local hit = Pack.packAnimal(packer, hare, { capsule = cap, typeId = "SphereBasic" })
    quiet = false
    check(hit.ok and rolls[2] == 50 and #hare.log == 1 and hare.log[1] == "remove"
        and Store.read(hit.capsuleId).animal.wild == false and packer.inv:getItemWithIDRecursiv(cap.id) == nil,
        "強制成功：照舊收好、紀錄 wild=false、空膠囊用掉；動物本身只有最後的 remove")
    -- WildCaptureFailConsumes on: the forced miss takes the capsule this pack used (consumed = true); a refusal that
    -- is not the roll (WILD_OFF here) keeps it; off (above) nothing is used up
    SandboxVars.MinidoracatPackThrow.WildCaptureFailConsumes = true
    Rules.rollWild = function() return false end
    local hare2, cap2, cap3 = live({ wild = true, square = spot }), empty(), empty()
    local before2 = #ground
    quiet = true
    local gone = Pack.packAnimal(packer, hare2, { capsule = cap2, typeId = "SphereBasic" })
    SandboxVars.MinidoracatPackThrow.WildCaptureChance = 0
    local offKept = Pack.packAnimal(packer, live({ wild = true, square = spot }), { capsule = cap3, typeId = "SphereBasic" })
    quiet = false
    check(gone.ok == false and gone.why == "ESCAPED" and gone.consumed == true and gone.chance == 50
        and packer.inv:getItemWithIDRecursiv(cap2.id) == nil and #hare2.log == 0 and #ground == before2
        and miss.consumed == nil and offKept.why == "WILD_OFF" and offKept.consumed == nil
        and packer.inv:getItemWithIDRecursiv(cap3.id) == cap3,
        "沒抓到時膠囊消失（開）：強制失敗 consumed=true、用的空膠囊從背包移除、動物不動；關著時與非擲骰的拒絕（WILD_OFF）膠囊照舊")
    packer.inv:Remove(cap3)
    -- 100% with the real roll catches on the highest die; a tame animal never rolls (a forced miss changes nothing)
    Rules.rollWild = savedRoll
    chance(100)
    ZombRand = function() return 99 end
    quiet = true
    local sure = Pack.packAnimal(packer, live({ wild = true, square = spot }), { capsule = empty(), typeId = "SphereBasic" })
    chance(50)
    forced(false)
    local tame = Pack.packAnimal(packer, live({ square = spot }), { capsule = empty(), typeId = "SphereBasic" })
    quiet = false
    check(sure.ok and tame.ok and #rolls == 2, "成功率 100：最大的骰子也成功；家養動物不擲骰（強制失敗也照收）")
    -- the record cannot be written (issue #7): the animal is exactly as it was, so the next try rolls again
    forced(true)
    local herd, cap4 = live({ wild = true, type = "rabbit", square = spot }), empty()
    dropWrites, quiet = true, true
    local lost = Pack.packAnimal(packer, herd, { capsule = cap4, typeId = "SphereBasic" })
    dropWrites = false
    local kept = herd.wild and herd.group == "herd" and herd.virtual == 7 and herd.stress == 23.5 and #herd.log == 0
        and packer.inv:getItemWithIDRecursiv(cap4.id) == cap4
    local retry = Pack.packAnimal(packer, herd, { capsule = cap4, typeId = "SphereBasic" })
    quiet = false
    check(lost.why == "WRITE_FAILED" and kept and #rolls == 4 and retry.ok and Store.read(retry.capsuleId).animal.wild == false,
        "紀錄寫不進去：野生動物還是野生、還在群裡、壓力沒變、空膠囊還在；再收一次照樣擲骰，收好後紀錄 wild=false")
    -- the record says what setWild(false) would leave: only a kind that can be domesticated comes out tame
    local wilds = {}
    quiet = true
    for i, o in ipairs({ { type = "rabbit", breed = "swamp", wild = true }, { type = "doe", breed = "whitetailed", wild = true },
        { type = "moose", breed = "northern", wild = true }, { type = "boar", breed = "razor", wild = true },
        { type = "lynx", breed = "bobcat", wild = true },
        { type = "rabbit", breed = "swamp" }, { type = "doe", breed = "whitetailed" } }) do
        o.square = spot
        local r, vanilla = Pack.packAnimal(packer, live(o), { capsule = empty(), typeId = "SphereBasic" }), live(o)
        vanilla:setWild(false)
        wilds[i] = (r.ok and tostring(Store.read(r.capsuleId).animal.wild) or "not caught: " .. tostring(r.why)) .. "/" .. tostring(vanilla.wild)
    end
    quiet = false
    wilds = table.concat(wilds, " ")
    check(wilds == "false/false true/true true/true false/false false/false false/false false/false",
        "紀錄的 wild 和原版 setWild(false) 之後一樣：野兔變家養、鹿仍是野生（MOD 把欄位寫成別的大小寫、字串也一樣；寫了兩次以後面那次為準）、"
            .. "定義表沒有這一列的照收、本來就家養的不變（" .. wilds .. "）")
    ZombRand, Rules.rollWild = savedRand, savedRoll
    SandboxVars = { MinidoracatPackThrow = {} }

    -- the option, its settings row, the tooltip rows and the strings
    local function src(path)
        local f = io.open(MEDIA .. "/" .. path, "rb")
        local s = f:read("*a")
        f:close()
        return s
    end
    local sb, panel = src("../sandbox-options.txt"), src("client/MinidoracatPackThrow/AdminPanel.lua")
    local allow, wild, keep = sb:find("option MinidoracatPackThrow.AllowAnimals", 1, true),
        sb:find("option MinidoracatPackThrow%.WildCaptureChance%s*{type = integer, min = 0, max = 100, default = 50, page = MinidoracatPackThrow,"),
        sb:find("option MinidoracatPackThrow.RecordRetentionDays", 1, true)
    local pAllow, pWild, pKeep = panel:find('key = "AllowAnimals"', 1, true),
        panel:find('{ key = "WildCaptureChance", kind = "int", min = 0, max = 100, default = 50, pct = true }', 1, true),
        panel:find('key = "RecordRetentionDays"', 1, true)
    local sGone, pGone = sb:find("option MinidoracatPackThrow%.WildCaptureFailConsumes%s*{type = boolean, default = false, page = MinidoracatPackThrow,"),
        panel:find('{ key = "WildCaptureFailConsumes", kind = "bool", default = false }', 1, true)
    check(allow and wild and keep and allow < wild and wild < keep and pAllow and pWild and pKeep and pAllow < pWild
        and pWild < pKeep, "沙盒 WildCaptureChance 整數 0–100、預設 50、主頁緊接 AllowAnimals；設定分頁同一位置、顯示成百分比")
    check(sGone and wild < sGone and sGone < keep and pGone and pWild < pGone and pGone < pKeep,
        "沙盒 WildCaptureFailConsumes 布林、預設關、緊接成功率；設定分頁同一位置（開關）")
    local sPrev, pPrev, order = sGone, pGone, true
    for _, b in ipairs({ { "WildCaptureInjuredBonus", 30 }, { "WildCaptureYoungBonus", 15 }, { "WildCaptureUnawareBonus", 20 } }) do
        local s = sb:find("option MinidoracatPackThrow%." .. b[1] .. "%s*{type = integer, min = 0, max = 100, default = " .. b[2]
            .. ", page = MinidoracatPackThrow,")
        local p = panel:find('{ key = "' .. b[1] .. '", kind = "int", min = 0, max = 100, default = ' .. b[2] .. ', pct = true }', 1, true)
        order = order and s ~= nil and p ~= nil and s > sPrev and p > pPrev
        sPrev, pPrev = s or math.huge, p or math.huge
    end
    check(order and sPrev < keep and pPrev < pKeep,
        "三個加成（受傷 30、幼崽 15、沒發現你 20）整數 0–100、主頁緊接 WildCaptureFailConsumes；設定分頁同順序、顯示成百分比")
    check(src("client/MinidoracatPackThrow/Menu.lua"):find("Notify.chanceRows(player, animal, t)", 1, true)
        and src("client/MinidoracatPackThrow/ThrowCursor.lua"):find("Notify.chanceRows(self.character, tgt.thing, M.typeOf(self.item))", 1, true),
        "動物選單與抓取游標的提示框都加成功率與加成列（Notify.chanceRows，用該等級的帕魯球）")
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local ui = Json.decode(src("shared/Translate/" .. lang .. "/IG_UI.json"))
        local box = Json.decode(src("shared/Translate/" .. lang .. "/Sandbox.json"))
        for _, k in ipairs({ "Why_ESCAPED", "WildChance", "WildChanceGone", "EscapedGone" }) do
            local s = ui["IGUI_MinidoracatPackThrow_" .. k] or ""
            if not (s:find("%1", 1, true) and s:find("%%", 1, true)) then missing[#missing + 1] = lang .. ":" .. k end
        end
        if (ui.IGUI_MinidoracatPackThrow_Why_WILD_OFF or "") == "" then missing[#missing + 1] = lang .. ":Why_WILD_OFF" end
        for _, k in ipairs({ "WildCaptureChance", "WildCaptureChance_tooltip", "WildCaptureFailConsumes",
            "WildCaptureFailConsumes_tooltip", "WildCaptureInjuredBonus", "WildCaptureInjuredBonus_tooltip",
            "WildCaptureYoungBonus", "WildCaptureYoungBonus_tooltip", "WildCaptureUnawareBonus",
            "WildCaptureUnawareBonus_tooltip" }) do
            local s = box["Sandbox_MinidoracatPackThrow_" .. k] or ""
            if s == "" or s:find("%", 1, true) then missing[#missing + 1] = lang .. ":" .. k end
        end
    end
    check(#missing == 0, "16 種語言：成功率列與掙脫原因帶 %1 與字面 %%，WILD_OFF，沙盒標籤與說明不用 % 符號（"
        .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")
end

-- A baby and its mother through spheres (issue #5), run inside animals(): live is its fake animal, packer a player next
-- to it. The fakes below do what the engine does with the link (IsoAnimal.java:552-597, 2077-2095, 3117-3130,
-- AnimalInventoryItem.java:91-121); `attach`, `mother` and `motherId` stand for its fields, hidden from Lua in the game.
function motherCases(live, packer) -- 全域：主程式的 local 已到 200 個上限
    print("Mother：幼崽的母親編號（四種收放順序、讀檔後再收、等媽媽時再收、一母兩崽、替身解除登記、寫不進紀錄、定時留編號）")
    local A, Pack, KEY = M.Animal, M.Pack, "MinidoracatPackThrowMother"
    local savedAnimal, savedItem = IsoAnimal, instanceItem
    local world, made, online, dedicated = {}, {}, {}, true -- online: AnimalInstanceManager, by online id
    local savedServer = isServer
    isServer = function() return dedicated end
    local spot = { getX = function() return 101 end, getY = function() return 201 end, getZ = function() return 0 end,
        AddWorldInventoryItem = function() end, isWaterSquare = function() return false end }
    local function setMother(self, mom)
        self.mother = mom
        mom.babies = mom.babies or {}
        for i, b in ipairs(mom.babies) do if b == self or b.id == self.id then table.remove(mom.babies, i) break end end
        mom.babies[#mom.babies + 1] = self
    end
    local function dress(a, id)
        a.id, a.md, a.attach, a.item = id, {}, 0, 0
        function a:getAnimalID() return self.id end
        function a:setAnimalID(v) self.id = v end
        function a:getMother() return self.mother end
        function a:getBabies() return self.babies and javaList(self.babies) end
        function a:getModData() return self.md end
        function a:remove()
            self.gone = true
            world[self.id] = world[self.id] ~= self and world[self.id] or nil
            online[self.oid or 1] = nil
        end
        a.setMother = setMother
        return a
    end
    local function born(id, mom)
        local a = dress(live({ square = spot }), id)
        if mom then a:setMother(mom); a.motherId = mom.id end
        world[id] = a
        return a
    end
    IsoAnimal = { new = function(cell, x, y, z, t)
        local function sink(o) return setmetatable(o, { __index = function() return function() end end }) end
        local a = dress(live({ square = spot }), -1)
        a.onSquare = cell ~= nil or x ~= 0 or y ~= 0 or z ~= 0 -- the constructor puts it there, not addToWorld
        a.oid, a.writes, a.setWild = dedicated and 100 + #made or 1, 0, nil
        a.sounds, a.held = true, true -- SoundManager's emitters and SurvivorDesc.instance, both from the constructor
        function a:getEmitter() return { unregister = function() self.sounds = false end } end
        function a:getDescriptor() return { setInstance = function(_, v) self.held = v ~= nil end } end
        if dedicated then online[a.oid] = a end
        local d, stats, vis = sink(a:getData()), sink(a:getStats()), sink(a:getAnimalVisual())
        made[#made + 1] = a
        function a:getAnimalType() return t end
        function a:getFullGenomeList() return javaList({}) end
        function a:getGeneticDisorder() return sink({ size = function() return 0 end }) end
        function a:getData() return d end
        function a:getStats() return stats end
        function a:getAnimalVisual() return vis end
        function a:copyFrom(o)
            self.copiedAfter, self.id, self.attach, self.md = self.writes, o.id, o.attach, {}
            for k, v in pairs(o.md) do self.md[k] = v end
        end
        function a:addToWorld() world[self.id] = self end
        return setmetatable(a, { __index = function(_, k)
            if k:find("^set") then return function(self) self.writes = self.writes + 1 end end
        end })
    end }
    local noItem, badItem = false, false
    instanceItem = function(t)
        if t ~= "Base.Animal" then return savedItem(t) end
        if noItem then return nil end
        return { setAnimal = function(_, a)
            if badItem then error("bad item") end
            a.item = 99
            if a.mother then a.attach = a.mother.id end
        end }
    end
    -- not on a square, in the online list, or held by the sound system or its descriptor
    local function loose(a) return not a.onSquare and not a.sounds and not a.held and online[a.oid] ~= a end
    -- the engine's tick: a baby without a mother in the world looks for the id it waits for
    local function tick()
        for _, a in pairs(world) do
            if a.attach == 0 and (not a.mother or a.mother.gone) and (a.motherId or 0) > 0 then a.attach = a.motherId end
            local mom = a.attach > 0 and world[a.attach]
            if mom then a:setMother(mom); a.attach, a.motherId = 0, mom.id end
        end
    end
    -- the world saved and loaded: links are gone, the ids and modData stay
    local function reload()
        for _, a in pairs(world) do
            if a.mother then a.attach = a.mother.id end
            a.mother, a.motherId, a.babies = nil, nil, nil
        end
    end
    local function pack(a)
        quiet = true
        local r = Pack.packAnimal(packer, a, { typeId = "SphereBasic" })
        quiet = false
        return r.ok and Json.decode(Json.encode(Store.read(r.capsuleId).animal))
    end
    local function release(s) return A.restore(s, spot, packer) end
    local function pair(id) local mom = born(id); return mom, born(id + 1, mom) end
    local function linked(id)
        tick()
        local mom, calf = world[id], world[id + 1]
        return calf ~= nil and mom ~= nil and calf.mother == mom and #mom.babies == 1 and mom.babies[1] == calf
    end
    local function again(id) release(pack(world[id])); return linked(id) end -- the mother once more

    local mom, calf = pair(100)
    release(pack(mom))
    check(linked(100) and #made == 1 and again(100), "只收母獸：外面的幼崽自己認回，放出母獸不用替身")
    mom, calf = pair(200)
    local s = pack(calf)
    made = {}
    local out = release(s)
    check(s.modData[KEY] == 200 and out.id == 201 and out.mother == nil and out.attach == 200 and out.item == 0
        and out.copiedAfter == 0 and #made == 2 and out == made[2] and out.onSquare and out.sounds and out.held
        and loose(made[1]) and online[out.oid] == out and world[200] == mom,
        "放出幼崽：紀錄帶母親編號，getMother() 是 nil、只留等待的編號；替身解除登記，寫欄位之前就抄完")
    check(linked(200) and again(200), "只收幼崽：接回；母獸再收放一次仍接著")
    mom, calf = pair(300)
    local sm, sc = pack(mom), pack(calf)
    release(sm); release(sc)
    check(linked(300) and again(300), "兩隻都收、先放母獸：接回；母獸再收放一次仍接著")
    mom, calf = pair(400)
    sm, sc = pack(mom), pack(calf)
    release(sc)
    tick()
    local waiting = world[401].mother == nil
    reload()
    release(sm)
    check(waiting and linked(400) and again(400), "兩隻都收、先放幼崽、存檔重開再放母獸：接回；母獸再收放一次仍接著")
    mom, calf = pair(500)
    sm = pack(mom)
    reload()
    sc = pack(world[501])
    release(sc)
    sc = pack(world[501]) -- caught again while it waits
    release(sc); release(sm)
    check(sm.modData[KEY] == nil and sc.modData[KEY] == 500 and linked(500),
        "收母獸、存檔重開、收幼崽（讀不到母親）、放出後等媽媽時再收一次：靠留在幼崽身上的編號接回")
    made = {}
    release(pack(born(600)))
    check(#made == 1 and world[600].attach == 0, "沒有母親的動物：不建替身、不等誰")
    mom, calf = pair(700)
    local twin = born(702, mom)
    sm = pack(mom)
    check(calf.md[KEY] == 700 and twin.md[KEY] == 700, "一母兩崽：收母獸時兩隻都留編號")
    dedicated = false
    online[1] = twin -- in SP every animal has the online id 1; a hatched chick is the one listed there
    sc = pack(calf)
    online[1] = twin
    made = {}
    release(sc)
    check(online[1] == twin and loose(made[1]), "單人：替身不碰登錄表（列在預設編號 1 的那隻還在），也不留在音效裡")
    dedicated = true
    release(sm)
    tick()
    check(world[701].mother == world[700] and twin.mother == world[700] and #world[700].babies == 2, "一母兩崽：兩隻都接回")
    mom, calf = pair(750)
    sc = pack(calf)
    made, badItem = {}, true
    local ok = pcall(release, sc)
    badItem = false
    check(not ok and #made == 1 and loose(made[1]), "替身做到一半 Lua 出錯：在建立幼崽之前就停下，場上與登錄都沒有多一隻")
    made, noItem, quiet = {}, true, true
    local plain = release(sc)
    noItem, quiet = false, false
    check(#made == 1 and plain.id == 751 and plain.attach == 0 and plain.md[KEY] == 750,
        "沒有 Base.Animal 物品：不建替身、照樣放出，編號留在幼崽身上")
    made = {}
    sc.modData[KEY] = 0
    release(sc)
    sc.modData[KEY] = true
    local odd = release(sc)
    check(#made == 2 and odd.id == 751 and odd.attach == 0, "編號是 0 或不是數字：不建替身，照樣放出")
    mom, calf = pair(800)
    dropWrites = true
    local lost = pack(mom)
    dropWrites = false
    check(lost == false and calf.md[KEY] == nil and calf.mother == mom and not mom.gone, "紀錄寫不進去：母獸與幼崽都不動")

    -- the timed check, through the event it hooks: a server and SP have it, an MP client does not
    local minute
    local function hook(client, server)
        minute, dedicated = nil, server
        local savedClient, savedEvent = isClient, rawget(Events, "EveryOneMinute")
        isClient = function() return client end
        Events.EveryOneMinute = { Add = function(fn) minute = fn end }
        loadfile(MEDIA .. "/server/MinidoracatPackThrow/Animal.lua")()
        isClient, Events.EveryOneMinute, M.Animal = savedClient, savedEvent, A
        return minute ~= nil
    end
    check(not hook(true, false) and hook(false, false) and hook(false, true), "定時留編號：單人與伺服器才掛，多人客戶端不掛")
    -- getAnimals hands out a list of its own every time, in another order (a HashSet)
    local savedCell, asked, lists = getCell, 0, 0
    local cell = { getAnimals = function()
        local list = {}
        for _, a in pairs(world) do list[#list + 1] = a end
        lists = lists + 1
        local up = lists % 2 == 0
        table.sort(list, function(a, b) if up then return a.id < b.id end return a.id > b.id end)
        return { size = function() return #list end, isEmpty = function() return #list == 0 end,
            poll = function() return table.remove(list, 1) end }
    end }
    getCell = function() return cell end
    local function only(from, pairsOf) -- a world of just these pairs; asked counts the animals looked at
        for id in pairs(world) do world[id] = nil end
        for i = 0, pairsOf - 1 do
            local m, c = pair(from + i * 2)
            for _, a in ipairs({ m, c }) do a.getMother = function(self) asked = asked + 1; return self.mother end end
        end
    end
    local function marked()
        local n = 0
        for id, a in pairs(world) do if a.md[KEY] ~= nil then n = n + (a.mother and a.md[KEY] == id - 1 and 1 or 1000) end end
        return n
    end
    local function minutes(n)
        local out = {}
        for i = 1, n do asked = 0; minute(); out[i] = asked .. "/" .. marked() end
        return table.concat(out, " ")
    end
    only(5000, 0)
    minute() -- nothing loaded yet
    only(5000, 60)
    lists = 0
    local turns = minutes(3)
    check(turns == "50/25 50/50 20/60" and lists == 1,
        "定時留編號：一次最多看 50 隻，三次看完 120 隻、只取一次清單；只記有母親的（" .. turns .. "，清單 " .. lists .. "）")
    only(6000, 60)
    minute()
    local gone = 0
    for id = 6000, 6118, 2 do -- ten pairs already looked at drive off
        if gone < 10 and world[id + 1].md[KEY] then world[id], world[id + 1], gone = nil, nil, gone + 1 end
    end
    minute(); minute()
    check(gone == 10 and marked() == 50, "看到一半有動物離開：還在的全部看過，沒有漏掉")
    only(7000, 1)
    mom, calf = world[7000], world[7001]
    local other = born(7010)
    calf:setMother(other) -- another mod's adoption; the first mother still lists it
    minute()
    sm = pack(mom)
    check(calf.md[KEY] == 7010, "換過母親的幼崽：收走前一隻母獸不蓋掉現任的編號")
    calf.md[KEY] = 7000
    check(pack(calf).modData[KEY] == 7010, "幼崽身上的編號過期：收的時候以現在的母親為準")
    only(7000, 1)
    mom, calf = world[7000], world[7001]
    minute()
    world[7000] = nil -- into the trailer: off the map, never in a sphere
    reload()
    mom.babies = nil
    sc = pack(calf)
    release(sc)
    tick()
    waiting = world[7001].mother == nil
    world[7000] = mom -- unloaded
    check(calf.mother == nil and sc.modData[KEY] == 7000 and waiting and linked(7000),
        "母獸在拖車上時存檔重開、只收沒進過球的幼崽：靠定時留的編號，母獸下車後接回")
    getCell = savedCell
    IsoAnimal, instanceItem, isServer = savedAnimal, savedItem, savedServer
end

-- An animal this server cannot build (issue #6), run inside animals(): record is a cow's, builds() counts every
-- IsoAnimal.new, which puts what it is given in the world whether it can build it or not.
function goneCases(record, admin, builds)
    print("Gone：放不出來的動物（種類或品種不存在、水上）先擋再建，紀錄與帕魯球都在")
    local Unpack, Ball = M.Unpack, M.FIRST_SPHERE
    local me = newPlayer("releaser", false)
    local ball = me.inv:AddItem(instanceItem(Ball.loaded))
    local function stored(kind, breed, mother) -- a baby (mother): its stand-in would be an IsoAnimal.new too
        local s = Json.copy(record)
        s.type, s.breed, s.modData.MinidoracatPackThrowMother = kind, breed, mother
        Store.write(ball.id, { kind = "animal", animal = s, state = "PACKED", settled = true, escrow = { last = { n = 5 } },
            history = { { t = 1, ev = "PACKED", by = "releaser", x = 10, y = 10, z = 0, animal = 4321 } } })
    end
    local function try(release)
        local before, was = builds(), Store.read(ball.id)
        quiet = true
        local ok, r = pcall(release)
        quiet = false
        local now = Store.read(ball.id)
        return (ok and tostring(r.why) or "ERROR") .. "/" .. builds() - before .. "/" .. now.state
            .. "/" .. tostring(me.inv:getItemWithIDRecursiv(ball.id) == ball) .. (diff(was, now) == nil and "/untouched" or "/written")
    end
    local function player() return try(function() return Unpack.unpack(me, ball, sq(10, 10), "E", {}) end) end
    local function restore()
        return try(function() return M.AdminCommands.handle(admin, "adminRestore", { id = ball.id, x = 12, y = 12, z = 0, dir = "E" }) end)
    end
    stored("horse", "holstein", 4320)
    local kind, kindAdmin = player(), restore()
    stored("cow", "gone", 4320)
    local breed, breedAdmin = player(), restore()
    stored("cow", "Holstein", 4320)
    local case = player()
    check(kind == "ANIMAL_MISSING/0/PACKED/true/untouched" and breed == kind and case == kind and kindAdmin == kind and breedAdmin == kind,
        "種類、品種不存在（大小寫也要一樣）：玩家放出與管理員補回都是 ANIMAL_MISSING，一隻都沒建（母親的替身也沒有），球還在，"
            .. "紀錄一個字都沒動（settled、交易資料、歷史：馬上關掉重開也不會變成待確認）（"
            .. table.concat({ kind, breed, case, kindAdmin, breedAdmin }, " ") .. "）")
    stored("horse", "holstein", 4320) -- not confirmed before a crash: that is what an admin has to look at first
    local crashed = Store.read(ball.id)
    crashed.settled = nil
    Store.write(ball.id, crashed)
    local uncertain, last = player(), Store.read(ball.id).history
    last = last[#last]
    check(uncertain == "UNCERTAIN/0/PACKED/true/written" and last.ev == "REJECTED" and last.why == "UNCERTAIN",
        "種類不存在又是當機前沒確認的球：照舊回 UNCERTAIN（記 REJECTED），交給管理員（" .. uncertain .. "）")
    stored(42, "holstein", 4320)
    local number = player()
    stored("cow", { "holstein" }, 4320)
    local list = player()
    check(number == "CORRUPT/0/PACKED/true/written" and list == number, "紀錄的種類、品種不是文字：CORRUPT，一隻都沒建（" .. number .. " " .. list .. "）")
    stored("cow", "holstein", 4320)
    sq(10, 10).water = true
    local water = player()
    sq(10, 10).water = nil
    check(water == "BLOCKED/0/PACKED/true/written", "落在水上（略過落點檢查的路徑）：BLOCKED，一隻都沒建，紀錄仍是 PACKED、球還在（" .. water .. "）")
    stored("horse", "holstein")
    local refused = player()
    AnimalDefinitions.animals.horse = { breeds = { holstein = {} } }
    local back = player()
    AnimalDefinitions.animals.horse = nil
    check(refused == kind and back == "nil/1/UNPACKED/false/written", "動物 MOD 裝回來：被拒過的同一顆球照常放出（" .. back .. "）")
end

local function animals() -- 獨立函式：主程式的 local 已接近 200 個上限
    require "MinidoracatPackThrow/Pack"
    do -- an earlier case replaced Unpack.spawn for good: put the real one back (modules hold the M.Unpack table)
        local Unpack0 = M.Unpack
        loadfile(MEDIA .. "/server/MinidoracatPackThrow/Unpack.lua")()
        Unpack0.spawn, M.Unpack = M.Unpack.spawn, Unpack0
    end
    local A, Pack, Unpack, Query, Index, AdminCommands, Trade = M.Animal, M.Pack, M.Unpack, M.Query, M.Index,
        M.AdminCommands, M.Trade
    local Ball = M.FIRST_SPHERE
    CharacterStat = { HUNGER = "HUNGER", THIRST = "THIRST" }
    -- the Lua table the engine reads its kinds from, and its lookups: exact names (AnimalDefinitions.java:830-850)
    AnimalDefinitions = { animals = { cow = { breeds = { holstein = {} } }, rabbit = { breeds = { swamp = {} } },
        doe = { breeds = { whitetailed = {} }, canBeDomesticated = false },
        moose = { breeds = { northern = {} }, CanBeDomesticated = " False " }, -- any case, as text: AnimalDefinitions.java:186-490
        -- the field twice: a game table keeps the order it was written in and the engine takes the last one
        boar = setmetatable({ breeds = { razor = {} } }, { __pairs = function()
            local i, keys = 0, { "canBeDomesticated", "CANBEDOMESTICATED" }
            return function() i = i + 1; return keys[i], i == 2 and " True " end
        end }) } }
    string.trim = string.trim or function(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end -- Kahlua: StringLib.java
    function AnimalDefinitions.getDef(kind)
        local def = AnimalDefinitions.animals[kind]
        return def and { getBreedByName = function(_, name) return def.breeds[name] end }
    end
    fakeSquare(30, 40) -- an earlier case left a bare table there; findLoadedAnimal scans around (10, 10)
    local function allele(v, r, gd)
        return { getCurrentValue = function() return v end, getTrueRatioValue = function() return r end,
            isDominant = function() return true end, isUsed = function() return false end,
            getGeneticDisorder = function() return gd end }
    end
    -- A live animal as Animal.capture, Rules.animalWhyNot and Pack.packAnimal read it.
    local function live(o)
        o = o or {}
        local d = {
            getAge = function() return 40 end, getSize = function() return 0.9 end, getWeight = function() return 512.5 end,
            canHaveMilk = function() return true end, getMilkQuantity = function() return 3.2 end,
            getMaxMilkActual = function() return 5.5 end, getWoolQuantity = function() return 0 end,
            isPregnant = function() return true end, getPregnancyTime = function() return 37 end,
            isFertilized = function() return false end, getFertilizedTime = function() return 0 end,
            getAttachedPlayer = function() return o.rope end, getAttachedTree = function() return nil end,
        }
        local a = { log = {}, wild = o.wild == true, group = o.wild and "herd" or nil, virtual = o.wild and 7 or 0, stress = 23.5,
            md = { tag = "cow", num = 42.5, flag = true, fn = function() end, [3] = "numeric key" } }
        function a:getData() return d end
        function a:getGeneticDisorder() return javaList({ "dwarf" }) end
        function a:getModData() return self.md end
        function a:getAnimalVisual() return { getSkinTexture = function() return "CowHolstein01" end } end
        function a:getAnimalType() return o.type or "cow" end
        function a:getBreed() return { getName = function() return o.breed or "holstein" end } end
        function a:isFemale() return true end
        function a:getHoursSurvived() return 960.5 end
        function a:getHealth() return o.health or 1 end
        function a:isBaby() return o.baby == true end
        function a:getMother() end
        function a:getBabies() end
        function a:isAlerted() return o.alerted ~= false end -- alerted unless a case says otherwise (no Unaware bonus)
        function a:getForwardDirectionX() return o.fx or 0 end
        function a:getForwardDirectionY() return o.fy or -1 end
        function a:getStats() return { get = function(_, k) return k == "HUNGER" and 0.31 or 0.27 end } end
        function a:getStress() return self.stress end
        function a:getCustomName() return o.name end
        function a:getAnimalID() return 4321 end
        function a:isWild() return self.wild end
        function a:setWild(b) -- IsoAnimal.java:3177-3188: group and virtual are its herd, stress is rolled again
            self.log[#self.log + 1] = "setWild:" .. tostring(b)
            if not b and (o.type == "doe" or o.type == "moose") then return end -- adef.canBeDomesticated is false
            if b then self.stress = 65 else self.group, self.virtual = nil, 0 end
            self.wild = b
        end
        function a:getAcceptanceLevel() return 66.6 end
        function a:getFullGenomeList()
            return javaList({ { getName = function() return "strength" end,
                getAllele1 = function() return allele(0.613, 0.5) end,
                getAllele2 = function() return allele(0.4, 0.377, "blind") end } })
        end
        function a:isDead() return o.dead == true end
        function a:isOnHook() return o.hook == true end
        function a:isExistInTheWorld() return o.away ~= true end
        function a:getX() return o.x or 101.5 end
        function a:getY() return 201.5 end
        function a:getZ() return 0 end
        function a:getSquare() return o.square end
        function a:getOnlineID() return 31 end
        function a:remove()
            self.log[#self.log + 1] = "remove"
            self.removedWith = o.onRemove and o.onRemove()
        end
        return a
    end
    local packer, admin = newPlayer("packer", false), newPlayer("admin", true)

    -- capture -> JSON -> back
    local snap = A.capture(live({ name = "Bessie" }), packer)
    local text = Json.encode(snap)
    local back = text and Json.decode(text)
    check(text ~= nil and back ~= nil and diff(snap, back) == nil and back.modData.fn == nil and back.modData[3] == nil
        and back.modData.num == 42.5 and back.genome.strength.a2.gd == "blind" and back.disorders[1] == "dwarf"
        and back.accept == 66.6 and back.milkMax == 5.5 and back.name == "Bessie",
        "動物快照（基因、遺傳病、只留字串 key 基本值的 modData）存成 JSON 原樣讀回（" .. tostring(text and #text) .. " bytes）")

    -- restore order: every call on the rebuilt animal, in order
    local order, full, spawned, builds = {}, false, nil, 0
    local function rec(name, own)
        return setmetatable(own or {}, { __index = function(_, k)
            return function(_, v) order[#order + 1] = name .. "." .. k .. "(" .. tostring(v) .. ")" end
        end })
    end
    -- the disorder list IsoAnimal.new leaves behind: its init rolled a random genome and listed that genome's disorders
    local initDisorders = { "fromInit" }
    local function arrayList(items)
        local l = { items = items }
        function l:clear() self.items = {} end
        function l:add(v) self.items[#self.items + 1] = v end
        function l:contains(v) for _, x in ipairs(self.items) do if x == v then return true end end return false end
        function l:size() return #self.items end
        function l:get(i) return self.items[i + 1] end
        return l
    end
    local function storing(name)
        return rec(name, { setGeneticDisorder = function(self, v)
            order[#order + 1] = name .. ".setGeneticDisorder(" .. tostring(v) .. ")"
            self.gd = v
        end })
    end
    IsoAnimal = { new = function(_, x, y, z, t, b)
        builds = builds + 1
        local a1, a2, data = storing("a1"), storing("a2"), rec("d")
        local gn = { getName = function() return "strength" end, getAllele1 = function() return a1 end,
            getAllele2 = function() return a2 end }
        local copy = {}
        for i, v in ipairs(initDisorders) do copy[i] = v end
        local dl = arrayList(copy)
        spawned = rec("an", { at = { x, y, z, t, b }, md = {}, dl = dl,
            getAnimalType = function() return not full and t or nil end,
            getFullGenomeList = function() return javaList({ gn }) end,
            getGeneticDisorder = function() return dl end,
            getData = function() return data end, getStats = function() return rec("st") end,
            getAnimalVisual = function() return rec("vis") end, getModData = function(self) return self.md end,
            setAnimalID = function(self, id) order[#order + 1] = "an.setAnimalID(" .. id .. ")"; self.id = id end,
            getAnimalID = function(self) return self.id end, getSquare = function() return sq(10, 10) end,
            getOnlineID = function() return 77 end, isDead = function() return false end })
        return spawned
    end }
    -- as vanilla (AnimalGene.java:250-259): adds a disorder both alleles of a gene carry, never removes one
    AnimalGene = { checkGeneticDisorder = function(a)
        order[#order + 1] = "AnimalGene.check"
        local list = a:getFullGenomeList()
        for i = 0, list:size() - 1 do
            local g = list:get(i)
            local gd = g:getAllele1().gd
            if gd and gd ~= "" and gd == g:getAllele2().gd and not a:getGeneticDisorder():contains(gd) then
                a:getGeneticDisorder():add(gd)
            end
        end
    end }
    local function at(s, from)
        for i = from or 1, #order do if order[i] == s then return i end end
        return math.huge
    end
    local made = A.restore(back, sq(10, 10), packer)
    local o = {
        gene = at("a1.setCurrentValue(0.613)"), check = at("AnimalGene.check"), age = at("an.setAgeDebug(40)"),
        hours = at("an.setHoursSurvived(960.5)"), size = at("d.setSize(0.9)"), weight = at("d.setWeight(512.5)"),
        wild = at("an.setWild(false)"), stress = at("an.setDebugStress(23.5)"), milkOff = at("d.setCanHaveMilk(false)"),
    }
    o.max1 = at("d.setMaxMilkActual(5.5)", o.milkOff)
    o.milk = at("d.setMilkQuantity(3.2)", o.max1)
    o.max2 = at("d.setMaxMilkActual(5.5)", o.milk)
    o.milkOn = at("d.setCanHaveMilk(true)", o.max2)
    check(made == spawned and spawned.at[4] == "cow" and spawned.at[5] == "holstein" and spawned.md.num == 42.5
        and o.gene < o.check and o.check < o.age and o.age < o.hours and o.hours < o.size and o.size < o.weight
        and o.wild < o.stress and o.milkOff < o.max1 and o.max1 < o.milk and o.milk < o.max2 and o.max2 < o.milkOn
        and o.milkOn < math.huge and order[#order] == "an.addToWorld(nil)",
        "寫回順序：基因→checkGeneticDisorder→年齡→存活時數→體型→體重；野生在壓力前；奶上限→奶量→奶上限→可擠奶；最後 addToWorld")
    full, order = true, {}
    local none, why = A.restore(back, sq(10, 10), packer)
    full = false
    check(none == nil and why == "BLOCKED" and at("an.addToWorld(nil)") == math.huge,
        "引擎自己沒建成（同編號的動物太多，IsoAnimal.new 刪掉它、沒有種類）：BLOCKED、不放進世界")
    -- genetic disorders: the released animal has exactly the stored ones, not the throwaway init genome's
    local function disordersAfter(mut)
        local s = Json.decode(text)
        mut(s)
        order = {}
        A.restore(s, sq(10, 10), packer)
        return table.concat(spawned.dl.items, ",")
    end
    local plain = disordersAfter(function() end)
    local paired = disordersAfter(function(s) s.genome.strength.a1.gd = "blind"; s.disorders = { "blind" } end)
    local oldRecord = disordersAfter(function(s) s.genome.strength.a1.gd = "blind"; s.disorders = nil end)
    initDisorders = {}
    local cleanInit = disordersAfter(function() end)
    initDisorders = { "fromInit" }
    check(plain == "dwarf" and paired == "blind" and oldRecord == "blind" and cleanInit == "dwarf",
        "遺傳病：IsoAnimal.new 隨機基因留下的病（fromInit）放出後不在，只有紀錄裡的（" .. plain .. "）；兩個等位基因同一種病的照樣在（"
            .. paired .. "）；沒有清單的舊紀錄由基因算回（" .. oldRecord .. "）")

    -- rules
    SandboxVars = { MinidoracatPackThrow = {} }
    local function why1(o2) return tostring(Rules.animalWhyNot(packer, o2 and live(o2) or nil)) end
    check(why1(nil) == "NO_ANIMAL" and why1({ dead = true }) == "NO_ANIMAL" and why1({ hook = true }) == "NO_ANIMAL"
        and why1({ away = true }) == "ANIMAL_AWAY" and why1({ rope = {} }) == "ROPE" and why1({ x = 150 }) == "TOO_FAR"
        and why1({ wild = true }) == "nil",
        "animalWhyNot：死的或掛鉤上 NO_ANIMAL、被抱著／雞舍／拖車 ANIMAL_AWAY、繩子 ROPE、太遠 TOO_FAR；野生的照樣能收")
    SandboxVars.MinidoracatPackThrow.AllowAnimals = false
    local off = why1({})
    SandboxVars.MinidoracatPackThrow = { TypeSphereBasic = false }
    local noCap = Rules.packAnimalWhyNot(packer, live(), Ball)
    packer.inv:AddItem(instanceItem(Ball.empty))
    local typeOff = Rules.packAnimalWhyNot(packer, live(), Ball)
    SandboxVars.MinidoracatPackThrow = {}
    check(off == "ANIMALS_OFF" and noCap == "NO_CAPSULE" and typeOff == "TYPE_OFF" and Rules.packAnimalWhyNot(packer, live(), Ball) == nil,
        "沙盒 AllowAnimals 關掉 ANIMALS_OFF；沒有空膠囊 NO_CAPSULE；款式停用 TYPE_OFF；都過才放行")

    -- pack: record first, capsule on the square, the animal goes last
    local ground = {}
    local spot = { getX = function() return 101 end, getY = function() return 201 end, getZ = function() return 0 end,
        AddWorldInventoryItem = function(_, it) ground[#ground + 1] = it end }
    local empty = Rules.emptyCapsule(packer, Ball)
    local cow = live({ name = "Bessie", wild = true, square = spot,
        onRemove = function() return ground[1] and Store.read(ground[1]:getID()) end })
    quiet = true
    local dead = Pack.packAnimal(packer, live({ dead = true, square = spot }), { capsule = empty, typeId = "SphereBasic" })
    local wild = live({ wild = true, square = spot })
    local broken = Store.path(Store.bucketOf(nextItemId + 1), "a")
    local saved = files[broken]
    files[broken] = "garbage"
    Store._resetForTests()
    local refused = Pack.packAnimal(packer, wild, { capsule = empty, typeId = "SphereBasic" })
    files[broken] = saved
    Store._resetForTests()
    check(refused.why == "CORRUPT" and #wild.log == 0 and #ground == 0 and packer.inv:getCountTypeRecurse(Ball.empty) == 1,
        "桶損毀時不碰動物就拒絕，不消耗球")
    dropWrites = true
    local lost = live({ square = spot })
    local failed = Pack.packAnimal(packer, lost, { capsule = empty, typeId = "SphereBasic" })
    dropWrites = false
    local afterFail = { ground = #ground, empties = packer.inv:getCountTypeRecurse(Ball.empty) }
    local savedFxB, packFx = M.Fx.broadcast, nil
    M.Fx.broadcast = function(kind, args) if kind == "pack" then packFx = args end end
    local res = Pack.packAnimal(packer, cow, { capsule = empty, typeId = "SphereBasic" })
    M.Fx.broadcast = savedFxB
    quiet = false
    check(dead.ok == false and dead.why == "NO_ANIMAL" and failed.ok == false and failed.why == "WRITE_FAILED"
        and #lost.log == 0 and afterFail.ground == 0 and afterFail.empties == 1,
        "收不了的動物不動；紀錄寫不進去：動物留在世界、空膠囊不用掉、地上沒有膠囊")
    local stored = res.ok and Store.read(res.capsuleId) or {}
    check(res.ok and res.kind == "animal" and res.type == "SphereBasic" and res.animal.name == "Bessie" and res.animal.type == "cow"
        and res.x == 101 and res.y == 201, "packAnimal 回傳和收車同一個形狀，另帶 kind 與動物名稱")
    check(stored.kind == "animal" and stored.state == "PACKED" and stored.animal.animalId == 4321 and stored.animal.wild == false
        and stored.history[1].ev == "PACKED" and stored.history[1].animal == 4321 and stored.history[1].car == nil
        and stored.script == nil, "紀錄 kind=animal、animal＝快照、PACKED 事件記動物編號不記 car")
    check(#cow.log == 1 and cow.log[1] == "remove" and cow.removedWith ~= nil
        and cow.removedWith.kind == "animal", "動物本身只有 remove，而且在紀錄與地上的膠囊都在之後")
    check(#ground == 1 and ground[1]:getFullType() == Ball.loaded and packer.inv:getCountTypeRecurse(Ball.empty) == 0,
        "裝好的帕魯球放在動物那一格，玩家的空帕魯球用掉")
    check(packFx and packFx.capsuleId == empty.id and packFx.x == 101,
        "收的煙霧帶用掉那顆的編號（丟出抓取時就是飛出去那顆，客戶端用它收掉飛行，不靠同一格）")
    wildCases(live, packer)
    motherCases(live, packer)
    goneCases(back, admin, function() return builds end)

    -- unpack by the existing claim / spawn / event path
    local capsule = packer.inv:AddItem(ground[1])
    order = {}
    quiet = true
    local u = Unpack.unpack(packer, capsule, sq(10, 10), "N", {})
    quiet = false
    local after = Store.read(res.capsuleId)
    local ev = after.history[#after.history]
    check(u.ok and u.kind == "animal" and u.animalId == 4321 and u.onlineId == 77 and u.animal.name == "Bessie" and u.returned
        and u.script == nil and u.sqlId == nil, "展開動物膠囊：同一 tick 生出（addToWorld）、回傳 kind 與動物，還空膠囊")
    check(after.state == "UNPACKED" and ev.ev == "UNPACKED" and ev.animal == 4321 and ev.x == 10 and ev.car == nil
        and packer.inv:getCountTypeRecurse(Ball.empty) == 1, "紀錄 UNPACKED，事件記動物編號與落點")

    -- the spawned animal is found by id near its recorded spot
    sq(11, 10).animals = { spawned }
    local near = Store.findLoadedAnimal(4321, 10, 10, 3, 0)
    check(near == spawned and Store.findLoadedAnimal(9999, 10, 10, 3, 0) == nil and Store.findLoadedAnimal(4321, 25, 10, 3, 0) == nil
        and Store.findRecorded(after) == spawned, "findLoadedAnimal 比動物編號、只看半徑內；findRecorded 依 kind 找動物")

    -- admin: restore refused while the animal is around, one-square pick check, then restored
    local id = 88001
    local function packedRec(extra)
        local s = { kind = "animal", animal = Json.copy(back), state = "PACKED", settled = true, packedBy = "packer",
            history = { { t = 1, ev = "PACKED", by = "packer", x = 10, y = 10, z = 0, animal = 4321 } } }
        for k, v in pairs(extra or {}) do s[k] = v end
        Store.write(id, s)
    end
    packedRec()
    quiet = true
    local exists = AdminCommands.handle(admin, "adminRestore", { id = id, x = 12, y = 12, z = 0, dir = "E" })
    local resolveExists = Admin.resolve(admin, id, "missing", nil, true)
    sq(11, 10).animals = nil
    sq(12, 12).water = true
    local picked = AdminCommands.handle(admin, "adminRestore", { id = id, x = 12, y = 12, z = 0, dir = "E" })
    local stillPacked = Store.read(id).state
    sq(12, 12).water = nil
    local detail = AdminCommands.adminDetail(admin, { id = id })
    local restored = AdminCommands.handle(admin, "adminRestore", { id = id, x = 12, y = 12, z = 0, dir = "E" })
    quiet = false
    local rs = Store.read(id)
    check(exists.why == "ANIMAL_EXISTS" and resolveExists.why == "NOT_UNCERTAIN", "紀錄的動物還在附近：補回被拒 ANIMAL_EXISTS")
    check(picked.why == "PICK_BLOCKED" and stillPacked == "PACKED", "補回的格子是水：PICK_BLOCKED（一格的落點檢查），紀錄不動")
    check(detail.ok and detail.kind == "animal" and detail.animal.type == "cow" and detail.animal.pregnant == true
        and detail.car == 4321 and detail.carLoaded == false and detail.script == nil and detail.x == 10,
        "管理面板明細：kind、動物摘要（管理員看得到懷孕）、動物編號與在不在附近")
    check(restored.ok and restored.animalId == 4321 and rs.state == "RESTORED" and rs.history[#rs.history].animal == 4321
        and rs.history[#rs.history].x == 10, "補回生出動物，紀錄 RESTORED、事件記動物編號")

    -- record readers branch on kind
    local sumNo, sumYes = Query.summary(id, rs, false), Query.summary(id, rs, true)
    check(sumNo.kind == "animal" and sumNo.animal.name == "Bessie" and sumNo.animal.pregnant == nil and sumYes.animal.pregnant == true
        and sumNo.parts == nil and sumNo.script == nil and sumNo.animal.milkMax == 5.5,
        "Query：動物紀錄回動物摘要；懷孕只給畜牧 > 2（原版規則）")
    local row = Index.row(id, rs)
    local pageRow = Index.page({ q = tostring(id) }, 1).rows[1]
    check(row.kind == "animal" and row.name == "Bessie" and row.atype == "cow" and row.breed == "holstein" and row.script == nil
        and row.x == 10 and pageRow and pageRow.kind == "animal" and pageRow.atype == "cow",
        "索引列與分頁列帶 kind、動物名、種類與品種；紀錄位置取動物的事件")
    check(Index.row(1, { state = "PACKED", script = "Base.PickUpTruck", history = {} }).kind == nil,
        "沒有 kind 的紀錄一律當車")

    -- Economy: listed and bought like a vehicle capsule, nothing escrowed
    local snaps = 0
    MinidoracatEconomy = { v1 = { snapshotItem = function() snaps = snaps + 1; return {} end,
        rebuildItem = function() return nil, "x" end } }
    local listed = instanceItem(Ball.loaded)
    function listed:getUnequippedWeight() return 0 end -- the dedicated server's reading (vcap-tam-1012c listed 0.0)
    function listed:getContentsWeight() return 0 end
    function listed:getScriptItem() return { getActualWeight = function() return 0.2 end } end
    local lid = listed.id
    Store.write(lid, { kind = "animal", animal = Json.copy(back), state = "PACKED", settled = true,
        history = { { t = 1, ev = "PACKED", x = 10, y = 10, z = 0, animal = 4321 } } })
    quiet = true
    local okCheck = Trade.check(listed, packer)
    local ext = Trade.escrow(listed, packer, "market", "L-9")
    local held = Store.read(lid)
    local fresh = instanceItem(Ball.loaded)
    local buyer = newPlayer("buyer", false)
    Trade.rebuilt(ext, fresh, buyer, { kind = "market", ref = "L-9" })
    Guard.check(buyer, fresh)
    quiet = false
    local got = Store.read(lid)
    local v = ext and ext.view or {}
    check(okCheck == true and ext and ext.capsuleId == lid and ext.weight == 0.2 and snaps == 0 and held.escrow.active
        and held.escrow.cargo == nil, "動物膠囊能上架：escrow 不帶貨物")
    check(v.kind == "animal" and v.style == "SphereBasic" and v.animal.name == "Bessie" and v.animal.type == "cow"
        and v.animal.pregnant == nil and v.script == nil, "上架 view：款式、動物名與摘要（不給懷孕）")
    check(fresh.id == lid and #fresh.inv.list == 0 and got.state == "PACKED" and got.escrow.active == nil
        and got.history[#got.history].ev == "TRADED", "rebuilt 改回膠囊編號，紀錄不動；買方身上看到才記 TRADED")
    MinidoracatEconomy = nil
    SandboxVars = nil

    -- strings: every new key in the 16 languages; the loaded name no longer says "vehicle packed"
    local want = {
        Tooltip = { "Animal", "Name", "AgeDays", "Weight", "Milk", "Wild", "Empty", "EmptySphere", "SphereTime",
            "ReturnOn_Loaded", "ReturnOff_Loaded", "ReturnOn_LoadedSphere", "ReturnOff_LoadedSphere", "ReturnOn_Empty",
            "ReturnOff_Empty", "ReturnOn_EmptySphere", "ReturnOff_EmptySphere", "FailGone" },
        IG_UI = { "PackAnimalFailed", "PackAnimalInfo", "Why_ANIMALS_OFF", "Why_NO_ANIMAL", "Why_ANIMAL_MISSING", "Why_ANIMAL_AWAY", "Why_ROPE",
            "Why_WATER", "HasSphereNo", "HasSphereKind", "TypeOffRowSphere", "Why_WRONG_ITEM", "Why_WRONG_ITEM_VEHICLE",
            "Why_WRONG_ITEM_RELEASE", "Why_NO_ROOM", "Why_IN_VEHICLE", "ChanceFactor", "FactorSep", "Factor_Injured",
            "Factor_Young", "Factor_Unaware", "Released", "SphereBack", "ReleaseFailed" },
        UI = { "RestoreAnimal", "RestoreAnimalConfirm", "AnimalLoaded", "AnimalNotLoaded", "Why_ANIMAL_EXISTS", "Why_ANIMAL_MISSING", "RestoredAnimal" },
        Sandbox = { "AllowAnimals", "AllowAnimals_tooltip", "LootSphereBarn", "LootSphereBarn_tooltip", "LootSphereBarnWeight",
            "LootSphereBarnWeight_tooltip", "LootSpherePet", "LootSpherePet_tooltip", "LootSpherePetWeight",
            "LootSpherePetWeight_tooltip", "LootSphereHunting", "LootSphereHunting_tooltip", "LootSphereHuntingWeight",
            "LootSphereHuntingWeight_tooltip", "ReturnEmptySphere", "ReturnEmptySphere_tooltip" },
        ContextMenu = { "PackSphere", "Release" },
    }
    local PREFIX = { Tooltip = "Tooltip_MinidoracatPackThrow_", IG_UI = "IGUI_MinidoracatPackThrow_",
        UI = "UI_MinidoracatPackThrow_", Sandbox = "Sandbox_MinidoracatPackThrow_", ContextMenu = "ContextMenu_MinidoracatPackThrow_" }
    local gone = { "BlockedTitleAnimal", "BlockedThrowAnimal", "BlockedPressAnimal" } -- a sphere is never thrown nor pressed
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local dir = MEDIA .. "/shared/Translate/" .. lang .. "/"
        for file, keys in pairs(want) do
            local f = io.open(dir .. file .. ".json", "rb")
            local data = f and Json.decode(f:read("*a")) or {}
            if f then f:close() end
            for _, k in ipairs(keys) do
                if type(data[PREFIX[file] .. k]) ~= "string" or data[PREFIX[file] .. k] == "" then missing[#missing + 1] = lang .. ":" .. k end
            end
            if file == "IG_UI" then
                for _, k in ipairs(gone) do if data[PREFIX[file] .. k] then missing[#missing + 1] = lang .. ":" .. k .. "(old)" end end
            end
            for _, k in ipairs(file == "IG_UI" and { "ChanceFactor", "Released", "SphereBack", "HasSphereKind", "TypeOffRowSphere" }
                or file == "ContextMenu" and { "Release" } or {}) do
                if not (data[PREFIX[file] .. k] or ""):find("%1", 1, true) then missing[#missing + 1] = lang .. ":" .. k .. "(no %1)" end
            end
        end
        -- words shown for animal records too (tooltip "packed by", timeline PACKED): not "packed the vehicle" (CH and CN
        -- said so until vcap-animal-mp-1012a showed it under a cow)
        local function says(file, key)
            local fh = io.open(dir .. file .. ".json", "rb")
            local v = fh and Json.decode(fh:read("*a"))[key] or ""
            if fh then fh:close() end
            return v
        end
        local f = io.open(dir .. "ItemName.json", "rb")
        local names = f:read("*a")
        f:close()
        for _, s in ipairs({ names, says("Tooltip", "Tooltip_MinidoracatPackThrow_PackedBy"), says("UI", "UI_MinidoracatPackThrow_Ev_PACKED") }) do
            if s:find("收車", 1, true) or s:find("收车", 1, true) then missing[#missing + 1] = lang .. ":vehicle-only wording" end
        end
        -- strings a player also sees on an animal record or capsule: in EN, CH and CN a vehicle word only together with
        -- "animal" (the VOID tooltip, admin verdicts and the type switches said "vehicle" only until the merge pass)
        local word = ({ EN = { "vehicle", "animal" }, CH = { "車", "動物" }, CN = { "车", "动物" } })[lang]
        if word then
            local shared = {
                Tooltip = { "Loading", "Far", "Restored", "Void", "TypeOff" },
                IG_UI = { "UsedBody", "State_RESTORED", "Trade_NO_RECORD", "Trade_NOT_PACKED", "Trade_UNCERTAIN",
                    "Why_NO_FLOOR", "Why_SPAWN", "TypeOffRow", "Why_TYPE_OFF" },
                UI = { "Why_BLOCKED", "Why_PICK_BLOCKED", "Verdict_present", "Verdict_missing", "VerdictPresent",
                    "VerdictMissing", "UncertainHelp", "TypeUseTip", "TypeOffLine" },
                Sandbox = { "RecordRetentionDays_tooltip" }, -- ReturnEmptyCapsule is capsules only since the split
            }
            for _, t in ipairs(M.TYPES) do -- capsules take vehicles only (their switches say so); spheres animals
                if t.sphere then
                    table.insert(shared.Sandbox, "Type" .. t.id)
                    table.insert(shared.Sandbox, "Type" .. t.id .. "_tooltip")
                end
            end
            for file, keys in pairs(shared) do
                for _, k in ipairs(keys) do
                    local s = says(file, PREFIX[file] .. k):lower()
                    local car = s:find(word[1], 1, true) or (lang == "EN" and s:find("%f[%a]car%f[%A]"))
                    if s == "" or (car and not s:find(word[2], 1, true)) then missing[#missing + 1] = lang .. ":" .. k end
                end
            end
        end
    end
    -- the panel's message after an animal restore (Admin.restore answers animalId) is the animal one
    local panel = io.open(MEDIA .. "/client/MinidoracatPackThrow/AdminPanel.lua", "rb")
    local panelSrc = panel:read("*a")
    panel:close()
    if not panelSrc:find('res.animalId and "RestoredAnimal"', 1, true) then missing[#missing + 1] = "AdminPanel:RestoredAnimal" end
    local sandboxTxt = io.open(MEDIA .. "/../sandbox-options.txt", "rb")
    local sbText = sandboxTxt:read("*a")
    sandboxTxt:close()
    check(#missing == 0 and sbText:find("option MinidoracatPackThrow%.AllowAnimals%s*{type = boolean, default = true, page = MinidoracatPackThrow,") ~= nil,
        "16 種語言都有動物的新字串、裝填名稱不再寫「收車」、與動物共用的字串不只寫車（EN／CH／CN）；沙盒 AllowAnimals 布林、預設開、在主頁（"
        .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")
end
animals()

print("Capture／Safehouse：丟空膠囊抓取（選目標、重找、規則、沒中）與安全屋（選單收、抓取、丟、按、補回）")
local function captureCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local Throw, Steam, Ball = M.Throw, M.TYPE_BY_ID.Steam, M.FIRST_SPHERE
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
    -- 假安全屋：x 20..24、y 30..34，屋主 owner；屋主、成員以外只有 CanGoInsideSafehouses 能碰（SafeHouse.java:245-260）
    local zone, houses = { x1 = 20, y1 = 30, x2 = 24, y2 = 34 }, {}
    SafeHouse = {
        getSafehouseList = function() return javaList(houses) end,
        isSafehouseAllowInteract = function(s, p)
            if not s or not p or #houses == 0 then return true end
            local inside = s:getX() >= zone.x1 and s:getX() <= zone.x2 and s:getY() >= zone.y1 and s:getY() <= zone.y2
            return not inside or p:getUsername() == "owner" or p.canGoInside == true
        end }
    local function at(name, x, y, admin)
        local p = newPlayer(name, admin)
        function p:getX() return x + 0.5 end
        function p:getY() return y + 0.5 end
        function p:getCurrentSquare() return sq(x, y) end
        p.inv.haveThisKeyId = function() return nil end
        return p
    end
    local function beast(x, y, oid)
        local a = { x = x, y = y }
        function a:getX() return self.x + 0.5 end
        function a:getY() return self.y + 0.5 end
        function a:getZ() return self.z or 0 end
        function a:getSquare() return sq(self.x, self.y) end
        function a:getOnlineID() return oid end
        function a:getAnimalID() return 9000 + oid end
        function a:isDead() return false end
        function a:isOnHook() return false end
        function a:isExistInTheWorld() return true end
        function a:isWild() return self.wild == true end
        function a:getHealth() return 1 end
        function a:isBaby() return false end
        function a:isAlerted() return true end
        function a:getForwardDirectionX() return 0 end
        function a:getForwardDirectionY() return 1 end
        function a:getData() return { getAttachedPlayer = function() end, getAttachedTree = function() end } end
        sq(x, y).animals = { a }
        return a
    end
    local function move(a, x, y)
        sq(a.x, a.y).animals = nil
        a.x, a.y = x, y
        sq(x, y).animals = { a }
    end
    local function truck(id, x1, y1, x2, y2)
        local v = {}
        function v:getId() return id end
        function v:getX() return (x1 + x2 + 1) / 2 end
        function v:getY() return (y1 + y2 + 1) / 2 end
        function v:getZ() return 0 end
        function v:getSquare() return sq(math.floor(self:getX()), math.floor(self:getY())) end -- kept once removed, like the engine
        function v:getCurrentSquare() return self.cur end
        function v:getMovingSquare() return self.moving end
        function v:isRemovedFromWorld() return self.removed == true end
        function v:getScript() return pickup end
        function v:getMaxPassengers() return 0 end
        function v:getVehicleTowing() return nil end
        function v:getVehicleTowedBy() return nil end
        function v:getAnimals() return javaList({}) end
        function v:isEngineRunning() return self.engine == true end
        function v:getPartCount() return 0 end
        function v:isKeysInIgnition() return false end
        function v:getCurrentKey() return nil end
        function v:getKeyId() return 7 end
        function v:getWorldPos(lx, ly, lz, out) out[1], out[2] = v:getX() + lx, v:getY() + lz; return out end
        function v:isIntersectingSquare(x, y, z) return z == 0 and x >= x1 and x <= x2 and y >= y1 and y <= y2 end
        for x = x1, x2 do for y = y1, y2 do sq(x, y).vehicle = v end end
        return v
    end
    local hunter, stranger, owner = at("hunter", 6, 30), at("stranger", 19, 37), at("owner", 19, 37)
    local cow, truck1 = beast(12, 30, 31), truck(501, 14, 28, 15, 32)
    local cow2, truck2, truck3 = beast(22, 31, 32), truck(502, 21, 32, 22, 36), truck(503, 17, 30, 18, 34)

    -- target selection and re-finding
    local function tgt(x, y) local t, a = Footprint.target(x, y, 0); return t, a end
    local t1, a1 = tgt(12, 30)
    local t2, a2 = tgt(14, 29)
    local t3, a3 = tgt(13, 30)
    check(t1 == cow and a1 and t2 == truck1 and a2 == false and t3 == cow and a3 and tgt(3, 3) == nil,
        "選目標：游標格的動物、游標格的車、旁邊一格時動物優先於車；空地沒有目標")
    check(Footprint.find({ kind = "animal", tid = 31 }, 12, 30, 0) == cow and Footprint.find({ kind = "animal", tid = 31 }, 12, 32, 0) == nil
        and Footprint.find({ kind = "animal", thing = cow }, 11, 31, 0) == cow and Footprint.find({ kind = "animal", tid = 99 }, 12, 30, 0) == nil
        and Footprint.find({ kind = "vehicle", tid = 501 }, 13, 30, 0) == truck1 and Footprint.find({ kind = "vehicle", tid = 501 }, 11, 30, 0) == nil,
        "重找目標：MP 比 onlineID／車 id、SP 比物件，只認瞄準點一格內；離開兩格就找不到")
    cow.x = 18 -- teleported this tick: still on its old square's list
    check(Footprint.find({ kind = "animal", tid = 31 }, 12, 30, 0) == nil, "重找目標看動物自己的位置：剛傳送走、還掛在舊格子清單上的不算")
    cow.x = 12

    -- capture rules: the menu's rules with CAPTURE_REACH, TYPE_OFF
    local far = at("far", 12, 10)
    check(Rules.captureWhyNot(hunter, cow, true, Ball) == nil and Rules.captureWhyNot(far, cow, true, Ball) == "TOO_FAR"
        and Rules.animalWhyNot(hunter, cow) == nil and Rules.animalWhyNot(at("h2", 1, 30), cow) == "TOO_FAR",
        "抓取距離用 CAPTURE_REACH（選單仍是 PACK_RANGE）")
    SandboxVars.MinidoracatPackThrow.AllowAnimals = false
    local off = Rules.captureWhyNot(hunter, cow, true, Ball)
    SandboxVars.MinidoracatPackThrow.AllowAnimals, SandboxVars.MinidoracatPackThrow.TypeSphereBasic = nil, false
    local typeOff = Rules.captureWhyNot(hunter, cow, true, Ball)
    SandboxVars.MinidoracatPackThrow.TypeSphereBasic = nil
    local noKey = Rules.captureWhyNot(hunter, truck1, false, Steam)
    hunter.inv.haveThisKeyId = function(_, id) return id == 7 and {} or nil end
    local withKey = Rules.captureWhyNot(hunter, truck1, false, Steam)
    truck1.engine = true
    local running = Rules.captureWhyNot(hunter, truck1, false, Steam)
    truck1.engine = nil
    check(off == "ANIMALS_OFF" and typeOff == "TYPE_OFF" and noKey == "NOT_ALLOWED" and withKey == nil and running == "ENGINE_RUNNING",
        "抓取規則：收動物關閉、款式停用、車沒鑰匙 NOT_ALLOWED（同選單權限）、有鑰匙放行、引擎發動中")
    -- Tesla Collection's API (optional): a car on a charge cable stays (issue #20); without the mod nothing changes
    MinidoracatTeslaAPI = { isPluggedIn = function(v) return v == truck1 end }
    local plugged = Rules.captureWhyNot(hunter, truck1, false, Steam)
    MinidoracatTeslaAPI = { isPluggedIn = function() return false end }
    local unplugged = Rules.captureWhyNot(hunter, truck1, false, Steam)
    MinidoracatTeslaAPI = nil
    check(plugged == "PLUGGED_IN" and unplugged == nil and Rules.captureWhyNot(hunter, truck1, false, Steam) == nil,
        "插著充電線的 Tesla 不收（PLUGGED_IN）；拔掉、或沒裝 Tesla 照常放行")
    -- another floor is out of reach: vanilla's right-click picks a vehicle by its outline on any floor, and a car
    -- parked under the clicked one got packed (2026-10-27)
    local above = at("above", 14, 30)
    function above:getZ() return 4 end
    check(Rules.vehicleWhyNot(at("beside", 14, 30), truck1) == nil and Rules.vehicleWhyNot(above, truck1) == "TOO_FAR"
        and Rules.captureWhyNot(above, truck1, false, Steam) == "TOO_FAR",
        "別的樓層的車搆不到：站在正上方 4 樓也收不了地面的車（選單、動作、伺服器、丟出抓取同一條）")
    -- a player on stairs (0.6) and a vehicle clamped into its chunk (0.2, BaseVehicle.java:3413-3432; no moving square
    -- here: z rounded down) both stand on floor 0
    local onStairs = at("stairs", 14, 30)
    function onStairs:getZ() return 0.6 end
    function truck1:getZ() return 0.2 end
    local stairs = Rules.vehicleWhyNot(onStairs, truck1)
    check(stairs == nil, "樓層看取整：站在樓梯上（z 0.6）收得到同一層（z 0.2）的車")
    -- the floor is the moving square's (Rules.vehicleFloor): on a server a physics packet leaves z in metres until the
    -- vehicle's next update (VehiclePhysicsPacket.java:147-160), 2.6 on floor 1, or a whole 5 on floor 2. A vehicle in a
    -- chunk just loaded has no moving square and a floor-0 current one (VehiclesDB2.java:503-511): its z (1) tells.
    -- The safehouse check gets the same floor.
    local one, two, five = at("one", 14, 30), at("two", 14, 30), at("five", 14, 30)
    function one:getZ() return 1 end
    function two:getZ() return 2 end
    function five:getZ() return 5 end
    local savedSafe, safeZ = Rules.safehouseWhyNot, nil
    Rules.safehouseWhyNot = function(_, _, z) safeZ = z end
    function truck1:getZ() return 2.6 end
    truck1.moving = { getZ = function() return 1 end }
    local metres = Rules.vehicleWhyNot(one, truck1)
    local metresZ = safeZ
    local metresTwo, metresGround = Rules.vehicleWhyNot(two, truck1), Rules.vehicleWhyNot(at("ground", 14, 30), truck1)
    function truck1:getZ() return 5 end
    truck1.moving = { getZ = function() return 2 end }
    local whole, wholeFive = Rules.vehicleWhyNot(two, truck1), Rules.vehicleWhyNot(five, truck1)
    function truck1:getZ() return 1 end
    truck1.moving, truck1.cur, safeZ = nil, { getZ = function() return 0 end }, nil
    local fresh = Rules.vehicleWhyNot(one, truck1)
    local freshZ = safeZ
    Rules.safehouseWhyNot, truck1.cur = savedSafe, nil
    function truck1:getZ() return 0 end
    check(metres == nil and metresZ == 1 and metresTwo == "TOO_FAR" and metresGround == "TOO_FAR"
        and whole == nil and wholeFive == "TOO_FAR" and fresh == nil and freshZ == 1,
        "伺服器上車的 z 是公尺時看 moving square：1 樓（2.6）1 樓收得到、2 樓與地面搆不到，安全屋也查 1 樓；剛好整數（2 樓 5.0）照格子算 2 樓；剛載入沒有 moving square 照 z（current 格子還是 0 樓）")
    -- animals too, for the timed action, the server and a capture; the menu (anyFloor) lists what vanilla's right-click
    -- found, maybe an animal a floor below, and walks there first (review, 2026-10-27)
    local upstairs = at("upstairs", 12, 30)
    function upstairs:getZ() return 1 end
    cow.z = 0.3
    local sameFloor = Rules.animalWhyNot(onStairs, cow)
    cow.z = nil
    check(Rules.animalWhyNot(upstairs, cow) == "TOO_FAR" and Rules.packAnimalWhyNot(upstairs, cow, Ball) == "TOO_FAR"
        and Rules.captureWhyNot(upstairs, cow, true, Ball) == "TOO_FAR" and sameFloor == nil
        and Rules.animalWhyNot(upstairs, cow, nil, true) == nil,
        "別的樓層的動物：動作、伺服器、丟出抓取都搆不到，選單照列（先走過去）；站在樓梯上（z 0.6）抓同一層（z 0.3）的照常")

    -- safehouse: the animal's square, the squares under the vehicle's body
    local none = Rules.animalWhyNot(stranger, cow2)
    houses[1] = zone
    local admin = at("boss", 19, 37, true)
    admin.canGoInside = true
    check(none == nil and Rules.animalWhyNot(stranger, cow2) == "SAFEHOUSE" and Rules.animalWhyNot(owner, cow2) == nil
        and Rules.animalWhyNot(admin, cow2) == nil and Rules.packAnimalWhyNot(stranger, cow2, Ball) == "SAFEHOUSE",
        "安全屋：動物那格在別人的安全屋 SAFEHOUSE（選單收也擋）；屋主、有 CanGoInsideSafehouses 的管理員可以；沒有安全屋不擋")
    stranger.inv.haveThisKeyId, owner.inv.haveThisKeyId = hunter.inv.haveThisKeyId, hunter.inv.haveThisKeyId
    check(Rules.vehicleWhyNot(stranger, truck2) == "SAFEHOUSE" and Rules.vehicleWhyNot(owner, truck2) == nil
        and Rules.vehicleWhyNot(stranger, truck3) == nil and Rules.captureWhyNot(stranger, cow2, true, Ball) == "SAFEHOUSE"
        and Rules.captureWhyNot(stranger, truck2, false, Steam) == "SAFEHOUSE",
        "安全屋：車身壓到安全屋的格子就擋（只壓到外框範圍不算）；丟出抓取同一條")
    -- a neighbour over the same edge squares: getVehicleContainer() names only the first vehicle there
    -- (IsoGridSquare.java:9837-9845); the body check asks the target itself (review of issue #3)
    local edge = truck(505, 23, 34, 24, 38)
    local shadow = truck(506, 23, 34, 25, 34)
    check(sq(23, 34):getVehicleContainer() == shadow and Rules.vehicleWhyNot(stranger, edge) == "SAFEHOUSE"
        and Rules.vehicleWhyNot(owner, edge) == nil,
        "安全屋：鄰車壓著同一排邊界格（格子只回第一台車）時，車身伸進安全屋的那台照樣擋")
    for x = 23, 25 do for y = 34, 38 do sq(x, y).vehicle = nil end end

    -- a pack action that holds a vehicle already removed: like the engine, a removed vehicle keeps answering getSquare
    -- (it is worked out from x/y/z, BaseVehicle.java:9818-9820) and only isRemovedFromWorld tells (:8083, :9846)
    local twin = truck(504, 4, 34, 5, 38)
    function twin:exit() end -- exit(nil): saves the car
    function twin:permanentlyRemove()
        self.removed = true
        for x = 4, 5 do for y = 34, 38 do sq(x, y).vehicle = nil end end
    end
    function twin:getSqlId() return 504 end
    local ground = {}
    sq(5, 36).AddWorldInventoryItem = function(_, it) ground[#ground + 1] = it end -- getSquare: the centre (5, 36.5)
    local savedCap, savedCargo, savedFxP = M.Snapshot.capture, M.Snapshot.packCargo, M.Fx.broadcast
    M.Snapshot.capture = function() return { script = "Base.PickUpTruck", parts = {}, cargo = {}, manifest = {}, sealed = {}, skipped = {} } end
    M.Snapshot.packCargo = function() return 0 end
    M.Fx.broadcast = function() end
    local p1, p2 = at("p1", 3, 36), at("p2", 6, 36)
    for _, p in ipairs({ p1, p2 }) do
        p.inv.haveThisKeyId = hunter.inv.haveThisKeyId
        p.inv:AddItem(instanceItem(Steam.empty))
        clientCommand(M.MODULE, "intent", p, { kind = "pack", id = 504, type = "Steam" })
    end
    quiet = true
    local first = Play.pack(p1, twin)
    local second = Play.pack(p2, twin)
    quiet = false
    M.Snapshot.capture, M.Snapshot.packCargo, M.Fx.broadcast = savedCap, savedCargo, savedFxP
    check(first == true and second == false and #ground == 1 and p2.inv:getFirstTypeRecurse(Steam.empty) ~= nil
        and Rules.vehicleWhyNot(p2, twin) == "NO_VEHICLE",
        "收車動作拿的車已被移除：NO_VEHICLE、空膠囊留著，只掉一顆裝好的膠囊（地上 " .. #ground .. " 顆）")
    -- the client stops its action once the vehicle goes, so complete() never answers; the server's serverStop says
    -- why, once, and only when the vehicle is gone (a plain cancel or a finished pack says nothing)
    local p3 = at("p3", 6, 35)
    clientCommand(M.MODULE, "intent", p3, { kind = "pack", id = 504, type = "Steam" })
    clientCommand(M.MODULE, "intent", p3, { kind = "pack", id = 501, type = "Steam" })
    local n0, savedBase = #sent, ISBaseTimedAction
    ISBaseTimedAction = { derive = function(self, name) return setmetatable({ Type = name }, { __index = self }) end }
    loaded["TimedActions/ISBaseTimedAction"] = true
    loadfile(MEDIA .. "/shared/TimedActions/ISPackVehicleAction.lua")()
    ISBaseTimedAction, loaded["TimedActions/ISBaseTimedAction"] = savedBase, nil
    quiet = true
    ISPackVehicleAction.serverStop({ character = p3, vehicle = twin })
    ISPackVehicleAction.serverStop({ character = p3, vehicle = twin })
    ISPackVehicleAction.serverStop({ character = p3, vehicle = truck1 })
    quiet = false
    local told = sent[n0 + 1]
    check(#sent == n0 + 1 and told[1] == p3 and told[3] == "packed" and told[4].ok == false and told[4].why == "NO_VEHICLE"
        and not Play.hasIntent(p3, "pack", 501),
        "收車動作在 complete() 前被停掉、車已不在：伺服器回一次 NO_VEHICLE；車還在的取消不回，但那筆 intent 跟著動作結束")
    -- someone plugged a cable into it meanwhile (Tesla issue #20): the client's isValid stopped it; answer that, take the intent
    local p4 = at("p4", 13, 30) -- beside truck1
    clientCommand(M.MODULE, "intent", p4, { kind = "pack", id = 501, type = "Steam" })
    MinidoracatTeslaAPI = { isPluggedIn = function(v) return v == truck1 end }
    quiet = true
    ISPackVehicleAction.serverStop({ character = p4, vehicle = truck1 })
    quiet = false
    MinidoracatTeslaAPI = nil
    told = sent[n0 + 2]
    check(#sent == n0 + 2 and told[1] == p4 and told[4].why == "PLUGGED_IN" and not Play.hasIntent(p4, "pack", 501),
        "收車中途插上充電線：伺服器回一次 PLUGGED_IN、取走這筆 intent（改選別種膠囊重試不會拿到舊的）")

    -- Play.throw with an empty capsule: the capture intent names the target; refusals keep the capsule
    local savedSchedule, savedFx, savedOnline = Throw.schedule, M.Fx.broadcast, getOnlinePlayers
    local scheduled, flights = {}, {}
    Throw.schedule = function(p) scheduled[#scheduled + 1] = p end
    local misses, landingNow = {}, function() return 0 end
    M.Fx.broadcast = function(kind, args)
        if kind == "flight" then flights[#flights + 1] = args end
        if kind == "miss" then misses[#misses + 1] = { id = args.capsuleId, dropsBefore = landingNow() } end
    end
    getOnlinePlayers = function() return javaList({ hunter, stranger }) end
    local function capsuleFor(p, t) return p.inv:AddItem(instanceItem((t or Ball).empty)) end -- a sphere unless t
    local function throwAt(p, item, x, y) return Play.throw({ character = p, item = item, x = x, y = y, z = 0 }) end
    local function lastSent() local s = sent[#sent]; return s and s[4] or {} end
    local c1 = capsuleFor(hunter)
    quiet = true
    clientCommand(M.MODULE, "intent", hunter, { kind = "capture", id = c1.id }) -- no target: not kept
    local noTarget = throwAt(hunter, c1, 12, 30)
    clientCommand(M.MODULE, "intent", hunter, { kind = "capture", id = c1.id, target = "animal", tid = 99 })
    local gone = throwAt(hunter, c1, 12, 30)
    local goneSent = lastSent()
    clientCommand(M.MODULE, "intent", hunter, { kind = "capture", id = c1.id, target = "animal", tid = 31 })
    local thrown = throwAt(hunter, c1, 12, 30)
    local c2 = capsuleFor(stranger)
    clientCommand(M.MODULE, "intent", stranger, { kind = "capture", id = c2.id, target = "animal", tid = 32 })
    local inHouse = throwAt(stranger, c2, 22, 31)
    local houseSent = lastSent()
    quiet = false
    check(noTarget == false and gone == false and goneSent.why == "NO_TARGET" and goneSent.mode == "capture"
        and hunter.inv:getItemWithIDRecursiv(c1.id) == c1, "抓取 intent 沒帶目標不收；目標不在瞄準點：complete 拒絕 NO_TARGET，膠囊留在背包")
    local sp = scheduled[1] or {}
    check(thrown == true and #scheduled == 1 and sp.mode == "capture" and sp.cap and sp.cap.kind == "animal" and sp.cap.tid == 31
        and flights[1] and flights[1].empty == true and flights[1].capsuleId == c1.id,
        "抓取：排落地（mode capture、帶目標），飛行特效畫空膠囊、帶膠囊編號（沒中時好收掉）")
    check(inHouse == false and houseSent.why == "SAFEHOUSE" and houseSent.kind == "animal" and #scheduled == 1 and stranger.inv:getItemWithIDRecursiv(c2.id) == c2,
        "丟出抓取別人安全屋裡的動物：丟擲前就被拒 SAFEHOUSE（回覆標明是動物，提示不說成車），膠囊留在背包、不排落地")

    -- Throw.capture (landing): the pack path with the thrown capsule, or a miss that drops it
    local packed = {}
    local savedPA, savedP = M.Pack.packAnimal, M.Pack.pack
    M.Pack.packAnimal = function(p, a, opts) packed[#packed + 1] = { p, a, opts }; return { ok = true, capsuleId = 777, kind = "animal" } end
    M.Pack.pack = function(p, v, opts) packed[#packed + 1] = { p, v, opts }; return { ok = true, capsuleId = 778, script = "Base.PickUpTruck" } end
    local function drops(s) local l = {}; s.AddWorldInventoryItem = function(_, it) l[#l + 1] = it end; return l end
    quiet = true
    Throw.land(sp)
    local okSent = lastSent()
    local c3 = capsuleFor(hunter)
    move(cow, 12, 34) -- the target ran off before the capsule landed
    local landing = drops(sq(12, 30))
    landingNow = function() return #landing end
    Throw.land({ player = hunter, capsuleId = c3.id, x = 12, y = 30, z = 0, mode = "capture", cap = { kind = "animal", tid = 31 } })
    local missSent = lastSent()
    local c4 = capsuleFor(hunter, Steam)
    Throw.land({ player = hunter, capsuleId = c4.id, x = 14, y = 30, z = 0, mode = "capture", cap = { kind = "vehicle", tid = 501 } })
    local c5 = capsuleFor(stranger)
    local feet, house = drops(sq(19, 37)), drops(sq(22, 31))
    Throw.land({ player = stranger, capsuleId = c5.id, x = 22, y = 31, z = 0, mode = "capture", cap = { kind = "animal", tid = 77 } })
    quiet = false
    local pa, pv = packed[1] or {}, packed[2] or {}
    check(pa[2] == cow and pa[3].capsule == c1 and pa[3].typeId == "SphereBasic" and pa[3].range == Rules.CAPTURE_REACH
        and okSent.ok and okSent.mode == "capture" and okSent.loadedId == 777 and okSent.capsuleId == c1.id,
        "抓到動物：走 Pack.packAnimal，用的是丟出去的那顆空膠囊、距離用 CAPTURE_REACH，回覆帶裝好的膠囊編號")
    check(missSent.ok == false and missSent.why == "NO_TARGET" and missSent.dropped == true and landing[1] == c3 and #packed == 2,
        "目標在落地前跑開：沒中，空膠囊掉在落點，toast 寫原因")
    check(pv[2] == truck1 and pv[3].empty == c4 and pv[3].type == Steam and pv[3].range == Rules.CAPTURE_REACH,
        "抓到車：走 Pack.pack（同選單收車），用丟出去的空膠囊")
    check(feet[1] == c5 and #house == 0, "沒中且落點在別人的安全屋：空膠囊掉在丟的人腳下，不掉進安全屋")
    check(#misses == 2 and misses[1].id == c3.id and misses[1].dropsBefore == 1 and misses[2].id == c5.id,
        "沒中（目標跑開、安全屋）各廣播一次 miss（帶那顆的編號、在掉到地上之後），抓到的兩次不廣播：飛行圖示不再停 1.5 秒")
    M.Pack.packAnimal, M.Pack.pack = savedPA, savedP

    -- a wild target: at 0% the throw is refused before it flies (WILD_OFF); a miss of the roll at the landing (the real
    -- Pack.packAnimal) drops the empty capsule at the aim point, the reply says ESCAPED with the chance, the hare stays
    local hare = beast(10, 30, 33)
    hare.wild = true
    local c6 = capsuleFor(hunter)
    SandboxVars.MinidoracatPackThrow.WildCaptureChance = 0
    quiet = true
    clientCommand(M.MODULE, "intent", hunter, { kind = "capture", id = c6.id, target = "animal", tid = 33 })
    local offThrow = throwAt(hunter, c6, 10, 30)
    local offSent = lastSent()
    SandboxVars.MinidoracatPackThrow.WildCaptureChance = nil
    local savedRoll = Rules.rollWild
    Rules.rollWild = function() return false end
    local hareDrop = drops(sq(10, 30))
    Throw.land({ player = hunter, capsuleId = c6.id, x = 10, y = 30, z = 0, mode = "capture", cap = { kind = "animal", tid = 33 } })
    local escSent = lastSent()
    Rules.rollWild = savedRoll
    quiet = false
    check(offThrow == false and offSent.why == "WILD_OFF" and #scheduled == 1,
        "成功率 0：丟出抓取野生動物在丟擲前就被拒 WILD_OFF，不排落地")
    check(escSent.ok == false and escSent.why == "ESCAPED" and escSent.chance == 50 and escSent.dropped == true
        and hareDrop[1] == c6 and sq(10, 30).animals[1] == hare,
        "抓取時野生動物掙脫：回覆 ESCAPED 帶成功率 50，空膠囊掉在落點，野兔還在")
    -- WildCaptureFailConsumes on: the hare breaking free takes the thrown capsule (no drop, not in the inventory,
    -- consumed); a miss that is not the roll (the target is not there: NO_TARGET) still drops it at the aim point
    SandboxVars.MinidoracatPackThrow.WildCaptureFailConsumes = true
    Rules.rollWild = function() return false end
    local c7, c8 = capsuleFor(hunter), capsuleFor(hunter)
    local goneDrop, awayDrop = drops(sq(10, 30)), drops(sq(10, 33))
    quiet = true
    Throw.land({ player = hunter, capsuleId = c7.id, x = 10, y = 30, z = 0, mode = "capture", cap = { kind = "animal", tid = 33 } })
    local goneSent = lastSent()
    Throw.land({ player = hunter, capsuleId = c8.id, x = 10, y = 33, z = 0, mode = "capture", cap = { kind = "animal", tid = 33 } })
    local awaySent = lastSent()
    quiet = false
    Rules.rollWild = savedRoll
    SandboxVars.MinidoracatPackThrow.WildCaptureFailConsumes = nil
    check(goneSent.why == "ESCAPED" and goneSent.consumed == true and goneSent.dropped == nil and #goneDrop == 0
        and hunter.inv:getItemWithIDRecursiv(c7.id) == nil and c7.container == nil and sq(10, 30).animals[1] == hare
        and escSent.consumed == nil,
        "沒抓到時膠囊消失（開）：抓取掙脫 consumed=true，丟出的空膠囊不在落點也不在背包，野兔還在；關著時照舊掉在落點")
    check(awaySent.why == "NO_TARGET" and awaySent.consumed == nil and awaySent.dropped == true and awayDrop[1] == c8,
        "沒抓到時膠囊消失（開）：不是擲骰失敗（目標不在）照舊掉在落點")

    -- releasing into a safehouse: throw drops at the thrower's feet, press keeps the capsule, the admin restore refuses
    local function animalRecord(item)
        Store.write(item.id, { kind = "animal", animal = { type = "cow", breed = "holstein", animalId = 4321 }, state = "PACKED",
            settled = true, packedBy = "x", history = { { t = 1, ev = "PACKED", x = 5, y = 5, z = 0, animal = 4321 } } })
        return item
    end
    local l1 = animalRecord(stranger.inv:AddItem(instanceItem(Steam.loaded)))
    local l2 = animalRecord(stranger.inv:AddItem(instanceItem(Steam.loaded)))
    feet = drops(sq(19, 37))
    landingNow = function() return #feet end
    local missesBefore = #misses
    quiet = true
    Throw.land({ player = stranger, capsuleId = l1.id, x = 22, y = 31, z = 0, mode = "throw", dir = "E" })
    local throwSent = lastSent()
    Throw.land({ player = stranger, capsuleId = l2.id, x = 22, y = 31, z = 0, mode = "press", dir = "E" })
    local pressSent = lastSent()
    quiet = false
    check(throwSent.why == "SAFEHOUSE" and throwSent.feet == true and throwSent.dropped == true and feet[1] == l1
        and Store.read(l1.id).state == "PACKED", "丟裝好的膠囊進別人的安全屋：落地被拒，膠囊掉在丟的人腳下，紀錄不動")
    local m = misses[missesBefore + 1] or {}
    check(#misses == missesBefore + 1 and m.id == l1.id and m.dropsBefore == 1,
        "落地被拒的丟出廣播 miss（帶那顆的編號、在掉到腳下之後）：飛行圖示馬上收；按按鈕被拒沒有飛行、不廣播")
    check(pressSent.why == "NO_CAPSULE" and pressSent.dropped == nil and stranger.inv:getItemWithIDRecursiv(l2.id) == l2
        and Throw.safehouse(owner, Store.read(l2.id), 22, 31, 0, "E") == nil and Throw.safehouse(stranger, Store.read(l2.id), 12, 31, 0, "E") == nil,
        "背包裡的膠囊不能按、膠囊不動；屋主或安全屋外可以放")
    local l3 = animalRecord(stranger.inv:AddItem(instanceItem(Ball.loaded)))
    quiet = true
    Throw.land({ player = stranger, capsuleId = l3.id, x = 22, y = 31, z = 0, mode = "release", dir = "E" })
    local releaseSent = lastSent()
    quiet = false
    check(releaseSent.why == "SAFEHOUSE" and releaseSent.mode == "release" and releaseSent.dropped == nil
        and stranger.inv:getItemWithIDRecursiv(l3.id) == l3 and Store.read(l3.id).state == "PACKED",
        "帕魯球放出時那格剛好在別人的安全屋（落地再驗）：被拒，帕魯球留在背包，紀錄不動")
    do -- the thrower stands inside the safehouse too (strangers may walk in, not interact): no square to drop on
        local l4, c9 = animalRecord(stranger.inv:AddItem(instanceItem(Steam.loaded))), capsuleFor(stranger)
        local savedSquare, inside = stranger.getCurrentSquare, drops(sq(23, 32))
        stranger.getCurrentSquare = function() return sq(23, 32) end
        house = drops(sq(22, 31))
        quiet = true
        local sentBefore, missBefore = #sent, #misses
        Throw.land({ player = stranger, capsuleId = l4.id, x = 22, y = 31, z = 0, mode = "throw", dir = "E" })
        local insideThrow, afterThrow, missAfterThrow = lastSent(), #sent, #misses
        Throw.land({ player = stranger, capsuleId = c9.id, x = 22, y = 31, z = 0, mode = "capture", cap = { kind = "animal", tid = 77 } })
        local insideMiss = lastSent()
        local first, second = sent[sentBefore + 1] or {}, sent[sentBefore + 2] or {}
        quiet = false
        stranger.getCurrentSquare = savedSquare
        check(afterThrow == sentBefore + 1 and #sent == sentBefore + 2 and missAfterThrow == missBefore + 1
            and first[1] == stranger and first[3] == "landed" and second[1] == stranger and second[3] == "landed"
            and insideThrow.mode == "throw" and insideThrow.capsuleId == l4.id and insideThrow.why == "SAFEHOUSE"
            and insideThrow.dropped == false and insideThrow.feet == true
            and insideMiss.mode == "capture" and insideMiss.capsuleId == c9.id and insideMiss.ok == false
            and insideMiss.dropped == false and #inside == 0 and #house == 0
            and #misses == missBefore + 2 and misses[missBefore + 1].id == l4.id and misses[missBefore + 2].id == c9.id
            and stranger.inv:getItemWithIDRecursiv(l4.id) == l4 and stranger.inv:getItemWithIDRecursiv(c9.id) == c9
            and Store.read(l4.id).state == "PACKED",
            "丟的人自己也站在別人的安全屋裡：落地被拒時膠囊不掉在腳下，留在背包（裝好的膠囊與丟出抓取的空膠囊都一樣）")
    end
    local restorer = at("restorer", 19, 37, true)
    quiet = true
    local refused = Admin.restore(restorer, l2.id, 22, 31, 0, nil, nil, "E")
    local savedSpawn = M.Unpack.spawn
    M.Unpack.spawn = function() return { getSquare = function() return sq(22, 31) end, getAnimalID = function() return 4321 end }, {} end
    restorer.canGoInside = true
    local passed = Admin.restore(restorer, l2.id, 22, 31, 0, nil, nil, "E")
    M.Unpack.spawn = savedSpawn
    quiet = false
    check(refused.why == "SAFEHOUSE" and passed.ok == true, "管理員補回到別人的安全屋：沒有 CanGoInsideSafehouses 擋 SAFEHOUSE，有就放行")

    Throw.schedule, M.Fx.broadcast, getOnlinePlayers = savedSchedule, savedFx, savedOnline
    houses[1] = nil
    SafeHouse, SandboxVars = nil, nil
    for _, s in ipairs({ sq(12, 34), sq(22, 31), sq(10, 30) }) do s.animals = nil end
    for x = 14, 22 do for y = 28, 36 do sq(x, y).vehicle = nil end end

    -- strings in the 16 languages
    local want = {
        IG_UI = { "IGUI_MinidoracatPackThrow_Why_SAFEHOUSE", "IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_RELEASE",
            "IGUI_MinidoracatPackThrow_Why_NO_TARGET", "IGUI_MinidoracatPackThrow_CaptureFits", "IGUI_MinidoracatPackThrow_CaptureTarget",
            "IGUI_MinidoracatPackThrow_CaptureNoFit", "IGUI_MinidoracatPackThrow_Captured", "IGUI_MinidoracatPackThrow_CaptureFailed",
            "IGUI_MinidoracatPackThrow_CaptureDropped", "IGUI_MinidoracatPackThrow_DroppedAtFeet",
            "IGUI_MinidoracatPackThrow_CapturedHere", "IGUI_MinidoracatPackThrow_CaptureKept",
            "IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_VEHICLE" },
        ContextMenu = { "ContextMenu_MinidoracatPackThrow_Capture" },
        UI = { "UI_MinidoracatPackThrow_Why_SAFEHOUSE" },
    }
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        for file, keys in pairs(want) do
            local f = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/" .. file .. ".json", "rb")
            local data = f and Json.decode(f:read("*a")) or {}
            if f then f:close() end
            for _, k in ipairs(keys) do
                if type(data[k]) ~= "string" or data[k] == "" then missing[#missing + 1] = lang .. ":" .. k end
            end
        end
    end
    check(#missing == 0, "16 種語言都有抓取與安全屋的字串（" .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")
end
captureCases()

print("Sphere：帕魯球（成功率與三種加成、膠囊只收車／帕魯球只抓動物、放出在身旁、NO_ROOM、不能丟或按、還同等級）")
local function sphereCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local Ball, Mega, Legend, Steam = M.FIRST_SPHERE, M.TYPE_BY_ID.SphereMega, M.TYPE_BY_ID.SphereLegend, M.TYPE_BY_ID.Steam
    local Throw, Unpack = M.Throw, M.Unpack
    -- a live animal on (x, y) facing +y unless o says otherwise; alerted unless o.unaware
    local function animal(o)
        local a = { x = o.x or 12, y = o.y or 10 }
        function a:getX() return self.x + 0.5 end
        function a:getY() return self.y + 0.5 end
        function a:getZ() return 0 end
        function a:getSquare() return sq(self.x, self.y) end
        function a:isWild() return o.wild == true end
        function a:getHealth() return o.health or 1 end
        function a:isBaby() return o.baby == true end
        function a:isAlerted() return not o.unaware end
        function a:getForwardDirectionX() return o.fx or 0 end
        function a:getForwardDirectionY() return o.fy or 1 end
        function a:isDead() return false end
        function a:isOnHook() return false end
        function a:isExistInTheWorld() return true end
        function a:getData() return { getAttachedPlayer = function() end, getAttachedTree = function() end } end
        function a:getOnlineID() return 55 end
        function a:getAnimalID() return 5555 end
        return a
    end
    local function player(name, x, y)
        local p = newPlayer(name, false)
        function p:getX() return x + 0.5 end
        function p:getY() return y + 0.5 end
        function p:getCurrentSquare() return sq(x, y) end
        return p
    end
    local me = player("me", 12, 7) -- three squares north of the animal: in front of one facing -y, behind one facing +y
    local function chance(o, t, sb)
        SandboxVars = { MinidoracatPackThrow = sb or {} }
        local c = Rules.captureChance(me, animal(o), t and t.id)
        if not c then return "tame" end
        local parts = { tostring(c.total) }
        for _, f in ipairs(c.factors) do parts[#parts + 1] = f[1] .. f[2] end
        return table.concat(parts, " ")
    end
    check(chance({}, Ball) == "tame" and chance({ wild = true }, Ball) == "50" and chance({ wild = true }, Mega) == "65 Tier15"
        and chance({ wild = true }, M.TYPE_BY_ID.SphereGiga) == "80 Tier30" and chance({ wild = true }, Legend) == "100 Tier50",
        "成功率：家養沒有（一律成功）；基本 50，帕魯球 +0、高級 +15、優質 +30、傳奇 +50")
    check(chance({ wild = true, health = 0.6 }, Ball) == "62 Injured12" and chance({ wild = true, health = 0 }, Ball) == "80 Injured30"
        and chance({ wild = true, health = 1.7 }, Ball) == "50" and chance({ wild = true, baby = true }, Ball) == "65 Young15",
        "受傷：round((1 - 健康) × 30)（0.6 → +12、0 → +30，超過 1 不加）；幼崽 +15")
    me.sneak = false
    local behind = chance({ wild = true, unaware = true }, Ball)                       -- facing +y, me at -y: behind it
    local front = chance({ wild = true, unaware = true, fy = -1 }, Ball)              -- facing me
    local alerted = chance({ wild = true, fy = 1 }, Ball)                             -- behind it but alerted
    me.sneak = true
    local sneaking = chance({ wild = true, unaware = true, fy = -1 }, Ball)
    local sneakAlerted = chance({ wild = true, fy = -1 }, Ball)
    me.sneak = nil
    check(behind == "70 Unaware20" and front == "50" and alerted == "50" and sneaking == "70 Unaware20" and sneakAlerted == "50",
        "沒發現你：沒在警戒，而且在牠背後（夾角大於 90 度）或潛行才 +20；警戒中一律不加")
    check(chance({ wild = true, health = 0.5, baby = true, unaware = true }, Mega) == "100 Tier15 Injured15 Young15 Unaware20"
        and chance({ wild = true, health = 0.5, baby = true }, Mega, { WildCaptureChance = 10, WildCaptureInjuredBonus = 0,
            WildCaptureYoungBonus = 40 }) == "65 Tier15 Young40"
        and chance({ wild = true, health = 0.5, baby = true }, Legend, { WildCaptureChance = 0 }) == "0",
        "上限 100；沙盒加成 0＝關掉那項（不列）、可調大；基本 0 時加成救不回來（WILD_OFF）")

    -- capsules take vehicles, spheres animals: menu rules, the server's pack, the capture cursor
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 2 } }
    local hare = animal({ wild = true })
    local car = { getId = function() return 9 end }
    local p = player("p", 12, 9)
    local steamEmpty, ballEmpty = p.inv:AddItem(instanceItem(Steam.empty)), p.inv:AddItem(instanceItem(Ball.empty))
    local savedV = Rules.vehicleWhyNot
    Rules.vehicleWhyNot = function() return nil end
    check(Rules.packAnimalWhyNot(p, hare, Steam) == "WRONG_ITEM" and Rules.packAnimalWhyNot(p, hare, Ball) == nil
        and Rules.captureWhyNot(p, hare, true, Steam) == "WRONG_ITEM" and Rules.captureWhyNot(p, hare, true, Ball) == nil
        and Rules.captureWhyNot(p, car, false, Ball) == "WRONG_ITEM" and Rules.captureWhyNot(p, car, false, Steam) == nil
        and Rules.packWhyNot(p, car, Ball) == "WRONG_ITEM",
        "規則：膠囊收動物、帕魯球收車都是 WRONG_ITEM（選單、丟出抓取的游標與伺服器同一條）")
    Rules.vehicleWhyNot = savedV
    local byType = M.Pack.packAnimal(p, hare, { capsule = steamEmpty, typeId = "Steam" })
    local byItem = M.Pack.packAnimal(p, hare, { capsule = steamEmpty, typeId = "SphereBasic" })
    local sphereCar = M.Pack.pack(p, car, { type = Ball, empty = ballEmpty })
    check(byType.why == "WRONG_ITEM" and byItem.why == "WRONG_ITEM" and sphereCar.why == "WRONG_ITEM"
        and p.inv:getItemWithIDRecursiv(steamEmpty.id) == steamEmpty and p.inv:getItemWithIDRecursiv(ballEmpty.id) == ballEmpty,
        "伺服器：Pack.packAnimal 只收帕魯球（款式或那顆是膠囊都拒）、Pack.pack 只收膠囊，拒絕時什麼都不動")

    -- where the animal comes out: the faced square first, then the nearest to it; NO_ROOM when none fits
    SafeHouse = nil
    local r = player("r", 10, 10)
    r.fx, r.fy = 1, 0 -- facing east
    local function spot() local x, y = Rules.releaseSpot(r); return x and (x .. "," .. y) or y end
    local first = spot()
    sq(11, 10).free = false
    local second = spot()
    local ring = {}
    for dx = -1, 1 do for dy = -1, 1 do if dx ~= 0 or dy ~= 0 then ring[#ring + 1] = sq(10 + dx, 10 + dy) end end end
    for _, s in ipairs(ring) do s.free = false end
    sq(9, 11).free = true
    local last = spot()
    sq(9, 11).water = true
    local none = spot()
    sq(9, 11).water = nil
    for _, s in ipairs(ring) do s.free = true end
    losBlocked = true
    local blind = spot()
    losBlocked = false
    SafeHouse = { getSafehouseList = function() return javaList({ 1 }) end,
        isSafehouseAllowInteract = function(s) return not (s:getX() == 11 and s:getY() == 10) end }
    local house = spot()
    SafeHouse = nil
    check(first == "11,10" and second == "11,9" and last == "9,11" and none == "NO_ROOM" and blind == "NO_ROOM" and house == "11,9",
        "放出的位置：面向的那格（東 11,10）優先，擋住就換最接近面向的（11,9），只剩背後也可以；八格都不行（水、家具、看不到）NO_ROOM；別人的安全屋那格跳過")

    -- Play.release: intent, the spot, the landing at once (press path); refusals keep the sphere
    local scheduled, savedSchedule = {}, Throw.schedule
    Throw.schedule = function(pp, at) scheduled[#scheduled + 1] = { p = pp, at = at } end
    local function loaded(t, owner)
        local it = owner.inv:AddItem(instanceItem(t.loaded))
        Store.write(it.id, { kind = "animal", animal = { type = "rabbit", breed = "swamp", name = "Hop", animalId = 77 },
            state = "PACKED", settled = true, packedBy = "r", history = { { t = 1, ev = "PACKED", x = 5, y = 5, z = 0, animal = 77 } } })
        return it
    end
    local function lastSent() local s = sent[#sent]; return s and s[4] or {} end
    local ball = loaded(Mega, r)
    quiet = true
    local noIntent = Play.release(r, ball)
    clientCommand(M.MODULE, "intent", r, { kind = "release", id = ball.id })
    local ok = Play.release(r, ball)
    r.vehicle = {}
    clientCommand(M.MODULE, "intent", r, { kind = "release", id = ball.id })
    local inCar = Play.release(r, ball)
    local carSent = lastSent()
    r.vehicle = nil
    for _, s in ipairs(ring) do s.free = false end
    clientCommand(M.MODULE, "intent", r, { kind = "release", id = ball.id })
    local full = Play.release(r, ball)
    local fullSent = lastSent()
    for _, s in ipairs(ring) do s.free = true end
    local capsule = r.inv:AddItem(instanceItem(Steam.loaded))
    clientCommand(M.MODULE, "intent", r, { kind = "release", id = capsule.id })
    local notSphere = Play.release(r, capsule)
    -- a loaded sphere is never thrown nor pressed, even with a forged intent
    clientCommand(M.MODULE, "intent", r, { kind = "throw", id = ball.id })
    local thrown = Play.throw({ character = r, item = ball, x = 14, y = 10, z = 0 })
    local throwSent = lastSent()
    local savedWorld = ball.getWorldItem
    ball.getWorldItem = function() return { getSquare = function() return sq(11, 10) end } end
    clientCommand(M.MODULE, "intent", r, { kind = "press", id = ball.id, seq = 1 })
    local pressed = Play.press(r, ball.id, 12, 10, 0, 1)
    local pressSent = lastSent()
    ball.getWorldItem = savedWorld
    quiet = false
    local sp = scheduled[1] and scheduled[1].p or {}
    check(noIntent == false and ok == true and #scheduled == 1 and sp.mode == "release" and sp.x == 11 and sp.y == 10
        and sp.capsuleId == ball.id and scheduled[1].at == nowMs,
        "Play.release：要有 release intent；排一次 mode=release 的落地，就在面向那格、馬上（照按按鈕的流程）")
    check(inCar == false and carSent.why == "IN_VEHICLE" and full == false and fullSent.why == "NO_ROOM" and fullSent.mode == "release"
        and notSphere == false and #scheduled == 1 and r.inv:getItemWithIDRecursiv(ball.id) == ball,
        "在車上不能放（IN_VEHICLE）；四周都擋住回 NO_ROOM；膠囊不能「放出」；帕魯球都留在背包")
    check(thrown == false and throwSent.why == "WRONG_ITEM" and pressed == false and pressSent.why == "WRONG_ITEM" and #scheduled == 1,
        "硬送裝了動物的帕魯球的 throw／press intent：伺服器拒絕 WRONG_ITEM，不排落地")
    Throw.schedule = savedSchedule

    -- the landing: Unpack as for a capsule; ReturnEmptySphere gives back an empty sphere of the same tier
    local savedSpawn, savedFx, savedOnline = Unpack.spawn, M.Fx.broadcast, getOnlinePlayers
    local fx = {}
    Unpack.spawn = function(_, square)
        return { getSquare = function() return square end, getAnimalID = function() return 77 end,
            getOnlineID = function() return 701 end }, { home = 0, other = 0, ground = 0 }
    end
    M.Fx.broadcast = function(kind, args) fx[#fx + 1] = { kind, args } end
    getOnlinePlayers = function() return javaList({ r }) end
    SandboxVars = { MinidoracatPackThrow = {} }
    quiet = true
    Throw.land(sp)
    local landed, megaBack = lastSent(), r.inv:getCountTypeRecurse(Mega.empty)
    SandboxVars.MinidoracatPackThrow.ReturnEmptySphere = false
    local legend = loaded(Legend, r)
    Throw.land({ player = r, capsuleId = legend.id, x = 11, y = 10, z = 0, mode = "release", dir = "E" })
    local noBack = lastSent()
    -- the two options are independent: capsules follow ReturnEmptyCapsule, spheres ReturnEmptySphere
    SandboxVars.MinidoracatPackThrow = { ReturnEmptyCapsule = false }
    local mega2 = loaded(Mega, r)
    Throw.land({ player = r, capsuleId = mega2.id, x = 12, y = 10, z = 0, mode = "release", dir = "E" })
    local sphereStill = lastSent()
    local capOff = Unpack.unpack(r, loaded(Steam, r), getCell():getGridSquare(13, 10, 0), "E")
    local steamAfterOff = r.inv:getCountTypeRecurse(Steam.empty)
    SandboxVars.MinidoracatPackThrow = { ReturnEmptySphere = false }
    local capOn = Unpack.unpack(r, loaded(Steam, r), getCell():getGridSquare(14, 10, 0), "E")
    local steamAfterOn = r.inv:getCountTypeRecurse(Steam.empty)
    quiet = false
    check(landed.ok and landed.mode == "release" and landed.kind == "animal" and landed.type == "SphereMega" and landed.returned
        and r.inv:getItemWithIDRecursiv(ball.id) == nil and megaBack == 1
        and Store.read(ball.id).state == "UNPACKED" and fx[1] and fx[1][1] == "unpack" and fx[1][2].style == Mega.index
        and fx[1][2].capsuleId == ball.id,
        "放出落地：紀錄 UNPACKED、帕魯球拿走、還一顆空的高級帕魯球（同等級），特效用它的款式（科幻）、帶那顆的編號")
    check(noBack.ok and not noBack.returned and r.inv:getCountTypeRecurse(Legend.empty) == 0,
        "ReturnEmptySphere 關掉時不還空帕魯球")
    check(sphereStill.ok and sphereStill.returned and capOff.ok and not capOff.returned and capOn.ok and capOn.returned
        and steamAfterOn == steamAfterOff + 1 and M.Rules.returnsEmpty(Steam) and not M.Rules.returnsEmpty(Mega),
        "兩個設定互不影響：ReturnEmptyCapsule 關、帕魯球照還；ReturnEmptySphere 關、膠囊照還（伺服器 Unpack 與 Rules.returnsEmpty）")
    check(Mega.smoke == M.TYPE_BY_ID.SciFi.smoke and Mega.pop == M.TYPE_BY_ID.SciFi.pop and Mega.pack == M.TYPE_BY_ID.SciFi.pack,
        "帕魯球的煙霧與音效＝科幻款")
    Unpack.spawn, M.Fx.broadcast, getOnlinePlayers = savedSpawn, savedFx, savedOnline
    SandboxVars = nil
end
sphereCases()

print("袋子裡的膠囊與帕魯球：不必搬進主背包就能丟、抓、放（M.carries）；裝車膠囊的貨物、不在身上的一律不行")
do (function() -- 獨立函式：主程式的 local 已到 200 個上限
    local Steam, Mega, Throw, Unpack = M.TYPE_BY_ID.Steam, M.TYPE_BY_ID.SphereMega, M.Throw, M.Unpack
    local saved = { base = ISBaseTimedAction, schedule = Throw.schedule, spawn = Unpack.spawn, fx = M.Fx.broadcast,
        online = getOnlinePlayers, find = Footprint.find, capWhy = Rules.captureWhyNot, pack = M.Pack.pack }
    ISBaseTimedAction = { derive = function(self, name) return setmetatable({ Type = name }, { __index = self }) end }
    loaded["TimedActions/ISBaseTimedAction"] = true
    loadfile(MEDIA .. "/shared/TimedActions/ISThrowCapsuleAction.lua")()
    loadfile(MEDIA .. "/shared/TimedActions/ISReleaseSphereAction.lua")()
    ISBaseTimedAction, loaded["TimedActions/ISBaseTimedAction"] = saved.base, nil
    local scheduled, spawns, packed, players, flights = {}, 0, {}, {}, 0
    Throw.schedule = function(p) scheduled[#scheduled + 1] = p end
    Unpack.spawn = function(_, square)
        spawns = spawns + 1
        return { getSquare = function() return square end, getAnimalID = function() return 88 end,
            getOnlineID = function() return 702 end }, { home = 0, other = 0, ground = 0 }
    end
    local misses = {}
    M.Fx.broadcast = function(kind, args)
        if kind == "flight" then flights = flights + 1 elseif kind == "miss" then misses[#misses + 1] = args.capsuleId end
    end
    getOnlinePlayers = function() return javaList(players) end
    SandboxVars = { MinidoracatPackThrow = {} }
    SafeHouse = nil
    local function carrier(name)
        local p = newPlayer(name, false)
        function p:getX() return 3.5 end
        function p:getY() return 3.5 end
        function p:getCurrentSquare() return sq(3, 3) end
        players[#players + 1] = p
        return p
    end
    local function bagIn(container) return container:AddItem(instanceItem("Base.Bag_Schoolbag")) end
    -- a loaded capsule or sphere in `container` with a settled PACKED record (an animal: the landing needs one square)
    local function loadedIn(container, t)
        local it = container:AddItem(instanceItem(t.loaded))
        Store.write(it.id, { kind = "animal", animal = { type = "rabbit", breed = "swamp", animalId = 88 }, state = "PACKED",
            settled = true, packedBy = "x", history = { { t = 1, ev = "PACKED", x = 5, y = 5, z = 0, animal = 88 } } })
        return it
    end
    local function throwOf(p, item) -- the action as the server rebuilds it: aimed two squares east
        return setmetatable({ character = p, item = item, x = 5, y = 3, z = 0 }, { __index = ISThrowCapsuleAction })
    end
    local function releaseOf(p, item)
        return setmetatable({ character = p, item = item }, { __index = ISReleaseSphereAction })
    end
    local function intent(p, kind, item, cap)
        clientCommand(M.MODULE, "intent", p, { kind = kind, id = item.id, target = cap and "vehicle", tid = cap })
    end
    local function lastSent() local s = sent[#sent]; return s and s[4] or {} end
    local say = check -- the server's log lines stay quiet, the verdicts print
    local function check(ok, label) quiet = false; say(ok, label); quiet = true end
    quiet = true

    -- a loaded capsule in a worn bag: valid, scheduled once, lands; the capsule leaves the bag, the empty one comes back
    local a = carrier("bagger")
    local bag = bagIn(a.inv)
    local cap = loadedIn(bag.inv, Steam)
    local act = throwOf(a, cap)
    local valid = act:isValid()
    intent(a, "throw", cap)
    local ok = Play.throw(act)
    Throw.land(scheduled[1] or { player = a, capsuleId = 0, x = 5, y = 3, z = 0, mode = "throw" })
    local landed, back = lastSent(), a.inv:getFirstTypeRecurse(Steam.empty)
    check(valid == true and ok == true and #scheduled == 1 and landed.ok == true and cap.container == nil and bag.inv:isEmpty()
        and Store.read(cap.id).state == "UNPACKED" and back ~= nil and back.container == a.inv,
        "裝好的膠囊在書包裡直接丟：動作有效、排一次落地、展開後膠囊離開書包，空膠囊還到主背包（why=" .. tostring(landed.why) .. "）")

    -- two bags deep
    local deep = loadedIn(bagIn(bag.inv).inv, Steam)
    intent(a, "throw", deep)
    check(throwOf(a, deep):isValid() == true and Play.throw(throwOf(a, deep)) == true and #scheduled == 2, "袋中袋（兩層）裡的膠囊也能丟")

    -- an empty capsule in the bag thrown at a vehicle: the catch uses that very capsule; a miss drops it out of the bag
    local truck = { getId = function() return 601 end }
    Footprint.find = function() return truck end
    Rules.captureWhyNot = function() return nil end
    M.Pack.pack = function(_, v, opts) packed[#packed + 1] = { v, opts }; return { ok = true, capsuleId = 779 } end
    local empty = bag.inv:AddItem(instanceItem(Steam.empty))
    local emptyValid = throwOf(a, empty):isValid()
    intent(a, "capture", empty, 601)
    local caught = Play.throw(throwOf(a, empty))
    local cp = scheduled[3] or {}
    Throw.land(cp)
    Footprint.find = function() return nil end -- the target left before the landing
    local drops = {}
    sq(5, 3).AddWorldInventoryItem = function(_, it) drops[#drops + 1] = it end
    Throw.land(cp)
    local missSent = lastSent()
    sq(5, 3).AddWorldInventoryItem = nil
    check(emptyValid == true and caught == true and cp.mode == "capture" and packed[1] and packed[1][1] == truck
        and packed[1][2].empty == empty, "空膠囊在書包裡丟出抓取：動作有效、排落地，Pack.pack 拿到的就是書包裡那顆")
    check(missSent.why == "NO_TARGET" and missSent.dropped == true and drops[1] == empty and empty.container == nil,
        "書包裡的空膠囊沒中：從書包拿出來、掉在落點")

    -- a loaded sphere in the bag: released next to the player; the same tier comes back to the main inventory
    local ball = loadedIn(bag.inv, Mega)
    local ballValid = releaseOf(a, ball):isValid()
    intent(a, "release", ball)
    local let = Play.release(a, ball)
    local rp = scheduled[4] or {}
    Throw.land(rp)
    local out, megaBack = lastSent(), a.inv:getFirstTypeRecurse(Mega.empty)
    check(ballValid == true and let == true and rp.mode == "release" and out.ok == true and ball.container == nil
        and megaBack ~= nil and megaBack.container == a.inv,
        "帕魯球在書包裡直接放出：動作有效、落地後球離開書包，同級空球還到主背包（why=" .. tostring(out.why) .. "）")

    -- cargo lock: nothing inside a loaded capsule is thrown, captured with or released, forged intents included;
    -- with the capsule in the main inventory, then in the bag
    local n, spawned = #scheduled, spawns
    for _, where in ipairs({ a.inv, bag.inv }) do
        local holder = loadedIn(where, Steam)
        local b, e, s = loadedIn(holder.inv, Steam), holder.inv:AddItem(instanceItem(Steam.empty)), loadedIn(holder.inv, Mega)
        local anyValid = throwOf(a, b):isValid() or throwOf(a, e):isValid() or releaseOf(a, s):isValid()
        Footprint.find = function() return truck end
        intent(a, "throw", b); intent(a, "capture", e, 601); intent(a, "release", s)
        local forged = Play.throw(throwOf(a, b)) or Play.throw(throwOf(a, e)) or Play.release(a, s)
        check(anyValid == false and forged == false and #scheduled == n and b.container == holder.inv and e.container == holder.inv
            and s.container == holder.inv and Store.read(b.id).state == "PACKED" and Store.read(s.id).state == "PACKED",
            "貨物鎖：裝車膠囊（在" .. (where == a.inv and "主背包" or "書包") .. "）裡的膠囊、空膠囊、帕魯球都不能丟、抓、放，硬送 intent 也被拒，東西不動")
        where:Remove(holder)
    end

    -- not carried: in a bag nobody holds, on another player. A real intent gets one answer; nothing flies
    local other = carrier("other")
    local loose, theirs = loadedIn(instanceItem("Base.Bag_Schoolbag").inv, Steam), loadedIn(other.inv, Steam)
    intent(a, "throw", loose); intent(a, "throw", theirs)
    local flightsBefore, sentBefore = flights, #sent
    Play.released(throwOf(a, loose))
    local looseThrown = Play.throw(throwOf(a, loose))
    local looseSent, looseCount = lastSent(), #sent - sentBefore
    local theirsThrown = Play.throw(throwOf(a, theirs))
    local theirsSent, theirsCount = lastSent(), #sent - sentBefore
    check(throwOf(a, loose):isValid() == false and throwOf(a, theirs):isValid() == false and looseThrown == false
        and theirsThrown == false and #scheduled == n, "不在自己身上的膠囊（沒人拿的袋子裡、別人身上）不能丟")
    check(flights == flightsBefore and looseCount == 1 and looseSent.why == "NO_CAPSULE" and looseSent.capsuleId == loose.id
        and looseSent.mode == "throw" and theirsCount == 2 and theirsSent.capsuleId == theirs.id
        and Play.throw(throwOf(a, loose)) == false and Play.throw(throwOf(a, theirs)) == false and #sent == sentBefore + 2,
        "丟的時候膠囊已不在身上：不畫飛行，每顆各回一次 NO_CAPSULE（帶那顆的編號）；intent 用掉後再送不再回")

    -- how deep. MP: what the server can tell the client about (15 bags between the item and the main inventory);
    -- alone: as far as the landing finds it (16)
    local function nested(depth)
        local c = a.inv
        for _ = 1, depth do c = bagIn(c).inv end
        return loadedIn(c, Steam)
    end
    local mp15, mp16 = throwOf(a, nested(15)):isValid(), throwOf(a, nested(16)):isValid()
    local savedServer = isServer
    isServer = function() return false end
    local sp16, sp17 = throwOf(a, nested(16)):isValid(), throwOf(a, nested(17)):isValid()
    -- a bag that keeps an old owner as parent (once attached, then handed over): alone the one who really holds it;
    -- in MP nobody, as the server would sync the removal to the old owner
    local handed = bagIn(other.inv)
    handed.inv.owner = a
    local stale = loadedIn(handed.inv, Steam)
    local spOld, spNew = M.carries(a, stale), M.carries(other, stale)
    isServer = savedServer
    check(mp15 == true and mp16 == false and sp16 == true and sp17 == false,
        "袋子層數：MP 最多 15 層（第 16 層伺服器沒辦法把移除同步給玩家），單人 16 層（落地找得到的範圍）")
    check(spOld == false and spNew == true and M.carries(a, stale) == false and M.carries(other, stale) == false,
        "袋子的 parent 還留著前一個人（掛載過再轉手）：看實際在誰的背包；MP 兩邊都不算（同步會送錯人）")

    -- while it flies the bag goes back among a loaded capsule's cargo (Guard), or leaves the player: nothing lands,
    -- nothing is taken, one answer each
    local bag2 = bagIn(a.inv)
    local late, lateEmpty = loadedIn(bag2.inv, Steam), bag2.inv:AddItem(instanceItem(Steam.empty))
    Footprint.find = function() return truck end
    intent(a, "throw", late); intent(a, "capture", lateEmpty, 601)
    local flew = Play.throw(throwOf(a, late)) and Play.throw(throwOf(a, lateEmpty))
    local pThrow, pCapture = scheduled[#scheduled - 1], scheduled[#scheduled]
    local holder = loadedIn(a.inv, Steam)
    a.inv:Remove(bag2)
    holder.inv:AddItem(bag2)
    local packedBefore = #packed
    sentBefore = #sent
    Throw.land(pThrow)
    local cargoThrow = lastSent()
    Throw.land(pCapture)
    local cargoCapture = lastSent()
    check(flew == true and #sent == sentBefore + 2 and cargoThrow.why == "NO_CAPSULE" and cargoThrow.capsuleId == late.id
        and cargoCapture.why == "NO_CAPSULE" and cargoCapture.capsuleId == lateEmpty.id and #packed == packedBefore
        and late.container == bag2.inv and lateEmpty.container == bag2.inv and Store.read(late.id).state == "PACKED"
        and spawns == spawned,
        "飛行中袋子被放回裝車膠囊的貨物：落地各回一次 NO_CAPSULE，膠囊與空膠囊都還在袋子裡、紀錄 PACKED、沒收車也沒生東西")
    holder.inv:Remove(bag2)
    intent(a, "throw", late)
    a.inv:AddItem(bag2)
    local flewAgain = Play.throw(throwOf(a, late))
    a.inv:Remove(bag2)
    sentBefore = #sent
    Throw.land(scheduled[#scheduled])
    local lateSent = lastSent()
    check(flewAgain == true and #sent == sentBefore + 1 and sent[#sent][1] == a and sent[#sent][3] == "landed"
        and lateSent.ok == false and lateSent.why == "NO_CAPSULE" and lateSent.capsuleId == late.id and lateSent.mode == "throw"
        and late.container == bag2.inv and Store.read(late.id).state == "PACKED" and spawns == spawned,
        "飛行中袋子離身：落地回一次 NO_CAPSULE（這顆的），膠囊還在袋子裡、紀錄 PACKED、沒生東西")

    -- the release already showed it flying, then the bag left before complete: that flight ends, one answer
    a.inv:AddItem(bag2)
    intent(a, "throw", late)
    local act = throwOf(a, late)
    flightsBefore = flights
    Play.released(act)
    a.inv:Remove(bag2)
    local missBefore = #misses
    sentBefore = #sent
    local afterRelease = Play.throw(act)
    check(flights == flightsBefore + 1 and afterRelease == false and #misses == missBefore + 1 and misses[#misses] == late.id
        and #sent == sentBefore + 1 and lastSent().why == "NO_CAPSULE" and lastSent().capsuleId == late.id,
        "放手後、完成前袋子離身：已畫的飛行收掉（一次 miss，這顆的），回一次 NO_CAPSULE")

    -- the same, but the client saw it first and stopped the action: complete() never runs, the server's serverStop
    -- answers once; a plain cancel (still carried) answers nothing
    a.inv:AddItem(bag2)
    intent(a, "throw", late)
    local cancelled = throwOf(a, late)
    Play.released(cancelled)
    missBefore, sentBefore = #misses, #sent
    cancelled:serverStop()
    local plainCancel = #misses == missBefore and #sent == sentBefore
    a.inv:Remove(bag2)
    local invalid = cancelled:isValid() == false
    cancelled:serverStop()
    local once = #misses == missBefore + 1 and misses[#misses] == late.id and #sent == sentBefore + 1
        and lastSent().why == "NO_CAPSULE" and lastSent().capsuleId == late.id and lastSent().mode == "throw"
    cancelled:serverStop()
    check(plainCancel and invalid and once and #misses == missBefore + 1 and #sent == sentBefore + 1,
        "MP 放手後袋子離身、動作被停掉（complete 沒跑）：serverStop 收掉飛行、回一次 NO_CAPSULE，再停不再回；還在身上的一般取消不回")

    -- alone there is no serverStop: stop() answers, and the base stop still runs. When complete() already answered
    -- (the clip's end and a forced stop in one update: the engine runs both) the stop stays quiet
    a.inv:AddItem(bag2)
    local savedBase, savedCmd, baseStops, spSent = ISBaseTimedAction, M.onServerCommand, 0, {}
    ISBaseTimedAction = { stop = function() baseStops = baseStops + 1 end }
    M.onServerCommand = function(_, args) spSent[#spSent + 1] = args end
    isServer = function() return false end
    local alone, both = throwOf(a, late), throwOf(a, late)
    Play.released(alone)
    Play.released(both)
    a.inv:Remove(bag2)
    missBefore = #misses
    alone:stop()
    local aloneOk = #misses == missBefore + 1 and #spSent == 1 and spSent[1].why == "NO_CAPSULE"
        and spSent[1].capsuleId == late.id and baseStops == 1
    both:complete()
    local completed = #misses == missBefore + 2 and #spSent == 2
    both:stop()
    isServer, M.onServerCommand, ISBaseTimedAction = savedServer, savedCmd, savedBase
    check(aloneOk and completed and #misses == missBefore + 2 and #spSent == 2 and baseStops == 2,
        "單人放手後袋子離身：stop 收掉飛行、回一次 NO_CAPSULE，原版的 stop 照跑；complete 已經回過時 stop 不再回")

    quiet = false
    Throw.schedule, Unpack.spawn, M.Fx.broadcast, getOnlinePlayers = saved.schedule, saved.spawn, saved.fx, saved.online
    Footprint.find, Rules.captureWhyNot, M.Pack.pack = saved.find, saved.capWhy, saved.pack
    SandboxVars = nil
end)() end

print("Notify：Toast 沒有第二行時只寫一次")
local function toastCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved, shown, dialogs = MinidoracatUI, {}, {}
    MinidoracatUI = { v1 = { API_MAJOR = 1, API_REVISION = 18, CAPABILITIES = { toast = true, dialog = true },
        Toast = { show = function(o) shown[#shown + 1] = o end },
        Dialog = { show = function(o) dialogs[#dialogs + 1] = o end } } }
    loaded["MinidoracatUI/V1"] = true
    -- Info and Effects pull in vanilla UI classes; the toast only needs the animal's name
    loaded["MinidoracatPackThrow/Info"], loaded["MinidoracatPackThrow/Effects"] = true, true
    local savedInfo = M.Info
    M.Info = { animalName = function(a) return a.name end, itemName = function(ft) return "name:" .. tostring(ft) end }
    require "MinidoracatPackThrow/Notify"
    -- unpacked with ReturnEmptyCapsule off (no "empty capsule is back" line), then on
    local cow = { type = "cow", name = "E2E Bessie" }
    M.onServerCommand("landed", { ok = true, mode = "throw", kind = "animal", animal = cow })
    M.onServerCommand("landed", { ok = true, mode = "throw", kind = "animal", animal = cow, returned = true })
    local one, two = shown[1] or {}, shown[2] or {}
    check(#shown == 2 and one.title == nil and one.message == "IGUI_MinidoracatPackThrow_Unpacked"
        and two.title == "IGUI_MinidoracatPackThrow_Unpacked" and two.message == "IGUI_MinidoracatPackThrow_EmptyBack",
        "展開的 Toast：ReturnEmptyCapsule 關掉時只有一行（標題不再當內文重複），開著時標題＋空膠囊回來")
    -- a missed capture: the reason goes in the message, which wraps; the title is one line the framework never wraps
    -- (the French reason ran past the toast's edge, vcap-capture-fr-1013r)
    local savedText, savedOrNull = getText, getTextOrNull
    getText = function(key, a) return a and (key .. "(" .. a .. ")") or key end
    -- like the game: getTextOrNull is nil for a key no file has (only these _VEHICLE / _RELEASE variants exist)
    local real = { IGUI_MinidoracatPackThrow_Why_WRONG_ITEM_VEHICLE = true, IGUI_MinidoracatPackThrow_Why_WRONG_ITEM_RELEASE = true,
        IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_RELEASE = true, IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_VEHICLE = true }
    getTextOrNull = function(key)
        if (key:find("_VEHICLE$") or key:find("_RELEASE$")) and not real[key] then return nil end
        return key
    end
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "NO_TARGET", dropped = true })
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "TOO_FAR" })
    -- a wild animal that broke free (ESCAPED) says the chance it had, thrown or by menu; the tooltip row for a wild
    -- animal only, and none while wild ones are switched off (WILD_OFF is the reason row then)
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "ESCAPED", chance = 35, dropped = true })
    M.onServerCommand("packed", { ok = false, kind = "animal", why = "ESCAPED", chance = 35 })
    SandboxVars = { MinidoracatPackThrow = { WildCaptureChance = 35 } }
    local me = newPlayer("me", false)
    local function beast(o)
        local a = { isWild = function() return o.wild == true end, getHealth = function() return o.health or 1 end,
            isBaby = function() return o.baby == true end, isAlerted = function() return true end,
            getForwardDirectionX = function() return 0 end, getForwardDirectionY = function() return 1 end,
            getX = function() return 100.5 end, getY = function() return 199.5 end }
        return a
    end
    local wildOne, tameOne, Ball = beast({ wild = true }), beast({}), M.FIRST_SPHERE
    local row, tameRow = M.Notify.chanceRows(me, wildOne, Ball), M.Notify.chanceRows(me, tameOne, Ball)
    SandboxVars.MinidoracatPackThrow.WildCaptureChance = 0
    local offRow = M.Notify.chanceRows(me, wildOne, Ball)
    -- WildCaptureFailConsumes on: the row warns a miss takes the sphere (not at 100: no miss); a consumed escape says
    -- the sphere is gone instead of where it lies
    SandboxVars.MinidoracatPackThrow = { WildCaptureChance = 35, WildCaptureFailConsumes = true }
    local goneRow = M.Notify.chanceRows(me, wildOne, Ball)
    SandboxVars.MinidoracatPackThrow.WildCaptureChance = 100
    local sureRow = M.Notify.chanceRows(me, wildOne, Ball)
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "ESCAPED", chance = 35, consumed = true })
    M.onServerCommand("packed", { ok = false, kind = "animal", why = "ESCAPED", chance = 35, consumed = true })
    SandboxVars = nil
    local goneToast, goneDlg = shown[6] or {}, dialogs[2] or {}
    check(goneRow:find("IGUI_MinidoracatPackThrow_WildChanceGone(35)", 1, true) ~= nil
        and sureRow:find("IGUI_MinidoracatPackThrow_WildChance(100)", 1, true) ~= nil and row:find("Gone", 1, true) == nil
        and goneToast.title == "IGUI_MinidoracatPackThrow_CaptureFailed"
        and goneToast.message == "IGUI_MinidoracatPackThrow_EscapedGone(35)"
        and goneDlg.text == "IGUI_MinidoracatPackThrow_EscapedGone(35)",
        "沒抓到時膠囊消失：開著時成功率列加「沒抓到膠囊會消失」（100 不加、關著不加）；掙脫的 Toast 與對話框寫膠囊也消失了")
    -- the factor row under the chance: the tier by its item name, then the non-zero bonuses
    SandboxVars = { MinidoracatPackThrow = { WildCaptureChance = 40 } }
    local mega = M.TYPE_BY_ID.SphereMega
    local factorRow = M.Notify.chanceRows(me, beast({ wild = true, health = 0.5, baby = true }), mega)
    local plainRow = M.Notify.chanceRows(me, wildOne, Ball)
    -- WRONG_ITEM: a capsule at an animal says "use a Pal Sphere", a sphere at a vehicle its own line; a release refused
    M.onServerCommand("packed", { ok = false, kind = "animal", why = "WRONG_ITEM" })
    M.onServerCommand("packed", { ok = false, why = "WRONG_ITEM" })
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "WRONG_ITEM", kind = "animal" })
    M.onServerCommand("landed", { ok = false, mode = "release", why = "NO_ROOM", kind = "animal" })
    M.onServerCommand("landed", { ok = true, mode = "release", kind = "animal", animal = cow, returned = true, type = "SphereMega" })
    M.onServerCommand("landed", { ok = false, mode = "throw", why = "WRONG_ITEM", capsuleId = 5 }) -- a forged sphere throw
    SandboxVars = nil
    local n = #dialogs
    local animalDlg, vehicleDlg, roomDlg = dialogs[n - 3] or {}, dialogs[n - 2] or {}, dialogs[n - 1] or {}
    local throwDlg = dialogs[n] or {}
    local wrongToast, releasedToast = shown[#shown - 1] or {}, shown[#shown] or {}
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "NO_CAPSULE", capsuleId = 5 })
    local goneCapture = shown[#shown] or {}
    check(goneCapture.title == "IGUI_MinidoracatPackThrow_CaptureFailed"
        and goneCapture.message == "IGUI_MinidoracatPackThrow_Why_NO_CAPSULE",
        "抓取的膠囊已不在身上（NO_CAPSULE）：只寫原因，不寫「還在背包裡」：" .. tostring(goneCapture.message))
    M.onServerCommand("landed", { ok = false, mode = "release", why = "ANIMAL_MISSING", kind = "animal", state = "PACKED", capsuleId = 5 })
    local missingDlg = dialogs[#dialogs] or {}
    check(missingDlg.title == "IGUI_MinidoracatPackThrow_ReleaseFailed"
        and missingDlg.text == "IGUI_MinidoracatPackThrow_Why_ANIMAL_MISSING",
        "放出時伺服器沒有這種動物：對話框「沒有放出動物」＋專屬原因：" .. tostring(missingDlg.text))
    M.onServerCommand("landed", { ok = false, mode = "throw", why = "SAFEHOUSE", feet = true, dropped = true, capsuleId = 5 })
    M.onServerCommand("landed", { ok = false, mode = "throw", why = "SAFEHOUSE", feet = true, dropped = false, capsuleId = 5 })
    local feetDlg, keptDlg = dialogs[#dialogs - 1] or {}, dialogs[#dialogs] or {}
    check(feetDlg.text == "IGUI_MinidoracatPackThrow_DroppedAtFeet(IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_RELEASE)"
        and keptDlg.text == "IGUI_MinidoracatPackThrow_CaptureKept(IGUI_MinidoracatPackThrow_Why_SAFEHOUSE_RELEASE)",
        "落地被安全屋拒絕的丟出：掉在腳邊寫「掉在你腳邊」，自己也站在安全屋裡寫「還在你的背包裡」：" .. tostring(keptDlg.text))
    check(factorRow:find("IGUI_MinidoracatPackThrow_WildChance(85)", 1, true) ~= nil
        and factorRow:find("IGUI_MinidoracatPackThrow_ChanceFactor(name:MinidoracatPackThrow.SphereMega)", 1, true) ~= nil
        and factorRow:find("IGUI_MinidoracatPackThrow_ChanceFactor(IGUI_MinidoracatPackThrow_Factor_Injured)", 1, true) ~= nil
        and factorRow:find("IGUI_MinidoracatPackThrow_ChanceFactor(IGUI_MinidoracatPackThrow_Factor_Young)", 1, true) ~= nil
        and factorRow:find("Unaware", 1, true) == nil and factorRow:find("IGUI_MinidoracatPackThrow_FactorSep", 1, true) ~= nil
        and plainRow:find("ChanceFactor", 1, true) == nil,
        "成功率列下面列出非 0 的加成（高級帕魯球、受傷、幼崽；40＋15＋15＋15＝85）；沒有加成就只有成功率一列")
    check(animalDlg.title == "IGUI_MinidoracatPackThrow_PackAnimalFailed" and animalDlg.text == "IGUI_MinidoracatPackThrow_Why_WRONG_ITEM"
        and vehicleDlg.title == "IGUI_MinidoracatPackThrow_PackFailed" and vehicleDlg.text == "IGUI_MinidoracatPackThrow_Why_WRONG_ITEM_VEHICLE"
        and wrongToast.message == "IGUI_MinidoracatPackThrow_CaptureKept(IGUI_MinidoracatPackThrow_Why_WRONG_ITEM)",
        "WRONG_ITEM：膠囊收動物寫「要用帕魯球」、帕魯球收車寫「帕魯球收不了車」（選單與抓取）")
    check(roomDlg.title == "IGUI_MinidoracatPackThrow_ReleaseFailed" and roomDlg.text == "IGUI_MinidoracatPackThrow_Why_NO_ROOM"
        and releasedToast.title == "IGUI_MinidoracatPackThrow_Released(E2E Bessie)"
        and releasedToast.message == "IGUI_MinidoracatPackThrow_SphereBack(name:MinidoracatPackThrow.SphereMega)"
        and throwDlg.title == "IGUI_MinidoracatPackThrow_ReleaseFailed" and throwDlg.text == "IGUI_MinidoracatPackThrow_Why_WRONG_ITEM_RELEASE",
        "放出：沒空地的對話框寫「沒有放出動物：旁邊沒有空地」；成功的 Toast 寫已放出與同等級的空帕魯球回來；"
            .. "硬送丟出帕魯球被拒的對話框也是「沒有放出動物」＋「從物品欄放出」")
    -- AVCS 擋下時權限列與 toast 寫 PermAvcsNo（PERM_TEXT 少一個 mode，選單會拼出 nil 而出錯）
    AVCS = { checkPermission = function() return { permissions = false, reason = "denied" } end }
    local avOk, avText = M.Notify.permission(newPlayer("thief", false), car)
    AVCS = nil
    check(avOk == false and avText == "IGUI_MinidoracatPackThrow_PermAvcsNo(IGUI_MVM_ActionShort_TOW)",
        "AVCS 認領給別人的車：權限列寫「這台車在 Another Vehicle Claim System 被別人認領了」")
    -- AVCS 自己出錯：車主也被擋，所以不寫「被別人認領了」
    AVCS = { checkPermission = function() error("AVCS.dbByPlayerID[owner] is nil") end }
    local aeOk, aeText = M.Notify.permission(newPlayer("owner", false), car)
    AVCS = nil
    check(aeOk == false and aeText == "IGUI_MinidoracatPackThrow_Why_NOT_ALLOWED", "AVCS 的判斷出錯：權限列只寫「你不能收這台車」")
    -- 原版不生鑰匙的車型：權限列寫「這種車本來就沒有鑰匙，誰都能收」（PERM_TEXT 少 KEYLESS，選單會拼出 nil 而出錯）
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 1 } }
    car.never = true
    local klOk, klText = M.Notify.permission(newPlayer("passerby", false), car)
    car.never = false
    SandboxVars = nil
    local enFile = assert(io.open(MEDIA .. "/shared/Translate/EN/IG_UI.json", "rb"))
    local enUi = M.Json.decode(enFile:read("*a"))
    enFile:close()
    check(klOk == true and string.find(klText, "IGUI_MinidoracatPackThrow_PermKeyless", 1, true) == 1
        and enUi["IGUI_MinidoracatPackThrow_PermKeyless"] ~= nil,
        "不生鑰匙的車型：權限列寫「這種車本來就沒有鑰匙，誰都能收」，翻譯檔有這個鍵")
    -- 伺服器拒收，這邊的資料卻還看成可以收（AVCS／VM 還沒同步到）：對話框不拿放行那一句當原因
    local savedGet, savedPlayer = getVehicleById, getPlayer
    getVehicleById, getPlayer = function() return car end, function() return newPlayer("late", false) end
    SandboxVars = { MinidoracatPackThrow = { PackPermission = 2 } }
    M.onServerCommand("packed", { ok = false, why = "NOT_ALLOWED", vehicleId = 4242 })
    local lateDlg = dialogs[#dialogs] or {}
    SandboxVars, getVehicleById, getPlayer = nil, savedGet, savedPlayer
    check(lateDlg.text == M.Notify.reason("NOT_ALLOWED", false, true) and not tostring(lateDlg.text):find("PermAny", 1, true),
        "伺服器拒收、客戶端看成可以收：對話框寫拒收的原因，不寫「任何人都能收」")
    getText, getTextOrNull = savedText, savedOrNull
    local drop, kept, esc, dlg = shown[3] or {}, shown[4] or {}, shown[5] or {}, dialogs[1] or {}
    check(drop.title == "IGUI_MinidoracatPackThrow_CaptureFailed"
        and drop.message == "IGUI_MinidoracatPackThrow_CaptureDropped(IGUI_MinidoracatPackThrow_Why_NO_TARGET)"
        and kept.title == "IGUI_MinidoracatPackThrow_CaptureFailed"
        and kept.message == "IGUI_MinidoracatPackThrow_CaptureKept(IGUI_MinidoracatPackThrow_Why_TOO_FAR)",
        "沒抓到的 Toast：標題只有「沒抓到」，原因和膠囊在哪都在會換行的內文")
    check(esc.title == "IGUI_MinidoracatPackThrow_CaptureFailed"
        and esc.message == "IGUI_MinidoracatPackThrow_CaptureDropped(IGUI_MinidoracatPackThrow_Why_ESCAPED(35))"
        and dlg.title == "IGUI_MinidoracatPackThrow_PackAnimalFailed" and dlg.text == "IGUI_MinidoracatPackThrow_Why_ESCAPED(35)",
        "野生動物掙脫：抓取的 Toast 與選單收的通知都寫出成功率")
    check(row:find("IGUI_MinidoracatPackThrow_WildChance(35)", 1, true) ~= nil and tameRow == "" and offRow == "",
        "成功率列：野生動物才有、寫出沙盒的成功率；家養動物與成功率 0 沒有")
    MinidoracatUI, M.Info = saved, savedInfo
end
toastCases()

print("Info：查詢合併成一批、伺服器丟掉的會重送；放出選單不用物品名（不會出現「放出：高級帕魯球：Hop」）")
local function infoCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { Info = M.Info, Events = Events, isClient = isClient, getText = getText, gsp = getSpecificPlayer,
        send = sendClientCommand }
    local ticks, batches, srv, refresh = {}, {}, nil, nil
    Events = setmetatable({ OnTickEvenPaused = { Add = function(fn) ticks[#ticks + 1] = fn end },
        OnServerCommand = { Add = function(fn) srv = srv or fn end },
        OnRefreshInventoryWindowContainers = { Add = function(fn) refresh = refresh or fn end } },
        { __index = function() return { Add = function() end } end })
    ISInventoryPane, ISInventoryPage = { refreshContainer = function() end }, { renderDirty = false }
    loaded["ISUI/ISInventoryPane"] = true
    isClient = function() return true end
    local me = newPlayer("me", false)
    getSpecificPlayer = function() return me end
    sendClientCommand = function(_, _, cmd, args) if cmd == "query" then batches[#batches + 1] = args.ids end end
    getText = function(key, a) return a and (key .. "(" .. tostring(a) .. ")") or key end
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Info.lua")()
    local Info = M.Info
    local function tick(ms) nowMs = nowMs + (ms or 0); for _, fn in ipairs(ticks) do fn() end end
    local function reply(items) srv(M.MODULE, "query", { items = items }) end
    -- three loaded items reach the inventory in the same tick (and one is asked twice)
    local got = { Info.get(501), Info.get(502), Info.get(503), Info.get(501) }
    tick(1)
    local first = batches[1] and table.concat(batches[1], ",") or "-"
    -- the server dropped that request (MIN_GAP_MS): nothing comes back; after RETRY_MS the same ids go again
    tick(Info.RETRY_MS - 10)
    local early = #batches
    tick(20)
    local again = batches[2] and table.concat(batches[2], ",") or "-"
    -- a new id within SEND_GAP_MS of the last batch waits for the gap, then goes alone
    Info.get(504)
    tick(Info.SEND_GAP_MS - 50)
    local gapped = #batches
    tick(60)
    local late = batches[3] and table.concat(batches[3], ",") or "-"
    reply({ { ok = true, id = 501, kind = "animal", animal = { name = "Hop" } }, { ok = false, id = 502, why = "FAR" },
        { ok = true, id = 503, kind = "animal", animal = { name = "Kit" } }, { ok = true, id = 504, kind = "animal",
        animal = { name = "Bun" } } })
    tick(Info.RETRY_MS + 10)
    check(#got == 0 and first == "501,502,503" and early == 1 and again == "501,502,503" and gapped == 2 and late == "504"
        and #batches == 3 and Info.get(501).ok and Info.get(502).why == "FAR",
        "同一個 tick 的三顆合成一個請求（同一顆只問一次）；伺服器丟掉時 RETRY_MS 後整批重送；間隔不到 SEND_GAP_MS 先等；回覆後不再重送")
    tick(Info.FAR_MS)
    local stillFar = Info.get(502)
    tick(1)
    local reask = batches[4] and table.concat(batches[4], ",") or "-"
    reply({ { ok = true, id = 502, kind = "animal", animal = { name = "Fay" } } })
    check(stillFar and stillFar.why == "FAR" and reask == "502" and Info.get(502).ok,
        "「不在你身邊」不會一直記著：過 FAR_MS 再用到就重問，問到之前照舊顯示")
    Info.drop(502)
    Info.get(502)
    tick(Info.SEND_GAP_MS)
    reply({ { ok = false, id = 502, why = "FAR" } })
    local asks = #batches
    nowMs = nowMs - 3600000 -- 這台電腦的時鐘被往回校正一小時
    Info.get(502)
    tick(0)
    local backwards = #batches - asks
    nowMs = nowMs + 3600000
    reply({ { ok = true, id = 502, kind = "animal", animal = { name = "Fay" } } })
    check(backwards == 1, "時鐘往回跳：「不在你身邊」照樣重問，而且只問一次")
    Info.drop(501)
    check(Info.knownName(501) == "Hop" and Info.get(501) == nil and Info.knownName(505) == nil,
        "紀錄改寫丟掉快取後，這個客戶端讀過的名字照樣記得（Info.knownName）")

    tick(Info.SEND_GAP_MS)
    -- SP：視窗一次列出很多顆時，一幀只讀額度內的，其餘之後的幀補；單顆互動（Info.get）永遠當場回
    isClient = function() return false end
    local realReader, realName = getFileReader, Info.itemName
    getFileReader = function(...) nowMs = nowMs + 5; return realReader(...) end
    Info.itemName = function() return "Capsule" end
    local caps = {}
    quiet = true
    for i = 1, 12 do
        caps[i] = instanceItem(M.TYPES[1].loaded)
        caps[i].getName = function(self) return self.name or "?" end
        caps[i].setName = function(self, n) self.name = n end
        me.inv:AddItem(caps[i])
        Store.write(caps[i].id, { state = "PACKED", settled = true, kind = "animal", animal = { name = "Pet" .. i }, history = {} })
    end
    Store._resetForTests()
    local function shown()
        local n = 0
        for _, c in ipairs(caps) do if c.name then n = n + 1 end end
        return n
    end
    refresh({ backpacks = { { inventory = me.inv } } }, "end")
    local firstFrame = shown()
    local direct = Info.get(caps[12].id)
    local frames, stolen = 0, 0
    while shown() < 12 and frames < 20 do
        frames = frames + 1
        ISInventoryPage.renderDirty = false
        for _, fn in ipairs(ticks) do fn() end
        Store.tickDone() -- 實機的順序：Info 的 tick、Guard.tick（收尾歸零）、畫面重整
        local t0 = nowMs
        if ISInventoryPage.renderDirty then refresh({ backpacks = { { inventory = me.inv } } }, "end") end
        stolen = stolen + (nowMs - t0)
    end
    quiet = false
    getFileReader, Info.itemName = realReader, realName
    isClient = function() return true end
    for _, c in ipairs(caps) do me.inv:Remove(c) end
    Store._resetForTests()
    check(firstFrame >= 1 and firstFrame < 12 and direct and direct.ok and shown() == 12 and frames > 1,
        "SP：12 顆同時列出，第一幀命名 " .. firstFrame .. " 顆，" .. frames .. " 幀內補完；游標停在一顆上照樣當場回")
    check(stolen == 0, "SP：還有膠囊在排隊時，畫面重整自己不讀檔（一幀只用一份額度；多讀了 " .. stolen .. " ms）")

    -- the release entry: never the item's own name, a plain "Release" until the summary comes, then renamed in place
    for _, n in ipairs({ "Vehicles/ISUI/ISVehicleMenu", "ISUI/Animal/ISAnimalContextMenu", "MinidoracatPackThrow/ThrowCursor",
        "TimedActions/ISPackVehicleAction", "TimedActions/ISPackAnimalAction", "TimedActions/ISReleaseSphereAction" }) do
        loaded[n] = true
    end
    local vanillaGot
    ISVehicleMenu = { FillMenuOutsideVehicle = function(_, _, v) vanillaGot = v end }
    AnimalContextMenu = { doMenu = function() end }
    loaded["MinidoracatPackThrow/Notify"] = nil
    require "MinidoracatPackThrow/Notify"
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Menu.lua")()
    local Menu = M.Menu
    local function ball(id) return { getID = function() return id end, getName = function() return "SphereMega: doubled" end } end
    do
        local utils, toast, reason, msg = luautils, M.Notify.toast, M.Notify.reason
        luautils = { walkAdj = function() return false end }
        M.Notify.toast, M.Notify.reason = function(text) msg = text end, function(code) return code end
        local wo = { getSquare = function() return sq(12, 10) end }
        Menu.onPress(me, { getWorldItem = function() return wo end })
        check(msg == "PRESS_STAND", "沒有走近膠囊的路時，提示要留站位而不是開啟落點游標")
        luautils, M.Notify.toast, M.Notify.reason = utils, toast, reason
    end
    do -- the release is queued alone: no vanilla transfer to the main inventory first (it may have no room: nothing happened)
        local savedQ, savedA, savedInv = ISTimedActionQueue, ISReleaseSphereAction, ISInventoryPaneContextMenu
        local queue, transfers, bagged = {}, 0, ball(507)
        ISTimedActionQueue = { add = function(a) queue[#queue + 1] = a end }
        ISReleaseSphereAction = { new = function(_, p, it) return { Type = "ISReleaseSphereAction", character = p, item = it } end }
        ISInventoryPaneContextMenu = { transferIfNeeded = function() transfers = transfers + 1 end }
        local act = Menu.onRelease(me, bagged)
        ISTimedActionQueue, ISReleaseSphereAction, ISInventoryPaneContextMenu = savedQ, savedA, savedInv
        check(#queue == 1 and queue[1] == act and act.Type == "ISReleaseSphereAction" and act.item == bagged and transfers == 0,
            "選單「放出」只排放出動作（那顆球），不先搬進主背包")
    end
    do -- 沒權限點選項：原因就是標題那句（AVCS 出錯）時 toast 只寫一行
        local savedToast, savedOrNull, got = M.Notify.toast, getTextOrNull, {}
        M.Notify.toast = function(title, text) got[#got + 1] = { title, text } end
        getTextOrNull = function(k) return k end
        Menu.onDenied(M.Notify.reason("NOT_ALLOWED"))
        Menu.onDenied("other")
        M.Notify.toast, getTextOrNull = savedToast, savedOrNull
        check(got[1] and got[1][2] == nil and got[2] and got[2][2] == "other", "沒權限的 toast：原因就是標題時只寫一行，不同才兩行")
    end
    local known = Menu.releaseLabel(ball(503))
    local plain, named = Menu.releaseLabel(ball(505))
    local b505 = ball(505)
    local option = { name = plain, onSelect = Menu.onRelease, param1 = b505 }
    local widths = 0
    local menu = { calcWidth = function() return 1 end, setWidth = function() widths = widths + 1 end }
    Menu.releasePending = { id = 505, item = b505, option = option, menu = menu }
    local b506 = ball(506)
    Menu.releaseLabel(b506)
    local pooled = { name = "Other", onSelect = function() end, param1 = b506 } -- the pool gave this option to another menu
    tick(Info.SEND_GAP_MS + 10)
    reply({ { ok = true, id = 505, kind = "animal", animal = { name = "Hop2" } } })
    Menu.releasePending = { id = 506, item = b506, option = pooled, menu = menu }
    reply({ { ok = true, id = 506, kind = "animal", animal = { name = "Hop3" } } })
    check(known == "ContextMenu_MinidoracatPackThrow_Release(Kit)" and plain == "ContextMenu_MinidoracatPackThrow_ReleasePlain"
        and named == false and not known:find("doubled", 1, true) and not plain:find("doubled", 1, true)
        and option.name == "ContextMenu_MinidoracatPackThrow_Release(Hop2)" and widths == 1 and pooled.name == "Other"
        and Menu.releasePending == nil,
        "放出選單：有名字寫「放出：名字」，還沒有就只寫「放出」（從不用物品名）；紀錄到了就把開著的那一項改名、重算寬度；被別的選單拿去用的選項不動")

    -- the animal menu lists what vanilla's right-click found, maybe an animal a floor below (FBORenderObjectPicker
    -- collects every floor): catching it stays available, onPackAnimal walks there first (review, 2026-10-27)
    local downstairs = { getX = function() return me:getX() + 2 end, getY = function() return me:getY() end,
        getZ = function() return 0 end, isDead = function() return false end, isOnHook = function() return false end,
        isWild = function() return false end, isExistInTheWorld = function() return true end,
        getSquare = function() return nil end,
        getData = function() return { getAttachedPlayer = function() end, getAttachedTree = function() end } end }
    function me:getZ() return 1 end
    local row, reason = M.Notify.row, M.Notify.reason -- a refusal row draws with getCore(): plain text here
    M.Notify.row, M.Notify.reason = function(_, text) return tostring(text) end, function(code) return tostring(code) end
    local menuOk = Menu.packAnimalTooltip(me, downstairs, M.TYPE_BY_ID.SphereBasic, false)
    M.Notify.row, M.Notify.reason = row, reason
    function me:getZ() return 0 end
    check(menuOk == true, "動物選單：原版列出樓下的動物時，「收進帕魯球」照樣能點（點了先走過去；動作與伺服器才比樓層）")

    -- the outside vehicle menu: vanilla's right-click names the first vehicle whose outline holds the mouse point on any
    -- floor (IsoObjectPicker.java:554-566); the one on the player's floor under the mouse goes in its place
    print("Menu：右鍵挑到別層的車時，原版車外選項與收車換成玩家這層、滑鼠下的那台")
    local packed
    Menu.addPack = function(_, _, v) packed = v end
    local function car(z, under)
        return { getZ = function() return z end, isInBounds = function(_, x, y) return under and x == 7 and y == 9 end }
    end
    local below, above, aside = car(0, true), car(4, true), car(4, false)
    local savedG = { cell = getCell, iso = IsoUtils, mx = getMouseXScaled, my = getMouseYScaled }
    function me:getZ() return 4.5 end -- on stairs: floor 4, and the mouse maps onto floor 4
    getMouseXScaled, getMouseYScaled = function() return 300 end, function() return 200 end
    local function at4(x, y, z) return x == 300 and y == 200 and z == 4 end
    IsoUtils = { XToIso = function(x, y, z) return at4(x, y, z) and 7 or 0 end,
        YToIso = function(x, y, z) return at4(x, y, z) and 9 or 0 end }
    local cars = { below, aside, above }
    -- IsoCell.getVehicles() is a HashSet (IsoCell.java:159,2732): iterator() only, no get(i)
    getCell = function() return { getVehicles = function() return { iterator = function()
        local i = 0
        return { hasNext = function() return i < #cars end, next = function() i = i + 1; return cars[i] end }
    end } end } end
    local function fill(v, test)
        vanillaGot, packed = nil, nil
        ISVehicleMenu.FillMenuOutsideVehicle(0, {}, v, test)
        return vanillaGot, packed
    end
    local v1, p1 = fill(below)
    local v2, p2 = fill(aside)
    local v3, p3 = fill(below, true)
    cars = { below, aside }
    local v4, p4 = fill(below)
    function me:getZ() return 0 end
    getCell, IsoUtils, getMouseXScaled, getMouseYScaled = savedG.cell, savedG.iso, savedG.mx, savedG.my
    check(v1 == above and p1 == above and v2 == aside and p2 == aside and v3 == above and p3 == nil,
        "車外選單：原版挑到樓下的車時，原版選項與收車都換成玩家這層滑鼠下的車；原版挑的就在這層就不換；test 模式同樣換")
    check(v4 == below and p4 == below, "這層滑鼠下沒有車：照原版挑的那台（收車選項由 Rules 回 TOO_FAR）")
    -- the strings
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local f = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/ContextMenu.json", "rb")
        local v = Json.decode(f:read("*a")).ContextMenu_MinidoracatPackThrow_ReleasePlain or ""
        f:close()
        if v == "" or v:find("%", 1, true) then missing[#missing + 1] = lang end
    end
    check(#missing == 0, "16 種語言都有 ReleasePlain（沒有 %）（" .. table.concat(missing, ",") .. "）")
    M.Info, Events, isClient, getText, getSpecificPlayer, sendClientCommand = saved.Info, saved.Events, saved.isClient,
        saved.getText, saved.gsp, saved.send
end
infoCases()

print("CargoLock：容器欄不列容器是空的裝車膠囊與帕魯球（貨物在貨物倉的也算空）；容器裡有貨物的膠囊、別的空袋子照列，照版面往前補位")
ISRepairEngine, ISWashVehicle, ISFixGenerator, ISCleanBlood, ISCleanGraffiti = {}, {}, {}, {}, {} -- 原版的，HideCargo 載入時就包；真的內容在 vehicleCases
loaded["Vehicles/TimedActions/ISRepairEngine"], loaded["Vehicles/TimedActions/ISWashVehicle"] = true, true
loaded["TimedActions/ISFixGenerator"], loaded["TimedActions/ISCleanBlood"], loaded["TimedActions/ISCleanGraffiti"] = true, true, true
ItemContainer = { class = "ItemContainer" } -- HideCargo 載入時就換掉它的 getSoapList
__classmetatables = { ItemContainer = { __index = {} } }
ItemTag = setmetatable({}, { __index = function(_, k) return k end })
-- 原版 42.23.0 這些函式用哪些會進袋子的找法（從原版 Lua 逐個函式列出來的，不是抄 CargoLock.lua；遊戲更新要重列）。issue #17
SEARCHES = {
    shared = { -- HideCargo.lua 載入時就包：專用伺服器也要
        ISWashClothing = {}, -- new 用 getSoapList，扣子彈的 RemoveOneOf 也是：另外寫檢查
        ISWashYourself = {},
        ISChamberRound = {},
        ISEatFoodAction = { getRequiredItem = "getFirstTypeEvalRecurse" }, -- new 找湯匙、叉子，用不用問 getSecondItem：另外寫檢查
        ISTakePillAction = { getRequiredItem = "getFirstTypeEvalRecurse" },
        ISCutHair = { complete = "getFirstTagRecurse getItemFromType" },
        ISWallpaperAction = { complete = "getFirstTagRecurse" },
        ISDestroyStuffAction = { hasSledgehammerInRange = "getFirstEvalRecurse" },
        ISReloadWeaponAction = { initVars = "getItemCountRecurse", BeginAutomaticReload = "getBestMagazine", ReloadBestMagazine = "getBestMagazine" },
        ISMoveableSpriteProps = { hasTool = "getFirstTypeRecurse", hasScrapTool = "getFirstTypeEvalRecurse getFirstTypeRecurse",
            hasRepairTool = "getFirstTypeEvalRecurse getFirstTypeRecurse", checkForRepairPart = "getFirstTypeEvalRecurse getItemCountRecurse",
            consumeRepairPart = "getFirstTypeEvalRecurse getItemCountRecurse" },
        ISThumpableSpriteProps = { getInfoPanelDescription = "containsTagEvalRecurse", walkToAndEquip = "getFirstTagEvalRecurse" },
    },
    client = { -- CargoLock.lua 在遊戲開始時包
        AnimalContextMenu = { doMenu = "getAllTagRecurse", showRadialMenu = "getAllTagRecurse", doFeedFromHandMenu = "getAllEvalRecurse",
            doAnimalBodyMenu = "getFirstTagEvalRecurse", doAnimalBodyMenuFromInv = "getFirstTagEvalRecurse" },
        CFarming_Interact = { onContextKey = "getFirstTypeEvalRecurse" },
        ContextMenuCode = { AddDispenserBottle = "getAllTypeRecurse" },
        HealthPanelAction = { isValid = "IsInventoryContainer", perform = "IsInventoryContainer" },
        ISBBQMenu = { FindPropaneTank = "getFirstTypeEvalRecurse" },
        ISBuildPanel = { createBuildIsoEntity = "getAllTypeEvalRecurse" },
        ISBuildingObject = { haveMaterial = "getCountTypeEvalRecurse getFirstTagEvalRecurse",
            tryBuild = "getFirstTagEvalRecurse getFirstTypeEvalArgRecurse getItemFromType" },
        ISButcherHookUI = { updateLabelAndButtons = "getFirstTagEvalRecurse" },
        ISCharacterScreen = { beardMenu = "containsEvalRecurse", hairMenu = "containsEvalRecurse containsTagEvalRecurse containsTypeRecurse",
            onCutHair = "getFirstEvalRecurse", onTrimBeard = "getFirstEvalRecurse" },
        ISFarmingMenu = { doFarmingMenu2 = "containsTagRecurse containsTypeRecurse getFirstTypeEvalArgRecurse", getShovel = "getFirstEvalRecurse",
            doSeedMenu = "getCountTypeEvalRecurse", isSeedValid = "getCountTypeEvalRecurse", onSeed = "getFirstTypeEvalRecurse",
            onSeedSquareSelected = "getFirstTypeEvalRecurse", onFertilize = "containsTypeRecurse", isFertilizeValid = "containsTagRecurse containsTypeRecurse",
            onFertilizeSquareSelected = "containsTypeRecurse", onCompost = "containsTypeRecurse", isCompostValid = "containsTypeRecurse",
            onCompostSquareSelected = "containsTypeRecurse", onMildewCureSquareSelected = "getFirstTypeEvalArgRecurse",
            onFliesCureSquareSelected = "getFirstTypeEvalArgRecurse", onSlugsCureSquareSelected = "getFirstTypeEvalArgRecurse",
            onAphidsCureSquareSelected = "getFirstTypeEvalArgRecurse" },
        ISFirearmRadialMenu = { fillMenu = "getBestEvalArgRecurse getBestMagazine getCountTypeRecurse" },
        ISGarmentUI = { doContextMenu = "getFirstTagRecurse getItemFromTag getItemFromType", doPatch = "getItemCount" },
        ISHutchRoostParentPanel = { render = "containsTagEvalRecurse" },
        ISHutchUI = { onCleanFloor = "getFirstTagEvalRecurse" },
        ISInventoryPane = { doContextualDblClick = "getFirstTypeEvalRecurse" },
        ISInventoryPaneContextMenu = { addFishRodOptions = "getAllEvalRecurse", doClothingPatchMenu = "getFirstTagRecurse getItemFromTag getItemFromType",
            repairClothing = "getItemFromType", repairAllClothing = "getItemCount getItemsFromType", doEatOption = "getFirstTypeEvalRecurse",
            eatItem = "getFirstTypeRecurse", doPillsMenu = "getFirstTypeEvalRecurse", onUpgradeWeapon = "getFirstTagEvalRecurse",
            onRemoveUpgradeWeapon = "getFirstTagEvalRecurse", doReloadMenuForBullets = "getItemCountRecurse", doBulletMenu = "getItemCountRecurse",
            doMagazineMenu = "getItemCountRecurse", doReloadMenuForWeapon = "getBestMagazine", onLoadBulletsInMagazine = "getSomeTypeRecurse",
            transferBullets = "getItemCountRecurse getSomeTypeRecurse" },
        ISLightSourceRadialMenu = { fillMenu = "getAllEvalRecurse" },
        ISPaintCursor = { create = "getFirstTagRecurse getFirstTypeRecurse", hasItems = "getFirstTagRecurse getFirstTypeRecurse" },
        ISPaperCursor = { create = "getFirstTagEvalRecurse getFirstTypeRecurse", hasItems = "getFirstTagEvalRecurse getFirstTagRecurse" },
        ISRemovePlantCursor = { isValid = "containsEvalRecurse" },
        ISShovelGroundCursor = { GetEmptyItem = "getBestEvalArgRecurse getFirstEvalRecurse", GetEmptyItemCounts = "getCountEvalRecurse getCountTypeEvalRecurse" },
        ISWorldObjectContextMenu = { doChopTree = "getAllEvalRecurse", doRemovePlant = "getFirstEvalRecurse", onForceOpen = "getFirstTagEvalRecurse",
            handleCompost = "getAllEvalRecurse getAllTypeEvalRecurse getAllTypeRecurse" },
        ItemBindingHandler = { toggleLight = "getBestEvalRecurse" },
        ISInventoryBuildMenu = {},
    },
}
function sharedOwners() -- 主程式的 local 已到 200 個上限，迴圈放進函式
    for owner in pairs(SEARCHES.shared) do _G[owner] = {} end
    for _, k in ipairs({ "TimedActions/ISWashClothing", "TimedActions/ISWashYourself", "TimedActions/ISEatFoodAction", "TimedActions/ISTakePillAction",
        "TimedActions/ISCutHair", "TimedActions/ISReloadWeaponAction", "BuildingObjects/TimedActions/ISWallpaperAction", "Moveables/ISMoveableSpriteProps",
        "TimedActions/ISChamberRound", "TimedActions/ISDestroyStuffAction", "XpSystem/ISUI/ISCharacterScreen" }) do
        loaded[k] = true
    end
end
sharedOwners()
ISCharacterScreen = {} -- CargoLock 載入時就包
-- 遊戲開始時要包的表先有空的；回傳還原用的函式
function clientOwners()
    local saved = {}
    for owner in pairs(SEARCHES.client) do saved[owner] = _G[owner] or false; _G[owner] = {} end
    return function() for owner, t in pairs(saved) do _G[owner] = t or nil end end
end
local function shellCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local keys = { "MinidoracatPackThrow/Info", "TimedActions/ISInventoryTransferAction", "ISUI/ISInventoryPaneContextMenu" }
    local saved = { Events = Events, xfer = ISInventoryTransferAction, menu = ISInventoryPaneContextMenu, loaded = {} }
    for _, k in ipairs(keys) do saved.loaded[k] = loaded[k]; loaded[k] = true end
    local refresh = {}
    Events = setmetatable({ OnRefreshInventoryWindowContainers = { Add = function(fn) refresh[#refresh + 1] = fn end } },
        { __index = function() return { Add = function() end } end })
    ISInventoryTransferAction = { isValid = function() return true end }
    ISInventoryPaneContextMenu = { getContainers = function(list) return list end }
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/CargoLock.lua")()
    -- the loot window's buttons in vanilla order: a capsule with its cargo in its container, one with its cargo in its
    -- store (CargoWeight off), a sphere, an empty school bag, a capsule whose car had no cargo, the floor
    local heavy, light, sphere = instanceItem(M.TYPES[1].loaded), instanceItem(M.TYPES[2].loaded), instanceItem(M.FIRST_SPHERE.loaded)
    local bag, bare, floor = newItem("Base.Bag_Schoolbag", true), instanceItem(M.TYPES[3].loaded), newContainer(nil)
    heavy.inv:AddItem(newItem("Base.WaterBottle"))
    light.store.list[1] = newItem("Base.Lighter")
    -- CleanUI's layout: a padded two-column grid (CleanUI ISInventoryPage:cleanUIGetContainerButtonPosition); vanilla's
    -- single column is the same rule with one column. Buttons move into the slots before them, not by buttonSize.
    local SIZE, PAD = 32, 3
    local function slot(i) return PAD + ((i - 1) % 2) * (SIZE + PAD), PAD + math.floor((i - 1) / 2) * (SIZE + PAD) end
    local page = { backpacks = {}, buttonPool = {}, buttonSize = SIZE, removed = {} }
    page.containerButtonPanel = { removeChild = function(_, b) page.removed[#page.removed + 1] = b.inventory end }
    for i, inv in ipairs({ heavy.inv, light.inv, sphere.inv, bag.inv, bare.inv, floor }) do
        local x, y = slot(i)
        page.backpacks[i] = { inventory = inv, x = x, y = y, getX = function(b) return b.x end,
            setX = function(b, v) b.x = v end, getY = function(b) return b.y end, setY = function(b, v) b.y = v end }
    end
    for _, fn in ipairs(refresh) do fn(page, "buttonsAdded") end
    local b, placed = page.backpacks, true
    for i, button in ipairs(page.backpacks) do
        local x, y = slot(i)
        placed = placed and button.x == x and button.y == y
    end
    check(#b == 3 and b[1].inventory == heavy.inv and b[2].inventory == bag.inv and b[3].inventory == floor and placed,
        "照列：容器裡有貨物的膠囊、別的空袋子、地板，依序補進前面的格子（兩欄網格），中間沒有空位（" .. #b .. " 個）")
    check(#page.removed == 3 and page.removed[1] == light.inv and page.removed[2] == sphere.inv
        and page.removed[3] == bare.inv and #page.buttonPool == 3,
        "不列：貨物在貨物倉的膠囊、帕魯球、車上沒有貨物的膠囊；按鈕從容器欄拿掉、放回按鈕池")
    -- 拿貨的許可：連續拿貨時紀錄一直改寫、摘要還在重問，不能中斷；改寫後不能再拿（管理員補回）就立刻關上
    local savedInfo, vars, answer = M.Info, SandboxVars, { ok = true, state = "PACKED", settled = true }
    SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Info.lua")()
    M.Info.get = function() return answer end
    local granted = M.CargoLock.open(heavy.inv)
    answer = nil
    M.Info.drop(heavy:getID(), true)
    local going = M.CargoLock.open(heavy.inv)
    M.Info.drop(heavy:getID(), false)
    local closed = not M.CargoLock.open(heavy.inv)
    M.Info, SandboxVars = savedInfo, vars
    check(granted and going and closed, "可以拿貨的膠囊：拿到一半重問摘要不中斷；紀錄改成不能拿就立刻擋下，不等新的摘要")
    Events, ISInventoryTransferAction, ISInventoryPaneContextMenu = saved.Events, saved.xfer, saved.menu
    for _, k in ipairs(keys) do loaded[k] = saved.loaded[k] end
end
shellCases()

print("CargoLock：加油、抽油不選也不列膠囊貨物裡的汽油罐與抽油管（issue #11），一般背包照找；一次做完就換回原版搜尋")
-- 原版的選罐與選單（ISVehiclePartMenu.lua:41-103、257-290，ISVehicleMenu.lua:1056-1095，ISVehiclePartMenu.doAddFuelMenu／
-- doSiphonFuelMenu）只留背包搜尋那幾行；容器方法照引擎走訪：先這一層、再進每個袋子（ItemContainer.java:1364-1390）
do -- 主程式的 local 已到 200 個上限
local function fuelCases()
    local keys = { "MinidoracatPackThrow/Info", "TimedActions/ISInventoryTransferAction", "ISUI/ISInventoryPaneContextMenu" }
    local saved = { xfer = ISInventoryTransferAction, menu = ISInventoryPaneContextMenu, vmenu = ISVehicleMenu,
        pmenu = ISVehiclePartMenu, utils = VehicleUtils, ic = ItemContainer, cmt = __classmetatables, Events = Events, loaded = {} }
    ISWorldObjectContextMenu, ISVehicleMechanics, Fixing, ISCampingMenu = {}, {}, {}, {} -- 遊戲開始時也包，內容在 vehicleCases
    local ownersBack = clientOwners()
    for _, k in ipairs(keys) do saved.loaded[k] = loaded[k]; loaded[k] = true end
    local starts = {}
    Events = setmetatable({ OnGameStart = { Add = function(fn) starts[#starts + 1] = fn end } },
        { __index = function() return { Add = function() end, Remove = function() end } end })
    local function walk(inv, pred, out)
        for _, x in ipairs(inv.list) do if pred(x) == true then out[#out + 1] = x end end
        for _, x in ipairs(inv.list) do if x.inv then walk(x.inv, pred, out) end end
        return out
    end
    local function tagged(tag, pred) return function(x) return x.tag == tag and (not pred or pred(x) == true) end end
    local methods = {
        containsEvalRecurse = function(inv, pred) return #walk(inv, pred, {}) > 0 end,
        getAllEvalRecurse = function(inv, pred) return javaList(walk(inv, pred, {})) end,
        getFirstEvalRecurse = function(inv, pred) return walk(inv, pred, {})[1] end,
        getFirstTagRecurse = function(inv, tag) return walk(inv, tagged(tag), {})[1] end,
        getFirstTagEvalRecurse = function(inv, tag, pred) return walk(inv, tagged(tag, pred), {})[1] end,
    }
    local original = {}
    for k, f in pairs(methods) do original[k] = f end
    ItemContainer = { class = "ItemContainer" }
    __classmetatables = { ItemContainer = { __index = methods } }

    local p = newPlayer("driver")
    setmetatable(p.inv, { __index = methods })
    local handList -- a container button of its own: a capsule in the hands or on the floor
    local function getContainers(n)
        assert(n == 0, "getContainers lost the player number") -- split screen: every player has bags of their own
        local out = { p.inv, handList }
        for _, x in ipairs(walk(p.inv, function(x) return x.inv ~= nil end, {})) do out[#out + 1] = x.inv end
        return out
    end
    VehicleUtils = { getContainers = getContainers }
    function VehicleUtils.getItems(n)
        local byType, byTag = {}, {}
        for _, c in ipairs(VehicleUtils.getContainers(n)) do
            for _, x in ipairs(c.list) do
                local full = x:getFullType()
                byType[full] = byType[full] or {}
                table.insert(byType[full], x)
                if x.tag then byTag[x.tag] = byTag[x.tag] or {}; table.insert(byTag[x.tag], x) end
            end
        end
        return byType, byTag
    end
    local function petrol(x) return x.litres ~= nil and x.litres > 0 end
    local function notFull(x) return petrol(x) and x.litres < 10 end
    local function empty(x) return x.litres == 0 end
    local function most(list)
        local best
        for i = 0, list:size() - 1 do
            if not best or list:get(i).litres > best.litres then best = list:get(i) end
        end
        return best
    end
    local broken, used, offered = false, nil, nil
    local P = {}
    ISVehiclePartMenu = P
    function P.getGasCanNotEmpty(pl)
        local inv = pl:getInventory()
        return inv:containsEvalRecurse(petrol) and most(inv:getAllEvalRecurse(petrol)) or nil
    end
    function P.getGasCanNotFull(pl)
        if broken then error("vanilla broke") end
        local inv = pl:getInventory()
        if inv:containsEvalRecurse(notFull) then return most(inv:getAllEvalRecurse(notFull)) end
        return inv:getFirstEvalRecurse(empty)
    end
    function P.onAddGasoline(pl) used = { can = P.getGasCanNotEmpty(pl) } end
    function P.onTakeGasoline(pl, _, item)
        local _, byTag = VehicleUtils.getItems(0)
        local can, hose = item or P.getGasCanNotFull(pl), byTag.siphon and byTag.siphon[1]
        used = can and hose and { can = can, hose = hose } or {}
    end
    function P.doAddFuelMenu(pl) offered.add = pl:getInventory():getAllEvalRecurse(petrol):size() end
    function P.doSiphonFuelMenu(pl)
        offered.siphon = pl:getInventory():getAllEvalRecurse(function(x) return notFull(x) or empty(x) end):size()
        offered.hose = pl:getInventory():getFirstTagRecurse("siphon")
    end
    local function fill(_, _, wheel)
        local inv = p:getInventory()
        offered = {}
        if inv:containsEvalRecurse(petrol) then
            if wheel then offered.add = true else P.doAddFuelMenu(p) end
        end
        if P.getGasCanNotFull(p) or inv:containsEvalRecurse(empty) or inv:containsEvalRecurse(notFull) then
            if wheel then offered.siphon, offered.hose = true, inv:getFirstTagRecurse("siphon") else P.doSiphonFuelMenu(p) end
        end
    end
    ISVehicleMenu = { FillPartMenu = fill }
    ISInventoryTransferAction = { isValid = function() return true end }
    ISInventoryPaneContextMenu = { getContainers = function(list) return list end }
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/CargoLock.lua")()
    -- MODs loaded later wrap the menu: tsarslib asks for cans (TsarLiqudTanker.lua), rSemiTruck lists containers for its
    -- water tanks (W900_CisternContext.lua:530-535)
    local cans, containers, inner = nil, nil, ISVehicleMenu.FillPartMenu
    ISVehicleMenu.FillPartMenu = function(...)
        cans = #(VehicleUtils.getItems(0)["Base.PetrolCan"] or {})
        containers = p:getInventory():getAllEvalRecurse(petrol):size()
        return inner(...)
    end
    for _, fn in ipairs(starts) do fn() end
    local filtered = VehicleUtils.getContainers

    local function can(litres)
        local it = newItem("Base.PetrolCan")
        it.litres = litres
        return it
    end
    local function hose()
        local it = newItem("Base.RubberHose")
        it.tag = "siphon"
        return it
    end
    local function run()
        local seen = {}
        P.onAddGasoline(p)
        seen.add = used.can
        P.onTakeGasoline(p)
        seen.siphon, seen.hose = used.can, used.hose
        ISVehicleMenu.FillPartMenu(0, nil, true, nil)
        seen.wheel = offered
        ISVehicleMenu.FillPartMenu(0, nil, nil, nil)
        seen.menu = offered
        offered = {}
        P.doAddFuelMenu(p)
        P.doSiphonFuelMenu(p)
        seen.direct, offered.can = offered, P.getGasCanNotFull(p)
        return seen
    end

    -- the capsule lies in a worn bag, its cargo a nearly full can, an empty one and a hose, one can inside a cargo bag
    local bag, capsule, inner = newItem("Base.Bag_Schoolbag", true), instanceItem(M.TYPES[1].loaded), newItem("Base.Bag_Schoolbag", true)
    p.inv:AddItem(bag)
    bag.inv:AddItem(capsule)
    capsule.inv:AddItem(hose())
    capsule.inv:AddItem(can(8))
    capsule.inv:AddItem(can(0))
    capsule.inv:AddItem(inner)
    inner.inv:AddItem(can(9))
    handList = capsule.inv
    local function none(r)
        return r.add == nil and r.siphon == nil and r.hose == nil and next(r.wheel) == nil and next(r.menu) == nil
            and r.direct.add == 0 and r.direct.siphon == 0 and r.direct.hose == nil and r.direct.can == nil
    end
    check(none(run()), "罐子與抽油管只在膠囊裡：圓形選單與右鍵選單都不出現加油、抽油，直接呼叫也不選")
    check(cans == 0 and containers == 2, "別的 MOD 在後面又包一層選單：問有沒有汽油罐是沒有（" .. tostring(cans)
        .. "），它自己列容器的搜尋不變（" .. tostring(containers) .. "）")
    local ownHose, ownCan = hose(), can(2)
    p.inv:AddItem(ownCan)
    local dry = run()
    check(dry.add == ownCan and dry.siphon == nil and dry.wheel.hose == nil and dry.menu.hose == nil and dry.direct.hose == nil,
        "抽油管只在膠囊裡、罐子是自己的：能加油，抽油當作沒有管子")
    p.inv:AddItem(ownHose)
    local main = run()
    check(main.add == ownCan and main.siphon == ownCan and main.hose == ownHose, "膠囊裡的罐子油比較多：加油、抽油還是用自己那罐、自己的管子")
    check(main.wheel.add and main.wheel.siphon and main.wheel.hose == ownHose and main.menu.add == 1 and main.menu.siphon == 1
        and main.menu.hose == ownHose, "右鍵選單只列自己那一罐（加油 " .. tostring(main.menu.add) .. "、抽油 " .. tostring(main.menu.siphon) .. "）")
    p.inv:Remove(ownCan)
    p.inv:Remove(ownHose)
    local pouch = newItem("Base.Bag_Schoolbag", true)
    p.inv:AddItem(pouch)
    pouch.inv:AddItem(ownHose)
    pouch.inv:AddItem(ownCan)
    local bagged = run()
    check(bagged.add == ownCan and bagged.siphon == ownCan and bagged.hose == ownHose and bagged.menu.add == 1
        and bagged.wheel.hose == ownHose and bagged.menu.hose == ownHose and bagged.direct.hose == ownHose
        and bagged.direct.can == ownCan and cans == 1, "自己的罐子與管子在一般背包裡：照樣找得到")
    pouch.inv:Remove(ownCan)
    pouch.inv:Remove(ownHose)
    broken = true
    local ok, err = pcall(ISVehicleMenu.FillPartMenu, 0, nil, nil, nil) -- fails two wrapped functions deep
    broken = false
    local back = VehicleUtils.getContainers == filtered
    for k, f in pairs(original) do back = back and methods[k] == f end
    check(not ok and tostring(err):find("vanilla broke", 1, true) ~= nil and back,
        "原版中途出錯：錯誤照樣丟出來，背包搜尋已換回原版")
    check(p.inv:getAllEvalRecurse(petrol):size() == 2 and none(run()), "加油、抽油以外的搜尋不變；出錯之後再加油，照樣不選膠囊裡的")

    ISInventoryTransferAction, ISInventoryPaneContextMenu, ISVehicleMenu, ISVehiclePartMenu = saved.xfer, saved.menu, saved.vmenu, saved.pmenu
    VehicleUtils, ItemContainer, __classmetatables, Events = saved.utils, saved.ic, saved.cmt, saved.Events
    ownersBack()
    ISWorldObjectContextMenu, ISVehicleMechanics, Fixing, ISCampingMenu = nil, nil, nil, nil
    for _, k in ipairs(keys) do loaded[k] = saved.loaded[k] end
end
fuelCases()
end

print("CargoLock：油泵裝罐、修引擎、工具、打氣、用材料修、洗車、拆燒毀車都不選也不用掉膠囊貨物（issue #14），一般背包照找")
-- 原版函式只留找東西、用東西那幾行（每個函式後面寫出處）；修引擎與洗車在多人是伺服器執行，由 shared/HideCargo.lua 載入時包
do -- 主程式的 local 已到 200 個上限
local function vehicleCases()
    local NAMES = { "ISInventoryTransferAction", "ISInventoryPaneContextMenu", "ISWorldObjectContextMenu", "ISVehicleMenu",
        "ISVehiclePartMenu", "ISVehicleMechanics", "ISRepairEngine", "ISWashVehicle", "VehicleUtils", "ItemContainer", "Fixing",
        "__classmetatables", "Events", "instanceof", "Fluid", "getSpecificPlayer", "ISFixGenerator", "ISCleanBlood",
        "ISCleanGraffiti", "ISCampingMenu", "ItemTag", "ZomboidGlobals", "HandWeapon", "InventoryContainer", "getPlayerRadialMenu",
        "SandboxVars" }
    for _, side in pairs(SEARCHES) do for owner in pairs(side) do NAMES[#NAMES + 1] = owner end end
    local keys = { "MinidoracatPackThrow/Info", "TimedActions/ISInventoryTransferAction", "ISUI/ISInventoryPaneContextMenu" }
    local saved, savedLoaded, starts = {}, {}, {}
    for _, n in ipairs(NAMES) do saved[n] = _G[n] end
    for _, k in ipairs(keys) do savedLoaded[k] = loaded[k]; loaded[k] = true end
    clientOwners()
    sharedOwners()
    local preFill, fillMenu
    local itemMenu = {} -- 右鍵點物品時照登記順序叫到的函式
    local contextKey = {} -- 按互動鍵會叫到的函式
    Events = setmetatable({ OnGameStart = { Add = function(fn) starts[#starts + 1] = fn end },
        OnContextKey = { Add = function(fn) contextKey[#contextKey + 1] = fn end, Remove = function(fn)
            for i = #contextKey, 1, -1 do if contextKey[i] == fn then table.remove(contextKey, i) end end
        end },
        OnPreFillWorldObjectContextMenu = { Add = function(fn) preFill = fn end },
        OnFillWorldObjectContextMenu = { Add = function(fn) fillMenu = fn end },
        OnFillInventoryObjectContextMenu = { Add = function(fn) itemMenu[#itemMenu + 1] = fn end } },
        { __index = function() return { Add = function() end } end })
    function instanceof(o, cls)
        if cls == "DrainableComboItem" then return o.uses ~= nil end
        if cls == "IsoWindowFrame" then return o.frame == true end
        return saved.instanceof(o, cls)
    end

    -- ItemContainer：先這一層、再依序進每個袋子（ItemContainer.java:1364-1390）；型別可以是全名、短名或 ItemKey（:1595-1622）
    local PUMP = { key = "Base.TirePump" } -- ItemKey.Normal.TIRE_PUMP：不是字串，要原樣交給引擎
    local function walk(inv, pred, out)
        for _, x in ipairs(inv.list) do if pred(x) == true then out[#out + 1] = x end end
        for _, x in ipairs(inv.list) do if x.inv then walk(x.inv, pred, out) end end
        return out
    end
    local function yes() return true end
    local function is(what, pred)
        assert(type(what) == "string" or what == PUMP, "not a type")
        local name = what == PUMP and PUMP.key or what
        return function(x) return (x.type == name or x.type == "Base." .. name) and (pred or yes)(x) == true end
    end
    local function tagged(tag, pred) return function(x) return x.tag == tag and (pred or yes)(x) == true end end
    local function into(list, found)
        list = list or ArrayList.new()
        for _, x in ipairs(found) do list:add(x) end
        return list
    end
    local function some(found, n)
        for i = #found, n + 1, -1 do found[i] = nil end
        return found
    end
    local methods = {
        containsEvalRecurse = function(inv, pred) return #walk(inv, pred, {}) > 0 end,
        getAllEvalRecurse = function(inv, pred, list) return into(list, walk(inv, pred, {})) end,
        getFirstEvalRecurse = function(inv, pred) return walk(inv, pred, {})[1] end,
        getFirstTagRecurse = function(inv, tag) return walk(inv, tagged(tag), {})[1] end,
        getFirstTagEvalRecurse = function(inv, tag, pred) return walk(inv, tagged(tag, pred), {})[1] end,
        getFirstTypeRecurse = function(inv, what) return walk(inv, is(what), {})[1] end,
        getFirstTypeEvalRecurse = function(inv, what, pred) return walk(inv, is(what, pred), {})[1] end,
        getAllTypeEvalRecurse = function(inv, what, pred, list) return into(list, walk(inv, is(what, pred), {})) end,
        getSomeTypeRecurse = function(inv, what, n) return into(nil, some(walk(inv, is(what), {}), n)) end,
        getSomeTypeEvalRecurse = function(inv, what, pred, n) return into(nil, some(walk(inv, is(what, pred), {}), n)) end,
        getAllTagEvalRecurse = function(inv, tag, pred, list) return into(list, walk(inv, tagged(tag, pred), {})) end,
        containsTagEvalRecurse = function(inv, tag, pred) return #walk(inv, tagged(tag, pred), {}) > 0 end,
        containsTagEval = function(inv, tag, pred) return #walk(inv, tagged(tag, pred), {}) > 0 end, -- 名字沒寫，也進袋子（:1206、1567）
        containsTypeRecurse = function(inv, what) return #walk(inv, is(what, function(x) return not x.broken end), {}) > 0 end,
        getCountTypeEvalRecurse = function(inv, what, pred) return #walk(inv, is(what, pred), {}) end,
        getBestTypeEvalRecurse = function(inv, what, compare)
            local best
            for _, x in ipairs(walk(inv, is(what), {})) do if not best or compare(x, best) > 0 then best = x end end
            return best
        end,
        contains = function(inv, ...) -- 物品、型別，後面可以再有「進袋子」
            local what, recurse = ...
            if type(what) == "table" then return what.container == inv end
            if recurse == true then return #walk(inv, is(what, function(x) return not x.broken end), {}) > 0 end -- :800-837
            for _, x in ipairs(inv.list) do if is(what)(x) then return true end end
            return false
        end,
        -- issue #17：和上面同一套走訪，只是問法不同（ItemContainer.java 的同名方法）
        containsTagRecurse = function(inv, tag) return #walk(inv, tagged(tag), {}) > 0 end,
        getFirstTypeEvalArgRecurse = function(inv, what, pred, arg) return walk(inv, is(what, function(x) return pred(x, arg) end), {})[1] end,
        getCountEvalRecurse = function(inv, pred) return #walk(inv, pred, {}) end,
        getBestEvalRecurse = function(inv, pred, compare) return inv:getBestEvalArgRecurse(pred, compare, nil) end,
        getBestEvalArgRecurse = function(inv, pred, compare, arg)
            local best
            for _, x in ipairs(walk(inv, function(x) return pred(x, arg) end, {})) do if not best or compare(x, best, arg) > 0 then best = x end end
            return best
        end,
        getAllTypeRecurse = function(inv, what) return into(nil, walk(inv, is(what), {})) end,
        getAllTagRecurse = function(inv, tag, list) return into(list, walk(inv, tagged(tag), {})) end,
        getItemCountRecurse = function(inv, what) return #walk(inv, is(what), {}) end,
        getCountTypeRecurse = function(inv, what) return #walk(inv, is(what), {}) end,
        getItemCount = function(inv, what, bags) return bags and #walk(inv, is(what), {}) or inv:getNumberOfItem(what) end,
        getItemsFromType = function(inv, what, bags) return into(nil, bags and walk(inv, is(what), {}) or {}) end,
        getItemFromType = function(inv, what, whole, bags)
            return bags and walk(inv, is(what, function(x) return not (whole and x.broken) end), {})[1] or nil
        end,
        getItemFromTag = function(inv, tag, whole, bags)
            return bags and walk(inv, tagged(tag, function(x) return not (whole and x.broken) end), {})[1] or nil
        end,
        getSoapList = function(inv, list, cleaner) return into(list, walk(inv, function(x) return x.soap == true or cleaner and x.cleaner == true end, {})) end,
        RemoveOneOf = function(inv, what, bags) -- 從袋子裡拿的，回傳的是袋子（ItemContainer.java:2250-2282）
            for _, x in ipairs(inv.list) do if is(what)(x) then inv:Remove(x); return x end end
            for _, x in ipairs(bags and inv.list or {}) do if x.inv and x.inv:RemoveOneOf(what, bags) then return x end end
            return nil
        end,
        -- 只往下一層袋子（ItemContainer.java:492-510）
        getNumberOfItem = function(inv, what, _, inBags)
            local n = 0
            for _, x in ipairs(inv.list) do
                if is(what)(x) then n = n + 1
                elseif inBags and x.inv then for _, y in ipairs(x.inv.list) do if is(what)(y) then n = n + 1 end end end
            end
            return n
        end,
    }
    -- Fixing（Fixing.java:113-178）：全身找，湊滿次數就停
    local function required(chr, fixer, broken, list)
        local uses = 0
        for _, x in ipairs(walk(chr:getInventory(), yes, {})) do
            local n = x.uses or 1 -- 用光還留著的噴燈可以是負的（DrainableComboItem.java:71-85）
            if uses < fixer.need and x ~= broken and x.type == fixer.name and n > 0 then uses = uses + n; list:add(x) end
        end
        return uses, uses >= fixer.need
    end
    local fixingMethods = {
        haveThisFixer = function(_, chr, fixer, broken)
            local list = ArrayList.new()
            local _, enough = required(chr, fixer, broken, list)
            return enough and list:get(0) or nil
        end,
        haveGlobalItem = function(f, chr) return f:haveThisFixer(chr, f.global, nil) end,
        countUses = function(_, chr, fixer, broken) return (required(chr, fixer, broken, ArrayList.new())) end,
        getRequiredItems = function(f, chr, fixer, broken)
            local list = ArrayList.new()
            for _, each in ipairs({ fixer, f.global }) do
                local _, enough = required(chr, each, broken, list)
                if not enough then return nil end
            end
            return list
        end,
        getGlobalItem = function(f) return f.global end,
    }
    local gunMethods = { getBestMagazine = function(gun, chr) -- HandWeapon.java:2073-2075
        return gun.magazine and chr:getInventory():getBestEvalArgRecurse(is(gun.magazine), function(a, b) return a.rounds - b.rounds end, nil) or nil
    end }
    local bagMethods = { IsInventoryContainer = function() return true end }
    ItemContainer, Fixing = { class = "ItemContainer" }, { class = "Fixing" }
    HandWeapon, InventoryContainer = { class = "HandWeapon" }, { class = "InventoryContainer" }
    __classmetatables = { ItemContainer = { __index = methods }, Fixing = { __index = fixingMethods }, HandWeapon = { __index = gunMethods },
        InventoryContainer = { __index = bagMethods } }
    local original = {}
    for _, m in ipairs({ methods, fixingMethods, gunMethods, bagMethods }) do for k, f in pairs(m) do original[k] = f end end
    local function vanillaAgain()
        for _, m in ipairs({ methods, fixingMethods, gunMethods, bagMethods }) do
            for k, f in pairs(m) do if original[k] ~= f then return false end end
        end
        return true
    end
    local function fixer(name, need)
        return { name = name, need = need, getFixerName = function(f) return f.name end, getNumberOfUse = function(f) return f.need end }
    end

    -- 原版函式
    local got -- 這次選到、列出或用到的
    local function notBroken(x) return not x.broken end
    ISInventoryTransferAction = { isValid = function() return true end }
    ISWorldObjectContextMenu = {
        fetchVars = {},
        doFillFuelMenu = function(_, _, _) got = { cans = ISVehiclePartMenu.player:getInventory():getAllEvalRecurse(function(x)
            return x.litres ~= nil and x.litres < 10 end) } end, -- ISWorldObjectContextMenu.lua:1681-1693
        equip = function(pl, what) -- 同檔 :2454-2485
            if type(what) == "function" then return pl:getInventory():getFirstEvalRecurse(what) end
            return pl:getInventory():getFirstTypeEvalRecurse(what, notBroken)
        end,
    }
    ISVehicleMechanics = { -- ISVehicleMechanics.lua:333、418-426、1563-1573
        getWrench = function(_, pl) return pl:getInventory():getFirstTagEvalRecurse("wrench", notBroken) end,
        getScrewdriver = function(_, pl) return pl:getInventory():getFirstTagEvalRecurse("screwdriver", notBroken) end,
        getTirePump = function(_, pl) return pl:getInventory():getFirstTypeRecurse(PUMP) end,
        doPartContextMenu = function(self)
            got = { parts = self.chr:getInventory():getNumberOfItem("EngineParts", false, true),
                other = self.chr:getInventory():getNumberOfItem("Base.EngineParts", false, true),
                wrench = ISVehicleMechanics:getWrench(self.chr), pump = ISVehicleMechanics:getTirePump(self.chr) }
        end,
        onRepairEngine = function(pl)
            local _, byTag = VehicleUtils.getItems(0)
            got = { wrench = byTag.wrench and byTag.wrench[1], part = pl:getInventory():getFirstTypeRecurse("EngineParts") }
        end,
    }
    ISVehiclePartMenu = {
        onInflateTire = function(pl) -- ISVehiclePartMenu.lua:296-308
            local inv = pl:getInventory()
            got = { main = inv:contains("TirePump"), item = got and got.pump and inv:contains(got.pump) }
            if not inv:contains("TirePump", true) then return end
            got.pump = ISWorldObjectContextMenu.equip(pl, "TirePump") or "queued without a pump"
        end,
    }
    local function compareUses(a, b) return a.uses - b.uses end
    ISVehicleMenu = {
        FillPartMenu = function() end,
        FillMenuOutsideVehicle = function(pl) -- ISVehicleMenu.lua:628-650
            local inv = pl:getInventory()
            got = { mask = inv:containsEvalRecurse(function(x) return x.mask end),
                torch = inv:getBestTypeEvalRecurse("Base.BlowTorch", compareUses), water = ISWashVehicle.getWaterAmountForPlayer(pl) }
        end,
        onRemoveBurntVehicle = function(pl) -- 同檔 :883-891
            got = { torch = ISWorldObjectContextMenu.equip(pl, function(x) return x.uses ~= nil and x.uses >= 10 end),
                mask = pl:getInventory():getFirstEvalRecurse(function(x) return x.mask end) }
        end,
    }
    ISInventoryPaneContextMenu = {
        getContainers = function(list) return list end,
        buildFixingMenu = function(broken, pl, fixing) -- ISInventoryPaneContextMenu.lua:2404-2434、2485-2500
            got = { fixer = fixing:haveThisFixer(pl, fixing.fixer, broken), uses = fixing:countUses(pl, fixing.fixer, broken) }
            if fixing:getGlobalItem() then got.global = fixing:haveGlobalItem(pl) end
        end,
        onFix = function(broken, pl, fixing) got = { items = fixing:getRequiredItems(pl, fixing.fixer, broken) } end, -- :2530
    }
    ISRepairEngine = { complete = function(self) -- ISRepairEngine.lua:44-73
        if self.own then return self:own() end -- AnyCar 的翻新：同一個動作，材料自己算（它的 Repair.lua:435-438）
        local inv = self.chr:getInventory()
        local done = 0
        for _ = 1, inv:getNumberOfItem("EngineParts", false, true) do
            self.cond, done = math.min(self.cond + 3, 100), done + 1
            if self.cond == 100 then break end
        end
        if done > 0 then
            local items = inv:getSomeTypeRecurse("EngineParts", done)
            for i = 0, items:size() - 1 do items:get(i):getContainer():DoRemoveItem(items:get(i)) end
        end
        return true
    end }
    local ITEMS = ArrayList.new() -- ISWashVehicle.lua:9-37、161-170：每次清空再用同一份
    local function waterItems(chr)
        ITEMS:clear()
        return chr:getInventory():getAllEvalRecurse(function(x) return x.water ~= nil and x.water >= 0.1 end, ITEMS)
    end
    ISWashVehicle = {
        getWaterAmountForPlayer = function(chr)
            local total, list = 0, waterItems(chr)
            for i = 0, list:size() - 1 do total = total + list:get(i).water end
            return total
        end,
        useWater = function(self, units)
            local list = waterItems(self.chr)
            for i = 0, list:size() - 1 do
                local used = math.min(units, list:get(i).water)
                list:get(i).water, units = list:get(i).water - used, units - used
            end
        end,
    }
    local p = newPlayer("mechanic")
    ISVehiclePartMenu.player = p
    local world = {} -- 世界右鍵選單的工作（issue #16），在下面的 worldVanilla 填
    p.inv.getFirstTypeRecurse = nil -- 假容器自己的方法會蓋住被測的那份
    setmetatable(p.inv, { __index = methods })
    VehicleUtils = { getContainers = function(n)
        assert(n == 0, "getContainers lost the player number")
        local out = { p.inv }
        for _, x in ipairs(walk(p.inv, function(x) return x.inv ~= nil end, {})) do out[#out + 1] = x.inv end
        return out
    end }
    function VehicleUtils.getItems(n)
        local byType, byTag = {}, {}
        for _, c in ipairs(VehicleUtils.getContainers(n)) do
            for _, x in ipairs(c.list) do
                byType[x.type] = byType[x.type] or {}
                table.insert(byType[x.type], x)
                if x.tag then byTag[x.tag] = byTag[x.tag] or {}; table.insert(byTag[x.tag], x) end
            end
        end
        return byType, byTag
    end

    getSpecificPlayer = function() return p end
    Fluid = { Petrol = "Petrol", Bleach = "Bleach" }
    ItemTag = setmetatable({ CAR_BATTERY = "carBattery", SCREWDRIVER = "screwdriver", PIPE_WRENCH = "pipeWrench", START_FIRE = "startFire",
        HAMMER = "hammer", CLEAN_STAINS = "mop" }, { __index = function(_, k) return k end })
    ZomboidGlobals = { CleanBloodBleachAmount = 0.24999, CleanGraffitiPetrolAmount = 1.24999 }
    local function fluidOver(kind, litres)
        return function(x)
            local f = x:getFluidContainer()
            return f ~= nil and f:contains(kind) and f:getAmount() >= litres
        end
    end
    local bleach, stainPetrol = fluidOver("Bleach", ZomboidGlobals.CleanBloodBleachAmount), fluidOver("Petrol", ZomboidGlobals.CleanGraffitiPetrolAmount)
    local function worldVanilla() -- 原版函式，只留找東西、用東西那幾行
        local W = ISWorldObjectContextMenu
        local function charge(x) return x.charge ~= nil and x.charge < 1 end
        local inv = p.inv
        local function list(key, l) for i = 0, l:size() - 1 do world[key .. (i + 1)] = l:get(i) end end
        function W.handleCarBatteryCharger() -- ISWorldObjectContextMenu.lua:472-475
            local l = inv:getAllTypeEvalRecurse("Base.CarBattery1", charge)
            inv:getAllTypeEvalRecurse("Base.CarBattery2", charge, l)
            inv:getAllTypeEvalRecurse("Base.CarBattery3", charge, l)
            inv:getAllTagEvalRecurse(ItemTag.CAR_BATTERY, charge, l)
            list("charge", l)
        end
        function W.onAddFuelGenerator() list("genfuel", inv:getAllEvalRecurse(fluidOver("Petrol", 0.001))) end -- :571-578
        function W.onFixGenerator() world.genfix = inv:getFirstTypeRecurse("ElectronicsScrap") end -- :557
        function W.doLightSwitchOption() -- :1250、1267-1270、1299
            world.modify = inv:containsTagEvalRecurse(ItemTag.SCREWDRIVER, notBroken) and inv:containsTypeRecurse("ElectronicsScrap") or nil
            world.addBattery = inv:containsTypeRecurse("Battery") or nil
            list("battery", inv:getAllTypeEvalRecurse("Battery", function(x) return x.uses > 0 end))
            list("bulb", inv:getAllEvalRecurse(function(x) return x.type:find("LightBulb", 1, true) ~= nil end))
        end
        function W.onLightModify() -- :1374-1375
            world.driver, world.scrap = inv:getFirstTagEvalRecurse(ItemTag.SCREWDRIVER, notBroken), inv:getFirstTypeRecurse("ElectronicsScrap")
        end
        function W.onPlumbItem() -- :1532
            world.wrench = inv:getFirstTypeEvalRecurse("PipeWrench", notBroken) or inv:getFirstTagEvalRecurse(ItemTag.PIPE_WRENCH, notBroken)
            assert(world.wrench, "vanilla equips nil")
        end
        function W.onBurnCorpse() -- :1642-1645
            world.fire = inv:getFirstTagRecurse(ItemTag.START_FIRE) or inv:getFirstTypeRecurse("Lighter") or inv:getFirstTypeRecurse("Matches")
            world.petrol = W.equip(p, fluidOver("Petrol", 0.099))
        end
        function W.onAddSheet() world.sheet = inv:getFirstTypeRecurse("Sheet") end -- :2077
        function W.onAddSheetRope(_, window, _, sheetRope) -- :2193-2212
            local n = window:countAddSheetRope()
            local first, second = "Rope", "SheetRope"
            if sheetRope then first, second = second, first end
            local l = inv:getSomeTypeRecurse(first, n)
            if l:size() < n then l = inv:getSomeTypeRecurse(second, n) end
            if l:size() < n then return end
            if not window:getSprite():getProperties():has("TieSheetRope") then
                world.hammer, world.nail = inv:getFirstTagEvalRecurse(ItemTag.HAMMER, notBroken), inv:getFirstTypeRecurse("Nails")
                if not world.hammer or not world.nail then return end
            end
            list("rope", l)
        end
        function W.canCleanBlood(pl, square) -- :2304-2308
            return square ~= nil and pl:getInventory():containsEvalRecurse(bleach) and pl:getInventory():containsTagEvalRecurse(ItemTag.CLEAN_STAINS, notBroken)
        end
        function W.doCleanBlood() -- :2326、2333
            world.bleach, world.mop = inv:getFirstEvalRecurse(bleach), inv:getFirstTagEvalRecurse(ItemTag.CLEAN_STAINS, notBroken)
        end
        function W.canCleanGraffiti(pl, square) -- :2348-2355：不看油量
            return square ~= nil and pl:getInventory():containsEvalRecurse(fluidOver("Petrol", 0.001))
                and pl:getInventory():containsTagEvalRecurse(ItemTag.CLEAN_STAINS, notBroken)
        end
        function W.doCleanGraffiti() -- :2374、2383
            world.solvent = inv:getFirstEvalRecurse(fluidOver("Petrol", 0.001))
            world.wallMop = inv:getFirstTagEvalRecurse(ItemTag.CLEAN_STAINS, notBroken)
        end
        function W.addToolTip() return {} end
        ISCampingMenu = { -- ISCampingMenu.lua:509-526、585-601；getContainers 已濾掉膠囊，主背包還會往下找
            onAddFuel = function() world.fuel = inv:getFirstTypeEvalRecurse("Base.Book", notBroken) end,
            onLightFromLiterature = function() world.tinder = inv:getFirstTypeEvalRecurse("Base.Book", notBroken) end,
        }
    end
    worldVanilla()
    local queued -- 修理發電機：做完接著修的那一份
    ISFixGenerator = { -- ISFixGenerator.lua:6-10、36-49、62-77；扣料只看主背包，拿到的不在那裡就等於沒扣
        isValid = function(self) return self.cond < 100 and self.chr:getInventory():containsTypeRecurse("ElectronicsScrap") end,
        continueFixing = function(self) queued = self.chr:getInventory():getFirstTypeRecurse("ElectronicsScrap") end,
        complete = function(self)
            local scrap = self.chr:getInventory():getFirstTypeRecurse("ElectronicsScrap")
            if not scrap then return false end
            self.chr:getInventory():Remove(scrap)
            self.cond, self.used = self.cond + 4, scrap
            if self.sp then ISFixGenerator.continueFixing(self) end
            return true
        end,
    }
    ISCleanBlood = { isValid = function(self) -- ISCleanBlood.lua:17-19
        local inv = self.chr:getInventory()
        return inv:containsEvalRecurse(bleach) and inv:containsTagEval(ItemTag.CLEAN_STAINS, notBroken)
    end }
    ISCleanGraffiti = { isValid = function(self) -- ISCleanGraffiti.lua:13-15
        local inv = self.chr:getInventory()
        return inv:containsEvalRecurse(stainPetrol) and inv:containsTagEval(ItemTag.CLEAN_STAINS, notBroken)
    end }
    -- issue #17：每個原版函式照 SEARCHES 把自己的找法各問一次「身上有沒有那樣東西」，記下找到幾個、有沒有貨物
    local asked = {}
    local gun = { magazine = "Thing", getMagazineType = function(self) return self.magazine end }
    local function thing(x) return x.thing == true end
    local function three(x, n) return x.thing == true and n == 3 end
    local function fuller(a, b) return a.rounds - b.rounds end
    local ASK = { containsEvalRecurse = { thing }, getAllEvalRecurse = { thing }, getFirstEvalRecurse = { thing }, getCountEvalRecurse = { thing },
        containsTagEvalRecurse = { "thing", thing }, getFirstTagEvalRecurse = { "thing", thing }, getFirstTagRecurse = { "thing" },
        containsTagRecurse = { "thing" }, getAllTagRecurse = { "thing" }, getItemFromTag = { "thing", true, true },
        containsTypeRecurse = { "Thing" }, getFirstTypeRecurse = { "Thing" }, getFirstTypeEvalRecurse = { "Thing", thing },
        getFirstTypeEvalArgRecurse = { "Thing", three, 3 }, getAllTypeRecurse = { "Thing" }, getAllTypeEvalRecurse = { "Thing", thing },
        getCountTypeEvalRecurse = { "Thing", thing }, getCountTypeRecurse = { "Thing" }, getItemCountRecurse = { "Thing" }, getItemCount = { "Thing", true },
        getItemsFromType = { "Thing", true }, getItemFromType = { "Thing", true, true }, getSomeTypeRecurse = { "Thing", 1 }, getSoapList = {},
        getBestEvalRecurse = { thing, fuller }, getBestEvalArgRecurse = { three, fuller, 3 } }
    local function ask(search)
        if search == "getBestMagazine" then return gunMethods.getBestMagazine(gun, p) end
        if search == "IsInventoryContainer" then -- 包紮：翻主背包每一個袋子的第一層（ISHealthPanel.lua:1059-1071）
            for _, x in ipairs(p.inv.list) do
                if x.inv and bagMethods.IsInventoryContainer(x) then for _, y in ipairs(x.inv.list) do if y.thing then return y end end end
            end
            for _, x in ipairs(p.inv.list) do if x.thing then return x end end
            return nil
        end
        return methods[search](p.inv, (table.unpack or unpack)(ASK[search]))
    end
    for _, side in pairs(SEARCHES) do
        for owner, functions in pairs(side) do
            for name, searches in pairs(functions) do
                assert(not _G[owner][name], owner .. "." .. name .. " has a stub of its own")
                _G[owner][name] = function()
                    for search in searches:gmatch("%w+") do
                        local r = ask(search)
                        local n, cargo = 0, false
                        if type(r) == "number" then n = r
                        elseif type(r) == "table" and r.size then
                            n = r:size()
                            for i = 0, n - 1 do cargo = cargo or M.inCapsule(r:get(i)) end
                        elseif r then n, cargo = 1, type(r) == "table" and M.inCapsule(r) end
                        asked[#asked + 1] = { owner .. "." .. name .. ":" .. search, n, cargo }
                    end
                    return "first", nil, "third"
                end
            end
        end
    end
    local function soapUses(soaps) -- ISWashClothing.lua:40-54
        local total = 0
        for i = 0, (soaps and soaps:size() or 0) - 1 do total = total + soaps:get(i).uses end
        return total
    end
    ISWashClothing.GetSoapRemaining, ISWashYourself.GetSoapRemaining = soapUses, soapUses
    contextKey[1] = CFarming_Interact.onContextKey -- 原版在自己的遊戲開始時登記，比這個 MOD 早
    -- 換彈輪盤：填的時候找一次，點下去再找一次（ISFirearmRadialMenu.lua:284-314 與各個 command）
    local slices, picked = {}, nil
    function getPlayerRadialMenu() return { slices = slices } end
    local fillWheel = ISFirearmRadialMenu.fillMenu
    ISFirearmRadialMenu.fillMenu = function(self)
        slices[1] = { command = { function(what, how) picked = { what, how, ask("getBestMagazine"), ask("getBestEvalArgRecurse"), ask("getCountTypeRecurse") } end, "gun", "best" } }
        slices[2] = { command = {} } -- 不能用的那格是空的
        return fillWheel(self)
    end
    -- 專用伺服器不執行 client 檔，server 檔（VehicleUtils）比 shared 晚載入：載入 shared 檔與下面兩項檢查時，這些表都不存在
    local later = { M = M.CargoLock }
    for owner in pairs(SEARCHES.client) do later[owner], _G[owner] = _G[owner], nil end
    for _, n in ipairs({ "ISInventoryTransferAction", "ISInventoryPaneContextMenu", "ISWorldObjectContextMenu", "ISVehicleMenu",
        "ISVehiclePartMenu", "ISVehicleMechanics", "ISCampingMenu", "VehicleUtils" }) do later[n], _G[n] = _G[n] or later[n], nil end
    M.CargoLock, M.hideCargo = nil, nil
    local engineSoapList, news = methods.getSoapList, {}
    for owner in pairs(SEARCHES.shared) do
        -- 洗衣也收清潔液，洗身體只收肥皂（ISWashClothing.lua:237、ISWashYourself.lua:168）
        news[owner] = function(_, character, sink) return { sink = sink, soaps = character:getInventory():getSoapList(nil, owner == "ISWashClothing") } end
        _G[owner].new = news[owner]
    end
    function ISChamberRound:chamberRound() return self.chr:getInventory():RemoveOneOf("Thing", true) end -- ISChamberRound.lua:53
    function ISEatFoodAction:getSecondItem() return self.fork or self.spoon end -- ISEatFoodAction.lua:256-272
    loadfile(MEDIA .. "/shared/MinidoracatPackThrow/HideCargo.lua")()
    check(methods.getSoapList ~= engineSoapList, "肥皂清單一直都不算貨物，不是包動作的 new")
    original.getSoapList = methods.getSoapList

    local function item(t, fields)
        local it = newItem(t)
        for k, v in pairs(fields or {}) do it[k] = v end
        function it:getCurrentUses() return self.uses end
        function it:getCurrentAmmoCount() return self.rounds end
        function it:isBroken() return self.broken == true end
        function it:getFluidContainer()
            local litres, kind = self.litres or self.bleach, self.bleach and "Bleach" or "Petrol"
            if not litres then return nil end
            return { isEmpty = function() return litres == 0 end, contains = function(_, f) return f == kind and litres > 0 end,
                getAmount = function() return litres end, getCapacity = function() return 10 end }
        end
        return it
    end
    local function put(inv, list) for _, x in ipairs(list) do inv:AddItem(x) end return list end
    -- 膠囊放主背包、排在最前面，貨物比自己的好；貨物裡還有一個袋子
    local function kit(uses, water, litres)
        return { item("Base.Wrench", { tag = "wrench" }), item("Base.Screwdriver", { tag = "screwdriver" }), item("Base.TirePump"),
            item("Base.EngineParts"), item("Base.EngineParts"), item("Base.BlowTorch", { uses = uses }), item("Base.WeldingMask", { mask = true }),
            item("Base.Bucket", { water = water }), item("Base.PetrolCan", { litres = litres }) }
    end
    local capsule, inner = instanceItem(M.TYPES[1].loaded), newItem("Base.Bag_Schoolbag", true)
    p.inv:AddItem(capsule)
    put(capsule.inv, kit(20, 5, 1))
    put(capsule.inv, { item("Base.EngineParts"), item("Base.EngineParts"), item("Base.EngineParts"), item("Base.ElectronicsScrap"), inner })
    put(inner.inv, { item("Base.EngineParts"), item("Base.TirePump") })
    local function cargo() -- 貨物有沒有少：件數、噴燈次數、水、油
        local n, uses, water, litres = 0, 0, 0, 0
        for _, x in ipairs(walk(capsule.inv, yes, {})) do
            n, uses, water, litres = n + 1, uses + (x.uses or 0), water + (x.water or 0), litres + (x.litres or 0)
        end
        return n .. "/" .. uses .. "/" .. water .. "/" .. litres
    end
    local before = cargo()
    local engine, wash, generator = { chr = p, cond = 40 }, { chr = p }, { chr = p, cond = 50 }

    check(ISFixGenerator.complete(generator) == false and generator.cond == 50 and cargo() == before,
        "只載入 shared 檔、廢料只在膠囊裡：修發電機做不成、狀況不變，貨物沒少")
    local scrap = item("Base.ElectronicsScrap")
    p.inv:AddItem(scrap)
    check(ISFixGenerator.complete(generator) == true and generator.cond == 54 and generator.used == scrap and scrap.container == nil
        and cargo() == before, "只載入 shared 檔、自己也有廢料：修發電機用掉自己的，貨物沒少")
    local worked = ISRepairEngine.complete(engine)
    ISWashVehicle.useWater(wash, 4)
    check(worked == true and engine.cond == 40 and ISWashVehicle.getWaterAmountForPlayer(p) == 0 and cargo() == before,
        "只載入 shared 檔、只有膠囊裡有：修引擎不加狀況、洗車沒有水，貨物一件一滴都沒少，動作的回傳值照原版")
    local mine = put(p.inv, { item("Base.EngineParts"), item("Base.EngineParts"), item("Base.Bucket", { water = 3 }) })
    ISRepairEngine.complete(engine)
    ISWashVehicle.useWater(wash, 4)
    check(engine.cond == 46 and mine[1].container == nil and mine[2].container == nil and mine[3].water == 0 and cargo() == before,
        "只載入 shared 檔、自己也有：修引擎用掉自己的 2 個、洗車用完自己的 3 公升，貨物沒少")
    p.inv:Remove(mine[3])

    M.CargoLock, later.M = later.M, nil
    for n, v in pairs(later) do _G[n] = v end
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/CargoLock.lua")()
    -- 比本 MOD 晚載入的模組也往物品選單加一項
    Events.OnFillInventoryObjectContextMenu.Add(function(_, context) context:addOption("late mod") end)
    local hairButton, beardButton = ISCharacterScreen.hairMenu, ISCharacterScreen.beardMenu -- 人物視窗的按鈕，比遊戲開始早建好
    for _, fn in ipairs(starts) do fn() end
    check(hairButton == ISCharacterScreen.hairMenu and beardButton == ISCharacterScreen.beardMenu, "剪髮、剃鬍的按鈕記住的就是包過的函式")
    local swapped = {}
    for owner, new in pairs(news) do if _G[owner].new ~= new then swapped[#swapped + 1] = owner end end
    check(#swapped == 0, "計時動作的 new 都是原版那個：引擎照它的參數名稱把動作送到伺服器（" .. table.concat(swapped, ",") .. "）")
    do
        local names
        local context = { clear = function() names = {} end, addOption = function(_, name) names[#names + 1] = name; return {} end }
        ISInventoryPane.getActualItems = function(items) return items end
        local function rightClick(x)
            names = { "Equip" }
            for _, fn in ipairs(itemMenu) do fn(0, context, { x }) end
            return table.concat(names, ",")
        end
        check(rightClick(inner) == getText("IGUI_MinidoracatPackThrow_CargoLocked") and rightClick(newItem("Base.Plank")) == "Equip,late mod",
            "右鍵點膠囊裡的貨物只有一行「拿不出來」，晚載入的模組也加不回選項；一般物品照列（" .. rightClick(inner) .. "）")
    end
    local hood = item("Base.EngineDoor2")
    local plates = setmetatable({ fixer = fixer("Base.BlowTorch", 2), global = fixer("Base.EngineParts", 2) }, { __index = fixingMethods })
    local function use()
        local r = {}
        ISWorldObjectContextMenu.fetchVars.haveFuel = "pump" -- 引擎看到身上任何深度有罐子就記下油泵
        preFill(0); r.pump = ISWorldObjectContextMenu.fetchVars.haveFuel
        ISWorldObjectContextMenu.doFillFuelMenu(nil, 0, nil); r.cans = got.cans
        ISVehicleMechanics.doPartContextMenu({ chr = p }); r.menu = got
        r.screwdriver = ISVehicleMechanics:getScrewdriver(p)
        ISVehicleMechanics.onRepairEngine(p); r.engine = got
        got = nil
        ISVehiclePartMenu.onInflateTire(p); r.tire = got
        ISVehicleMenu.FillMenuOutsideVehicle(p); r.outside = got
        ISVehicleMenu.onRemoveBurntVehicle(p); r.burnt = got
        ISInventoryPaneContextMenu.buildFixingMenu(hood, p, plates); r.fix = got
        ISInventoryPaneContextMenu.onFix(hood, p, plates); r.used = got.items
        r.tools = VehicleUtils.getItems(0)
        return r
    end

    local r = use()
    check(r.cans:size() == 0 and r.pump == nil and r.menu.parts == 0 and r.menu.wrench == nil and r.menu.pump == nil and r.screwdriver == nil
        and r.engine.wrench == nil and r.engine.part == nil and r.tire.pump == nil and not r.outside.mask and r.outside.torch == nil
        and r.outside.water == 0 and r.burnt.torch == nil and r.burnt.mask == nil and r.fix.fixer == nil and r.fix.global == nil
        and r.fix.uses == 0 and r.used == nil and next(r.tools, next(r.tools)) == nil,
        "東西只在膠囊裡：油泵、修引擎、工具、打氣、修零件、洗車、拆燒毀車都當作身上沒有")

    local pouch = newItem("Base.Bag_Schoolbag", true)
    for _, where in ipairs({ "主背包", "一般書包" }) do
        local own, home = kit(10, 3, 2), p.inv
        if where == "一般書包" then p.inv:AddItem(pouch); home = pouch.inv end
        put(home, own)
        local wrench, driver, pump, part, _, torch, mask, bucket, can = (table.unpack or unpack)(own)
        r = use()
        check(r.cans:size() == 1 and r.cans:get(0) == can and r.pump == "pump", "自己的在" .. where .. "：油泵只列自己那一罐")
        check(r.menu.parts == 2 and r.menu.wrench == wrench and r.menu.pump == pump and r.screwdriver == driver
            and r.engine.wrench == wrench and r.engine.part == part and r.tire.pump == pump
            and r.tire.main == (home == p.inv), "自己的在" .. where .. "：扳手、螺絲起子、打氣筒、引擎零件（" .. r.menu.parts .. " 個）都是自己的")
        check(r.outside.mask and r.outside.torch == torch and r.outside.water == 3 and r.burnt.torch == torch and r.burnt.mask == mask,
            "自己的在" .. where .. "：噴燈挑自己的 10 次、不挑膠囊裡的 20 次；洗車只算自己的 3 公升")
        check(r.fix.fixer == torch and r.fix.uses == 10 and r.fix.global == part and r.used:size() == 3 and r.used:get(0) == torch
            and r.used:get(1) == part and #r.tools["Base.Wrench"] == 1 and r.tools["Base.Wrench"][1] == wrench,
            "自己的在" .. where .. "：修零件的材料與安裝、拆卸的工具都是自己的")
        ISWashVehicle.useWater(wash, 4)
        engine.cond = 40
        ISRepairEngine.complete(engine)
        check(bucket.water == 0 and engine.cond == 46 and part.container == nil and own[5].container == nil
            and cargo() == before, "自己的在" .. where .. "：洗車用完自己的 3 公升、修引擎用掉自己的 2 個，膠囊裡的都沒少（" .. cargo() .. "）")
        for _, x in ipairs(own) do if x.container then x.container:Remove(x) end end
    end

    -- 引擎快滿了：只用需要的個數
    local two = put(pouch.inv, { item("Base.EngineParts"), item("Base.EngineParts") })
    engine.cond = 99
    ISRepairEngine.complete(engine)
    check(engine.cond == 100 and two[1].container == nil and two[2].container == pouch.inv and cargo() == before,
        "引擎 99 修到 100：自己的 2 個只用 1 個，膠囊裡的沒少")
    pouch.inv:Remove(two[2])

    -- 修零件：自己的不夠時不拿貨物湊；用光的、正在修的那件不算
    put(pouch.inv, { item("Base.BlowTorch", { uses = -1 }), item("Base.BlowTorch", { uses = 1 }), item("Base.EngineParts") })
    ISInventoryPaneContextMenu.buildFixingMenu(hood, p, plates)
    local short = got
    ISInventoryPaneContextMenu.onFix(hood, p, plates)
    check(short.fixer == nil and short.uses == 1 and short.global == nil and got.items == nil, "修零件的材料自己只有一半：不拿膠囊裡的湊數")
    local third = item("Base.EngineParts")
    put(pouch.inv, { item("Base.BlowTorch", { uses = 3 }), third, item("Base.EngineParts"), item("Base.BlowTorch", { uses = 5 }) })
    ISInventoryPaneContextMenu.onFix(third, p, plates)
    check(got.items:size() == 4 and got.items:get(3) ~= third and got.items:get(3).container == pouch.inv,
        "修零件的材料分在兩把噴燈、兩個零件：照原版順序湊滿就停，不拿正在修的那件")
    ISVehicleMenu.FillMenuOutsideVehicle(p)
    check(got.torch.uses == 5, "自己有四把噴燈（-1、1、3、5 次）：照原版挑剩最多次的")

    -- 自己的打氣筒壞了：原版點下去什麼都不做；另有一支好的就用那支。罐子滿了：引擎不算有罐子
    local broken, good = item("Base.TirePump", { broken = true }), item("Base.TirePump")
    put(pouch.inv, { broken, item("Base.PetrolCan", { litres = 10 }) })
    got = nil
    ISVehiclePartMenu.onInflateTire(p)
    local none = got.pump == nil
    put(pouch.inv, { good })
    ISVehiclePartMenu.onInflateTire(p)
    check(none and got.pump == good, "自己的打氣筒壞了：照原版不打氣，不拿膠囊裡的；多一支好的就用好的那支")
    ISWorldObjectContextMenu.fetchVars.haveFuel = "pump"
    preFill(0)
    local full = ISWorldObjectContextMenu.fetchVars.haveFuel
    local dry = put(pouch.inv, { item("Base.PetrolCan", { litres = 0 }) })
    ISWorldObjectContextMenu.fetchVars.haveFuel = "pump"
    preFill(0)
    check(full == nil and ISWorldObjectContextMenu.fetchVars.haveFuel == "pump", "油泵選單：自己的罐子滿了、膠囊裡那罐沒滿，算沒有罐子；有一個空罐就算有")
    for _, x in ipairs({ broken, good, dry[1] }) do pouch.inv:Remove(x) end

    -- 別的 MOD 在修引擎的動作裡做自己的工作：數量與扣料照它原本的算法，不能只有一半略過貨物（材料不用錢）
    ISRepairEngine.complete({ chr = p, own = function(self)
        got = { n = self.chr:getInventory():getNumberOfItem("Base.EngineParts", false, true),
            items = self.chr:getInventory():getSomeTypeRecurse("Base.EngineParts", 9) }
    end })
    check(got.n == 8 and got.items:size() == 9, "別的 MOD 借用修引擎的動作：它自己的數量（" .. got.n .. "）與扣料（" .. got.items:size() .. "）照舊")

    capsule.container:Remove(capsule)
    pouch.inv:AddItem(capsule)
    engine.cond = 40
    ISRepairEngine.complete(engine)
    check(engine.cond == 49 and cargo() == before, "膠囊放在書包裡：修引擎只用自己的 3 個")

    print("CargoLock：電瓶充電器、發電機、燈、接水、燒屍、營火、床單與繩梯、清潔都不選也不用掉膠囊貨物（issue #16），一般背包照找")
    local function worldCases()
        for i = #p.inv.list, 1, -1 do p.inv:Remove(p.inv.list[i]) end
        local function goods()
            return { item("Base.CarBattery1", { charge = 0.5 }), item("Base.CarBattery2", { charge = 0.5 }), item("Mod.Cell", { charge = 0.5, tag = "carBattery" }),
                item("Base.PetrolCan", { litres = 2 }), item("Base.ElectronicsScrap"), item("Base.LightBulbRed"), item("Base.Battery", { uses = 3 }),
                item("Base.Screwdriver", { tag = "screwdriver" }), item("Base.PipeWrench", { tag = "pipeWrench" }), item("Mod.Flint", { tag = "startFire" }),
                item("Base.Sheet"), item("Base.SheetRope"), item("Base.SheetRope"), item("Base.Hammer", { tag = "hammer" }), item("Base.Nails"),
                item("Base.Bleach", { bleach = 1 }), item("Base.Mop", { tag = "mop" }), item("Base.Book"), item("Base.Rope"), item("Base.Rope") }
        end
        -- 膠囊放在自己的書包前面的另一個袋子裡，貨物有一半在貨物裡的袋子：引擎先找到的是貨物
        local satchel, mine, box, inside = newItem("Base.Bag_Schoolbag", true), newItem("Base.Bag_Schoolbag", true),
            instanceItem(M.TYPES[1].loaded), newItem("Base.Bag_Schoolbag", true)
        satchel.inv:AddItem(box)
        box.inv:AddItem(inside)
        for i, x in ipairs(goods()) do (i % 2 == 0 and inside or box).inv:AddItem(x) end
        box.inv:AddItem(item("Base.Lighter"))
        local total = #walk(box.inv, yes, {})
        local function wall(tie, frame)
            return { frame = frame, countAddSheetRope = function() return 2 end, getSprite = function() return { getProperties = function()
                return { has = function(_, k) return tie == true and k == "TieSheetRope" end } end } end }
        end
        -- 引擎自己判斷要不要列（ISWorldObjectContextMenuLogic.java，行號見 CargoLock.lua）：故意不經過被換掉的搜尋
        local function engineMenu(window)
            local W, sub = ISWorldObjectContextMenu, { options = {} }
            local top, by = { options = { { name = "Mod", subOption = 0 }, { name = "Window", subOption = 7 } }, -- 別的 MOD 沒登記的子選單查不到
                getSubMenu = function(_, n) return n == 7 and sub or nil end }, {}
            local function has(pred) return #walk(p.inv, pred, {}) > 0 end
            local function add(menu, fn, ...)
                local a, b, c = ...
                local o = { param1 = W[fn], param2 = "objects", param3 = a, param4 = b, param5 = c }
                menu.options[#menu.options + 1] = o
                by[fn] = o
                return o
            end
            local burn = has(function(x) return x.litres ~= nil and x.litres > 0.5 end)
            if burn and (has(tagged("startFire")) or has(is("Lighter", notBroken)) or has(is("Matches", notBroken))) then add(top, "onBurnCorpse", 0, "corpse") end
            if not has(is("PipeWrench", notBroken)) and not has(tagged("pipeWrench", notBroken)) then
                add(top, "onPlumbItem", 0, "sink").notAvailable = true
            else add(top, "onPlumbItem", 0, "sink") end
            local fix = add(sub, "onFixGenerator", "generator", 0)
            if not has(is("ElectronicsScrap", notBroken)) then fix.notAvailable, fix.toolTip = true, "vanilla" end
            if has(is("Sheet", notBroken)) then add(sub, "onAddSheet", window, 0) end
            local sheets, ropes = #walk(p.inv, is("SheetRope"), {}) >= 2, #walk(p.inv, is("Rope"), {}) >= 2
            if window.frame then
                if has(is("Nails", notBroken)) and (sheets or ropes) then add(sub, "onAddSheetRope", window, 0, sheets).name = sheets and "sheet ropes" or "ropes" end
            elseif window:getSprite():getProperties():has("TieSheetRope") or has(is("Nails", notBroken)) and has(tagged("hammer", notBroken)) then
                if sheets then by.sheets = add(sub, "onAddSheetRope", window, 0, true) end
                if ropes then by.ropes = add(sub, "onAddSheetRope", window, 0, false) end
            end
            fillMenu(0, top, "objects", false)
            return by
        end
        local function on(option) return option ~= nil and not option.notAvailable end
        local FULL = "addBattery battery1 bleach bulb1 charge1 charge2 charge3 driver fire fuel genfix genfuel1 hammer modify mop nail petrol rope1 rope2 scrap sheet solvent tinder wallMop wrench"
        -- 每個工作都做一次：挑到、列出的名字；挑到貨物的寫 !名字
        local function jobs()
            local W = ISWorldObjectContextMenu
            for k in pairs(world) do world[k] = nil end
            for _, fn in ipairs({ "handleCarBatteryCharger", "onAddFuelGenerator", "onFixGenerator", "doLightSwitchOption", "onLightModify",
                "onPlumbItem", "onBurnCorpse", "onAddSheet", "doCleanBlood", "doCleanGraffiti" }) do W[fn]() end
            W.onAddSheetRope(nil, wall(), 0, true)
            ISCampingMenu.onAddFuel()
            ISCampingMenu.onLightFromLiterature()
            local out = {}
            for k, x in pairs(world) do out[#out + 1] = (type(x) == "table" and M.inCapsule(x) and "!" or "") .. k end
            table.sort(out)
            return table.concat(out, " ")
        end
        local function menu()
            local by = engineMenu(wall())
            local W, out = ISWorldObjectContextMenu, {}
            W.fetchVars = { haveBlood = "square", haveGraffiti = "square" } -- 引擎連貨物一起找，所以兩個都記下了
            preFill(0)
            for _, k in ipairs({ "onBurnCorpse", "onPlumbItem", "onFixGenerator", "onAddSheet", "sheets", "ropes" }) do
                if on(by[k]) then out[#out + 1] = k end
            end
            if W.fetchVars.haveBlood then out[#out + 1] = "blood" end
            if W.fetchVars.haveGraffiti then out[#out + 1] = "graffiti" end
            return table.concat(out, " "), by
        end
        local clean = { chr = p }
        local ALL = "onBurnCorpse onPlumbItem onFixGenerator onAddSheet sheets ropes blood graffiti"

        p.inv:AddItem(satchel)
        local seen, listed, by = jobs(), menu()
        check(seen == "" and listed == "" and by.onBurnCorpse.toolTip.description == getText("IGUI_MinidoracatPackThrow_CargoLocked")
            and by.onFixGenerator.toolTip.description == by.onBurnCorpse.toolTip.description,
            "東西只在膠囊裡：一樣都不選（" .. seen .. "），引擎自己列的選項變灰並寫原因（" .. listed .. "）")
        local gen = { chr = p, cond = 50, sp = true }
        queued = nil
        check(ISFixGenerator.isValid(gen) == false and ISFixGenerator.complete(gen) == false and gen.cond == 50 and queued == nil
            and not ISCleanBlood.isValid(clean) and not ISCleanGraffiti.isValid(clean),
            "東西只在膠囊裡：修發電機不加狀況、也不接著修；清血跡、清塗鴉的動作不成立")
        ISFixGenerator.continueFixing(gen) -- 多人的客戶端：perform 直接找下一份
        check(queued == nil, "東西只在膠囊裡：多人接著修也不排膠囊裡的廢料")

        for _, where in ipairs({ "主背包", "一般書包", "一般書包，沒帶膠囊" }) do
            p.inv:AddItem(mine)
            local home = where == "主背包" and p.inv or mine.inv
            local own = put(home, goods())
            if where == "一般書包，沒帶膠囊" then p.inv:Remove(satchel) end
            seen, listed = jobs(), menu()
            check(seen == FULL and listed == ALL, "自己的在" .. where .. "：每個工作挑到的、列出的都是自己的（" .. seen .. "；" .. listed .. "）")
            check(ISCleanBlood.isValid(clean) and ISCleanGraffiti.isValid(clean), "自己的在" .. where .. "：清血跡、清塗鴉做得下去")
            for _, x in ipairs(own) do x.container:Remove(x) end
            p.inv:Remove(mine)
        end
        listed, by = menu()
        check(by.onFixGenerator.toolTip == "vanilla" and by.onBurnCorpse == nil and by.onAddSheet == nil, "身上什麼都沒有：原版自己的灰字與不列照舊")

        -- 修發電機：廢料先搬到主背包再用；做完找下一份，也只找自己的
        p.inv:AddItem(satchel)
        p.inv:AddItem(mine)
        local first, second = item("Base.ElectronicsScrap"), item("Base.ElectronicsScrap")
        p.inv:AddItem(first)
        mine.inv:AddItem(second)
        ISFixGenerator.complete(gen)
        local next1 = queued
        second.container:Remove(second)
        p.inv:AddItem(second)
        ISFixGenerator.complete(gen)
        check(gen.cond == 58 and next1 == second and gen.used == second and queued == nil and second.container == nil and #walk(box.inv, yes, {}) == total,
            "修發電機：用掉自己的 2 份、接著修只排自己的，膠囊裡的沒少（狀況 " .. gen.cond .. "）")

        -- 門檻：燒屍的汽油要超過 0.5 公升、清塗鴉要 1.25 公升，自己的不夠就不拿貨物湊
        local own = item("Base.PetrolCan", { litres = 0.5 })
        put(mine.inv, { own, item("Base.Matches"), item("Base.Mop", { tag = "mop" }) })
        local half = menu()
        own.litres = 0.6
        local more = menu()
        own.litres = 1.25
        local enough = menu()
        check(half == "" and more == "onBurnCorpse" and enough == "onBurnCorpse graffiti",
            "自己的汽油 0.5／0.6／1.25 公升：燒屍要超過 0.5、清塗鴉要 1.25（" .. half .. "｜" .. more .. "｜" .. enough .. "）")
        for i = #mine.inv.list, 1, -1 do mine.inv:Remove(mine.inv.list[i]) end

        -- 沒有點火標籤的打火機（引擎的型別備援，這條才看壞沒壞；原版的打火機有標籤）：自己的壞了、膠囊裡有好的就不能燒
        local lighter = item("Base.Lighter", { broken = true })
        put(mine.inv, { item("Base.PetrolCan", { litres = 2 }), lighter })
        local broke = menu()
        lighter.broken = false
        check(broke == "" and menu() == "onBurnCorpse", "燒屍：沒有點火標籤的打火機壞了就變灰，好的才能用")
        for i = #mine.inv.list, 1, -1 do mine.inv:Remove(mine.inv.list[i]) end

        -- 要兩樣東西的工作：自己只有其中一樣、另一樣在膠囊裡，也做不了
        local crossed = {}
        for _, x in ipairs({ item("Base.Mop", { tag = "mop" }), item("Base.Bleach", { bleach = 1 }), item("Base.PetrolCan", { litres = 2 }),
            item("Base.ElectronicsScrap"), item("Base.Screwdriver", { tag = "screwdriver" }) }) do
            local W = ISWorldObjectContextMenu
            mine.inv:AddItem(x)
            world.modify = nil
            W.doLightSwitchOption()
            if ISCleanBlood.isValid(clean) or ISCleanGraffiti.isValid(clean) or W.canCleanBlood(p, "square") or W.canCleanGraffiti(p, "square")
                or world.modify then crossed[#crossed + 1] = x.type end
            mine.inv:Remove(x)
        end
        check(#crossed == 0, "清血跡、清塗鴉、改裝檯燈：自己只有一樣、另一樣在膠囊裡，不能做（" .. table.concat(crossed, ",") .. "）")

        -- 扳手：壞的不算；自己只有別的 MOD 的（標籤）扳手也算，而且就用那支
        local bad = item("Base.PipeWrench", { broken = true, tag = "pipeWrench" })
        mine.inv:AddItem(bad)
        local withBad = on(engineMenu(wall()).onPlumbItem)
        local tag = item("Mod.Wrench", { tag = "pipeWrench" })
        mine.inv:AddItem(tag)
        ISWorldObjectContextMenu.onPlumbItem()
        check(not withBad and on(engineMenu(wall()).onPlumbItem) and world.wrench == tag, "接水：自己的扳手壞了就變灰，自己只有標籤扳手時用那支")
        mine.inv:Remove(bad)
        mine.inv:Remove(tag)
        world.wrench = nil
        check(pcall(ISWorldObjectContextMenu.onPlumbItem, "objects", 0, "sink") and world.wrench == nil,
            "接水：點下去時自己的扳手已經不在身上，什麼都不做（原版會拿著空值往下做、引擎報錯）")

        -- 繩梯：需要 2 條，自己的不夠不湊；兩種繩子分開看；窗框只有一項，自己的普通繩夠就能做；鎚子、釘子要自己的
        local ropes = put(mine.inv, { item("Base.SheetRope"), item("Base.Rope"), item("Base.Nails"), item("Base.Hammer", { tag = "hammer" }) })
        local mixed = engineMenu(wall())
        local extra = item("Base.Rope")
        local mixedFrame = engineMenu(wall(false, true)).onAddSheetRope
        mine.inv:AddItem(extra)
        local two, frame = engineMenu(wall()), engineMenu(wall(false, true)).onAddSheetRope
        local sheet2 = item("Base.SheetRope")
        mine.inv:AddItem(sheet2)
        local both = engineMenu(wall(false, true)).onAddSheetRope
        mine.inv:Remove(sheet2)
        world.rope1, world.rope2 = nil, nil
        ISWorldObjectContextMenu.onAddSheetRope(nil, frame.param3, 0, frame.param5)
        check(not on(mixed.sheets) and not on(mixed.ropes) and not on(two.sheets) and on(two.ropes) and on(frame)
            and world.rope1 == ropes[2] and world.rope2 == extra, "繩梯：床單繩與普通繩各 1 條不夠；普通繩 2 條只亮普通繩那項，窗框那一項照樣能用普通繩")
        check(frame.param5 == false and frame.name == getText("ContextMenu_Add_escape_rope") and on(both) and both.param5 and both.name == "sheet ropes"
            and not on(mixedFrame) and mixedFrame.param5 and mixedFrame.name == "sheet ropes",
            "窗框那一項寫的是真的會用掉的繩子：自己只有普通繩夠就改成普通繩，床單繩夠或兩種都不夠就不改")
        mine.inv:Remove(ropes[4])
        local noHammer, tied = engineMenu(wall()), engineMenu(wall(true))
        local bareFrame = on(engineMenu(wall(false, true)).onAddSheetRope)
        mine.inv:AddItem(ropes[4])
        mine.inv:Remove(ropes[3])
        local noNails = engineMenu(wall())
        check(not on(noHammer.ropes) and not bareFrame and on(tied.ropes) and not on(noNails.ropes),
            "繩梯：鎚子或釘子只在膠囊裡就變灰（窗框也一樣），能直接綁的不用工具")
        mine.inv:AddItem(ropes[3])
        mine.inv:Remove(ropes[4])
        p.inv:Remove(satchel)
        check(on(engineMenu(wall(false, true)).onAddSheetRope), "窗框：身上完全沒有鎚子、也沒帶膠囊，原版照樣列，這裡不改")
        check(pcall(fillMenu, 0, nil, "objects", true), "手把的試探呼叫（test）不碰選單")
        p.inv:Remove(mine)
    end
    worldCases()

    print("CargoLock：工具、材料、肥皂、釣魚、種菜、挖土、動物、家具、油漆、換彈、縫補、抽菸都不選也不用掉膠囊貨物（issue #17），一般背包照找")
    local function restCases()
        for i = #p.inv.list, 1, -1 do p.inv:Remove(p.inv.list[i]) end
        local W = ISWorldObjectContextMenu
        local function a(fields) -- 一件東西符合全部問法；貨物的都比較好，要挑最好的就會挑到
            local it = item("Base.Thing", { thing = true, tag = "thing", soap = true, uses = 1, rounds = 1 })
            for k, v in pairs(fields or {}) do it[k] = v end
            return it
        end
        local mine, box, inside = newItem("Base.Bag_Schoolbag", true), instanceItem(M.TYPES[1].loaded), newItem("Base.Bag_Schoolbag", true)
        local function all(want) -- 每個函式做一次；找到的不是 want 個、或找到貨物的（!）
            asked = {}
            for _, side in pairs(SEARCHES) do
                for owner, functions in pairs(side) do for name in pairs(functions) do _G[owner][name]({}) end end
            end
            local bad = {}
            for _, r in ipairs(asked) do if r[2] ~= want or r[3] then bad[#bad + 1] = r[1] .. "=" .. tostring(r[2]) .. (r[3] and "!" or "") end end
            table.sort(bad)
            return #asked, table.concat(bad, " ")
        end
        local n, bad = all(0)
        check(n > 100 and bad == "", "身上什麼都沒有：" .. n .. " 個找法都找不到（" .. bad .. "）")
        -- 膠囊在主背包最前面：包紮只翻第一層的袋子，這樣才會碰到
        p.inv:AddItem(box)
        put(box.inv, { inside, a({ uses = 9, rounds = 9 }) })
        put(inside.inv, { a({ uses = 9, rounds = 9 }) })
        n, bad = all(0)
        check(bad == "", "東西只在膠囊裡：" .. n .. " 個找法都當作沒有（" .. bad .. "）")
        for _, where in ipairs({ "主背包", "一般書包", "一般書包，沒帶膠囊" }) do
            p.inv:AddItem(mine)
            local own = a();
            (where == "主背包" and p.inv or mine.inv):AddItem(own)
            if where == "一般書包，沒帶膠囊" then p.inv:Remove(box) end
            n, bad = all(1)
            check(bad == "", "自己的在" .. where .. "：" .. n .. " 個找法都只找到自己那一件（" .. bad .. "）")
            own.container:Remove(own)
            p.inv:Remove(mine)
        end
        check(vanillaAgain(), "每個函式做完，搜尋都換回原版")
        local r1, r2, r3 = ISShovelGroundCursor.GetEmptyItem()
        check(r1 == "first" and r2 == nil and r3 == "third", "原版回傳幾個值就回傳幾個（挖土找袋子回傳型別與物品兩個）")

        -- 壞了的東西：原版要好的才算的，這裡也一樣；「有沒有這個標籤」原版不看壞沒壞
        p.inv:AddItem(box)
        local own, seen = a({ broken = true }), {}
        p.inv:AddItem(own)
        asked = {}
        ISInventoryPaneContextMenu.doClothingPatchMenu()
        ISFarmingMenu.doFarmingMenu2()
        for _, r in ipairs(asked) do seen[r[1]:match(":(%w+)")] = r[2] end
        check(seen.getItemFromType == 0 and seen.getItemFromTag == 0 and seen.getFirstTagRecurse == 1 and seen.containsTagRecurse == 1
            and seen.containsTypeRecurse == 0, "自己的壞了：縫補、種菜照原版的規矩，要好的不算、不挑好壞的照算")
        p.inv:Remove(own)

        -- 換彈輪盤：填的時候與點下去的時候都只有自己的；別的參數照傳
        ISFirearmRadialMenu.fillMenu({ playerNum = 0 })
        slices[1].command[1](slices[1].command[2], slices[1].command[3])
        local none = picked
        own = a()
        mine.inv:AddItem(own)
        p.inv:AddItem(mine)
        ISFirearmRadialMenu.fillMenu({ playerNum = 0 })
        slices[1].command[1](slices[1].command[2], slices[1].command[3])
        check(none[1] == "gun" and none[2] == "best" and none[3] == nil and none[4] == nil and none[5] == 0 and picked[3] == own and picked[4] == own
            and picked[5] == 1 and vanillaAgain(), "換彈輪盤：點下去再找一次也不選膠囊裡的彈匣與子彈，一般書包裡自己的找得到")
        -- 肥皂：引擎把連貨物一起算的清單交過來，剩幾次只算自己的
        local engineSoaps, washing = engineSoapList(p.inv, nil, true), ISWashClothing.new(ISWashClothing, p, "sink")
        check(washing.sink == "sink" and washing.soaps:size() == 1 and washing.soaps:get(0) == own, "洗衣動作自己建的肥皂清單只有自己的")
        local bleach = item("Base.Bleach", { cleaner = true })
        mine.inv:AddItem(bleach)
        check(ISWashClothing.new(ISWashClothing, p).soaps:size() == 2 and ISWashYourself.new(ISWashYourself, p).soaps:size() == 1, "清潔液照原版：洗衣算、洗身體不算")
        mine.inv:Remove(bleach)
        -- 上膛：子彈在執行時才扣
        local gunner = { chr = p }
        local loose, cargoLeft = a(), #walk(box.inv, yes, {})
        p.inv:AddItem(loose)
        local first, second = ISChamberRound.chamberRound(gunner), ISChamberRound.chamberRound(gunner)
        check(first == loose and not second and own.container == mine.inv and #walk(box.inv, yes, {}) == cargoLeft and vanillaAgain(),
            "上膛：只扣主背包的，沒有就不上膛；不從膠囊裡扣，也不從書包裡扣（原版只通知客戶端主背包少了東西）")
        check(engineSoaps:size() == 3 and ISWashClothing.GetSoapRemaining(engineSoaps) == 1 and ISWashYourself.GetSoapRemaining(engineSoaps) == 1
            and ISWashClothing.GetSoapRemaining(nil) == 0, "肥皂剩幾次：引擎清單裡的貨物不算（自己 1 次、貨物 18 次），沒有清單是 0")
        -- 互動鍵播種：原版登記的是原本那個函式，要換成包過的
        check(#contextKey == 1 and contextKey[1] == CFarming_Interact.onContextKey, "互動鍵只剩包過的那個函式，沒有重複登記")
        -- equip：大部分工作用它拿工具
        W.addToolTip = function() return {} end
        check(W.equip(p, "Thing") == own and W.equip(p, thing) == own, "把工具拿到手上：依型別、依條件都是自己的")
        mine.inv:Remove(own)
        check(W.equip(p, "Thing") == nil and W.equip(p, thing) == nil, "工具只在膠囊裡：拿不到手上")

        -- 引擎自己列的選項：要先起身的（處理函式在第一個參數）與直接執行的（在 onSelect）兩種
        for i = #box.inv.list, 1, -1 do box.inv:Remove(box.inv.list[i]) end
        for i = #mine.inv.list, 1, -1 do mine.inv:Remove(mine.inv.list[i]) end
        local function up(fn, target, ...) return { onSelect = function() end, param1 = W[fn], param2 = target, param3 = (...), param4 = select(2, ...), param5 = select(3, ...), param6 = select(4, ...) } end
        local function direct(owner, fn, target, ...) return { onSelect = owner[fn], target = target, param1 = (...), param2 = select(2, ...), param3 = select(3, ...) } end
        for _, fn in ipairs({ "onRemovePlant", "onChopTree", "onUnbarricade", "onUnbarricadeMetal", "onUnbarricadeMetalBar", "onScytheGrass", "onRakeDung",
            "onDigGraves", "onFillGrave", "onDestroy", "onFishingNet", "onAddBaitToWater", "onAddBaitToFishingNet", "onBarricade", "onTakeWater",
            "onClearAshes", "onRemoveGroundCoverItemStump", "onRemoveGroundCoverItemHammerOrPickAxe" }) do
            W[fn] = function() end
        end
        ISInventoryBuildMenu.onTakeThing = function() end
        local function shown(option) -- 引擎列好、交給 MOD 之後：亮著嗎
            fillMenu(0, { options = { option }, getSubMenu = function() end }, "objects", false)
            assert(not option.notAvailable or option.toolTip.description:find("CargoLocked", 1, true), "greyed out without the reason")
            return not option.notAvailable
        end
        local function clear() for _, c in ipairs({ box.inv, mine.inv }) do for i = #c.list, 1, -1 do c:Remove(c.list[i]) end end end
        -- { 選項, 工具的標籤或型別, 這個工具是第幾個參數 }：貨物有就變灰；自己有好的就亮、而且換成自己的；自己的壞了照樣灰
        local wrong = {}
        p.isBuildCheat = function() return p.cheat == true end
        for _, t in ipairs({ { "onRemovePlant", "CUT_PLANT" }, { "onChopTree", "CHOP_TREE" }, { "onForceOpen", "CROWBAR" }, { "onUnbarricade", "REMOVE_BARRICADE" },
            { "onTakeThing", "TAKE_DIRT", direct = ISInventoryBuildMenu }, { "onScytheGrass", "SCYTHE", 1 }, { "onRakeDung", "TAKE_DUNG", 1 },
            { "onClearAshes", "CLEAR_ASHES" }, { "onRemoveGroundCoverItemStump", "REMOVE_STUMP" }, { "onRemoveGroundCoverItemHammerOrPickAxe", "PICK_AXE" },
            { "onRemoveGroundCoverItemHammerOrPickAxe", "STONE_MAUL" }, { "onRemoveGroundCoverItemHammerOrPickAxe", "SLEDGEHAMMER" },
            { "onRemoveGroundCoverItemHammerOrPickAxe", "CLUB_HAMMER" },
            { "onDigGraves", "DIG_GRAVE", 2 }, { "onFillGrave", "DIG_GRAVE", 2 }, { "onDestroy", "SLEDGEHAMMER", 2, direct = W } }) do
            local fn, tag, k = t[1], t[2], t[3]
            local theirs, ours = item("Base.Tool", { tag = tag }), item("Base.Tool", { tag = tag })
            local key = k and "param" .. (t.direct and k or k + 2)
            local function make(found)
                local args = { k == 1 and found or p, k == 2 and found or "y", "z" }
                if t.direct then return direct(t.direct, fn, "objects", args[1], args[2], args[3]) end
                return up(fn, "objects", args[1], args[2], args[3])
            end
            put(box.inv, { theirs })
            local alone = shown(make(theirs))
            put(mine.inv, { ours })
            local option = make(theirs)
            local lit = shown(option) and (not key or option[key] == ours)
            ours.broken = true
            local broke = shown(make(theirs))
            if alone or not lit or broke then wrong[#wrong + 1] = fn end
            clear()
        end
        check(#wrong == 0, "割草、砍樹、撬、拆板、挖土、割牧草、耙糞、清灰、樹樁、採礦、挖墳、填墳、大鎚：只在膠囊裡或自己的壞了就變灰，自己有好的就亮而且用自己的（" .. table.concat(wrong, ",") .. "）")

        local theirs = item("Base.Sledgehammer", { tag = "SLEDGEHAMMER" })
        put(box.inv, { theirs })
        p.cheat = true
        local cheating = direct(W, "onDestroy", "objects", p, theirs)
        check(shown(cheating) and cheating.param2 == theirs, "大鎚：開了建造作弊，只有膠囊裡有也照亮，交給游標的還是那把（中途關掉作弊時游標會問它的型別）")
        p.cheat = false
        clear()

        -- 餐具：有就吃得快、心情好一點；new 連貨物一起找
        local spoon, fork = item("Base.Spoon", { tag = "SPOON" }), item("Base.Fork", { tag = "FORK" })
        local mySpoon, myFork = item("Base.Spoon", { tag = "SPOON" }), item("Base.Fork", { tag = "FORK" })
        local function eatWith() return ISEatFoodAction.getSecondItem({ character = p, spoon = spoon, fork = fork }) end
        put(box.inv, { spoon, fork })
        local none = eatWith()
        put(mine.inv, { mySpoon })
        local withSpoon = eatWith()
        put(mine.inv, { myFork })
        local withFork = eatWith()
        myFork.broken = true
        check(none == nil and withSpoon == mySpoon and withFork == myFork and eatWith() == mySpoon,
            "吃東西：膠囊裡的湯匙、叉子不算，自己有好的才用")
        clear()

        -- 拆金屬板要噴燈：原版找不到噴燈還是會拆（不用工具），所以一定要變灰
        local lamp, ownLamp = item("Base.BlowTorch", { uses = 10 }), item("Base.BlowTorch", { uses = 0 })
        put(box.inv, { lamp })
        put(mine.inv, { ownLamp })
        local empty = shown(up("onUnbarricadeMetal", "objects", "window", 0)) or shown(up("onUnbarricadeMetalBar", "objects", "window", 0))
        ownLamp.uses = 1
        check(not empty and shown(up("onUnbarricadeMetal", "objects", "window", 0)) and shown(up("onUnbarricadeMetalBar", "objects", "window", 0)),
            "拆金屬板：自己的噴燈空了就變灰，剩 1 次就能拆")
        clear()

        -- 每件一項的選項：貨物那一項變灰，自己那一項照亮
        local ours, theirs = item("Base.Net"), item("Base.Net")
        put(mine.inv, { ours })
        put(box.inv, { theirs })
        local nets = {}
        for _, x in ipairs({ theirs, ours }) do
            nets[#nets + 1] = tostring(shown(up("onFishingNet", "objects", p, x))) .. tostring(shown(up("onAddBaitToWater", "objects", x, p)))
                .. tostring(shown(up("onAddBaitToFishingNet", "objects", p, "net", x)))
        end
        check(nets[1] == "falsefalsefalse" and nets[2] == "truetruetrue", "漁網、撒餌、網子加餌：貨物那一項變灰、自己那一項照亮（" .. nets[1] .. "｜" .. nets[2] .. "）")
        clear()

        -- 圍窗：三種各要幾樣東西，少一樣就變灰，不拿貨物湊；開了建造作弊不管
        local function materials()
            return { item("Base.Hammer", { tag = "hammer" }), item("Base.Plank"), item("Base.Nails"), item("Base.Nails"), item("Base.BlowTorch", { uses = 1 }),
                item("Base.SheetMetal"), item("Base.WeldingRods", { uses = 1 }), item("Base.WeldingRods", { uses = 2 }), item("Base.MetalBar"), item("Base.MetalBar"), item("Base.MetalBar") }
        end
        local KINDS = { "carpentry_01_8", "constructedobjects_01_24", "constructedobjects_01_55" }
        local function boards()
            local out = ""
            for _, sprite in ipairs(KINDS) do out = out .. (shown(up("onBarricade", sprite, p, "window")) and "1" or "0") end
            return out
        end
        put(box.inv, materials())
        local before17 = boards()
        p.cheat = true
        local cheating = boards()
        p.cheat = false
        local each = {}
        for i in ipairs(materials()) do -- 自己少第 i 件
            local list = materials()
            table.remove(list, i)
            put(mine.inv, list)
            each[i] = boards()
            for _, x in ipairs(list) do mine.inv:Remove(x) end
        end
        local iron = materials()
        for i = 9, 11 do iron[i] = item("Base.IronBar") end
        put(mine.inv, iron)
        local withIron = boards()
        for _, x in ipairs(iron) do mine.inv:Remove(x) end
        check(before17 == "000" and cheating == "111" and withIron == "111" and table.concat(each, " ") == "011 011 011 011 100 101 110 110 110 110 110",
            "圍窗：東西只在膠囊裡三種都變灰；自己少哪一件就只有用得到它的變灰（" .. before17 .. "｜" .. table.concat(each, " ") .. "）；鐵棒三根也行；建造作弊照亮")
        clear()

        -- 裝水：全部裝滿（只有清單）、裝一個（清單是空的，帶第一個）、只有一個（沒有清單）
        local sink = { canTransferFluidTo = function(_, fluid) return not fluid.refused end } -- 髒水不能加進某些混合液
        local function bottle(name, litres, dirty, refused)
            local it = item("Base.WaterBottle")
            it.getName = function() return name end
            it.getFluidContainer = function() return { isFull = function() return litres >= 1 end, canAddFluid = function() return not dirty end, refused = refused } end
            return it
        end
        local cargoA, cargoB, ownA, ownFull, ownOil = bottle("Bottle", 0), bottle("Bottle", 0), bottle("Bottle", 0), bottle("Bottle", 1), bottle("Bottle", 0, true)
        put(box.inv, { cargoA, cargoB })
        local onlyCargo = { shown(up("onTakeWater", "objects", sink, { cargoA, cargoB }, nil, 0)), shown(up("onTakeWater", "objects", sink, {}, cargoA, 0)),
            shown(direct(W, "onTakeWater", "objects", sink, nil, cargoA)) }
        put(mine.inv, { ownFull, ownOil, bottle("Jar", 0), bottle("Bottle", 0, false, true), ownA })
        local fillAll, fillOne = up("onTakeWater", "objects", sink, { cargoA, ownA, cargoB, ownFull }, nil, 0), up("onTakeWater", "objects", sink, {}, cargoA, 0)
        local single = direct(W, "onTakeWater", "objects", sink, nil, ownA)
        check(not onlyCargo[1] and not onlyCargo[2] and not onlyCargo[3] and shown(fillAll) and #fillAll.param4 == 2 and fillAll.param4[1] == ownA and fillAll.param4[2] == ownFull
            and shown(fillOne) and fillOne.param5 == ownA and shown(single) and single.param3 == ownA,
            "裝水：只有膠囊裡的瓶子就變灰；全部裝滿只裝自己的，順序不變；裝一個換成自己同名、沒滿、這個水源倒得進去的那個")
        clear()

        -- 沙盒允許從膠囊拿出貨物時，說明不再叫人展開車才行
        SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
        put(box.inv, { item("Base.Tool", { tag = "CROWBAR" }) })
        local option = up("onForceOpen", "objects", "door", 0)
        fillMenu(0, { options = { option }, getSubMenu = function() end }, "objects", false)
        check(option.notAvailable and option.toolTip.description == "IGUI_MinidoracatPackThrow_CargoTakeOutFirst", "可以拿出貨物的沙盒：照樣變灰，說明改成先拿出來")
        SandboxVars = saved.SandboxVars
        for i = #p.inv.list, 1, -1 do p.inv:Remove(p.inv.list[i]) end
    end
    restCases()
    local shelf = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local f = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json", "rb")
        local text = f:read("*a")
        f:close()
        if (text:match('"IGUI_MinidoracatPackThrow_CargoTakeOutFirst"%s*:%s*"([^"]*)"') or "") == "" then shelf[#shelf + 1] = lang end
    end
    check(#shelf == 0, "16 種語言都有「先拿出來」的說明（缺：" .. table.concat(shelf, ",") .. "）")

    local real = ISVehicleMenu.FillMenuOutsideVehicle
    p.inv:AddItem(capsule)
    p.getInventory = function() error("vanilla broke") end
    local ok, err = pcall(real, p)
    local okWash = pcall(ISWashVehicle.useWater, wash, 1)
    p.getInventory = function() return p.inv end
    check(not ok and not okWash and tostring(err):find("vanilla broke", 1, true) ~= nil and vanillaAgain()
        and p.inv:getFirstTypeRecurse(PUMP) ~= nil, "原版中途出錯：錯誤照樣丟出來；做完之後別的搜尋照原版，看得到貨物")

    for _, n in ipairs(NAMES) do _G[n] = saved[n] end
    for _, k in ipairs(keys) do loaded[k] = savedLoaded[k] end
end
vehicleCases()
end

print("Effects：每個落地結果用膠囊編號收掉那次飛行（收車煙霧在別格、丟出展開、落地被拒、沒中），預覽照同格、沒結果的照舊最多停 1.5 秒")
local function effectsCases() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { Events = Events, getCell = getCell }
    local draw
    Events = setmetatable({ OnPreUIDraw = { Add = function(fn) draw = fn end } },
        { __index = function() return { Add = function() end } end })
    getTexture = function(p) return p end
    getCell = function() return { addLamppost = function() end } end
    IsoLightSource = { new = function() return {} end }
    getSoundManager = function() return { PlayWorldSoundImpl = function() end } end
    getNumActivePlayers = function() return 0 end
    UIManager = { DrawTexture = function() end }
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Effects.lua")()
    local E = M.Effects
    local function at(ms) nowMs = nowMs + ms; draw() end
    local function fly(id, capsuleId) E.play({ id = id, kind = "flight", x0 = 1, y0 = 1, z0 = 0, x = 5, y = 1, z = 0, capsuleId = capsuleId }) end
    -- landed miss after arrival: gone at the reply
    fly("f1", 7)
    at(600)
    local before = E.active.f1 ~= nil
    E.play({ id = "m1", kind = "miss", x = 5, y = 1, z = 0, capsuleId = 7 })
    at(1)
    local missGone = E.active.f1 == nil and E.active.m1 == nil
    -- no outcome at all (a lost message): capped at FLIGHT_MS + REST_MS
    fly("f2", 8)
    at(500 + 1500 - 10)
    local restsOn = E.active.f2 ~= nil
    at(20)
    local restEnds = E.active.f2 == nil
    -- an outcome while still in the air: it finishes flying, then goes (no jump back mid-air)
    fly("f3", 9)
    at(200)
    local age = E.endFlight(9, "miss")
    at(200)
    local stillFlying = E.active.f3 ~= nil
    at(110)
    local landedGone = E.active.f3 == nil
    -- another capsule's outcome does not touch this flight
    fly("f4", 10)
    at(700)
    local unknown = E.endFlight(11, "miss")
    at(1)
    check(before and missGone and restsOn and restEnds and age == 200 and stillFlying and landedGone and unknown == nil
        and E.active.f4 ~= nil,
        "沒中：落地後回覆一到就收掉；回覆比落地早就飛完再收；別的膠囊的結果不影響；完全沒有結果的照舊最多停 1.5 秒")
    E.active = {}
    -- a vehicle capture: the pack smoke plays on the vehicle's centre (7,3), not the aim square (5,1); same id ends it
    fly("v1", 20)
    at(600)
    E.play({ id = "p1", kind = "pack", x = 7, y = 3, z = 0, capsuleId = 20 })
    at(1)
    local vehicleGone = E.active.v1 == nil and E.active.p1 ~= nil
    -- a throw that unpacks: the unpack smoke with the thrown id ends it (on any square)
    fly("t1", 21)
    at(600)
    E.play({ id = "u1", kind = "unpack", x = 6, y = 2, z = 0, capsuleId = 21 })
    at(1)
    local unpackGone = E.active.t1 == nil
    -- a throw refused at the landing (BLOCKED, SAFEHOUSE, record refusal): "miss" with the id ends it at the reply
    fly("t2", 22)
    at(650)
    E.play({ id = "r1", kind = "miss", x = 5, y = 1, z = 0, capsuleId = 22 })
    at(1)
    local refusedGone = E.active.t2 == nil
    -- smoke with an id never pops a flight of another id lying on its square
    fly("t3", 23)
    at(600)
    E.play({ id = "u2", kind = "unpack", x = 5, y = 1, z = 0, capsuleId = 99 })
    at(1)
    local otherKept = E.active.t3 ~= nil
    E.active = {}
    -- the admin preview: no ids; its unpack on the same square pops its flight
    E.play({ id = "pf", kind = "flight", x0 = 1, y0 = 1, z0 = 0, x = 5, y = 1, z = 0 })
    at(500)
    E.play({ id = "pu", kind = "unpack", x = 5, y = 1, z = 0 })
    at(1)
    local previewGone = E.active.pf == nil and E.active.pu ~= nil
    check(vehicleGone and unpackGone and refusedGone and otherKept and previewGone,
        "收車煙霧在車心（不在落點）也用編號收掉飛行；丟出展開、落地被拒同樣馬上收；別的編號的煙霧不動這次飛行；預覽沒有編號，照同格收")
    E.active = {}
    -- Project Viewpoint's 3D view: nothing drawn while it is on, the effect still ends and calls onDone; drawn as
    -- before when the view is off, when Viewpoint is not there, and when its check throws
    local drawn, ended = 0, 0
    local savedDraw = { getNumActivePlayers, getSpecificPlayer, getCore, isoToScreenX, isoToScreenY, Viewpoint }
    getNumActivePlayers = function() return 1 end
    getSpecificPlayer = function() return {} end
    getCore = function() return { getZoom = function() return 1 end } end
    isoToScreenX, isoToScreenY = function() return 0 end, function() return 0 end
    UIManager.DrawTexture = function() drawn = drawn + 1 end
    local function smoke(id, viewOn)
        Viewpoint = viewOn and { Loot = { viewOn = viewOn } } or nil
        drawn = 0
        E.play({ id = id, kind = "unpack", x = 5, y = 1, z = 0, onDone = function() ended = ended + 1 end })
        at(50)
        local n = drawn
        at(60000)
        return n
    end
    local plain = smoke("vp0", nil)
    local off = smoke("vp1", function() return false end)
    local on = smoke("vp2", function() return true end)
    local broken = smoke("vp3", function() error("gone") end)
    check(plain == 1 and off == 1 and on == 0 and broken == 1 and ended == 4 and next(E.active) == nil,
        "Project Viewpoint 的 3D 視角開著時不畫煙霧（照樣結束並呼叫 onDone）；沒裝、視角關著、它的檢查出錯時照畫")
    getNumActivePlayers, getSpecificPlayer, getCore, isoToScreenX, isoToScreenY, Viewpoint = savedDraw[1], savedDraw[2],
        savedDraw[3], savedDraw[4], savedDraw[5], savedDraw[6]
    Events, getCell = saved.Events, saved.getCell
end
effectsCases()

print("Tooltip：帕魯球（空的四級與裝了動物的）多一列「時間靜止」說明，膠囊沒有；說明在每種語言都在框內換行")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { Info = M.Info, typeOn = M.Rules.typeOn, tm = getTextManager, core = getCore, tip = ISToolTipInv,
        infoLoaded = loaded["MinidoracatPackThrow/Info"], tipLoaded = loaded["ISUI/ISToolTipInv"], sandbox = SandboxVars }
    local strings = {}
    local function width(s) return 7 * select(2, s:gsub("[^\128-\191]", "")) end
    getTextManager = function()
        return { MeasureStringX = function(_, _, s) return width(s) end, getFontHeight = function() return 16 end }
    end
    getCore = function() return { getScreenHeight = function() return 4000 end } end
    M.Rules.typeOn = function() return true end
    local records = {}
    M.Info = {
        T = function(k) return strings[k] or ("T:" .. k) end,
        get = function(id) return records[id] end,
        status = function() return nil end,
        rows = function(r)
            if r.kind == "vehicle" then
                return { { strings.Vehicle or "T:Vehicle", "Chevalier D6 Pickup Truck (Military Surplus Edition)" },
                    { "", "Wrench, Jack, Tire Pump, Gas Can, Duct Tape, Hammer, Screwdriver, Spare Tire, First Aid Kit" } }
            end
            return { { strings.Animal or "T:Animal", "Hop" }, { strings.AgeDays or "T:AgeDays", "12" } }
        end,
        thingName = function() return "Hop" end,
    }
    loaded["MinidoracatPackThrow/Info"], loaded["ISUI/ISToolTipInv"] = true, true
    ISToolTipInv = { render = function(self) self:drawRect(0, 0, self.width, 120, 1, 0, 0, 0) end }
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Tooltip.lua")()
    local Tip = M.Tooltip
    Tip.install()
    local capsule, sphere
    for _, t in ipairs(M.TYPES) do
        if t.sphere then sphere = sphere or t else capsule = capsule or t end
    end
    local nextId = 700
    local function item(ft, kind)
        nextId = nextId + 1
        local id = nextId
        if kind then records[id] = { ok = true, kind = kind, state = "PACKED" } end
        return { getFullType = function() return ft end, getID = function() return id end }
    end
    local function hasNote(rows)
        for _, row in ipairs(rows or {}) do if row[2] == M.Info.T("SphereTime") then return row[1] == "" and row[3] == "muted" end end
        return false
    end
    local spheresEmpty = true
    for _, t in ipairs(M.TYPES) do
        if t.sphere and not hasNote(Tip.rows(item(t.empty))) then spheresEmpty = false end
    end
    check(spheresEmpty and hasNote(Tip.rows(item(sphere.loaded, "animal")))
        and not hasNote(Tip.rows(item(capsule.empty))) and not hasNote(Tip.rows(item(capsule.loaded, "vehicle"))),
        "四級空帕魯球與裝了動物的帕魯球都有「時間靜止」說明列（灰色說明）；空膠囊與裝了車的膠囊沒有")
    -- whether the empty one comes back: every item, both states, the right key and colour; the lost-on-a-miss line
    -- only on empty spheres with WildCaptureFailConsumes on; a live change shows on the next hover (cache keys)
    local function find(rows, key)
        for _, row in ipairs(rows or {}) do if row[2] == "T:" .. key then return row end end
        return nil
    end
    -- capsule return, sphere return, lost on a miss (the two returns are separate options since 2026-10-17)
    local function setSandbox(cap, sph, gone)
        SandboxVars = { MinidoracatPackThrow = { ReturnEmptyCapsule = cap, ReturnEmptySphere = sph,
            WildCaptureFailConsumes = gone } }
    end
    local kinds = {
        { name = "空膠囊", ft = capsule.empty, key = "Empty" },
        { name = "裝了車的膠囊", ft = capsule.loaded, kind = "vehicle", key = "Loaded" },
        { name = "空帕魯球", ft = sphere.empty, key = "EmptySphere", sphere = true },
        { name = "裝了動物的帕魯球", ft = sphere.loaded, kind = "animal", key = "LoadedSphere", sphere = true },
    }
    local wrong = {}
    for _, state in ipairs({ { true, true, false }, { false, false, true }, { true, false, true }, { false, true, false } }) do
        setSandbox(state[1], state[2], state[3])
        for _, k in ipairs(kinds) do
            local back = k.sphere and state[2] or (not k.sphere and state[1])
            local rows = Tip.rows(item(k.ft, k.kind))
            local on, off = find(rows, "ReturnOn_" .. k.key), find(rows, "ReturnOff_" .. k.key)
            local row = back and on or off
            local fail = find(rows, "FailGone")
            local wantFail = k.ft == sphere.empty and state[3]
            if not row or (back and off) or (not back and on) or row[1] ~= "" or row[3] ~= (back and "muted" or "warn")
                or (fail ~= nil) ~= wantFail or (fail and fail[3] ~= "warn") then
                wrong[#wrong + 1] = k.name .. (back and "/歸還" or "/不歸還") .. (state[3] and "/會消失" or "")
            end
        end
    end
    -- order on an empty sphere: usage, return, fail, time note
    setSandbox(false, false, true)
    local es = Tip.rows(item(sphere.empty))
    local order = {}
    for i, row in ipairs(es) do order[row[2]] = i end
    local a, b, c, d = order["T:EmptySphere"], order["T:ReturnOff_EmptySphere"], order["T:FailGone"], order["T:SphereTime"]
    local okOrder = a ~= nil and b ~= nil and c ~= nil and d ~= nil and a < b and b < c and c < d
    -- a loaded capsule: return line before the preview hint (the last row)
    local lc = Tip.rows(item(capsule.loaded, "vehicle"))
    local okLoaded = lc[#lc][2] == "T:PreviewHint" and lc[#lc - 1][2] == "T:ReturnOff_Loaded"
    -- a live change: the same item, hovered again after the admin switched it, shows the other line
    local same = item(capsule.loaded, "vehicle")
    setSandbox(true, true, false)
    local before = find(Tip.rows(same), "ReturnOn_Loaded") ~= nil
    setSandbox(false, true, false)
    local after = find(Tip.rows(same), "ReturnOff_Loaded") ~= nil
    SandboxVars = nil
    local default = find(Tip.rows(item(capsule.empty)), "ReturnOn_Empty") ~= nil and find(Tip.rows(item(sphere.empty)), "FailGone") == nil
    check(#wrong == 0 and okOrder and okLoaded and before and after and default,
        "會不會歸還：四種物品各照自己的設定（膠囊看 ReturnEmptyCapsule、帕魯球看 ReturnEmptySphere，膠囊開帕魯球關與反過來都對）寫對應的一列（開＝灰字、關＝警告色），空帕魯球在「沒抓到會消失」開著時多一列警告；"
            .. "順序是用法→歸還→會消失→時間靜止、裝了車的膠囊歸還列在預覽提示前；管理員改設定後下一次滑過就換；沒有沙盒值時照預設（歸還、不消失）（"
            .. table.concat(wrong, ",") .. "）")
    -- every language, every capsule and sphere, empty and loaded: every value wraps inside the box (framework
    -- Text.wrap), labelled rows too (the French type row made the box 805-930 px wide, user 2026-10-17); the sphere
    -- note is drawn whole
    local UI = MinidoracatUI and MinidoracatUI.v1
    if not (UI and UI.CAPABILITIES and UI.CAPABILITIES.textWrap) then
        print("  SKIP  沒有框架 Text.wrap（見上方 UI 段），跳過換行檢查")
    else
        local bad, frWidest, renders = {}, 0, 0
        for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
          for _, state in ipairs({ { true, false }, { false, true } }) do
            setSandbox(state[1], state[1], state[2])
            local fh = assert(io.open(MEDIA .. "/shared/Translate/" .. lang .. "/Tooltip.json", "rb"))
            local data = Json.decode(fh:read("*a"))
            fh:close()
            strings = {}
            for k, v in pairs(data) do strings[k:gsub("^Tooltip_MinidoracatPackThrow_", "")] = v end
            -- a fresh copy per language: the rows are built once and kept (empty capsules per type)
            ISToolTipInv = { render = function(self) self:drawRect(0, 0, self.width, 120, 1, 0, 0, 0) end }
            loadfile(MEDIA .. "/client/MinidoracatPackThrow/Tooltip.lua")()
            M.Tooltip.install()
            for _, t in ipairs(M.TYPES) do
                for _, ft in ipairs({ t.empty, t.loaded }) do
                    local loadedOne = ft == t.loaded
                    local texts, box = {}, nil
                    local cls = {
                        drawRect = function(_, x, y, w) if y > 0 then box = { x = x, w = w } end end,
                        drawRectBorder = function() end,
                        drawText = function(_, s, x) texts[#texts + 1] = { s = s, x = x } end,
                    }
                    local self = setmetatable({ width = 200, y = 0,
                        item = item(ft, loadedOne and (t.sphere and "animal" or "vehicle") or nil),
                        tooltip = { getFont = function() return "Small" end },
                        backgroundColor = { a = 0.5, r = 0, g = 0, b = 0 }, borderColor = { a = 1, r = 1, g = 1, b = 1 } },
                        { __index = cls })
                    ISToolTipInv.render(self)
                    renders = renders + 1
                    local inside = box ~= nil
                    for _, tx in ipairs(texts) do
                        if box and tx.x + width(tx.s) > box.x + box.w - 5 then inside = false end
                    end
                    if lang == "FR" and box then frWidest = math.max(frWidest, box.w) end
                    local ok = inside
                    if t.sphere then
                        -- the note is the last row: its lines are the texts at the end that are pieces of it
                        local note, lines = (strings.SphereTime or ""):gsub(" ", ""), {}
                        for k = #texts, 1, -1 do
                            local s = texts[k].s
                            if note == "" or s == "" or not note:find((s:gsub(" ", "")), 1, true) then break end
                            table.insert(lines, 1, s)
                        end
                        ok = ok and note ~= "" and table.concat(lines):gsub(" ", "") == note
                            and not (lang == "FR" and #lines < 2)
                    end
                    if not ok then bad[#bad + 1] = lang .. ":" .. ft end
                end
            end
          end
        end
        check(#bad == 0 and renders == 16 * 2 * 2 * #M.TYPES,
            "16 種語言、歸還開與關（沒抓到會消失關與開）、七種膠囊與四級帕魯球的空的與裝了的提示框：每一行（含有標籤的款式列、歸還列）都在框內，帕魯球說明整段畫出（法文至少兩行）（"
                .. table.concat(bad, ",") .. "）")
        check(frWidest > 0 and frWidest <= 400,
            "法文提示框不再被款式列撐寬：最寬 " .. frWidest .. " px（上限 400；舊版只換無標籤的列時約 750）")
    end
    M.Info, M.Rules.typeOn, getTextManager, getCore, ISToolTipInv = saved.Info, saved.typeOn, saved.tm, saved.core, saved.tip
    SandboxVars = saved.sandbox
    loaded["MinidoracatPackThrow/Info"], loaded["ISUI/ISToolTipInv"] = saved.infoLoaded, saved.tipLoaded
end)() end

print("Preview：預覽視窗的清單放不下時少列幾種貨物、最後一列「其餘 N 種」，收進的人照樣看得到；短清單不變")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local Kit = M.UIKit
    if not (Kit and Kit.ok) then
        print("  SKIP  沒有框架（見上方 UI 段），跳過預覽視窗版面")
        return
    end
    local UI = Kit.UI
    local saved = { tm = getTextManager, core = getCore, text = getText, orNull = getTextOrNull, sm = getScriptManager,
        panel = ISPanel, scene = ISUI3DScene, win = UI.Window, button = UI.Button, fh = Kit.FH, info = M.Info,
        preview = M.Preview, infoLoaded = loaded["MinidoracatPackThrow/Info"] }
    -- EN strings (%1, %2 filled in) and an EN-like font: taller than the harness default, 7 px per character
    local en = {}
    for _, file in ipairs({ "Tooltip", "UI" }) do
        local fh = assert(io.open(MEDIA .. "/shared/Translate/EN/" .. file .. ".json", "rb"))
        for k, v in pairs(Json.decode(fh:read("*a"))) do en[k] = v end
        fh:close()
    end
    getText = function(k, a, b)
        local s = en[k] or k
        s = s:gsub("%%1", tostring(a)):gsub("%%2", tostring(b)):gsub("%%%%", "%%")
        return s
    end
    getTextOrNull = function(k) return en[k] end
    local function width(s) return 7 * select(2, tostring(s):gsub("[^\128-\191]", "")) end
    getTextManager = function()
        return { MeasureStringX = function(_, _, s) return width(s) end,
            getFontHeight = function(_, font) return font == UIFont.Medium and 23 or 19 end }
    end
    getCore = function() return { getScreenWidth = function() return 1920 end, getScreenHeight = function() return 1080 end } end
    getScriptManager = function() return { getVehicle = function() return nil end, FindItem = function() return nil end } end
    Kit.FH = 19
    ISPanel = {}
    function ISPanel:derive() local c = setmetatable({}, { __index = self }); c.__index = c; return c end
    function ISPanel:new(x, y, w, h) return setmetatable({ x = x, y = y, width = w, height = h }, self) end
    function ISPanel:initialise() end
    function ISPanel:addChild() end
    local java = { fromLua1 = function() end, fromLua2 = function() end, fromLua3 = function() end }
    ISUI3DScene = { new = function(_, x, y)
        return { javaObject = java, initialise = function() end, instantiate = function() end, setView = function() end,
            getX = function() return x end, getY = function() return y end }
    end }
    UI.Window = { new = function()
        local nop = function() end
        return { contentTop = function() return 24 end, setHeight = nop, addChild = nop, addToUIManager = nop,
            setVisible = nop, bringToTop = nop, getIsVisible = function() return true end }
    end }
    UI.Button = { new = function() return {} end }
    for _, n in ipairs({ "Vehicles/ISUI/ISUI3DScene", "ISUI/ISInventoryPaneContextMenu" }) do loaded[n] = true end
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Info.lua")()
    local Info = M.Info
    loaded["MinidoracatPackThrow/Info"] = true
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/Preview.lua")()
    local Preview = M.Preview
    -- a pickup with twelve cargo kinds and six modifications (the Mods row wraps to two lines)
    local function record(kinds, mods)
        local d = { engine = 80, body = 64, fuel = 7.5, fuelCap = 20, battery = 37, missing = {}, mods = {}, cargo = {},
            cargoN = 0 }
        for i = 1, mods do d.mods[i] = "Heavy Duty Part " .. i end
        for i = 1, kinds do
            d.cargo[i] = { name = "Cargo Item " .. string.char(64 + i), n = 20 - i }
            d.cargoN = d.cargoN + 20 - i
        end
        return { ok = true, script = "Base.PickUpTruck", name = "Chevalier Pickup", by = "test", state = "PACKED", d = d }
    end
    local current
    Info.get = function() return current end
    local function open(r)
        current = r
        local w = Preview.open(1)
        local drawn = {}
        w.body.drawText = function(_, s, x, y) drawn[#drawn + 1] = { s = s, x = x, y = y } end
        w.body:render()
        local rowsDrawn = 0
        for _, t in ipairs(drawn) do -- values only: labels and the title sit at the list's left edge (12 + 440 + 12)
            if t.y >= 0 and t.y < w.noteY and t.x > 12 + 440 + 12 then
                rowsDrawn = rowsDrawn + 1
            end
        end
        return w, rowsDrawn
    end
    local function count(w, pattern)
        local n = 0
        for _, line in ipairs(w.lines) do if line[2]:find(pattern, 1, true) then n = n + 1 end end
        return n
    end
    local long = record(12, 6)
    local w, drawnLong = open(long)
    local fit, shownKinds = w:listRows(), count(w, "Cargo Item ")
    local packedBy = false
    for _, line in ipairs(w.lines) do if line[1] == en.Tooltip_MinidoracatPackThrow_PackedBy then packedBy = true end end
    local more = getText("Tooltip_MinidoracatPackThrow_CargoMore", tostring(12 - shownKinds))
    -- the Mods row wraps: its label line plus the label-less lines up to the next labelled row
    local modsLines, inMods = 0, false
    for _, line in ipairs(w.lines) do
        if line[1] == en.Tooltip_MinidoracatPackThrow_Mods then inMods, modsLines = true, 1
        elseif inMods and line[1] == "" then modsLines = modsLines + 1
        else inMods = false end
    end
    check(#w.lines <= fit and drawnLong == #w.lines and packedBy and shownKinds < 12 and count(w, more) == 1
        and modsLines >= 2 and w.lines[#w.lines][1] == en.Tooltip_MinidoracatPackThrow_PackedBy,
        "12 種貨物＋換兩行的改裝（EN 字高 19）：清單 " .. #w.lines .. " 行 ≤ 放得下的 " .. fit .. " 行、每行都畫出；列 "
            .. shownKinds .. " 種，其餘 " .. (12 - shownKinds) .. " 種寫在「and N more kinds」；最後一列「Packed by」")
    -- a short list is exactly the uncut one
    local short = record(2, 0)
    local ws = open(short)
    local direct = Info.rows(short, true)
    check(#ws.lines == #direct - 1 and count(ws, "more kinds") == 0 and count(ws, "Cargo Item ") == 2,
        "短清單（2 種貨物、沒有改裝）不受影響：全部列出、沒有「其餘 N 種」")
    -- a burnt shell reads like vanilla's ISVehicleMenu.getVehicleDisplayName: "Burnt <unburnt name>" in this player's
    -- language (unburnt key first, then its own); no key at all: the snapshot name, worded by Snapshot.displayName
    local function vs(name) return { getName = function() return name end, getCarModelName = function() return nil end } end
    local scripts = { ["Base.LuxuryCarBurnt"] = vs("LuxuryCarBurnt"), ["Base.AmbulanceBurnt"] = vs("AmbulanceBurnt"),
        ["Base.ModVanBurnt"] = vs("ModVanBurnt"), ["Base.PickUpTruck"] = vs("PickUpTruck") }
    local names = { IGUI_VehicleNameLuxuryCar = "Mercia Lang 4000", IGUI_VehicleNameLuxuryCarBurnt = "Burnt Lang key",
        IGUI_VehicleNameAmbulanceBurnt = "Ambulance", IGUI_VehicleNamePickUpTruck = "Chevalier Pickup",
        IGUI_VehicleNameBurntCar = "Burnt %1" }
    getScriptManager = function() return { getVehicle = function(_, s) return scripts[s] end } end
    local textNow, orNullNow = getText, getTextOrNull
    getText = function(k, a) return (string.gsub(names[k] or k, "%%1", tostring(a))) end
    getTextOrNull = function(k) return names[k] end
    local burnt = { Info.carName("Base.LuxuryCarBurnt", "x"), Info.carName("Base.AmbulanceBurnt", "x"),
        Info.carName("Base.ModVanBurnt", "Burnt ModVan (server)"), Info.carName("Base.PickUpTruck", "x") }
    getText, getTextOrNull = textNow, orNullNow
    check(burnt[1] == "Burnt Mercia Lang 4000" and burnt[2] == "Burnt Ambulance" and burnt[3] == "Burnt ModVan (server)"
        and burnt[4] == "Chevalier Pickup", "燒燬車殼的名字跟原版一樣：「燒燬的 <沒燒的車名>」（" .. table.concat(burnt, "／") .. "）")
    local trailer = M.Condition.of({ { id = "TrailerTrunk", i = "Base.TrailerTrunk", c = 100 },
        { id = "TrailerAnimalFood", i = "Base.TrailerTrunk", c = 100 }, { id = "TrailerToolbox", i = "Mod.Toolbox", c = 100 } })
    local bare = M.Condition.of({ { id = "TrailerTrunk", c = 0 }, { id = "TrailerToolbox", c = 0 } })
    check(#trailer.mods == 1 and trailer.mods[1] == "Mod.Toolbox" and #bare.missing == 1 and bare.missing[1] == "TrailerTrunk",
        "拖車原廠的車廂（TrailerTrunk、TrailerAnimalFood）不算改裝、拆掉了算缺件；別的 MOD 的 Trailer 開頭零件照舊算改裝")
    -- issue #18; the tooltip (Info.details) and the Economy listing (Trade.view) both word Condition.of
    local instanceNow = instanceItem
    instanceItem = function() return { getMaxCapacity = function() return 59 end } end
    local function shown(max, fuel, cond)
        local d = M.Condition.of(M.Query.summary(1, { parts = { GasTank = { item = "Mod.Tank59", icond = cond, amount = fuel, max = max } } }).parts)
        return tostring(d.fuel) .. "/" .. tostring(d.fuelCap)
    end
    check(shown(1300, 1200) == "1200/1300" and shown(200, 150) == "150/200" and shown(1300, 700, 50) == "700/780",
        "膠囊提示框與市場明細：油量／容量照車上那顆油箱，耐久折扣照舊")
    check(shown(nil, 1200) == "1200/nil" and shown(nil, 50) == "50/59" and shown(nil, 50, 50) == "50/nil" and shown(nil, 35, 50) == "35/35",
        "舊紀錄：油比普通油箱（算過耐久）裝得下的還多，就只寫油量，不寫錯的容量")
    instanceItem = instanceNow
    getTextManager, getCore, getText, getTextOrNull, getScriptManager = saved.tm, saved.core, saved.text, saved.orNull, saved.sm
    ISPanel, ISUI3DScene, UI.Window, UI.Button, Kit.FH = saved.panel, saved.scene, saved.win, saved.button, saved.fh
    M.Info, M.Preview, loaded["MinidoracatPackThrow/Info"] = saved.info, saved.preview, saved.infoLoaded
end)() end

print("ThrowCursor：丟出與抓取的游標開著時，站著的角色轉向瞄準的那一格（按下時已經面向目標，不用等轉身）")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { core = getCore, queue = ISTimedActionQueue, cell = getCell }
    for _, n in ipairs({ "TimedActions/ISThrowCapsuleAction", "TimedActions/ISPressCapsuleAction" }) do loaded[n] = true end
    loadfile(MEDIA .. "/client/MinidoracatPackThrow/ThrowCursor.lua")()
    local Cursor = M.ThrowCursor
    local busy = false
    ISTimedActionQueue = { isPlayerDoingAction = function() return busy end }
    local function player(o)
        o = o or {}
        local p = { faced = {} }
        function p:isPlayerMoving() return o.moving == true end
        function p:getVehicle() return o.vehicle end
        function p:isSitOnGround() return o.sitting == true end
        function p:getX() return 10.5 end
        function p:getY() return 20.5 end
        function p:faceLocation(x, y) self.faced[#self.faced + 1] = x .. "," .. y end
        return p
    end
    local function cursor(mode, p) return setmetatable({ mode = mode, character = p }, { __index = Cursor }) end
    local function turned(mode, o, x, y)
        local p = player(o)
        local r = cursor(mode, p):face(x or 15, y or 20)
        return r and table.concat(p.faced, ";") or "-"
    end
    busy = true
    local whileBusy = turned("throw")
    busy = false
    check(turned("throw") == "15,20" and turned("capture", nil, 8, 24) == "8,24" and turned("press") == "-"
        and turned("restore") == "-",
        "丟出與抓取的游標轉向瞄準的那一格（faceLocation 那一格的中心，跟丟出動作同一點）；按下按鈕與管理員補回不轉")
    check(turned("throw", { moving = true }) == "-" and turned("throw", { vehicle = {} }) == "-"
        and turned("throw", { sitting = true }) == "-" and whileBusy == "-" and turned("throw", nil, 10, 20) == "-",
        "走路中（沒在瞄準的走路沿面向走，轉身會改走向）、在車上、坐在地上、正在做別的動作、瞄準自己那一格：都不轉")
    -- the engine calls render every frame with the square under the mouse: that is where the turn happens
    getCore = function()
        local col = { getR = function() return 1 end, getG = function() return 1 end, getB = function() return 1 end }
        return { getGoodHighlitedColor = function() return col end, getBadHighlitedColor = function() return col end }
    end
    local p = player()
    local c = cursor("throw", p)
    c.getFloorCursorSprite = function() return { RenderGhostTileColor = function() end } end
    c.renderTooltip = function() end
    getCell = function() return { getDrag = function() return c end } end -- the open cursor is the drag
    c:render(13, 17, 0, {})
    check(table.concat(p.faced, ";") == "13,17", "游標每一幀的 render 都轉向滑鼠下的那一格")
    getCore, ISTimedActionQueue, getCell = saved.core, saved.queue, saved.cell
end)() end

print("ThrowCursor：丟出後同一幀別的 MOD 再畫一次游標，提示框不留在畫面上（Workshop 留言 2026-10-25）")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { cell = getCell, core = getCore, queue = ISTimedActionQueue, menu = ISWorldObjectContextMenu,
        bo = ISBuildingObject, joy = JoypadState, act = ISThrowCapsuleAction, info = M.Info }
    M.Info = { carName = function(script) return script end } -- the Info section above unloads the real one
    local Cursor = M.ThrowCursor
    -- IsoCell.setDrag: deactivates the previous drag, found the way KahluaTableImpl.rawget finds it (the instance, then
    -- the metatable's own keys: IsoCell.java:2558-2568, KahluaTableImpl.java:98)
    local drag
    local cell = { getDrag = function() return drag end }
    function cell:setDrag(item)
        if drag and drag ~= item then
            local t, f = drag, nil
            while t and f == nil do f = rawget(t, "deactivate"); t = getmetatable(t) end
            if f then f(drag) end
        end
        drag = item
    end
    getCell = function() return cell end
    local col = { getR = function() return 1 end, getG = function() return 1 end, getB = function() return 1 end }
    getCore = function()
        return { getGoodHighlitedColor = function() return col end, getBadHighlitedColor = function() return col end }
    end
    local shown, queued = {}, 0 -- tooltips in the UI manager; throws queued
    ISWorldObjectContextMenu = { addToolTip = function()
        local t = { backgroundColor = {} }
        function t:setVisible(v) self.visible = v end
        function t:addToUIManager() shown[self] = true end
        function t:removeFromUIManager() shown[self] = nil end
        return t
    end }
    local function onScreen()
        local n = 0
        for t in pairs(shown) do if t.visible then n = n + 1 end end
        return n
    end
    ISTimedActionQueue = { isPlayerDoingAction = function() return false end, add = function() queued = queued + 1 end }
    ISThrowCapsuleAction = { new = function() return {} end }
    ISBuildingObject = { derive = function(self, name) return setmetatable({ Type = name }, { __index = self }) end,
        init = function() end, getFloorCursorSprite = function() return { RenderGhostTileColor = function() end } end }
    JoypadState = { players = {} }
    local p = { getPlayerNum = function() return 0 end, isPlayerMoving = function() return false end,
        getVehicle = function() end, isSitOnGround = function() return false end, getX = function() return 10.5 end,
        getY = function() return 20.5 end, faceLocation = function() end }
    Cursor.onInfo({ capsuleId = 7, ok = true, script = "Base.TestCar" })
    local cur = Cursor.new(p, { getID = function() return 7 end }, "throw")
    cell:setDrag(cur)
    cur:render(15, 20, 0, {})
    local before = onScreen()
    -- the left click (vanilla tryBuild with dragNilAfterPlace and skipBuildAction): setDrag(nil) -> deactivate, create
    cell:setDrag(nil)
    cur:create(15, 20, 0)
    local closed = onScreen()
    -- A second keyboard building handler (42.23: OnDoTileBuilding_Keyboard) draws the same drag again this frame.
    cur:render(15, 20, 0, {})
    check(before == 1 and closed == 0 and queued == 1 and onScreen() == 0,
        "丟出後（游標已關、已排入丟出）同一幀別的 MOD 再畫一次游標：提示框不再出現（開著 " .. before .. "、關掉 " .. closed
        .. "、再畫一次後 " .. onScreen() .. "）")
    getCell, getCore, ISTimedActionQueue, ISWorldObjectContextMenu = saved.cell, saved.core, saved.queue, saved.menu
    ISBuildingObject, JoypadState, ISThrowCapsuleAction, M.Info = saved.bo, saved.joy, saved.act, saved.info
end)() end

print("ISThrowCapsuleAction:waitToStart：只等真的要轉身的角度；腰扭得過去的小角度馬上丟（使用者 2026-10-16 還是等一兩秒）")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    local saved = { base = ISBaseTimedAction, now = nowMs }
    ISBaseTimedAction = { derive = function(self, name) return setmetatable({ Type = name }, { __index = self }) end }
    loaded["TimedActions/ISBaseTimedAction"] = true
    loadfile(MEDIA .. "/shared/TimedActions/ISThrowCapsuleAction.lua")()
    -- anim = the body's angle, dir = the facing just set; the engine twists the waist up to getMaxTwist() (15 deg)
    local function waits(anim, dir, turning, startedMsAgo)
        local p = {}
        function p:faceLocation() end
        function p:getAnimAngle() return anim end
        function p:getDirectionAngle() return dir end
        function p:getMaxTwist() return 15 end
        function p:shouldBeTurning() return turning == true end
        local a = setmetatable({ character = p, x = 15, y = 20 }, { __index = ISThrowCapsuleAction })
        if startedMsAgo then a.waitMs = nowMs - startedMsAgo end
        return a:waitToStart()
    end
    check(waits(0, 10) == false and waits(0, 16) == false and waits(175, -175) == false and waits(30, 30) == false,
        "落點偏 10 度、16 度（含跨 180 度）：腰扭得過去，身體不會轉，馬上開始丟")
    check(waits(0, 40) == true and waits(170, -150) == true and waits(0, 10, true) == true,
        "偏 40 度（引擎下一幀才開始轉）或正在轉身：等身體轉過去再丟（動作片段要等轉身，伺服器從 start 起算）")
    check(waits(0, 90, true, 1600) == false, "等超過 1.5 秒一定開始，卡住的狀態不會堵住佇列")
    ISBaseTimedAction, nowMs = saved.base, saved.now
    loaded["TimedActions/ISBaseTimedAction"] = nil
end)() end

print("Craft：33 條配方（每種三個難度、同難度膠囊材料相同、帕魯球逐級升級、電池按件）、逐款難度閘門、類別過濾、Neat Crafting 與原版類別包裝、開著的視窗重建、16 種語言")
do (function() -- 獨立函式：主程式的 local 已接近 200 個上限
    require "MinidoracatPackThrow/Recipes"
    local Recipes, Rules, CAT = M.Recipes, M.Rules, M.Recipes.CATEGORY
    local LEVELS = { 2, 3, 4 }
    local f = io.open(MEDIA .. "/../scripts/MinidoracatPackThrow_recipes.txt", "rb")
    local txt = f:read("*a"):gsub("/%*.-%*/", "")
    f:close()
    local bad, inputs, time, elec, n = {}, {}, {}, {}, 0
    for name, body in txt:gmatch("craftRecipe%s+([%w_]+)%s*(%b{})") do
        n = n + 1
        local v = Recipes.VARIANT[name]
        if not v then
            bad[#bad + 1] = name .. " no type"
        else
            local fn = "MinidoracatPackThrow_craft" .. v.t.id .. Recipes.LEVEL_NAME[v.level]
            if not (body:find("OnTest = " .. fn .. ",", 1, true) and body:find("OnAddToMenu = " .. fn .. ",", 1, true)
                and type(_G[fn]) == "function") then bad[#bad + 1] = name .. " hooks" end
            if not body:find("category = " .. CAT .. ",", 1, true) then bad[#bad + 1] = name .. " category" end
            local out = body:match("outputs%s*(%b{})") or ""
            if not out:find("item 1 " .. v.t.empty .. ",", 1, true) then bad[#bad + 1] = name .. " output" end
            inputs[name] = body:match("inputs%s*(%b{})") or ""
            for line in inputs[name]:gmatch("[^\n]+") do
                if (line:find("carbattery", 1, true) or line:find("Base.Battery]", 1, true)) and not (line:find("mode:destroy", 1, true)
                    and line:find("ItemCount", 1, true)) then bad[#bad + 1] = name .. " battery" end
            end
            time[name] = tonumber(body:match("time = (%d+),"))
            elec[name] = tonumber(body:match("SkillRequired = [^,]-Electricity:(%d+)")) or 0
        end
    end
    check(n == 3 * #M.TYPES and #bad == 0, "每種三條配方（簡易、標準、困難），OnTest 與 OnAddToMenu 都指向存在的全域函式、在「丟出收納」類別、"
        .. "產出那一種空的；電池 destroy 帶 ItemCount（" .. n .. " 條；" .. table.concat(bad, ",") .. "）")
    local same, chain, harder = true, true, true
    for _, t in ipairs(M.TYPES) do
        for _, level in ipairs(LEVELS) do
            local name = Recipes.name(t, level)
            if not t.sphere and inputs[name] ~= inputs[Recipes.name(M.TYPES[1], level)] then same = false end
            local below = M.TYPES[t.index - 1]
            local takes = (inputs[name] or ""):find("[" .. (below and below.empty or "-") .. "]", 1, true) ~= nil
            if t.sphere and takes ~= (t ~= M.FIRST_SPHERE) then chain = false end
            if level > 2 then
                local easier = Recipes.name(t, level - 1)
                if not (time[name] > time[easier] and elec[name] > elec[easier]) then harder = false end
            end
        end
    end
    check(same, "同一個難度，七種膠囊的材料與工具完全相同（款式只差外觀）")
    check(chain, "每個難度的帕魯球都從零件做起，高級以上各用下一級的空帕魯球升級")
    check(harder, "每一種都是簡易 < 標準 < 困難：時間與電工等級逐級提高")

    local saved = SandboxVars
    local function on(t, level) return _G["MinidoracatPackThrow_craft" .. t.id .. Recipes.LEVEL_NAME[level]]() == true end
    -- every hook, Rules.craftOn and the list filter agree; returns the recipes players get, as "<id><Level>,..."
    local function open()
        local list, agree = {}, true
        for _, t in ipairs(M.TYPES) do
            for _, level in ipairs(LEVELS) do
                local yes = on(t, level)
                if yes ~= Rules.craftOn(t, level) or Recipes.hidden(Recipes.name(t, level)) == yes then agree = false end
                if yes then list[#list + 1] = t.id .. Recipes.LEVEL_NAME[level] end
            end
        end
        return agree and table.concat(list, ",") or "DISAGREE"
    end
    local T = M.TYPE_BY_ID
    SandboxVars = nil
    check(open() == "" and not Recipes.anyOpen() and Rules.craftLevel(T.Cartoon) == 1, "沙盒還沒讀到（主選單）：一律不能做")
    SandboxVars = { MinidoracatPackThrow = {} }
    check(open() == "" and not Recipes.anyOpen(), "預設：11 種都不開放，33 條都藏")
    SandboxVars = { MinidoracatPackThrow = { CraftCartoon = 4 } }
    check(open() == "CartoonHard" and Recipes.anyOpen(), "卡通膠囊選困難：只有卡通膠囊（困難）看得到、做得出來")
    SandboxVars = { MinidoracatPackThrow = { CraftReal = 3, CraftSphereGiga = 2 } }
    check(open() == "RealStandard,SphereGigaEasy", "各選各的：寫實膠囊標準、優質帕魯球簡易，其他都不開放")
    SandboxVars = { MinidoracatPackThrow = { CraftSteam = 3, TypeSteam = false } }
    check(open() == "" and not Recipes.anyOpen(), "「種類」停用的蒸汽膠囊，選了標準也一條都不開放")
    SandboxVars = { MinidoracatPackThrow = { CraftCartoon = 7, CraftReal = 0 } }
    check(open() == "", "沙盒值超出 1–4：當作不開放")
    check(not Recipes.hidden("OpenCannedFood") and not Recipes.hidden(nil) and not Recipes.hidden(M.TYPES[1].recipe),
        "清單過濾只藏本 MOD 不開放的配方，其他配方（含沒有難度的舊名）不碰")

    local function list(...)
        local l = ArrayList.new()
        for _, s in ipairs({ ... }) do l:add(s) end
        return l
    end
    local function names(l)
        local out = {}
        for i = 0, l:size() - 1 do out[#out + 1] = l:get(i) end
        return table.concat(out, ",")
    end
    local cats = list("Electrical", CAT, "Tools")
    SandboxVars = { MinidoracatPackThrow = {} }
    local plain = list("Electrical", "Tools")
    check(names(Recipes.categories(cats)) == "Electrical,Tools" and Recipes.categories(plain) == plain,
        "全部不開放：類別清單拿掉「丟出收納」，其他類別照順序留著；清單裡本來就沒有它就原樣回傳")
    SandboxVars = { MinidoracatPackThrow = { CraftSphereBasic = 2 } }
    check(Recipes.categories(cats) == cats, "有一條開放：類別清單原樣回傳")

    local savedG = { nc = NC_FilterBar, panel = ISHandCraftPanel, ncCats = NC_CategoryList_Panel, ui = ISEntityUI }
    local function recipe(name) return { getName = function() return name end } end
    NC_FilterBar = { shouldIncludeRecipe = function(_, r) return r:getName() ~= "OriginalNo" end }
    ISHandCraftPanel = { getCategoryList = function(self) return self.logic:getCategoryList() end }
    NC_CategoryList_Panel = { populateCategoryList = function(self)
        if self.boom then error("boom") end
        self.got = names(self.logic:getCategoryList())
    end }
    local first, again = Recipes.wrapCraftWindows(), Recipes.wrapCraftWindows()
    local logic = { getCategoryList = function() return list("Electrical", CAT) end }
    local van = setmetatable({ logic = logic }, { __index = ISHandCraftPanel })
    local nc = setmetatable({ logic = logic }, { __index = NC_CategoryList_Panel })
    SandboxVars = { MinidoracatPackThrow = {} }
    nc:populateCategoryList()
    local F = NC_FilterBar
    check(first and not again and not F:shouldIncludeRecipe(recipe(Recipes.name(T.Steam, 3)))
        and F:shouldIncludeRecipe(recipe("OpenCannedFood")) and not F:shouldIncludeRecipe(recipe("OriginalNo"))
        and names(van:getCategoryList()) == "Electrical" and nc.got == "Electrical" and nc.logic == logic,
        "包一次就好；全部不開放時 Neat Crafting 不列配方、兩種視窗都沒有「丟出收納」類別，其他照原本；換掉的 logic 會換回來")
    SandboxVars = { MinidoracatPackThrow = { CraftSteam = 3 } }
    nc:populateCategoryList()
    check(F:shouldIncludeRecipe(recipe(Recipes.name(T.Steam, 3))) and not F:shouldIncludeRecipe(recipe(Recipes.name(T.Steam, 4)))
        and names(van:getCategoryList()) == "Electrical," .. CAT and nc.got == "Electrical," .. CAT,
        "蒸汽膠囊選標準：Neat Crafting 只列標準那條，兩種視窗都有「丟出收納」類別")
    SandboxVars = { MinidoracatPackThrow = {} }
    nc.boom = true
    local okBoom = pcall(nc.populateCategoryList, nc)
    check(not okBoom and nc.logic == logic, "Neat Crafting 的類別清單出錯：錯誤照樣丟出，logic 也換回原本的")
    NC_FilterBar, ISHandCraftPanel, NC_CategoryList_Panel = nil, nil, nil
    check(Recipes.wrapCraftWindows() == false, "沒有這些視窗（沒裝 Neat Crafting、伺服器）：什麼都不包")

    local calls = {}
    local function has(s)
        for _, c in ipairs(calls) do if c == s then return true end end
        return false
    end
    local ncCats = { selectedCategory = CAT,
        populateCategoryList = function() calls[#calls + 1] = "ncCats" end,
        onCategoryChanged = function(_, v, skip) calls[#calls + 1] = "ncSelect:" .. v .. ":" .. tostring(skip) end }
    ISEntityUI = { players = { [0] = { windows = {
        nc = { instance = { HandCraftPanel = { categoryPanel = ncCats,
            updateRecipeDisplay = function() calls[#calls + 1] = "ncList" end } } },
        vanilla = { instance = { handCraftPanel = { refreshRecipeList = function(_, force) calls[#calls + 1] = "van:" .. tostring(force) end } } },
        closed = {} } } } }
    local count = Recipes.refreshOpen()
    check(count == 2 and has("ncCats") and has("ncList") and has("van:true") and has("ncSelect::true"),
        "重建開著的視窗：原版強制重抓配方；Neat Crafting 重建類別與清單，選著已消失的「丟出收納」就回到全部（不記進上一頁）")
    calls = {}
    SandboxVars = { MinidoracatPackThrow = { CraftReal = 2 } }
    Recipes.refreshOpen()
    check(has("ncCats") and not has("ncSelect::true"), "還有開放的配方：選著的「丟出收納」類別不動")

    local refreshes, realRefresh = 0, Recipes.refreshOpen
    Recipes.refreshOpen = function() refreshes = refreshes + 1 end
    Recipes.lastKey = nil
    SandboxVars = { MinidoracatPackThrow = {} }
    Recipes.watch()
    Recipes.watch()
    local quiet0 = refreshes
    SandboxVars = { MinidoracatPackThrow = { CraftReal = 2 } }
    Recipes.watch()
    local afterLevel = refreshes
    SandboxVars = { MinidoracatPackThrow = { CraftReal = 2, TypeReal = false } }
    Recipes.watch()
    check(quiet0 == 0 and afterLevel == 1 and refreshes == 2,
        "每分鐘比對：第一次只記下、沒變不重建；改難度或停用款式就重建開著的視窗")
    Recipes.refreshOpen = realRefresh
    NC_FilterBar, ISHandCraftPanel, NC_CategoryList_Panel, ISEntityUI = savedG.nc, savedG.panel, savedG.ncCats, savedG.ui
    SandboxVars = saved

    local sbTxt = io.open(MEDIA .. "/../sandbox-options.txt", "rb")
    local opts = sbTxt:read("*a")
    sbTxt:close()
    local optBad = {}
    for _, t in ipairs(M.TYPES) do
        if not opts:find("option MinidoracatPackThrow%.Craft" .. t.id .. "%s*{type = enum, numValues = 4, default = 1, "
            .. "page = MinidoracatPackThrowCraft, translation = MinidoracatPackThrow_Craft" .. t.id
            .. ", valueTranslation = MinidoracatPackThrow_CraftLevel,}") then optBad[#optBad + 1] = t.id end
    end
    if opts:find("option MinidoracatPackThrow.AllowCraft", 1, true) then optBad[#optBad + 1] = "AllowCraft" end
    check(#optBad == 0, "沙盒每種一個 Craft<id>：四段、預設不開放、在「製作」頁；舊的兩個總開關已拿掉（" .. table.concat(optBad, ",") .. "）")

    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local dir = MEDIA .. "/shared/Translate/" .. lang .. "/"
        local function json(file)
            local h = io.open(dir .. file, "rb")
            if not h then return {} end
            local s = h:read("*a")
            h:close()
            return M.Json.decode(s) or {}
        end
        local recipes, sb, ui, ig = json("Recipes.json"), json("Sandbox.json"), json("UI.json"), json("IG_UI.json")
        for _, t in ipairs(M.TYPES) do
            local seen = {}
            for _, level in ipairs(LEVELS) do
                local s = recipes[Recipes.name(t, level)]
                if not s or s == "" or seen[s] then missing[#missing + 1] = lang .. ":" .. Recipes.name(t, level) end
                if s then seen[s] = true end
            end
            if recipes[t.recipe] then missing[#missing + 1] = lang .. ":old " .. t.recipe end
            for _, s in ipairs({ "", "_tooltip" }) do
                if not sb["Sandbox_MinidoracatPackThrow_Craft" .. t.id .. s] then missing[#missing + 1] = lang .. ":Craft" .. t.id .. s end
            end
        end
        for v = 1, 4 do
            if not sb["Sandbox_MinidoracatPackThrow_CraftLevel_option" .. v] then missing[#missing + 1] = lang .. ":CraftLevel" .. v end
        end
        if not sb.Sandbox_MinidoracatPackThrowCraft then missing[#missing + 1] = lang .. ":page" end
        if sb.Sandbox_MinidoracatPackThrow_AllowCraftCapsules then missing[#missing + 1] = lang .. ":old AllowCraft" end
        if not ig["IGUI_CraftingCategories_" .. CAT] then missing[#missing + 1] = lang .. ":category" end
        for _, k in ipairs({ "TabCraft", "CraftGroupCapsules", "CraftGroupSpheres", "CraftOffLine", "CraftTypeOff", "CraftNoSkill", "CraftNote" }) do
            if not ui["UI_MinidoracatPackThrow_" .. k] then missing[#missing + 1] = lang .. ":" .. k end
        end
    end
    check(#missing == 0, "16 種語言都有 33 條各不相同的配方名、類別名、11 個製作難度選項與四個難度、製作分頁的字（"
        .. table.concat(missing, ",", 1, math.min(#missing, 12)) .. "）")
end)() end

print("Press：地上原件、車框外走位、距離與落地重驗（issue #4）")
do (function()
    local saved = { script = getScriptManager, online = getOnlinePlayers, los = LosUtil, houses = SafeHouse,
        client = isClient, send = sendClientCommand, walk = ISWalkToTimedAction, queue = ISTimedActionQueue,
        action = ISPressCapsuleAction, unpack = M.Unpack.unpack, fx = M.Fx.broadcast, reply = Play.send }
    local scripts = { mil = vehicleScript(1.913 * 1.15, 8.3304 * 1.15), tesla = vehicleScript(1.18 * 1.82, 7.3314 * 1.82),
        car = pickup, narrow = vehicleScript(1.7, 9), long = vehicleScript(2.2, 15) }
    function getScriptManager() return { getVehicle = function(_, name) return scripts[name] end } end
    local p, ground, pos = newPlayer("operator"), sq(15, 19)
    local function move(s)
        if pos then pos.movers = nil end
        pos, s.movers = s, { p }
    end
    function p:getCurrentSquare() return pos end
    function p:getX() return pos.x + 0.5 end
    function p:getY() return pos.y + 0.5 end
    function getOnlinePlayers() return javaList({ p }) end
    local sight, collision, forbidden = "Clear", false
    local ray
    LosUtil = { lineClear = function() return sight end, lineClearCollide = function(x, y, z, gx, gy, gz, doors)
        ray = { x, y, z, gx, gy, gz, doors }
        return collision
    end }
    SafeHouse = { getSafehouseList = function() return javaList(forbidden and { 1 } or {}) end,
        isSafehouseAllowInteract = function(s) return s ~= forbidden end }
    local function judge(name, x, y, z)
        return M.Press.check(p, ground, { script = name }, x, y, z or 0, true)
    end
    move(sq(16, 19))
    local function greens(name, max)
        local n = 0
        for x = 15 - max, 16 + max do
            for y = 19 - max, 20 + max do
                if not judge(name, x, y) then n = n + 1 end
            end
        end
        return n
    end
    check(greens("mil", 7) == 92 and greens("tesla", 8) == 128, "軍用拖車 92/156、Tesla 128/208 個落點有框外操作格")
    check(greens("car", 4) == 20 and greens("narrow", 4) == 12 and judge("car", 18, 22) == "TOO_FAR",
        "4×6 與 4×10 不放寬，原本 32 個落點分別保留 20、12 個")
    check(judge("mil", 22, 22) == nil and judge("mil", 22, 23) == "TOO_FAR"
        and judge("tesla", 23, 22) == nil and judge("long", 23, 23) == "TOO_FAR"
        and judge("mil", 21.5, 19) == "TOO_FAR" and judge("mil", 22, 19, 1) == "TOO_FAR",
        "半框長加 1 格，7／8 格不加半格容差，不收半格座標或別層")
    sight = "Blocked"
    check(judge("mil", 22, 19) == "NO_SIGHT" and judge("car", 18, 19) == nil, "超過 3 格才檢查視線")
    for _, value in ipairs({ "ClearThroughWindow", "ClearThroughClosedDoor" }) do
        sight = value
        check(judge("mil", 22, 19) == "WALL", "新落點不能穿窗或關門：" .. value)
    end
    sight, collision = "Clear", true
    check(judge("mil", 22, 19) == "WALL" and judge("mil", 9, 19) == "WALL", "看得穿但過不去的邊界，正反向都擋")
    check(ray[1] == 9 and ray[2] == 19 and ray[3] == 0 and ray[4] == 15 and ray[5] == 19 and ray[6] == 0
        and ray[7] == false, "碰撞線從落點回查原件格，不能忽略關門")
    collision, forbidden = false, ground
    check(judge("mil", 22, 19) == "CAPSULE_SAFEHOUSE", "車框外的原膠囊也要查安全屋")
    forbidden, pos.movers = nil, { p, {} }
    check(judge("mil", 22, 19) == "PERSON", "移開自己不會略過同格的人")
    pos.movers = { p }
    for y = 18, 20 do sq(14, y).wallE = true end
    check(judge("mil", 21, 19) == "PRESS_STAND", "牆隔開全部框外鄰格時游標不放行")
    for y = 18, 20 do sq(14, y).wallE = false end

    local cap = instanceItem(M.TYPES[1].loaded)
    local world = { getItem = function() return cap end, getSquare = function() return ground end }
    local oldObjects = ground.getWorldObjects
    function ground:getWorldObjects() return javaList({ world }) end
    function cap:getWorldItem() return world end
    for i = 1, 1300 do cap.inv:AddItem(instanceItem("Base.WaterBottle")) end
    assert(Store.write(cap.id, { state = "PACKED", script = "mil", settled = true, packedBy = "operator", history = {} }))
    local result, restored, queue, intent
    Play.send = function(_, _, args) result = args end
    M.Fx.broadcast = function() end
    M.Unpack.unpack = function(_, item) restored = item; return { ok = true } end
    local seq = 0
    local function begin()
        seq = seq + 1
        clientCommand(M.MODULE, "intent", p, { kind = "press", id = cap.id, gx = 15, gy = 19, gz = 0, seq = seq })
    end
    local function press()
        begin()
        return Play.press(p, cap.id, 22, 19, 0, seq)
    end
    quiet = true
    check(not press() and result.why == "PERSON", "伺服器不忽略還在車框裡的本人")
    move(sq(13, 19))
    check(not press() and result.why == "PRESS_STAND", "離原件 2 格不能按")
    move(sq(14, 19))
    local read = Store.read
    Store.read = function() return nil, "CORRUPT" end
    check(not press() and result.why == "CORRUPT", "伺服器讀取失敗要回報紀錄損毀，不能誤報找不到紀錄")
    Store.read = read
    local function replace()
        world = { getItem = world.getItem, getSquare = world.getSquare }
    end
    begin()
    replace()
    check(not Play.press(p, cap.id, 22, 19, 0, seq) and result.why == "NO_CAPSULE", "動作中原地重放也不能按到新物件")
    begin()
    replace()
    begin()
    check(not Play.press(p, cap.id, 22, 19, 0, seq - 1) and Play.press(p, cap.id, 22, 19, 0, seq),
        "取消後撿起再放下：舊動作不能消耗新意圖，重按一次即成功")
    assert(table.remove(M.Throw.pending).world == world)
    local function landAfter(change)
        assert(press())
        change()
        M.Throw.land(table.remove(M.Throw.pending))
        return not restored and (result.reason or result.why)
    end
    local edge = sq(27, 21)
    check(landAfter(function() edge.movers = { {} } end) == "PERSON", "按完才有人進最外格，落地拒絕")
    edge.movers = nil
    check(landAfter(function() forbidden = edge end) == "SAFEHOUSE", "落地前車框角落變別人的安全屋，原件不動")
    forbidden = nil
    check(landAfter(function() forbidden = ground end) == "CAPSULE_SAFEHOUSE" and result.why == "CAPSULE_SAFEHOUSE",
        "只有原件在別人的安全屋時，不能誤報落點")
    forbidden = nil
    check(landAfter(function() move(sq(13, 19)) end) == "PRESS_STAND" and result.why == "PRESS_STAND",
        "動作後走遠，提示站位而非換落點")
    move(sq(14, 19))
    check(landAfter(function() sight = "Blocked" end) == "NO_SIGHT", "落地前視線改變也擋")
    sight = "Clear"
    local original = world
    check(landAfter(function() world = nil; p.inv:AddItem(cap) end) == "NO_CAPSULE" and Store.read(cap.id).state == "PACKED",
        "落地前被撿走，不展開背包裡的物品")
    p.inv:DoRemoveItem(cap)
    world = original
    quiet = false

    local cursor = M.ThrowCursor
    cursor.onInfo({ capsuleId = cap.id, ok = true, script = "mil" })
    isClient = function() return true end
    sendClientCommand = function(_, _, _, args) intent = args end
    ISWalkToTimedAction = { new = function(_, _, s)
        return { location = s, setOnComplete = function(a, fn) a.done = fn end }
    end }
    ISPressCapsuleAction = { new = function(_, _, id, _, _, _, n) return { id = id, seq = n } end }
    ISTimedActionQueue = { add = function(a) queue = a end }
    move(sq(16, 19))
    cursor.queue(p, cap, "press", 21, 19, 0)
    check(queue.location == sq(14, 19) and not intent, "走到對側之前或尋路失敗時沒有按鈕意圖")
    move(queue.location)
    queue.done()
    check(intent and intent.id == cap.id and queue.id == cap.id, "走到車框外才排動作與送意圖")
    isClient = saved.client
    clientCommand(M.MODULE, "intent", p, intent)
    quiet = true
    assert(Play.press(p, cap.id, 21, 19, 0, queue.seq))
    M.Throw.land(table.remove(M.Throw.pending))
    quiet = false
    check(result.ok and restored == cap and cap.inv:getContentsWeight() == 1300,
        "重 1300 的地面原件連同全部貨物交到還車入口，不搬進背包")
    pos.movers, ground.getWorldObjects = nil, oldObjects
    getScriptManager, getOnlinePlayers, LosUtil, SafeHouse = saved.script, saved.online, saved.los, saved.houses
    sendClientCommand, ISWalkToTimedAction, ISTimedActionQueue = saved.send, saved.walk, saved.queue
    ISPressCapsuleAction, M.Unpack.unpack, M.Fx.broadcast, Play.send = saved.action, saved.unpack, saved.fx, saved.reply
end)() end

print("落點算進整個車身：碰撞箱比外框長的拖車、四個方向、可選距離、補回白框、傳送位置、安全屋（issue #12）")
do (function()
    local saved = { script = getScriptManager, online = getOnlinePlayers, los = LosUtil, houses = SafeHouse, cell = getCell,
        core = getCore, queue = ISTimedActionQueue, client = isClient }
    -- 三台真車的數字（格）：M967 油罐拖車的外框只有 2.7 格長，車身往車頭伸到 7.3 格；Tesla 53 呎拖車的重心在前面
    local scripts = {
        m967 = vehicleScript(2.26, 2.7, { shapes = { { size = { 2.01, 1.16, 8.13 }, at = { 0, 1.8, 3.2762 } },
            { size = { 2.22, 0.86, 5.7 }, at = { 0, 0.7867, 1.53 } }, { size = { 1.1, 0.38, 0.3 }, at = { 0, 0.1667, 4.2 } } } }),
        tesla = vehicleScript(2.1476, 13.343148, { com = 2.93748,
            shapes = { { size = { 2.1476, 2.366546, 13.343148 }, at = { 0, 1.389752, 2.93748 } } } }),
        race = vehicleScript(1.3193, 2.8616, { chassis = { 1.375, 4.0136 } }),
        odd = vehicleScript(2.2, 9.6, { com = 0.3 }),
        rear = vehicleScript(2.6, 4, { shapes = { { size = { 2.6, 1, 6 }, at = { 0, 0, -0.5 } } } }),
        wide = vehicleScript(2, 2, { shapes = { { size = { 8, 1, 2 }, at = { 0, 0, 0 } } } }),
        pickup = pickup }
    function getScriptManager() return { getVehicle = function(_, name) return scripts[name] end } end
    local function sizeIs(sc, half, back, front)
        local h, b, f = Footprint.size(sc)
        return math.abs(h - half) < 0.001 and math.abs(b - back) < 0.001 and math.abs(f - front) < 0.001
    end
    check(sizeIs(scripts.m967, 1.13, 1.35, 7.3412) and sizeIs(scripts.tesla, 1.0738, 3.7341, 9.6091)
        and sizeIs(scripts.race, 0.6875, 2.0068, 2.0068), "車身＝外框、碰撞箱、底盤碰撞箱的聯集，前後分開量")
    local function shape(s) return vehicleScript(1, 1, { shapes = { s } }) end
    check(sizeIs(shape({ size = { 1, 6, 1 }, turn = { 90, 0, 0 } }), 0.5, 3, 3)
        and sizeIs(shape({ size = { 1, 1, 6 }, turn = { 0, 90, 0 } }), 3, 0.5, 0.5)
        and sizeIs(shape({ size = { 1, 6, 1 }, turn = { 0, 0, -90 } }), 3, 0.5, 0.5)
        and sizeIs(shape({ size = { 2, 1, 4 }, at = { 0.5, 0, 1 }, turn = { 0, -30, 0 } }), 2.366, 1.2321, 3.2321),
        "轉了角度的碰撞箱（度，三個軸、正負角）用轉完的大小")
    check(sizeIs(shape({ size = { 1, 8, 1 }, turn = { 90, 90, 90 } }), 0.5, 4, 4)
        and sizeIs(shape({ size = { 1, 8, 2 }, turn = { 30, 40, 50 } }), 2.4469, 3.6777, 3.6777),
        "同時轉三個軸：照引擎的順序（先 z、再 x、最後 y）")
    check(sizeIs(shape({ kind = "sphere", r = 0.25, at = { -1, 0, 4 } }), 1.25, 0.5, 4.25)
        and sizeIs(shape({ kind = "mesh", at = { 0, 0, 9 } }), 0.5, 0.5, 0.5), "球用半徑；mesh 讀不到點，不算")

    local X, Y, AHEAD = 15, 20, { N = { 0, -1 }, E = { 1, 0 }, S = { 0, 1 }, W = { -1, 0 } }
    local inside, sides = true, {}
    for dir in pairs(AHEAD) do
        for _, sc in pairs(scripts) do inside = bodyInside(X, Y, dir, Footprint.size(sc)) and inside end
        local b = Footprint.box(X, Y, dir, Footprint.size(scripts.m967))
        sides[dir] = table.concat({ b.x1 - X, b.y1 - Y, b.x2 - X, b.y2 - Y }, ",")
    end
    check(inside, "七種車身朝四個方向各轉 ±0.2 rad，四角都在範圍內")
    check(sides.N == "-3,-8,2,1" and sides.E == "-2,-3,7,2" and sides.S == "-3,-2,2,7" and sides.W == "-8,-3,1,2",
        "M967 朝四個方向都是 6×10 格，長的那一邊在車頭（N " .. sides.N .. "｜E " .. sides.E .. "｜S " .. sides.S .. "｜W " .. sides.W .. "）")

    local function why(name, dir) return (Footprint.clear(scripts[name], X, Y, 0, dir)) end
    -- 車心在 Y／X 那一格的西北角：往東、南的第 n 格是 +n，往西、北是 -(n+1)
    local function ahead(dir, n)
        local d = AHEAD[dir]
        return sq(X + d[1] * n - (d[1] < 0 and 1 or 0), Y + d[2] * n - (d[2] < 0 and 1 or 0))
    end
    local bad = {}
    local function expect(name, dir, n, set, want, label)
        local s = ahead(dir, n)
        set(s, true)
        if why(name, dir) ~= want then bad[#bad + 1] = name .. " " .. dir .. " " .. label .. n .. "=" .. tostring(why(name, dir)) end
        set(s, nil)
    end
    local function tree(s, on) s.tree = on end
    local function parked(s, on) s.vehicle = on and {} or nil end
    local clearNow = {}
    for dir, d in pairs(AHEAD) do
        clearNow[#clearNow + 1] = tostring(why("m967", dir))
        expect("m967", dir, 4, tree, "TREE", "樹")
        expect("m967", dir, 7, tree, "TREE", "樹")
        expect("m967", dir, 5, parked, "VEHICLE", "車")
        expect("m967", dir, 8, tree, nil, "樹")
        expect("pickup", dir, 2, tree, "TREE", "樹")
        expect("pickup", dir, 3, tree, nil, "樹")
        expect("m967", dir, -3, tree, nil, "後方樹")
        -- 一面橫在車頭前面的牆：第 n 格的近邊
        for n, want in pairs({ [4] = "WALL", [7] = "WALL", [8] = false }) do
            local wall = {}
            for i = -4, 3 do
                local s = d[1] ~= 0 and sq(d[1] > 0 and X + n - 1 or X - n - 1, Y + i) or sq(X + i, d[2] > 0 and Y + n - 1 or Y - n - 1)
                wall[#wall + 1] = s
                s[d[1] ~= 0 and "wallE" or "wallS"] = true
            end
            local got = why("m967", dir)
            if got ~= (want or nil) then bad[#bad + 1] = "m967 " .. dir .. " 牆" .. n .. "=" .. tostring(got) end
            for _, s in ipairs(wall) do s.wallE, s.wallS = false, false end
        end
    end
    check(table.concat(clearNow, ",") == "nil,nil,nil,nil", "空地：M967 四個方向都放得下")
    check(#bad == 0, "車頭前方 4、7 格的牆與樹、5 格的車都擋下，8 格與後方 3 格不擋；皮卡照舊（" .. table.concat(bad, "；") .. "）")

    -- 地上展開
    local p = newPlayer("operator")
    local ground, stand = sq(15, 19), sq(16, 19)
    stand.movers = { p }
    function p:getCurrentSquare() return stand end
    function p:getX() return 16.5 end
    function p:getY() return 19.5 end
    function getOnlinePlayers() return javaList({ p }) end
    LosUtil = { lineClear = function() return "Clear" end, lineClearCollide = function() return false end }
    SafeHouse = { getSafehouseList = function() return javaList({}) end }
    local function judge(name, x, y) return M.Press.check(p, ground, { script = name }, x, y, 0, true) end
    -- 距離從膠囊那格的中心 (15.5, 19.5) 量到落點格的西北角
    check(judge("m967", 21, 19) == nil and judge("m967", 10, 19) == nil and judge("m967", 22, 19) == "TOO_FAR"
        and judge("m967", 9, 19) == "TOO_FAR", "M967 的可選距離從 3 格放寬到 6 格（範圍長 10 格的一半＋1）")
    check(judge("odd", 22, 19) == nil and judge("odd", 22, 23) == "TOO_FAR",
        "新範圍少一列的車（11 列＝6.5 格）仍可選到原本的 7 格")
    check(judge("rear", 20, 19) == nil and judge("rear", 20, 22) == "TOO_FAR" and judge("pickup", 18, 19) == nil
        and judge("pickup", 19, 19) == "TOO_FAR", "車尾 4 列、總長 7 列的車放寬到 5 格（車尾＋1）；皮卡維持 3 格")

    -- 管理員補回：白框＝在那裡按下去實際檢查的格子
    getCore = function()
        local col = { getR = function() return 1 end, getG = function() return 1 end, getB = function() return 1 end }
        return { getGoodHighlitedColor = function() return col end, getBadHighlitedColor = function() return col end }
    end
    ISTimedActionQueue = { isPlayerDoingAction = function() return false end }
    local Cursor, drag, wrong = M.ThrowCursor, nil, {}
    local newCursor = Cursor.new
    Cursor.new = function(who, _, mode) return setmetatable({ mode = mode, character = who, player = 0 }, { __index = Cursor }) end
    local cell = saved.cell()
    getCell = function()
        return { getDrag = function() return drag end, setDrag = function(_, c) drag = c end,
            getVehicles = function() return cell:getVehicles() end,
            getGridSquare = function(_, x, y, z) return cell:getGridSquare(x, y, z) end }
    end
    for _, name in ipairs({ "m967", "tesla", "pickup" }) do
        for dir, d in pairs(AHEAD) do
            local admin = { getPlayerNum = function() return 0 end, getX = function() return X - d[1] * 9 end,
                getY = function() return Y - d[2] * 9 end }
            local white = {}
            local c = Cursor.openRestore(admin, { script = name }, { x = X, y = Y, z = 0 })
            c.getFloorCursorSprite = function()
                return { RenderGhostTileColor = function(_, x, y, _, _, _, _, a) if a == 0.3 then white[x .. "," .. y] = true end end }
            end
            c.renderTooltip = function() end
            c:render(X, Y, 0, {})
            local _, box = Footprint.clear(scripts[name], X, Y, 0, dir)
            local n = 0
            for x = box.x1, box.x2 do
                for y = box.y1, box.y2 do
                    n = n + 1
                    if not white[x .. "," .. y] then wrong[#wrong + 1] = name .. dir .. x .. "," .. y end
                end
            end
            for _ in pairs(white) do n = n - 1 end
            if n ~= 0 then wrong[#wrong + 1] = name .. dir .. " " .. n end
        end
    end
    Cursor.new, Cursor.current = newCursor, nil
    check(#wrong == 0, "補回的白框：三款車、站在四個方向，逐格等於按下去檢查的範圍（" .. table.concat(wrong, " ", 1, math.min(#wrong, 6)) .. "）")

    -- 傳送到紀錄位置：人不落在車身裡
    local kit, event = { ok = true, CAPS = {}, UI = {}, FH = 19 }, { Add = function() end }
    local at
    local panel = assert(loadfile(MEDIA .. "/client/MinidoracatPackThrow/AdminPanel.lua", "t", setmetatable({
        MinidoracatPackThrow = { UIKit = kit, Info = M.Info, Footprint = Footprint, log = function() end },
        Events = { OnServerCommand = event, OnFillWorldObjectContextMenu = event }, isClient = function() return false end,
        getSpecificPlayer = function() return { teleportTo = function(_, x, y) at = { x = x, y = y } end } end,
        require = function() end, ISPanel = { derive = function() return {} end }, PZAPI = false }, { __index = _G })))()
    local win
    for i = 1, math.huge do
        local name, value = debug.getupvalue(panel.open, i)
        if not name or name == "Win" then win = value; break end
    end
    local function goTo(d)
        d.x, d.y, d.z = X, Y, 0
        setmetatable({ detail = d, setMsg = function() end }, { __index = win }):goTo()
        return at.x - X
    end
    local spots = { goTo({ script = "m967" }), goTo({ script = "tesla" }), goTo({ script = "pickup" }), goTo({ kind = "animal" }),
        goTo({ script = "wide" }) }
    local out = true
    for i, name in pairs({ "m967", "tesla", "pickup", [5] = "wide" }) do
        for dir in pairs(AHEAD) do
            out = out and spots[i] > Footprint.box(X, Y, dir, Footprint.size(scripts[name])).x2 - X + 1
        end
    end
    check(out and spots[3] == 4 and spots[4] == 2, "傳送點離車身至少空一格，不管車頭朝哪；皮卡仍是東邊 4 格、動物 2 格（"
        .. table.concat(spots, "、") .. "）")

    stand.movers = nil
    getScriptManager, getOnlinePlayers, LosUtil, SafeHouse = saved.script, saved.online, saved.los, saved.houses
    getCell, getCore, ISTimedActionQueue, isClient = saved.cell, saved.core, saved.queue, saved.client
end)() end

print("停好的車也算整個車身、照它實際的角度：放車、收車的安全屋、游標上色（issue #15）")
do (function()
    local saved = { list = SafeHouse, client = isClient, los = LosUtil, squares = loadedSquares, info = M.Info }
    M.Info = { carName = function(name) return name end }
    loadedSquares = {}
    for i = 0, 30 do for k = 0, 40 do fakeSquare(i, k) end end
    LosUtil = { lineClear = function() return "Clear" end, lineClearCollide = function() return false end }
    local m967 = { w = 2.26, l = 2.7, o = { shapes = { { size = { 2.01, 1.16, 8.13 }, at = { 0, 1.8, 3.2762 } },
        { size = { 2.22, 0.86, 5.7 }, at = { 0, 0.7867, 1.53 } }, { size = { 1.1, 0.38, 0.3 }, at = { 0, 0.1667, 4.2 } } } } }
    local tesla = { w = 2.1476, l = 13.343148, o = { com = 2.93748, shapes = { { size = { 2.1476, 2.366546, 13.343148 }, at = { 0, 1.389752, 2.93748 } } } } }
    local round = { w = 1, l = 1, o = { shapes = { { kind = "sphere", r = 1, at = { 0, 0, 4 } } } } }
    local bar = { w = 1, l = 1, o = { shapes = { { size = { 0.1, 0.1, 4 }, at = { 0, 0, 3 }, turn = { 0, 45, 0 } } } } }
    local tall = { w = 2.2, l = 4, o = { h = 3, shapes = { { size = { 1, 1, 6 }, at = { 0, 0, 2 } } } } }
    local low = { w = 2.2, l = 7, o = { h = 3, chassis = { 2, 7 } } } -- 只有底盤箱，比外框矮
    local small = { w = 2.2, l = 5, o = {} }
    for _, k in ipairs({ m967, tesla, round, bar, tall, low, small }) do k.script = vehicleScript(k.w, k.l, k.o) end

    local measured = 0 -- 量了幾次車身
    -- 停在 (x, y) 的車，車頭朝 turn 度（0＝東、順時針），再往側面倒 lean 度。外框與格子照引擎的規則：
    -- 外框四角、只認得車心在格子西北角 4 格內那幾個 chunk 的車
    local function park(kind, x, y, turn, lean)
        local a, b = math.rad(turn), math.rad(lean or 0)
        local c, s, cl, sl = math.cos(a), math.sin(a), math.cos(b), math.sin(b)
        local v = { kind = kind }
        local function world(lx, ly, lz)
            local side = lx * cl - ly * sl
            return x + c * lz - s * side, y + s * lz + c * side
        end
        -- 車身壓到的格子：每 0.05 格取一點；grow＝車身往外多算幾格
        local function tiles(outline, grow)
            local on = {}
            -- 引擎的外框是一片斜面：一側在地上、另一側抬高半個車身（VehiclePoly.java:68-86）；沒有碰撞箱時才另外是實心箱
            local chassis = kind.o.chassis
            local tall = lean and (kind.o.shapes or chassis) and (kind.o.h or 1) / 2
            local list = { { size = { kind.w, tall and 0 or 1, kind.l }, at = { 0, 0, kind.o.com or 0 }, rise = tall } }
            for _, p in ipairs(not outline and (kind.o.shapes or chassis and { { size = { chassis[1], 1, chassis[2] }, at = { 0, 0, 0 } } }) or {}) do
                list[#list + 1] = p
            end
            for _, p in ipairs(list) do
                local size, t = p.size or { 2 * p.r, 2 * p.r, 2 * p.r }, math.rad(p.turn and p.turn[2] or 0)
                local hx, hy, hz = size[1] / 2 + grow, size[2] / 2 + grow, size[3] / 2 + grow
                for i = -hx, hx, 0.05 do
                    for k = -hz, hz, 0.05 do
                        if p.kind ~= "sphere" or i * i + k * k < (p.r + grow) ^ 2 then
                            for h = lean and -hy or 0, lean and hy or 0, 0.2 do
                                local wx, wy = world(p.at[1] + math.cos(t) * i + math.sin(t) * k, p.at[2] + h + (p.rise and p.rise * (0.5 - i / kind.w) or 0), p.at[3] - math.sin(t) * i + math.cos(t) * k)
                                on[math.floor(wx) * 100 + math.floor(wy)] = true
                            end
                        end
                    end
                end
            end
            return on
        end
        local exact, wide, frame = tiles(false, 0), tiles(false, 0.1), tiles(true, 0)
        function v.over(x1, y1, x2, y2, _, grow)
            local on = grow and wide or exact
            for i = x1, x2 - 1 do for k = y1, y2 - 1 do if on[i * 100 + k] then return true end end end
            return false
        end
        function v:getWorldPos(lx, ly, lz, out)
            measured = measured + 1
            out[1], out[2] = world(lx, ly, lz)
            return out
        end
        function v:getCurrentSquare() return not self.fresh and self:getSquare() or nil end
        function v:isIntersectingSquare(sx, sy, z) return not self.fresh and z == math.floor(self:getZ()) and frame[sx * 100 + sy] == true end
        function v:getX() return x end
        function v:getY() return y end
        function v:getZ() return self.z or 0 end
        function v:getScript() return kind.script end
        function v:getMovingSquare() return self.floor and { getZ = function() return self.floor end } end
        function v:getSquare() return sq(math.floor(x), math.floor(y)) end
        function v:getCustomName() return nil end
        function v:getScriptName() return "Base.Trailer" end
        for name, value in pairs({ isRemovedFromWorld = false, getMaxPassengers = 0, isEngineRunning = false, getPartCount = 0,
            isKeysInIgnition = true, getId = 77, getKeyId = 7, getSqlId = 77 }) do
            v[name] = function() return value end
        end
        for _, name in ipairs({ "getVehicleTowing", "getVehicleTowedBy", "getAnimals", "getCurrentKey" }) do v[name] = function() return nil end end
        loadedCars = { v }
        local function near(p, at) return math.floor(p / 8) >= math.floor((at - 4) / 8) and math.floor(p / 8) < math.ceil((at + 4) / 8) end
        for i = 0, 30 do
            for k = 0, 40 do
                sq(i, k).vehicle = near(x, i) and near(y, k) and v:isIntersectingSquare(i, k, math.floor(v:getZ())) and v or nil
            end
        end
        return v
    end
    local function clear(x, y, dir) return (Footprint.clear(small.script, x, y, 0, dir)) end
    -- 每一個放車點、兩個車頭：擋不擋要和取樣的車身一樣（0.1 格以內的邊界不比）
    local function sweep(v)
        local wrong, hits = {}, 0
        for x = 4, 26 do
            for y = 10, 30 do
                for _, dir in ipairs({ "E", "N" }) do
                    local b = Footprint.box(x, y, dir, Footprint.size(small.script))
                    local got = clear(x, y, dir)
                    if got == "VEHICLE" then hits = hits + 1 end
                    if got ~= "VEHICLE" and v.over(b.x1, b.y1, b.x2 + 1, b.y2 + 1)
                        or got == "VEHICLE" and not v.over(b.x1, b.y1, b.x2 + 1, b.y2 + 1, false, 0.1) then
                        wrong[#wrong + 1] = x .. "," .. y .. dir
                    end
                end
            end
        end
        return #wrong == 0 and hits > 0, table.concat(wrong, " ", 1, math.min(#wrong, 6))
    end

    park(m967, 20, 20, 180)
    check(clear(14, 20, "E") == "VEHICLE" and clear(10, 20, "E") == "VEHICLE" and clear(9, 20, "E") == nil,
        "停好的 M967，車頭底下（離車心 6 格、10 格）放不下皮卡，11 格放得下")
    park(tesla, 20.25, 20, 180)
    check(sq(12, 20).vehicle == nil and clear(10, 20, "E") == "VEHICLE" and clear(7, 20, "E") == nil,
        "停好的 53 呎拖車：車頭那幾格引擎說沒有車（車心在兩個 chunk 外），照樣擋下；再遠就放得下")
    local ok, where = true, {}
    for _, c in ipairs({ { m967, 25 }, { m967, 217 }, { tesla, 140 }, { round, 0 }, { round, 20 }, { round, 70 }, { bar, 0 }, { m967, 90, 90 }, { m967, 90, 30 }, { tall, 0, 90 }, { tall, 0, -30 }, { low, 0, 30 }, { low, 0, 0 } }) do
        local one, bad = sweep(park(c[1], 16.3, 20.6, c[2], c[3]))
        ok = ok and one
        if not one then where[#where + 1] = c[2] .. "度：" .. bad end
    end
    check(ok, "斜停、球形、斜的細桿、側躺：每一個放車點都和取樣的車身一致（" .. table.concat(where, "；") .. "）")
    local plain, same = park(small, 15, 20, 30), true
    measured = 0
    for x = 4, 26 do
        for y = 10, 30 do
            local box = Footprint.box(x, y, "E", Footprint.size(small.script))
            same = same and clear(x, y, "E") == Footprint.blocked(function(i, k) return sq(i, k) end, box, 0)
        end
    end
    check(same and measured == 0 and #Footprint.under(plain, 0) > 0, "車身沒有伸出外框的車：每一個放車點都和以前一樣，只看引擎的外框、不量車身")
    -- 原版皮卡（格）：保險桿比外框伸出去一點，車尾到 2.020018、外框到 1.989988。車頭朝東，車尾對著放車點
    local bumper = { shapes = { { size = { 1.500044, 0.72, 4.020016 }, at = { 0, 0.327782, -0.01001 } } } }
    local truck = { w = 1.579942, l = 3.979976, o = bumper, script = vehicleScript(1.579942, 3.979976, bumper) }
    local function tail(at) return park(truck, at + 2.020018, 20.5, 0) end -- 車尾的邊停在 x = at
    local gaps = {}
    for _, at in ipairs({ 15, 14.999, 14.98 }) do
        tail(at)
        gaps[#gaps + 1] = tostring(clear(12, 20, "E")) -- 放車範圍的東邊是 x=15
    end
    check(table.concat(gaps, " ") == "nil nil VEHICLE", "原版皮卡的保險桿：剛好貼齊、差一個浮點數（0.001 格）都放得下，壓進 0.02 格就擋（" .. table.concat(gaps, " ") .. "）")
    tail(26)
    measured = 0
    check(clear(12, 20, "E") == nil and measured == 0, "碰不到的皮卡只比距離，不量車身")
    -- 伺服器上停在樓上的車，z 還是公尺（2.6）的那一瞬間，引擎在格子上查不到它：外框照樣算
    local thin = { shapes = { { size = { 1, 1, 6 }, at = { 0, 0, 0 } } } }
    local lifted = park({ w = 2.2, l = 4, o = thin, script = vehicleScript(2.2, 4, thin) }, 15, 20, 0)
    lifted.z, lifted.floor = 2.6, 1
    for i = 0, 30 do for k = 0, 40 do sq(i, k).vehicle = nil end end
    check(Footprint.clear(small.script, 15, 23, 1, "E") == "VEHICLE" and Footprint.clear(small.script, 15, 24, 1, "E") == nil,
        "樓上的車，引擎一時查不到：只碰到外框也擋")
    -- 碰撞箱只比外框寬 0.0015 格，但整台超過 3 格：照樣算長車，同一瞬間查不到也擋
    local edge = { shapes = { { size = { 1.681, 1, 5.76 }, at = { 0, 0, 0 } } } }
    lifted = park({ w = 1.678, l = 5.76, o = edge, script = vehicleScript(1.678, 5.76, edge) }, 15, 20, 0)
    lifted.z, lifted.floor = 2.6, 1
    for i = 0, 30 do for k = 0, 40 do sq(i, k).vehicle = nil end end
    check(Footprint.clear(small.script, 15, 20, 1, "E") == "VEHICLE", "樓上的車，碰撞箱剛過 3 格、幾乎沒有伸出外框：引擎一時查不到也擋")
    -- 高 3 格的車側傾 30 度：外框抬高的那一側伸過 3 格，落在引擎不查的 chunk，碰撞箱伸不到
    local slab = { h = 3, shapes = { { size = { 0.5, 0.5, 6 }, at = { 0, 0, 2 } } } }
    local wide = { w = 5.6, l = 2, o = slab, script = vehicleScript(5.6, 2, slab) }
    local leant = park(wide, 20, 16, 0, 30)
    local seen, reached = false, false
    for x = 15, 24 do
        reached = reached or leant:isIntersectingSquare(x, 12, 0)
        seen = seen or sq(x, 12).vehicle ~= nil
    end
    check(reached and not seen and clear(20, 11, "E") == "VEHICLE", "側傾的高車：外框伸到引擎不查的 chunk，照樣擋")
    park(m967, 20, 20, 180).floor = 1
    check(clear(14, 20, "E") == nil, "樓上的拖車不擋樓下")
    park(small, 15, 20, 30).fresh = true
    for i = 0, 30 do for k = 0, 40 do sq(i, k).vehicle = nil end end
    check(clear(15, 20, "E") == "VEHICLE" and clear(23, 20, "E") == nil, "剛生出來、引擎在格子上還查不到的一般車：照樣擋")
    -- 外框寬 2.2、碰撞箱只有 1：(15,23) 的車只碰到外框
    local core = { shapes = { { size = { 1, 1, 4 }, at = { 0, 0, 0 } } } }
    local slim = park({ w = 2.2, l = 4, o = core, script = vehicleScript(2.2, 4, core) }, 15, 20, 0)
    local settled = clear(15, 23, "E")
    slim.fresh = true
    for i = 0, 30 do for k = 0, 40 do sq(i, k).vehicle = nil end end
    check(settled == "VEHICLE" and clear(15, 23, "E") == "VEHICLE" and clear(15, 24, "E") == nil, "剛生出來的車，外框比碰撞箱寬：只碰到外框也擋，和停穩之後一樣")

    -- 收車：zone＝安全屋佔 x < zone
    local zone, member = 0, false
    SafeHouse = { getSafehouseList = function() return javaList({ 1 }) end,
        isSafehouseAllowInteract = function(s) return member or s:getX() >= zone end }
    local p = newPlayer("hauler")
    function p:getX() return 20.5 end
    function p:getY() return 21.5 end
    local function rules(v, z)
        zone = z
        local cur = setmetatable({ character = p, item = { getFullType = function() return M.TYPES[1].empty end } }, { __index = M.ThrowCursor })
        local find = Footprint.target
        Footprint.target = function() return v, false end
        local why = cur:judgeCapture(sq(19, 20))
        Footprint.target = find
        local inside, same = false, true
        for _, s in ipairs(cur.cells) do
            inside = inside or s:getX() < z
            same = same and v.over(s:getX(), s:getY(), s:getX() + 1, s:getY() + 1, false, 0.1)
        end
        local t = M.TYPES[1]
        local all = { tostring(M.Rules.vehicleWhyNot(p, v)), tostring(M.Rules.captureWhyNot(p, v, false, t)), tostring(why), tostring(inside), tostring(same) }
        return table.concat(all, " ")
    end
    local NO, YES = "SAFEHOUSE SAFEHOUSE SAFEHOUSE true true", "nil nil nil false true"
    local nose = park(m967, 20, 20, 180) -- 車頭到 x=12.66
    local inHouse, beside = rules(nose, 13), rules(nose, 12)
    member, zone = true, 13
    local mine = M.Rules.vehicleWhyNot(p, nose)
    member = false
    check(inHouse == NO and beside == YES and mine == nil,
        "只有車頭壓進別人的安全屋：選單、伺服器、游標與上色格都說壓到；停在旁邊、屋主自己的都收得走（" .. inHouse .. "｜" .. beside .. "）")
    local cell, ground = getCell, {}
    getCell = function() return { getGridSquare = function(_, x, y, z)
        ground[z] = true
        return (z == 0 or x >= 16) and sq(x, y) or nil
    end } end
    nose.floor, nose.z = 1, 1
    zone = 13
    local roof = 0
    for _, s in ipairs(Footprint.under(nose, 1)) do if s:getX() < zone then roof = roof + 1 end end
    getCell = cell
    local drawn, savedCore = {}, getCore
    local red = { getR = function() return 1 end, getG = function() return 0 end, getB = function() return 0 end }
    getCore = function() return { getBadHighlitedColor = function() return red end } end
    local cur = { mode = "capture", why = "SAFEHOUSE", cells = { sq(12, 20) }, player = 0, face = function() end, renderTooltip = function() end,
        getFloorCursorSprite = function() return { RenderGhostTileColor = function(_, _, _, h) drawn[#drawn + 1] = h end } end }
    getCell = function() return { getDrag = function() return cur end } end
    M.ThrowCursor.render(cur, 14, 20, 1)
    getCell, getCore = cell, savedCore
    check(#drawn == 2 and drawn[1] == 1, "抓取游標把這種車頭的格子畫在車身那一層，不畫到地面")
    check(roof > 0 and ground[1], "停在樓上、車頭伸出屋頂邊（那一層沒有格子）：用同一處的地面格問安全屋")
    local flush = { w = 2, l = 2, o = { shapes = { { size = { 2, 1, 6 }, at = { 0, 0, 4 } } } } }
    flush.script = vehicleScript(2, 2, flush.o)
    check(rules(park(flush, 20, 20, 180), 13) == YES, "車頭剛好貼在界線上（x=13）：不算壓到")
    local pressed, level = rules(tail(14.98), 15), rules(tail(15), 15)
    check(pressed == NO and level == YES, "原版皮卡的保險桿壓到別人的安全屋 0.02 格：不能收；剛好貼齊收得走（" .. pressed .. "｜" .. level .. "）")
    -- 斜著伸進去 0.0035 格的尖角剛好落在格線上（y=23）：兩格都要認得，不能從中間漏掉
    local tip = rules(park(bar, 18.9965 + 2.05 / math.sqrt(2), 20 - 1.95 / math.sqrt(2), 90), 19)
    local both = 0
    for _, s in ipairs(Footprint.under(loadedCars[1], 0)) do
        if s:getX() == 18 and (s:getY() == 22 or s:getY() == 23) then both = both + 1 end
    end
    check(string.match(tip, "^SAFEHOUSE SAFEHOUSE SAFEHOUSE true") and both == 2, "尖角落在兩格中間的格線上：照樣算壓到，兩格都認得（" .. tip .. "）")
    local corner = rules(park(bar, 20, 20, 90), 19) -- 細桿從 (20,23) 斜伸，西端在 x=18.55
    check(corner == NO and rules(loadedCars[1], 18) == YES, "斜的細桿：碰到的那一格才算（" .. corner .. "）")
    local seek, tried = park(m967, 20.3, 20.4, 180), 0
    local real = seek.isIntersectingSquare
    function seek:isIntersectingSquare(...) tried = tried + 1; return real(self, ...) end
    local body = #Footprint.under(seek, 0)
    check(body > 0 and tried <= 80, "收車每一幀都會問：只找車身伸得到的範圍，不翻整圈（車身 " .. body .. " 格、問引擎 " .. tried .. " 次）")
    -- 側傾的長拖車：外框看引擎那片斜面，不當成實心箱
    local tilted, extra, high = true, 0, { h = 2, shapes = m967.o.shapes }
    local heeled = { w = 2.26, l = 2.7, o = high, script = vehicleScript(2.26, 2.7, high) }
    for turn = 0, 90, 15 do
        local v = park(heeled, 15.5, 20.5, turn, 30)
        local on = {}
        for _, s in ipairs(Footprint.under(v, 0)) do
            on[s:getX() * 100 + s:getY()] = true
            if not (v.over(s:getX(), s:getY(), s:getX() + 1, s:getY() + 1, 0, true)) and not v:isIntersectingSquare(s:getX(), s:getY(), 0) then
                extra = extra + 1
            end
        end
        for x = 5, 26 do for y = 10, 31 do
            if (v:isIntersectingSquare(x, y, 0) or v.over(x, y, x + 1, y + 1)) and not on[x * 100 + y] then tilted = false end
        end end
    end
    check(tilted and extra == 0, "側傾 30 度的長拖車：壓到的格子一格不漏，也不把斜著的外框當成實心箱（多算 " .. extra .. " 格）")
    local up = park(small, 20, 20, 0)
    up.z, up.floor = 2.6, 1
    check(#Footprint.under(up, 1) > 0, "伺服器上停在樓上的車，z 還是公尺（2.6）的那一瞬間照樣找得到車身壓到的格子")
    -- 引擎的外框還停在 y=21.217（伸到 23.007），車已微移到 21.208：車身只伸到 22.998，要多找一格才看得到 y=23
    local late = park({ script = vehicleScript(1.47996, 3.58002, { h = 0.96003 }), w = 1.47996, l = 3.58002, o = {} }, 20.5, 21.208, 90)
    function late:isIntersectingSquare(x, y) return x == 20 and y >= 19 and y <= 23 end
    local last = 0
    for _, s in ipairs(Footprint.under(late, 0)) do last = math.max(last, s:getY()) end
    check(last == 23, "外框比車慢 0.01 格以內：多找一格")
    -- 重心高的車往前傾 60 度：引擎的外框從車輪高度算起（VehiclePoly.java:65-86），比繞著重心的箱子遠兩列（y=18 對 y=20）
    local script = vehicleScript(2, 8, { h = 1 })
    script.getCenterOfMassOffset = function() return { x = function() return 0 end, y = function() return 2 end, z = function() return 0 end } end
    local pitched = { getScript = function() return script end, getX = function() return 20.5 end, getY = function() return 20.85 end, getZ = function() return 0 end }
    function pitched:getWorldPos(lx, ly, lz, out) out[1], out[2] = 20.5 + lx, 20.85 + 0.866 * ly + 0.5 * lz; return out end
    function pitched:isIntersectingSquare(x, y) return x >= 19 and x <= 21 and y >= 18 and y <= 23 end
    -- 引擎的外框 y=18～23，車身的箱子 y=20～25，寬都是 3 格
    check(#Footprint.under(pitched, 0) == 24, "重心高又斜得厲害的車：外框那頭多出來的兩列也找得到（" .. #Footprint.under(pitched, 0) .. " 格）")
    -- 提示：車說「先把車移開」，動物和落點用各自的句子；選單那一列也是車的句子
    local savedText, savedOrNull, core, toast, said = getText, getTextOrNull, getCore, M.Notify.toast, {}
    local real = { SAFEHOUSE = true, SAFEHOUSE_VEHICLE = true, SAFEHOUSE_RELEASE = true }
    getText = function(key, a) return a and key .. "(" .. a .. ")" or key end
    getTextOrNull = function(key) return real[key:match("_Why_(.+)$")] and key or nil end
    getCore = function() return { getGoodHighlitedColor = function() return red end, getBadHighlitedColor = function() return red end } end
    M.Notify.toast = function(title, body) said[#said + 1] = tostring(title) .. " " .. tostring(body) end
    zone = 13
    local _, text = M.Menu.packTooltip(p, park(m967, 20, 20, 180), nil, true)
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "SAFEHOUSE", kind = "vehicle" })
    M.onServerCommand("landed", { ok = false, mode = "capture", why = "SAFEHOUSE", kind = "animal" })
    local spot = M.Notify.reason("SAFEHOUSE", true)
    getText, getTextOrNull, getCore, M.Notify.toast = savedText, savedOrNull, core, toast
    check(text:find("Why_SAFEHOUSE_VEHICLE", 1, true) and #said == 2 and said[1]:find("Why_SAFEHOUSE_VEHICLE", 1, true)
        and said[2]:find("Why_SAFEHOUSE%f[^%w_]") and spot:find("SAFEHOUSE_RELEASE$"),
        "壓到別人的安全屋：選單和丟出抓取說的是車（先把車移開），動物、落點各有自己的句子")

    loadedCars, loadedSquares = {}, saved.squares

    -- 剛生出來的車下一 tick 才查得到：同時到期的兩顆分兩個 tick 落地
    local tick, landed = nil, {}
    local throw = assert(loadfile(MEDIA .. "/server/MinidoracatPackThrow/Throw.lua", "t", setmetatable({
        MinidoracatPackThrow = setmetatable({}, { __index = M }), isClient = function() return false end, require = function() end,
        getTimestampMs = function() return 100 end,
        Events = { OnTick = { Add = function(fn) tick = fn end } } }, { __index = _G })))()
    throw.land = function(job) landed[#landed + 1] = job.n end
    throw.schedule({ n = "early" }, 200)
    throw.schedule({ n = 1 }, 90)
    throw.schedule({ n = 2 }, 100)
    throw.schedule({ n = 3 }, 95)
    tick()
    local first = table.concat(landed, ",")
    tick()
    tick()
    tick()
    check(first == "1" and table.concat(landed, ",") == "1,2,3" and #throw.pending == 1, "同時到期的三顆膠囊：一個 tick 落地一顆，照順序，沒到期的不動")
    M.Info = saved.info
    SafeHouse, isClient, LosUtil = saved.list, saved.client, saved.los
end)() end

do (function()
    -- Exercise the panel's actual confirmation callbacks without constructing the other four tabs.
    local kit = { ok = true, CAPS = {}, UI = {}, FH = 19 }
    local event = { Add = function() end }
    local env = setmetatable({
        MinidoracatPackThrow = { UIKit = kit, Info = { thingName = function() return "Pickup" end }, log = function() end },
        Events = { OnServerCommand = event, OnFillWorldObjectContextMenu = event },
        require = function() end, ISPanel = { derive = function() return {} end }, PZAPI = false,
    }, { __index = _G })
    local panel = assert(loadfile(MEDIA .. "/client/MinidoracatPackThrow/AdminPanel.lua", "t", env))()
    local win
    for i = 1, math.huge do
        local name, value = debug.getupvalue(panel.open, i)
        if not name then break end
        if name == "Win" then win = value; break end
    end
    local args, sent, callback, msg = { id = 81, x = 12, y = 10, z = 0 }, 0
    local w = setmetatable({ pickedId = 81, detail = { id = 81, ok = true },
        setMsg = function(_, text) msg = text end,
        act = function(_, cmd, target)
            assert(cmd == "adminRestore" and target == args)
            sent = sent + 1
        end }, assert(win))
    w:confirmRestore(args)
    check(sent == 0 and msg == panel.U("RestoreNoDialog"), "沒有確認框：車輛不補回，顯示原因")
    w.detail.kind = "animal"
    w:confirmRestore(args)
    check(sent == 1, "動物沒有確認框時保留原本的補回方式")
    w.detail.kind, sent, kit.CAPS.dialog = nil, 0, true
    for _, show in ipairs({ function() error("dialog failure") end, function() return nil end }) do
        msg, kit.UI.Dialog = nil, { show = show }
        w:confirmRestore(args)
        check(sent == 0 and msg == panel.U("RestoreNoDialog"), "開框失敗不會直接補空車")
    end
    kit.UI.Dialog.show = function(opts) callback = opts.onResult; return {} end
    w:confirmRestore(args)
    callback(false)
    w:confirmRestore(args)
    w.detail.id = 82
    callback(true)
    check(sent == 0 and msg == panel.U("RestoreStale"), "取消或切換紀錄後確認不會補車")
    w.detail.id = 81
    w:confirmRestore(args)
    w.busy = true
    callback(true)
    w.busy = false
    w:confirmRestore(args)
    local stale = callback
    w:confirmRestore(args)
    stale(true)
    check(sent == 0, "忙碌或被取代的確認框不能送出補回")
    callback(true)
    callback(true)
    check(sent == 1, "本人確認當前紀錄後只補一次")

    -- 段落裡的斷行寫成 <LINE>（原版說明框認得）；面板自己畫第 1 段，要換成真的換行，三顆 chip 的說明不能錯位
    local function widget(o) return setmetatable(o or {}, { __index = function() return function() end end }) end
    local control = { new = function(o) o.width = 40; return widget(o) end }
    kit.UI.Checkbox, kit.UI.Slider, kit.UI.Button = control, control, control
    kit.measure, kit.flow = function() return 40 end, function() return 1 end
    kit.wrap, kit.fit = function(s) return { s } end, function(s) return s end
    local text = { PackPermission_tooltip = "一。<LINE>二。<LINE>三。\n甲說明\n乙說明\n丙說明" }
    env.getText = function(k) return text[k:gsub("^Sandbox_MinidoracatPackThrow_", "")] or k end
    local panel2 = assert(loadfile(MEDIA .. "/client/MinidoracatPackThrow/AdminPanel.lua", "t", env))()
    local function upvalue(fn, name, value)
        for i = 1, math.huge do
            local n, v = debug.getupvalue(fn, i)
            if n == nil then error("no upvalue " .. name) end
            if n == name then
                if value then debug.setupvalue(fn, i, value) end
                return v
            end
        end
    end
    local build = upvalue(panel2.open, "Win").buildSettings
    upvalue(build, "newConfig", function() return { scroll = widget(), body = widget(), w = 600 } end)
    local built = {}
    build(built, widget())
    local row
    for _, r in ipairs(built.cfgRows) do if r.field.key == "PackPermission" then row = r end end
    check(table.concat(row.desc, "|") == "一。|二。|三。" and row.chips[1].tooltip == "甲說明" and row.chips[2].tooltip == "乙說明"
        and row.chips[3].tooltip == "丙說明",
        "「誰能收車」第 1 段裡的 <LINE> 在管理面板換成真的換行，三顆 chip 的說明各就各位（" .. table.concat(row.desc, "|") .. "）")
end)() end

print("Join：帶 63 顆裝車膠囊（53 桶、每桶 19 筆）的玩家，開服後第一次連入不能卡住一個 tick")
function joinCases() -- 全域函式：主程式的 local 已到 200 個上限
    local saved = { files = files, online = getOnlinePlayers, reader = getFileReader, writer = getFileWriter,
        decode = Json.decode, sandbox = SandboxVars, send = sendServerCommand, cargoItems = M.cargoItems,
        findRecorded = Store.findRecorded }
    SandboxVars = nil
    -- 假成本（ms）：讓舊寫法的總量落在正式服那次連入的量級（2.4–2.85 秒），只用來比單一 tick
    local READ, DECODE, WRITE = 2, 1.5, 10
    getFileReader = function(...) nowMs = nowMs + READ; return saved.reader(...) end
    getFileWriter = function(...) nowMs = nowMs + WRITE; return saved.writer(...) end
    Json.decode = function(s) nowMs = nowMs + DECODE; return saved.decode(s) end
    local online, old = {}, nowMs - 40 * 86400000
    getOnlinePlayers = function() return javaList(online) end

    local function idOf(b, k) return (3000000 + k) * 256 + b end
    local function rec(state, extra)
        local r = { state = state, settled = true, script = "Base.PickUpTruck",
            history = { { t = nowMs, ev = "PACKED", by = "joiner", car = 1 } } }
        for k, v in pairs(extra or {}) do r[k] = v end
        return r
    end
    local function capsuleOf(p, id)
        local cap = instanceItem(M.TYPES[1].loaded)
        cap.id = id
        p.inv:AddItem(cap)
        return cap
    end
    -- 直接寫成桶檔文字；rows = { { id, 紀錄或 JSON 文字 }, ... }
    local function put(b, rows)
        local lines = { "MVC1 1" }
        for _, r in ipairs(rows) do lines[#lines + 1] = r[1] .. " " .. (type(r[2]) == "string" and r[2] or Json.encode(r[2])) end
        lines[#lines + 1] = "END 1 " .. #rows
        files[Store.path(b, "a")] = table.concat(lines, "\n")
    end
    local function forget() Store._resetForTests(); Index._resetForTests() end
    -- 上一次開服留下的 index.json：沒有它，開服重建索引時就會先把桶都讀過
    local function restart()
        forget()
        Index.page({}, 1)
        for i = 1, 10 do Index.flush(nowMs + i * Index.FLUSH_MS) end
        forget()
        Index.load()
    end
    -- 53 桶各 19 筆，每位玩家在每桶一顆、前 10 桶各兩顆；seen：剛被 joiner1 看過，沒有「最後看到」要寫
    local function world(count, seen)
        files = {}
        forget()
        local ps = {}
        for j = 1, count do ps[j] = { p = newPlayer("joiner" .. j, false), ids = {} } end
        for b = 0, 52 do
            local rows = {}
            for k = 1, 19 do
                local j = (k - 1) % count + 1
                local mine = k <= count or (k <= 2 * count and b < 10)
                rows[k] = { idOf(b, k), rec(mine and "PACKED" or "UNPACKED",
                    seen and { seen = { t = nowMs, where = "player", by = "joiner1", x = 1, y = 1, z = 0 } }) }
                if mine then
                    capsuleOf(ps[j].p, idOf(b, k))
                    ps[j].ids[#ps[j].ids + 1] = idOf(b, k)
                end
            end
            put(b, rows)
        end
        return ps
    end
    -- 伺服器一秒 10 個 tick，先處理網路指令（commands）；回傳最長的一個 tick（假 ms）
    local function run(ticks, commands)
        local longest = 0
        for _ = 1, ticks do
            local start = nowMs
            if commands then commands() end
            Guard.tick()
            longest = math.max(longest, nowMs - start)
            nowMs = math.max(nowMs, start + 100)
        end
        return longest
    end
    local function noted(w)
        local n = 0
        for _, id in ipairs(w.ids) do
            local s = Store.read(id)
            if s and s.seen and s.seen.by == w.p:getUsername() then n = n + 1 end
        end
        return n
    end

    quiet = true
    local one = world(1)[1]
    restart()
    run(20) -- 開服、還沒有人
    online[1] = one.p
    local longest = run(300)
    local seen1 = noted(one)
    quiet = false
    check(#one.ids == 63 and longest <= 100, "最長的一個 tick " .. longest .. " ms（假成本，門檻 100）")
    check(seen1 == 63, "30 秒內 63 顆的「最後看到」都寫進紀錄（" .. seen1 .. "）")

    -- 三位玩家同時連入，各自照客戶端的節奏（250 ms 一批 20 個）問還沒回的
    quiet = true
    local three, answered = world(3), {}
    restart()
    run(20)
    for j, w in ipairs(three) do
        online[j] = w.p
        w.left, w.t0 = #w.ids, nowMs
        answered[w.p] = {}
    end
    sendServerCommand = function(to, _, _, args)
        local got = answered[to]
        for _, r in ipairs(got and args.items or {}) do got[r.id] = (got[r.id] or 0) + (r.ok and 1 or 100) end
    end
    local lastAsk = 0
    longest = run(100, function()
        if nowMs - lastAsk < 250 then return end
        lastAsk = nowMs
        for _, w in ipairs(three) do
            local ids = {}
            for _, id in ipairs(w.ids) do
                if #ids < 20 and not answered[w.p][id] then ids[#ids + 1] = id end
            end
            if #ids > 0 then Query.ask(w.p, ids); Query.drain() end
        end
        for _, w in ipairs(three) do
            local n = 0
            for _ in pairs(answered[w.p]) do n = n + 1 end
            if n == #w.ids and not w.done then w.done = nowMs - w.t0 end
        end
    end)
    local once, dones = true, {}
    for j, w in ipairs(three) do
        dones[j] = tostring(w.done)
        for _, id in ipairs(w.ids) do once = once and answered[w.p][id] == 1 end
    end
    quiet = false
    check(longest <= 100 and three[1].done and three[2].done and three[3].done
        and math.max(three[1].done, three[2].done, three[3].done) <= 8000, "三人同時連入：最長的一個 tick " .. longest
        .. " ms；各自 63 顆全部收到回覆用了 " .. table.concat(dones, "、") .. " ms（門檻 8000）")
    check(once, "每顆只回一次、都查得到")
    quiet = true
    -- 每個 tick 都有滿載的查詢：「最後看到」仍然每秒至少推進一步，過期副本也照樣清掉；排在前面、每次都寫不進去的一筆
    -- 與沒事可做的交易副本不佔住順位
    local stuck = idOf(98, 1)
    put(98, { { stuck, rec("PACKED", { escrow = { active = true, last = {} } }) } })
    put(99, { { idOf(99, 1), rec("PACKED", { escrow = { vm = true, last = { to = "somebody", n = "s" } } }) } })
    for j = 1, 3 do
        local list = three[j].p.inv.list
        capsuleOf(three[j].p, j == 1 and stuck or idOf(99, 1))
        table.insert(list, 1, table.remove(list))
    end
    local writer = getFileWriter
    getFileWriter = function(path, ...)
        if string.find(path, "b098", 1, true) then return nil end
        return writer(path, ...)
    end
    local before = noted(three[1]) + noted(three[2]) + noted(three[3])
    local copies = {}
    for i = 1, 5 do
        put(90 + i, { { idOf(90 + i, 1), rec("UNPACKED") } })
        Store.mark(idOf(90 + i, 1))
        copies[i] = capsuleOf(three[i % 3 + 1].p, idOf(90 + i, 1))
    end
    local flood = 0
    longest = run(100, function()
        for j, w in ipairs(three) do
            local ids = {}
            for i = 1, 20 do ids[i] = w.ids[(flood * 20 + i) % #w.ids + 1] end
            Query.ask(w.p, ids)
        end
        flood = flood + 1
        Query.drain()
    end)
    local after = noted(three[1]) + noted(three[2]) + noted(three[3])
    quiet = false
    local cleared = 0
    for _, c in ipairs(copies) do if c.container == nil then cleared = cleared + 1 end end
    check(longest <= 100 and after - before >= 4 and cleared == 5, "查詢一直滿載 10 秒：最長 " .. longest
        .. " ms，「最後看到」照樣寫了 " .. (after - before) .. " 筆，過期副本清掉 " .. cleared .. "/5 顆")
    getFileWriter = writer
    -- 查詢一直滿載時，保留天數清理也照樣推進（同時有一桶寫不進「最後看到」、壞桶裡兩顆都還沒看過）
    quiet = true
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    local ended = { history = { { t = old, ev = "UNPACKED", by = "joiner", car = 999 } } }
    for b = 100, 102 do Store.write(idOf(b, 1), rec("UNPACKED", ended)) end
    local list = three[1].p.inv.list
    for i = #list, 1, -1 do if list[i].id == stuck then table.remove(list, i) end end
    put(103, { { idOf(103, 1), rec("PACKED") } })
    capsuleOf(three[1].p, idOf(103, 1))
    put(104, { { idOf(104, 1), rec("PACKED") }, { idOf(104, 2), rec("PACKED") }, { idOf(104, 3), "{broken" } })
    capsuleOf(three[1].p, idOf(104, 1))
    capsuleOf(three[1].p, idOf(104, 2))
    getFileWriter = function(path, ...)
        if string.find(path, "b103", 1, true) then return nil end
        return writer(path, ...)
    end
    Store.read(idOf(104, 1)) -- 發現桶壞了：另一顆從來沒讀過
    run(100, function() Store.spend(nowMs - 2 * Store.BUDGET_MS) end)
    getFileWriter = writer
    local pruned = 0
    for b = 100, 102 do if Store.peek(idOf(b, 1)) == nil then pruned = pruned + 1 end end
    quiet = false
    check(pruned == 3, "伺服器一直忙 10 秒：過了保留天數的紀錄照樣清掉 " .. pruned .. "/3 筆")
    for _ = 1, 100 do Store.tickDone(); Query.drain() end -- 還排著的查詢不帶進下一個案例
    sendServerCommand = saved.send

    -- 排在 63 顆後面的過期副本與被拿出來的貨物；保留天數清理剛好到期，不能搶在檢查之前把過期紀錄刪掉
    quiet = true
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    local w = world(1, true)[1]
    put(60, { { idOf(60, 1), rec("UNPACKED", ended) } }) -- 世界回溯：沒有展開標記、車也不在，貨物可能是唯一一份
    put(63, { { idOf(63, 1), rec("UNPACKED", ended) } }) -- 同上，但輪到之前就被放進箱子
    put(61, { { idOf(61, 1), rec("UNPACKED", ended) } }) -- 有標記：確定是第二份
    local pencil = instanceItem("Base.Pencil")
    put(62, { { idOf(62, 1), rec("PACKED", { sealed = { pencil.id } }) } })
    for i = 1, 12 do -- 各少一件找不到的貨物：每顆都要在紀錄補一筆，也得分開做
        put(110 + i, { { idOf(110 + i, 1), rec("PACKED", { sealed = { 900000 + i } }) } })
        capsuleOf(w.p, idOf(110 + i, 1))
    end
    restart()
    Store.mark(idOf(61, 1))
    local rolled, copy, box = capsuleOf(w.p, idOf(60, 1)), capsuleOf(w.p, idOf(61, 1)), capsuleOf(w.p, idOf(62, 1))
    local boxed = capsuleOf(w.p, idOf(63, 1))
    w.p.inv:AddItem(pencil)
    online = { w.p }
    local walks = 0
    M.cargoItems = function(c) walks = walks + 1; return saved.cargoItems(c) end
    longest = run(1)
    local waiting = copy.container == w.p.inv and pencil.container == w.p.inv
    w.p.inv:Remove(boxed)
    longest = math.max(longest, run(100))
    M.cargoItems = saved.cargoItems
    local missing = 0
    for i = 1, 12 do
        local h = Store.read(idOf(110 + i, 1)).history
        if #h == 2 and h[2].ev == "CARGO_LOCK" and h[2].why == "missing" then missing = missing + 1 end
    end
    local boxedRec = Store.read(boxed.id)
    local rolledRec, copyRec = Store.read(rolled.id), Store.read(copy.id)
    quiet = false
    check(waiting and longest <= 100 and copy.container == nil and copyRec and copyRec.history[2].ev == "CLEARED"
        and w.p.inv:getFirstTypeRecurse(M.TYPES[1].empty) ~= nil, "第一個 tick 還沒輪到的過期副本，之後照樣換成空膠囊（CLEARED）")
    check(rolled.container == w.p.inv and rolledRec and rolledRec.settled ~= true and rolledRec.history[2].ev == "SUSPECT",
        "世界回溯的那顆沒有被保留天數清理先刪掉：記 SUSPECT，留給管理員")
    check(pencil.container == box.inv, "拿出來的貨物之後照樣放回膠囊")
    check(boxedRec and boxedRec.settled ~= true and boxedRec.history[2].ev == "SUSPECT",
        "看到之後、輪到之前就放進箱子的那顆，一樣記 SUSPECT，沒有被保留天數清理刪掉")
    check(missing == 12 and longest <= 100, "12 顆各少一件貨物：紀錄各補一筆，最長的一個 tick " .. longest .. " ms")
    check(walks <= 15, "還沒輪到的膠囊不會每個 tick 重點一次貨物：13 顆有貨物的膠囊一共走訪 " .. walks .. " 次（門檻 15）")

    -- 判定一顆過期紀錄要讀完整桶再改寫：一個 tick 只能碰上一顆（每桶 19 筆、都還沒讀過）
    quiet = true
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    w = world(1, true)[1]
    w.p.inv.list = {}
    for b = 120, 127 do
        local rows = {}
        for k = 1, 19 do rows[k] = { idOf(b, k), rec(b == 120 and "PACKED" or "UNPACKED") } end
        put(b, rows)
        capsuleOf(w.p, idOf(b, 1))
    end
    restart()
    online = { w.p }
    longest = run(100)
    local judged = 0
    for b = 121, 127 do if Store.read(idOf(b, 1)).history[2].ev == "SUSPECT" then judged = judged + 1 end end
    quiet = false
    check(judged == 7 and longest <= 100, "世界回溯留下 7 顆：每顆都記 SUSPECT，最長的一個 tick " .. longest .. " ms")

    -- 盤點還沒輪到就離線：不再動他身上的東西（存檔已經寫好了）。有人的背包搜尋出錯的那次盤點不清紀錄
    quiet = true
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    w = world(1, true)[1]
    local loose = instanceItem("Base.Pencil")
    put(60, { { idOf(60, 1), rec("PACKED", { sealed = { loose.id } }) } })
    put(61, { { idOf(61, 1), rec("UNPACKED", ended) } })
    restart()
    capsuleOf(w.p, idOf(60, 1))
    w.p.inv:AddItem(loose)
    online = { newPlayer("odd", false), w.p }
    local oddInv = online[1].inv
    online[1].inv = nil
    run(3)
    local unswept = Store.peek(idOf(61, 1)) ~= nil
    online = {}
    run(30)
    local untouchedLeaver = loose.container == w.p.inv
    online = { w.p }
    w.p.inv:Remove(loose)
    w.p.inv:AddItem(loose)
    run(30)
    quiet = false
    check(oddInv and unswept and Store.peek(idOf(61, 1)) == nil, "有人的背包搜尋出錯時先不清紀錄，下一次完整盤點才清")
    check(untouchedLeaver and loose.container ~= w.p.inv, "排著檢查就離線：不替離線的人搬貨物；回來之後照樣放回膠囊")

    -- 唯一一份紀錄判定到一半失敗（寫不進去，或引擎那邊拋錯），膠囊接著被放進箱子：之後照樣補判，清理不能先刪掉它
    for _, how in ipairs({ "寫不進去", "拋錯" }) do
        quiet = true
        files = {}
        forget()
        nowMs = nowMs + 2 * Guard.PRUNE_MS
        local unlucky, tries = newPlayer("unlucky", false), 0
        put(20, { { idOf(20, 1), rec("UNPACKED", ended) } })
        put(21, { { idOf(21, 1), rec("UNPACKED", ended) } }) -- 跟誰都無關的過期紀錄：照樣要清掉
        restart()
        local only, w20 = capsuleOf(unlucky, idOf(20, 1)), getFileWriter
        online = { unlucky }
        local broken = true
        if how == "拋錯" then
            Store.findRecorded = function(...)
                if broken then tries = tries + 1; error("engine") end
                return saved.findRecorded(...)
            end
        else
            getFileWriter = function(path, ...)
                if broken and string.find(path, "b020", 1, true) then tries = tries + 1; return nil end
                return w20(path, ...)
            end
        end
        run(2)
        unlucky.inv:Remove(only)
        local first = tries
        run(50) -- 5 秒
        local retried = tries - first
        broken = false
        local other = Store.peek(idOf(21, 1)) == nil
        nowMs = nowMs + 2 * Guard.PRUNE_MS
        run(30)
        Store.findRecorded, getFileWriter = saved.findRecorded, w20
        local r = Store.read(only.id)
        quiet = false
        check(first >= 1 and retried >= 3 and retried <= 10 and other and r and r.settled ~= true and r.history[2].ev == "SUSPECT",
            "判定時" .. how .. "、膠囊又被放進箱子：每次盤點才重試（5 秒 " .. retried .. " 次），別桶照樣清，恢復後記 SUSPECT")
    end

    -- 五個人圍著一顆交易收不了尾的膠囊（那桶寫不進去），另一顆在其中一人身上：一個 tick 只試一次，清理照樣進行
    quiet = true
    files = {}
    forget()
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    for b = 30, 31 do
        put(b, { { idOf(b, 1), rec("PACKED", { escrow = { active = true, last = {} } }) } })
    end
    put(32, { { idOf(32, 1), rec("UNPACKED", ended) } })
    restart()
    online = {}
    for i = 1, 5 do online[i] = newPlayer("near" .. i, false) end
    capsuleOf(online[1], idOf(31, 1))
    local lying, okWriter, attempts, most = instanceItem(M.TYPES[1].loaded), getFileWriter, 0, 0
    lying.id = idOf(30, 1)
    local under = { getX = function() return 100 end, getY = function() return 200 end, getZ = function() return 0 end }
    local onFloor = { getItem = function() return lying end, getSquare = function() return under end,
        getWorldObjectIndex = function() return 0 end }
    function under:getWorldObjects() return javaList({ onFloor }) end
    function lying:getWorldItem() return onFloor end
    local square = loadedSquares["100,200"]
    loadedSquares["100,200"] = under
    getFileWriter = function(path, ...)
        if string.find(path, "b03[01]") then attempts, nowMs = attempts + 1, nowMs + WRITE; return nil end
        return okWriter(path, ...)
    end
    longest = 0
    for _ = 1, 60 do
        local before = attempts
        longest = math.max(longest, run(1))
        most = math.max(most, attempts - before)
    end
    getFileWriter, loadedSquares["100,200"] = okWriter, square
    quiet = false
    check(attempts >= 10 and attempts <= 26 and most <= 2 and longest <= 100 and Store.peek(idOf(32, 1)) == nil,
        "收不了尾的交易旁站五個人：6 秒兩筆一共試 " .. attempts .. " 次（每次盤點各試一次收尾、一次位置，不隨人數增加），一個 tick 最多 "
        .. most .. " 次，最長 " .. longest .. " ms，別桶的過期紀錄照樣清掉")

    -- 清理一桶一桶進行時有人連入：他身上的唯一一份不能在下一次盤點之前被清掉
    quiet = true
    files = {}
    forget()
    online = {}
    nowMs = nowMs + 2 * Guard.PRUNE_MS
    for b = 0, 59 do put(b, { { idOf(b, 1), rec("UNPACKED", ended) } }) end
    restart()
    run(35)
    local late, kept, lost = newPlayer("late", false), {}, 0
    for b = 0, 59 do
        if not files[Store.path(b, "b")] then -- 還沒清到
            kept[#kept + 1] = capsuleOf(late, idOf(b, 1))
        end
    end
    online[1] = late
    run(200)
    for _, c in ipairs(kept) do
        local s = Store.read(c.id)
        if not (s and s.history[2] and s.history[2].ev == "SUSPECT") then lost = lost + 1 end
    end
    quiet = false
    check(#kept > 0 and #kept < 60 and lost == 0, "清理到一半（已清 " .. (60 - #kept) .. " 桶）有人帶著 " .. #kept
        .. " 顆連入：被清掉或沒記 SUSPECT 的 " .. lost .. " 筆")

    do -- 上一份清單還沒做完時有人連入、問到膠囊的內容，下一次盤點之前就把它收起來離線：清理要等判定過
        quiet = true
        nowMs = nowMs + 2 * Guard.PRUNE_MS
        w = world(1)[1]
        for b = 200, 203 do put(b, { { idOf(b, 1), rec("UNPACKED", ended) } }) end
        restart()
        online = { w.p }
        run(3) -- 列好清單、清掉第一桶
        local visitor, told, mine = newPlayer("visitor", false), nil, nil
        for b = 200, 203 do mine = Store.peek(idOf(b, 1)) and idOf(b, 1) or mine end
        local only = capsuleOf(visitor, mine)
        online = { w.p, visitor }
        sendServerCommand = function(to, _, _, args) if to == visitor then told = args.items[1] end end
        Query.ask(visitor, { only.id })
        Query.drain()
        sendServerCommand = saved.send
        visitor.inv:Remove(only)
        online = { w.p }
        run(400)
        local r, others = Store.read(only.id), 0
        for b = 200, 203 do if b ~= mine % 256 and Store.peek(idOf(b, 1)) then others = others + 1 end end
        quiet = false
        check(told and told.ok and r and r.settled ~= true and r.history[2].ev == "SUSPECT" and others == 0,
            "兩次盤點之間連入、問完就收起來離線：唯一一份沒被清掉、補記 SUSPECT，別桶的過期紀錄照樣清掉")
    end

    do -- 地上的膠囊排著隊時從地圖上消失（被刪掉，或那塊地圖卸載）：物品上的舊連結還在，不能搬貨物、換空膠囊、記位置
        quiet = true
        files = {}
        forget()
        local scout, mine, index = newPlayer("scout", false), instanceItem("Base.Pencil"), 0
        scout.inv:AddItem(mine)
        local lost, spot, at = instanceItem(M.TYPES[1].loaded), nil, loadedSquares["100,200"]
        spot = { getX = function() return 100 end, getY = function() return 200 end, getZ = function() return 0 end }
        local wo = { getItem = function() return lost end, getSquare = function() return spot end,
            getWorldObjectIndex = function() return index end }
        local made = 0
        function spot:getWorldObjects() return javaList({ wo }) end
        function spot:transmitRemoveItemFromSquare() end
        function spot:AddWorldInventoryItem() made = made + 1 end
        function lost:getWorldItem() return wo end
        function lost:setWorldItem() end
        local held = true
        for i, state in ipairs({ "PACKED", "UNPACKED" }) do
            for k, gone in ipairs({ "刪掉", "卸載" }) do
                lost.id = idOf(39 + i, k)
                Store.write(lost.id, rec(state, { sealed = { mine.id } }))
                index, loadedSquares["100,200"] = 0, spot
                local job = Guard.jobs(scout, {})[1]
                if gone == "刪掉" then index = -1 else loadedSquares["100,200"] = nil end
                Guard.run(job, true)
                local s = Store.read(lost.id)
                held = held and job.id == lost.id and mine.container == scout.inv and made == 0 and not Store.writeSighting()
                    and (state == "PACKED" and #s.history == 1 or state == "UNPACKED" and s.history[2].ev == "SUSPECT")
            end
        end
        lost.id = idOf(45, 1)
        Store.write(lost.id, rec("PACKED", { sealed = { mine.id } }))
        index, loadedSquares["100,200"] = 0, spot
        Guard.run(Guard.jobs(scout, {})[1], true)
        loadedSquares["100,200"] = at
        quiet = false
        check(held and mine.container == lost.inv and Store.writeSighting(),
            "排著隊時地上的膠囊被刪掉、地圖卸載：不搬貨物、不生空膠囊、不記位置，過期紀錄照樣判定；還在地上的照常放回貨物")
        files = {}
        forget()
    end

    do -- 每個 tick 都滿載、身上 12 顆的交易一直寫不進去：別顆的「最後看到」照樣輪得到
        quiet = true
        local busy, okWriter = newPlayer("busy", false), getFileWriter
        for b = 150, 161 do
            put(b, { { idOf(b, 1), rec("PACKED", { escrow = { active = true, last = {} } }) } })
            capsuleOf(busy, idOf(b, 1))
        end
        put(170, { { idOf(170, 1), rec("PACKED") } })
        capsuleOf(busy, idOf(170, 1))
        restart()
        online = { busy }
        local tries = 0
        getFileWriter = function(path, ...)
            if string.find(path, "b1[56]%d") then tries, nowMs = tries + 1, nowMs + WRITE; return nil end
            return okWriter(path, ...)
        end
        longest = run(300, function() Store.spend(nowMs - Store.BUDGET_MS) end)
        getFileWriter = okWriter
        local at = Store.read(idOf(170, 1)).seen
        quiet = false
        check(tries >= 12 and at and at.by == "busy" and longest <= 100,
            "30 秒一直滿載、12 筆交易寫不進去（試了 " .. tries .. " 次）：別顆的「最後看到」照樣寫了，最長 " .. longest .. " ms")
    end

    do -- 六顆同時到期確認，又輪到一顆世界回溯的冷桶：不能都疊在同一個 tick
        quiet = true
        files = {}
        forget()
        local crowd = newPlayer("crowd", false)
        for b = 130, 136 do
            local rows = {}
            for k = 1, 19 do rows[k] = { idOf(b, k), rec(b == 130 and "UNPACKED" or "PACKED") } end
            if b > 130 then rows[1][2].settled = nil end
            put(b, rows)
        end
        restart()
        online = {}
        run(20)
        for b = 131, 136 do Store.read(idOf(b, 1)); Store.schedule(idOf(b, 1)) end
        Store.tickDone() -- 準備資料的時間不算進第一個 tick
        capsuleOf(crowd, idOf(130, 1))
        nowMs = nowMs + Store.SETTLE_MS
        online = { crowd }
        longest = run(10)
        local settled = 0
        for b = 131, 136 do if Store.read(idOf(b, 1)).settled then settled = settled + 1 end end
        local judged = Store.read(idOf(130, 1)).history[2]
        quiet = false
        check(settled == 6 and judged and judged.ev == "SUSPECT" and longest <= 100,
            "六顆同時到期確認、又輪到一顆要判定的冷桶：1 秒內都做完，最長的一個 tick " .. longest .. " ms")
    end

    do -- 有人連著 8 個 tick 都在重寫冷桶（例如上架），這時又有到期確認和一顆要判定的冷桶：指令之外只多做一件
        quiet = true
        files = {}
        forget()
        local buyer = newPlayer("buyer", false)
        for b = 150, 160 do
            local rows = {}
            for k = 1, 19 do rows[k] = { idOf(b, k), rec(b == 150 and "UNPACKED" or "PACKED") } end
            if b == 151 or b == 152 then rows[1][2].settled = false end
            put(b, rows)
        end
        restart()
        online = {}
        run(20)
        for b = 151, 152 do Store.read(idOf(b, 1)); Store.schedule(idOf(b, 1)) end
        Store.tickDone()
        capsuleOf(buyer, idOf(150, 1))
        nowMs = nowMs + Store.SETTLE_MS
        online = { buyer }
        local nextCold = 153
        longest = run(8, function()
            Store.event(idOf(nextCold, 1), Store.read(idOf(nextCold, 1)), "CARGO_TAKEN", buyer)
            nextCold = nextCold + 1
        end)
        local settled = 0
        for b = 151, 152 do if Store.read(idOf(b, 1)).settled then settled = settled + 1 end end
        local judged = Store.read(idOf(150, 1)).history[2]
        quiet = false
        check(settled == 2 and judged and judged.ev == "SUSPECT" and longest <= 100,
            "連著 8 個 tick 都有人重寫一個冷桶：兩筆到期確認與一顆要判定的膠囊照樣做完，最長的一個 tick " .. longest .. " ms")
    end

    do -- 1.5 秒一個 tick、指令每次都用完額度，又有一長串過期資料待清：清理不能讓到期的確認一直等
        quiet = true
        files = {}
        forget()
        for b = 1, 40 do
            put(b, { { idOf(b, 1), rec("UNPACKED", { t = old, history = { { ev = "PACKED", t = old }, { ev = "UNPACKED", t = old } } }) } })
        end
        for b = 170, 171 do put(b, { { idOf(b, 1), rec("PACKED", { settled = false }) } }) end
        restart()
        online = {}
        nowMs = nowMs + Guard.PRUNE_MS -- 輪到下一次清理
        for b = 170, 171 do Store.read(idOf(b, 1)); Store.schedule(idOf(b, 1)) end
        nowMs = nowMs + Store.SETTLE_MS
        for _ = 1, 8 do
            nowMs = nowMs + 1500
            Store.spend(nowMs - Store.BUDGET_MS)
            Guard.tick()
        end
        local settled, left = 0, 0
        for b = 170, 171 do if Store.read(idOf(b, 1)).settled then settled = settled + 1 end end
        for b = 1, 40 do if Store.read(idOf(b, 1)) then left = left + 1 end end
        quiet = false
        check(settled == 2 and left > 0 and left < 40,
            "慢到 1.5 秒一個 tick、指令一直用完額度、40 桶過期資料待清：8 個 tick 內確認了 " .. settled .. "/2 筆，還剩 " .. left .. " 桶沒清")
    end

    do -- 伺服器慢到 1.5 秒才一個 tick，每個 tick 又都有位置要寫（寫不進去、一直重排）：盤點照樣輪得到
        quiet = true
        files = {}
        forget()
        local slow, okWriter = newPlayer("slow", false), getFileWriter
        put(140, { { idOf(140, 1), rec("UNPACKED") } })
        put(141, { { idOf(141, 1), rec("PACKED") } })
        restart()
        online = {}
        run(20)
        capsuleOf(slow, idOf(140, 1))
        online = { slow }
        getFileWriter = function(path, ...)
            if string.find(path, "b141", 1, true) then return nil end
            return okWriter(path, ...)
        end
        for i = 1, 10 do
            nowMs = nowMs + 1500
            Store.seen(idOf(141, 1), { where = "ground", x = i, y = 1, z = 0 })
            Guard.tick()
        end
        getFileWriter = okWriter
        local h = Store.read(idOf(140, 1)).history
        quiet = false
        check(h[2] and h[2].ev == "SUSPECT", "慢到 1.5 秒一個 tick、每次都有位置要寫：盤點照樣輪得到")
    end

    do -- 狀態都已經知道的膠囊（剛被查過），第一次清點貨物也要分開做：清點不讀檔，但貨物多時一樣花時間
        quiet = true
        files = {}
        forget()
        local hauler = newPlayer("hauler", false)
        for b = 1, 40 do
            local cap = capsuleOf(hauler, idOf(b, 1))
            local thing = instanceItem("Base.Pencil")
            cap.inv:AddItem(thing)
            put(b, { { cap.id, rec("PACKED", { sealed = { thing.id }, seen = { t = nowMs, where = "player", by = "hauler", x = 1, y = 1, z = 0 } }) } })
        end
        restart()
        put(41, { { idOf(41, 1), rec("PACKED") } })
        for b = 1, 41 do Store.status(idOf(b, 1)) end
        Store.tickDone()
        Store.seen(idOf(41, 1), { where = "ground", x = 1, y = 1, z = 0 }) -- 清點用掉的 tick 不能再加寫這一筆
        online = {}
        nowMs = nowMs + Guard.PASS_MS
        online = { hauler }
        local walked = 0
        M.cargoItems = function(c) walked, nowMs = walked + 1, nowMs + 8; return saved.cargoItems(c) end
        longest = run(100)
        M.cargoItems = saved.cargoItems
        quiet = false
        check(walked >= 40 and Store.read(idOf(41, 1)).seen and longest <= 30, "40 顆都查過狀態、每顆清點要 8 ms，還有一筆位置要寫：清了 "
            .. walked .. " 次，最長的一個 tick " .. longest .. " ms")
    end
    online = { w.p }

    -- 同桶別人的紀錄壞掉（檔頭與筆數都完整，索引看不出來）：自己那筆還看得到，但不能憑它搬、刪、改寫任何東西
    files = {}
    forget()
    local owner, item = newPlayer("owner", false), instanceItem("Base.Pencil")
    local id, good, bad = idOf(70, 1), nil, nil
    local function damaged(mine, neighbour)
        put(70, { { id, mine }, { idOf(70, 2), rec("PACKED") } })
        good = files[Store.path(70, "a")]
        restart()
        put(70, { { id, mine }, neighbour or { idOf(70, 2), '{"state":"PACKED",broken' } })
        bad = files[Store.path(70, "a")]
        owner.inv.list = {}
        owner.inv:AddItem(item)
        return capsuleOf(owner, id)
    end
    local function untouched() return files[Store.path(70, "a")] == bad and files[Store.path(70, "b")] == nil end
    quiet = true
    local cap = damaged(rec("PACKED", { sealed = { item.id } }))
    local shown = Query.query(owner, { id }).items[1]
    local rowBefore = Index.page({ q = tostring(id) }, 1).total
    Guard.check(owner, cap, false)
    local lockOk = item.container == owner.inv and untouched() and Store.status(id) == false
    local rowAfter = Index.page({ q = tostring(id) }, 1).total
    cap = damaged(rec("PACKED"))
    local claimed, claimWhy = Store.claim(id, owner)
    local claimOk = Store.peek(id) == nil and not claimed and claimWhy == "CORRUPT" and untouched()
    cap = damaged(rec("UNPACKED"))
    Store.mark(id)
    Guard.check(owner, cap, false)
    local staleOk = cap.container == owner.inv and untouched()
    Store.unmark(id)
    cap = damaged(rec("PACKED"))
    Store.seen(id, { where = "player", by = "owner", x = 1, y = 1, z = 0 })
    local steps = 0
    while Store.writeSighting() and steps < 9 do steps = steps + 1 end
    local seenOk = steps <= 2 and untouched()
    -- Economy：清單用快讀，照樣列得出來；真的上架時才發現桶壞了，拒收，貨物、槍上的瞄具與檔案都不動。修好之後照常上架
    local savedEco, detached = MinidoracatEconomy, 0
    MinidoracatEconomy = { v1 = { snapshotItem = function(it) return { type = it.type } end,
        detachParts = function(g) detached, g.parts = detached + 1, {}; return 1, 0 end } }
    cap = damaged(rec("PACKED"))
    local cargo = instanceItem("Base.HuntingRifle")
    cargo.parts = { instanceItem("Base.x2Scope") }
    function cargo:getAllWeaponParts() return javaList(self.parts) end
    cap.inv:AddItem(cargo)
    function cap:getScriptItem() return { getActualWeight = function() return 0.5 end } end
    function cap:getContentsWeight() return 1 end
    local listed = M.Trade.check(cap, owner)
    local ext, refusal = M.Trade.escrow(cap, owner, "market", "L-1")
    local escrowOk = listed == true and ext == nil and refusal and refusal.code == "NO_RECORD" and detached == 0
        and #cargo.parts == 1 and cargo.container == cap.inv and untouched()
    -- 還排著舊位置、時鐘又往回跳：上架之後紀錄寫的是「市場保管中」
    files[Store.path(70, "a")] = good
    forget()
    Store.seen(id, { where = "container", x = 5, y = 6, z = 0 })
    nowMs = nowMs - 3600000
    local ext2 = M.Trade.escrow(cap, owner, "market", "L-1")
    nowMs = nowMs + 3600000
    local kept2 = Store.read(id)
    local relistOk = ext2 ~= nil and detached == 1 and kept2.escrow.active and kept2.seen.where == "economy"
        and not Store.writeSighting()
    files[Store.path(70, "b")] = nil
    -- 上架時剛好寫不進去、賣家接著離線：之後補寫的位置不能是「市場保管中」
    local function forSale(mine)
        local c = damaged(mine)
        function c:getScriptItem() return { getActualWeight = function() return 0.5 end } end
        function c:getContentsWeight() return 1 end
        files[Store.path(70, "a")] = good
        forget()
        return c
    end
    local failing = getFileWriter
    cap = forSale(rec("PACKED"))
    getFileWriter = function() return nil end
    local ext3 = M.Trade.escrow(cap, owner, "market", "L-2")
    getFileWriter = failing
    while Store.writeSighting() do end
    local stayed = Store.read(id)
    local unsoldOk = ext3 == nil and stayed.seen and stayed.seen.where == "player" and stayed.seen.by == "owner"
    files[Store.path(70, "b")] = nil
    -- 拿走貨物之後、下一次盤點之前就上架：買家看到的件數是膠囊裡真正有的
    SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
    cap = forSale(rec("PACKED", { sealed = { item.id }, manifest = { ["Base.Pencil"] = 1 } }))
    local told = {}
    sendServerCommand = function(_, cmd, args) if cmd == "queryChanged" then told[#told + 1] = args.open end end
    local ext4 = M.Trade.escrow(cap, owner, "market", "L-3")
    local countOk = ext4 ~= nil and ext4.view.cargo == 0 and Store.read(id).history[2].ev == "CARGO_TAKEN"
        and item.container == owner.inv
    Store.setState(id, Store.read(id), "RESTORED", owner)
    sendServerCommand = saved.send
    SandboxVars = nil
    local openOk = told[1] == true and told[#told] == false
    files[Store.path(70, "b")] = nil
    -- 補記剛好寫不進去：先不讓上架，不能讓買家看到舊的件數；下一次就成
    SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
    cap = forSale(rec("PACKED", { sealed = { item.id }, manifest = { ["Base.Pencil"] = 1 } }))
    local opens = 0
    getFileWriter = function(...) opens = opens + 1; if opens > 1 then return failing(...) end end
    local ext5, why5 = M.Trade.escrow(cap, owner, "market", "L-4")
    getFileWriter = failing
    local ext6 = M.Trade.escrow(cap, owner, "market", "L-4")
    local retryOk = ext5 == nil and why5.code == "OTHER" and ext6 ~= nil and ext6.view.cargo == 0
    -- 盤點時補記寫不進去：下一次盤點就再試，不用等 30 秒
    files[Store.path(70, "b")] = nil
    cap = forSale(rec("PACKED", { sealed = { item.id }, manifest = { ["Base.Pencil"] = 1 } }))
    getFileWriter = function() return nil end
    guardPass(owner)
    getFileWriter = failing
    guardPass(owner)
    local again1 = #Store.read(id).sealed == 0
    -- 不能拿貨的伺服器：上架不會順手把賣家身上的東西搬進待售的膠囊（放回去是盤點的事，放回之後才重新驗貨）
    SandboxVars = nil
    files[Store.path(70, "b")] = nil
    cap = forSale(rec("PACKED", { sealed = { item.id }, manifest = { ["Base.Pencil"] = 1 } }))
    local ext7 = M.Trade.escrow(cap, owner, "market", "L-5")
    local stillOk = ext7 ~= nil and item.container == owner.inv and #cap.inv.list == 0
    files[Store.path(70, "b")] = nil
    MinidoracatEconomy = savedEco
    local twice = {}
    for i, pair in ipairs({ { "PACKED", "VOID" }, { "VOID", "PACKED" } }) do
        damaged(rec(pair[1]), { id, rec(pair[2]) })
        twice[i] = Query.query(owner, { id }).items[1].why
    end
    -- 沙盒讓貨物可以拿出來：拿走的記不進壞桶，檔案修好之後補記，紀錄與膠囊對得起來
    SandboxVars = { MinidoracatPackThrow = { AllowCargoTakeOut = true } }
    cap = damaged(rec("PACKED", { sealed = { item.id } }))
    Guard.check(owner, cap, false)
    local takenOk = untouched() and item.container == owner.inv
    files[Store.path(70, "a")] = good
    forget()
    Guard.check(owner, cap, false)
    local fixed = Store.read(id)
    SandboxVars = nil
    quiet = false
    check(shown.ok == true and shown.script == "Base.PickUpTruck" and rowBefore == 1, "同桶另一筆壞掉：自己那顆的名稱與內容照樣看得到")
    check(lockOk and rowAfter == 0, "壞桶：不把物品搬回膠囊、檔案不動；發現之後狀態作廢、面板拿掉那桶的列")
    check(claimOk and staleOk and seenOk, "壞桶：不能展開、過期副本不換成空膠囊、「最後看到」不寫")
    check(escrowOk, "壞桶：市場清單列得出來，上架被拒（NO_RECORD），不拆配件、貨物與檔案不動")
    check(relistOk, "修好之後照常上架：配件拆一次；排著的舊位置與往回跳的時鐘都蓋不掉「市場保管中」")
    check(unsoldOk, "上架時寫不進去：補寫的位置是賣家身上，不是「市場保管中」")
    check(countOk, "拿走貨物後立刻上架：先補記 CARGO_TAKEN，買家看到 0 件貨物")
    check(retryOk and again1, "拿走貨物的補記寫不進去：先拒絕上架，下一次就成；盤點也是下一次就補記")
    check(stillOk, "不能拿貨的伺服器：上架不會把賣家身上的東西搬進待售的膠囊")
    check(openOk, "紀錄改寫時告訴客戶端還能不能拿貨：拿走一件之後照樣可以，管理員補回之後不行")

    -- 排隊中的「最後看到」跟著先發生的寫入一起記
    quiet = true
    files = {}
    forget()
    Store.write(idOf(81, 1), rec("PACKED", { settled = false }))
    Store.seen(idOf(81, 1), { where = "container", x = 5, y = 6, z = 0 })
    nowMs = nowMs + 10
    Store.settle(idOf(81, 1))
    local more = Store.writeSighting()
    local settledAt = Store.read(idOf(81, 1)).seen or {}
    quiet = false
    check(settledAt.where == "container" and not more, "放進箱子後剛好結算：位置跟著那次寫入記下，不必再寫一次")
    check(twice[1] == "CORRUPT" and twice[2] == "CORRUPT", "同一個編號兩筆（PACKED／VOID 兩種順序）：查詢就回 CORRUPT，不挑一筆用")
    check(takenOk and fixed and #fixed.sealed == 0 and fixed.history[2].ev == "CARGO_TAKEN",
        "壞桶期間拿走的貨物，修好之後補記 CARGO_TAKEN")

    -- 補送的查詢：同一顆不重複排，回答時才看膠囊在哪
    files = {}
    forget()
    quiet = true
    local me, out, mine = newPlayer("me", false), {}, {}
    online = { me }
    for k = 1, 5 do
        Store.write(idOf(80, k), rec("PACKED"))
        mine[k] = capsuleOf(me, idOf(80, k))
    end
    sendServerCommand = function(to, _, cmd, args) if to == me and cmd == "query" then out[#out + 1] = args.items end end
    Store.spend(nowMs - 1000) -- 這個 tick 的額度用完
    local ask = {}
    for k = 1, 5 do ask[k] = mine[k].id end
    Query.ask(me, ask)
    Query.ask(me, ask)
    Query.drain()
    local held = #out
    me.inv:Remove(mine[5])
    for _ = 1, 5 do
        Store.tickDone()
        Query.drain()
    end
    local got, far = {}, nil
    for _, items in ipairs(out) do
        for _, r in ipairs(items) do
            got[#got + 1] = r.id
            if r.id == mine[5].id then far = r.why end
        end
    end
    -- 還排著就斷線：不替離線的人掃背包、記位置；同名重連從頭問
    while Store.writeSighting() do end
    Store.spend(nowMs - 1000)
    out = {}
    Query.ask(me, ask)
    online = {}
    Store.tickDone()
    nowMs = nowMs + 2 * Store.SEEN_MS
    Query.drain()
    local ghost = #out > 0 or Store.writeSighting()
    me = newPlayer("me", false)
    for k = 1, 5 do me.inv:AddItem(mine[k]) end
    online = { me }
    Query.ask(me, { ask[1] })
    Query.drain()
    local back = #out == 1 and #out[1] == 1 and out[1][1].ok
    -- 舊角色的查詢還排著、伺服器一次都還沒處理，同名的新角色就來問別顆
    Store.spend(nowMs - 1000)
    out = {}
    Query.ask(me, ask)
    local again = newPlayer("me", false)
    for k = 1, 5 do again.inv:AddItem(mine[k]) end
    online = { again }
    sendServerCommand = function(to, _, cmd, args) if to == again and cmd == "query" then out[#out + 1] = args.items end end
    Query.ask(again, { ask[2] })
    for _ = 1, 5 do Store.tickDone(); Query.drain() end
    local fresh = #out == 1 and #out[1] == 1 and out[1][1].id == ask[2]
    -- 同名重連後的第一個請求沒有任何編號：不能卡住之後的查詢
    Store.spend(nowMs - 1000)
    Query.ask(again, ask)
    again = newPlayer("me", false)
    for k = 1, 5 do again.inv:AddItem(mine[k]) end
    online = { again }
    sendServerCommand = function(to, _, cmd, args) if to == again and cmd == "query" then out[#out + 1] = args.items end end
    out = {}
    Query.ask(again, { "bad" })
    Store.tickDone()
    Query.drain()
    local silent = #out == 0
    Query.ask(again, { ask[3] })
    Query.drain()
    local unstuck = silent and #out == 1 and out[1][1].id == ask[3] and out[1][1].ok
    -- PvP 登出冷卻：連線已經沒了，角色還在世界上。原版 checkPermissions 查不到連線就回 true，不能因此變成管理員
    out = {}
    local savedPerm = checkPermissions
    checkPermissions = function() return true end
    local notMine = idOf(80, 6)
    Store.write(notMine, rec("PACKED"))
    Query.ask(again, { notMine })
    Query.drain()
    checkPermissions = savedPerm
    local denied = #out == 1 and out[1][1].why == "FAR"
    sendServerCommand = saved.send
    quiet = false
    check(held == 0 and #got == 5 and far == "FAR", "額度用完先不回、之後補送；同一顆只回一次；排隊時移走的回 FAR")
    check(not ghost and back, "排著查詢就斷線：不回、不記「最後看到」；同名重連只回新問的那顆")
    check(fresh, "舊角色的查詢一次都還沒處理就同名重連：只回新角色問的那顆")
    check(unstuck, "同名重連後先送一個空的請求：不回覆、不出錯，下一個照常回")
    check(denied, "連線剛斷、角色還在：不會被當成管理員查到遠處的膠囊")

    files, getOnlinePlayers, getFileReader, getFileWriter = saved.files, saved.online, saved.reader, saved.writer
    Json.decode, SandboxVars, sendServerCommand = saved.decode, saved.sandbox, saved.send
    forget()
end
joinCases()

function anchorCases() -- 全域函式：主程式的 local 已到 200 個上限
    print("KK ANCHOR 車頂配件（issue #13）：生車後第一次存檔前資料就寫回；收車前先存一次車；車廂展開著不收")
    local M = MinidoracatPackThrow
    local S, Rules = M.Snapshot, M.Rules
    local saved = { Events = Events, add = addVehicleDebug, dirs = IsoDirections, capture = S.capture, cargo = S.packCargo, fx = M.Fx.broadcast, whyNot = M.Pack.whyNot, house = Rules.safehouseWhyNot,
        may = Rules.mayPack }

    -- 展開：假的 addVehicleDebug 照引擎的順序：觸發 OnSpawnVehicleStart、OnSpawnVehicleEnd、掉鑰匙、再為 INSERT 存一次車
    -- （ANCHOR 在那時讀 modData）。監聽器出錯引擎會吞掉、車照生（Event.java:56）。寫回用真的 Snapshot.restore
    local starts, ends = {}, {}
    local function event(list)
        return { Add = function(fn) list[#list + 1] = fn end,
            Remove = function(fn) for i, f in ipairs(list) do if f == fn then table.remove(list, i) return end end end }
    end
    Events = { OnSpawnVehicleStart = event(starts), OnSpawnVehicleEnd = event(ends) }
    IsoDirections = { N = "N" }
    local spot = { getX = function() return 100 end, getY = function() return 200 end, getZ = function() return 0 end }
    local function newCar(sqlId, x, z, script) -- x, z: somewhere else than the spot
        local v = setmetatable({ md = { rolled = true } }, { __index = function() return function() end end })
        function v:getX() return x or 100 end
        function v:getY() return 200 end
        function v:getZ() return z or 0 end
        function v:getScriptName() return script or "Base.PickUpTruck" end
        function v:getModData() return self.md end
        function v:getSqlId() return sqlId end
        function v:getKeyId() return 5 end
        function v:getPartCount() return 0 end
        function v:getScript() return getScriptManager():getVehicle("Base.PickUpTruck") end
        function v:setPreviouslyMoved() self.noKey = true end
        for _, fn in ipairs(starts) do pcall(fn, v) end
        for _, fn in ipairs(ends) do pcall(fn, v) end
        v.keyDropped, v.first = not rawget(v, "noKey"), M.Json.copy(v.md)
        return v
    end
    -- 別的 MOD：在 OnSpawnVehicleEnd 記下看到的資料；nest 時在 Start 或 End 裡又生一台
    local seen, nest, nested = {}, nil, {} -- nest = "same"：在同一格換上另一種車
    local function other(which)
        return function(v)
            if which == "End" then seen[v] = M.Json.copy(v.md) end
            if not nest or nested[which] then return end
            nested[which] = true
            if nest == "same" then nested[which] = newCar(61, nil, nil, "Base.OtherCar")
            else nested[which] = newCar(60, which == "Start" and 130, which == "End" and 1) end
        end
    end
    starts[1], ends[1] = other("Start"), other("End")
    local snap = { script = "Base.PickUpTruck", keyId = 1, rust = 0, parts = {}, hsv = { 0.1, 0.2, 0.3 }, engine = { 50, 40, 60 },
        modData = { KKRoofV1 = { kit1 = "Battery", kit4 = "WaterTank" }, SQLID = 777, MinidoracatVehicleManagerTags = true } }
    addVehicleDebug = function()
        local v = newCar(41)
        v.md.KKRoofV1.kit1 = nil -- the mod writes into the car's table
        return v
    end
    quiet = true
    local placed = M.Unpack.spawn(snap, spot, "N")
    local later = newCar(42) -- any car the game spawns afterwards, on the same spot
    addVehicleDebug = function() newCar(-1); error("addVehicleDebug threw") end
    local failed = M.Unpack.spawn(snap, spot, "N")
    local after = newCar(43)
    nest = true
    addVehicleDebug = function() return newCar(44) end
    local outer = M.Unpack.spawn(snap, spot, "N")
    local apart = nested
    nest, nested = "same", {}
    local kept = M.Unpack.spawn(snap, spot, "N")
    nest = nil
    local record = M.Json.copy(snap.modData)
    snap.modData = nil
    local plain = M.Unpack.spawn(snap, spot, "N")
    quiet = false
    check(placed and placed.first.KKRoofV1.kit1 == "Battery" and placed.first.KKRoofV1.kit4 == "WaterTank" and placed.first.rolled == nil,
        "展開：新車第一次存檔時，整車資料已經是紀錄裡的（車頂 4 格讀得到），生車時別人寫的不留")
    check(record.KKRoofV1.kit1 == "Battery" and placed.md.KKRoofV1.kit1 == "Battery", "寫回的是複本：別的 MOD 之後改車上的資料，紀錄不跟著變")
    check(seen[placed].rolled and seen[placed].KKRoofV1 == nil and seen[placed].SQLID == nil and seen[placed].MinidoracatVehicleManagerTags == nil
        and placed.md.SQLID == 777, "別的 MOD 在 OnSpawnVehicleEnd 看到的還是空白的新車（VehicleManager 的車籍判斷照舊），放好後車籍號在")
    check(later.md.rolled and later.md.KKRoofV1 == nil and failed == nil and after.md.rolled and after.md.KKRoofV1 == nil and #ends == 1,
        "只寫展開的那一台：展開完、或生車丟錯之後，遊戲自己生的車不受影響")
    check(plain and next(plain.md) == nil, "紀錄沒有整車資料：新車也是空的，不出錯")
    check(not placed.keyDropped and later.keyDropped and after.keyDropped, "只有展開的那一台不掉隨機鑰匙")
    for _, which in ipairs({ "Start", "End" }) do
        for _, c in ipairs({ { apart[which], which == "Start" and "旁邊" or "同一格的樓上" }, { nested[which], "同一格、另一種車" } }) do
            local n = c[1]
            check(n.first.rolled and n.first.KKRoofV1 == nil and n.keyDropped,
                "生車途中別的 MOD 在 OnSpawnVehicle" .. which .. " 又生一台（" .. c[2] .. "）：那台不套用紀錄、鑰匙照原版")
        end
    end
    check(outer.first.KKRoofV1.kit1 == "Battery" and not outer.keyDropped and kept.first.KKRoofV1.kit1 == "Battery" and not kept.keyDropped,
        "生車途中別的 MOD 又生一台：展開的那台不受影響")
    -- 遊戲的車輛存檔一台最多 2 MiB：整車資料就占滿的，放出來重開後整台不見，所以不放、紀錄不動
    local function heavy(chunks) -- ANCHOR 的家具資料：每段 24,000 字
        local t = { payloadParts = chunks }
        for i = 0, chunks - 1 do t["payload" .. i] = string.rep("A", 24000) end
        return { KKFurnitureV1 = { t } }
    end
    snap.modData = heavy(83)
    local fits = M.Unpack.spawn(snap, spot, "N")
    snap.modData = heavy(84)
    local born, spawnCar = 0, addVehicleDebug
    addVehicleDebug = function(...) born = born + 1; return spawnCar(...) end
    local huge, hugeWhy = M.Unpack.spawn(snap, spot, "N")
    addVehicleDebug = spawnCar
    check(fits and huge == nil and hugeWhy == "MODDATA_UNSUPPORTED" and born == 0,
        "整車資料 83 段（199 萬字）照常放出；84 段（202 萬字，存不進遊戲的車輛存檔）：不生車、說明原因")
    -- 更新前展開著收的膠囊：放出來是收合的，紀錄不動
    snap.modData = { AnchorV1 = { identity = "a", phase = "DEPLOYED", extending = true, progress = 1, energy = 0.5 } }
    local folded = M.Unpack.spawn(snap, spot, "N")
    snap.modData = { AnchorV1 = { identity = "a", phase = "TRAVEL", extending = false, progress = 0, energy = 0.5 } }
    local travel = M.Unpack.spawn(snap, spot, "N").md.AnchorV1
    local same = true
    for _, a in ipairs({ folded.first.AnchorV1, folded.md.AnchorV1 }) do
        same = same and a.phase == "TRAVEL" and a.progress == 0 and a.extending == false and a.identity == "a" and a.energy == 0.5
    end
    check(same and travel.phase == "TRAVEL" and travel.energy == 0.5,
        "更新前車廂展開著收的膠囊：第一次存檔時、放好之後都是收合的，其他資料照舊")
    Events = saved.Events

    -- 收車：遊戲存車（exit(nil)）時 ANCHOR 才把目前狀態寫進 modData，紀錄要拿到寫好的；被拒的不存
    local log = {}
    local car = { md = { AnchorV1 = { water = 0 } } }
    local ground = { getX = function() return 1 end, getY = function() return 2 end, getZ = function() return 0 end,
        AddWorldInventoryItem = function(_, it) log[#log + 1] = "drop"; return it end }
    function car:getSquare() return ground end
    function car:getSqlId() return 9 end
    function car:exit(chr) log[#log + 1] = "save" .. tostring(chr); self.md.AnchorV1.water = 120 end
    function car:permanentlyRemove() log[#log + 1] = "remove" end
    S.capture = function(v)
        log[#log + 1] = "read"
        return { script = "Base.AnchorBaseVehicle", parts = {}, cargo = {}, manifest = {}, sealed = {}, skipped = {}, modData = M.Json.copy(v.md) }
    end
    S.packCargo, M.Fx.broadcast = function() return 0 end, function() end
    local packer = newPlayer("packer", false)
    quiet = true
    M.Pack.whyNot = function() return "DEPLOYED" end
    local refused, refusedLog = M.Pack.pack(packer, car, {}), #log
    M.Pack.whyNot = function() return nil end
    local res = M.Pack.pack(packer, car, {})
    local packed = table.concat(log, " ")
    log = {}
    local small = car.md
    car.md = heavy(84)
    car.md.AnchorV1 = {}
    local over = M.Pack.pack(packer, car, {})
    local overLog = table.concat(log, " ")
    car.md = small
    quiet = false
    check(refused.why == "DEPLOYED" and refusedLog == 0, "被拒的收車：不存車、不讀、什麼都不動")
    check(over.why == "MODDATA_UNSUPPORTED" and overLog == "savenil read", "整車資料大到遊戲存不下的車：不收，車留在原地、沒有膠囊（" .. overLog .. "）")
    check(res.ok and packed == "savenil read drop remove" and Store.read(res.capsuleId).modData.AnchorV1.water == 120,
        "收車：先存一次車（不改任何人的座位）再讀，紀錄是存車時寫好的（剛加的水在）；刪車仍在最後（" .. packed .. "）")

    -- 車廂展開著（或伸縮到一半）不收
    local parked = {}
    function parked:isRemovedFromWorld() return false end
    function parked:getSquare() return ground end
    function parked:getMovingSquare() return ground end
    function parked:getX() return 100.5 end
    function parked:getY() return 200.7 end
    function parked:getZ() return 0 end
    function parked:getMaxPassengers() return 0 end
    function parked:getVehicleTowing() return nil end
    function parked:getVehicleTowedBy() return nil end
    function parked:getAnimals() return nil end
    function parked:isEngineRunning() return false end
    function parked:getPartCount() return 0 end
    function parked:getScript() return getScriptManager():getVehicle("Base.PickUpTruck") end
    Rules.safehouseWhyNot, Rules.mayPack = function() return nil end, function() return true end
    local out, asked = 0, nil
    AnchorRuntime = { deploymentProgress = function(v) asked = v; return out end }
    local stowed = Rules.vehicleWhyNot(packer, parked)
    out = 1
    local deployed = Rules.vehicleWhyNot(packer, parked)
    out = 0.01
    local moving, thrown = Rules.vehicleWhyNot(packer, parked), Rules.captureWhyNot(packer, parked, false, M.TYPES[1])
    out = nil
    local silent = Rules.vehicleWhyNot(packer, parked)
    AnchorRuntime.deploymentProgress = function() error("ANCHOR broke") end
    local broken = Rules.vehicleWhyNot(packer, parked)
    AnchorRuntime = {} -- a later ANCHOR without this function
    local unreadable = Rules.vehicleWhyNot(packer, parked)
    AnchorRuntime = nil
    local without = Rules.vehicleWhyNot(packer, parked)
    check(deployed == "DEPLOYED" and moving == "DEPLOYED" and thrown == "DEPLOYED" and asked == parked,
        "車廂展開著、伸縮到一半：DEPLOYED，選單與丟出抓取同一條規則")
    check(stowed == nil and unreadable == nil and without == nil, "收合了、讀不到狀態、沒裝 ANCHOR：照常可收")
    check(silent == nil and broken == nil, "ANCHOR 回空值或丟錯：照常可收，不會連別的車都收不了")
    local missing = {}
    for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
        local f = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json", "rb")
        local text = Json.decode(f:read("*a")).IGUI_MinidoracatPackThrow_Why_DEPLOYED
        f:close()
        if type(text) ~= "string" or text == "" then missing[#missing + 1] = lang end
    end
    check(#missing == 0, "展開中的提示 16 語都有（缺：" .. table.concat(missing, ",") .. "）")

    addVehicleDebug, IsoDirections, S.capture, S.packCargo = saved.add, saved.dirs, saved.capture, saved.cargo
    M.Fx.broadcast, M.Pack.whyNot, Rules.safehouseWhyNot, Rules.mayPack = saved.fx, saved.whyNot, saved.house, saved.may
end
anchorCases()

function cabinCases() -- 全域函式：主程式的 local 已到 200 個上限
    print("KK ANCHOR 車廂裡有人（卡 #754）：不算座位也不給收，選單、丟出抓取、伺服器同一條；別台與沒裝 ANCHOR 照常")
    local M = MinidoracatPackThrow
    local Rules = M.Rules
    local saved = { house = Rules.safehouseWhyNot, may = Rules.mayPack, box = M.Footprint.bodyBox, online = getOnlinePlayers,
        client = isClient, server = isServer, num = getNumActivePlayers, gsp = getSpecificPlayer }
    Rules.safehouseWhyNot, Rules.mayPack = function() return nil end, function() return true end
    M.Footprint.bodyBox = function() return {} end
    local touched = 0
    local ground = { getZ = function() return 0 end }
    local function newBase()
        local v = { exit = function() touched = touched + 1 end, permanentlyRemove = function() touched = touched + 1 end }
        function v:isRemovedFromWorld() return false end
        function v:getSquare() return ground end
        function v:getMovingSquare() return ground end
        function v:getX() return 100.5 end
        function v:getY() return 200.7 end
        function v:getMaxPassengers() return 2 end
        function v:getCharacter(seat) return self.seated == seat and {} or nil end
        function v:getVehicleTowing() return nil end
        function v:getVehicleTowedBy() return nil end
        function v:getAnimals() return nil end
        function v:isEngineRunning() return false end
        function v:getPartCount() return 0 end
        return v
    end
    local base, beside = newBase(), newBase()
    local rider, packer = newPlayer("rider", false), newPlayer("packer", false)
    local cabin = { [rider] = base }
    getOnlinePlayers = function() return javaList({ packer, rider }) end
    AnchorRuntime = { active = function(p) return cabin[p] end }

    local other, own = Rules.vehicleWhyNot(packer, base), Rules.vehicleWhyNot(rider, base)
    local thrown = Rules.captureWhyNot(packer, base, false, M.TYPES[1])
    local _, res = pcall(M.Pack.pack, packer, base, {}) -- 沒擋下會往下拍快照，假車撐不住：錯誤也算沒擋
    check(other == "OCCUPIED" and own == "OCCUPIED" and thrown == "OCCUPIED", "車廂裡有人：別人、他自己、丟出抓取都是 OCCUPIED")
    check(type(res) == "table" and res.ok == false and res.why == "OCCUPIED" and touched == 0, "伺服器收車（管理員那條也走這裡）：拒絕，車不存也不刪")
    check(Rules.vehicleWhyNot(packer, beside) == nil, "旁邊另一台沒人的移動基地：照常可收")

    isServer, isClient = function() return false end, function() return true end
    local seen = Rules.vehicleWhyNot(packer, base)
    isClient, getOnlinePlayers = function() return false end, function() return javaList({}) end
    getNumActivePlayers, getSpecificPlayer = function() return 2 end, function(i) return i == 1 and rider or nil end
    local alone, aloneBeside = Rules.vehicleWhyNot(rider, base), Rules.vehicleWhyNot(rider, beside)
    isServer, isClient, getOnlinePlayers = saved.server, saved.client, function() return javaList({ packer, rider }) end
    check(seen == "OCCUPIED" and alone == "OCCUPIED" and aloneBeside == nil, "多人的客戶端、單人（含分割畫面）看到的一樣")

    cabin[rider] = nil
    check(Rules.vehicleWhyNot(packer, base) == nil and Rules.vehicleWhyNot(rider, base) == nil, "下車後：照常可收")
    cabin[rider] = base
    AnchorRuntime.active = function() error("ANCHOR broke") end
    local broken = Rules.vehicleWhyNot(packer, base)
    base.seated = 1
    local seat = Rules.vehicleWhyNot(packer, base)
    base.seated = nil
    AnchorRuntime = {} -- a later ANCHOR without this function
    local unreadable = Rules.vehicleWhyNot(packer, base)
    AnchorRuntime = nil
    local without = Rules.vehicleWhyNot(packer, base)
    check(broken == nil and unreadable == nil and without == nil and seat == "OCCUPIED",
        "ANCHOR 丟錯、沒有這個函式、沒裝：照常可收，座位照舊算")

    Rules.safehouseWhyNot, Rules.mayPack, M.Footprint.bodyBox, getOnlinePlayers = saved.house, saved.may, saved.box, saved.online
    getNumActivePlayers, getSpecificPlayer = saved.num, saved.gsp
end
cabinCases()

print()
if failures > 0 then
    print(failures .. " 項失敗")
    os.exit(1)
end
print("全部通過")
