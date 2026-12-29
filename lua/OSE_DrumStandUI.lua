-- Object Storage Extra - oil drum stand: network event, the R prompt at the stand, and the stand's menu.
-- (The stand itself, its spots and the server rules are in OSE_DrumStand.lua.)
--
--   R at a drum stand  -> the menu: one row per spot. An EMPTY spot offers every drum standing in the marked area in
--                         front (drum pallets, the oil dispenser trolley); a spot WITH a drum offers every pallet /
--                         trolley there that can take it back. "Apply" does the rows that were changed.
--
-- OSE_DrumStandEvent:
--   ADD    client -> server : put the drum on this place of this pallet / loose drum / trolley on this spot
--   TAKE   client -> server : put this spot's drum on this vacant place of this pallet / trolley (no vehicle: floor)
--   FILL   client -> server : fill the can in my hand (ours or an ADS canister) from this spot's drum
--   STATE  server -> all clients : what this spot holds now
--   FAIL   server -> the asking client : why not (a text key)
-- WHO asks is always taken from the connection.

local MOD_NAME = g_currentModName
local MOD_DIR = g_currentModDirectory
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local function dbg(...) if OSE_Debug ~= nil then OSE_Debug.log(...) end end

---------------------------------------------------------------------------------------------------
-- event

OSE_DrumStandEvent = {}
local OSE_DrumStandEvent_mt = Class(OSE_DrumStandEvent, Event)
InitEventClass(OSE_DrumStandEvent, "OSE_DrumStandEvent")

OSE_DrumStandEvent.TYPE = { ADD = 1, TAKE = 2, STATE = 3, FAIL = 4, FILL = 5 }   -- FILL: a spot's drum -> the tub in the hand

function OSE_DrumStandEvent.newFill(stand, index, tub)
    local self = Event.new(OSE_DrumStandEvent_mt)
    self.type, self.stand, self.index, self.vehicle = OSE_DrumStandEvent.TYPE.FILL, stand, index, tub
    return self
end

function OSE_DrumStandEvent.emptyNew()
    return Event.new(OSE_DrumStandEvent_mt)
end

-- x, z: TAKE onto the floor only - the place the player pointed at
function OSE_DrumStandEvent.newRequest(stand, index, isAdd, vehicle, place, x, z)
    local self = OSE_DrumStandEvent.emptyNew()
    self.type = isAdd and OSE_DrumStandEvent.TYPE.ADD or OSE_DrumStandEvent.TYPE.TAKE
    self.stand, self.index, self.vehicle, self.place = stand, index, vehicle, place
    self.x, self.z = x, z
    return self
end

function OSE_DrumStandEvent.newState(stand, index)
    local self = OSE_DrumStandEvent.emptyNew()
    self.type, self.stand, self.index = OSE_DrumStandEvent.TYPE.STATE, stand, index
    return self
end

function OSE_DrumStandEvent.newFail(stand, index, key)
    local self = OSE_DrumStandEvent.emptyNew()
    self.type, self.stand, self.index, self.key = OSE_DrumStandEvent.TYPE.FAIL, stand, index, key
    return self
end

function OSE_DrumStandEvent:writeStream(streamId, connection)
    local T = OSE_DrumStandEvent.TYPE
    streamWriteUInt8(streamId, self.type)
    NetworkUtil.writeNodeObject(streamId, self.stand)
    streamWriteUInt8(streamId, self.index or 0)
    if self.type == T.ADD or self.type == T.TAKE or self.type == T.FILL then
        NetworkUtil.writeNodeObject(streamId, self.vehicle)
        streamWriteUInt8(streamId, self.place or 0)
        if self.type == T.TAKE and streamWriteBool(streamId, self.x ~= nil and self.z ~= nil) then
            streamWriteFloat32(streamId, self.x)
            streamWriteFloat32(streamId, self.z)
        end
    elseif self.type == T.STATE then
        OSE_DrumStand.writeSlot(streamId, self.stand ~= nil and self.stand.getOseDrumSlot ~= nil and self.stand:getOseDrumSlot(self.index) or nil)
    elseif self.type == T.FAIL then
        streamWriteString(streamId, self.key or "ose_drumFailed")
    end
end

