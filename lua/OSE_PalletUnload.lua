-- Object Storage Extra - a PALLET of parts set down at a rack empties itself onto the rack.
--
-- 2026-11-15: "if I use a forklift to place a pallet of air filters in the trigger area of the rack, can it
-- then add those parts to the selected boards?"
--
-- What happens (server only):
--   * every SCAN_MS the server looks for ADS part pallets (ADS_ConsumablePack items with 2+ parts: air filters,
--     batteries) that stand inside a rack's standing area, are not carried by a mount / strap, and have stopped moving.
--   * while such a pallet stands there, one part every STEP_MS goes from the pallet onto the rack: on the first board
--     (bottom up) that accepts that part - kind, size and brand - and has room, exactly like a part put on by hand.
--   * when no board accepts it or the accepting boards are full, the rest stays on the pallet (it is tried again
--     every RETRY_MS, so freeing a board or changing its setup lets it carry on). The empty pallet stays where it is.
--
-- How a part moves without a hand: the pallet loses one part through ADS's own public function
-- ADS_ConsumablePack.takePartServer (the one its workshop staff uses), and the rack gets a new stored entry with the
-- same xml, size grade and brand. Pallet parts are new, so no per-part state has to be carried over.
-- The single part's real size is read from the pallet's own ADS data (grade size); nothing in ADS is changed.
-- Not handled: canister multi-packs (those are separate loose canisters, not one pallet item).
--
-- Cost: one pass over the vehicle list every SCAN_MS, looking only at items from the ADS objects folder.
OSE_PalletUnload = {}

local dbg = OSE_Debug.log

local SCAN_MS = 1000
local STEP_MS = 400
local RETRY_MS = 5000
local STILL_DISTANCE = 0.03     -- metres a pallet may move between two scans and still count as standing
local MAX_TRIES = 3             -- a refused item is tried this often, then left alone until it is moved
local SHELVING_MARGIN = 0.05    -- this close to the frame still counts as "on the shelving"

OSE_PalletUnload.scanTimer = 0
OSE_PalletUnload.stepTimer = 0
OSE_PalletUnload.tracked = setmetatable({}, { __mode = "k" })   -- [pallet] = { x, y, z, still = bool, rack, blockedUntil }
OSE_PalletUnload.onShelving = setmetatable({}, { __mode = "k" })   -- [item] = { x, y, z, stillScans } loose items lying on a rack's frame / boards

-- A loose item lying ON the shelving (not on the floor in front) is not a drop-in: among the drawn parts it looks
-- stored and nobody finds it (seen with a coolant tub). It is set on the floor in front of that rack, where
-- it is seen - and where it then counts as dropped in.
local function moveToFloorInFront(vehicle, rack, x, y, z)
    local fx, fy, fz = OSE_Registry.getFloorInFront(rack, x, y, z, 0.35)
    if fx == nil then return false end
    local rx, ry, rz = getWorldRotation(vehicle.rootNode)
    local ok, err = pcall(function()
        vehicle:removeFromPhysics()
        vehicle:setAbsolutePosition(fx, fy, fz, rx, ry, rz)
        vehicle:addToPhysics()
    end)
    dbg("SHELVING '%s' was lying on the rack itself: set on the floor in front (%.2f %.2f %.2f)%s",
        OSE_Catalog.describe(vehicle.configFileName, vehicle.configurations), fx, fy, fz, ok and "" or ("  FAILED: " .. tostring(err)))
    return ok
end

-- the ADS pack data of a vehicle (its specialization table), or nil. Found by shape, so no ADS name is hard-wired.
local function getPackSpec(vehicle)
    if vehicle.osePackSpec ~= nil then return vehicle.osePackSpec or nil end
    local found = false
    for key, value in pairs(vehicle) do
        if type(key) == "string" and key:sub(1, 5) == "spec_" and type(value) == "table"
            and value.remainingCount ~= nil and value.grades ~= nil then
            found = value
            break
        end
    end
    vehicle.osePackSpec = found
    return found or nil
end

