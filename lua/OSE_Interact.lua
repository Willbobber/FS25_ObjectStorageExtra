-- Object Storage Extra - what you do at a rack (the spec, 2026-11-15):
--   R, holding an Advanced Damage System (ADS) part -> put it on the rack (first board that accepts it and has room)
--   R, empty hands                                  -> list of stored parts; the one you pick goes into your hand
--   Shift+R                                         -> the setup screen: pick a board, tick what it accepts, OK
--
-- How a held part is stored (server): an ADS part in the hand is a hand-tool PROXY; the real item is a hidden,
-- "parked" pallet. The game's storage refuses parked items, so the server lets ADS release the proxy
-- (ADS_Canisters.releaseServer: the real item is un-parked at the rack) and at once hands the real item to the rack's
-- storage. ADS's own storage hook keeps the part's state (condition, grade) with the stored entry.
-- How a part is taken (server): the entry is removed from the storage, the game spawns the real item at the rack
-- (ADS restores its state), and ADS_Canisters.gripServer puts it into the player's hand.
-- Only public ADS functions are used, all through OSE_Interact.getAds(); without ADS only the setup screen works.
OSE_Interact = {}

local MOD_NAME = g_currentModName
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local dbg, dbgChange = OSE_Debug.log, OSE_Debug.change

local ADS_MOD = "FS25_AdvancedDamageSystem"
local CHECK_MS = 250

OSE_Interact.timer = 0
OSE_Interact.targetRack = nil      -- the rack the local player stands at (checked every 250 ms)