function OSE_DrumStandEvent:readStream(streamId, connection)
    local T = OSE_DrumStandEvent.TYPE
    self.type = streamReadUInt8(streamId)
    self.stand = NetworkUtil.readNodeObject(streamId)
    self.index = streamReadUInt8(streamId)
    if self.type == T.ADD or self.type == T.TAKE or self.type == T.FILL then
        self.vehicle = NetworkUtil.readNodeObject(streamId)
        self.place = streamReadUInt8(streamId)
        if self.type == T.TAKE and streamReadBool(streamId) then
            self.x = streamReadFloat32(streamId)
            self.z = streamReadFloat32(streamId)
        end
    elseif self.type == T.STATE then
        self.slot = OSE_DrumStand.readSlot(streamId)
    elseif self.type == T.FAIL then
        self.key = streamReadString(streamId)
    end
    self:run(connection)
end

function OSE_DrumStandEvent:run(connection)
    local T = OSE_DrumStandEvent.TYPE
    if connection:getIsServer() then
        -- on a client
        if self.type == T.STATE and self.stand ~= nil and self.stand.setOseDrumSlot ~= nil then
            self.stand:setOseDrumSlot(self.index, self.slot)
            OSE_DrumStandUI.target = nil                       -- what R offers is worked out again
        elseif self.type == T.FAIL then
            OSE_DrumStandUI.showFail(self.key)
            OSE_DrumStandUI.target = nil
        end
        return
    end
    -- on the server: a client asks
    local mission = g_currentMission
    local player = mission ~= nil and mission.connectionsToPlayer ~= nil and mission.connectionsToPlayer[connection] or nil
    local key
    if self.type == T.ADD then
        key = OSE_DrumStand.addServer(player, self.stand, self.index, self.vehicle, self.place)
    elseif self.type == T.TAKE then
        key = OSE_DrumStand.takeServer(player, self.stand, self.index, self.vehicle, self.place, self.x, self.z)
    elseif self.type == T.FILL then
        key = OSE_DrumStand.fillTubServer(player, self.stand, self.index, self.vehicle)
    else
        return
    end
    if key ~= nil then
        connection:sendEvent(OSE_DrumStandEvent.newFail(self.stand, self.index, key))
    end
end