-- the configuration id that means "1 part" for this item
local function getSingleAmountId(configFileName)
    local storeItem = g_storeManager:getItemByXMLFilename(configFileName)
    local items = storeItem ~= nil and storeItem.configurations ~= nil and storeItem.configurations.multipleItemPurchaseAmount or nil
    for id, item in pairs(items or {}) do
        if tonumber(item.name) == 1 then return id end
    end
    return 1
end

--- put a part on a rack without a live item: a new stored entry (server)
-- the fluid a new tub holds: what its item file gives the chosen brand (fillUnit choice) to start with
local startFillCache = {}
local function getStartFill(xmlFilename, fillUnitConfig)
    local cacheKey = tostring(xmlFilename) .. "#" .. tostring(fillUnitConfig)
    local cached = startFillCache[cacheKey]
    if cached ~= nil then return cached.fillType, cached.fillLevel end
    local result = {}
    local xml = loadXMLFile("oseLooseItem", xmlFilename)
    if xml ~= nil and xml ~= 0 then
        local key = string.format("vehicle.fillUnit.fillUnitConfigurations.fillUnitConfiguration(%d).fillUnits.fillUnit(0)", (fillUnitConfig or 1) - 1)
        local name = getXMLString(xml, key .. "#startFillType")
        local level = getXMLFloat(xml, key .. "#startFillLevel")
        delete(xml)
        local index = name ~= nil and g_fillTypeManager:getFillTypeIndexByName(name) or nil
        if index ~= nil and level ~= nil then result.fillType, result.fillLevel = index, level end
    end
    startFillCache[cacheKey] = result
    dbg("PALLET loose item '%s' brand %s starts with fill type %s, %s l", tostring(xmlFilename), tostring(fillUnitConfig), tostring(result.fillType), tostring(result.fillLevel))
    return result.fillType, result.fillLevel
end

function OSE_PalletUnload.addStoredPart(rack, board, xmlFilename, configurations, farmId, size, fillType, fillLevel)
    local classes = PlaceableObjectStorage.ABSTRACT_OBJECTS_BY_CLASS_NAME
    local palletClass = classes ~= nil and classes.Vehicle or nil
    if palletClass == nil then return false end
    local entry = palletClass.new()
    entry.palletAttributes = {
        ownerFarmId = farmId, configFileName = xmlFilename, isBigBag = false,
        configurations = configurations,
        fillLevel = 0,          -- never nil: see OSE_Rack.addAbstactObjectToObjectStorage
    }
    if fillType ~= nil and fillLevel ~= nil then
        entry.palletAttributes.fillType, entry.palletAttributes.fillLevel = fillType, fillLevel
    end
    entry.oseSize, entry.oseBoard = size, board
    entry.oseLabel = OSE_Catalog.describe(xmlFilename, configurations)
    rack:addAbstactObjectToObjectStorage(entry)
    pcall(function() g_farmManager:updateFarmStats(rack:getOwnerFarmId(), "storedPallets", 1) end)
    rack:setObjectStorageObjectInfosDirty()
    return true
end

