-- Object Storage Extra - the OIL DRUM STAND (placeable specialization "oseDrumStand").
--
-- A stand with three cradles; each holds ONE 200 l drum of an Advanced Damage System (ADS) service fluid, lying down.
--
-- ADS 0.13 drum model (read in ADS 0.13.6.0, ADS_BarrelPallet.lua / ADS_OilDispenser.lua):
--   * every drum PLACE of a drum pallet is its own 200 l fill unit; a place either has a drum or is vacant
--   * a drum is { present, taped, origin (fill type of the factory paint and label), paint (a bought empty drum) }
--     plus the litres in its fill unit and what was paid for them (ADS_ServiceMaterial, per drum)
--   * an emptied drum STAYS (masking tape "EMPTY") and takes any ADS fluid
--   * one drum without a pallet is a "loose drum": the same kind of vehicle with one place
--   * the oil dispenser trolley carries one drum
-- So a spot of the stand stores exactly that: { fillType, liters, cost, taped, origin, paint } - or nothing.
-- The spot SHOWS the drum with ADS's own drum model, loaded from the ADS mod at run time.
--
-- How drums move (2026-12-22; ADS 0.13 model 2026-12-29):
--   * set a drum pallet / a loose drum down in the marked area in front of the stand, and / or park the trolley there
--   * R at the stand opens the stand's menu: per spot, pick which drum goes on it, or where its drum goes
--   * a drum comes off onto a vacant place of a pallet in front, onto an empty trolley, or onto the floor in front
--     (as an ADS loose drum)
--   * a drum that is poured empty STAYS on its spot as an empty drum, as in ADS
-- The stand never snaps to racks; it is placed with the rack placer (OSE_Registry kind "drumStand").
--
-- Only ADS's public functions are CALLED; nothing of ADS is changed.
-- Server decides everything (OSE_DrumStand.addServer / takeServer / fillTubServer); OSE_DrumStandEvent carries asks
-- and results.
OSE_DrumStand = {}