--- the ADS mod's own script environment, or nil when ADS is not loaded
function OSE_Interact.getAds()
    if OSE_Interact.adsEnv ~= nil then return OSE_Interact.adsEnv end
    -- every mod has its own script environment; the game keeps them in the real global table under the mod's name
    local candidates = {}
    pcall(function() candidates[#candidates + 1] = getfenv(0)[ADS_MOD] end)
    pcall(function() candidates[#candidates + 1] = _G[ADS_MOD] end)
    for _, env in ipairs(candidates) do
        if type(env) == "table" and env.ADS_Canisters ~= nil then
            OSE_Interact.adsEnv = env
            return env
        end
    end
    return nil
end

--- the same, for code that runs EVERY FRAME: without ADS in the game the search is only repeated every 2 seconds
function OSE_Interact.getAdsEveryFrame()
    if OSE_Interact.adsEnv ~= nil then return OSE_Interact.adsEnv end
    local now = g_time or 0
    if now < (OSE_Interact.adsNextTry or 0) then return nil end
    OSE_Interact.adsNextTry = now + 2000
    return OSE_Interact.getAds()
end

-- the hand tool a player holds; nil with empty hands (the game's bare "hands" are a hand tool too and do not count)
local function getHeldTool(player)
    if player == nil then return nil end
    if player.getHeldHandTool ~= nil then return player:getHeldHandTool() end
    if player.currentHandTool ~= nil and player.currentHandTool ~= player.hands then return player.currentHandTool end
    return nil
end

local function isHandsEmpty(player)
    if getHeldTool(player) ~= nil then return false end
    if player.getAreHandsHoldingObject ~= nil and player:getAreHandsHoldingObject() then return false end
    return true
end

-- the ADS part proxy this player holds and the real item behind it, or nil
local function getHeldPart(player)
    local ads = OSE_Interact.getAds()
    if ads == nil or player == nil then return nil end
    local tool = getHeldTool(player)
    if tool == nil or tool.isDeleted or not ads.ADS_Canisters.isCanisterHandTool(tool) then return nil end
    local spec = tool[ads.ADS_Canisters.HAND_TOOL_SPEC_NAME]
    if spec == nil or spec.isReleased then return nil end
    local vehicle = tool.getCanisterVehicle ~= nil and tool:getCanisterVehicle() or spec.vehicle
    if vehicle == nil or vehicle.isDeleted then return nil end
    return tool, vehicle
end

local function normPath(filename)
    return (string.lower(tostring(filename or "")):gsub("\\", "/"))
end

---------------------------------------------------------------------------------------------------
-- stored parts: real size + board
--
-- The game's storage sizes every stored pallet from its XML <size>. For ADS parts that is the size of a FULL PALLET of
-- them (air filter box: 1.2 x 0.8 x 0.7 m). ADS sets the true size on the live item (vehicle.size, per part and grade).
-- So for anything put on OUR racks the true size and the board are kept with the stored entry (entry.oseSize,
-- entry.oseBoard): saved, sent to clients, and used by the rack's own layout (OSE_Rack.lua).
-- Entries without them (every other storage in the game) behave exactly as before.

-- An ADS spare parts box (the physical package of ONE replacement part) keeps what it is in its own data, not in
-- shop configurations: component, the vehicle it fits, tier (OEM / AFTERMARKET / PREMIUM / USED), its box size.
-- Found by shape (a "spec_" table whose .state has componentId + tier), read only.
local function getSpareBoxState(vehicle)
    if vehicle.oseSpareBoxState ~= nil then return vehicle.oseSpareBoxState or nil end
    local found = false
    for key, value in pairs(vehicle) do
        if type(key) == "string" and key:sub(1, 5) == "spec_" and type(value) == "table" and type(value.state) == "table"
            and value.state.componentId ~= nil and value.state.tier ~= nil then
            found = value.state
            break
        end
    end
    vehicle.oseSpareBoxState = found
    return found or nil
end

local TIER_NAMES = { OEM = "OEM", AFTERMARKET = "Aftermarket", PREMIUM = "Premium", USED = "Used" }

--- What EXACTLY a live item is, as one line of text: this is what the take list shows and what tells two stored
-- items apart (2026-11-15: "a radiator for a MF and a radiator for a JD - I need to pick which one").
--   air filter / battery ...... shop name + size + brand            "Air Filter Element (L) - Lizard"
--   tub / grease .............. shop name + brand (+ how full)      "Coolant Canister - Premium (60%)"
--   spare parts box ........... part + vehicle + tier               "Radiator - Massey Ferguson 8S - Premium"
--   anything else ............. its shop name
function OSE_Interact.identify(vehicle)
    local label = OSE_Catalog.describe(vehicle.configFileName, vehicle.configurations)
    local box = getSpareBoxState(vehicle)
    if box ~= nil then
        local name = nil
        pcall(function() name = vehicle:getName() end)
        label = (type(name) == "string" and name ~= "") and name or label
        if type(box.vehicleName) == "string" and box.vehicleName ~= "" then label = label .. " - " .. box.vehicleName end
        local tier = (box.isUsed == true) and "USED" or string.upper(tostring(box.tier))
        label = label .. " - " .. (TIER_NAMES[tier] or tier)
        return label
    end
    -- part-used tubs and cartridges: say how full
    local ok, text = pcall(function()
        local index = vehicle.spec_pallet ~= nil and vehicle.spec_pallet.fillUnitIndex or nil
        if index == nil or vehicle.getFillUnitCapacity == nil then return nil end
        local capacity, level = vehicle:getFillUnitCapacity(index), vehicle:getFillUnitFillLevel(index)
        if capacity ~= nil and capacity > 0 and level ~= nil and level < capacity * 0.995 then
            return string.format(" (%d%%)", math.floor(level / capacity * 100 + 0.5))
        end
        return nil
    end)
    if ok and text ~= nil then label = label .. text end
    return label
end

local TIER_QUALITY = { AFTERMARKET = 1, OEM = 2, PREMIUM = 3, USED = 5 }

--- brand / quality number of a live item (1, 2, 3 or 5), nil when it has none. Spare parts boxes: their tier.
function OSE_Interact.getQualityOf(vehicle)
    local box = getSpareBoxState(vehicle)
    if box ~= nil then
        local tier = (box.isUsed == true) and "USED" or string.upper(tostring(box.tier))
        return TIER_QUALITY[tier]
    end
    return OSE_Catalog.getQuality(vehicle.configFileName, vehicle.configurations)
end

function OSE_Interact.getRealSize(vehicle)
    -- the item list's measured size wins
    local listed = OSE_Catalog.getListedSize(vehicle.configFileName, vehicle.configurations)
    if listed ~= nil then return listed end
    local box = getSpareBoxState(vehicle)
    if box ~= nil and type(box.width) == "number" and type(box.height) == "number" and type(box.length) == "number" then
        return { width = box.width, height = box.height, length = box.length }
    end
    local s = vehicle.size
    if type(s) == "table" and s.width ~= nil and s.length ~= nil and s.height ~= nil then
        return { width = s.width, height = s.height, length = s.length }
    end
    local xmlSize = StoreItemUtil.getSizeValues(vehicle.configFileName, "vehicle", 0, {})
    return { width = xmlSize.width, height = xmlSize.height, length = xmlSize.length }
end

local function installStorageHooks()
    local classes = PlaceableObjectStorage ~= nil and PlaceableObjectStorage.ABSTRACT_OBJECTS_BY_CLASS_NAME or nil
    local palletClass = classes ~= nil and classes.Vehicle or nil
    if palletClass == nil then
        Logging.warning("[OSE] the game's pallet storage class was not found - parts on racks will not be drawn")
        return
    end
    -- (the savegame paths for these two values are registered in OSE_Rack.registerSavegameXMLPaths)
    local SAVE_KEY = "." .. MOD_NAME .. ".ose"

    palletClass.getSpawnInfo = Utils.overwrittenFunction(palletClass.getSpawnInfo, function(self, superFunc, ...)
        local s = self.oseSize
        if s ~= nil then
            return 0, 0, 0, s.width, s.height, s.length, 1
        end
        return superFunc(self, ...)
    end)

    -- parts on different boards, or of different real sizes, are different lines in the storage
    palletClass.getIsIdentical = Utils.overwrittenFunction(palletClass.getIsIdentical, function(self, superFunc, other, ...)
        if not superFunc(self, other, ...) then return false end
        local a, b = self.oseSize, other.oseSize
        if a == nil and b == nil then return true end
        if a == nil or b == nil then return false end
        if (self.oseBoard or 1) ~= (other.oseBoard or 1) then return false end
        if (self.oseLabel or "") ~= (other.oseLabel or "") then return false end
        -- the game ignores configurations here, but for ADS parts they ARE the size grade and the brand
        local ca = self.palletAttributes ~= nil and self.palletAttributes.configurations or {}
        local cb = other.palletAttributes ~= nil and other.palletAttributes.configurations or {}
        for k, v in pairs(ca) do if cb[k] ~= v then return false end end
        for k, v in pairs(cb) do if ca[k] ~= v then return false end end
        return math.abs(a.width - b.width) < 0.002 and math.abs(a.height - b.height) < 0.002 and math.abs(a.length - b.length) < 0.002
    end)

    palletClass.saveToXMLFile = Utils.overwrittenFunction(palletClass.saveToXMLFile, function(self, superFunc, storage, xmlFile, key, ...)
        superFunc(self, storage, xmlFile, key, ...)
        local s = self.oseSize
        if s ~= nil then
            xmlFile:setValue(key .. SAVE_KEY .. "#size", string.format("%.4f %.4f %.4f", s.width, s.height, s.length))
            xmlFile:setValue(key .. SAVE_KEY .. "#board", self.oseBoard or 1)
            if self.oseLabel ~= nil then xmlFile:setValue(key .. SAVE_KEY .. "#label", self.oseLabel) end
            if self.oseQuality ~= nil then xmlFile:setValue(key .. SAVE_KEY .. "#quality", self.oseQuality) end
        end
    end)

    palletClass.loadFromXMLFile = Utils.overwrittenFunction(palletClass.loadFromXMLFile, function(storage, superFunc, xmlFile, key, ...)
        local objects = storage.spec_objectStorage.storedObjects
        local before = #objects
        superFunc(storage, xmlFile, key, ...)
        local text = xmlFile:getValue(key .. SAVE_KEY .. "#size")
        if type(text) == "string" and #objects > before then
            local w, h, l = string.match(text, "^(%S+)%s+(%S+)%s+(%S+)$")
            w, h, l = tonumber(w), tonumber(h), tonumber(l)
            if w ~= nil and h ~= nil and l ~= nil then
                objects[#objects].oseSize = { width = w, height = h, length = l }
                objects[#objects].oseBoard = xmlFile:getValue(key .. SAVE_KEY .. "#board", 1)
                objects[#objects].oseLabel = xmlFile:getValue(key .. SAVE_KEY .. "#label")
                objects[#objects].oseQuality = xmlFile:getValue(key .. SAVE_KEY .. "#quality")
            end
        end
    end)

    -- multiplayer: clients draw the stored parts too, so size and board go over the wire with the entry
    palletClass.writeStream = Utils.overwrittenFunction(palletClass.writeStream, function(self, superFunc, streamId, connection, ...)
        superFunc(self, streamId, connection, ...)
        local s = self.oseSize
        if streamWriteBool(streamId, s ~= nil) then
            streamWriteFloat32(streamId, s.width)
            streamWriteFloat32(streamId, s.height)
            streamWriteFloat32(streamId, s.length)
            streamWriteUInt8(streamId, self.oseBoard or 1)
            streamWriteString(streamId, self.oseLabel or "")
            streamWriteUInt8(streamId, self.oseQuality or 0)
        end
    end)
    palletClass.readStream = Utils.overwrittenFunction(palletClass.readStream, function(streamId, superFunc, connection, ...)
        local object = superFunc(streamId, connection, ...)
        if streamReadBool(streamId) then
            local w, h, l = streamReadFloat32(streamId), streamReadFloat32(streamId), streamReadFloat32(streamId)
            local board = streamReadUInt8(streamId)
            local label = streamReadString(streamId)
            local quality = streamReadUInt8(streamId)
            if object ~= nil then
                if quality > 0 then object.oseQuality = quality end
                object.oseSize = { width = w, height = h, length = l }
                object.oseBoard = board
                if label ~= "" then object.oseLabel = label end
            end
        end
        return object
    end)
    dbg("STORAGE hooks installed (real part sizes + boards for rack contents)")
end
installStorageHooks()

---------------------------------------------------------------------------------------------------
-- server

local function checkRequest(player, rack)
    local R = OSE_RackEvent.RESULT
    if g_server == nil or player == nil or rack == nil or rack.isDeleted or OSE_Registry.racks[rack] == nil
        or rack.spec_objectStorage == nil then
        dbg("SERVER bad request (player %s, rack %s)", tostring(player), tostring(rack))
        return R.FAILED
    end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canFarmAccess(player.farmId, rack) then
        dbg("SERVER farm %s has no access to this rack", tostring(player.farmId))
        return R.NO_ACCESS
    end
    local px, py, pz = getWorldTranslation(player.rootNode)
    if not OSE_Registry.isAtRack(rack, px, py, pz, 1.5) then
        dbg("SERVER the player is not standing at this rack")
        return R.FAILED
    end
    return nil
end

--- put the part the player holds onto the rack. @return a OSE_RackEvent.RESULT code
function OSE_Interact.depositServer(player, rack)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    local ads = OSE_Interact.getAds()
    local tool, vehicle = getHeldPart(player)
    if ads == nil or tool == nil then
        dbg("DEPOSIT server: the player holds no ADS part")
        return R.NOTHING_HELD
    end

    local storage = rack.spec_objectStorage
    local xml, configs = vehicle.configFileName, vehicle.configurations
    local name = OSE_Interact.identify(vehicle)
    local size = OSE_Interact.getRealSize(vehicle)
    local quality = OSE_Interact.getQualityOf(vehicle)   -- the part's REAL size (the XML size is that of a full pallet)
    if OSE_Debug.ENABLED then
        local list = {}
        for k, v in pairs(configs or {}) do list[#list + 1] = tostring(k) .. "=" .. tostring(v) end
        dbg("DEPOSIT server: '%s' (%s) real size %.3f x %.3f x %.3f (w h l), configurations: %s", name, tostring(xml),
            size.width, size.height, size.length, table.concat(list, " "))
    end
    if #storage.storedObjects >= storage.capacity then
        dbg("DEPOSIT server: rack full (%d / %d)", #storage.storedObjects, storage.capacity)
        return R.FULL
    end
    if not rack:getObjectStorageSupportsObject(vehicle) then
        dbg("DEPOSIT server: not a kind of object the storage takes (isPallet %s, propertyState %s)",
            tostring(vehicle.isPallet), tostring(vehicle.propertyState))
        return R.NOT_ACCEPTED
    end

    -- the first board (bottom up) that is set to hold this part and has room for it
    local candidate = { oseSize = size, oseLabel = name, palletAttributes = { configFileName = xml, configurations = configs } }
    local chosen, accepting, fitsEmpty = nil, 0, false
    for board = 1, rack:getOseBoardCount() do
        if OSE_Catalog.accepts(rack:getOseBoardMask(board), xml, configs, quality) then
            accepting = accepting + 1
            candidate.oseBoard = board
            local _, unplacedAlone = OSE_Rack.pack(rack, { candidate })
            if unplacedAlone == 0 then
                fitsEmpty = true
                if OSE_Rack.hasRoom(rack, board, candidate) then
                    chosen = board
                    break
                end
            end
        end
    end
    if chosen == nil then
        dbg("DEPOSIT server: no board for '%s' (%d board(s) set to hold it, would fit an empty one: %s)", name, accepting, tostring(fitsEmpty))
        if accepting == 0 then return R.NOT_ACCEPTED end
        if not fitsEmpty then return R.TOO_BIG end
        return R.FULL
    end

    -- let ADS put the held part down (un-park the real item) just in front of the rack ...
    local x, y, z = localToWorld(rack.rootNode, 0, 0.3, 1.0)
    if not ads.ADS_Canisters.releaseServer(player, tool, x, y, z, 0) then
        dbg("DEPOSIT server: ADS did not release the held part '%s'", name)
        return R.FAILED
    end
    -- ... and store the real item at once
    local canStore, errorId = rack:getObjectStorageCanStoreObject(vehicle, false)
    if not canStore then
        dbg("DEPOSIT server: storage refused '%s' after release (error %s) - the part stays on the floor at the rack", name, tostring(errorId))
        return R.NOT_ACCEPTED
    end
    local before = #storage.storedObjects
    rack:addObjectToObjectStorage(vehicle, false)
    local stored = storage.storedObjects[#storage.storedObjects]
    if stored ~= nil and #storage.storedObjects > before then
        stored.oseSize, stored.oseBoard, stored.oseLabel, stored.oseQuality = size, chosen, name, quality
    end
    rack:setObjectStorageObjectInfosDirty()
    dbg("DEPOSIT server: stored '%s' on board %d, rack now holds %d / %d", name, chosen, #storage.storedObjects, storage.capacity)
    return R.STORED
end

--- the loose object a player carries with bare hands (not an ADS firm grip), or nil
function OSE_Interact.getCarriedObject(player)
    local hands = player ~= nil and player.hands or nil
    local spec = hands ~= nil and hands.spec_hands or nil
    local node = spec ~= nil and spec.heldItemNode or nil
    if node == nil or node == 0 or g_currentMission == nil then return nil end
    local object = g_currentMission:getNodeObject(node)
    if object == nil or object.isDeleted or object.configFileName == nil or not object.isPallet then return nil end
    return object
end

--- put a loose object (carried with bare hands, e.g. grease) onto the rack. @return a OSE_RackEvent.RESULT code
function OSE_Interact.depositCarriedServer(player, rack, vehicle)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    if vehicle == nil or vehicle.isDeleted or vehicle.rootNode == nil or vehicle.configFileName == nil then
        dbg("DEPOSIT carried: no object")
        return R.NOTHING_HELD
    end
    local px, py, pz = getWorldTranslation(player.rootNode)
    local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
    if MathUtil.vector3Length(px - vx, py - vy, pz - vz) > 4 then
        dbg("DEPOSIT carried: the object is not at the player")
        return R.FAILED
    end
    local storage = rack.spec_objectStorage
    local xml, configs = vehicle.configFileName, vehicle.configurations
    local name = OSE_Interact.identify(vehicle)
    local size = OSE_Interact.getRealSize(vehicle)
    local quality = OSE_Interact.getQualityOf(vehicle)
    if OSE_Debug.ENABLED then
        local list = {}
        for k, v in pairs(configs or {}) do list[#list + 1] = tostring(k) .. "=" .. tostring(v) end
        dbg("DEPOSIT carried: '%s' (%s) size %.3f x %.3f x %.3f (w h l), configurations: %s", name, tostring(xml),
            size.width, size.height, size.length, table.concat(list, " "))
    end
    if #storage.storedObjects >= storage.capacity then return R.FULL end
    if not rack:getObjectStorageSupportsObject(vehicle) then
        dbg("DEPOSIT carried: not a kind of object the storage takes (isPallet %s, propertyState %s)",
            tostring(vehicle.isPallet), tostring(vehicle.propertyState))
        return R.NOT_ACCEPTED
    end
    local candidate = { oseSize = size, oseLabel = name, palletAttributes = { configFileName = xml, configurations = configs } }
    local chosen, accepting, fitsEmpty = nil, 0, false
    for board = 1, rack:getOseBoardCount() do
        if OSE_Catalog.accepts(rack:getOseBoardMask(board), xml, configs, quality) then
            accepting = accepting + 1
            candidate.oseBoard = board
            local _, unplacedAlone = OSE_Rack.pack(rack, { candidate })
            if unplacedAlone == 0 then
                fitsEmpty = true
                if OSE_Rack.hasRoom(rack, board, candidate) then
                    chosen = board
                    break
                end
            end
        end
    end
    if chosen == nil then
        dbg("DEPOSIT carried: no board for '%s' (%d board(s) set to hold it, would fit an empty one: %s)", name, accepting, tostring(fitsEmpty))
        if accepting == 0 then return R.NOT_ACCEPTED end
        if not fitsEmpty then return R.TOO_BIG end
        return R.FULL
    end
    -- the client dropped it already; make sure the hands joint is gone before the item is deleted
    local hands = player.hands
    if hands ~= nil and hands.spec_hands ~= nil and hands.spec_hands.heldItemNode == vehicle.rootNode and hands.dropHeldItem ~= nil then
        pcall(hands.dropHeldItem, hands)
    end
    local canStore, errorId = rack:getObjectStorageCanStoreObject(vehicle, false)
    if not canStore then
        dbg("DEPOSIT carried: storage refused '%s' (error %s)", name, tostring(errorId))
        return R.NOT_ACCEPTED
    end
    local before = #storage.storedObjects
    rack:addObjectToObjectStorage(vehicle, false)
    local stored = storage.storedObjects[#storage.storedObjects]
    if stored ~= nil and #storage.storedObjects > before then
        stored.oseSize, stored.oseBoard, stored.oseLabel, stored.oseQuality = size, chosen, name, quality
    end
    rack:setObjectStorageObjectInfosDirty()
    dbg("DEPOSIT carried: stored '%s' on board %d, rack now holds %d / %d", name, chosen, #storage.storedObjects, storage.capacity)
    return R.STORED
end

--- store a live item that simply stands in the storage's area (a forklift item on its pallet). Server.
-- @return true when stored, else false and the reason
function OSE_Interact.storeStandingItem(rack, vehicle)
    local storage = rack.spec_objectStorage
    if storage == nil or vehicle == nil or vehicle.isDeleted then return false, "nothing there" end
    local xml, configs = vehicle.configFileName, vehicle.configurations
    local name = OSE_Interact.identify(vehicle)
    local size = OSE_Interact.getRealSize(vehicle)
    local quality = OSE_Interact.getQualityOf(vehicle)
    local N = OSE_RackEvent.NOTICE
    if #storage.storedObjects >= storage.capacity then return false, "storage full", N.FULL, name end
    if not rack:getObjectStorageSupportsObject(vehicle) then return false, "'" .. name .. "' is not a kind of object the game's storage takes", N.REFUSED, name end
    local candidate = { oseSize = size, oseLabel = name, palletAttributes = { configFileName = xml, configurations = configs } }
    local chosen, accepting = nil, 0
    for board = 1, rack:getOseBoardCount() do
        if OSE_Catalog.accepts(rack:getOseBoardMask(board), xml, configs, quality) then
            accepting = accepting + 1
            candidate.oseBoard = board
            if OSE_Rack.hasRoom(rack, board, candidate) then
                chosen = board
                break
            end
        end
    end
    if chosen == nil then
        if accepting == 0 then return false, "nothing here is set to take '" .. name .. "'", N.NOT_SET, name end
        return false, string.format("no room for '%s' on the %d board(s) set to take it (full, or the item is too big for them)", name, accepting), N.NO_ROOM, name
    end
    local canStore, errorId = rack:getObjectStorageCanStoreObject(vehicle, false)
    if not canStore then return false, "the game's storage refused '" .. name .. "' (error " .. tostring(errorId) .. ")", N.REFUSED, name end
    local before = #storage.storedObjects
    rack:addObjectToObjectStorage(vehicle, false)
    local stored = storage.storedObjects[#storage.storedObjects]
    if stored ~= nil and #storage.storedObjects > before then
        stored.oseSize, stored.oseBoard, stored.oseLabel, stored.oseQuality = size, chosen, name, quality
    end
    rack:setObjectStorageObjectInfosDirty()
    dbg("STANDING item stored: '%s' in place %d, storage now holds %d / %d", name, chosen, #storage.storedObjects, storage.capacity)
    return true
end

--- give the player one stored part (by xml, grade and board) into the hand. @return a OSE_RackEvent.RESULT code
function OSE_Interact.withdrawServer(player, rack, xmlFilename, grade, board, connection, quality, label)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    local ads = OSE_Interact.getAds()
    if ads == nil then
        dbg("WITHDRAW server: ADS is not loaded")
        return R.FAILED
    end
    if getHeldTool(player) ~= nil or (ads.ADS_Canisters.canTakeIntoHands ~= nil and not ads.ADS_Canisters.canTakeIntoHands(player)) then
        dbg("WITHDRAW server: the player's hands are not free")
        return R.HANDS_FULL
    end
    local storage = rack.spec_objectStorage
    if storage.objectSpawn.isActive then
        dbg("WITHDRAW server: the storage is busy spawning")
        return R.FAILED
    end
    local wanted = normPath(xmlFilename)
    local index, entry = nil, nil
    for i, candidate in ipairs(storage.storedObjects) do
        local a = candidate.palletAttributes
        if a ~= nil and normPath(a.configFileName) == wanted and (OSE_Catalog.getGrade(a.configurations) or 0) == (grade or 0)
            and (OSE_Catalog.getQuality(a.configFileName, a.configurations, candidate.oseQuality) or 0) == (quality or 0)
            and (candidate.oseBoard or 1) == (board or 1)
            and (label == nil or label == "" or (candidate.oseLabel or "") == label) then
            index, entry = i, candidate
            break
        end
    end
    if entry == nil then
        dbg("WITHDRAW server: no such part any more (%s, grade %s, board %s)", tostring(xmlFilename), tostring(grade), tostring(board))
        return R.GONE
    end
    local name = entry.oseLabel or OSE_Catalog.describe(entry.palletAttributes.configFileName, entry.palletAttributes.configurations)
    table.remove(storage.storedObjects, index)
    storage.numStoredObjects = #storage.storedObjects
    -- spawn the real item at the rack; ADS's storage hook restores its state while it loads
    local x, y, z = localToWorld(rack.rootNode, 0, 0.5, 0.9)
    entry:removeFromStorage(rack, x, y, z, 0, 0, 0, function(_, vehicle)
        if vehicle == nil or vehicle.isDeleted then
            dbg("WITHDRAW server: '%s' did not spawn", name)
            return
        end
        -- it just came out: the drop-in (OSE_PalletUnload) must not take it straight back while it lies in the
        -- storage's area. The mark is cleared once the item has been outside the area.
        vehicle.oseReleasedFrom = rack
        if player.isDeleted or player.rootNode == nil then
            dbg("WITHDRAW server: the player is gone, '%s' stays at the rack", name)
            return
        end
        -- put it right at the player (the spawn is at ground height, which may be under a building's floor)
        local px, py, pz = getWorldTranslation(player.rootNode)
        if vehicle.setAbsolutePosition ~= nil then
            pcall(vehicle.setAbsolutePosition, vehicle, px, py + 0.6, pz, 0, 0, 0)
        end
        if OSE_Catalog.isForklift(vehicle.configFileName, vehicle.configurations) then
            -- a pallet-sized item: onto the floor in front of the storage, for the forklift
            local fx, fy, fz = localToWorld(rack.rootNode, 0, 0.3, 1.6)
            if vehicle.setAbsolutePosition ~= nil then pcall(vehicle.setAbsolutePosition, vehicle, fx, fy, fz, 0, 0, 0) end
            dbg("WITHDRAW server: '%s' set down in front of the storage (forklift item)", name)
            return
        end
        if ads.ADS_Canisters.isGrippable ~= nil and not ads.ADS_Canisters.isGrippable(vehicle) then
            -- ADS has no firm grip for this (grease cartridges / boxes): it is set down right in front of the player,
            -- to be picked up with the bare hands like any small object
            local fx, fy, fz = localToWorld(player.rootNode, 0, 0.9, 0.7)
            if vehicle.setAbsolutePosition ~= nil then pcall(vehicle.setAbsolutePosition, vehicle, fx, fy, fz, 0, 0, 0) end
            dbg("WITHDRAW server: '%s' spawned in front of the player (ADS cannot hold it in a firm grip)", name)
            return
        end
        local ok = ads.ADS_Canisters.gripServer(player, vehicle, connection)
        dbg("WITHDRAW server: '%s' spawned, into the hand: %s", name, tostring(ok))
    end)
    rack:setObjectStorageObjectInfosDirty()
    dbg("WITHDRAW server: took '%s' off board %d, rack now holds %d", name, board or 1, #storage.storedObjects)
    return R.WITHDRAWN
end

--- set what a board accepts (bit mask of OSE_Catalog entries). Things can be added at any time; a kind can only be
-- taken away while no part of that kind is on the board. @return a OSE_RackEvent.RESULT code
function OSE_Interact.setupServer(player, rack, board, mask)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    if board == nil or board < 1 or board > rack:getOseBoardCount() or type(mask) ~= "table" then return R.FAILED end
    if rack.getOseTub ~= nil and rack:getOseTub() and board == OSE_Registry.TUB.board then
        -- the board under the used parts tub: used parts only, whatever was asked for
        local used = {}
        for id, state in pairs(mask) do
            local entry = OSE_Catalog.byId[id]
            if entry ~= nil and entry.usedRow and state > 0 then used[id] = state end
        end
        mask = used
    end
    for _, entry in ipairs(OSE_Rack.getEntriesOnBoard(rack, board)) do
        local a = entry.palletAttributes
        if a ~= nil and not OSE_Catalog.accepts(mask, a.configFileName, a.configurations, entry.oseQuality) then
            dbg("SETUP server: board %d still holds '%s', which the new setting would not accept", board,
                OSE_Catalog.describe(a.configFileName, a.configurations))
            return R.BOARD_NOT_EMPTY
        end
    end
    rack:setOseBoardMask(board, mask)
    g_server:broadcastEvent(OSE_RackEvent.newSetup(rack, board, mask), false)
    dbg("SETUP server: board %d now accepts %s", board, OSE_Catalog.ruleToText(mask))
    return R.SETUP_OK
end

--- show / hide a rack's floor marker. @return nil when done (no message needed), else a OSE_RackEvent.RESULT code
function OSE_Interact.markerServer(player, rack, isOn)
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    rack:setOseMarker(isOn == true)
    g_server:broadcastEvent(OSE_RackEvent.newMarker(rack, isOn == true), false)
    dbg("MARKER server: floor marker %s", isOn and "on" or "off")
    return nil
end

--- put the parts tub on / take it off the rack's bottom board. Only while that board holds nothing (the parts on it
-- would have to move between the board and the tub). @return nil when done, else a OSE_RackEvent.RESULT code
function OSE_Interact.tubServer(player, rack, isOn)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    if rack.canOseHaveTub == nil or not rack:canOseHaveTub() then return R.FAILED end
    if rack:getOseTub() == (isOn == true) then return nil end
    -- 2026-12-22: a rack is BOUGHT with or without the tub (placer choice); it is never fitted or taken
    -- off afterwards. The rest of this function is kept for a possible later "remove the tub" and is not reached.
    if true then return R.FAILED end
    local onBoard = OSE_Rack.countOnBoard(rack, OSE_Registry.TUB.board)
    if onBoard > 0 then
        dbg("TUB server: refused, the bottom board still holds %d part(s)", onBoard)
        return R.TUB_NOT_EMPTY
    end
    local now = rack:setOseTub(isOn == true)
    g_server:broadcastEvent(OSE_RackEvent.newTub(rack, now), false)
    dbg("TUB server: parts tub %s", now and "on" or "off")
    -- the tub is for old used parts: putting it on sets the bottom board to every kind of used part and nothing
    -- else; taking it off gives the board back its "Anything". Either can be changed afterwards on the setup screen.
    local rule = now and OSE_Catalog.newUsedRule() or OSE_Catalog.newAnyRule()
    if next(rule) ~= nil then
        rack:setOseBoardMask(OSE_Registry.TUB.board, rule)
        g_server:broadcastEvent(OSE_RackEvent.newSetup(rack, OSE_Registry.TUB.board, rule), false)
    end
    if OSE_SetupDialog ~= nil then OSE_SetupDialog.onTubChanged(rack) end
    return nil
end

--- turn a STANDING rack into another of the placer's choices (other boards, or the used parts tub fitted / taken
-- out). 2026-12-29: the rack stays where it stands, it must be EMPTY, and it is free (already paid for).
-- @return nil when done, else a OSE_RackEvent.RESULT code
function OSE_Interact.layoutServer(player, rack, choiceIndex)
    local R = OSE_RackEvent.RESULT
    local bad = checkRequest(player, rack)
    if bad ~= nil then return bad end
    if rack.getOseLayout == nil or OSE_Registry.CHOICES[choiceIndex] == nil then return R.FAILED end
    if OSE_Rack.getChoice(rack) == choiceIndex then return nil end
    local storage = rack.spec_objectStorage
    local stored = math.max(storage.numStoredObjects or 0, storage.storedObjects ~= nil and #storage.storedObjects or 0)
    if stored > 0 then
        dbg("CHANGE server: refused, the rack still holds %d part(s)", stored)
        return R.RACK_NOT_EMPTY
    end
    if not OSE_Rack.applyChoice(rack, choiceIndex) then return R.FAILED end
    g_server:broadcastEvent(OSE_RackEvent.newLayout(rack, choiceIndex), false)
    dbg("CHANGE server: rack is now choice %d", choiceIndex)
    if OSE_SetupDialog ~= nil then OSE_SetupDialog.onTubChanged(rack) end
    return nil
end

---------------------------------------------------------------------------------------------------
-- client

local RESULT_TEXT = nil
--- server: tell the players near this rack that an item set down at it was not taken in
function OSE_Interact.notifyRefused(rack, code, name)
    if g_server == nil or rack == nil or rack.isDeleted then return end
    pcall(function() g_server:broadcastEvent(OSE_RackEvent.newNotice(rack, code, name), false) end)
    OSE_Interact.showNotice(rack, code, name)
end

--- this machine: show the notice when the local player stands near that rack
OSE_Interact.NOTICE_RANGE = 8
function OSE_Interact.showNotice(rack, code, name)
    local player = g_localPlayer
    if g_currentMission == nil or player == nil or player.rootNode == nil or rack == nil or rack.rootNode == nil
        or not entityExists(rack.rootNode) then return end
    local px, py, pz = getWorldTranslation(player.rootNode)
    local rx, ry, rz = getWorldTranslation(rack.rootNode)
    if MathUtil.vector3Length(px - rx, py - ry, pz - rz) > OSE_Interact.NOTICE_RANGE then return end
    local N = OSE_RackEvent.NOTICE
    local key = (code == N.NOT_SET and "ose_dropNotSet") or (code == N.NO_ROOM and "ose_dropNoRoom")
        or (code == N.FULL and "ose_dropFull") or "ose_dropRefused"
    local text = string.format(txt(key), tostring(name or "?"))
    dbg("NOTICE %s", text)
    g_currentMission:showBlinkingWarning(text, 6000)
end

function OSE_Interact.showResult(result)
    local R = OSE_RackEvent.RESULT
    dbg("RESULT %s", tostring(result))
    local layoutAsked = OSE_Interact.layoutAsked
    OSE_Interact.layoutAsked = nil
    if g_currentMission == nil or result == nil or result == R.WITHDRAWN then return end
    if result == R.STORED or result == R.SETUP_OK then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_OK,
            txt(result == R.STORED and "ose_depositStored" or "ose_setupDone"))
        if result == R.SETUP_OK and OSE_SetupDialog ~= nil then OSE_SetupDialog.onServerApplied() end
        return
    end
    RESULT_TEXT = RESULT_TEXT or {
        [R.FULL] = "ose_depositFull", [R.NOT_ACCEPTED] = "ose_depositNotAccepted", [R.NOTHING_HELD] = "ose_depositNothing",
        [R.NO_ACCESS] = "ose_depositNoAccess", [R.TOO_BIG] = "ose_depositTooBig", [R.HANDS_FULL] = "ose_takeHandsFull",
        [R.GONE] = "ose_takeGone", [R.BOARD_NOT_EMPTY] = "ose_setupNotEmpty", [R.TUB_NOT_EMPTY] = "ose_setupTubNotEmpty",
        [R.RACK_NOT_EMPTY] = "ose_changeNotEmpty",
    }
    -- a refused switch on the setup screen: its switches go back to what the rack really has
    if OSE_SetupDialog ~= nil and (result == R.TUB_NOT_EMPTY or result == R.RACK_NOT_EMPTY or layoutAsked) then
        OSE_SetupDialog.onTubChanged(nil)
    end
    local text = txt(RESULT_TEXT[result] or "ose_depositFailed")
    if result == R.RACK_NOT_EMPTY then
        -- the setup screen is open and would hide a warning on the game screen
        InfoDialog.show(text)
        return
    end
    local info = OSE_Interact.lastDeposit
    if info ~= nil and (result == R.NOT_ACCEPTED or result == R.FULL or result == R.TOO_BIG) then
        -- say WHICH part, and when a board takes this part in another brand, say so
        text = info.name .. ": " .. text
        if result == R.NOT_ACCEPTED and #info.hints > 0 then
            text = text .. "  " .. table.concat(info.hints, "  ")
        end
    end
    OSE_Interact.lastDeposit = nil
    g_currentMission:showBlinkingWarning(text, 5000)
end

-- ask the server (or do it here when this machine is the server)
local function request(event, localCall)
    if g_server ~= nil then
        OSE_Interact.showResult(localCall())
    else
        g_client:getServerConnection():sendEvent(event)
    end
end

function OSE_Interact.boardLabel(rack, board)
    local count = rack:getOseBoardCount()
    local where = board == 1 and txt("ose_boardBottom") or (board == count and txt("ose_boardTop") or "")
    return string.format(txt("ose_boardN"), board) .. (where ~= "" and (" (" .. where .. ")") or "")
end

--- the rack the local player stands at (inside its standing area), or nil
function OSE_Interact.getLocalRack()
    local player = g_localPlayer
    if player == nil or player.rootNode == nil or player:getCurrentVehicle() ~= nil then return nil end
    local px, py, pz = getWorldTranslation(player.rootNode)
    return OSE_Registry.getRackAt(px, py, pz)
end

---------------------------------------------------------------------------------------------------
-- R with EMPTY HANDS: take a part into the hand.
-- This is the rack's own "R" prompt (the game's storage activatable, re-pointed in OSE_Rack:onLoad), so the game's
-- "open storage dialog" no longer exists at racks.

-- what the rack's R prompt does right now: "take" (empty hands), "carried" (a loose object carried with bare hands,
-- e.g. grease, which ADS cannot take into a firm grip), or nil (no prompt: an ADS part in a firm grip uses ADS's own R)
function OSE_Interact.getPromptMode(rack)
    local player = g_localPlayer
    if player == nil or rack == nil or rack.isDeleted or player:getCurrentVehicle() ~= nil then return nil end
    if OSE_Placer ~= nil and OSE_Placer.active ~= nil then return nil end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canPlayerAccess(rack) then return nil end
    if getHeldTool(player) ~= nil then return nil end
    local carried = OSE_Interact.getCarriedObject(player)
    if carried ~= nil then return "carried", carried end
    if player.getAreHandsHoldingObject ~= nil and player:getAreHandsHoldingObject() then return nil end
    return "take"
end

function OSE_Interact.canOfferTake(rack)
    local mode = OSE_Interact.getPromptMode(rack)
    local activatable = rack.spec_objectStorage ~= nil and rack.spec_objectStorage.activatable or nil
    if activatable ~= nil and mode ~= nil then
        activatable.activateText = txt(mode == "carried" and "ose_depositKey" or "ose_takeKey")
    end
    return mode ~= nil
end

--- R while carrying a loose object at the rack: put it on
function OSE_Interact.requestDepositCarried(rack, object)
    local player = g_localPlayer
    local xml, configs = object.configFileName, object.configurations
    local name = OSE_Interact.identify(object)
    dbg("KEY R (carrying '%s'): put it on the rack", name)
    -- refuse here, before letting go of it, when no board is set for it
    local info = { name = name, hints = {} }
    local accepted = false
    for board = 1, rack:getOseBoardCount() do
        local rule = rack:getOseBoardMask(board)
        local quality = OSE_Interact.getQualityOf(object)
        if OSE_Catalog.accepts(rule, xml, configs, quality) then accepted = true end
        local wanted, wantedEntry = OSE_Catalog.getOtherBrandWanted(rule, xml, configs, quality)
        if wanted ~= nil then
            info.hints[#info.hints + 1] = string.format(txt("ose_refusedBrandHint"), board, OSE_Catalog.getQualityName(wanted, wantedEntry))
        end
    end
    OSE_Interact.lastDeposit = info
    if not accepted then
        OSE_Interact.showResult(OSE_RackEvent.RESULT.NOT_ACCEPTED)
        return
    end
    if player.hands ~= nil and player.hands.dropHeldItem ~= nil then pcall(player.hands.dropHeldItem, player.hands) end
    request(OSE_RackEvent.newDepositCarried(rack, object), function()
        return OSE_Interact.depositCarriedServer(player, rack, object)
    end)
end

-- the lines of the take list: one per kind of stored part per board
local function buildStoredList(rack)
    -- one line per item + board: the game (and ADS) can keep the same item in several groups
    -- (e.g. unpacked from a pallet / put on by hand), the list shows them as one count
    local list, byKey = {}, {}
    for _, info in ipairs(rack.spec_objectStorage.objectInfos or {}) do
        local first = info.objects[1]
        local a = first ~= nil and first.palletAttributes or nil
        if a ~= nil and (info.numObjects or 0) > 0 then
            local line = {
                xml = a.configFileName, grade = OSE_Catalog.getGrade(a.configurations) or 0, board = first.oseBoard or 1,
                quality = OSE_Catalog.getQuality(a.configFileName, a.configurations, first.oseQuality) or 0,
                label = first.oseLabel or "",
                name = first.oseLabel or OSE_Catalog.describe(a.configFileName, a.configurations),
                count = info.numObjects,
            }
            local key = string.format("%s|%d|%d|%d|%s|%s", string.lower(tostring(line.xml)), line.grade, line.board, line.quality, line.label, line.name)
            local same = byKey[key]
            if same ~= nil then
                same.count = same.count + line.count
            else
                byKey[key] = line
                list[#list + 1] = line
            end
        end
    end
    for _, line in ipairs(list) do
        line.text = string.format("%s  x%d  -  %s", line.name, line.count, OSE_Interact.boardLabel(rack, line.board))
    end
    table.sort(list, function(x, y)
        if x.board ~= y.board then return x.board < y.board end
        return x.text < y.text
    end)
    return list
end

function OSE_Interact.openTakeMenu(rack)
    if rack == nil or rack.isDeleted then return end
    -- Shift+R (setup) also presses R: that press is not a "take a part"
    if OSE_Interact.isSetupKeyDown() then dbg("KEY R ignored: the setup keys are down") return end
    -- carrying a loose object (grease ...): R puts it on the rack
    local mode, carried = OSE_Interact.getPromptMode(rack)
    if mode == "carried" then
        OSE_Interact.requestDepositCarried(rack, carried)
        return
    end
    if mode ~= "take" then dbg("KEY R ignored: prompt mode %s", tostring(mode)) return end
    if rack.updateDirtyObjectStorageObjectInfos ~= nil then rack:updateDirtyObjectStorageObjectInfos() end
    local stored = buildStoredList(rack)
    dbg("KEY R (empty hands): take list with %d line(s)", #stored)
    if #stored == 0 then
        g_currentMission:showBlinkingWarning(txt("ose_takeEmpty"), 2500)
        return
    end
    if OptionDialog == nil or OptionDialog.show == nil then
        dbg("TAKE the game's option dialog is not available")
        return
    end
    local options = {}
    for i, item in ipairs(stored) do options[i] = item.text end
    OptionDialog.show(function(index)
        local item = index ~= nil and stored[index] or nil
        if item == nil or rack.isDeleted then return end
        dbg("TAKE picked '%s'", item.text)
        request(OSE_RackEvent.newWithdraw(rack, item.xml, item.grade, item.board, item.quality, item.label), function()
            return OSE_Interact.withdrawServer(g_localPlayer, rack, item.xml, item.grade, item.board, nil, item.quality, item.label)
        end)
    end, txt("ose_takeText"), txt("ose_takeTitle"), options, 1)
end

---------------------------------------------------------------------------------------------------
-- R with a PART IN THE HAND: put it on the rack.
-- R (and right mouse) is ADS's own "put down" for a held part. Rather than fight ADS for the key, its put-down
-- request is wrapped: inside a rack's standing area a deliberate put-down means "put it on this rack"; anywhere else
-- (and for ADS's automatic put-down when you switch tools or get into a vehicle, which passes a pose) it is ADS's own.

function OSE_Interact.requestDeposit(rack)
    local player = g_localPlayer
    -- remembered for the answer: WHAT was refused, and which boards would take it in another brand
    OSE_Interact.lastDeposit = nil
    local _, held = getHeldPart(player)
    if held ~= nil then
        local info = { name = OSE_Interact.identify(held), hints = {} }
        for board = 1, rack:getOseBoardCount() do
            local wanted, wantedEntry = OSE_Catalog.getOtherBrandWanted(rack:getOseBoardMask(board), held.configFileName,
                held.configurations, OSE_Interact.getQualityOf(held))
            if wanted ~= nil then
                info.hints[#info.hints + 1] = string.format(txt("ose_refusedBrandHint"), board, OSE_Catalog.getQualityName(wanted, wantedEntry))
            end
        end
        OSE_Interact.lastDeposit = info
    end
    dbg("KEY R (part in hand): put it on the rack")
    request(OSE_RackEvent.newDeposit(rack), function() return OSE_Interact.depositServer(player, rack) end)
end

function OSE_Interact.installAdsHooks()
    if OSE_Interact.adsHooked then return true end
    local ads = OSE_Interact.getAds()
    if ads == nil then return false end
    local canisters = ads.ADS_Canisters
    local originalRelease, originalText = canisters.requestRelease, canisters.getPutDownText
    if originalRelease == nil then
        dbg("ADS hooks: ADS_Canisters.requestRelease not found - R cannot put parts on racks")
        OSE_Interact.adsHooked = true
        return false
    end
    canisters.requestRelease = function(handTool, pose, ...)
        if pose == nil and handTool ~= nil and g_localPlayer ~= nil and handTool == getHeldTool(g_localPlayer)
            and (OSE_Placer == nil or OSE_Placer.active == nil) then
            local rack = OSE_Interact.getLocalRack()
            -- only things a rack can hold: a tool in a firm grip (grease gun, wrench ...) is put down as usual
            local _, held = getHeldPart(g_localPlayer)
            if rack ~= nil and held ~= nil and OSE_Catalog.isRackItem(held.configFileName) then
                OSE_Interact.requestDeposit(rack)
                return
            end
        end
        return originalRelease(handTool, pose, ...)
    end
    if originalText ~= nil then
        canisters.getPutDownText = function(handTool, ...)
            if g_localPlayer ~= nil and handTool == getHeldTool(g_localPlayer) and OSE_Interact.getLocalRack() ~= nil then
                local _, held = getHeldPart(g_localPlayer)
                if held ~= nil and OSE_Catalog.isRackItem(held.configFileName) then return txt("ose_depositKey") end
            end
            return originalText(handTool, ...)
        end
    end
    OSE_Interact.adsHooked = true
    dbg("ADS hooks installed: put-down inside a rack's standing area = put on the rack")
    return true
end

---------------------------------------------------------------------------------------------------
-- Shift+R: set up the boards (OSE_SETUP). Read straight from the keyboard, like the snap key: Shift+R is also the
-- plate stand's "remove" key (RRP_REMOVE_STAND, on foot) and the game refuses two on-foot events on one combination.
-- While the player stands at a rack that other event is switched off, so only the rack reacts.

local SUPPRESS_AT_RACK = { "RRP_REMOVE_STAND" }
local suppressed = {}

local function setOthersSuppressed(suppress)
    if suppress then
        for _, actionName in ipairs(SUPPRESS_AT_RACK) do
            local ok, events = pcall(function() return g_inputBinding:getEventsForActionName(actionName) end)
            if ok and type(events) == "table" then
                for _, event in ipairs(events) do
                    if event.isActive and event.id ~= nil then
                        g_inputBinding:setActionEventActive(event.id, false)
                        suppressed[event.id] = true
                        dbg("INPUT switched off '%s' while at a rack", actionName)
                    end
                end
            end
        end
    else
        for id in pairs(suppressed) do
            pcall(function() g_inputBinding:setActionEventActive(id, true) end)
            dbg("INPUT switched a suppressed key back on")
        end
        suppressed = {}
    end
end

local function getSetupKeySets()
    local sets = {}
    pcall(function()
        local action = g_inputBinding.nameActions["OSE_SETUP"]
        if action ~= nil then
            for _, binding in pairs(action:getBindings()) do
                local names = binding.axisNames
                if type(names) == "table" and #names > 0 then
                    local allKeys = true
                    for _, name in ipairs(names) do
                        if type(name) ~= "string" or name:sub(1, 4) ~= "KEY_" or Input[name] == nil then allKeys = false break end
                    end
                    if allKeys then sets[#sets + 1] = names end
                end
            end
        end
    end)
    if #sets == 0 then sets[1] = { "KEY_lshift", "KEY_r" } end
    return sets
end

local function keySetsDown(sets)
    if Input == nil or Input.isKeyPressed == nil then return false end
    for _, names in ipairs(sets) do
        local all = true
        for _, name in ipairs(names) do
            local code = Input[name]
            if code == nil or not Input.isKeyPressed(code) then all = false break end
        end
        if all then return true end
    end
    return false
end

function OSE_Interact.isSetupKeyDown()
    OSE_Interact.setupKeys = OSE_Interact.setupKeys or getSetupKeySets()
    return keySetsDown(OSE_Interact.setupKeys)
end

local function keySetLabel(sets)
    local parts = {}
    for _, name in ipairs(sets[1] or {}) do
        parts[#parts + 1] = (tostring(name):gsub("^KEY_", ""))
    end
    return table.concat(parts, "+")
end

-- every frame while on foot: cheap (one rectangle test per rack every 250 ms, a key read per frame only at a rack)
function OSE_Interact:update(dt)
    if not OSE_Interact.adsHooked and OSE_Interact.getAdsEveryFrame() ~= nil then OSE_Interact.installAdsHooks() end

    OSE_Interact.timer = OSE_Interact.timer + dt
    if OSE_Interact.timer >= CHECK_MS then
        OSE_Interact.timer = 0
        local rack = nil
        if g_inputBinding:getContextName() == PlayerInputComponent.INPUT_CONTEXT_NAME
            and (OSE_Placer == nil or OSE_Placer.active == nil) then
            rack = OSE_Interact.getLocalRack()
        end
        if (rack ~= nil) ~= (OSE_Interact.targetRack ~= nil) then
            setOthersSuppressed(rack ~= nil)
        end
        -- The rack's R prompt must not hang on the game's trigger enter / leave alone (a leave can come while the
        -- player still stands there, and then R did nothing until he walked out and in again): while the player
        -- stands in a rack's area its prompt is kept offered, and taken away when he leaves that area.
        local system = g_currentMission.activatableObjectsSystem
        if system ~= nil then
            local old = OSE_Interact.targetRack
            if old ~= nil and old ~= rack and not old.isDeleted and old.spec_objectStorage ~= nil then
                system:removeActivatable(old.spec_objectStorage.activatable)
            end
            if rack ~= nil and rack.spec_objectStorage ~= nil and rack.spec_objectStorage.activatable ~= nil then
                local activatable = rack.spec_objectStorage.activatable
                if system.objects[activatable] == nil then
                    dbg("PROMPT the rack's R prompt was not offered by the game's trigger: offered now")
                    system:addActivatable(activatable)
                end
                -- diagnosis (logged on change only): what R would do here, and who owns the R prompt
                local mode = OSE_Interact.getPromptMode(rack)
                local held = getHeldTool(g_localPlayer)
                local current = system.currentActivatableObject
                dbgChange("PROMPT", string.format("mode %s, hand tool %s, hands holding %s, R prompt owner: %s",
                    tostring(mode), held ~= nil and tostring(held.configFileName or held.typeName or "yes") or "none",
                    tostring(g_localPlayer.getAreHandsHoldingObject ~= nil and g_localPlayer:getAreHandsHoldingObject()),
                    current == nil and "nobody" or (current == activatable and "this rack"
                        or ("OTHER: '" .. tostring(current.activateText) .. "'"))))
            end
        end
        OSE_Interact.targetRack = rack
        dbgChange("RACK at", rack ~= nil and "standing at a rack" or "not at a rack")
    end

    local rack = OSE_Interact.targetRack
    if rack == nil or rack.isDeleted then
        OSE_Interact.setupKeyDown = false
        return
    end
    if OSE_Interact.setupKeys == nil or OSE_Interact.setupHint == nil then
        -- worked out once (and again after the key bindings were re-registered), not every frame
        OSE_Interact.setupKeys = OSE_Interact.setupKeys or getSetupKeySets()
        OSE_Interact.setupHint = string.format(txt("ose_setupHint"), keySetLabel(OSE_Interact.setupKeys))
    end
    g_currentMission:addExtraPrintText(OSE_Interact.setupHint)
    local down = keySetsDown(OSE_Interact.setupKeys)
    if down and not OSE_Interact.setupKeyDown then
        dbg("KEY %s: set up boards", keySetLabel(OSE_Interact.setupKeys))
        if g_currentMission.accessHandler == nil or g_currentMission.accessHandler:canPlayerAccess(rack) then
            OSE_SetupDialog.show(rack)
        else
            g_currentMission:showBlinkingWarning(txt("ose_depositNoAccess"), 3000)
        end
    end
    OSE_Interact.setupKeyDown = down
end

--- called by the setup screen: ask the server to set a board
function OSE_Interact.requestSetup(rack, board, mask)
    dbg("SETUP ask: board %d -> %s", board, OSE_Catalog.ruleToText(mask))
    request(OSE_RackEvent.newSetup(rack, board, mask), function()
        return OSE_Interact.setupServer(g_localPlayer, rack, board, mask)
    end)
end

--- called by the setup screen: ask the server to show / hide the rack's floor marker
function OSE_Interact.requestMarker(rack, isOn)
    dbg("MARKER ask: %s", isOn and "on" or "off")
    request(OSE_RackEvent.newMarker(rack, isOn), function()
        return OSE_Interact.markerServer(g_localPlayer, rack, isOn)
    end)
end

--- called by the setup screen: ask the server to turn this standing rack into another placer choice
function OSE_Interact.requestLayout(rack, choiceIndex)
    dbg("CHANGE ask: choice %s", tostring(choiceIndex))
    OSE_Interact.layoutAsked = true       -- a refusal puts the screen's choice back (see showResult)
    request(OSE_RackEvent.newLayout(rack, choiceIndex), function()
        return OSE_Interact.layoutServer(g_localPlayer, rack, choiceIndex)
    end)
end

--- called by the setup screen: ask the server to put the parts tub on / take it off the rack
function OSE_Interact.requestTub(rack, isOn)
    dbg("TUB ask: %s", isOn and "on" or "off")
    request(OSE_RackEvent.newTub(rack, isOn), function()
        return OSE_Interact.tubServer(g_localPlayer, rack, isOn)
    end)
end

PlayerInputComponent.registerActionEvents = Utils.appendedFunction(PlayerInputComponent.registerActionEvents, function(self)
    if not self.player.isOwner then return end
    OSE_Interact.setupKeys, OSE_Interact.setupHint = nil, nil
    dbg("INPUT rack keys ready: ADS %s", OSE_Interact.getAds() ~= nil and "found" or "NOT loaded")
    if not OSE_Interact.updating and g_currentMission ~= nil then
        g_currentMission:addUpdateable(OSE_Interact)
        OSE_Interact.updating = true
    end
end)

PlayerInputComponent.unregisterActionEvents = Utils.appendedFunction(PlayerInputComponent.unregisterActionEvents, function(self)
    if not self.player.isOwner then return end
    setOthersSuppressed(false)
    OSE_Interact.targetRack = nil
    if OSE_Interact.updating and g_currentMission ~= nil then
        g_currentMission:removeUpdateable(OSE_Interact)
        OSE_Interact.updating = false
    end
end)