-- move one part from the pallet to the rack. @return true when a part moved
local function unloadOne(pallet, spec, rack, ads)
    local storage = rack.spec_objectStorage
    local xml, configs, size
    local looseItem = spec.looseItemFilename
    if looseItem ~= nil then
        -- a pallet of tubs (ADS 0.12): each tub is its own item file, its brand is the "fillUnit" choice of the pallet
        xml = looseItem
        configs = { fillUnit = (pallet.configurations ~= nil and pallet.configurations.fillUnit) or 2 }
        size = OSE_Catalog.getListedSize(xml, configs)
        if size == nil then
            local s = StoreItemUtil.getSizeValues(xml, "vehicle", 0, {})
            size = { width = s.width, height = s.height, length = s.length }
        end
    else
        xml = pallet.configFileName
        configs = {
            design = pallet.configurations ~= nil and pallet.configurations.design or nil,
            design2 = pallet.configurations ~= nil and pallet.configurations.design2 or nil,
            multipleItemPurchaseAmount = getSingleAmountId(xml),
        }
        local grade = configs.design ~= nil and spec.grades[configs.design] or nil
        local gs = grade ~= nil and grade.size or nil
        if type(gs) ~= "table" or gs[1] == nil then
            dbg("PALLET '%s': the size of one part is unknown (grade %s) - not unloading", tostring(xml), tostring(configs.design))
            return false, "unknown size"
        end
        size = { width = gs[1], height = gs[2], length = gs[3] }
    end
    local name = OSE_Catalog.describe(xml, configs)

    if #storage.storedObjects >= storage.capacity then return false, "rack full" end
    local candidate = { oseSize = size, palletAttributes = { configFileName = xml, configurations = configs } }
    local chosen, accepting = nil, 0
    for board = 1, rack:getOseBoardCount() do
        if OSE_Catalog.accepts(rack:getOseBoardMask(board), xml, configs, nil) then
            accepting = accepting + 1
            candidate.oseBoard = board
            if OSE_Rack.hasRoom(rack, board, candidate) then
                chosen = board
                break
            end
        end
    end
    if chosen == nil then
        return false, accepting == 0 and ("no board accepts '" .. name .. "'") or ("boards for '" .. name .. "' are full")
    end

    -- the pallet gives up one item, the rack gains one
    if looseItem ~= nil then
        -- ADS has no public "take one" for tub pallets (takePartServer refuses them), so the count is lowered the
        -- way ADS does it itself after handing a tub to a player: count - 1, refresh the pallet, sync it
        if (spec.remainingCount or 0) <= 0 or spec.extractionPending then return false, "nothing left on the pallet" end
        spec.remainingCount = spec.remainingCount - 1
        if ads.ADS_ConsumablePack.applyConfiguration ~= nil then pcall(ads.ADS_ConsumablePack.applyConfiguration, pallet) end
        if spec.dirtyFlag ~= nil and pallet.raiseDirtyFlags ~= nil then pcall(pallet.raiseDirtyFlags, pallet, spec.dirtyFlag) end
    else
        local state = ads.ADS_ConsumablePack.takePartServer(pallet)
        if state == nil then return false, "ADS did not release a part" end
    end
    local fillType, fillLevel = nil, nil
    if looseItem ~= nil then fillType, fillLevel = getStartFill(xml, configs.fillUnit) end
    if not OSE_PalletUnload.addStoredPart(rack, chosen, xml, configs, pallet:getOwnerFarmId(), size, fillType, fillLevel) then
        return false, "storage entry could not be made"
    end
    dbg("PALLET -> rack: '%s' onto board %d, %d left on the pallet, rack holds %d", name, chosen, spec.remainingCount or -1, #storage.storedObjects)
    return true
end

function OSE_PalletUnload:update(dt)
    if g_server == nil or g_currentMission == nil or OSE_Interact == nil then return end
    if next(OSE_Registry.racks) == nil then return end
    local ads = OSE_Interact.getAdsEveryFrame()
    -- unpacking ADS part pallets needs ADS; taking whole items in does not
    local hasPackApi = ads ~= nil and ads.ADS_ConsumablePack ~= nil and ads.ADS_ConsumablePack.takePartServer ~= nil

    -- 1. which pallets stand at a rack
    OSE_PalletUnload.scanTimer = OSE_PalletUnload.scanTimer + dt
    if OSE_PalletUnload.scanTimer >= SCAN_MS then
        OSE_PalletUnload.scanTimer = 0
        local vehicles = g_currentMission.vehicleSystem ~= nil and g_currentMission.vehicleSystem.vehicles or {}
        local seen, seenOnShelving = {}, {}
        -- items somebody holds right now (bare hands) are never taken in
        local held = {}
        local function noteHeld(player)
            local hands = player ~= nil and player.hands or nil
            local node = hands ~= nil and hands.spec_hands ~= nil and hands.spec_hands.heldItemNode or nil
            if node ~= nil and node ~= 0 then held[node] = true end
        end
        noteHeld(g_localPlayer)
        for _, player in pairs(g_currentMission.connectionsToPlayer or {}) do noteHeld(player) end

        for _, vehicle in ipairs(vehicles) do
            local file = vehicle.configFileName
            if file ~= nil and not vehicle.isDeleted and vehicle.rootNode ~= nil and vehicle.isPallet then
                local x, y, z = getWorldTranslation(vehicle.rootNode)
                local rack = OSE_Registry.getRackAt(x, y, z)
                if vehicle.oseReleasedFrom ~= nil then
                    -- it just came OUT of a storage: it is only taken in again after it has left the area once
                    if rack == nil then
                        vehicle.oseReleasedFrom = nil
                        dbg("DROP-IN '%s' has left the area: it can be stored again", OSE_Catalog.describe(file, vehicle.configurations))
                    end
                    rack = nil
                end
                -- only the FLOOR IN FRONT is the drop area. On the shelving itself: moved out to the front once it lies still
                if rack ~= nil and OSE_Registry.isInBody(rack, x, y, z, SHELVING_MARGIN) then
                    if not held[vehicle.rootNode] and OSE_Catalog.isRackItem(file)
                        and vehicle.dynamicMountObject == nil and vehicle.tensionMountObject == nil
                        and not (ads ~= nil and ads.ADS_Canisters.isParked ~= nil and ads.ADS_Canisters.isParked(vehicle)) then
                        seenOnShelving[vehicle] = true
                        local s = OSE_PalletUnload.onShelving[vehicle]
                        if s == nil then
                            OSE_PalletUnload.onShelving[vehicle] = { x = x, y = y, z = z, stillScans = 0 }
                        elseif MathUtil.vector3Length(x - s.x, y - s.y, z - s.z) <= STILL_DISTANCE then
                            s.stillScans = s.stillScans + 1
                            if s.stillScans >= 2 then
                                moveToFloorInFront(vehicle, rack, x, y, z)
                                OSE_PalletUnload.onShelving[vehicle] = nil
                            end
                        else
                            s.x, s.y, s.z, s.stillScans = x, y, z, 0
                        end
                    end
                    rack = nil
                end
                if rack ~= nil and not held[vehicle.rootNode] and OSE_Catalog.isRackItem(file)
                    and not (ads ~= nil and ads.ADS_Canisters.isParked ~= nil and ads.ADS_Canisters.isParked(vehicle)) then
                    local spec = string.find(file, "FS25_AdvancedDamageSystem", 1, true) ~= nil and getPackSpec(vehicle) or nil
                    local isPackPallet = spec ~= nil and spec.isPallet == true
                    -- a pallet of several ADS parts is UNPACKED part by part; anything else is taken in as it is.
                    -- (an emptied ADS pallet is neither: it is left standing)
                    if (isPackPallet and (spec.remainingCount or 0) > 0 and hasPackApi) or not isPackPallet then
                        seen[vehicle] = true
                        local info = OSE_PalletUnload.tracked[vehicle]
                        if info == nil then
                            info = { x = x, y = y, z = z, still = false, blockedUntil = 0, whole = not isPackPallet }
                            OSE_PalletUnload.tracked[vehicle] = info
                            if isPackPallet then
                                dbg("PALLET at a rack: '%s' with %d part(s)", OSE_Catalog.describe(file, vehicle.configurations), spec.remainingCount)
                            else
                                dbg("DROP-IN at a rack: '%s'", OSE_Interact.identify(vehicle))
                            end
                        else
                            info.still = MathUtil.vector3Length(x - info.x, y - info.y, z - info.z) <= STILL_DISTANCE
                            info.x, info.y, info.z = x, y, z
                            if not info.still and (info.tries or 0) > 0 then
                                -- it was moved: a fresh start (tried again, and told again if it is refused again)
                                if info.gaveUp then dbg("DROP-IN '%s' was moved: trying again", OSE_Catalog.describe(file, vehicle.configurations)) end
                                info.tries, info.gaveUp, info.lastWhy = 0, false, nil
                            end
                        end
                        info.rack = rack
                        info.spec = isPackPallet and spec or nil
                    end
                end
            end
        end
        for vehicle in pairs(OSE_PalletUnload.tracked) do
            if not seen[vehicle] then OSE_PalletUnload.tracked[vehicle] = nil end
        end
        for vehicle in pairs(OSE_PalletUnload.onShelving) do
            if not seenOnShelving[vehicle] then OSE_PalletUnload.onShelving[vehicle] = nil end
        end
    end

    -- 2. one part at a time
    OSE_PalletUnload.stepTimer = OSE_PalletUnload.stepTimer + dt
    if OSE_PalletUnload.stepTimer < STEP_MS then return end
    OSE_PalletUnload.stepTimer = 0
    for pallet, info in pairs(OSE_PalletUnload.tracked) do
        local rack, spec = info.rack, info.spec
        if info.whole then
            -- a single item (tub, grease, spare parts box, barrel pallet ...): taken in as it is, once it lies still
            if not pallet.isDeleted and rack ~= nil and not rack.isDeleted and info.still and not info.gaveUp
                and g_time >= (info.blockedUntil or 0)
                and pallet.dynamicMountObject == nil and pallet.tensionMountObject == nil
                and rack.spec_objectStorage ~= nil and not rack.spec_objectStorage.objectSpawn.isActive then
                local ok, stored, why, code, name = pcall(OSE_Interact.storeStandingItem, rack, pallet)
                if not ok then
                    dbg("DROP-IN: storing failed: %s", tostring(stored))
                    info.blockedUntil = g_time + RETRY_MS * 6
                    info.tries = (info.tries or 0) + 1
                    if info.tries >= MAX_TRIES then info.gaveUp = true end
                elseif not stored then
                    info.tries = (info.tries or 0) + 1
                    if info.lastWhy ~= why then
                        -- told once on screen (to players near the rack) and in the log; again only when the reason changes
                        dbg("DROP-IN refused: %s (try %d of %d)", tostring(why), info.tries, MAX_TRIES)
                        OSE_Interact.notifyRefused(rack, code, name)
                    end
                    info.lastWhy = why
                    info.blockedUntil = g_time + RETRY_MS
                    if info.tries >= MAX_TRIES then
                        info.gaveUp = true
                        dbg("DROP-IN gave up on this item after %d tries: left alone until it is moved", info.tries)
                    end
                else
                    OSE_PalletUnload.tracked[pallet] = nil
                end
            end
            spec = nil
        end
        if hasPackApi and not pallet.isDeleted and rack ~= nil and not rack.isDeleted and spec ~= nil and info.still
            and g_time >= (info.blockedUntil or 0) and (spec.remainingCount or 0) > 0 and not spec.extractionPending
            and pallet.dynamicMountObject == nil and pallet.tensionMountObject == nil
            and rack.spec_objectStorage ~= nil and not rack.spec_objectStorage.objectSpawn.isActive then
            local ok, moved, why = pcall(unloadOne, pallet, spec, rack, ads)
            if not ok then
                dbg("PALLET unload failed: %s", tostring(moved))
                info.blockedUntil = g_time + RETRY_MS * 6
            elseif not moved then
                if info.lastWhy ~= why then dbg("PALLET waiting: %s (trying again every %d s)", tostring(why), RETRY_MS / 1000) end
                info.lastWhy = why
                info.blockedUntil = g_time + RETRY_MS
            else
                info.lastWhy = nil
            end
        end
    end
end

function OSE_PalletUnload:loadMap() end
function OSE_PalletUnload:deleteMap()
    OSE_PalletUnload.tracked = setmetatable({}, { __mode = "k" })
    OSE_PalletUnload.onShelving = setmetatable({}, { __mode = "k" })
end
function OSE_PalletUnload:draw() end
function OSE_PalletUnload:keyEvent() end
function OSE_PalletUnload:mouseEvent() end
addModEventListener(OSE_PalletUnload)
