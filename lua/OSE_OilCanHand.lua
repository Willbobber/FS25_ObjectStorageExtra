-- Object Storage Extra - the oil can IN THE HAND (hand tool specialization "oseOilCanHand").
--
-- A firm grip, not the game's floating carry (2026-12-22): while a can is held the real can (a pallet-type
-- item, xml/oilCan<N>L.xml) is hidden and out of physics, and this hand tool shows it fixed in the player's hand.
-- The litres stay on the real can. The tool is never saved: on save / leaving the game the can is simply where it
-- was taken from. All rules (who may take it, where it is put down) are in OSE_Tub.lua - the server decides.
--
--   put-down key (the hand tool's second action)  -> the can is set down in front of the player
--   R at an oil drum stand                         -> fill the can from a drum (OSE_DrumStandUI / OSE_Tub.openFill)

OSE_OilCanHand = {}

local MOD_NAME = g_currentModName
local SPEC = "spec_" .. MOD_NAME .. ".oseOilCanHand"
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local function dbg(...) if OSE_Debug ~= nil then OSE_Debug.log(...) end end

local function getSpec(handTool)
    return handTool[SPEC]
end

local function isLocalOwner(handTool)
    local player = handTool:getCarryingPlayer()
    return player ~= nil and g_localPlayer ~= nil and player == g_localPlayer
end

--- server (plain function, called by OSE_Tub): the can is back in the world, this tool is on its way out
function OSE_OilCanHand.markReleased(handTool)
    local spec = getSpec(handTool)
    if spec ~= nil then spec.isReleased = true end
end

function OSE_OilCanHand.prerequisitesPresent(specializations)
    return true
end

function OSE_OilCanHand.registerFunctions(handToolType)
    SpecializationUtil.registerFunction(handToolType, "setOseCanVehicle", OSE_OilCanHand.setOseCanVehicle)
    SpecializationUtil.registerFunction(handToolType, "getOseCanVehicle", OSE_OilCanHand.getOseCanVehicle)
end

function OSE_OilCanHand.registerEventListeners(handToolType)
    SpecializationUtil.registerEventListener(handToolType, "onLoad", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onUpdate", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onDraw", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onWriteStream", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onReadStream", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onCarryingPlayerChanged", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onHeldEnd", OSE_OilCanHand)
    SpecializationUtil.registerEventListener(handToolType, "onRegisterActionEvents", OSE_OilCanHand)
end

function OSE_OilCanHand:onLoad(xmlFile, baseDirectory)
    local spec = self[SPEC] or {}
    self[SPEC] = spec
    spec.vehicle = nil               -- the real can
    spec.pendingVehicleId = nil      -- client: the can's network id until the can itself has arrived
    spec.isReleased = false          -- server: the can is back in the world, this tool is on its way out
    spec.releaseRequested = false    -- owner: put-down asked for
    spec.equipPending = false        -- owner: take it in the hand on the next update
    spec.releasePose = nil           -- owner: where to put it, taken when the holding ended

    -- pouring into a machine (owner side: what is aimed at, the key, the tilt of the can)
    spec.pourPivot = nil
    if self.i3dMappings ~= nil and self.i3dMappings["pourPivot"] ~= nil then
        spec.pourPivot = I3DUtil.indexToObject(self.components, "pourPivot", self.i3dMappings)
    end
    spec.pourEventId = nil
    spec.pourTarget = nil            -- the machine looked at (checked every 200 ms)
    spec.pourBlock = nil             -- ADS's reason number why it cannot be poured there, nil = it can
    spec.pourTimer = 0
    spec.pourWanted = false          -- the pour key is held and the server was asked
    spec.tilt = 0
    OSE_Tub.installAdsPourHook()
end

function OSE_OilCanHand:setOseCanVehicle(vehicle)
    getSpec(self).vehicle = vehicle
end

function OSE_OilCanHand:getOseCanVehicle()
    local spec = getSpec(self)
    return spec ~= nil and spec.vehicle or nil
end

---------------------------------------------------------------------------------------------------
-- network: a joining / other client learns which can this tool stands for, and hides that can

function OSE_OilCanHand:onWriteStream(streamId, connection)
    if connection:getIsServer() then return end
    NetworkUtil.writeNodeObject(streamId, getSpec(self).vehicle)
end

function OSE_OilCanHand:onReadStream(streamId, connection)
    if not connection:getIsServer() then return end
    getSpec(self).pendingVehicleId = NetworkUtil.readNodeObjectId(streamId)
    self:raiseActive()
end

---------------------------------------------------------------------------------------------------
-- holding

function OSE_OilCanHand:onCarryingPlayerChanged(player, lastPlayer)
    local spec = getSpec(self)
    if player ~= nil and g_localPlayer ~= nil and player == g_localPlayer and not spec.isReleased then
        spec.equipPending = true                 -- on the next update: the change of holder is still running
        self:raiseActive()
    end
    if self.isServer and player == nil and lastPlayer ~= nil and not spec.isReleased then
        OSE_Tub.onHandToolLostServer(self)       -- the player is gone: the can is back where it was taken
    end
end

-- switching to another tool, or getting into a vehicle, puts the can down: this tool only exists while it is held
function OSE_OilCanHand:onHeldEnd()
    local spec = getSpec(self)
    if isLocalOwner(self) then OSE_OilCanHand.stopPour(self) end
    if isLocalOwner(self) and not spec.isReleased and not spec.releaseRequested and spec.releasePose == nil then
        local x, y, z, rotY = OSE_Tub.getReleasePose(self:getCarryingPlayer())
        spec.releasePose = { x, y, z, rotY }
        self:raiseActive()
    end
end

function OSE_OilCanHand:onRegisterActionEvents()
    if not self:getIsActiveForInput(true) then return end
    local _, eventId = self:addActionEvent(InputAction.ACTIVATE_HANDTOOL_SECONDARY, self, OSE_OilCanHand.onPutDownAction, false, true, false, true, nil)
    if eventId ~= nil then
        g_inputBinding:setActionEventTextPriority(eventId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventText(eventId, txt("ose_canPutDown"))
        g_inputBinding:setActionEventActive(eventId, true)
    end
    -- the hand tool's main key: pour while it is held down. Only shown while a machine is looked at.
    local spec = getSpec(self)
    local _, pourId = self:addActionEvent(InputAction.ACTIVATE_HANDTOOL, self, OSE_OilCanHand.onPourAction, true, true, false, true, nil)
    spec.pourEventId = pourId
    if pourId ~= nil then
        g_inputBinding:setActionEventTextPriority(pourId, GS_PRIO_VERY_HIGH)
        g_inputBinding:setActionEventText(pourId, txt("ose_canPour"))
        g_inputBinding:setActionEventActive(pourId, true)
    end
end

function OSE_OilCanHand:onPutDownAction(actionName, inputValue)
    OSE_OilCanHand.stopPour(self)
    OSE_Tub.requestRelease(self)
end

function OSE_OilCanHand.stopPour(handTool)
    local spec = getSpec(handTool)
    if spec == nil or not spec.pourWanted then return end
    spec.pourWanted = false
    OSE_Tub.requestPour(handTool, nil, false)
end

function OSE_OilCanHand:onPourAction(actionName, inputValue)
    local spec = getSpec(self)
    if inputValue > 0 then
        if spec.pourWanted then return end
        -- what is aimed at is read again at the very moment of the press (not the last timed check)
        local can = spec.vehicle
        if can ~= nil and not can.isDeleted then
            spec.pourTarget = OSE_Tub.findPourTarget(self:getCarryingPlayer(), self)
            spec.pourBlock = spec.pourTarget ~= nil and OSE_Tub.getPourBlock(self:getCarryingPlayer(), can, spec.pourTarget) or nil
        end
        if spec.pourTarget == nil then
            dbg("CAN pour key pressed: nothing aimed at (ADS gives no filler point under the aim)")
            return
        end
        dbg("CAN pour key pressed: target %s, ADS says: %s", spec.pourTarget:getFullName(), OSE_Tub.adsReasonName(spec.pourBlock))
        if spec.pourBlock ~= nil then
            OSE_Tub.showAdsNote(spec.pourBlock)          -- ADS's own words for why not
            return
        end
        spec.pourWanted = true
        OSE_Tub.requestPour(self, spec.pourTarget, true)
    else
        if spec.pourWanted then dbg("CAN pour key RELEASED by the player") end
        OSE_OilCanHand.stopPour(self)
    end
end

--- the machine the local owner is pouring into right now, or nil (for the pour panel)
function OSE_OilCanHand.getLocalPourTarget(handTool)
    local spec = getSpec(handTool)
    if spec == nil or not spec.pourWanted or spec.pourTarget == nil or spec.pourTarget.isDeleted then return nil end
    return spec.pourTarget, spec.vehicle
end

-- owner, while the can is held: what is aimed at, the key's text, the tilt
local function updatePourOwner(self, spec, dt)
    local can = spec.vehicle
    spec.pourTimer = spec.pourTimer + dt
    -- WHAT is aimed at is followed every frame (ADS's own answer is cheap), so the key never lags behind the aim;
    -- the rule check, the filler distance and the log line only every 200 ms or when the aim changes.
    local target = nil
    if can ~= nil and not can.isDeleted and self:getIsHeld() and (OSE_Tub.adsHooked or spec.pourTimer >= 200) then
        target = OSE_Tub.findPourTarget(self:getCarryingPlayer(), self)
    elseif not OSE_Tub.adsHooked then
        target = spec.pourTarget
    end
    if spec.pourTimer >= 200 or target ~= spec.pourTarget then
        spec.pourTimer = 0
        local block = nil
        if target ~= nil then block = OSE_Tub.getPourBlock(self:getCarryingPlayer(), can, target) end
        spec.hintText, spec.hintIcon = nil, nil
        if target ~= nil and block == nil then spec.hintText, spec.hintIcon = OSE_Tub.getAdsHint(can, target) end
        local fx, fy, fz, fDistance, fKey = nil, nil, nil, nil, nil
        if target ~= nil then fx, fy, fz, fDistance, fKey = OSE_Tub.getFiller(self:getCarryingPlayer(), can, target) end
        spec.filler = fx ~= nil and { fx, fy, fz, fDistance } or nil
        if OSE_Debug ~= nil then
            -- written only when something CHANGES (distance in half-metre steps)
            OSE_Debug.change("CAN aim", "%s", target == nil and "no machine" or string.format("%s | can: %s | ADS says: %s | %s filler: %s",
                target:getFullName(), OSE_Tub.describe(can), OSE_Tub.adsReasonName(block), tostring(fKey),
                fx == nil and "ADS KNOWS NO FILLER POINT" or string.format("%.1f m from the player", math.floor((fDistance or 0) * 2 + 0.5) / 2)))
        end
        spec.pourTarget, spec.pourBlock = target, block
        if spec.pourEventId ~= nil then
            -- the key itself is ALWAYS live while the can is held (the press reads the aim again), only its help line comes and goes
            g_inputBinding:setActionEventActive(spec.pourEventId, true)
            g_inputBinding:setActionEventTextVisibility(spec.pourEventId, target ~= nil and spec.hintText == nil)
            if target ~= nil then g_inputBinding:setActionEventText(spec.pourEventId, string.format(txt("ose_canPourInto"), target:getFullName())) end
        end
        -- the pour ends when the aim leaves the machine, it becomes blocked (engine started, walked away) or the can is empty
        if spec.pourWanted and (target == nil or block ~= nil) then
            dbg("CAN pour stopped by the can itself: %s", target == nil and "the aim left the filler point" or ("ADS says " .. OSE_Tub.adsReasonName(block)))
            spec.pourWanted = false
            OSE_Tub.requestPour(self, nil, false)
        end
    end
    -- the can tips towards its spout while pouring (seen by the holder only)
    if spec.pourPivot ~= nil then
        local wanted = spec.pourWanted and 1 or 0
        if spec.tilt ~= wanted then
            local step = dt / 350
            spec.tilt = wanted > spec.tilt and math.min(spec.tilt + step, 1) or math.max(spec.tilt - step, 0)
            setRotation(spec.pourPivot, 0, 0, math.rad(55) * spec.tilt)
        end
    end
end

function OSE_OilCanHand:onUpdate(dt)
    local spec = getSpec(self)

    if spec.pendingVehicleId ~= nil then
        local vehicle = NetworkUtil.getObject(spec.pendingVehicleId)
        if vehicle ~= nil and vehicle.components ~= nil and (vehicle.getIsSynchronized == nil or vehicle:getIsSynchronized()) then
            spec.vehicle = vehicle
            spec.pendingVehicleId = nil
            if not spec.isReleased then OSE_Tub.applyPark(vehicle, true) end
        else
            self:raiseActive()
        end
    end

    if spec.releasePose ~= nil then
        local pose = spec.releasePose
        spec.releasePose = nil
        if isLocalOwner(self) and not spec.isReleased and not self:getIsHeld() then
            OSE_Tub.requestRelease(self, pose[1] ~= nil and pose or nil)
        end
    end

    if spec.equipPending then
        local player = self:getCarryingPlayer()
        if player == nil or player ~= g_localPlayer or spec.isReleased then
            spec.equipPending = false
        elseif self:getIsSynchronized() then
            spec.equipPending = false
            if player.currentHandTool ~= self then player:setCurrentHandTool(self) end
            dbg("CAN in the hand (hand tool taken as current tool)")
        else
            self:raiseActive()
        end
    end

    if isLocalOwner(self) and not spec.isReleased then
        updatePourOwner(self, spec, dt)
        self:raiseActive()                       -- aimed at / tilt are followed every frame while it is in the hand
    end
    if self.isServer then OSE_Tub.updatePourServer(self, dt) end

    if self.isServer and spec.vehicle ~= nil and spec.vehicle.isDeleted and not spec.isReleased then
        spec.isReleased = true                   -- the can was sold / removed: nothing to put back
        OSE_Tub.deleteHandToolLater(self)
    end
end

-- what is in the can, shown while it is held
function OSE_OilCanHand:onDraw()
    if not isLocalOwner(self) or g_currentMission == nil then return end
    local vehicle = getSpec(self).vehicle
    if vehicle == nil or vehicle.isDeleted or vehicle.getFillUnitFillLevel == nil then return end
    g_currentMission:addExtraPrintText(OSE_Tub.describe(vehicle))
    local spec = getSpec(self)
    -- the small aiming circle: the game only draws it for empty hands. ADS 0.13 draws it for any tool that answers
    -- its getHeldPourFluid with fluid (our hook), so the can draws the hands' own circle itself only when ADS does
    -- not: an empty can, or an older ADS (first person only, as ADS does)
    local player = self:getCarryingPlayer()
    local ads = OSE_Interact ~= nil and OSE_Interact.getAds() or nil
    local adsDraws = false
    if OSE_Tub.adsHooked and ads ~= nil and ads.ADS_Canisters ~= nil and ads.ADS_Canisters.getHeldPourKey ~= nil
        and ads.ADS_Canisters.fillCanister ~= nil then            -- fillCanister: only in the ADS that draws it (0.13.3+)
        local ok, key = pcall(ads.ADS_Canisters.getHeldPourKey, self)
        adsDraws = ok and key ~= nil
    end
    if not adsDraws and player ~= nil and player.camera ~= nil and player.camera.isFirstPerson and player.hands ~= nil
        and not g_gui:getIsGuiVisible() then
        local hands = player.hands.spec_hands
        if hands ~= nil and hands.crosshair ~= nil then hands.crosshair:render() end
    end
    if spec.pourTarget ~= nil and not spec.pourTarget.isDeleted then
        -- ADS's own bottom line "POUR - Top up engine oil in <machine>", exactly as for an ADS tub
        local shown = spec.hintText ~= nil and OSE_Tub.showAdsContext(spec.hintText, spec.hintIcon, txt("ose_canPour"))
        if not shown then
            local line = OSE_Tub.describeTarget(vehicle, spec.pourTarget)   -- fallback: the machine's level of that fluid
            if line ~= nil then g_currentMission:addExtraPrintText(line) end
        end
        -- ADS only lets you pour from next to the filler of that fluid: show where it is and how far away
        local filler = spec.filler
        if filler ~= nil and not OSE_Tub.adsHooked then       -- with the hook ADS draws its own filler pop-up
            local near = spec.pourBlock == nil
            if not near and filler[4] ~= nil then
                g_currentMission:addExtraPrintText(string.format(txt("ose_canGoToFiller"), filler[4]))
            end
            if Utils.renderTextAtWorldPosition ~= nil then
                Utils.renderTextAtWorldPosition(filler[1], filler[2], filler[3], txt(near and "ose_canFillerHere" or "ose_canFillerMark"), getCorrectTextSize(0.016), 0)
            end
        end
    end
end
