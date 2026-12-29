-- Object Storage Extra - OUR OWN OIL CANS (2026-12-22).
--
-- A can of ours is a small loose container for service fluid that never disappears on its own (an Advanced Damage
-- System canister is deleted the moment it is poured empty). Three sizes: 1 / 3 / 6 litres.
--
--   R, looking at a can with empty hands        -> FIRM GRIP: the real can is hidden ("parked": invisible, out of
--                                                  physics) and a hand tool showing the can is put in the player's
--                                                  hand (lua/OSE_OilCanHand.lua, xml/oilCan<N>LHand.xml).
--                                                  NOT the game's floating carry - that was tried and rejected.
--   put-down key while holding                  -> the real can is set down in front, the hand tool is removed
--   R, can in the hand, standing at a drum stand -> choose which drum (spot 1 / 2 / 3) to fill it from
--                                                  (the stand's own menu is not offered while a can is held:
--                                                   see OSE_DrumStandUI.activatable)
-- The server decides everything: OSE_Tub.gripServer / releaseServer, OSE_DrumStand.fillTubServer.
--
-- OSE_CanEvent:
--   GRIP     client -> server       : take this can in the hand
--   RELEASE  client -> server       : put the held can down (with the place the client worked out)
--   PARK     server -> all clients  : this can is hidden / is back at this place
--   FAIL     server -> asking client: why not (a text key)

local MOD_NAME = g_currentModName
local MOD_DIR = g_currentModDirectory
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local function dbg(...) if OSE_Debug ~= nil then OSE_Debug.log(...) end end

