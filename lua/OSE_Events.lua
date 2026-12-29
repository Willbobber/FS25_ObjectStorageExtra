-- Object Storage Extra - network events. The server decides everything; clients only ask and get an answer.
--
-- One event class, OSE_RackEvent, with an action:
--   DEPOSIT   client -> server : put the part I hold onto this rack
--   WITHDRAW  client -> server : give me one of these (part xml, size grade, board) into my hand
--   SETUP     client -> server : this board accepts this set (bit mask)   server -> all clients : it was set
--   MARKER    client -> server : show / hide this rack's floor marker   server -> all clients : it was set
--   RESULT    server -> client : result code for the player who asked
--   NOTICE    server -> all clients : an item set down at this rack was not taken in (why + its name);
--                                     shown only to players standing near that rack
-- WHO asks is always taken from the connection, and WHAT they hold is read on the server - never from the payload.
OSE_RackEvent = {}
local OSE_RackEvent_mt = Class(OSE_RackEvent, Event)
InitEventClass(OSE_RackEvent, "OSE_RackEvent")

--   TUB       client -> server : put the parts tub on / take it off this rack   server -> all clients : it was set
--   LAYOUT    client -> server : turn this standing rack into this placer choice (other boards / the tub)
--             server -> all clients : it was changed
OSE_RackEvent.ACTION = { DEPOSIT = 1, WITHDRAW = 2, SETUP = 3, RESULT = 4, DEPOSIT_CARRIED = 5, NOTICE = 6, MARKER = 7, TUB = 8, LAYOUT = 9 }
OSE_RackEvent.NOTICE = { NOT_SET = 1, NO_ROOM = 2, FULL = 3, REFUSED = 4 }
OSE_RackEvent.RESULT = {
    STORED = 1, FULL = 2, NOT_ACCEPTED = 3, NOTHING_HELD = 4, FAILED = 5, NO_ACCESS = 6, TOO_BIG = 7,
    WITHDRAWN = 8, HANDS_FULL = 9, GONE = 10, BOARD_NOT_EMPTY = 11, SETUP_OK = 12, TUB_NOT_EMPTY = 13,
    RACK_NOT_EMPTY = 14,
}

function OSE_RackEvent.emptyNew()
    return Event.new(OSE_RackEvent_mt)
end

function OSE_RackEvent.newDeposit(rack)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack = OSE_RackEvent.ACTION.DEPOSIT, rack
    return self
end

--- put the loose object the player CARRIES (bare hands, not an ADS grip) onto the rack
function OSE_RackEvent.newDepositCarried(rack, object)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack, self.object = OSE_RackEvent.ACTION.DEPOSIT_CARRIED, rack, object
    return self
end

function OSE_RackEvent.newWithdraw(rack, xmlFilename, grade, board, quality, label)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack = OSE_RackEvent.ACTION.WITHDRAW, rack
    self.xmlFilename, self.grade, self.board, self.quality = xmlFilename, grade or 0, board or 1, quality or 0
    self.label = label or ""
    return self
end

function OSE_RackEvent.newSetup(rack, board, mask)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack = OSE_RackEvent.ACTION.SETUP, rack
    self.board, self.mask = board, mask
    return self
end

function OSE_RackEvent.newMarker(rack, isOn)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack, self.isOn = OSE_RackEvent.ACTION.MARKER, rack, isOn == true
    return self
end

function OSE_RackEvent.newTub(rack, isOn)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack, self.isOn = OSE_RackEvent.ACTION.TUB, rack, isOn == true
    return self
end

function OSE_RackEvent.newLayout(rack, choice)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack, self.choice = OSE_RackEvent.ACTION.LAYOUT, rack, choice
    return self
end

function OSE_RackEvent.newNotice(rack, code, name)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.rack, self.code, self.name = OSE_RackEvent.ACTION.NOTICE, rack, code, name
    return self
end

function OSE_RackEvent.newResult(result)
    local self = OSE_RackEvent.emptyNew()
    self.action, self.result = OSE_RackEvent.ACTION.RESULT, result
    return self
end

