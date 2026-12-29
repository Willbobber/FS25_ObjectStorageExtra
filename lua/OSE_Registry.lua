-- Object Storage Extra - the list of placed racks, their footprints and their snap nodes.
--
-- * every rack placed in the world registers here (same PlaceableSystem hooks as the plate stand in Real Reg Plates)
-- * OSE_Registry.checkPose answers "may a rack stand here?": refused when its BODY overlaps another rack's body or
--   when its standing area (the player trigger) crosses another rack's. Racks that only touch (locked neighbours sit
--   10 mm apart) are fine.
-- * the same check runs on the SERVER inside the game's own BuyPlaceableEvent, so a client cannot place an overlapping
--   rack and the construction screen cannot either.
-- No per-frame work here. Footprints of placed racks are worked out once and cached.
OSE_Registry = {}

local MOD_DIR = g_currentModDirectory

-- Rectangles are rack-local GIANTS metres { x0, z0, x1, z1 } (+Z = the front of the rack, where the player stands).
-- They come from the frame / trigger sizes in shelves.blend (brief section 6.2b / 6.2c).
OSE_Registry.KINDS = {
    {
        id = "straight", nameKey = "ose_rackStraightName", groupSuffix = "",
        xml = Utils.getFilename("xml/rackStraight.xml", MOD_DIR),
        body = { { -1.003, -0.386, 1.003, 0.378 } },
        trigger = { -0.980, -0.355, 0.980, 1.605 },
        -- how far the frame reaches from the rack origin: rear (-Z), front (+Z), +X side, -X side
        faces = { { 0, -1, 0.386 }, { 0, 1, 0.378 }, { 1, 0, 1.003 }, { -1, 0, 1.003 } },
    },
    {
        id = "corner", nameKey = "ose_rackCornerName", groupSuffix = "Corner",
        xml = Utils.getFilename("xml/rackCorner.xml", MOD_DIR),
        body = { { -1.003, -0.386, 1.003, 0.378 }, { 1.003, -0.386, 1.778, 1.629 } },
        trigger = { -0.980, -0.355, 1.742, 1.605 },
        faces = { { 0, -1, 0.386 }, { 0, 1, 1.629 }, { 1, 0, 1.778 }, { -1, 0, 1.003 } },
    },
    {
        -- the corner the other way round (side arm on -X). Its six groups are in racks.i3d with the others
        -- (the files were merged 2026-12-22).
        id = "cornerR", nameKey = "ose_rackCornerRName", groupSuffix = "CornerR",
        xml = Utils.getFilename("xml/rackCornerR.xml", MOD_DIR),
        body = { { -1.003, -0.386, 1.003, 0.378 }, { -1.778, -0.386, -1.003, 1.629 } },
        trigger = { -1.742, -0.355, 0.980, 1.605 },
        faces = { { 0, -1, 0.386 }, { 0, 1, 1.629 }, { 1, 0, 1.003 }, { -1, 0, 1.778 } },
    },
    {
        -- the OIL DRUM STAND (lua/OSE_DrumStand.lua): not a rack. It is placed with the same placer and keeps clear
        -- of the racks the same way, but it has no layouts and no snap nodes, so nothing ever locks to it.
        -- "trigger" = the marked area in front where drum pallets / the oil trolley are set down (and where the
        -- player stands for the stand's menu).
        id = "drumStand", nameKey = "ose_drumStandName", isDrumStand = true, noLayouts = true,
        xml = Utils.getFilename("xml/drumStand.xml", MOD_DIR),
        i3d = Utils.getFilename("i3d/drumStand.i3d", MOD_DIR), group = "drumStand", groupIsRoot = true,
        body = { { -1.012, -0.410, 1.012, 0.810 } },
        trigger = { -1.012, -0.410, 1.012, 2.860 },      -- as wide as the stand: the marker of 2026-12-22 20:34
        faces = { { 0, -1, 0.410 }, { 0, 1, 0.810 }, { 1, 0, 1.012 }, { -1, 0, 1.012 } },
    },
}

-- The six layouts (board sets). Index = the layout number saved with a rack (see OSE_Rack.lua, same order).
-- The frame, footprint, trigger and snap nodes are the same for every layout of a kind.
OSE_Registry.LAYOUTS = {
    { group = "2Shelf01", nameKey = "ose_layout1" },
    { group = "2Shelf02", nameKey = "ose_layout2" },
    { group = "3Shelf",   nameKey = "ose_layout3" },
    { group = "4Shelf01", nameKey = "ose_layout4" },
    { group = "4Shelf02", nameKey = "ose_layout5" },
    { group = "5Shelf",   nameKey = "ose_layout6" },
}
OSE_Registry.DEFAULT_LAYOUT = 6

--- name of a rack's group in racks.i3d, e.g. "3Shelf" or "3ShelfCorner"
function OSE_Registry.getGroupName(kind, layoutIndex)
    if kind.group ~= nil then return kind.group end        -- a kind without layouts (the drum stand)
    local layout = OSE_Registry.LAYOUTS[layoutIndex] or OSE_Registry.LAYOUTS[OSE_Registry.DEFAULT_LAYOUT]
    return layout.group .. kind.groupSuffix
end

OSE_Registry.I3D = Utils.getFilename("i3d/racks.i3d", MOD_DIR)      -- the i3d of every kind without its own "i3d"
OSE_Registry.CONTAINER = "racks"                                    -- the node in it that holds the rack groups

-- The PARTS TUB: a big plastic tub that can stand on the bottom board of the 2-board rack with the tall bottom gap
-- (layout 2 = 2Shelf02), on all three kinds: it sits at the rack origin, which is the long back section of the two
-- corners as well. It is in racks.i3d under its own second root node, so every rack has its own copy: hidden and
-- without collision until the rack has it switched on (setup screen). While it is on, the parts of the bottom
-- board's long section go on the tub's floor (the tub's own area nodes) instead of on the board; a corner's side
-- arm keeps its board.
OSE_Registry.TUB = {
    container = "racksExtras", group = "partsTub2Shelf02", area = "partsTub2Shelf02_area01",
    layout = 2, board = 1,
}

-- What the placer's "next layout" key steps through: the six layouts, then the 2-board rack with the used parts tub
-- FITTED (2026-12-22: the tub is chosen when the rack is placed, never added later). The number of the
-- choice travels with the purchase; OSE_Rack:onLoad turns the tub choice into layout 2 + tub + used parts only.
OSE_Registry.CHOICES = {}
for index, layout in ipairs(OSE_Registry.LAYOUTS) do
    OSE_Registry.CHOICES[index] = { layout = index, nameKey = layout.nameKey }
end
OSE_Registry.TUB_CHOICE = #OSE_Registry.CHOICES + 1
OSE_Registry.CHOICES[OSE_Registry.TUB_CHOICE] = { layout = OSE_Registry.TUB.layout, tub = true, nameKey = "ose_layout2Tub" }

function OSE_Registry.getI3d(kind)
    return kind ~= nil and kind.i3d or OSE_Registry.I3D
end

function OSE_Registry.getContainerName(kind)
    return kind ~= nil and kind.container or OSE_Registry.CONTAINER
end
OSE_Registry.racks = {}            -- [placeable] = { kind = , polys = nil until first needed, snaps = nil until first needed }

local TOUCH_TOLERANCE = 0.001      -- rectangles must cut into each other by more than this to count as overlapping
local SAME_FLOOR = 2.2             -- racks further apart in height than this are on different floors
local NEAR = 8                     -- only racks within this distance are compared

local function norm(filename)
    return filename ~= nil and string.lower(filename):gsub("\\", "/") or ""
end

function OSE_Registry.getKindByXml(filename)
    local name = norm(filename)
    if name == "" then return nil end
    for _, kind in ipairs(OSE_Registry.KINDS) do
        if norm(kind.xml) == name then return kind end
    end
    return nil
end

function OSE_Registry.getKindOf(placeable)
    local info = placeable ~= nil and OSE_Registry.racks[placeable] or nil
    return info ~= nil and info.kind or nil
end

PlaceableSystem.addPlaceable = Utils.appendedFunction(PlaceableSystem.addPlaceable, function(_, placeable)
    local kind = placeable ~= nil and OSE_Registry.getKindByXml(placeable.configFileName) or nil
    if kind ~= nil then
        OSE_Registry.racks[placeable] = { kind = kind }
        if OSE_Debug.ENABLED and placeable.rootNode ~= nil and entityExists(placeable.rootNode) then
            local x, y, z = getWorldTranslation(placeable.rootNode)
            local _, ry, _ = getWorldRotation(placeable.rootNode)
            local n = 0
            for _ in pairs(OSE_Registry.racks) do n = n + 1 end
            OSE_Debug.log("REGISTRY add %s rack at %.3f %.3f %.3f rotY %.1f deg, snap nodes %d, racks now %d",
                kind.id, x, y, z, math.deg(ry), #OSE_Registry.collectSnapNodes(placeable.rootNode), n)
        end
    end
end)

PlaceableSystem.removePlaceable = Utils.appendedFunction(PlaceableSystem.removePlaceable, function(_, placeable)
    if placeable ~= nil and OSE_Registry.racks[placeable] ~= nil then
        OSE_Debug.log("REGISTRY remove %s rack", OSE_Registry.racks[placeable].kind.id)
        OSE_Registry.racks[placeable] = nil
    end
end)

---------------------------------------------------------------------------------------------------
-- footprints

-- the four world corners of a rack-local rectangle, as { {x, z}, ... }
local function worldPoly(node, rect)
    local poly = {}
    local corners = { { rect[1], rect[2] }, { rect[3], rect[2] }, { rect[3], rect[4] }, { rect[1], rect[4] } }
    for i, c in ipairs(corners) do
        local x, _, z = localToWorld(node, c[1], 0, c[2])
        poly[i] = { x, z }
    end
    return poly
end

local function buildPolys(node, kind)
    local polys = { body = {}, trigger = worldPoly(node, kind.trigger) }
    for i, rect in ipairs(kind.body) do
        polys.body[i] = worldPoly(node, rect)
    end
    polys.x, polys.y, polys.z = getWorldTranslation(node)
    return polys
end

local function project(poly, nx, nz)
    local min, max = math.huge, -math.huge
    for _, p in ipairs(poly) do
        local d = p[1] * nx + p[2] * nz
        if d < min then min = d end
        if d > max then max = d end
    end
    return min, max
end

-- separating axis test for two convex polygons; touching or cutting in by less than the tolerance = no overlap
local function polysOverlap(a, b)
    for pass = 1, 2 do
        local p = pass == 1 and a or b
        local n = #p
        for i = 1, n do
            local j = i % n + 1
            local ex, ez = p[j][1] - p[i][1], p[j][2] - p[i][2]
            local len = math.sqrt(ex * ex + ez * ez)
            if len > 0.000001 then
                local nx, nz = -ez / len, ex / len
                local aMin, aMax = project(a, nx, nz)
                local bMin, bMax = project(b, nx, nz)
                if math.min(aMax, bMax) - math.max(aMin, bMin) <= TOUCH_TOLERANCE then
                    return false
                end
            end
        end
    end
    return true
end

local function getPolys(placeable, info)
    if info.polys == nil and placeable.rootNode ~= nil and entityExists(placeable.rootNode) then
        info.polys = buildPolys(placeable.rootNode, info.kind)
    end
    return info.polys
end

-- a helper node that stands in for "a rack at this pose" (the engine does the rotation maths)
local function getProbe()
    if OSE_Registry.probe == nil or not entityExists(OSE_Registry.probe) then
        OSE_Registry.probe = createTransformGroup("oseRackProbe")
        link(getRootNode(), OSE_Registry.probe)
    end
    return OSE_Registry.probe
end

--- May a rack of this kind stand at this pose?
-- @return true, or false and "body" / "trigger"
function OSE_Registry.checkPose(kind, x, y, z, rotY)
    local probe = getProbe()
    setTranslation(probe, x, y, z)
    setRotation(probe, 0, rotY or 0, 0)
    local mine = buildPolys(probe, kind)

    for placeable, info in pairs(OSE_Registry.racks) do
        local other = getPolys(placeable, info)
        if other ~= nil and math.abs(other.y - y) < SAME_FLOOR
            and MathUtil.vector2Length(other.x - x, other.z - z) < NEAR then
            for _, a in ipairs(mine.body) do
                for _, b in ipairs(other.body) do
                    if polysOverlap(a, b) then return false, "body" end
                end
            end
            if polysOverlap(mine.trigger, other.trigger) then return false, "trigger" end
        end
    end
    return true
end

---------------------------------------------------------------------------------------------------
-- snap nodes: every node named "<rack>_snap_<name>" below a rack. Its X axis points straight out of the rack.

local function snapType(name)
    local suffix = string.match(name, "_snap_(%a+)$")
    if suffix == nil then return nil end
    if suffix:sub(1, 4) == "side" then return "side", suffix end
    if suffix:sub(1, 4) == "rear" then return "rear", suffix end
    if suffix:sub(1, 5) == "front" then return "front", suffix end
    return nil
end

function OSE_Registry.collectSnapNodes(rootNode)
    local list = {}
    local function walk(node)
        local kind, suffix = snapType(getName(node))
        if kind ~= nil then
            list[#list + 1] = { node = node, type = kind, name = suffix }
        end
        for i = 0, getNumOfChildren(node) - 1 do
            walk(getChildAt(node, i))
        end
    end
    walk(rootNode)
    return list
end

function OSE_Registry.getSnapNodes(placeable)
    local info = OSE_Registry.racks[placeable]
    if info == nil or placeable.rootNode == nil or not entityExists(placeable.rootNode) then return {} end
    if info.snaps == nil then
        info.snaps = OSE_Registry.collectSnapNodes(placeable.rootNode)
    end
    return info.snaps
end

-- side-side = a straight line, side-rear = a T / L, rear-rear = back to back,
-- a corner rack's front node (the end of its side arm) only takes the side of the next rack
local ALLOWED = {
    side = { side = true, rear = true, front = true },
    rear = { side = true, rear = true },
    front = { side = true },
}
function OSE_Registry.canMate(typeA, typeB)
    return ALLOWED[typeA] ~= nil and ALLOWED[typeA][typeB] == true
end

---------------------------------------------------------------------------------------------------
-- the rack whose standing area (player trigger rectangle) a world point is in, or nil

function OSE_Registry.getRackAt(x, y, z, wantStand)
    for placeable, info in pairs(OSE_Registry.racks) do
        local root = placeable.rootNode
        -- racks and drum stands share this list (placing, footprints); each is only found by its own callers
        if root ~= nil and entityExists(root) and (info.kind.isDrumStand == true) == (wantStand == true) then
            local lx, ly, lz = worldToLocal(root, x, y, z)
            local t = info.kind.trigger
            if lx >= t[1] and lx <= t[3] and lz >= t[2] and lz <= t[4] and ly > -0.5 and ly < SAME_FLOOR then
                return placeable
            end
        end
    end
    return nil
end

--- the oil drum stand whose marked area a world point is in, or nil
function OSE_Registry.getStandAt(x, y, z)
    return OSE_Registry.getRackAt(x, y, z, true)
end

--- is this point on the shelving itself (inside the frame's footprint, widened by "margin")?
-- The standing area reaches under the frame, so "in the area" alone does not tell the floor in front from a board.
function OSE_Registry.isInBody(placeable, x, y, z, margin)
    local info = OSE_Registry.racks[placeable]
    local root = placeable ~= nil and placeable.rootNode or nil
    if info == nil or root == nil or not entityExists(root) then return false end
    margin = margin or 0
    local lx, _, lz = worldToLocal(root, x, y, z)
    for _, r in ipairs(info.kind.body) do
        if lx >= r[1] - margin and lx <= r[3] + margin and lz >= r[2] - margin and lz <= r[4] + margin then return true end
    end
    return false
end

--- a point on the floor in front of the rack (inside its standing area, clear of the frame), nearest to x y z
-- @return world x, y, z (y = "height" metres above the rack's floor), or nil
function OSE_Registry.getFloorInFront(placeable, x, y, z, height)
    local info = OSE_Registry.racks[placeable]
    local root = placeable ~= nil and placeable.rootNode or nil
    if info == nil or root == nil or not entityExists(root) then return nil end
    local lx = worldToLocal(root, x, y, z)
    local t = info.kind.trigger
    local frontOfFrame = info.kind.body[1][4]              -- the long run's front edge; the standing area lies beyond it
    local x0, x1 = t[1], t[3]
    for i = 2, #info.kind.body do                                                  -- keep clear of a corner's return
        local r = info.kind.body[i]
        if r[1] + r[3] > 0 then x1 = math.min(x1, r[1]) else x0 = math.max(x0, r[3]) end   -- return on +X / on -X
    end
    local cx = math.max(x0 + 0.35, math.min(x1 - 0.35, lx))
    local cz = frontOfFrame + math.min(0.6, (t[4] - frontOfFrame) * 0.5)
    return localToWorld(root, cx, height or 0.3, cz)
end

--- is this point at THIS rack: inside its standing area widened by "margin" metres?
-- (getRackAt gives the first rack whose area holds the point - next to a corner piece that can be the neighbour -
--  and the game offers the rack's key from its own, larger, player trigger)
function OSE_Registry.isAtRack(placeable, x, y, z, margin)
    local info = OSE_Registry.racks[placeable]
    local root = placeable ~= nil and placeable.rootNode or nil
    if info == nil or root == nil or not entityExists(root) then return false end
    margin = margin or 0
    local lx, ly, lz = worldToLocal(root, x, y, z)
    local t = info.kind.trigger
    return lx >= t[1] - margin and lx <= t[3] + margin and lz >= t[2] - margin and lz <= t[4] + margin
        and ly > -0.5 and ly < SAME_FLOOR
end

---------------------------------------------------------------------------------------------------
-- the layout chosen while placing travels with the game's own purchase data:
--   client: OSE_Placer sets data.oseLayout  ->  stream (one extra byte)  ->  server: handed to the new rack as a
--   loading parameter, which OSE_Rack:onLoad reads. 0 = not chosen (construction screen) = the 5-board layout.

BuyPlaceableData.writeStream = Utils.appendedFunction(BuyPlaceableData.writeStream, function(self, streamId, connection)
    streamWriteUInt8(streamId, self.oseLayout or 0)
end)

BuyPlaceableData.readStream = Utils.appendedFunction(BuyPlaceableData.readStream, function(self, streamId, connection)
    self.oseLayout = streamReadUInt8(streamId)
end)

BuyPlaceableData.buy = Utils.overwrittenFunction(BuyPlaceableData.buy, function(self, superFunc, callback, callbackTarget, callbackArguments)
    local layout = self.oseLayout or 0
    if layout > 0 and self.storeItem ~= nil and OSE_Registry.getKindByXml(self.storeItem.xmlFilename) ~= nil then
        -- same as the game's BuyPlaceableData:buy, plus the layout as a loading parameter
        OSE_Debug.log("BUY rack with layout %d", layout)
        local data = PlaceableLoadingData.new()
        data:setStoreItem(self.storeItem)
        data:setConfigurations(self.configurations, self.boughtConfigurations)
        data:setConfigurationData(self.configurationData)
        data:setOwnerFarmId(self.ownerFarmId)
        data:setPosition(self.position[1], self.position[2], self.position[3])
        data:setRotation(self.rotation[1], self.rotation[2], self.rotation[3])
        data:setCustomParameter("oseLayout", layout)
        data:load(self.onLoaded, self, { callback = callback, callbackTarget = callbackTarget, callbackArguments = callbackArguments })
        return
    end
    return superFunc(self, callback, callbackTarget, callbackArguments)
end)

---------------------------------------------------------------------------------------------------
-- server side: the game's own purchase event gets the same check before it buys

BuyPlaceableEvent.run = Utils.overwrittenFunction(BuyPlaceableEvent.run, function(self, superFunc, connection)
    if not connection:getIsServer() then
        local data = self.placeableBuyData
        local kind = data ~= nil and data.storeItem ~= nil and OSE_Registry.getKindByXml(data.storeItem.xmlFilename) or nil
        if kind ~= nil and data.position ~= nil and data.rotation ~= nil then
            local ok, reason = OSE_Registry.checkPose(kind, data.position[1], data.position[2], data.position[3], data.rotation[2])
            OSE_Debug.log("SERVER buy check %s rack at %.3f %.3f %.3f rotY %.1f deg -> %s", kind.id,
                data.position[1], data.position[2], data.position[3], math.deg(data.rotation[2]), ok and "ok" or ("REFUSED " .. tostring(reason)))
            if not ok then
                connection:sendEvent(BuyPlaceableEvent.newServerToClient(BuyPlaceableEvent.STATE_NO_SPACE, data))
                return
            end
        end
    end
    return superFunc(self, connection)
end)