OSE_Tub = {}
-- the item files that are cans of ours (lower case, as the end of the vehicle's file name)
OSE_Tub.FILES = { "xml/oilcan1l.xml", "xml/oilcan3l.xml", "xml/oilcan6l.xml" }
OSE_Tub.GRIP_RANGE = 5            -- metres player <-> can, checked by the server
OSE_Tub.RELEASE_RANGE = 3         -- metres player <-> put-down place, checked by the server
OSE_Tub.RELEASE_FORWARD = 0.7     -- put down this far in front of the player
OSE_Tub.timer = 0
OSE_Tub.target = nil              -- the can the local player looks at and could take (checked every 150 ms)
local CHECK_MS = 150

local serverParked = {}           -- server: can -> { player =, handTool =, pending = }
local localParked = {}            -- every machine: can -> true while it is hidden

function OSE_Tub.isTub(vehicle)
    if vehicle == nil or vehicle.isDeleted or vehicle.configFileName == nil or vehicle.rootNode == nil then return false end
    local file = string.lower(vehicle.configFileName):gsub("\\", "/")
    for _, name in ipairs(OSE_Tub.FILES) do
        if file:sub(-#name) == name then return true end
    end
    return false
end

--- the can of ours this player holds in a firm grip, or nil
function OSE_Tub.getHeldTub(player)
    local tool = player ~= nil and player.getHeldHandTool ~= nil and player:getHeldHandTool() or nil
    if tool == nil or tool.isDeleted or tool.getOseCanVehicle == nil then return nil end
    local vehicle = tool:getOseCanVehicle()
    if vehicle == nil or vehicle.isDeleted then return nil end
    return vehicle
end

--- server: is this can in this player's hand?
function OSE_Tub.isHeldBy(player, vehicle)
    local entry = vehicle ~= nil and serverParked[vehicle] or nil
    return entry ~= nil and player ~= nil and entry.player == player and entry.handTool ~= nil
end

local function fluidTitle(fillTypeIndex)
    local fillType = fillTypeIndex ~= nil and g_fillTypeManager:getFillTypeByIndex(fillTypeIndex) or nil
    return fillType ~= nil and fillType.title or "?"
end

local function litres(value)
    if value < 10 then return string.format("%.1f l", value) end
    return string.format("%d l", math.floor(value + 0.5))
end

--- one line: what the can holds
function OSE_Tub.describe(vehicle)
    local level = vehicle:getFillUnitFillLevel(1) or 0
    local capacity = vehicle:getFillUnitCapacity(1) or 0
    if level > 0.01 then
        return string.format(txt("ose_canHolds"), fluidTitle(vehicle:getFillUnitFillType(1)), litres(level), litres(capacity))
    end
    return string.format(txt("ose_canEmpty"), litres(capacity))
end

local function showFail(key)
    if g_currentMission ~= nil then g_currentMission:showBlinkingWarning(txt(key or "ose_canGripFailed"), 4000) end
end

---------------------------------------------------------------------------------------------------
-- hiding the real can while it is held, and bringing it back

function OSE_Tub.applyPark(vehicle, isParked, x, y, z, rotY)
    if vehicle == nil or vehicle.isDeleted then return end
    if isParked then
        if localParked[vehicle] then return end
        if vehicle.isAddedToPhysics then vehicle:removeFromPhysics() end
        vehicle:setVisibility(false)
        localParked[vehicle] = true
        dbg("CAN parked (hidden while held)")
        return
    end
    if not localParked[vehicle] then return end
    if x ~= nil then vehicle:setAbsolutePosition(x, y, z, 0, rotY or 0, 0) end
    vehicle:setVisibility(true)
    vehicle:addToPhysics()
    localParked[vehicle] = nil
    if vehicle.raiseActive ~= nil then vehicle:raiseActive() end
    dbg("CAN back in the world%s", x ~= nil and string.format(" at %.2f %.2f %.2f", x, y, z) or " where it was taken")
end

---------------------------------------------------------------------------------------------------
-- event

OSE_CanEvent = {}
local OSE_CanEvent_mt = Class(OSE_CanEvent, Event)
InitEventClass(OSE_CanEvent, "OSE_CanEvent")
OSE_CanEvent.TYPE = { GRIP = 1, RELEASE = 2, PARK = 3, FAIL = 4, POUR = 5, NOTE = 6 }
--   POUR  client -> server       : start / stop pouring the held can into this machine
--   NOTE  server -> asking client: an Advanced Damage System message number (why the pour stopped / cannot start)

function OSE_CanEvent.emptyNew()
    return Event.new(OSE_CanEvent_mt)
end

function OSE_CanEvent.new(eventType, object, x, y, z, rotY, isParked, key)
    local self = OSE_CanEvent.emptyNew()
    self.type, self.object, self.x, self.y, self.z, self.rotY, self.isParked, self.key = eventType, object, x, y, z, rotY, isParked, key
    return self
end

function OSE_CanEvent:writeStream(streamId, connection)
    local T = OSE_CanEvent.TYPE
    streamWriteUInt8(streamId, self.type)
    if self.type == T.FAIL then
        streamWriteString(streamId, self.key or "ose_canGripFailed")
        return
    end
    if self.type == T.NOTE then
        streamWriteUInt8(streamId, self.code or 0)
        return
    end
    NetworkUtil.writeNodeObject(streamId, self.object)
    if self.type == T.POUR then
        NetworkUtil.writeNodeObject(streamId, self.target)
        streamWriteBool(streamId, self.start == true)
        return
    end
    if self.type == T.PARK then streamWriteBool(streamId, self.isParked == true) end
    if self.type == T.RELEASE or self.type == T.PARK then
        if streamWriteBool(streamId, self.x ~= nil) then
            streamWriteFloat32(streamId, self.x)
            streamWriteFloat32(streamId, self.y)
            streamWriteFloat32(streamId, self.z)
            streamWriteFloat32(streamId, self.rotY or 0)
        end
    end
end

function OSE_CanEvent:readStream(streamId, connection)
    local T = OSE_CanEvent.TYPE
    self.type = streamReadUInt8(streamId)
    if self.type == T.FAIL then
        self.key = streamReadString(streamId)
    elseif self.type == T.NOTE then
        self.code = streamReadUInt8(streamId)
    elseif self.type == T.POUR then
        self.object = NetworkUtil.readNodeObject(streamId)
        self.target = NetworkUtil.readNodeObject(streamId)
        self.start = streamReadBool(streamId)
    else
        self.object = NetworkUtil.readNodeObject(streamId)
        if self.type == T.PARK then self.isParked = streamReadBool(streamId) end
        if self.type == T.RELEASE or self.type == T.PARK then
            if streamReadBool(streamId) then
                self.x = streamReadFloat32(streamId)
                self.y = streamReadFloat32(streamId)
                self.z = streamReadFloat32(streamId)
                self.rotY = streamReadFloat32(streamId)
            end
        end
    end
    self:run(connection)
end

function OSE_CanEvent:run(connection)
    local T = OSE_CanEvent.TYPE
    if connection:getIsServer() then
        -- on a client
        if self.type == T.PARK then
            OSE_Tub.applyPark(self.object, self.isParked, self.x, self.y, self.z, self.rotY)
        elseif self.type == T.FAIL then
            showFail(self.key)
        elseif self.type == T.NOTE then
            OSE_Tub.showAdsNote(self.code)
        end
        return
    end
    -- on the server: a client asks. WHO asks is taken from the connection.
    local mission = g_currentMission
    local player = mission ~= nil and mission.connectionsToPlayer ~= nil and mission.connectionsToPlayer[connection] or nil
    if self.type == T.GRIP then
        local key = OSE_Tub.gripServer(player, self.object, connection)
        if key ~= nil then connection:sendEvent(OSE_CanEvent.new(T.FAIL, nil, nil, nil, nil, nil, nil, key)) end
    elseif self.type == T.RELEASE then
        OSE_Tub.releaseServer(player, self.object, self.x, self.y, self.z, self.rotY)
    elseif self.type == T.POUR then
        if self.start then
            OSE_Tub.startPourServer(player, self.object, self.target, connection)
        else
            OSE_Tub.stopPourServer(self.object, nil)
        end
    end
end

local function broadcastPark(vehicle, isParked, x, y, z, rotY)
    if g_server ~= nil then
        g_server:broadcastEvent(OSE_CanEvent.new(OSE_CanEvent.TYPE.PARK, vehicle, x, y, z, rotY, isParked), false)
    end
end

---------------------------------------------------------------------------------------------------
-- a hand tool is never deleted inside the call that ends it (that call often runs inside the game's own hand tool
-- loops): it goes one frame later.

local pendingDeletes = {}
local deleter = {}
local deleterMission = nil

function deleter:update(dt)
    if #pendingDeletes == 0 then return end
    local list = pendingDeletes
    pendingDeletes = {}
    for _, handTool in ipairs(list) do
        if not handTool.isDeleted then handTool:delete() end
    end
end

function OSE_Tub.deleteHandToolLater(handTool)
    if handTool == nil or handTool.isDeleted then return end
    local mission = g_currentMission
    if mission == nil or mission.addUpdateable == nil then
        handTool:delete()
        return
    end
    if deleterMission ~= mission then
        mission:addUpdateable(deleter)
        deleterMission = mission
    end
    pendingDeletes[#pendingDeletes + 1] = handTool
end

---------------------------------------------------------------------------------------------------
-- SERVER: take a can in the hand

local function getHandToolFile(vehicle)
    local file = vehicle.configFileName:gsub("\\", "/")
    local name = file:match("([^/]+)%.xml$")
    if name == nil then return nil end
    return MOD_DIR .. "xml/" .. name .. "Hand.xml"
end

local function failTo(player, connection, key)
    if connection ~= nil then
        connection:sendEvent(OSE_CanEvent.new(OSE_CanEvent.TYPE.FAIL, nil, nil, nil, nil, nil, nil, key))
    elseif player ~= nil and player == g_localPlayer then
        showFail(key)
    end
end

--- @return nil when the grip was started, else a text key saying why not
function OSE_Tub.gripServer(player, vehicle, connection)
    if g_server == nil or player == nil or not OSE_Tub.isTub(vehicle) then return "ose_canGripFailed" end
    if serverParked[vehicle] ~= nil then return "ose_canGripFailed" end                      -- somebody holds it already
    local mission = g_currentMission
    if mission.accessHandler ~= nil and not mission.accessHandler:canPlayerAccess(vehicle, player) then return "ose_drumNoAccess" end
    local px, py, pz = getWorldTranslation(player.rootNode)
    local vx, vy, vz = getWorldTranslation(vehicle.rootNode)
    if MathUtil.vector3Length(px - vx, py - vy, pz - vz) > OSE_Tub.GRIP_RANGE then return "ose_canGripFailed" end
    local filename = getHandToolFile(vehicle)
    if filename == nil or HandToolLoadingData == nil then return "ose_canGripFailed" end

    serverParked[vehicle] = { player = player, handTool = nil, pending = true }      -- blocks a second grip at once
    local data = HandToolLoadingData.new()
    data:setFilename(filename)
    data:setOwnerFarmId(player.farmId or vehicle:getOwnerFarmId())
    data:setIsSaved(false)
    data:setCanBeDropped(false)
    data:setIsRegistered(false)
    data:load(OSE_Tub.onHandToolLoaded, OSE_Tub, { player = player, vehicle = vehicle, connection = connection })
    dbg("CAN server: grip asked, loading %s", filename)
    return nil
end

function OSE_Tub.onHandToolLoaded(_, handTool, loadingState, arguments)
    local player, vehicle, connection = arguments.player, arguments.vehicle, arguments.connection
    local entry = serverParked[vehicle]
    local loaded = handTool ~= nil and (HandToolLoadingState == nil or loadingState == HandToolLoadingState.OK)
    local valid = entry ~= nil and entry.player == player and not vehicle.isDeleted and player.isDeleted ~= true
    if not loaded or not valid then
        if handTool ~= nil then handTool:delete() end
        if entry ~= nil and entry.pending then serverParked[vehicle] = nil end
        dbg("CAN server: grip FAILED (loaded %s, still valid %s, state %s)", tostring(loaded), tostring(valid), tostring(loadingState))
        failTo(player, connection, "ose_canGripFailed")
        return
    end
    handTool:setOseCanVehicle(vehicle)
    if not player:getCanPickupHandTool(handTool) then
        handTool:delete()
        serverParked[vehicle] = nil
        dbg("CAN server: grip refused, the player cannot carry another tool")
        failTo(player, connection, "ose_canHandsFull")
        return
    end
    -- the holder is set BEFORE registering, so the tool's own creation message already carries it to the clients
    handTool:setHolder(player, true)
    handTool:register()
    OSE_Tub.applyPark(vehicle, true)
    broadcastPark(vehicle, true)
    entry.handTool = handTool
    entry.pending = false
    handTool:raiseActive()
    if player == g_localPlayer and player.setCurrentHandTool ~= nil then
        player:setCurrentHandTool(handTool)          -- single player / host: in the hand straight away
    end
    dbg("CAN server: in the hand of a player (%s)", OSE_Tub.describe(vehicle))
end

---------------------------------------------------------------------------------------------------
-- where a can is put down: in front of the player, on the first surface below hand height

local probe = { distance = math.huge }

function OSE_Tub.onProbeRaycast(_, hitActorId, x, y, z, distance)
    if distance > 0.02 and distance < probe.distance then probe.distance = distance end
    return true
end

local function getProbeMask()
    if CollisionFlag == nil then return nil end
    local mask = 0
    for _, name in ipairs({ "TERRAIN", "TERRAIN_DELTA", "STATIC_OBJECT", "BUILDING", "ROAD", "DYNAMIC_OBJECT", "VEHICLE" }) do
        if CollisionFlag[name] ~= nil then mask = bitOR(mask, CollisionFlag[name]) end
    end
    return mask ~= 0 and mask or nil
end

local function probeDistance(x, y, z, dx, dy, dz, maxDistance)
    probe.distance = math.huge
    raycastAll(x, y, z, dx, dy, dz, maxDistance, "onProbeRaycast", OSE_Tub, getProbeMask(), false, true)
    return probe.distance ~= math.huge and probe.distance or nil
end

--- client: x, y, z, rotY in front of this player (nil when the look direction is not known)
function OSE_Tub.getReleasePose(player)
    if player == nil or player.targeter == nil or player.targeter.getLastLookRay == nil then return nil end
    local x, y, z, dx, dy, dz = player.targeter:getLastLookRay()
    if x == nil or dx == nil then return nil end
    local length = MathUtil.vector2Length(dx, dz)
    if length < 0.001 then return nil end
    local hx, hz = dx / length, dz / length
    local handY = y - 0.3
    local forward = OSE_Tub.RELEASE_FORWARD
    local wall = probeDistance(x, handY, z, hx, 0, hz, forward + 0.3)
    if wall ~= nil then forward = math.max(wall - 0.3, 0.15) end
    local rx, rz = x + hx * forward, z + hz * forward
    local ry = handY
    local down = probeDistance(rx, handY + 0.1, rz, 0, -1, 0, 3)
    if down ~= nil then ry = handY + 0.1 - down + 0.02 end
    return rx, ry, rz, math.atan2(hz, -hx)          -- the spout (the can's -X) points away from the player
end

--- client: put the held can down
function OSE_Tub.requestRelease(handTool, pose)
    if handTool == nil or handTool.isDeleted or handTool.getOseCanVehicle == nil then return end
    local player = handTool:getCarryingPlayer()
    local x, y, z, rotY
    if pose ~= nil then
        x, y, z, rotY = pose[1], pose[2], pose[3], pose[4]
    else
        x, y, z, rotY = OSE_Tub.getReleasePose(player)
    end
    dbg("CAN ask: put down%s", x ~= nil and string.format(" at %.2f %.2f %.2f", x, y, z) or " (no place worked out: the server chooses)")
    if g_server ~= nil then
        OSE_Tub.releaseServer(player, handTool, x, y, z, rotY)
    else
        g_client:getServerConnection():sendEvent(OSE_CanEvent.new(OSE_CanEvent.TYPE.RELEASE, handTool, x, y, z, rotY))
    end
end

local function endHandTool(handTool)
    if OSE_OilCanHand ~= nil and OSE_OilCanHand.markReleased ~= nil then OSE_OilCanHand.markReleased(handTool) end
    OSE_Tub.deleteHandToolLater(handTool)
end

function OSE_Tub.releaseServer(player, handTool, x, y, z, rotY)
    if g_server == nil or handTool == nil or handTool.isDeleted or handTool.getOseCanVehicle == nil then return false end
    local vehicle = handTool:getOseCanVehicle()
    local entry = vehicle ~= nil and serverParked[vehicle] or nil
    if entry == nil or entry.handTool ~= handTool then return false end
    local holder = handTool:getCarryingPlayer() or entry.player
    if player ~= nil and holder ~= player then return false end
    OSE_Tub.stopPourServer(handTool, nil)
    serverParked[vehicle] = nil
    if not vehicle.isDeleted then
        local px, py, pz
        if holder ~= nil and holder.rootNode ~= nil and entityExists(holder.rootNode) then px, py, pz = getWorldTranslation(holder.rootNode) end
        if px ~= nil and (x == nil or MathUtil.vector3Length(x - px, y - py, z - pz) > OSE_Tub.RELEASE_RANGE) then
            x, y, z = px, py + 0.3, pz                                   -- no usable place sent: at the player's feet
        end
        if x ~= nil and g_terrainNode ~= nil then
            y = math.max(y, getTerrainHeightAtWorldPos(g_terrainNode, x, 0, z) + 0.02)
        end
        OSE_Tub.applyPark(vehicle, false, x, y, z, rotY)
        broadcastPark(vehicle, false, x, y, z, rotY)
    end
    endHandTool(handTool)
    dbg("CAN server: put down")
    return true
end

--- server: the hand tool lost its player (left the game, died): the can is back where it was taken
function OSE_Tub.onHandToolLostServer(handTool)
    local vehicle = handTool.getOseCanVehicle ~= nil and handTool:getOseCanVehicle() or nil
    OSE_Tub.stopPourServer(handTool, nil)
    if vehicle ~= nil then
        serverParked[vehicle] = nil
        if not vehicle.isDeleted then
            OSE_Tub.applyPark(vehicle, false)
            broadcastPark(vehicle, false)
        end
    end
    endHandTool(handTool)
    dbg("CAN server: the holder is gone, the can is back where it was taken")
end

---------------------------------------------------------------------------------------------------
-- R: take the can in the hand

function OSE_Tub.requestGrip(vehicle)
    dbg("CAN ask: take in the hand")
    if g_server ~= nil then
        local key = OSE_Tub.gripServer(g_localPlayer, vehicle, nil)
        if key ~= nil then showFail(key) end
    else
        g_client:getServerConnection():sendEvent(OSE_CanEvent.new(OSE_CanEvent.TYPE.GRIP, vehicle))
    end
end

OSE_Tub.pickup = {
    activateText = "",
    getIsActivatable = function()
        local tub, player = OSE_Tub.target, g_localPlayer
        return tub ~= nil and not tub.isDeleted and not localParked[tub] and player ~= nil and player:getCurrentVehicle() == nil
            and (player.getIsHoldingHandTool == nil or not player:getIsHoldingHandTool())
    end,
    getDistance = function(_, x, y, z)
        local tub = OSE_Tub.target
        if tub == nil or tub.isDeleted or tub.rootNode == nil or not entityExists(tub.rootNode) then return math.huge end
        local tx, ty, tz = getWorldTranslation(tub.rootNode)
        return MathUtil.vector3Length(x - tx, y - ty, z - tz)
    end,
    run = function()
        local tub = OSE_Tub.target
        if tub == nil or tub.isDeleted or g_localPlayer == nil then return end
        OSE_Tub.requestGrip(tub)
    end,
}

local function setTarget(tub)
    if OSE_Tub.target == tub then return end
    local old = OSE_Tub.target
    OSE_Tub.target = tub
    local system = g_currentMission ~= nil and g_currentMission.activatableObjectsSystem or nil
    if system == nil then return end
    if tub ~= nil then
        OSE_Tub.pickup.activateText = txt("ose_tubTakeKey")
        if old == nil then system:addActivatable(OSE_Tub.pickup) end
        dbg("CAN looked at: R 'take in hand' offered")
    else
        system:removeActivatable(OSE_Tub.pickup)
        dbg("CAN not looked at any more")
    end
end

-- cheap: every 150 ms, read what the game's own hands are aimed at (the game finds that itself already)
function OSE_Tub:update(dt)
    OSE_Tub.timer = OSE_Tub.timer + dt
    if OSE_Tub.timer < CHECK_MS then return end
    OSE_Tub.timer = 0
    local tub = nil
    local player = g_localPlayer
    if player ~= nil and player:getCurrentVehicle() == nil and player.hands ~= nil and player.targeter ~= nil
        and g_inputBinding:getContextName() == PlayerInputComponent.INPUT_CONTEXT_NAME
        and player.hands.getIsHoldingItem ~= nil and not player.hands:getIsHoldingItem() then
        local targets = player.targeter.closestTargetsByKey
        local target = targets ~= nil and HandToolHands ~= nil and targets[HandToolHands] or nil
        local node = target ~= nil and target.node or nil
        if node ~= nil and node ~= 0 and entityExists(node) then
            local object = g_currentMission:getNodeObject(node)
            if OSE_Tub.isTub(object) then tub = object end
        end
    end
    setTarget(tub)
    if not OSE_Tub.adsHooked then OSE_Tub.installAdsPourHook() end
end

PlayerInputComponent.registerActionEvents = Utils.appendedFunction(PlayerInputComponent.registerActionEvents, function(self)
    if not self.player.isOwner then return end
    if not OSE_Tub.updating and g_currentMission ~= nil then
        g_currentMission:addUpdateable(OSE_Tub)
        OSE_Tub.updating = true
    end
end)

---------------------------------------------------------------------------------------------------
-- R at a drum stand with a can in the hand: which drum to fill from

function OSE_Tub.requestFill(stand, index, tub)
    dbg("CAN ask: fill from spot %d", index)
    if g_server ~= nil then
        local key = OSE_DrumStand.fillTubServer(g_localPlayer, stand, index, tub)
        if key ~= nil then OSE_DrumStandUI.showFail(key) end
    else
        g_client:getServerConnection():sendEvent(OSE_DrumStandEvent.newFill(stand, index, tub))
    end
end

function OSE_Tub.openFill(stand, tub)
    local level = tub:getFillUnitFillLevel(1) or 0
    local capacity = tub:getFillUnitCapacity(1) or 0
    local holds = level > 0.01 and string.format("%s %s", fluidTitle(tub:getFillUnitFillType(1)), litres(level)) or txt("ose_drumEmptyWord")

    -- only the spots this can can be filled from are offered
    local options, spots, firstReason = {}, {}, nil
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        local slot = stand:getOseDrumSlot(i)
        local amount, reason = OSE_DrumStand.getTubFill(slot, tub)
        if amount > 0 then
            local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(slot.fillType)
            options[#options + 1] = string.format(txt("ose_tubFillChoice"), i, fluidTitle(fillTypeIndex), litres(slot.liters), litres(amount))
            spots[#spots + 1] = i
        elseif slot ~= nil and firstReason == nil then
            firstReason = reason
        end
        dbg("CAN fill menu: spot %d %s -> %s", i, slot == nil and "no drum" or (tostring(slot.fillType) .. " " .. litres(slot.liters or 0)),
            amount > 0 and (litres(amount) .. " would go in") or tostring(reason))
    end
    if #options == 0 then
        -- nothing to choose from: say why (full can / other fluid in it / no drums on the stand)
        OSE_DrumStandUI.showFail(firstReason or "ose_tubNoDrums")
        return
    end
    if OptionDialog == nil or OptionDialog.show == nil then
        OSE_Tub.requestFill(stand, spots[1], tub)
        return
    end
    OptionDialog.show(function(state)
        local index = spots[state or 0]
        if index == nil then return end                              -- backed out
        if stand.isDeleted or tub.isDeleted then return end
        if OSE_DrumStand.getHeldCan(g_localPlayer) ~= tub then
            OSE_DrumStandUI.showFail("ose_tubNotHeld")
            return
        end
        OSE_Tub.requestFill(stand, index, tub)
    end, string.format(txt("ose_tubFillText"), holds, litres(capacity)), txt("ose_tubFillTitle"), options, 1)
end

---------------------------------------------------------------------------------------------------
-- POURING the held can into a machine. The rules, the filler points, the fluid bookkeeping and the service log
-- are all Advanced Damage System's own (its public functions are CALLED, nothing of ADS is changed):
--   ADS_Canisters.getPourPointBlockReason  - may this fluid go into this machine, from where this player stands
--   ADS_Canisters.pourIntoVehicle          - one step: litres into the machine, out of the can, into the log
--   ADS_Canisters.getFeedbackText          - ADS's own message for a block reason
-- Unlike an ADS canister the can is NOT removed when it is empty.

local serverPours = {}           -- server: hand tool -> ADS-style pour state
local targetProbe = { vehicle = nil, distance = math.huge }

local function getAdsPour()
    local ads = OSE_Interact ~= nil and OSE_Interact.getAds() or nil
    if ads == nil or ads.ADS_Canisters == nil or ads.ADS_Consumables == nil
        or ads.ADS_Canisters.getPourPointBlockReason == nil or ads.ADS_Canisters.pourIntoVehicle == nil then return nil end
    return ads
end

function OSE_Tub.showAdsNote(code)
    local ads = getAdsPour()
    if ads == nil or g_currentMission == nil or code == nil or code == 0 then return end
    local ok, text = pcall(ads.ADS_Canisters.getFeedbackText, code)
    if ok and text ~= nil then g_currentMission:showBlinkingWarning(text, 2500) end
end

local function noteTo(player, connection, code)
    if code == nil then return end
    if connection ~= nil then
        local event = OSE_CanEvent.new(OSE_CanEvent.TYPE.NOTE)
        event.code = code
        connection:sendEvent(event)
        return
    end
    if player ~= nil and player == g_localPlayer then OSE_Tub.showAdsNote(code) end
end

local function isAdsMachine(vehicle)
    return vehicle ~= nil and not vehicle.isDeleted and vehicle.spec_AdvancedDamageSystem ~= nil
        and (vehicle.getIsADSExcluded == nil or not vehicle:getIsADSExcluded())
end

function OSE_Tub.onTargetRaycast(_, hitActorId, x, y, z, distance, nx, ny, nz, subShapeIndex, hitShapeId)
    local mission = g_currentMission
    local object = mission:getNodeObject(hitActorId)
    local node = hitShapeId
    while object == nil and node ~= nil and node ~= 0 do
        object = mission:getNodeObject(node)
        node = getParent(node)
    end
    if object ~= nil and object.getRootVehicle ~= nil then object = object:getRootVehicle() end
    if isAdsMachine(object) and distance < targetProbe.distance then
        targetProbe.vehicle, targetProbe.distance = object, distance
    end
    return true
end

-- ADS decides "is the held tool something that pours, and what" in ONE function, ADS_Canisters.getHeldPourFluid.
-- Its service-point pop-up (the filler markers at the machine), its reach check and its messages all ask that
-- function. It is wrapped HERE, at run time, so that it also answers for our can - no ADS file is changed, and for
-- every tool that is not ours ADS's own function runs untouched. With that the can gets the same pop-up, at the
-- same distance, as an ADS tub.
OSE_Tub.adsHooked = false

function OSE_Tub.installAdsPourHook()
    if OSE_Tub.adsHooked then return true end
    local ads = getAdsPour()
    if ads == nil or type(ads.ADS_Canisters.getHeldPourFluid) ~= "function"
        or ads.ADS_ServicePointHud == nil or type(ads.ADS_ServicePointHud.getPourTarget) ~= "function" then return false end
    local original = ads.ADS_Canisters.getHeldPourFluid
    ads.ADS_Canisters.getHeldPourFluid = function(handTool, ...)
        if handTool ~= nil and handTool.getOseCanVehicle ~= nil then
            local can = not handTool.isDeleted and handTool:getOseCanVehicle() or nil
            if can == nil or can.isDeleted or can.getFillUnitFillLevel == nil then return nil end
            return can:getFillUnitFillType(1), can:getFillUnitFillLevel(1) or 0
        end
        return original(handTool, ...)
    end
    -- the pour panel ("Topping up engine oil... 23.4 / 35.0 l", MIN / MAX, the container's own bar): ADS asks
    -- ADS_Canisters.getLocalPourDisplay every frame; for a pouring can of ours it gets the same kind of record.
    if type(ads.ADS_Canisters.getLocalPourDisplay) == "function" then
        local originalDisplay = ads.ADS_Canisters.getLocalPourDisplay
        ads.ADS_Canisters.getLocalPourDisplay = function(...)
            local display = originalDisplay(...)
            if display ~= nil then return display end
            return OSE_Tub.getLocalPourDisplay()
        end
    end
    OSE_Tub.adsHooked = true
    dbg("CAN: ADS pour hook installed (ADS's own filler pop-up now answers for our cans)")
    return true
end

--- client: the record ADS's pour panel draws from, for the local player's pouring can (nil when not pouring)
function OSE_Tub.getLocalPourDisplay()
    local player = g_localPlayer
    local tool = player ~= nil and player.getHeldHandTool ~= nil and player:getHeldHandTool() or nil
    if tool == nil or tool.isDeleted or tool.getOseCanVehicle == nil or OSE_OilCanHand == nil then return nil end
    local target, can = OSE_OilCanHand.getLocalPourTarget(tool)
    local ads = getAdsPour()
    if target == nil or can == nil or can.isDeleted or ads == nil then return nil end
    local info = ads.ADS_Canisters.getFluidInfo(can:getFillUnitFillType(1))
    if info == nil then return nil end
    local ok, _, capacity, level = pcall(ads.ADS_Consumables.getFluidRoomLiters, target, info.consumableKey)
    if not ok or capacity == nil or capacity <= 0 then return nil end
    return {
        consumableKey = info.consumableKey, level = level or 0, capacity = capacity, liters = (level or 0) * capacity,
        sourceKind = "canister", sourceLiters = can:getFillUnitFillLevel(1) or 0, sourceCapacity = can:getFillUnitCapacity(1) or 0,
    }
end

--- client: ADS's own hint text + icon ("Top up engine oil in <machine>") for the can's fluid at this machine
function OSE_Tub.getAdsHint(can, vehicle)
    local ads = getAdsPour()
    if ads == nil or type(ads.ADS_Canisters.getPourHintText) ~= "function" or can == nil or vehicle == nil then return nil end
    local info = ads.ADS_Canisters.getFluidInfo(can:getFillUnitFillType(1))
    if info == nil then return nil end
    local ok, text, icon = pcall(ads.ADS_Canisters.getPourHintText, info.consumableKey, vehicle)
    if not ok then return nil end
    return text, icon
end

--- client, every frame while it should show: ADS's bottom line with the pour key. @return true when ADS drew it
function OSE_Tub.showAdsContext(text, icon, actionText)
    local ads = getAdsPour()
    if ads == nil or ads.ADS_Hud == nil or type(ads.ADS_Hud.showHandActionContext) ~= "function" or text == nil then return false end
    local ok = pcall(ads.ADS_Hud.showHandActionContext, text, icon, InputAction.ACTIVATE_HANDTOOL, actionText)
    return ok
end

--- client: the ADS machine the held can may be poured into right now, or nil.
--- With the hook: exactly ADS's own answer (its filler point is aimed at). Without it: the machine looked at.
function OSE_Tub.findPourTarget(player, handTool)
    if handTool ~= nil and OSE_Tub.installAdsPourHook() then
        local ads = getAdsPour()
        local ok, target = pcall(ads.ADS_ServicePointHud.getPourTarget, handTool)
        if not ok then
            dbg("CAN: ADS getPourTarget FAILED: %s", tostring(target))
            return nil
        end
        return isAdsMachine(target) and target or nil
    end
    if player == nil or player.targeter == nil or player.targeter.getLastLookRay == nil then return nil end
    local x, y, z, dx, dy, dz = player.targeter:getLastLookRay()
    if x == nil or dx == nil then return nil end
    targetProbe.vehicle, targetProbe.distance = nil, math.huge
    raycastAll(x, y, z, dx, dy, dz, 4, "onTargetRaycast", OSE_Tub, CollisionFlag ~= nil and CollisionFlag.VEHICLE or nil, false, true)
    return targetProbe.vehicle
end

--- both sides: nil when the can may be poured into this machine by this player, else ADS's reason number.
--- Second value: ADS's own record for the can's fluid (which system it is for, which quality).
function OSE_Tub.getPourBlock(player, can, vehicle)
    local ads = getAdsPour()
    if ads == nil or can == nil or can.isDeleted or vehicle == nil or vehicle.isDeleted then return 0 end
    local fillTypeIndex = can:getFillUnitFillType(1)
    local liters = can:getFillUnitFillLevel(1) or 0
    local ok, reason = pcall(ads.ADS_Canisters.getPourPointBlockReason, fillTypeIndex, liters, vehicle, player)
    if not ok then
        dbg("CAN pour: ADS rule check FAILED: %s", tostring(reason))
        return 0
    end
    return reason, ads.ADS_Canisters.getFluidInfo(fillTypeIndex)
end

--- client: one line about the machine's system the can's fluid is for (level of capacity), or nil
function OSE_Tub.describeTarget(can, vehicle)
    local ads = getAdsPour()
    if ads == nil or can == nil or vehicle == nil or vehicle.isDeleted or (can:getFillUnitFillLevel(1) or 0) < 0.001 then return nil end
    local info = ads.ADS_Canisters.getFluidInfo(can:getFillUnitFillType(1))
    if info == nil or ads.ADS_Consumables.getFluidRoomLiters == nil then return nil end
    local ok, room, capacity = pcall(ads.ADS_Consumables.getFluidRoomLiters, vehicle, info.consumableKey)
    if not ok or capacity == nil or capacity <= 0 then return nil end
    return string.format(txt("ose_canTarget"), vehicle:getFullName(), litres(math.max(capacity - room, 0)), litres(capacity))
end

--- client: where this machine's filler for the can's fluid is (ADS's own service point), and how far the player
--- stands from it. nil when ADS knows no such point. ADS only lets you pour from next to that point.
function OSE_Tub.getFiller(player, can, vehicle)
    local ads = getAdsPour()
    if ads == nil or ads.ADS_ServicePoints == nil or ads.ADS_ServicePoints.getInspectionFluidOffset == nil
        or ads.ADS_ServicePoints.getOffsetPosition == nil or can == nil or vehicle == nil or vehicle.isDeleted then return nil end
    local info = ads.ADS_Canisters.getFluidInfo(can:getFillUnitFillType(1))
    if info == nil then return nil end
    local ok, offset = pcall(ads.ADS_ServicePoints.getInspectionFluidOffset, vehicle, info.consumableKey)
    if not ok or offset == nil then return nil end
    local ok2, x, y, z = pcall(ads.ADS_ServicePoints.getOffsetPosition, vehicle, offset)
    if not ok2 or x == nil then return nil end
    local distance = nil
    if player ~= nil and player.rootNode ~= nil and entityExists(player.rootNode) then
        local px, py, pz = getWorldTranslation(player.rootNode)
        distance = MathUtil.vector3Length(px - x, py - y, pz - z)
    end
    return x, y, z, distance, info.consumableKey
end

--- the name of an ADS reason number, for the debug log
function OSE_Tub.adsReasonName(code)
    local ads = getAdsPour()
    if code == nil then return "none (pour allowed)" end
    if ads ~= nil and ads.ADS_Canisters.FEEDBACK ~= nil then
        for name, value in pairs(ads.ADS_Canisters.FEEDBACK) do
            if value == code then return name end
        end
    end
    return tostring(code)
end

--- client: start / stop pouring
function OSE_Tub.requestPour(handTool, vehicle, start)
    if handTool == nil or handTool.isDeleted then return end
    if g_server ~= nil then
        if start then
            OSE_Tub.startPourServer(g_localPlayer, handTool, vehicle, nil)
        else
            OSE_Tub.stopPourServer(handTool, nil)
        end
    else
        local event = OSE_CanEvent.new(OSE_CanEvent.TYPE.POUR, handTool)
        event.target, event.start = vehicle, start == true
        g_client:getServerConnection():sendEvent(event)
    end
end

function OSE_Tub.isPouringServer(handTool)
    return serverPours[handTool] ~= nil
end

function OSE_Tub.startPourServer(player, handTool, vehicle, connection)
    local ads = getAdsPour()
    if g_server == nil or ads == nil or handTool == nil or handTool.isDeleted or handTool.getOseCanVehicle == nil then return false end
    if serverPours[handTool] ~= nil then return false end
    local can = handTool:getOseCanVehicle()
    if player == nil or not OSE_Tub.isHeldBy(player, can) then return false end
    local reason, info = OSE_Tub.getPourBlock(player, can, vehicle)
    if reason ~= nil or info == nil then
        dbg("CAN server: pour refused (ADS reason %s)", tostring(reason))
        noteTo(player, connection, reason)
        return false
    end
    local state = ads.ADS_Consumables.getConsumableState(vehicle, info.consumableKey)
    local pour = {
        -- the field names ADS_Canisters.pourIntoVehicle / recordPourUse / syncPourLog read
        pourVehicle = vehicle, pourPlayer = player, pourConnection = connection,
        pourConsumableKey = info.consumableKey, pourTier = info.tier,
        pourIsReplacement = state ~= nil and state.manualReplacementPending == true,
        pourLogEntry = nil, pourOverflowNotified = false,
        syncTimer = 0, total = 0,
    }
    pour.sendOverflowFeedback = function(self) noteTo(self.pourPlayer, self.pourConnection, ads.ADS_Canisters.FEEDBACK.POUR_OVERFLOW) end
    serverPours[handTool] = pour
    handTool:raiseActive()
    dbg("CAN server: pouring %s into %s", info.consumableKey, vehicle:getFullName())
    return true
end

function OSE_Tub.stopPourServer(handTool, code)
    local pour = handTool ~= nil and serverPours[handTool] or nil
    if pour == nil then return end
    serverPours[handTool] = nil
    local ads = getAdsPour()
    if ads ~= nil then
        pcall(ads.ADS_Canisters.syncPourLog, pour)
        if pour.pourVehicle ~= nil and not pour.pourVehicle.isDeleted then pcall(ads.ADS_Consumables.raiseDirty, pour.pourVehicle) end
    end
    noteTo(pour.pourPlayer, pour.pourConnection, code)
    dbg("CAN server: pour ended, %.2f l went into the machine (ADS reason %s)", pour.total, tostring(code))
end

--- server, every frame of the hand tool while it pours
function OSE_Tub.updatePourServer(handTool, dt)
    local pour = serverPours[handTool]
    if pour == nil then return end
    local ads = getAdsPour()
    local can = handTool.getOseCanVehicle ~= nil and handTool:getOseCanVehicle() or nil
    if ads == nil or can == nil or can.isDeleted or not isAdsMachine(pour.pourVehicle) or handTool:getCarryingPlayer() ~= pour.pourPlayer then
        OSE_Tub.stopPourServer(handTool, nil)
        return
    end
    local reason, info = OSE_Tub.getPourBlock(pour.pourPlayer, can, pour.pourVehicle)
    if reason ~= nil or info == nil or info.consumableKey ~= pour.pourConsumableKey or info.tier ~= pour.pourTier then
        -- "empty" is the normal end of a pour: ADS's own "emptied" message, and the can STAYS
        if ads.ADS_Canisters.FEEDBACK ~= nil and reason == ads.ADS_Canisters.FEEDBACK.POUR_CANISTER_EMPTY then
            reason = ads.ADS_Canisters.FEEDBACK.POUR_CANISTER_EMPTIED
        end
        OSE_Tub.stopPourServer(handTool, reason)
        return
    end
    local rate = 0.4
    local rates = ads.ADS_Config ~= nil and ads.ADS_Config.HAND_TOOLS ~= nil and ads.ADS_Config.HAND_TOOLS.CANISTER_POUR_LITERS_PER_SECOND or nil
    if type(rates) == "table" then rate = tonumber(rates[pour.pourConsumableKey]) or rate elseif tonumber(rates) ~= nil then rate = tonumber(rates) end
    local canLiters = can:getFillUnitFillLevel(1) or 0
    local liters = math.min(rate * dt * 0.001, canLiters)
    if liters > 0 then
        local ok, added = pcall(ads.ADS_Canisters.pourIntoVehicle, pour, can, 1, can:getFillUnitFillType(1), pour.pourVehicle, liters, canLiters)
        if not ok then
            dbg("CAN server: ADS pour step FAILED: %s", tostring(added))
            OSE_Tub.stopPourServer(handTool, nil)
            return
        end
        pour.total = pour.total + (tonumber(added) or 0)
    end
    pour.syncTimer = pour.syncTimer + dt
    if pour.syncTimer >= 250 then            -- the machine's level reaches the clients 4 times a second while pouring
        pour.syncTimer = 0
        pcall(ads.ADS_Canisters.syncPourLog, pour)
        pcall(ads.ADS_Consumables.raiseDirty, pour.pourVehicle)
    end
    handTool:raiseActive()
end
