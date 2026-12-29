-- Object Storage Extra - put a rack down from the PLAYER's view (indoors, against a wall).
-- Pattern: TrpStandPlacer.lua (Real Reg Plates). The construction screen cannot go inside a roofed building, so the
-- ray starts at the player's own camera. The purchase is the game's own BuyPlaceableEvent (server charges, syncs).
--
--  LShift+L       start / stop placing (on foot)       Enter     place here (placing stays on for the next rack)
--  LAlt (tap)     placing MODE (wall+floor / wall / free)  Q / E  wall modes: quarter turns; free: turn (hold)
--  SNAP is automatic (2026-12-29): near a placed rack the ghost locks to it through the snap nodes.
--  LShift (hold)  place FREELY instead (no locking)
--  LShift+O       next LAYOUT (2 / 3 / 4 / 5 boards)   LShift+I  straight / corner rack (Shift+U is the plate stand key)
--  LShift+K       remove the nearest rack (must be empty; game's own sell)
--  Left Alt is ONLY the mode tap; every "hold + key" combination is on Left Shift (2026-11-14).
--
-- RULES (2026-11-14):
--  * a rack always stands on a FLOOR (a solid surface). Looking at a wall puts it on the floor below that spot.
--  * WALL LOCK on: the rack lines up with the wall (the one you look at, else the nearest one) and, when it is close
--    enough, sits against it. Q / E then turn it in quarter turns. WALL LOCK off: free turning, the wall is ignored.
--    Switching wall lock back on squares the rack up with the wall again.
--  * SNAP (automatic, off while the snap key is held): the closest allowed pair of snap nodes (one on the ghost,
--    one on a placed rack) whose resulting place is free wins; the ghost is turned so the two nodes' X axes oppose
--    and moved so the nodes coincide, on the placed rack's floor height.
--  * A ghost that would stand INSIDE another rack is never drawn (2026-12-29): only the "overlaps" line shows.
--
-- KEYS: OSE_LOCK (snap) and OSE_WALL_LOCK are read straight from the keyboard, using whatever key the action is bound
-- to in the controls menu. They cannot be normal key events: a lone Left Shift is the game's run key (the game refuses
-- a second on-foot event on the same key) and a lone Left Alt is the modifier of the rack type keys.
-- Per-frame work only while placing; nothing otherwise.
OSE_Placer = {}