function OSE_RackEvent:writeStream(streamId, connection)
    local A = OSE_RackEvent.ACTION
    streamWriteUInt8(streamId, self.action)
    if self.action == A.RESULT then
        streamWriteUInt8(streamId, self.result or OSE_RackEvent.RESULT.FAILED)
        return
    end
    NetworkUtil.writeNodeObject(streamId, self.rack)
    if self.action == A.DEPOSIT_CARRIED then
        NetworkUtil.writeNodeObject(streamId, self.object)
    elseif self.action == A.NOTICE then
        streamWriteUInt8(streamId, self.code or OSE_RackEvent.NOTICE.REFUSED)
        streamWriteString(streamId, self.name or "")
    elseif self.action == A.WITHDRAW then
        streamWriteString(streamId, NetworkUtil.convertToNetworkFilename(self.xmlFilename or ""))
        streamWriteUInt8(streamId, self.grade or 0)
        streamWriteUInt8(streamId, self.board or 1)
        streamWriteUInt8(streamId, self.quality or 0)
        streamWriteString(streamId, self.label or "")
    elseif self.action == A.SETUP then
        streamWriteUInt8(streamId, self.board or 1)
        streamWriteString(streamId, OSE_Catalog.ruleToText(self.mask))
    elseif self.action == A.MARKER or self.action == A.TUB then
        streamWriteBool(streamId, self.isOn == true)
    elseif self.action == A.LAYOUT then
        streamWriteUInt8(streamId, self.choice or 0)
    end
end

function OSE_RackEvent:readStream(streamId, connection)
    local A = OSE_RackEvent.ACTION
    self.action = streamReadUInt8(streamId)
    if self.action == A.RESULT then
        self.result = streamReadUInt8(streamId)
    else
        self.rack = NetworkUtil.readNodeObject(streamId)
        if self.action == A.DEPOSIT_CARRIED then
            self.object = NetworkUtil.readNodeObject(streamId)
        elseif self.action == A.NOTICE then
            self.code = streamReadUInt8(streamId)
            self.name = streamReadString(streamId)
        elseif self.action == A.WITHDRAW then
            self.xmlFilename = NetworkUtil.convertFromNetworkFilename(streamReadString(streamId))
            self.grade = streamReadUInt8(streamId)
            self.board = streamReadUInt8(streamId)
            self.quality = streamReadUInt8(streamId)
            self.label = streamReadString(streamId)
        elseif self.action == A.SETUP then
            self.board = streamReadUInt8(streamId)
            self.mask = OSE_Catalog.textToRule(streamReadString(streamId))
        elseif self.action == A.MARKER or self.action == A.TUB then
            self.isOn = streamReadBool(streamId)
        elseif self.action == A.LAYOUT then
            self.choice = streamReadUInt8(streamId)
        end
    end
    self:run(connection)
end

function OSE_RackEvent:run(connection)
    local A = OSE_RackEvent.ACTION
    if connection:getIsServer() then
        -- on a client: an answer, or a board setting made by someone
        if self.action == A.RESULT then
            OSE_Interact.showResult(self.result)
        elseif self.action == A.NOTICE then
            OSE_Interact.showNotice(self.rack, self.code, self.name)
        elseif self.action == A.SETUP and self.rack ~= nil and self.rack.setOseBoardMask ~= nil then
            self.rack:setOseBoardMask(self.board, self.mask)
        elseif self.action == A.MARKER and self.rack ~= nil and self.rack.setOseMarker ~= nil then
            self.rack:setOseMarker(self.isOn)
            if OSE_SetupDialog ~= nil then OSE_SetupDialog.onMarkerChanged(self.rack) end
        elseif self.action == A.TUB and self.rack ~= nil and self.rack.setOseTub ~= nil then
            self.rack:setOseTub(self.isOn)
            if OSE_SetupDialog ~= nil then OSE_SetupDialog.onTubChanged(self.rack) end
        elseif self.action == A.LAYOUT and self.rack ~= nil and self.rack.getOseLayout ~= nil then
            OSE_Rack.applyChoice(self.rack, self.choice)
            if OSE_Interact ~= nil then OSE_Interact.layoutAsked = nil end
            if OSE_SetupDialog ~= nil then OSE_SetupDialog.onTubChanged(self.rack) end
        end
        return
    end
    -- on the server
    local mission = g_currentMission
    local player = mission ~= nil and mission.connectionsToPlayer ~= nil and mission.connectionsToPlayer[connection] or nil
    local result
    if self.action == A.DEPOSIT then
        result = OSE_Interact.depositServer(player, self.rack)
    elseif self.action == A.DEPOSIT_CARRIED then
        result = OSE_Interact.depositCarriedServer(player, self.rack, self.object)
    elseif self.action == A.WITHDRAW then
        result = OSE_Interact.withdrawServer(player, self.rack, self.xmlFilename, self.grade, self.board, connection, self.quality, self.label)
    elseif self.action == A.SETUP then
        result = OSE_Interact.setupServer(player, self.rack, self.board, self.mask)
    elseif self.action == A.MARKER then
        result = OSE_Interact.markerServer(player, self.rack, self.isOn)
    elseif self.action == A.TUB then
        result = OSE_Interact.tubServer(player, self.rack, self.isOn)
    elseif self.action == A.LAYOUT then
        result = OSE_Interact.layoutServer(player, self.rack, self.choice)
    end
    if result ~= nil then
        connection:sendEvent(OSE_RackEvent.newResult(result))
    end
end
