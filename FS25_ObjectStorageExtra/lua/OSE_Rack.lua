-- Object Storage Extra - the rack's own placeable specialization.
--
-- 1. LAYOUT (which board set a rack has)
--    racks.i3d holds all twelve racks under one node "racks": six straight layouts and six corner layouts. A placed rack
--    keeps the 5-board group of its kind as its BASE (the XML points at that group's triggers, areas and snap nodes,
--    which are the same for every layout) and shows the frame + board collisions + storage areas of the CHOSEN layout.
--      * at load: every group of the other kind is deleted; from the non-base groups only visuals, collisions and
--        storage areas are kept.
--      * applying a layout: its visuals are shown and its board collisions are static rigid bodies; the other
--        layouts' visuals are hidden and their collisions switched off (rigid body type NONE, never unlinked).
--    The layout is chosen while placing (it travels with the purchase), saved with the rack and synced to clients.
--
-- 2. BOARDS (what each board holds)
--    Every board has a CONTENT (an OSE_Catalog id, "any" on a new rack). A stored part remembers the board it is on
--    (entry.oseBoard) and its real size (entry.oseSize). The game's own layout of stored objects is replaced for racks
--    (updateObjectStorageVisualAreas below): each board's parts are drawn on that board only, packed front to back,
--    left to right, stacked while the gap above the board allows.
--    The same packer answers "is there room on this board for one more?".
--
-- The game's object storage still owns the stored entries, their saving, their network sync and their withdrawal.
OSE_Rack = {}

local MOD_NAME = g_currentModName
OSE_Rack.SPEC_NAME = "spec_" .. tostring(MOD_NAME) .. ".oseRack"
OSE_Rack.LAYOUTS = { "2Shelf01", "2Shelf02", "3Shelf", "4Shelf01", "4Shelf02", "5Shelf" }
OSE_Rack.DEFAULT_LAYOUT = 6            -- 5Shelf: the group the XML points at
OSE_Rack.LOAD_PARAMETER = "oseLayout"
OSE_Rack.MAX_BOARDS = 5

local PACK_GAP = 0.02                  -- metres between parts on a board
local PACK_EDGE = 0.01                 -- kept clear at the board's edges

local function dbg(...)
    if OSE_Debug ~= nil then OSE_Debug.log(...) end
end

function OSE_Rack.prerequisitesPresent(specializations)
    return SpecializationUtil.hasSpecialization(PlaceableObjectStorage, specializations)
end

function OSE_Rack.registerFunctions(placeableType)
    SpecializationUtil.registerFunction(placeableType, "getOseLayout", OSE_Rack.getOseLayout)
    SpecializationUtil.registerFunction(placeableType, "setOseLayout", OSE_Rack.setOseLayout)
    SpecializationUtil.registerFunction(placeableType, "getOseBoardCount", OSE_Rack.getOseBoardCount)
    SpecializationUtil.registerFunction(placeableType, "getOseBoardMask", OSE_Rack.getOseBoardMask)
    SpecializationUtil.registerFunction(placeableType, "setOseBoardMask", OSE_Rack.setOseBoardMask)
    SpecializationUtil.registerFunction(placeableType, "getOseMarker", OSE_Rack.getOseMarker)
    SpecializationUtil.registerFunction(placeableType, "setOseMarker", OSE_Rack.setOseMarker)
end

function OSE_Rack.registerOverwrittenFunctions(placeableType)
    SpecializationUtil.registerOverwrittenFunction(placeableType, "updateObjectStorageVisualAreas", OSE_Rack.updateObjectStorageVisualAreas)
    SpecializationUtil.registerOverwrittenFunction(placeableType, "updateInfo", OSE_Rack.updateInfo)
end

function OSE_Rack.registerEventListeners(placeableType)
    SpecializationUtil.registerEventListener(placeableType, "onLoad", OSE_Rack)
    SpecializationUtil.registerEventListener(placeableType, "onFinalizePlacement", OSE_Rack)
    SpecializationUtil.registerEventListener(placeableType, "onDelete", OSE_Rack)
    SpecializationUtil.registerEventListener(placeableType, "onReadStream", OSE_Rack)
    SpecializationUtil.registerEventListener(placeableType, "onWriteStream", OSE_Rack)