local REACH = 6                -- metres in front of the camera
local WALL_NORMAL_MAX_Y = 0.5  -- |normal.y| below this = a wall; normal.y above this = a floor
local WALL_GAP = 0.005         -- the frame stays this far off the wall
local WALL_PULL = 1.0          -- a rack this close to "against the wall" is pulled against it
local WALL_RANGE = 3.0         -- how far around the rack a wall is looked for
local WALL_KEEP = 0.3          -- the wall lined up with is kept until another wall is this much closer
local WALL_SIDE_MARGIN = 0.25  -- a wall's hit point may be this far past the rack's end and still stop it
local WALL_RAYS = 16           -- horizontal rays for that search
local WALL_RAY_HEIGHT = 0.8    -- above the floor (between the heights of placed racks' boards)
local FLOOR_DROP_OFFSET = 0.45 -- looking at a wall: the floor is searched this far in front of it
local FLOOR_DROP_RANGE = 6
local TURN_RAD_PER_SEC = math.rad(90)
local SNAP_RADIUS = 1.2        -- a ghost node must be this close to a placed rack's node for the snap to take it
local SNAP_SEARCH = 6          -- only racks within this distance of the ghost are looked at
local TAP_MS = 500             -- wall lock key: a press shorter than this, with no other key, is a tap
local HELD_MS = 100            -- a turn key counts as held for this long after its last callback
local DIST_REMOVE = 2.5

OSE_Placer.active = nil        -- nil, or the placing state (see start)
OSE_Placer.placeEvents = {}
OSE_Placer.pendingBuy = false  -- true between our confirm and the server's answer
-- placing mode, stepped by a tap of the wall lock key and remembered between placings:
--   1 WALL + FLOOR  lines up with the wall AND always stands on the floor (looking at a wall = the floor below it)
--   2 WALL          lines up with the wall, but sits at the height you look at (no drop to the floor)
--   3 FREE          goes exactly where you look, free turning, walls ignored
OSE_Placer.mode = 1
local MODE_NAMES = { "WALL + FLOOR", "WALL", "FREE" }

local MOD_NAME = g_currentModName   -- only set while the mod's files load, so keep it
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local dbg, dbgChange = OSE_Debug.log, OSE_Debug.change

---------------------------------------------------------------------------------------------------
-- keys read straight from the keyboard (see the header)

local FALLBACK_KEYS = { OSE_LOCK = "KEY_lshift", OSE_WALL_LOCK = "KEY_lalt" }

-- the keyboard keys an action is bound to: { {"KEY_lshift"}, ... } (first entry = primary binding)
local function getActionKeySets(actionName)
    local sets = {}
    local ok, err = pcall(function()
        local action = g_inputBinding.nameActions[actionName]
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
    if not ok then dbg("KEYS reading bindings of %s failed: %s", actionName, tostring(err)) end
    if #sets == 0 then sets[1] = { FALLBACK_KEYS[actionName] } end
    return sets
end

local function keySetsDown(sets)
    if Input == nil or Input.isKeyPressed == nil then
        dbgChange("KEYS", "Input.isKeyPressed is not available - snap and wall lock keys cannot be read")
        return false
    end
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

local function keySetLabel(sets)
    local parts = {}
    for _, name in ipairs(sets[1] or {}) do
        parts[#parts + 1] = tostring(name):gsub("^KEY_", "")
    end
    return table.concat(parts, "+")
end

---------------------------------------------------------------------------------------------------

local function findStoreItem(kind)
    if g_storeManager == nil then return nil end
    local item = g_storeManager:getItemByXMLFilename(kind.xml)
    if item ~= nil then return item end
    local wanted = string.lower(kind.xml):gsub("\\", "/")
    for _, it in pairs(g_storeManager:getItems() or {}) do
        local name = it.xmlFilename
        if name ~= nil and string.lower(name):gsub("\\", "/") == wanted then return it end
    end
    return nil
end

local function makeNonPhysical(node)
    pcall(setRigidBodyType, node, RigidBodyType.NONE)
    for i = 0, getNumOfChildren(node) - 1 do
        makeNonPhysical(getChildAt(node, i))
    end
end

-- one ghost per rack type: that rack's group taken out of racks.i3d (which holds all the racks under one root)
local function loadGhost(kind, choiceIndex)
    local choice = OSE_Registry.CHOICES[choiceIndex] or OSE_Registry.CHOICES[OSE_Registry.DEFAULT_LAYOUT]
    local layoutIndex = choice.layout
    local groupName = OSE_Registry.getGroupName(kind, layoutIndex)
    local i3d = OSE_Registry.getI3d(kind)
    local root = g_i3DManager:loadSharedI3DFile(i3d, false, false)
    if root == nil or root == 0 then
        dbg("GHOST could not load %s", tostring(i3d))
        return nil
    end
    local racks = getChildAt(root, 0)
    local node = nil
    if kind.groupIsRoot then
        -- a kind with its own i3d that holds just that one model (the drum stand): its top node is the model
        if getName(racks) == groupName then node = racks end
    else
        for i = 0, getNumOfChildren(racks) - 1 do
            local child = getChildAt(racks, i)
            if getName(child) == groupName then node = child break end
        end
    end
    if node == nil then
        delete(root)
        Logging.warning("[OSE] rack group '%s' not found in %s", groupName, tostring(i3d))
        return nil
    end
    unlink(node)
    if choice.tub and not kind.groupIsRoot and getNumOfChildren(root) > 1 then
        -- the rack with the tub fitted: the tub (second top node of racks.i3d, rack-local) goes onto the ghost
        local extras = getChildAt(root, 1)
        for i = 0, getNumOfChildren(extras) - 1 do
            local child = getChildAt(extras, i)
            if getName(child) == OSE_Registry.TUB.group then
                unlink(child)
                link(node, child)
                break
            end
        end
    end
    delete(root)
    makeNonPhysical(node)   -- a ghost must never be hit by the rays that position it
    link(getRootNode(), node)
    setVisibility(node, false)
    local ghost = { node = node, snaps = OSE_Registry.collectSnapNodes(node) }
    if OSE_Debug.ENABLED then
        local names = {}
        for _, s in ipairs(ghost.snaps) do names[#names + 1] = s.name .. "(" .. s.type .. ")" end
        dbg("GHOST loaded '%s' for %s rack, %d snap nodes: %s", groupName, kind.id, #ghost.snaps, table.concat(names, " "))
    end
    return ghost
end

---------------------------------------------------------------------------------------------------
-- rays (the game's own RaycastUtil gives no surface normal, so the engine call is used directly)
local hit = {}
function OSE_Placer.rayCallback(_, hitId, x, y, z, distance, nx, ny, nz)
    hit.id, hit.x, hit.y, hit.z, hit.nx, hit.ny, hit.nz = hitId, x, y, z, nx, ny, nz
end

local function cast(x, y, z, dx, dy, dz, range, mask)
    hit.id = nil
    raycastClosest(x, y, z, dx, dy, dz, range, "rayCallback", OSE_Placer, mask)
    return hit.id ~= nil and hit.x ~= nil
end

-- every wall around a floor point: list of { nx, nz (pointing from the wall towards the point), x, y, z (a point on it) }.
-- Rays that hit the same wall are merged (same direction, same plane).
local function scanWalls(px, py, pz)
    local walls = {}
    for i = 0, WALL_RAYS - 1 do
        local a = i * (2 * math.pi / WALL_RAYS)
        if cast(px, py + WALL_RAY_HEIGHT, pz, math.sin(a), 0, math.cos(a), WALL_RANGE, OSE_Placer.wallMask)
            and hit.nx ~= nil and math.abs(hit.ny) < WALL_NORMAL_MAX_Y then
            local nx, nz = hit.nx, hit.nz
            local len = math.sqrt(nx * nx + nz * nz)
            if len > 0.001 then
                nx, nz = nx / len, nz / len
                local perp = (px - hit.x) * nx + (pz - hit.z) * nz
                if perp < 0 then nx, nz, perp = -nx, -nz, -perp end
                local rayDist = MathUtil.vector2Length(hit.x - px, hit.z - pz)
                local known = false
                for _, w in ipairs(walls) do
                    if w.nx * nx + w.nz * nz > 0.99 and math.abs(((px - w.x) * w.nx + (pz - w.z) * w.nz) - perp) < 0.05 then
                        known = true
                        -- keep the hit closest to the point: that is where the wall really is beside the rack
                        if rayDist < w.rayDist then w.x, w.y, w.z, w.rayDist = hit.x, hit.y, hit.z, rayDist end
                        break
                    end
                end
                if not known then
                    walls[#walls + 1] = { nx = nx, nz = nz, x = hit.x, y = hit.y, z = hit.z, rayDist = rayDist, source = "nearest" }
                end
            end
        end
    end
    return walls
end

-- how far the frame reaches from the rack origin in world direction (dx, dz), for a rack turned by rotY
local function reach(kind, rotY, dx, dz)
    local c, s = math.cos(rotY), math.sin(rotY)
    local best = -math.huge
    for _, rect in ipairs(kind.body) do
        for _, corner in ipairs({ { rect[1], rect[2] }, { rect[3], rect[2] }, { rect[3], rect[4] }, { rect[1], rect[4] } }) do
            local wx = corner[1] * c + corner[2] * s
            local wz = -corner[1] * s + corner[2] * c
            local d = wx * dx + wz * dz
            if d > best then best = d end
        end
    end
    return best
end

local function distToWall(wall, x, z)
    return (x - wall.x) * wall.nx + (z - wall.z) * wall.nz
end

---------------------------------------------------------------------------------------------------

function OSE_Placer.start()
    if OSE_Placer.active ~= nil then
        OSE_Placer.stop()
        return
    end
    if g_localPlayer == nil or g_localPlayer:getCurrentVehicle() ~= nil then
        dbg("PLACER start refused: no player or in a vehicle")
        return
    end
    local variants = {}
    for _, kind in ipairs(OSE_Registry.KINDS) do
        local storeItem = findStoreItem(kind)
        dbg("PLACER store item for %s rack (%s): %s", kind.id, tostring(kind.xml), storeItem ~= nil and "found" or "MISSING")
        if storeItem ~= nil then
            variants[#variants + 1] = { kind = kind, storeItem = storeItem, ghosts = {}, ghost = nil }
        end
    end
    if #variants == 0 then
        InfoDialog.show(txt("ose_placeNoItem"))
        return
    end
    OSE_Placer.floorMask = OSE_Placer.floorMask or (CollisionFlag.TERRAIN + CollisionFlag.TERRAIN_DELTA
        + CollisionFlag.STATIC_OBJECT + CollisionFlag.BUILDING + CollisionFlag.ROAD)
    OSE_Placer.wallMask = OSE_Placer.wallMask or (CollisionFlag.STATIC_OBJECT + CollisionFlag.BUILDING)
    local state = {
        variants = variants, index = OSE_Placer.lastIndex or 1,               -- index = straight / corner
        layout = OSE_Placer.lastLayout or OSE_Registry.DEFAULT_LAYOUT,        -- 1..6, see OSE_Registry.LAYOUTS
        valid = false, hasPose = false, rotY = 0, snapped = false, reason = nil,
        freeRotY = 0,              -- world yaw used when the wall is not steering the rack
        steps = 0,                 -- quarter turns relative to the wall
        turnDir = 0, turnTime = -math.huge, turnWasHeld = false,
        wallKeyDown = false, wallKeyTime = 0, wallKeyUsed = false,
        snapKeys = getActionKeySets("OSE_LOCK"), wallKeys = getActionKeySets("OSE_WALL_LOCK"),
    }
    if state.index > #variants then state.index = 1 end
    if OSE_Registry.CHOICES[state.layout] == nil then state.layout = OSE_Registry.DEFAULT_LAYOUT end
    OSE_Placer.active = state
    OSE_Debug.reset()
    dbg("PLACER start: %d rack types, mode %s, snap key [%s], mode key [%s]", #variants,
        MODE_NAMES[OSE_Placer.mode], keySetLabel(state.snapKeys), keySetLabel(state.wallKeys))
    g_currentMission:addUpdateable(OSE_Placer)
    OSE_Placer.registerPlaceActions()
end

function OSE_Placer.stop()
    local state = OSE_Placer.active
    OSE_Placer.active = nil
    if state == nil then return end
    dbg("PLACER stop")
    OSE_Placer.lastIndex, OSE_Placer.lastLayout = state.index, state.layout
    for _, variant in ipairs(state.variants) do
        for _, ghost in pairs(variant.ghosts) do
            if ghost then pcall(delete, ghost.node) end
        end
    end
    g_currentMission:removeUpdateable(OSE_Placer)
    OSE_Placer.removePlaceActions()
end

local function currentVariant(state)
    local variant = state.variants[state.index]
    local key = variant.kind.noLayouts and 1 or state.layout      -- a kind without layouts has one ghost
    if variant.ghosts[key] == nil then
        variant.ghosts[key] = loadGhost(variant.kind, key) or false
    end
    variant.ghost = variant.ghosts[key]               -- the ghost of the chosen layout
    return variant
end

-- show only the given ghost (nil = none)
local function showGhost(state, shown)
    for _, variant in ipairs(state.variants) do
        for _, ghost in pairs(variant.ghosts) do
            if ghost then setVisibility(ghost.node, ghost == shown) end
        end
    end
end

local function hideGhosts(state)
    showGhost(state, nil)
end

-- every allowed pair within the snap radius, nearest first: ghost node <-> node of a placed rack. The ghost must
-- already stand at its free pose. Second result (debug): the closest allowed pair at ANY distance.
local SNAP_KEEP = 0.4          -- the pair already locked is kept until another pair is this much nearer
local MAX_SNAP_TRIES = 6       -- pairs tried per frame, nearest first
local function findSnap(ghost, gx, gz)
    local best, nearest, rackCount = {}, nil, 0
    for placeable in pairs(OSE_Registry.racks) do
        local root = placeable.rootNode
        if root ~= nil and entityExists(root) then
            local px, _, pz = getWorldTranslation(root)
            if MathUtil.vector2Length(px - gx, pz - gz) <= SNAP_SEARCH then
                rackCount = rackCount + 1
                for _, theirs in ipairs(OSE_Registry.getSnapNodes(placeable)) do
                    local tx, _, tz = getWorldTranslation(theirs.node)
                    for _, mine in ipairs(ghost.snaps) do
                        if OSE_Registry.canMate(mine.type, theirs.type) then
                            local mx, _, mz = getWorldTranslation(mine.node)
                            local d = MathUtil.vector2Length(mx - tx, mz - tz)
                            if nearest == nil or d < nearest.dist then
                                nearest = { dist = d, mine = mine, theirs = theirs, placeable = placeable }
                            end
                            if d <= SNAP_RADIUS then
                                best[#best + 1] = { dist = d, mine = mine, theirs = theirs, placeable = placeable }
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(best, function(a, b) return a.dist < b.dist end)
    return best, nearest, rackCount
end

local function drawDebug(state, ghost, wall, x, y, z)
    if not OSE_Debug.ENABLED then return end
    if wall ~= nil then
        OSE_Debug.line(wall.x, wall.y, wall.z, wall.x + wall.nx, wall.y, wall.z + wall.nz, 0, 0.6, 1)   -- wall normal: blue
    end
    if ghost ~= nil then
        for _, s in ipairs(ghost.snaps) do OSE_Debug.node(s.node, 0, 1, 0) end                          -- ghost nodes: green
    end
    for placeable in pairs(OSE_Registry.racks) do
        for _, s in ipairs(OSE_Registry.getSnapNodes(placeable)) do OSE_Debug.node(s.node, 1, 1, 0) end   -- placed: yellow
    end
end

function OSE_Placer:update(dt)
    local state = OSE_Placer.active
    if state == nil then return end
    local player = g_localPlayer
    if player == nil or player:getCurrentVehicle() ~= nil then
        OSE_Placer.stop()
        return
    end
    -- menus / other input contexts: just hide the ghost, the keys are not active there anyway
    if g_inputBinding:getContextName() ~= PlayerInputComponent.INPUT_CONTEXT_NAME then
        hideGhosts(state)
        state.valid = false
        state.wallKeyDown = false
        dbgChange("PLACE context", "not on foot (%s) - ghost hidden", tostring(g_inputBinding:getContextName()))
        return
    end
    dbgChange("PLACE context", "on foot")
    local cam = player.camera ~= nil and player.camera:getCurrentCameraNode() or nil
    if cam == nil then
        dbgChange("PLACE camera", "no camera node")
        return
    end
    local variant = currentVariant(state)
    local kind = variant.kind
    local ghost = variant.ghost or nil

    -- wall lock key: a clean tap toggles
    local wallKey = keySetsDown(state.wallKeys)
    if wallKey and not state.wallKeyDown then
        state.wallKeyTime, state.wallKeyUsed = g_time, false
    elseif not wallKey and state.wallKeyDown then
        local held = g_time - state.wallKeyTime
        if not state.wallKeyUsed and held <= TAP_MS then
            OSE_Placer.mode = OSE_Placer.mode % 3 + 1
            state.steps = 0
            dbg("KEY mode key tapped (%d ms) -> mode %d %s", held, OSE_Placer.mode, MODE_NAMES[OSE_Placer.mode])
        else
            dbg("KEY mode key released, no change (held %d ms, used with another key: %s)", held, tostring(state.wallKeyUsed))
        end
    end
    state.wallKeyDown = wallKey
    local snapKey = keySetsDown(state.snapKeys)
    dbgChange("KEY snap", snapKey and "HELD (free placing)" or "up (automatic locking)")

    -- where the player looks
    local cx, cy, cz = getWorldTranslation(cam)
    local dx, dy, dz = localDirectionToWorld(cam, 0, 0, -1)
    state.valid, state.hasPose, state.snapped, state.reason = false, false, false, nil
    local x, y, z, wall = nil, nil, nil, nil
    local mode = OSE_Placer.mode
    local wallLock = mode ~= 3
    if cast(cx, cy, cz, dx, dy, dz, REACH, OSE_Placer.floorMask) then
        local nx, ny, nz = hit.nx or 0, hit.ny or 1, hit.nz or 0
        if ny > WALL_NORMAL_MAX_Y then
            x, y, z = hit.x, hit.y, hit.z
            dbgChange("PLACE aim", "floor")
        elseif ny > -WALL_NORMAL_MAX_Y then
            local len = math.sqrt(nx * nx + nz * nz)
            if len > 0.001 then
                nx, nz = nx / len, nz / len
                local wx, wy, wz = hit.x, hit.y, hit.z
                if mode == 1 then
                    -- WALL + FLOOR: this is the wall to line up with; the rack goes on the floor below the spot
                    if cast(wx + nx * FLOOR_DROP_OFFSET, wy + 0.02, wz + nz * FLOOR_DROP_OFFSET, 0, -1, 0, FLOOR_DROP_RANGE, OSE_Placer.floorMask)
                        and (hit.ny or 1) > WALL_NORMAL_MAX_Y then
                        x, y, z = hit.x, hit.y, hit.z
                        wall = { nx = nx, nz = nz, perp = FLOOR_DROP_OFFSET, x = wx, y = y + WALL_RAY_HEIGHT, z = wz, source = "aimed" }
                        dbgChange("PLACE aim", "wall, floor found below the spot")
                    else
                        dbgChange("PLACE aim", "wall, but NO floor below it")
                    end
                elseif mode == 2 then
                    -- WALL: line up with this wall, at the height looked at
                    x, y, z = wx + nx * FLOOR_DROP_OFFSET, wy, wz + nz * FLOOR_DROP_OFFSET
                    wall = { nx = nx, nz = nz, perp = FLOOR_DROP_OFFSET, x = wx, y = wy, z = wz, source = "aimed" }
                    dbgChange("PLACE aim", "wall, at the height looked at")
                else
                    -- FREE: exactly where the player looks
                    x, y, z = wx, wy, wz
                    dbgChange("PLACE aim", "wall (free mode: at the spot looked at)")
                end
            end
        else
            dbgChange("PLACE aim", "ceiling")
        end
    else
        dbgChange("PLACE aim", "nothing within %d m", REACH)
    end

    if x ~= nil then
        state.hasPose = true
        -- turn keys
        local turnHeld = g_time - state.turnTime < HELD_MS
        local turnPressed = turnHeld and not state.turnWasHeld
        state.turnWasHeld = turnHeld

        local rotY
        -- every wall around the spot; the aimed wall (if any) goes first
        local walls = wallLock and scanWalls(x, y, z) or {}      -- FREE mode ignores walls altogether
        if wall ~= nil then
            for i = #walls, 1, -1 do
                local w = walls[i]
                if w.nx * wall.nx + w.nz * wall.nz > 0.99 and math.abs(distToWall(w, x, z) - distToWall(wall, x, z)) < 0.05 then
                    table.remove(walls, i)
                end
            end
            table.insert(walls, 1, wall)
        end

        -- the wall the rack lines up with (wall lock on): the aimed one, else the nearest; the last one is kept
        -- unless another is clearly closer, so the rack does not flip about between two walls
        local main = nil
        if wallLock then
            main = wall
            if main == nil then
                local nearest, kept = nil, nil
                for _, w in ipairs(walls) do
                    if nearest == nil or distToWall(w, x, z) < distToWall(nearest, x, z) then nearest = w end
                    if state.mainNx ~= nil and w.nx * state.mainNx + w.nz * state.mainNz > 0.98
                        and (kept == nil or distToWall(w, x, z) < distToWall(kept, x, z)) then kept = w end
                end
                main = nearest
                if kept ~= nil and distToWall(kept, x, z) <= distToWall(nearest, x, z) + WALL_KEEP then main = kept end
            end
        end

        local against = false
        if main ~= nil then
            state.mainNx, state.mainNz = main.nx, main.nz
            if turnPressed then
                state.steps = (state.steps + state.turnDir) % 4
                dbg("KEY quarter turn %d -> step %d", state.turnDir, state.steps)
            end
            rotY = math.atan2(main.nx, main.nz) + state.steps * math.pi * 0.5
            state.freeRotY = rotY
            -- against the wall when close enough
            local target = reach(kind, rotY, -main.nx, -main.nz) + WALL_GAP
            local d = distToWall(main, x, z)
            if d < target + WALL_PULL then
                x, z = x + main.nx * (target - d), z + main.nz * (target - d)
                against = true
            end
        else
            if turnHeld then
                state.freeRotY = (state.freeRotY + state.turnDir * TURN_RAD_PER_SEC * dt * 0.001) % (math.pi * 2)
            end
            rotY = state.freeRotY
        end

        -- no part of the frame goes through ANY wall: ends, front and back are pushed clear (wall lock on or off).
        -- A wall only counts where it actually is: its hit point must be beside the rack, not somewhere along the room.
        local pushed = 0
        for _ = 1, 2 do
            for _, w in ipairs(walls) do
                local need = reach(kind, rotY, -w.nx, -w.nz) + WALL_GAP
                local d = distToWall(w, x, z)
                if d < need - 0.0005 then
                    local tx, tz = -w.nz, w.nx
                    local lateral = (w.x - x) * tx + (w.z - z) * tz
                    local span = lateral >= 0 and reach(kind, rotY, tx, tz) or reach(kind, rotY, -tx, -tz)
                    if w == main or math.abs(lateral) <= span + WALL_SIDE_MARGIN then
                        x, z = x + w.nx * (need - d), z + w.nz * (need - d)
                        pushed = pushed + 1
                    end
                end
            end
        end
        wall = main
        if main ~= nil then
            dbgChange("PLACE wall", "lined up with the %s wall (normal %.2f %.2f), quarter turns %d, %s, %d wall(s) seen, pushed clear of %d",
                main.source, main.nx, main.nz, state.steps, against and "AGAINST it" or "parallel, free standing", #walls, pushed)
        else
            dbgChange("PLACE wall", "%s - free turn, %d wall(s) seen, pushed clear of %d",
                wallLock and "no wall near" or "FREE mode", #walls, pushed)
        end

        if ghost ~= nil then
            setTranslation(ghost.node, x, y, z)
            setRotation(ghost.node, 0, rotY, 0)
            if not snapKey then
                -- automatic: the nearest pair whose place is free (a pair that would put the rack into another
                -- rack is skipped, the next nearest is tried)
                local candidates, nearest, rackCount = findSnap(ghost, x, z)
                local freeX, freeZ, freeRot = x, z, rotY
                local locked = nil
                -- the pair locked last frame keeps first go while it is nearly as close as the nearest, so the
                -- ghost does not flip between two pairs that are about the same distance away
                local last = state.lastSnap
                if last ~= nil and #candidates > 1 then
                    for i = 2, #candidates do
                        local c = candidates[i]
                        if c.mine.name == last.mine and c.theirs.node == last.theirs and c.dist <= candidates[1].dist + SNAP_KEEP then
                            table.remove(candidates, i)
                            table.insert(candidates, 1, c)
                            break
                        end
                    end
                end
                for i = 1, math.min(#candidates, MAX_SNAP_TRIES) do
                    local snap = candidates[i]
                    setTranslation(ghost.node, freeX, y, freeZ)
                    setRotation(ghost.node, 0, freeRot, 0)
                    -- turn so the two X axes oppose ...
                    local mdx, _, mdz = localDirectionToWorld(snap.mine.node, 1, 0, 0)
                    local tdx, _, tdz = localDirectionToWorld(snap.theirs.node, 1, 0, 0)
                    local snapRot = freeRot + math.atan2(-tdx, -tdz) - math.atan2(mdx, mdz)
                    setRotation(ghost.node, 0, snapRot, 0)
                    -- ... then move so the two nodes coincide, on the placed rack's floor
                    local mx, _, mz = getWorldTranslation(snap.mine.node)
                    local tx, _, tz = getWorldTranslation(snap.theirs.node)
                    local _, py, _ = getWorldTranslation(snap.placeable.rootNode)
                    local snapX, snapZ = freeX + (tx - mx), freeZ + (tz - mz)
                    if OSE_Registry.checkPose(kind, snapX, py, snapZ, snapRot) then
                        x, y, z, rotY, locked = snapX, py, snapZ, snapRot, snap
                        break
                    end
                end
                setTranslation(ghost.node, x, y, z)
                setRotation(ghost.node, 0, rotY, 0)
                state.lastSnap = locked ~= nil and { mine = locked.mine.name, theirs = locked.theirs.node } or nil
                if locked ~= nil then
                    state.snapped = true
                    dbgChange("PLACE snap", "SNAPPED ghost %s -> placed %s", locked.mine.name, locked.theirs.name)
                elseif #candidates > 0 then
                    dbgChange("PLACE snap", "%d pair(s) in reach, but every one would put the rack into another rack", #candidates)
                elseif nearest ~= nil then
                    dbgChange("PLACE snap", "%d rack(s) near, closest pair ghost %s / placed %s is %.1f m apart (needs %.1f)",
                        rackCount, nearest.mine.name, nearest.theirs.name, math.floor(nearest.dist * 10 + 0.5) / 10, SNAP_RADIUS)
                else
                    dbgChange("PLACE snap", "no pair: %d rack(s) within %d m, ghost has %d snap nodes", rackCount, SNAP_SEARCH, #ghost.snaps)
                end
            else
                dbgChange("PLACE snap", "off (snap key held: free placing)")
            end
        else
            dbgChange("PLACE ghost", "NO ghost model for %s rack", kind.id)
        end

        state.x, state.y, state.z, state.rotY = x, y, z, rotY
        local ok, reason = OSE_Registry.checkPose(kind, x, y, z, rotY)
        state.valid, state.reason = ok, reason
        dbgChange("PLACE valid", ok and "ok" or ("REFUSED: " .. tostring(reason)))
        drawDebug(state, ghost, wall, x, y, z)
    end

    -- a ghost standing inside another rack is not drawn at all; the "overlaps" line below says why
    showGhost(state, (state.hasPose and state.reason ~= "body") and ghost or nil)

    -- status lines in the help area
    if kind.noLayouts then
        g_currentMission:addExtraPrintText(string.format(txt("ose_placeTypeOnly"), txt(kind.nameKey)))
    else
        g_currentMission:addExtraPrintText(string.format(txt("ose_placeType"), txt(kind.nameKey),
            txt(OSE_Registry.CHOICES[state.layout].nameKey)))
    end
    local wallLabel = keySetLabel(state.wallKeys)
    g_currentMission:addExtraPrintText(string.format(txt("ose_hintMode" .. mode), wallLabel))
    if wallLock and state.hasPose and wall == nil then
        g_currentMission:addExtraPrintText(txt("ose_hintNoWall"))
    end
    if ghost and #ghost.snaps > 0 then      -- a model without snap nodes (the drum stand) never locks to a rack
        g_currentMission:addExtraPrintText(string.format(txt("ose_hintSnap"), keySetLabel(state.snapKeys)))
    end
    if not state.hasPose then
        g_currentMission:addExtraPrintText(txt("ose_placeFloor"))
    elseif state.reason == "body" then
        g_currentMission:addExtraPrintText(txt("ose_placeOverlap"))
    elseif state.reason == "trigger" then
        g_currentMission:addExtraPrintText(txt("ose_placeTrigger"))
    elseif state.snapped then
        g_currentMission:addExtraPrintText(txt("ose_placeLocked"))
    end
end

function OSE_Placer.confirm()
    local state = OSE_Placer.active
    if state == nil then return end
    if not state.hasPose then
        dbg("KEY confirm: no pose (not looking at a floor)")
        g_currentMission:showBlinkingWarning(txt("ose_placeFloor"), 2500)
        return
    end
    if not state.valid then
        dbg("KEY confirm: refused (%s)", tostring(state.reason))
        g_currentMission:showBlinkingWarning(txt(state.reason == "trigger" and "ose_placeTrigger" or "ose_placeOverlap"), 2500)
        return
    end
    local variant = state.variants[state.index]
    dbg("KEY confirm: buying %s rack, layout %d (%s), at %.3f %.3f %.3f rotY %.1f deg (snapped %s, mode %s)", variant.kind.id,
        state.layout, OSE_Registry.getGroupName(variant.kind, (OSE_Registry.CHOICES[state.layout] or {}).layout) .. ((OSE_Registry.CHOICES[state.layout] or {}).tub and " + tub" or ""),
        state.x, state.y, state.z, math.deg(state.rotY), tostring(state.snapped), MODE_NAMES[OSE_Placer.mode])
    -- the game's own purchase path (ConstructionBrushPlaceable): server validates and charges
    local data = BuyPlaceableData.new()
    data:setStoreItem(variant.storeItem)
    data.oseLayout = state.layout                   -- travels with the purchase, see OSE_Registry.lua / OSE_Rack.lua
    data:setConfigurations({})
    data:setPosition(state.x, state.y, state.z)
    data:setRotation(0, state.rotY, 0)
    data:setIsFreeOfCharge(false)
    data:setOwnerFarmId(g_localPlayer.farmId)
    data:setModifyTerrain(false)                    -- furniture never touches the floor it stands on
    data:setRealignToTerrainAfterLeveling(false)
    data:updatePrice()
    OSE_Placer.pendingBuy = true
    g_client:getServerConnection():sendEvent(BuyPlaceableEvent.new(data))
    -- placing stays on: the next rack of a row can go straight down
end

-- the server's answer to a purchase; only speaks up for a rack WE just asked for
function OSE_Placer.onBuyResult(_, errorCode)
    if not OSE_Placer.pendingBuy then return end
    OSE_Placer.pendingBuy = false
    dbg("BUY result code %s (0 = placed)", tostring(errorCode))
    if errorCode == nil or errorCode == BuyPlaceableEvent.STATE_SUCCESS then return end
    local key = "ose_placeFailed"
    if errorCode == BuyPlaceableEvent.STATE_NOT_ENOUGH_MONEY then key = "ose_placeNoMoney"
    elseif errorCode == BuyPlaceableEvent.STATE_NO_PERMISSION then key = "ose_placeNoPermission"
    elseif errorCode == BuyPlaceableEvent.STATE_NO_SPACE then key = "ose_placeOverlap" end
    if g_currentMission ~= nil then g_currentMission:showBlinkingWarning(txt(key), 3000) end
end

-- take a rack away again: the construction screen's destroy tool cannot get inside a roofed building, so this does
-- the game's own sell (SellPlaceableEvent: the server checks the permission and pays the normal sell price)
function OSE_Placer.removeNearest()
    local player = g_localPlayer
    -- only offered while placing is on (the key is registered with the other placing keys)
    if OSE_Placer.active == nil or player == nil or player:getCurrentVehicle() ~= nil then
        dbg("KEY remove: ignored (placing is off, or not on foot)")
        return
    end
    local px, _, pz = getWorldTranslation(player.rootNode)
    local best, bestDist
    for rack in pairs(OSE_Registry.racks) do
        if rack.rootNode ~= nil and entityExists(rack.rootNode) then
            local sx, _, sz = getWorldTranslation(rack.rootNode)
            local d = MathUtil.vector2Length(px - sx, pz - sz)
            if d <= DIST_REMOVE and (bestDist == nil or d < bestDist) then best, bestDist = rack, d end
        end
    end
    if best == nil or not g_currentMission.accessHandler:canFarmAccess(player.farmId, best) then
        dbg("KEY remove: no rack of this farm within %.1f m", DIST_REMOVE)
        g_currentMission:showBlinkingWarning(txt("ose_removeNone"), 3000)
        return
    end
    local spec = best.spec_objectStorage
    if spec ~= nil and ((spec.numStoredObjects or 0) > 0 or (spec.storedObjects ~= nil and #spec.storedObjects > 0)) then
        dbg("KEY remove: rack %.1f m away is not empty", bestDist)
        g_currentMission:showBlinkingWarning(txt("ose_removeNotEmpty"), 4000)   -- parts would be lost with it
        return
    end
    if best.getOseDrumCount ~= nil and best:getOseDrumCount() > 0 then
        dbg("KEY remove: drum stand %.1f m away still holds drums", bestDist)
        g_currentMission:showBlinkingWarning(txt("ose_drumRemoveNotEmpty"), 4000)   -- the drums would be lost with it
        return
    end
    local price = best:getSellPrice()
    dbg("KEY remove: asking to sell the rack %.1f m away for %s", bestDist, tostring(price))
    YesNoDialog.show(function(yes)
        dbg("REMOVE answer: %s", tostring(yes))
        if yes then
            g_client:getServerConnection():sendEvent(SellPlaceableEvent.new(best))
        end
    end, nil, string.format(txt("ose_removeAsk"), g_i18n:formatMoney(price, 0, true, true)), txt("ose_removeTitle"))
end

local function turn(inputValue, direction)
    local state = OSE_Placer.active
    if state == nil or type(inputValue) ~= "number" or inputValue == 0 then return end
    state.turnDir, state.turnTime = direction, g_time
end
function OSE_Placer.turnLeft(_, _, inputValue)  turn(inputValue, -1) end
function OSE_Placer.turnRight(_, _, inputValue) turn(inputValue, 1) end

local function cycle(direction)
    local state = OSE_Placer.active
    if state == nil then return end
    state.index = (state.index - 1 + direction) % #state.variants + 1
    dbg("KEY rack kind -> %s", state.variants[state.index].kind.id)
end
-- OSE_VARIANT_NEXT = next layout (2 A, 2 B, 3, 4 A, 4 B, 5 boards); OSE_VARIANT_PREV = straight / corner
function OSE_Placer.variantNext()
    local state = OSE_Placer.active
    if state == nil then return end
    state.layout = state.layout % #OSE_Registry.CHOICES + 1
    local choice = OSE_Registry.CHOICES[state.layout]
    dbg("KEY layout -> %d (%s%s)", state.layout, OSE_Registry.LAYOUTS[choice.layout].group, choice.tub and " + used parts tub" or "")
end
function OSE_Placer.variantPrev() cycle(1) end

---------------------------------------------------------------------------------------------------
-- input
local function bind(action, callback, text, always)
    local ok, id, colliding = g_inputBinding:registerActionEvent(action, OSE_Placer, callback, false, not always, always == true, true, nil, true)
    dbg("INPUT register %s -> ok %s, id '%s'%s", tostring(action), tostring(ok), tostring(id), colliding ~= nil and " (COLLIDES with another on-foot key)" or "")
    if ok and id ~= nil and id ~= "" then
        table.insert(OSE_Placer.placeEvents, id)
        g_inputBinding:setActionEventText(id, text)
        g_inputBinding:setActionEventTextVisibility(id, true)
        pcall(function() g_inputBinding:setActionEventTextPriority(id, GS_PRIO_VERY_HIGH) end)
    end
end

function OSE_Placer.registerPlaceActions()
    OSE_Placer.removePlaceActions()
    g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)
    bind(InputAction.OSE_CONFIRM, OSE_Placer.confirm, txt("ose_placeConfirm"))
    bind(InputAction.OSE_VARIANT_NEXT, OSE_Placer.variantNext, txt("ose_placeNext"))
    bind(InputAction.OSE_VARIANT_PREV, OSE_Placer.variantPrev, txt("ose_placePrev"))
    bind(InputAction.OSE_TURN_LEFT, OSE_Placer.turnLeft, txt("ose_placeTurnLeft"), true)
    bind(InputAction.OSE_TURN_RIGHT, OSE_Placer.turnRight, txt("ose_placeTurnRight"), true)
    bind(InputAction.OSE_REMOVE, OSE_Placer.removeNearest, txt("ose_removeStart"))
    g_inputBinding:endActionEventsModification()
    if OSE_Placer.startEventId ~= nil then
        pcall(function() g_inputBinding:setActionEventText(OSE_Placer.startEventId, txt("ose_placeStop")) end)
    end
end

function OSE_Placer.removePlaceActions()
    if OSE_Placer.startEventId ~= nil then
        pcall(function() g_inputBinding:setActionEventText(OSE_Placer.startEventId, txt("ose_placeStart")) end)
    end
    if #OSE_Placer.placeEvents == 0 then return end
    g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)
    for _, id in ipairs(OSE_Placer.placeEvents) do
        pcall(function() g_inputBinding:removeActionEvent(id) end)
    end
    g_inputBinding:endActionEventsModification()
    OSE_Placer.placeEvents = {}
end

---------------------------------------------------------------------------------------------------
-- The "place a rack" line in the on-foot key help can be hidden (GitHub issue 2): a switch on the rack setup screen.
-- Only the LINE is hidden, the key itself always works. The choice is this player's own and is kept in
-- <Documents game folder>/modSettings/FS25_ObjectStorageExtra/settings.xml.
OSE_Placer.showStartKey = true
OSE_Placer.settingsLoaded = false

local function getSettingsFile()
    local base = getUserProfileAppPath ~= nil and getUserProfileAppPath() or nil
    if base == nil then return nil end
    return base .. "modSettings/FS25_ObjectStorageExtra/settings.xml", base .. "modSettings/", base .. "modSettings/FS25_ObjectStorageExtra/"
end

function OSE_Placer.loadSettings()
    if OSE_Placer.settingsLoaded then return end
    OSE_Placer.settingsLoaded = true
    local file = getSettingsFile()
    if file == nil or not fileExists(file) then return end
    local xml = loadXMLFile("oseSettings", file)
    if xml == nil or xml == 0 then return end
    local show = getXMLBool(xml, "oseSettings.showPlaceKey")
    if show ~= nil then OSE_Placer.showStartKey = show end
    delete(xml)
    dbg("SETTINGS read: place key line in the key help %s", OSE_Placer.showStartKey and "shown" or "hidden")
end

local function saveSettings()
    local file, parentDir, dir = getSettingsFile()
    if file == nil then return end
    pcall(function()
        createFolder(parentDir)
        createFolder(dir)
        local xml = createXMLFile("oseSettings", file, "oseSettings")
        if xml == nil or xml == 0 then return end
        setXMLBool(xml, "oseSettings.showPlaceKey", OSE_Placer.showStartKey)
        saveXMLFile(xml)
        delete(xml)
    end)
end

function OSE_Placer.getShowStartKey()
    OSE_Placer.loadSettings()
    return OSE_Placer.showStartKey
end

--- show / hide the "place a rack" line of the on-foot key help, and remember it
function OSE_Placer.setShowStartKey(show)
    show = show == true
    if OSE_Placer.showStartKey == show and OSE_Placer.settingsLoaded then return end
    OSE_Placer.settingsLoaded = true
    OSE_Placer.showStartKey = show
    local eventId = OSE_Placer.startEventId
    if eventId ~= nil and eventId ~= "" then
        pcall(function() g_inputBinding:setActionEventTextVisibility(eventId, show) end)
    end
    saveSettings()
    dbg("SETTINGS place key line in the key help now %s", show and "shown" or "hidden")
end

PlayerInputComponent.registerActionEvents = Utils.prependedFunction(PlayerInputComponent.registerActionEvents, function(self)
    if not self.player.isOwner then return end
    OSE_Placer.loadSettings()
    g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)
    local ok1, eventId = g_inputBinding:registerActionEvent(InputAction.OSE_PLACE, OSE_Placer,
        OSE_Placer.start, false, true, false, true, nil, false)
    if eventId ~= nil and eventId ~= "" then
        g_inputBinding:setActionEventText(eventId, txt("ose_placeStart"))
        -- the ONE key shown on foot (unless the player hid it); every other rack key only appears while placing is on
        g_inputBinding:setActionEventTextVisibility(eventId, OSE_Placer.showStartKey)
        pcall(function() g_inputBinding:setActionEventTextPriority(eventId, GS_PRIO_VERY_LOW) end)   -- bottom of the F1 list, first to drop off
        OSE_Placer.startEventId = eventId
    end
    g_inputBinding:endActionEventsModification()
    dbg("INPUT on-foot key: place ok %s id '%s'", tostring(ok1), tostring(eventId))

    if not OSE_Placer.subscribed and g_messageCenter ~= nil then
        g_messageCenter:subscribe(BuyPlaceableEvent, OSE_Placer.onBuyResult, OSE_Placer)
        OSE_Placer.subscribed = true
    end
end)

---------------------------------------------------------------------------------------------------
-- left mouse button = place here. Read from the game's raw mouse events instead of a key binding: on foot the left
-- button already belongs to the game's own "interact / use hand tool" action, and the game refuses a second on-foot
-- event on the very same button.
OSE_PlacerMouse = {}
function OSE_PlacerMouse:loadMap() end
function OSE_PlacerMouse:deleteMap() end
function OSE_PlacerMouse:update() end
function OSE_PlacerMouse:draw() end
function OSE_PlacerMouse:keyEvent() end
function OSE_PlacerMouse:mouseEvent(posX, posY, isDown, isUp, button)
    if OSE_Placer.active == nil or not isDown or button ~= Input.MOUSE_BUTTON_LEFT then return end
    if g_inputBinding:getContextName() ~= PlayerInputComponent.INPUT_CONTEXT_NAME then return end
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then return end
    dbg("KEY left mouse button -> place")
    OSE_Placer.confirm()
end
addModEventListener(OSE_PlacerMouse)

PlayerInputComponent.unregisterActionEvents = Utils.appendedFunction(PlayerInputComponent.unregisterActionEvents, function(self)
    if not self.player.isOwner then return end
    OSE_Placer.stop()
    g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)
    g_inputBinding:removeActionEventsByTarget(OSE_Placer)
    g_inputBinding:endActionEventsModification()
    OSE_Placer.startEventId = nil
    OSE_Placer.placeEvents = {}
end)