---------------------------------------------------------------------------------------------------
-- the keys at a stand (2026-12-29: the way ADS does its drum trolley - no menu)
--
--   look at an EMPTY spot, R        the drum standing nearest to you (on a pallet, a single drum, on the trolley;
--                                   anywhere within OSE_DrumStand.NEAR_RANGE of the stand) goes onto that spot
--   look at a spot WITH a drum, R   an outline of the drum follows where you look on the floor: green = it can
--                                   stand there, red = it cannot. Left mouse button sets the drum down there as an
--                                   ADS single drum (ADS's own keys then put it on a pallet / the trolley). R cancels.
--   one of our cans / an ADS canister in the hand, R   fill it from the drum looked at (OSE_Tub.requestFill)
--
-- The spot looked at is named above it. Work per frame only while the player stands at a stand.

OSE_DrumStandUI = {}
OSE_DrumStandUI.timer = 0
OSE_DrumStandUI.stand = nil          -- the stand the local player stands at (checked every 250 ms)
OSE_DrumStandUI.target = nil         -- what R does right now: { kind = "fill" | "add" | "take" | "none", index, c, drum, text, label }
OSE_DrumStandUI.placing = nil        -- choosing the floor place: { stand, index, x, y, z, reason }
local CHECK_MS = 250
local GHOST_I3D = "objects/oilBarrel/drumGhost.i3d"     -- inside the ADS mod: its own drum outline (free, then blocked)
local ghost, ghostSharedId = nil, nil

function OSE_DrumStandUI.showFail(key)
    if g_currentMission ~= nil then
        g_currentMission:showBlinkingWarning(txt(key or "ose_drumFailed"), 4000)
    end
end

--- ask the server to move one drum (isAdd: place of a pallet / trolley -> spot; else spot -> place, or with
-- vehicle == nil onto the floor at x z)
function OSE_DrumStandUI.request(stand, index, isAdd, vehicle, place, x, z)
    dbg("DRUMSTAND ask: spot %d %s (place %s%s)", index, isAdd and "ADD" or "TAKE", tostring(place),
        x ~= nil and string.format(", floor %.2f %.2f", x, z) or "")
    if g_server ~= nil then
        local key
        if isAdd then
            key = OSE_DrumStand.addServer(g_localPlayer, stand, index, vehicle, place)
        else
            key = OSE_DrumStand.takeServer(g_localPlayer, stand, index, vehicle, place, x, z)
        end
        if key ~= nil then OSE_DrumStandUI.showFail(key) end
        OSE_DrumStandUI.target = nil
    else
        g_client:getServerConnection():sendEvent(OSE_DrumStandEvent.newRequest(stand, index, isAdd, vehicle, place, x, z))
    end
end

local function fluidTitle(fillTypeIndex)
    local fillType = fillTypeIndex ~= nil and g_fillTypeManager:getFillTypeByIndex(fillTypeIndex) or nil
    return fillType ~= nil and fillType.title or "?"
end

local function drumText(fillTypeIndex, liters)
    if fillTypeIndex == nil then return txt("ose_drumEmptyDrum") end
    return string.format("%s %d l", fluidTitle(fillTypeIndex), math.floor((liters or 0) + 0.5))
end

local function slotText(slot)
    if slot == nil then return txt("ose_drumSpotFree") end
    if OSE_DrumStand.isEmptyDrum(slot) then return txt("ose_drumEmptyDrum") end
    return drumText(g_fillTypeManager:getFillTypeIndexByName(slot.fillType), slot.liters)
end

-- where the player looks: origin and direction
local function lookRay(player)
    if player.targeter ~= nil and player.targeter.getLastLookRay ~= nil then
        local x, y, z, dx, dy, dz = player.targeter:getLastLookRay()
        if x ~= nil and dx ~= nil then return x, y, z, dx, dy, dz end
    end
    local cam = player.camera ~= nil and player.camera:getCurrentCameraNode() or nil
    if cam == nil then return nil end
    local x, y, z = getWorldTranslation(cam)
    local dx, dy, dz = localDirectionToWorld(cam, 0, 0, -1)
    return x, y, z, dx, dy, dz
end

-- the spot the player looks at: the one whose cradle is closest to the line of sight
local function aimedSpot(stand, player)
    local spec = stand[OSE_DrumStand.SPEC_NAME]
    local x, y, z, dx, dy, dz = lookRay(player)
    if x == nil or spec == nil or spec.drumNodes == nil then return nil end
    local best, bestDistance = nil, nil
    for i = 1, OSE_DrumStand.NUM_SLOTS do
        local node = spec.drumNodes[i]
        if node ~= nil and entityExists(node) then
            local nx, ny, nz = getWorldTranslation(node)
            local along = math.max((nx - x) * dx + (ny - y) * dy + (nz - z) * dz, 0)
            local distance = MathUtil.vector3Length(x + dx * along - nx, y + dy * along - ny, z + dz * along - nz)
            if bestDistance == nil or distance < bestDistance then best, bestDistance = i, distance end
        end
    end
    return best
end

-- what R does for this player at this stand right now
local function computeTarget(stand, player, index)
    local tub = OSE_DrumStand.getHeldCan(player)
    if tub ~= nil then
        -- a can in the hand: R fills it from the drum looked at (no menu)
        if index == nil then return { kind = "nofill", reason = "ose_tubNoDrums", text = txt("ose_tubFillKey") } end
        local slot = stand:getOseDrumSlot(index)
        local label = string.format(txt("ose_drumSpotLabel"), index, slotText(slot))
        local amount, reason = OSE_DrumStand.getTubFill(slot, tub)
        if amount > 0 then
            return { kind = "fill", index = index, label = label,
                text = string.format(txt("ose_tubKeyFill"), index, fluidTitle(g_fillTypeManager:getFillTypeIndexByName(slot.fillType)), amount) }
        end
        reason = reason or "ose_drumFailed"
        return { kind = "nofill", index = index, label = label, reason = reason, text = string.format(txt("ose_tubKeyNoFill"), index, txt(reason)) }
    end
    if index == nil then return { kind = "none", text = txt("ose_drumKey") } end
    local slot = stand:getOseDrumSlot(index)
    local label = string.format(txt("ose_drumSpotLabel"), index, slotText(slot))
    if slot ~= nil then
        return { kind = "take", index = index, label = label, text = string.format(txt("ose_drumKeyTake"), index) }
    end
    local px, py, pz = getWorldTranslation(player.rootNode)
    local c, drum = OSE_DrumStand.findNearestDrum(stand, px, py, pz)
    if c == nil then
        return { kind = "none", index = index, label = label, text = string.format(txt("ose_drumKeyNone"), index) }
    end
    return { kind = "add", index = index, label = label, c = c, drum = drum,
        text = string.format(txt("ose_drumKeyAdd"), drumText(drum.fillTypeIndex, drum.liters), index) }
end

---------------------------------------------------------------------------------------------------
-- choosing the place on the floor

local function hideGhost()
    if ghost ~= nil and entityExists(ghost) then setVisibility(ghost, false) end
end

local function showGhost(placing)
    if ghost == nil then
        local dir = g_modNameToDirectory ~= nil and g_modNameToDirectory[OSE_DrumStand.ADS_MOD] or nil
        local filename = dir ~= nil and (dir .. GHOST_I3D) or nil
        if filename == nil or not fileExists(filename) then
            OSE_Debug.change("DRUMSTAND ghost", "DRUMSTAND no ADS drum outline (%s): placing goes on without it", tostring(filename))
            return
        end
        local root, sharedId = g_i3DManager:loadSharedI3DFile(filename, false, false)
        if root == nil or root == 0 then return end
        link(getRootNode(), root)
        ghost, ghostSharedId = root, sharedId
        dbg("DRUMSTAND drum outline loaded (%d part(s))", getNumOfChildren(root))
    end
    setWorldTranslation(ghost, placing.x, placing.y, placing.z)
    -- ADS's model: the first part is the outline on free ground, the second the blocked one
    if getNumOfChildren(ghost) >= 2 then
        setVisibility(getChildAt(ghost, 0), placing.reason == nil)
        setVisibility(getChildAt(ghost, 1), placing.reason ~= nil)
    end
    setVisibility(ghost, true)
end

function OSE_DrumStandUI.cancelPlacing(why)
    if OSE_DrumStandUI.placing ~= nil then dbg("DRUMSTAND placing ended: %s", tostring(why)) end
    OSE_DrumStandUI.placing = nil
    hideGhost()
end

local function deleteGhost()
    if ghost ~= nil then
        if entityExists(ghost) then delete(ghost) end
        if ghostSharedId ~= nil then g_i3DManager:releaseSharedI3DFile(ghostSharedId) end
        ghost, ghostSharedId = nil, nil
    end
end

-- may the placing go on? (still on foot at the stand, nothing in the way, the drum still on its spot)
local function canPlace(placing, player)
    local stand = placing.stand
    if player == nil or player.rootNode == nil or player:getCurrentVehicle() ~= nil or stand == nil or stand.isDeleted
        or stand:getOseDrumSlot(placing.index) == nil
        or g_inputBinding:getContextName() ~= PlayerInputComponent.INPUT_CONTEXT_NAME
        or (g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible())
        or OSE_DrumStand.getHeldCan(player) ~= nil then
        return false
    end
    local px, py, pz = getWorldTranslation(player.rootNode)
    return OSE_Registry.isAtRack(stand, px, py, pz, 1.5)
end

-- the point on the stand's floor the player looks at, pulled back into the range a drum may be set down in
local function updateSpot(placing, player)
    local stand = placing.stand
    local x, y, z, dx, dy, dz = lookRay(player)
    if x == nil then return false end
    local sx, sy, sz = getWorldTranslation(stand.rootNode)
    local reach = 8
    if dy < -0.001 then reach = math.min(reach, math.max((sy - y) / dy, 0)) end
    local wx, wz = x + dx * reach, z + dz * reach
    local lx, _, lz = worldToLocal(stand.rootNode, wx, sy, wz)
    local ox, oz = lx, lz - OSE_DrumStand.FLOOR_Z
    local distance = math.sqrt(ox * ox + oz * oz)
    if distance > OSE_DrumStand.FLOOR_RANGE then
        ox, oz = ox * OSE_DrumStand.FLOOR_RANGE / distance, oz * OSE_DrumStand.FLOOR_RANGE / distance
        wx, _, wz = localToWorld(stand.rootNode, ox, 0, oz + OSE_DrumStand.FLOOR_Z)
    end
    local floorY, reason = OSE_DrumStand.getFloorSpot(stand, wx, wz)
    placing.x, placing.y, placing.z, placing.reason = wx, floorY or sy, wz, reason
    OSE_Debug.change("DRUMSTAND place", "DRUMSTAND placing: %s", reason == nil and "free floor" or ("NOT here (" .. tostring(reason) .. ")"))
    return true
end

function OSE_DrumStandUI.startPlacing(stand, index)
    local placing = { stand = stand, index = index }
    if not canPlace(placing, g_localPlayer) or not updateSpot(placing, g_localPlayer) then
        dbg("DRUMSTAND placing not started (spot %d)", index)
        return false
    end
    OSE_DrumStandUI.placing = placing
    dbg("DRUMSTAND placing started: the drum of spot %d", index)
    showGhost(placing)
    return true
end

-- every frame while a place is being chosen
local function updatePlacing(player)
    local placing = OSE_DrumStandUI.placing
    if not canPlace(placing, player) or not updateSpot(placing, player) then
        OSE_DrumStandUI.cancelPlacing("left the stand / hands or screen busy / drum gone")
        return
    end
    showGhost(placing)
    g_currentMission:addExtraPrintText(string.format(txt("ose_drumPlaceWhat"), placing.index, slotText(placing.stand:getOseDrumSlot(placing.index))))
    g_currentMission:addExtraPrintText(txt(placing.reason == nil and "ose_drumPlaceHint" or "ose_drumPlaceBlocked"))
end

--- the left mouse button while a place is being chosen: set the drum down there
function OSE_DrumStandUI.confirmPlacing()
    local placing = OSE_DrumStandUI.placing
    if placing == nil then return end
    if not canPlace(placing, g_localPlayer) or not updateSpot(placing, g_localPlayer) then
        OSE_DrumStandUI.cancelPlacing("confirm: no longer possible")
        return
    end
    if placing.reason ~= nil then
        dbg("DRUMSTAND placing: click refused (%s)", tostring(placing.reason))
        OSE_DrumStandUI.showFail("ose_drumNoFloor")
        return
    end
    local stand, index, x, z = placing.stand, placing.index, placing.x, placing.z
    OSE_DrumStandUI.cancelPlacing("confirmed")
    OSE_DrumStandUI.request(stand, index, false, nil, nil, x, z)
end

---------------------------------------------------------------------------------------------------
-- the game's R prompt. One object for all stands: it always means "the stand I am standing at".
OSE_DrumStandUI.activatable = {
    activateText = "",
    getIsActivatable = function()
        local stand = OSE_DrumStandUI.stand
        if stand == nil or stand.isDeleted or g_localPlayer == nil or g_localPlayer:getCurrentVehicle() ~= nil then return false end
        local target = OSE_DrumStandUI.target
        OSE_DrumStandUI.activatable.activateText = OSE_DrumStandUI.placing ~= nil and txt("ose_drumKeyCancel")
            or (target ~= nil and target.text or txt("ose_drumKey"))
        return true
    end,
    getDistance = function(_, x, y, z)
        local stand = OSE_DrumStandUI.stand
        if stand == nil or stand.isDeleted or stand.rootNode == nil or not entityExists(stand.rootNode) then return math.huge end
        local sx, sy, sz = getWorldTranslation(stand.rootNode)
        return MathUtil.vector3Length(x - sx, y - sy, z - sz)
    end,
    run = function()
        local stand = OSE_DrumStandUI.stand
        if stand == nil or stand.isDeleted then return end
        if OSE_DrumStandUI.placing ~= nil then
            OSE_DrumStandUI.cancelPlacing("R pressed")
            return
        end
        if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canPlayerAccess(stand) then
            OSE_DrumStandUI.showFail("ose_drumNoAccess")
            return
        end
        local player = g_localPlayer
        local tub = OSE_DrumStand.getHeldCan(player)
        -- worked out fresh for the key press, so it is never an old answer
        local target = computeTarget(stand, player, aimedSpot(stand, player))
        dbg("DRUMSTAND R: %s (spot %s)", tostring(target.kind), tostring(target.index))
        if target.kind == "fill" then
            OSE_Tub.requestFill(stand, target.index, tub)
        elseif target.kind == "nofill" then
            OSE_DrumStandUI.showFail(target.reason)
        elseif target.kind == "take" then
            OSE_DrumStandUI.startPlacing(stand, target.index)
        elseif target.kind == "add" then
            OSE_DrumStandUI.request(stand, target.index, true, target.c.vehicle, target.drum.place)
        elseif not OSE_DrumStand.hasDrumModel() then
            OSE_DrumStandUI.showFail(OSE_DrumStand.getAds() == nil and "ose_drumNoAds" or "ose_drumOldAds")
        else
            OSE_DrumStandUI.showFail("ose_drumNothingNear")
        end
    end,
}

local function setStand(stand)
    local old = OSE_DrumStandUI.stand
    if old == stand then return end
    OSE_DrumStandUI.stand = stand
    OSE_DrumStandUI.target = nil
    local system = g_currentMission ~= nil and g_currentMission.activatableObjectsSystem or nil
    if system == nil then return end
    if stand ~= nil then
        OSE_DrumStandUI.activatable.activateText = txt("ose_drumKey")
        if old == nil then system:addActivatable(OSE_DrumStandUI.activatable) end
        dbg("DRUMSTAND standing at a drum stand: R prompt offered")
    else
        system:removeActivatable(OSE_DrumStandUI.activatable)
        dbg("DRUMSTAND left the drum stand")
    end
end

-- Which stand: one rectangle test per stand every 250 ms, and only while a stand exists.
-- Per frame only while standing at one: which spot is looked at (three points), and the outline while placing.
function OSE_DrumStandUI:update(dt)
    local player = g_localPlayer
    if OSE_DrumStandUI.placing ~= nil then updatePlacing(player) end

    OSE_DrumStandUI.timer = OSE_DrumStandUI.timer + dt
    if OSE_DrumStandUI.timer >= CHECK_MS then
        OSE_DrumStandUI.timer = 0
        local stand = nil
        if player ~= nil and player.rootNode ~= nil and player:getCurrentVehicle() == nil
            and g_inputBinding:getContextName() == PlayerInputComponent.INPUT_CONTEXT_NAME
            and (OSE_Placer == nil or OSE_Placer.active == nil) then
            local px, py, pz = getWorldTranslation(player.rootNode)
            stand = OSE_Registry.getStandAt(px, py, pz)
            -- while a place is being chosen the player may step a little out of the marked area
            if stand == nil and OSE_DrumStandUI.placing ~= nil then stand = OSE_DrumStandUI.placing.stand end
        end
        setStand(stand)
        OSE_DrumStandUI.target = nil            -- drums near the stand may have moved: work it out again
    end

    local stand = OSE_DrumStandUI.stand
    if stand ~= nil and not stand.isDeleted and player ~= nil and player.rootNode ~= nil and OSE_DrumStandUI.placing == nil then
        local index = aimedSpot(stand, player)
        local target = OSE_DrumStandUI.target
        if target == nil or target.aimed ~= index then
            target = computeTarget(stand, player, index)
            target.aimed = index
            OSE_DrumStandUI.target = target
            OSE_Debug.change("DRUMSTAND target", "DRUMSTAND looking at spot %s: R = %s", tostring(index), tostring(target.kind))
        end
    end
end

PlayerInputComponent.registerActionEvents = Utils.appendedFunction(PlayerInputComponent.registerActionEvents, function(self)
    if not self.player.isOwner then return end
    if not OSE_DrumStandUI.updating and g_currentMission ~= nil then
        g_currentMission:addUpdateable(OSE_DrumStandUI)
        OSE_DrumStandUI.updating = true
    end
end)

---------------------------------------------------------------------------------------------------
-- drawing (the name of the spot looked at) and the left mouse button (raw mouse event, as in OSE_Placer: on foot
-- the left button already belongs to the game's own "use hand tool" action)
OSE_DrumStandListener = {}
function OSE_DrumStandListener:loadMap() end
function OSE_DrumStandListener:deleteMap()
    OSE_DrumStandUI.cancelPlacing("map closed")
    deleteGhost()
    OSE_DrumStandUI.stand, OSE_DrumStandUI.target, OSE_DrumStandUI.updating = nil, nil, false
end
function OSE_DrumStandListener:update() end
function OSE_DrumStandListener:keyEvent() end

function OSE_DrumStandListener:draw()
    local stand, target = OSE_DrumStandUI.stand, OSE_DrumStandUI.target
    if stand == nil or stand.isDeleted or target == nil or target.label == nil or target.index == nil or OSE_DrumStandUI.placing ~= nil then return end
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then return end
    local spec = stand[OSE_DrumStand.SPEC_NAME]
    local node = spec ~= nil and spec.drumNodes ~= nil and spec.drumNodes[target.index] or nil
    if node == nil or not entityExists(node) or Utils.renderTextAtWorldPosition == nil then return end
    local x, y, z = getWorldTranslation(node)
    pcall(Utils.renderTextAtWorldPosition, x, y + 0.45, z, target.label, getCorrectTextSize(0.016), 0)
end

function OSE_DrumStandListener:mouseEvent(posX, posY, isDown, isUp, button)
    if OSE_DrumStandUI.placing == nil or not isDown or button ~= Input.MOUSE_BUTTON_LEFT then return end
    if g_inputBinding:getContextName() ~= PlayerInputComponent.INPUT_CONTEXT_NAME then return end
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then return end
    OSE_DrumStandUI.confirmPlacing()
end
addModEventListener(OSE_DrumStandListener)