end

function OSE_Rack.registerSavegameXMLPaths(schema, basePath)
    schema:register(XMLValueType.INT, basePath .. "#layout", "Rack layout (1-6: 2 boards A, 2 boards B, 3, 4 A, 4 B, 5 boards)")
    schema:register(XMLValueType.BOOL, basePath .. "#marker", "Floor marker (the marked area in front of the rack) shown", true)
    schema:register(XMLValueType.STRING, basePath .. "#boards", "What each board accepts, bottom to top: boards separated by spaces, ids joined by +")
    -- per stored part (the entry itself is saved by the game's object storage)
    local objectKey = "placeables.placeable(?).objectStorage.object(?)." .. tostring(MOD_NAME) .. ".ose"
    schema:register(XMLValueType.STRING, objectKey .. "#size", "Real size of the stored part: width height length")
    schema:register(XMLValueType.INT, objectKey .. "#board", "Board the part is on (1 = bottom)")
    schema:register(XMLValueType.STRING, objectKey .. "#label", "What exactly the stored item is (name, size, brand, vehicle ...): shown in the take list")
    schema:register(XMLValueType.INT, objectKey .. "#quality", "Brand / quality number of the stored item (1, 2, 3 or 5), for items that keep it in their own data")
end

-- A rack has NO object trigger on purpose (with one the game would offer every pallet set down near it for storing;
-- the rack takes items its own way). The game's storage warns "Missing object trigger for object storage" at every
-- load for that. For racks only, that one line is kept out of the log while the game's storage loads; every other
-- warning passes through untouched.
local OBJECT_TRIGGER_WARNING = "Missing object trigger for object storage"
if PlaceableObjectStorage ~= nil and PlaceableObjectStorage.onLoad ~= nil and not PlaceableObjectStorage.oseLoadWrapped then
    PlaceableObjectStorage.oseLoadWrapped = true
    local originalOnLoad = PlaceableObjectStorage.onLoad
    PlaceableObjectStorage.onLoad = function(self, ...)
        if self[OSE_Rack.SPEC_NAME] == nil then
            return originalOnLoad(self, ...)
        end
        local originalWarning = Logging.xmlWarning
        Logging.xmlWarning = function(xmlFile, message, ...)
            if message == OBJECT_TRIGGER_WARNING then return end
            return originalWarning(xmlFile, message, ...)
        end
        local ok, err = pcall(originalOnLoad, self, ...)
        Logging.xmlWarning = originalWarning
        if not ok then error(err, 0) end
    end
end

local function isCorner(placeable)
    local name = string.lower(tostring(placeable.configFileName or ""))
    return name:find("rackcorner", 1, true) ~= nil
end

local function childByName(node, name)
    for i = 0, getNumOfChildren(node) - 1 do
        local child = getChildAt(node, i)
        if getName(child) == name then return child end
    end
    return nil
end

-- the floor marker shape of a rack group: a node named "floorMarkers..." anywhere below the group's visuals
local function findMarker(node)
    for i = 0, getNumOfChildren(node) - 1 do
        local child = getChildAt(node, i)
        if string.find(string.lower(getName(child)), "floormarker", 1, true) ~= nil then return child end
        local found = findMarker(child)
        if found ~= nil then return found end
    end
    return nil
end

function OSE_Rack:onLoad(savegame)
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil then
        Logging.error("[OSE] rack specialization table '%s' is missing", OSE_Rack.SPEC_NAME)
        return
    end
    spec.layout = OSE_Rack.DEFAULT_LAYOUT
    spec.layouts = {}
    spec.detached = {}
    spec.inPhysics = false
    spec.isCorner = isCorner(self)
    spec.boardMask = {}          -- per board: its rule number (what it accepts, see OSE_Catalog)
    spec.boardCount = 0
    spec.markerOn = true         -- floor marker in front of the rack: shown until the player turns it off (setup screen)

    -- which rack groups belong to this rack, which belong to the other kind
    local mine, others = {}, {}
    for index, name in ipairs(OSE_Rack.LAYOUTS) do
        if spec.isCorner then
            mine[name .. "Corner"], others[name] = index, true
        else
            mine[name], others[name .. "Corner"] = index, true
        end
    end

    -- a placeable's rootNode is the i3d's own root; the rack groups sit one level down, under the "racks" node
    local container = childByName(self.rootNode, "racks") or self.rootNode
    spec.container = container

    local toDelete = {}
    for i = 0, getNumOfChildren(container) - 1 do
        local group = getChildAt(container, i)
        local name = getName(group)
        local index = mine[name]
        if others[name] then
            toDelete[#toDelete + 1] = group
        elseif index ~= nil then
            local entry = { name = name, group = group }
            for j = 0, getNumOfChildren(group) - 1 do
                local sub = getChildAt(group, j)
                local subName = getName(sub)
                if subName == name .. "_visuals" then
                    entry.visuals = sub
                    entry.marker = findMarker(sub)
                elseif subName == name .. "_collisions" then
                    entry.collisions = sub
                elseif subName == name .. "_objectStorage" then
                    entry.storageAreas = childByName(sub, name .. "_storageAreas")
                    if index ~= OSE_Rack.DEFAULT_LAYOUT then
                        for k = 0, getNumOfChildren(sub) - 1 do
                            local inner = getChildAt(sub, k)
                            if inner ~= entry.storageAreas then toDelete[#toDelete + 1] = inner end
                        end
                    end
                elseif index ~= OSE_Rack.DEFAULT_LAYOUT then
                    toDelete[#toDelete + 1] = sub      -- areas / triggers of a non-base layout: the base group's are used
                end
            end
            spec.layouts[index] = entry
        end
    end
    for _, node in ipairs(toDelete) do
        delete(node)
    end

    local wanted = nil
    if self.placeableLoadingData ~= nil and self.placeableLoadingData.getCustomParameter ~= nil then
        wanted = self.placeableLoadingData:getCustomParameter(OSE_Rack.LOAD_PARAMETER)
    end
    local found = 0
    for _ in pairs(spec.layouts) do found = found + 1 end
    dbg("RACK onLoad %s: %d layout groups found, %d nodes deleted, layout asked for at purchase: %s",
        spec.isCorner and "corner" or "straight", found, #toDelete, tostring(wanted))
    if found == 0 then
        -- never break the rack: without the groups it simply stays the 5-board rack the XML describes
        local names = {}
        for i = 0, getNumOfChildren(container) - 1 do names[#names + 1] = getName(getChildAt(container, i)) end
        Logging.warning("[OSE] no rack layout groups found under '%s' (children: %s) - layouts are off for this rack",
            getName(container), table.concat(names, ", "))
    end
    OSE_Rack.applyLayout(self, wanted or OSE_Rack.DEFAULT_LAYOUT)

    -- The game's own "R: open storage" prompt at the rack becomes ours: with empty hands R opens the list of parts to
    -- take into the hand. (With a part in the hand R is ADS's put-down key, which OSE_Interact turns into "put on rack".)
    local storage = self.spec_objectStorage
    if storage ~= nil and storage.activatable ~= nil then
        local rack = self
        local activatable = storage.activatable
        activatable.activateText = g_i18n:getText("ose_takeKey", MOD_NAME)
        activatable.getIsActivatable = function()
            return OSE_Interact ~= nil and OSE_Interact.canOfferTake(rack)
        end
        activatable.run = function()
            if OSE_Interact ~= nil then OSE_Interact.openTakeMenu(rack) end
        end
        -- the game gives R to the NEAREST prompt; without a distance the rack always lost to any prompt that has one
        -- (and between two racks the winner was random)
        activatable.getDistance = function(_, x, y, z)
            if rack.isDeleted or rack.rootNode == nil or not entityExists(rack.rootNode) then return math.huge end
            local rx, ry, rz = getWorldTranslation(rack.rootNode)
            return MathUtil.vector3Length(x - rx, y - ry, z - rz)
        end
    end
end

function OSE_Rack:onFinalizePlacement()
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec ~= nil then spec.inPhysics = true end
end

function OSE_Rack:onDelete()
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil or spec.detached == nil then return end
    for node in pairs(spec.detached) do
        if entityExists(node) then delete(node) end
    end
    spec.detached = {}
end

---------------------------------------------------------------------------------------------------
-- layout

-- the chosen layout's storage areas, in the form the game's object storage uses
local function rebuildStorageAreas(self, spec)
    local storage = self.spec_objectStorage
    if storage == nil or storage.storageArea == nil then return 0 end
    local entry = spec.layouts[spec.layout]
    if entry == nil or entry.storageAreas == nil then return 0 end

    local boards = {}
    for i = 0, getNumOfChildren(entry.storageAreas) - 1 do
        boards[#boards + 1] = getChildAt(entry.storageAreas, i)
    end
    table.sort(boards, function(a, b) return getName(a) < getName(b) end)   -- area01 (bottom) .. area0N (top)

    local areas = {}
    for boardIndex, board in ipairs(boards) do
        local nodes = {}
        for j = 0, getNumOfChildren(board) - 1 do
            local child = getChildAt(board, j)
            local key = string.match(getName(child), "_(%a+%d?)$")     -- start, end, height, start2, end2, height2
            if key ~= nil then nodes[key] = child end
        end
        for arm, suffix in ipairs({ "", "2" }) do
            local startNode, endNode, heightNode = nodes["start" .. suffix], nodes["end" .. suffix], nodes["height" .. suffix]
            if startNode ~= nil and endNode ~= nil then
                local sizeX, _, sizeZ = localToLocal(endNode, startNode, 0, 0, 0)
                local maxHeight = 0.45
                if heightNode ~= nil then
                    local _, h, _ = localToLocal(heightNode, startNode, 0, 0, 0)
                    if h > 0.05 then maxHeight = h end
                end
                areas[#areas + 1] = { startNode = startNode, endNode = endNode, sizeX = sizeX, sizeZ = sizeZ,
                                      maxHeight = maxHeight, oseBoard = boardIndex, oseArm = arm }
            end
        end
    end
    if #areas > 0 then
        storage.storageArea.area = areas
    end
    spec.boardCount = #boards
    return #areas
end

function OSE_Rack.applyLayout(self, index)
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil or spec.layouts == nil then return false end
    index = tonumber(index) or OSE_Rack.DEFAULT_LAYOUT
    if spec.layouts[index] == nil then
        dbg("RACK layout %s not available, using %d", tostring(index), OSE_Rack.DEFAULT_LAYOUT)
        index = OSE_Rack.DEFAULT_LAYOUT
    end
    if spec.layouts[index] == nil then
        return false       -- no groups at all (see the warning in onLoad): leave the rack as the XML built it
    end
    for i, entry in pairs(spec.layouts) do
        local active = i == index
        if entry.visuals ~= nil then setVisibility(entry.visuals, active) end
        -- Board collisions of the layouts not shown are switched OFF as rigid bodies (type NONE), the shown layout's
        -- are STATIC. They are never unlinked / relinked: taking a static body out of the scene and back makes the
        -- engine log "Static actor moved" for every one of them (17 lines per rack at every load).
        local col = entry.collisions
        if col ~= nil and entry.colActive ~= active then
            for c = 0, getNumOfChildren(col) - 1 do
                setRigidBodyType(getChildAt(col, c), active and RigidBodyType.STATIC or RigidBodyType.NONE)
            end
            entry.colActive = active
        end
    end
    spec.layout = index
    local numAreas = rebuildStorageAreas(self, spec)
    for b = 1, spec.boardCount do
        spec.boardMask[b] = spec.boardMask[b] or OSE_Catalog.newAnyRule()
    end
    dbg("RACK layout applied: %d (%s), %d board(s), %d storage area(s)", index, spec.layouts[index].name, spec.boardCount or 0, numAreas)
    return true
end

---------------------------------------------------------------------------------------------------
-- floor marker (the marked area on the floor in front of the rack; one shape per layout group, below its visuals)

local function applyMarker(spec)
    local n = 0
    for _, entry in pairs(spec.layouts or {}) do
        if entry.marker ~= nil and entityExists(entry.marker) then
            setVisibility(entry.marker, spec.markerOn ~= false)
            n = n + 1
        end
    end
    return n
end

function OSE_Rack:getOseMarker()
    local spec = self[OSE_Rack.SPEC_NAME]
    return spec == nil or spec.markerOn ~= false
end

--- show / hide this rack's floor marker. Callers do the checks and the syncing; this only sets it.
function OSE_Rack:setOseMarker(isOn)
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil then return false end
    spec.markerOn = isOn ~= false
    local n = applyMarker(spec)
    dbg("RACK floor marker %s (%d marker shape(s) found)", spec.markerOn and "ON" or "OFF", n)
    return true
end

function OSE_Rack:getOseLayout()
    local spec = self[OSE_Rack.SPEC_NAME]
    return spec ~= nil and spec.layout or OSE_Rack.DEFAULT_LAYOUT
end

--- change the layout of a standing rack. Not used by a key yet (only sensible while the rack is empty).
function OSE_Rack:setOseLayout(index)
    return OSE_Rack.applyLayout(self, index)
end

---------------------------------------------------------------------------------------------------
-- boards

function OSE_Rack:getOseBoardCount()
    local spec = self[OSE_Rack.SPEC_NAME]
    return spec ~= nil and spec.boardCount or 0
end

function OSE_Rack:getOseBoardMask(board)
    local spec = self[OSE_Rack.SPEC_NAME]
    return spec ~= nil and spec.boardMask ~= nil and spec.boardMask[board] or OSE_Catalog.newAnyRule()
end

--- set what a board accepts (a bit mask of OSE_Catalog entries). Callers do the checks; this only stores it.
function OSE_Rack:setOseBoardMask(board, mask)
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil or board == nil or board < 1 or board > (spec.boardCount or 0) then return false end
    spec.boardMask[board] = OSE_Catalog.copyRule(mask)
    dbg("RACK board %d now accepts: %s", board, OSE_Catalog.ruleToText(spec.boardMask[board]))
    return true
end

--- which of the five board positions (bottom to top) this rack's layout has, e.g. { 1, 3, 5 } for 3 boards
function OSE_Rack.getBoardSlots(self)
    local SLOTS = { { 1, 2, 5 }, { 1, 4, 5 }, { 1, 3, 5 }, { 1, 2, 3, 5 }, { 1, 3, 4, 5 }, { 1, 2, 3, 4, 5 } }
    return SLOTS[self:getOseLayout()] or SLOTS[OSE_Rack.DEFAULT_LAYOUT]
end

--- the stored parts on a board (server: real entries)
function OSE_Rack.getEntriesOnBoard(self, board)
    local list = {}
    for _, entry in ipairs(self.spec_objectStorage.storedObjects) do
        if (entry.oseBoard or 1) == board then list[#list + 1] = entry end
    end
    return list
end

-- the size the packer uses for a stored entry
local function entrySize(entry)
    -- the item list's own size wins (it is the measured one; it also corrects entries stored with an older size)
    local a = entry.palletAttributes
    if a ~= nil then
        local listed = OSE_Catalog.getListedSize(a.configFileName, a.configurations)
        if listed ~= nil then return listed.width, listed.height, listed.length end
    end
    local s = entry.oseSize
    if s ~= nil then return s.width, s.height, s.length end
    local _, _, _, w, h, l = entry:getSpawnInfo()
    return w, h, l
end

-- what makes two stored entries look the same on the board (one model load per look, and they may stack)
local function entryLook(entry)
    local a = entry.palletAttributes
    if a == nil then return tostring(entry) end
    local parts = { tostring(a.configFileName), tostring(a.fillType), tostring(a.fillLevel), tostring(entry.oseLabel) }
    if type(a.configurations) == "table" then
        local keys = {}
        for k in pairs(a.configurations) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(a.configurations[k]) end
    end
    local w, h, l = entrySize(entry)
    parts[#parts + 1] = string.format("%.3f,%.3f,%.3f", w, h, l)
    return table.concat(parts, "|")
end

--- The info box of the rack. The game's own lines are "Pallet (<fill type> <litres>)" or "Pallet (<shop name>)" per
--- GROUP of entries, and one item can be in several groups (a tub off a pallet has no fluid recorded, a tub stored by
--- hand has; ADS also keeps its own record per entry), so the same tub showed on two lines under two names.
--- Those lines are replaced by the rack's own: the item's name and how many of it the rack holds.
OSE_Rack.INFO_MAX_LINES = 12
OSE_Rack.INFO_MAX_CHARS = 44

function OSE_Rack:updateInfo(superFunc, infoTable)
    superFunc(self, infoTable)
    local storage = self.spec_objectStorage
    if storage == nil or storage.texts == nil then return end
    -- the game's storage lines are the last ones: its capacity line, then one per group
    local capacityRow = nil
    for i = #infoTable, 1, -1 do
        if infoTable[i].title == storage.texts.totalCapacity then capacityRow = i break end
    end
    if capacityRow == nil then return end
    for i = #infoTable, capacityRow + 1, -1 do table.remove(infoTable, i) end

    local lines, byName = {}, {}
    for _, entry in ipairs(storage.storedObjects or {}) do
        local a = entry.palletAttributes
        local name = entry.oseLabel
        if name == nil and a ~= nil then name = OSE_Catalog.describe(a.configFileName, a.configurations) end
        name = name or "?"
        local line = byName[name]
        if line == nil then
            line = { name = name, count = 0 }
            byName[name] = line
            lines[#lines + 1] = line
        end
        line.count = line.count + 1
    end
    table.sort(lines, function(x, y) return x.name < y.name end)
    local others = 0
    for i, line in ipairs(lines) do
        if i <= OSE_Rack.INFO_MAX_LINES then
            local title = line.name
            if utf8Strlen(title) > OSE_Rack.INFO_MAX_CHARS then title = utf8Substr(title, 0, OSE_Rack.INFO_MAX_CHARS) .. "..." end
            table.insert(infoTable, { title = title, text = tostring(line.count) })
        else
            others = others + line.count
        end
    end
    if others > 0 then table.insert(infoTable, { title = storage.texts.otherElements or "...", text = tostring(others) }) end
end

--- Pack a list of stored entries onto their boards.
-- @param entries list of abstract stored objects (each with .oseBoard; missing = board 1)
-- @return placements = { { entry=, startNode=, x=, y=, z= } ... } (x y z in the start node's frame), and the number
--         of entries that found no room
function OSE_Rack.pack(self, entries)
    local storage = self.spec_objectStorage
    local spec = self[OSE_Rack.SPEC_NAME]
    local placements, unplaced = {}, 0
    if storage == nil or storage.storageArea == nil or spec == nil then return placements, #entries end

    local boardAreas = {}
    for _, area in ipairs(storage.storageArea.area) do
        local b = area.oseBoard or 1
        boardAreas[b] = boardAreas[b] or {}
        table.insert(boardAreas[b], { area = area, x = PACK_EDGE, z = PACK_EDGE, rowDepth = 0 })
    end

    -- same-looking parts together, so they stack and the board looks tidy
    local sorted = {}
    -- "name" = what makes two entries the same item to the player (file, label, size): those may stand on each other
    for i, entry in ipairs(entries) do
        local look = entryLook(entry)
        local a = entry.palletAttributes
        local name = look
        if a ~= nil then
            local w, h, l = entrySize(entry)
            name = string.format("%s|%s|%.3f,%.3f,%.3f", string.lower(tostring(a.configFileName)), tostring(entry.oseLabel), w, h, l)
        end
        sorted[i] = { entry = entry, look = look, name = name, order = i }
    end
    table.sort(sorted, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.look ~= b.look then return a.look < b.look end
        return a.order < b.order
    end)

    local lastColumn = {}     -- per board: the column the previous part went on
    for _, item in ipairs(sorted) do
        local entry = item.entry
        local board = math.min(math.max(entry.oseBoard or 1, 1), math.max(spec.boardCount or 1, 1))
        local slots = boardAreas[board] or {}
        local w, h, l = entrySize(entry)
        h = math.max(h, 0.02)
        local placed = false

        -- one on top of another only for items the item list allows to stack (never tubs, batteries, barrels)
        local a = entry.palletAttributes
        local maxStack = a == nil and math.huge or OSE_Catalog.getMaxStack(a.configFileName, a.configurations)
        local column = lastColumn[board]
        if column ~= nil and column.count + 1 <= maxStack and column.name == item.name
            and (column.count + 1) * h <= column.slot.area.maxHeight + 0.001 then
            placements[#placements + 1] = { entry = entry, startNode = column.slot.area.startNode,
                                            x = column.x, y = column.count * h, z = column.z }
            column.count = column.count + 1
            placed = true
        end

        if not placed then
            for _, slot in ipairs(slots) do
                local area = slot.area
                if w + 2 * PACK_EDGE <= area.sizeX and l + 2 * PACK_EDGE <= area.sizeZ and h <= area.maxHeight + 0.001 then
                    if slot.x + w > area.sizeX - PACK_EDGE then          -- row full: next row, further back
                        slot.z = slot.z + slot.rowDepth + PACK_GAP
                        slot.x = PACK_EDGE
                        slot.rowDepth = 0
                    end
                    if slot.z + l <= area.sizeZ - PACK_EDGE then
                        -- rows start at the FRONT of the board (the area's far +Z edge) so parts are in reach
                        local px = slot.x + w * 0.5
                        local pz = area.sizeZ - (slot.z + l * 0.5)
                        placements[#placements + 1] = { entry = entry, startNode = area.startNode, x = px, y = 0, z = pz }
                        lastColumn[board] = { look = item.look, name = item.name, slot = slot, x = px, z = pz, count = 1 }
                        slot.x = slot.x + w + PACK_GAP
                        slot.rowDepth = math.max(slot.rowDepth, l)
                        placed = true
                        break
                    end
                end
            end
        end
        if not placed then unplaced = unplaced + 1 end
    end
    return placements, unplaced
end

--- is there room on this board for one more part of this size? (server: the real list of stored entries)
function OSE_Rack.hasRoom(self, board, candidate)
    local storage = self.spec_objectStorage
    local list = {}
    for _, entry in ipairs(storage.storedObjects) do
        if (entry.oseBoard or 1) == board then list[#list + 1] = entry end
    end
    list[#list + 1] = candidate
    local _, unplaced = OSE_Rack.pack(self, list)
    return unplaced == 0
end

--- how many stored parts are on a board (from the synced object infos, so it also works on clients)
function OSE_Rack.countOnBoard(self, board)
    local storage = self.spec_objectStorage
    local n = 0
    if self.isServer then
        for _, entry in ipairs(storage.storedObjects) do
            if (entry.oseBoard or 1) == board then n = n + 1 end
        end
    else
        for _, info in ipairs(storage.objectInfos or {}) do
            if info.objects[1] ~= nil and (info.objects[1].oseBoard or 1) == board then n = n + (info.numObjects or 0) end
        end
    end
    return n
end

-- Replaces the game's layout of stored objects for racks: every part on its own board, at its real size.
-- Same hand-over to the game's spawner as the original (pendingVisualAreaUpdates), only the placing differs.
function OSE_Rack:updateObjectStorageVisualAreas(superFunc)
    local spec = self[OSE_Rack.SPEC_NAME]
    local storage = self.spec_objectStorage
    if spec == nil or spec.layouts == nil or next(spec.layouts) == nil or storage == nil then
        return superFunc(self)
    end
    local area = storage.storageArea
    local oldSpawnNode = area.spawnNode
    area.spawnNode = createTransformGroup("storageAreaSpawnNode")
    link(self.rootNode, area.spawnNode)
    setVisibility(area.spawnNode, false)

    local pending = { oldSpawnNode = oldSpawnNode, newSpawnNode = area.spawnNode, objectInfosToSpawn = {} }
    function pending.spawnNextObjectInfo()
        if #pending.objectInfosToSpawn > 0 then
            local info = pending.objectInfosToSpawn[1]
            info.objects[1]:spawnVisualObjects(info.visualSpawnInfos)
            table.remove(pending.objectInfosToSpawn, 1)
            return true
        end
        if pending.oldSpawnNode ~= nil and entityExists(pending.oldSpawnNode) then delete(pending.oldSpawnNode) end
        if entityExists(pending.newSpawnNode) then setVisibility(pending.newSpawnNode, true) end
        return false
    end

    -- the entries to draw: one per stored part (object infos are synced to clients, so this works everywhere)
    local entries = {}
    for _, info in ipairs(storage.objectInfos or {}) do
        local first = info.objects[1]
        if first ~= nil then
            for _ = 1, info.numObjects or #info.objects do
                entries[#entries + 1] = first
            end
        end
    end
    local placements, unplaced = OSE_Rack.pack(self, entries)

    local byLook, order = {}, {}
    for _, p in ipairs(placements) do
        local look = entryLook(p.entry)
        local group = byLook[look]
        if group == nil then
            group = { objects = { p.entry }, visualSpawnInfos = {} }
            byLook[look] = group
            order[#order + 1] = group
        end
        local cx, cy, cz = localToLocal(p.startNode, area.spawnNode, p.x, p.y, p.z)
        local rx, ry, rz = localRotationToLocal(p.startNode, area.spawnNode, 0, 0, 0)
        table.insert(group.visualSpawnInfos, { area.spawnNode, cx, cy, cz, rx, ry, rz })
    end
    for _, group in ipairs(order) do
        table.insert(pending.objectInfosToSpawn, group)
    end
    dbg("RACK draw: %d part(s) to show, %d placed in %d look group(s), %d without room", #entries, #placements, #order, unplaced)

    if pending.spawnNextObjectInfo() then
        table.insert(storage.pendingVisualAreaUpdates, pending)
        self:raiseActive()
    end
end

---------------------------------------------------------------------------------------------------
-- save / load / sync

function OSE_Rack:saveToXMLFile(xmlFile, key, usedModNames)
    local spec = self[OSE_Rack.SPEC_NAME]
    if spec == nil then return end
    xmlFile:setValue(key .. "#layout", spec.layout or OSE_Rack.DEFAULT_LAYOUT)
    xmlFile:setValue(key .. "#marker", spec.markerOn ~= false)
    local ids = {}
    for b = 1, spec.boardCount or 0 do ids[b] = OSE_Catalog.ruleToText(spec.boardMask[b] or OSE_Catalog.newAnyRule()) end
    xmlFile:setValue(key .. "#boards", table.concat(ids, " "))
end

function OSE_Rack:loadFromXMLFile(xmlFile, key)
    local spec = self[OSE_Rack.SPEC_NAME]
    local layout = xmlFile:getValue(key .. "#layout", OSE_Rack.DEFAULT_LAYOUT)
    local boards = xmlFile:getValue(key .. "#boards")
    dbg("RACK loadFromXMLFile: saved layout %s, boards '%s'", tostring(layout), tostring(boards))
    OSE_Rack.applyLayout(self, layout)
    self:setOseMarker(xmlFile:getValue(key .. "#marker", true))
    if spec ~= nil and type(boards) == "string" then
        local b = 0
        for id in boards:gmatch("%S+") do
            b = b + 1
            if b <= (spec.boardCount or 0) then spec.boardMask[b] = OSE_Catalog.textToRule(id) end
        end
    end
    return true
end

function OSE_Rack:onWriteStream(streamId, connection)
    local spec = self[OSE_Rack.SPEC_NAME]
    streamWriteUInt8(streamId, self:getOseLayout())
    streamWriteBool(streamId, self:getOseMarker())
    for b = 1, OSE_Rack.MAX_BOARDS do
        streamWriteString(streamId, OSE_Catalog.ruleToText(spec ~= nil and spec.boardMask[b] or nil))
    end
end

function OSE_Rack:onReadStream(streamId, connection)
    local spec = self[OSE_Rack.SPEC_NAME]
    local layout = streamReadUInt8(streamId)
    OSE_Rack.applyLayout(self, layout)
    self:setOseMarker(streamReadBool(streamId))
    for b = 1, OSE_Rack.MAX_BOARDS do
        local rule = OSE_Catalog.textToRule(streamReadString(streamId))
        if spec ~= nil and b <= (spec.boardCount or 0) then spec.boardMask[b] = rule end
    end
    -- the storage read its stored objects before the layout was known: draw them on the right boards
    local storage = self.spec_objectStorage
    if storage ~= nil and storage.objectInfos ~= nil and #storage.objectInfos > 0 and self.updateObjectStorageVisualAreas ~= nil then
        pcall(self.updateObjectStorageVisualAreas, self)
    end
end