local MOD_NAME = g_currentModName
OSE_DrumStand.SPEC_NAME = "spec_" .. tostring(MOD_NAME) .. ".oseDrumStand"
OSE_DrumStand.NUM_SLOTS = 3
OSE_DrumStand.ADS_MOD = "FS25_AdvancedDamageSystem"
OSE_DrumStand.DRUM_I3D = "objects/oilBarrel/oilBarrelDrum.i3d"   -- inside the ADS mod
OSE_DrumStand.LITERS_PER_DRUM = 200
OSE_DrumStand.EMPTY_LITERS = 0.01        -- a drum with no more than this is empty (ADS's figure)
OSE_DrumStand.AREA_MARGIN = 0.75         -- a pallet / trolley may stand this far outside the marked area
OSE_DrumStand.NEAR_RANGE = 4.5           -- a drum pallet / single drum / trolley this close to the stand can give a drum
OSE_DrumStand.FLOOR_RANGE = 3.0          -- a drum is set on the floor at most this far from the middle of the marked area
OSE_DrumStand.DRUM_RADIUS = 0.31         -- of a standing 200 l drum
OSE_DrumStand.FLOOR_Z = 1.86             -- stand-local: the middle of the marked area (where a drum is set on the floor)

local function dbg(...)
    if OSE_Debug ~= nil then OSE_Debug.log(...) end
end

function OSE_DrumStand.prerequisitesPresent(specializations)
    return true
end

function OSE_DrumStand.registerFunctions(placeableType)
    SpecializationUtil.registerFunction(placeableType, "getOseDrumSlot", OSE_DrumStand.getOseDrumSlot)
    SpecializationUtil.registerFunction(placeableType, "setOseDrumSlot", OSE_DrumStand.setOseDrumSlot)
    SpecializationUtil.registerFunction(placeableType, "getOseDrumCount", OSE_DrumStand.getOseDrumCount)
end

function OSE_DrumStand.registerEventListeners(placeableType)
    SpecializationUtil.registerEventListener(placeableType, "onLoad", OSE_DrumStand)
    SpecializationUtil.registerEventListener(placeableType, "onDelete", OSE_DrumStand)
    SpecializationUtil.registerEventListener(placeableType, "onReadStream", OSE_DrumStand)
    SpecializationUtil.registerEventListener(placeableType, "onWriteStream", OSE_DrumStand)
end

function OSE_DrumStand.registerSavegameXMLPaths(schema, basePath)
    schema:register(XMLValueType.INT, basePath .. ".slot(?)#index", "Spot on the stand (1 = left, seen from the front)")
    schema:register(XMLValueType.STRING, basePath .. ".slot(?)#fillType", "Fluid in the drum on this spot (fill type name; none = an empty drum)")
    schema:register(XMLValueType.FLOAT, basePath .. ".slot(?)#liters", "Litres in the drum")
    schema:register(XMLValueType.FLOAT, basePath .. ".slot(?)#cost", "What was paid for those litres (ADS keeps this per drum)")
    schema:register(XMLValueType.BOOL, basePath .. ".slot(?)#taped", "Drum has a handwritten contents label (ADS)")
    schema:register(XMLValueType.STRING, basePath .. ".slot(?)#origin", "Fluid of the drum's factory paint and label (fill type name)")
    schema:register(XMLValueType.INT, basePath .. ".slot(?)#paint", "Paint number of a drum that was bought empty (ADS)")
end

---------------------------------------------------------------------------------------------------
-- nodes

local function findByName(node, name)
    if getName(node) == name then return node end
    for i = 0, getNumOfChildren(node) - 1 do
        local found = findByName(getChildAt(node, i), name)
        if found ~= nil then return found end
    end
    return nil
end

function OSE_DrumStand:onLoad(savegame)
    local spec = self[OSE_DrumStand.SPEC_NAME]
    if spec == nil then
        Logging.error("[OSE] drum stand specialization table '%s' is missing", OSE_DrumStand.SPEC_NAME)
        return
    end
    spec.slots = {}             -- [spot] = { fillType = name or nil, liters =, cost =, taped =, origin = name or nil, paint = } ; nil = no drum
    spec.drumNodes, spec.drumCols, spec.drumVisuals, spec.colOn = {}, {}, {}, {}
    spec.tapes = {}             -- [spot] = ADS's own state table for the drum's masking tape
    spec.sharedIds = {}
    local missing = {}
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        spec.drumNodes[i] = findByName(self.rootNode, string.format("drum%02d", i))
        spec.drumCols[i] = findByName(self.rootNode, string.format("drumStand_colDrum%02d", i))
        if spec.drumNodes[i] == nil then missing[#missing + 1] = string.format("drum%02d", i) end
        -- a drum's collision is only solid while its spot holds a drum. Switched between STATIC and NONE, never
        -- unlinked (the same way as the racks' board collisions: no "Static actor moved" in the log).
        if spec.drumCols[i] ~= nil then
            setRigidBodyType(spec.drumCols[i], RigidBodyType.NONE)
            spec.colOn[i] = false
        end
    end
    if #missing > 0 then
        Logging.warning("[OSE] drum stand: node(s) %s not found in the i3d - those spots show no drum", table.concat(missing, ", "))
    end
    dbg("DRUMSTAND onLoad: %d spot node(s), %d drum collision(s)", OSE_DrumStand.NUM_SLOTS - #missing, #spec.drumCols)
end

function OSE_DrumStand:onDelete()
    local spec = self[OSE_DrumStand.SPEC_NAME]
    if spec == nil or spec.sharedIds == nil then return end
    for _, id in ipairs(spec.sharedIds) do
        if g_i3DManager ~= nil and g_i3DManager.releaseSharedI3DFile ~= nil then
            pcall(g_i3DManager.releaseSharedI3DFile, g_i3DManager, id)
        end
    end
    spec.sharedIds = {}
end

---------------------------------------------------------------------------------------------------
-- ADS

function OSE_DrumStand.getAds()
    return OSE_Interact ~= nil and OSE_Interact.getAds() or nil
end

local function getBarrels()
    local ads = OSE_DrumStand.getAds()
    return ads ~= nil and ads.ADS_OilBarrels or nil
end

local function getPallets()
    local ads = OSE_DrumStand.getAds()
    return ads ~= nil and ads.ADS_BarrelPallet or nil
end

local function getMaterial()
    local ads = OSE_DrumStand.getAds()
    return ads ~= nil and ads.ADS_ServiceMaterial or nil
end

local function getCanisters()
    local ads = OSE_DrumStand.getAds()
    return ads ~= nil and ads.ADS_Canisters or nil
end

--- true when the loaded ADS has the drum model this stand is written for (0.13: one fill unit per drum place)
function OSE_DrumStand.hasDrumModel()
    local barrels, pallets = getBarrels(), getPallets()
    return barrels ~= nil and pallets ~= nil and pallets.getDrums ~= nil and pallets.setDrum ~= nil
        and pallets.copyDrum ~= nil and pallets.assignDrum ~= nil and pallets.loadLooseDrum ~= nil
end

local function fillTypeIndexOf(name)
    return name ~= nil and g_fillTypeManager:getFillTypeIndexByName(name) or nil
end

local function fillTypeNameOf(index)
    return index ~= nil and index ~= FillType.UNKNOWN and g_fillTypeManager:getFillTypeNameByIndex(index) or nil
end

-- this spot's own copy of ADS's drum model (all paints and labels, all hidden), lying in the cradle
local function loadDrumVisual(self, spec, index)
    local parent = spec.drumNodes[index]
    if parent == nil then return nil end
    local dir = g_modNameToDirectory ~= nil and g_modNameToDirectory[OSE_DrumStand.ADS_MOD] or nil
    if dir == nil then
        dbg("DRUMSTAND no ADS mod directory: the drum cannot be shown")
        return nil
    end
    local filename = dir .. OSE_DrumStand.DRUM_I3D
    if not fileExists(filename) then
        dbg("DRUMSTAND ADS drum model not found at %s", filename)
        return nil
    end
    local root, sharedId = g_i3DManager:loadSharedI3DFile(filename, false, false)
    if root == nil or root == 0 then
        dbg("DRUMSTAND could not load %s", filename)
        return nil
    end
    if sharedId ~= nil then spec.sharedIds[#spec.sharedIds + 1] = sharedId end
    local labels = getNumOfChildren(root) > 0 and getChildAt(root, 0) or nil
    if labels == nil then
        delete(root)
        return nil
    end
    unlink(labels)
    delete(root)
    link(parent, labels)
    setTranslation(labels, 0, 0, 0)
    -- The spot node (drum01..03) alone says how the drum lies: they were set in GIANTS Editor on 2026-12-22
    -- (rotation 80 0 -180 = lying, 10 degrees nose-down, label side turned to the front). No turn is added here.
    setRotation(labels, 0, 0, 0)
    for i = 0, getNumOfChildren(labels) - 1 do setVisibility(getChildAt(labels, i), false) end
    return labels
end

-- paint, printed label and masking tape of the spot's drum: all drawn by ADS's own functions
local function showDrumLook(spec, index, visual, slot)
    local barrels, pallets = getBarrels(), getPallets()
    if barrels == nil or barrels.setLabels == nil then return end
    local origin = fillTypeIndexOf(slot.origin)
    local shown = false
    if slot.paint ~= nil and pallets ~= nil and pallets.showDrum ~= nil then
        shown = pcall(pallets.showDrum, visual, { present = true, origin = origin, paint = slot.paint }, true, true)
    else
        local key = origin ~= nil and barrels.getLabelKey ~= nil and barrels.getLabelKey(origin) or nil
        if key ~= nil then shown = pcall(barrels.setLabels, visual, key, true) end
    end
    if not shown then
        pcall(barrels.setLabels, visual, nil, true, "motor_oil")     -- a drum ADS has no label for: a plain drum
    end
    if barrels.setTape ~= nil then
        spec.tapes[index] = spec.tapes[index] or {}
        local ok, err = pcall(barrels.setTape, spec.tapes[index], visual, slot.taped == true, fillTypeIndexOf(slot.fillType), false)
        if not ok then dbg("DRUMSTAND spot %d: ADS tape could not be shown: %s", index, tostring(err)) end
    end
end

local function refreshSlot(self, spec, index)
    local slot = spec.slots[index]
    local has = slot ~= nil
    if has and spec.drumVisuals[index] == nil then
        spec.drumVisuals[index] = loadDrumVisual(self, spec, index) or false
    end
    local visual = spec.drumVisuals[index]
    if visual and entityExists(visual) then
        setVisibility(visual, has)
        if has then showDrumLook(spec, index, visual, slot) end
    end
    local col = spec.drumCols[index]
    if col ~= nil and entityExists(col) and spec.colOn[index] ~= has then
        setRigidBodyType(col, has and RigidBodyType.STATIC or RigidBodyType.NONE)
        spec.colOn[index] = has
    end
end

---------------------------------------------------------------------------------------------------
-- spots

--- a drum for a spot. liters at or below EMPTY_LITERS = an empty drum (no fluid, masking tape as in ADS).
function OSE_DrumStand.newSlot(fillTypeName, liters, cost, taped, originName, paint)
    liters = liters or 0
    local slot = { fillType = fillTypeName, liters = liters, cost = cost or 0, taped = taped == true, origin = originName, paint = paint }
    if liters <= OSE_DrumStand.EMPTY_LITERS or fillTypeName == nil or fillTypeName == "" then
        slot.fillType, slot.liters, slot.cost, slot.taped = nil, 0, 0, true
    elseif slot.paint ~= nil or slot.origin ~= slot.fillType then
        slot.taped = true                                    -- ADS: other contents than the printed label = taped
    end
    return slot
end

function OSE_DrumStand.isEmptyDrum(slot)
    return slot ~= nil and (slot.fillType == nil or (slot.liters or 0) <= OSE_DrumStand.EMPTY_LITERS)
end

--- @return the spot's drum { fillType = name or nil, liters, cost, taped, origin, paint } or nil when no drum is on it
function OSE_DrumStand:getOseDrumSlot(index)
    local spec = self[OSE_DrumStand.SPEC_NAME]
    return spec ~= nil and spec.slots ~= nil and spec.slots[index] or nil
end

--- drums on the stand, empty drums included
function OSE_DrumStand:getOseDrumCount()
    local spec = self[OSE_DrumStand.SPEC_NAME]
    local n = 0
    if spec ~= nil and spec.slots ~= nil then
        for i = 1, OSE_DrumStand.NUM_SLOTS do
            if spec.slots[i] ~= nil then n = n + 1 end
        end
    end
    return n
end

--- set a spot (slot nil = no drum). Callers do the checks and the syncing; this only sets and shows it.
function OSE_DrumStand:setOseDrumSlot(index, slot)
    local spec = self[OSE_DrumStand.SPEC_NAME]
    if spec == nil or spec.slots == nil or index == nil or index < 1 or index > OSE_DrumStand.NUM_SLOTS then return false end
    if slot ~= nil and type(slot) ~= "table" then
        dbg("DRUMSTAND setOseDrumSlot: spot %s was given a %s instead of a drum", tostring(index), type(slot))
        return false
    end
    spec.slots[index] = slot
    refreshSlot(self, spec, index)
    dbg("DRUMSTAND spot %d -> %s", index, slot == nil and "no drum"
        or (OSE_DrumStand.isEmptyDrum(slot) and "an empty drum" or string.format("%s %.1f l", tostring(slot.fillType), slot.liters)))
    return true
end

---------------------------------------------------------------------------------------------------
-- save / load / sync

function OSE_DrumStand:saveToXMLFile(xmlFile, key, usedModNames)
    local spec = self[OSE_DrumStand.SPEC_NAME]
    if spec == nil or spec.slots == nil then return end
    local n = 0
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        local slot = spec.slots[i]
        if slot ~= nil then
            local slotKey = string.format("%s.slot(%d)", key, n)
            xmlFile:setValue(slotKey .. "#index", i)
            if slot.fillType ~= nil then xmlFile:setValue(slotKey .. "#fillType", slot.fillType) end
            xmlFile:setValue(slotKey .. "#liters", slot.liters or 0)
            xmlFile:setValue(slotKey .. "#cost", slot.cost or 0)
            xmlFile:setValue(slotKey .. "#taped", slot.taped == true)
            if slot.origin ~= nil then xmlFile:setValue(slotKey .. "#origin", slot.origin) end
            if slot.paint ~= nil then xmlFile:setValue(slotKey .. "#paint", slot.paint) end
            n = n + 1
        end
    end
end

function OSE_DrumStand:loadFromXMLFile(xmlFile, key)
    local n = 0
    while n < 16 do
        local slotKey = string.format("%s.slot(%d)", key, n)
        local index = xmlFile:getValue(slotKey .. "#index")
        if index == nil then break end
        local fillType = xmlFile:getValue(slotKey .. "#fillType")
        local origin = xmlFile:getValue(slotKey .. "#origin")
        local paint = xmlFile:getValue(slotKey .. "#paint")
        local taped = xmlFile:getValue(slotKey .. "#taped")
        if fillType ~= nil and fillTypeIndexOf(fillType) == nil then
            -- a fluid that no longer exists (ADS removed): nothing is shown on the spot
            dbg("DRUMSTAND load: spot %s has unknown fluid '%s', left without a drum", tostring(index), tostring(fillType))
        else
            if origin ~= nil and fillTypeIndexOf(origin) == nil then origin = nil end
            -- a save from before ADS 0.13 has only fluid + litres: that was a factory drum of that fluid
            if origin == nil and paint == nil then origin = fillType end
            local liters = xmlFile:getValue(slotKey .. "#liters", fillType ~= nil and OSE_DrumStand.LITERS_PER_DRUM or 0)
            self:setOseDrumSlot(index, OSE_DrumStand.newSlot(fillType, liters, xmlFile:getValue(slotKey .. "#cost", 0), taped, origin, paint))
        end
        n = n + 1
    end
    return true
end

function OSE_DrumStand.writeSlot(streamId, slot)
    if streamWriteBool(streamId, slot ~= nil) then
        local fillTypeIndex = fillTypeIndexOf(slot.fillType)
        if streamWriteBool(streamId, fillTypeIndex ~= nil and (slot.liters or 0) > OSE_DrumStand.EMPTY_LITERS) then
            streamWriteUIntN(streamId, fillTypeIndex, FillTypeManager.SEND_NUM_BITS)
            streamWriteFloat32(streamId, slot.liters)
        end
        streamWriteBool(streamId, slot.taped == true)
        local origin = fillTypeIndexOf(slot.origin)
        if streamWriteBool(streamId, origin ~= nil) then
            streamWriteUIntN(streamId, origin, FillTypeManager.SEND_NUM_BITS)
        end
        if streamWriteBool(streamId, slot.paint ~= nil) then
            streamWriteUInt8(streamId, math.max(0, math.min(255, slot.paint or 0)))
        end
    end
end

--- @return the drum (a slot table, cost unknown on clients = 0) or nil when the spot has no drum
function OSE_DrumStand.readSlot(streamId)
    if not streamReadBool(streamId) then return nil end
    local fillType, liters = nil, 0
    if streamReadBool(streamId) then
        fillType = fillTypeNameOf(streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS))
        liters = streamReadFloat32(streamId)
    end
    local taped = streamReadBool(streamId)
    local origin, paint = nil, nil
    if streamReadBool(streamId) then origin = fillTypeNameOf(streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS)) end
    if streamReadBool(streamId) then paint = streamReadUInt8(streamId) end
    return OSE_DrumStand.newSlot(fillType, liters, 0, taped, origin, paint)
end

function OSE_DrumStand:onWriteStream(streamId, connection)
    local spec = self[OSE_DrumStand.SPEC_NAME]
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        OSE_DrumStand.writeSlot(streamId, spec ~= nil and spec.slots ~= nil and spec.slots[i] or nil)
    end
end

function OSE_DrumStand:onReadStream(streamId, connection)
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        self:setOseDrumSlot(i, OSE_DrumStand.readSlot(streamId))
    end
end

---------------------------------------------------------------------------------------------------
-- drum pallets, loose drums and the trolley (works the same on the server and on clients: ADS syncs the drums and
-- the game syncs the fill levels)

--- what a vehicle is to the stand, or nil for anything that is not an ADS drum pallet / loose drum / trolley:
-- { vehicle, kind = "pallet" | "loose" | "trolley",
--   drums  = { { place =, liters =, fillTypeIndex = (nil: empty drum), movable = } ... }   drums standing on it
--   vacant = { place, ... } }                                                               places without a drum
function OSE_DrumStand.describe(vehicle)
    local barrels, pallets, canisters = getBarrels(), getPallets(), getCanisters()
    if not OSE_DrumStand.hasDrumModel() or vehicle == nil or vehicle.isDeleted or vehicle.isDeleting
        or vehicle.markedForDeletion or vehicle.getFillUnitFillLevel == nil then
        return nil
    end
    -- carried in a player's hands (a loose drum in the firm grip): not standing in front
    if canisters ~= nil and canisters.isParked ~= nil and canisters.isParked(vehicle) then return nil end
    local c = { vehicle = vehicle, drums = {}, vacant = {} }
    local palletSpec = barrels.PALLET_SPEC ~= nil and vehicle[barrels.PALLET_SPEC] or nil
    local trolleySpec = barrels.DISPENSER_SPEC ~= nil and vehicle[barrels.DISPENSER_SPEC] or nil
    if palletSpec ~= nil then
        local drums = pallets.getDrums(vehicle)
        if drums == nil then return nil end                  -- ADS's used fluid pallets: one shared tank, no single drums
        c.kind = (pallets.isLooseDrum ~= nil and pallets.isLooseDrum(vehicle)) and "loose" or "pallet"
        for place, drum in ipairs(drums) do
            if drum.present then
                local liters = vehicle:getFillUnitFillLevel(place) or 0
                local hasPump = pallets.hasPump ~= nil and pallets.hasPump(vehicle, place)
                local barrel = palletSpec.barrels ~= nil and palletSpec.barrels[place] or nil
                c.drums[#c.drums + 1] = {
                    place = place, liters = liters,
                    fillTypeIndex = liters > OSE_DrumStand.EMPTY_LITERS and vehicle:getFillUnitFillType(place) or nil,
                    movable = not drum.isBeingTaken and not hasPump,
                    node = barrel ~= nil and barrel.node or nil,      -- where this drum stands (ADS's own node)
                }
            else
                c.vacant[#c.vacant + 1] = place
            end
        end
    elseif trolleySpec ~= nil and trolleySpec.drum ~= nil then
        c.kind = "trolley"
        local unit = trolleySpec.fillUnitIndex or 1
        if trolleySpec.drum.present then
            local liters = vehicle:getFillUnitFillLevel(unit) or 0
            c.drums[1] = {
                place = 1, liters = liters,
                fillTypeIndex = liters > OSE_DrumStand.EMPTY_LITERS and vehicle:getFillUnitFillType(unit) or nil,
                movable = not trolleySpec.isUnloading,
            }
        elseif not trolleySpec.isUnloading then
            c.vacant[1] = 1
        end
    else
        return nil
    end
    return c
end

--- the drum standing on this place of a described pallet / trolley, or nil
function OSE_DrumStand.getDrumAt(c, place)
    for _, drum in ipairs(c ~= nil and c.drums or {}) do
        if drum.place == place then return drum end
    end
    return nil
end

-- the fill unit a place of this pallet / trolley keeps its litres in
local function unitOf(c, place)
    if c.kind == "trolley" then
        local barrels = getBarrels()
        local trolleySpec = c.vehicle[barrels.DISPENSER_SPEC]
        return trolleySpec ~= nil and trolleySpec.fillUnitIndex or 1
    end
    return place
end

--- can the drum of a spot go onto this vacant place? (a filled drum only where the place takes its fluid)
function OSE_DrumStand.canPlaceOn(c, place, slot)
    if c == nil or slot == nil or place == nil then return false end
    local isVacant = false
    for _, vacant in ipairs(c.vacant) do
        if vacant == place then isVacant = true break end
    end
    if not isVacant then return false end
    if OSE_DrumStand.isEmptyDrum(slot) then return true end
    local fillTypeIndex = fillTypeIndexOf(slot.fillType)
    return fillTypeIndex ~= nil and c.vehicle:getFillUnitSupportsFillType(unitOf(c, place), fillTypeIndex) == true
end

local function rootPosition(vehicle)
    local node = vehicle.rootNode or (vehicle.components ~= nil and vehicle.components[1] ~= nil and vehicle.components[1].node) or nil
    if node == nil or node == 0 or not entityExists(node) then return nil end
    return getWorldTranslation(node)
end

function OSE_DrumStand.isInArea(stand, vehicle)
    local x, y, z = rootPosition(vehicle)
    if x == nil then return false end
    return OSE_Registry.isAtRack(stand, x, y, z, OSE_DrumStand.AREA_MARGIN) and not OSE_Registry.isInBody(stand, x, y, z, 0)
end

--- is this pallet / single drum / trolley close enough to the stand to give or take a drum? (anywhere around it,
-- on the same floor; the marked area is no longer needed for that)
function OSE_DrumStand.isNear(stand, vehicle)
    local x, y, z = rootPosition(vehicle)
    if x == nil or stand == nil or stand.rootNode == nil or not entityExists(stand.rootNode) then return false end
    local sx, sy, sz = getWorldTranslation(stand.rootNode)
    return MathUtil.vector2Length(x - sx, z - sz) <= OSE_DrumStand.NEAR_RANGE and math.abs(y - sy) < 1.5
end

--- where a described drum stands in the world (its own node on a pallet, else the vehicle)
function OSE_DrumStand.getDrumPosition(c, drum)
    if drum ~= nil and drum.node ~= nil and drum.node ~= 0 and entityExists(drum.node) then
        return getWorldTranslation(drum.node)
    end
    return rootPosition(c.vehicle)
end

--- the drum near the stand that can be moved and stands closest to a point (the player). @return c, drum or nil
function OSE_DrumStand.findNearestDrum(stand, x, y, z)
    local best, bestDrum, bestDistance = nil, nil, nil
    for _, c in ipairs(OSE_DrumStand.findContainers(stand)) do
        for _, drum in ipairs(c.drums) do
            if drum.movable then
                local dx, _, dz = OSE_DrumStand.getDrumPosition(c, drum)
                if dx ~= nil then
                    local distance = MathUtil.vector2Length(dx - x, dz - z)
                    if bestDistance == nil or distance < bestDistance then best, bestDrum, bestDistance = c, drum, distance end
                end
            end
        end
    end
    return best, bestDrum
end

---------------------------------------------------------------------------------------------------
-- a place on the FLOOR for a drum taken off the stand (the player points at it, see OSE_DrumStandUI). The same
-- check runs on the client (green / red outline) and on the server (before the drum is set down).

local floorHit = {}
function OSE_DrumStand.floorRayCallback(_, hitId, x, y, z)
    floorHit.id, floorHit.y = hitId, y
end

-- Only THINGS count in the box test: vehicles, pallets, drums, other placeables (whatever the game knows as an
-- object). Floors, buildings and map shapes are left to the rays: in the first game test (2026-12-29) every spot
-- on a shed floor came back as taken by the box test.
local blockCount, blockName, blockIgnore = 0, nil, nil
function OSE_DrumStand.blockCallback(_, nodeId)
    if nodeId == nil or nodeId == 0 or nodeId == g_terrainNode or not entityExists(nodeId) then return true end
    local mission = g_currentMission
    local object = mission ~= nil and ((mission.getNodeObject ~= nil and mission:getNodeObject(nodeId))
        or (mission.nodeToObject ~= nil and mission.nodeToObject[nodeId])) or nil
    if object ~= nil and object ~= blockIgnore then
        blockCount = blockCount + 1
        blockName = blockName or getName(nodeId)
    end
    return true
end

local wallHit = {}
function OSE_DrumStand.wallRayCallback(_, hitId)
    wallHit.id = hitId
end

--- @return the floor height at x z when a drum can stand there, else nil and why:
-- "range" (too far from the stand), "stand" (inside the stand), "floor" (no level floor there), "blocked"
function OSE_DrumStand.getFloorSpot(stand, x, z)
    if stand == nil or stand.rootNode == nil or not entityExists(stand.rootNode) or x == nil or z == nil then return nil, "range" end
    local _, sy, _ = getWorldTranslation(stand.rootNode)
    local lx, _, lz = worldToLocal(stand.rootNode, x, sy, z)
    if MathUtil.vector2Length(lx, lz - OSE_DrumStand.FLOOR_Z) > OSE_DrumStand.FLOOR_RANGE + 0.01 then return nil, "range" end
    local radius = OSE_DrumStand.DRUM_RADIUS
    if OSE_Registry.isInBody(stand, x, sy, z, radius + 0.05) then return nil, "stand" end
    local floorMask = CollisionFlag.TERRAIN + CollisionFlag.TERRAIN_DELTA + CollisionFlag.STATIC_OBJECT
        + CollisionFlag.BUILDING + CollisionFlag.ROAD
    floorHit.id, floorHit.y = nil, nil
    raycastClosest(x, sy + 1.0, z, 0, -1, 0, 2.0, "floorRayCallback", OSE_DrumStand, floorMask)
    if floorHit.id == nil or floorHit.y == nil or math.abs(floorHit.y - sy) > 0.35 then return nil, "floor" end
    local y = floorHit.y
    -- anything standing where the drum would stand: buildings, vehicles, pallets, other drums (not the floor itself)
    local blockMask = CollisionFlag.STATIC_OBJECT + CollisionFlag.BUILDING + CollisionFlag.VEHICLE + (CollisionFlag.DYNAMIC_OBJECT or 0)
    blockCount, blockName, blockIgnore = 0, nil, stand
    local ok, err = pcall(overlapBox, x, y + 0.55, z, 0, 0, 0, radius, 0.4, radius, "blockCallback", OSE_DrumStand, blockMask, true, true, true)
    blockIgnore = nil
    if not ok then
        if OSE_Debug ~= nil then OSE_Debug.change("DRUMSTAND overlap", "DRUMSTAND floor check: overlap test failed (%s) - spot taken as free", tostring(err)) end
    elseif blockCount > 0 then
        return nil, "blocked by " .. tostring(blockName)
    end
    -- walls and posts: eight short rays from the middle of the drum outwards, at two heights
    local wallMask = CollisionFlag.STATIC_OBJECT + CollisionFlag.BUILDING
    for _, height in ipairs({ 0.3, 0.8 }) do
        for i = 0, 7 do
            local a = i * math.pi * 0.25
            wallHit.id = nil
            raycastClosest(x, y + height, z, math.sin(a), 0, math.cos(a), radius, "wallRayCallback", OSE_DrumStand, wallMask)
            if wallHit.id ~= nil and wallHit.id ~= 0 then
                return nil, "wall " .. (entityExists(wallHit.id) and tostring(getName(wallHit.id)) or "?")
            end
        end
    end
    return y, nil
end

--- every drum pallet, loose drum and trolley of the stand's farm standing near the stand, nearest first
function OSE_DrumStand.findContainers(stand)
    local list = {}
    local barrels = getBarrels()
    if barrels == nil or stand == nil or stand.rootNode == nil then return list end
    local sx, _, sz = getWorldTranslation(stand.rootNode)
    for _, registry in ipairs({ barrels.pallets or {}, barrels.dispensers or {} }) do
        for vehicle in pairs(registry) do
            -- ADS keeps packs, pans and canisters in the same list: only vehicles in the area are looked at closer
            if vehicle.getOwnerFarmId ~= nil and vehicle:getOwnerFarmId() == stand:getOwnerFarmId() and OSE_DrumStand.isNear(stand, vehicle) then
                local c = OSE_DrumStand.describe(vehicle)
                if c ~= nil then
                    local x, _, z = rootPosition(vehicle)
                    c.distance = MathUtil.vector2Length(x - sx, z - sz)
                    list[#list + 1] = c
                end
            end
        end
    end
    table.sort(list, function(a, b) return a.distance < b.distance end)
    return list
end

---------------------------------------------------------------------------------------------------
-- server

-- @return nil when the request may go on, else the text key of the reason
local function checkRequest(player, stand, index)
    if g_server == nil or player == nil or stand == nil or stand.isDeleted or stand[OSE_DrumStand.SPEC_NAME] == nil
        or index == nil or index < 1 or index > OSE_DrumStand.NUM_SLOTS then
        dbg("DRUMSTAND server: bad request (player %s, stand %s, spot %s)", tostring(player), tostring(stand), tostring(index))
        return "ose_drumFailed"
    end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canFarmAccess(player.farmId, stand) then
        return "ose_drumNoAccess"
    end
    local px, py, pz = getWorldTranslation(player.rootNode)
    if not OSE_Registry.isAtRack(stand, px, py, pz, 1.5) then
        dbg("DRUMSTAND server: the player is not standing at this stand")
        return "ose_drumFailed"
    end
    return nil
end

local function checkVehicle(stand, vehicle)
    if not OSE_DrumStand.hasDrumModel() then return nil, "ose_drumOldAds" end
    local c = OSE_DrumStand.describe(vehicle)
    if c == nil then return nil, "ose_drumGone" end
    if vehicle:getOwnerFarmId() ~= stand:getOwnerFarmId() then return nil, "ose_drumNoAccess" end
    if not OSE_DrumStand.isNear(stand, vehicle) then return nil, "ose_drumNotInArea" end
    return c, nil
end

local function getCost(vehicle, place)
    local material = getMaterial()
    local cost = 0
    if material ~= nil and material.getCost ~= nil then
        pcall(function() cost = material.getCost(vehicle, place) or 0 end)
    end
    return cost
end

local function setCost(vehicle, cost, place)
    local material = getMaterial()
    if material ~= nil and material.setCost ~= nil then
        pcall(material.setCost, vehicle, cost or 0, place)
    end
end

-- put / remove the drum itself (not its litres) on a place: ADS's own functions
local function setDrumOn(c, place, look)
    local barrels, pallets = getBarrels(), getPallets()
    local vehicle = c.vehicle
    if c.kind == "trolley" then
        local trolleySpec = vehicle[barrels.DISPENSER_SPEC]
        pallets.assignDrum(trolleySpec.drum, look)
        if trolleySpec.dirtyFlag ~= nil then vehicle:raiseDirtyFlags(trolleySpec.dirtyFlag) end
        local ads = OSE_DrumStand.getAds()
        if ads.ADS_OilDispenser ~= nil and ads.ADS_OilDispenser.updateBarrel ~= nil then ads.ADS_OilDispenser.updateBarrel(vehicle) end
    else
        pallets.setDrum(vehicle, place, look)
    end
end

--- server: lift the drum off this place. @return the drum as a slot, or nil + the text key of the reason
local function takeDrumOff(c, place)
    local barrels, pallets = getBarrels(), getPallets()
    local vehicle = c.vehicle
    local seen = OSE_DrumStand.getDrumAt(c, place)
    if seen == nil then return nil, "ose_drumGone" end
    if not seen.movable then return nil, "ose_drumHasPump" end
    local unit = unitOf(c, place)
    local source = c.kind == "trolley" and vehicle[barrels.DISPENSER_SPEC].drum or pallets.getDrums(vehicle)[place]
    local look = pallets.copyDrum(source)                    -- { taped, origin, paint }: copied before the litres go
    if look == nil then return nil, "ose_drumGone" end
    local costPlace = c.kind ~= "trolley" and place or nil
    local liters = vehicle:getFillUnitFillLevel(unit) or 0
    local fillTypeIndex = vehicle:getFillUnitFillType(unit)
    local cost = getCost(vehicle, costPlace)
    local farmId = vehicle:getOwnerFarmId()
    if liters > OSE_DrumStand.EMPTY_LITERS then
        local moved = -(vehicle:addFillUnitFillLevel(farmId, unit, -liters, fillTypeIndex, ToolType.UNDEFINED, nil) or 0)
        if moved < liters - 0.01 then
            -- the game refused (for example a pallet strapped to a trailer of another farm): nothing is taken
            if moved > 0 then vehicle:addFillUnitFillLevel(farmId, unit, moved, fillTypeIndex, ToolType.UNDEFINED, nil) end
            dbg("DRUMSTAND server: the %s gave %.2f of %.2f l - drum left where it was", c.kind, moved, liters)
            return nil, "ose_drumFailed"
        end
    else
        liters, fillTypeIndex, cost = 0, nil, 0
    end
    setDrumOn(c, place, nil)
    setCost(vehicle, 0, costPlace)
    local slot = OSE_DrumStand.newSlot(fillTypeNameOf(fillTypeIndex), liters, cost, look.taped, fillTypeNameOf(look.origin), look.paint)
    if c.kind == "loose" then
        vehicle:delete()                                     -- a loose drum is only its drum (ADS does the same)
    end
    return slot, nil
end

--- server: stand the drum of a slot on this vacant place. @return true when it stands there
local function putDrumOn(c, place, slot)
    local vehicle = c.vehicle
    local unit = unitOf(c, place)
    local look = { taped = slot.taped == true, origin = fillTypeIndexOf(slot.origin), paint = slot.paint }
    setDrumOn(c, place, look)                                -- the drum first, so the arriving fluid keeps its labels (ADS)
    if not OSE_DrumStand.isEmptyDrum(slot) then
        local fillTypeIndex = fillTypeIndexOf(slot.fillType)
        local farmId = vehicle:getOwnerFarmId()
        local added = vehicle:addFillUnitFillLevel(farmId, unit, slot.liters, fillTypeIndex, ToolType.UNDEFINED, nil) or 0
        if added < slot.liters - 0.01 then
            if added > 0 then vehicle:addFillUnitFillLevel(farmId, unit, -added, fillTypeIndex, ToolType.UNDEFINED, nil) end
            setDrumOn(c, place, nil)
            dbg("DRUMSTAND server: the %s took %.2f of %.2f l - drum not put there", c.kind, added, slot.liters)
            return false
        end
    end
    setCost(vehicle, slot.cost or 0, c.kind ~= "trolley" and place or nil)
    return true
end

--- the drum on this place of a pallet / loose drum / the trolley onto a spot.
-- @return nil when done, else the text key of the reason
function OSE_DrumStand.addServer(player, stand, index, vehicle, place)
    local bad = checkRequest(player, stand, index)
    if bad ~= nil then return bad end
    if stand:getOseDrumSlot(index) ~= nil then return "ose_drumSpotTaken" end
    local c, reason = checkVehicle(stand, vehicle)
    if c == nil then return reason end
    local kind = c.kind
    local slot
    slot, reason = takeDrumOff(c, place)
    if slot == nil then return reason end
    stand:setOseDrumSlot(index, slot)
    g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
    dbg("DRUMSTAND server: spot %d took %s from place %s of a %s (cost %.2f)", index,
        OSE_DrumStand.isEmptyDrum(slot) and "an empty drum" or string.format("%.1f l of %s", slot.liters, slot.fillType),
        tostring(place), kind, slot.cost or 0)
    return nil
end

---------------------------------------------------------------------------------------------------
-- fill a can in the player's hand from a spot's drum: one of OUR cans (OSE_Tub) or an ADS canister (ADS's own
-- public functions ADS_Canisters.getCanisterRoom / fillCanister, see ADS DEVELOPMENT.md "Filling canisters from
-- other mods"). As much as the can has room for.

--- the ADS canister this player holds in a firm grip, or nil (ADS 0.13.3 or newer)
function OSE_DrumStand.getHeldCanister(player)
    local canisters = getCanisters()
    if canisters == nil or canisters.fillCanister == nil or canisters.getCanisterRoom == nil or canisters.isCanister == nil then return nil end
    local tool = player ~= nil and player.getHeldHandTool ~= nil and player:getHeldHandTool() or nil
    if tool == nil or tool.isDeleted or tool.getCanisterVehicle == nil then return nil end
    local vehicle = tool:getCanisterVehicle()
    if vehicle == nil or vehicle.isDeleted or not canisters.isCanister(vehicle) then return nil end
    return vehicle
end

--- the can the player holds that the stand can fill: one of ours, else an ADS canister. @return vehicle, isAds
function OSE_DrumStand.getHeldCan(player)
    local tub = OSE_Tub ~= nil and OSE_Tub.getHeldTub(player) or nil
    if tub ~= nil then return tub, false end
    local canister = OSE_DrumStand.getHeldCanister(player)
    return canister, canister ~= nil
end

local ADS_REASONS = { ads_drum_pump_full = "ose_tubFull", ads_drum_pump_mismatch = "ose_tubOtherFluid" }

--- can this spot's drum go into this can? @return litres that would go in (0 = none), text key of the reason when 0
function OSE_DrumStand.getTubFill(slot, tub)
    if slot == nil then return 0, "ose_drumSpotEmpty" end
    if OSE_DrumStand.isEmptyDrum(slot) then return 0, "ose_drumIsEmpty" end
    local fillTypeIndex = fillTypeIndexOf(slot.fillType)
    if fillTypeIndex == nil or tub == nil or tub.getFillUnitFillLevel == nil then return 0, "ose_drumFailed" end
    if OSE_Tub == nil or not OSE_Tub.isTub(tub) then
        local canisters = getCanisters()
        if canisters == nil or canisters.getCanisterRoom == nil then return 0, "ose_drumFailed" end
        local room, reasonKey = 0, nil
        pcall(function() room, reasonKey = canisters.getCanisterRoom(tub, fillTypeIndex) end)
        if (room or 0) < 0.01 then return 0, ADS_REASONS[reasonKey or ""] or "ose_tubWrongFluid" end
        return math.min(room, slot.liters), nil
    end
    if not tub:getFillUnitSupportsFillType(1, fillTypeIndex) then return 0, "ose_tubWrongFluid" end
    local level = tub:getFillUnitFillLevel(1) or 0
    if level > 0.01 and tub:getFillUnitFillType(1) ~= fillTypeIndex then return 0, "ose_tubOtherFluid" end   -- never mixed
    local room = (tub:getFillUnitCapacity(1) or 0) - level
    if room < 0.01 then return 0, "ose_tubFull" end
    return math.min(room, slot.liters), nil
end

--- @return nil when done, else the text key of the reason
function OSE_DrumStand.fillTubServer(player, stand, index, tub)
    local bad = checkRequest(player, stand, index)           -- farm access, and the player stands at this stand
    if bad ~= nil then return bad end
    if tub == nil or tub.isDeleted or tub.getOwnerFarmId == nil then return "ose_drumFailed" end
    local isOurs = OSE_Tub ~= nil and OSE_Tub.isTub(tub)
    if tub:getOwnerFarmId() ~= stand:getOwnerFarmId() then return "ose_drumNoAccess" end
    -- the can must be in this player's hand (firm grip): the real can is hidden then and still stands where it was
    -- taken, so "is it at the stand" is answered by the PLAYER's place (checkRequest)
    if isOurs then
        if not OSE_Tub.isHeldBy(player, tub) then return "ose_tubNotHeld" end
    elseif OSE_DrumStand.getHeldCanister(player) ~= tub then
        return "ose_tubNotHeld"
    end
    local slot = stand:getOseDrumSlot(index)
    local liters, reason = OSE_DrumStand.getTubFill(slot, tub)
    if liters <= 0 then return reason end
    local fillTypeIndex = fillTypeIndexOf(slot.fillType)
    local offeredCost = (slot.cost or 0) * math.min(1, liters / slot.liters)
    local added, addedCost = 0, 0
    if isOurs then
        added = tub:addFillUnitFillLevel(tub:getOwnerFarmId(), 1, liters, fillTypeIndex, ToolType.UNDEFINED, nil) or 0
        addedCost = offeredCost * math.min(1, added / liters)
    else
        local ok, err = pcall(function() added, addedCost = getCanisters().fillCanister(tub, fillTypeIndex, liters, offeredCost) end)
        if not ok then dbg("DRUMSTAND server: ADS fillCanister failed: %s", tostring(err)) end
        added, addedCost = added or 0, addedCost or 0
    end
    if added < 0.001 then
        dbg("DRUMSTAND server: the can took nothing (offered %.2f l of %s)", liters, slot.fillType)
        return "ose_drumFailed"
    end
    local left = slot.liters - added
    local name = slot.fillType
    if left < 0.05 then
        -- poured empty: the drum STAYS on its spot as an empty drum (as in ADS)
        stand:setOseDrumSlot(index, OSE_DrumStand.newSlot(nil, 0, 0, true, slot.origin, slot.paint))
    else
        stand:setOseDrumSlot(index, OSE_DrumStand.newSlot(slot.fillType, left, math.max(0, (slot.cost or 0) - addedCost), slot.taped, slot.origin, slot.paint))
    end
    g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
    dbg("DRUMSTAND server: spot %d gave %.2f l of %s (cost %.2f) to %s, %.2f l left in the drum", index, added, name, addedCost,
        isOurs and "one of our cans" or "an ADS canister", math.max(left, 0))
    return nil
end

---------------------------------------------------------------------------------------------------
-- a spot's drum onto the FLOOR in front: ADS's own loose drum (one drum without a pallet) is put down in the marked
-- area and the spot's drum goes into it.

function OSE_DrumStand.onLooseDrumLoaded(_, vehicles, loadingState, args)
    local stand, index, slot = args.stand, args.index, args.slot
    local loose = vehicles ~= nil and vehicles[1] or nil
    local ok = loadingState == VehicleLoadingState.OK and loose ~= nil and not loose.isDeleted
    if ok then
        -- a loose drum made this instant has one place, number 1, and nothing in it. It is used directly, the way
        -- ADS itself does: asking describe() failed here in game (a new loose drum did not report a free place).
        local pallets = getPallets()
        local drums = pallets.getDrums(loose)
        local c = { vehicle = loose, kind = "loose", drums = {}, vacant = { 1 } }
        dbg("DRUMSTAND server: new loose drum - drum places %s, place 1 present %s, loose %s",
            tostring(drums ~= nil and #drums or nil), tostring(drums ~= nil and drums[1] ~= nil and drums[1].present),
            tostring(pallets.isLooseDrum ~= nil and pallets.isLooseDrum(loose)))
        ok = drums ~= nil and drums[1] ~= nil and putDrumOn(c, 1, slot)
        if ok then
            dbg("DRUMSTAND server: spot %d set %s on the floor", index,
                OSE_DrumStand.isEmptyDrum(slot) and "an empty drum" or string.format("%.1f l of %s", slot.liters, slot.fillType))
        else
            dbg("DRUMSTAND server: the loose drum could not take the spot's drum - taken away again")
            loose:delete()
        end
    end
    if not ok then
        -- nothing is lost: the drum goes back on its spot
        dbg("DRUMSTAND server: no loose drum could be made (state %s): drum back on spot %d", tostring(loadingState), index)
        if stand ~= nil and not stand.isDeleted and stand:getOseDrumSlot(index) == nil then
            stand:setOseDrumSlot(index, slot)
            g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
        end
    end
end

local function takeToFloor(stand, index, slot, fx, fy, fz)
    local pallets = getPallets()
    if not OSE_DrumStand.hasDrumModel() then return "ose_drumOldAds" end
    local x, y, z
    if fx ~= nil then
        x, y, z = fx, fy + 0.1, fz                           -- the place the player pointed at (already checked)
    else
        -- no place given: in front of the spot it comes from
        local spec = stand[OSE_DrumStand.SPEC_NAME]
        local lx = 0
        if spec.drumNodes[index] ~= nil then lx = localToLocal(spec.drumNodes[index], stand.rootNode, 0, 0, 0) end
        x, y, z = localToWorld(stand.rootNode, lx, 0.1, OSE_DrumStand.FLOOR_Z)
    end
    -- the spot is cleared now, so the drum cannot be handed out twice while the loose drum loads
    stand:setOseDrumSlot(index, nil)
    g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
    dbg("DRUMSTAND server: spot %d -> a loose drum on the floor at %.2f %.2f %.2f", index, x, y, z)
    local ok, err = pcall(pallets.loadLooseDrum, x, y, z, stand:getOwnerFarmId(), OSE_DrumStand.onLooseDrumLoaded,
        { stand = stand, index = index, slot = slot })
    if not ok then
        dbg("DRUMSTAND server: ADS loadLooseDrum failed: %s", tostring(err))
        stand:setOseDrumSlot(index, slot)
        g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
        return "ose_drumFailed"
    end
    return nil
end

--- a spot's drum onto a vacant place of a pallet / an empty trolley, or (vehicle == nil) onto the floor in front.
-- @return nil when done, else the text key of the reason
-- x, z: the place on the floor the player pointed at (floor only).
function OSE_DrumStand.takeServer(player, stand, index, vehicle, place, x, z)
    local bad = checkRequest(player, stand, index)
    if bad ~= nil then return bad end
    local slot = stand:getOseDrumSlot(index)
    if slot == nil then return "ose_drumSpotEmpty" end
    if vehicle == nil then
        if x == nil or z == nil then return takeToFloor(stand, index, slot) end
        local y, reason = OSE_DrumStand.getFloorSpot(stand, x, z)
        if y == nil then
            dbg("DRUMSTAND server: no place for the drum at %.2f %.2f (%s)", x, z, tostring(reason))
            return "ose_drumNoFloor"
        end
        return takeToFloor(stand, index, slot, x, y, z)
    end
    local c, reason = checkVehicle(stand, vehicle)
    if c == nil then return reason end
    if not OSE_DrumStand.canPlaceOn(c, place, slot) then return "ose_drumNoRoom" end
    if not putDrumOn(c, place, slot) then return "ose_drumNoRoom" end
    stand:setOseDrumSlot(index, nil)
    g_server:broadcastEvent(OSE_DrumStandEvent.newState(stand, index), false)
    dbg("DRUMSTAND server: spot %d gave its drum (%s) to place %s of a %s", index,
        OSE_DrumStand.isEmptyDrum(slot) and "empty" or string.format("%.1f l of %s", slot.liters, slot.fillType), tostring(place), c.kind)
    return nil
end
