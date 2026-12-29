-- Object Storage Extra - the link to Real Farm Contracts' laptop and phone (2026-12-23).
--
-- Real Farm Contracts has a "sign-in" (its RFCModApps): a mod hands over a name, a picture and two functions, and gets
-- its own icon and section on that mod's laptop and phone. This file is that sign-in for the racks: what is in the
-- racking at a glance.
--
-- * This mod does NOT need Real Farm Contracts. When it is not loaded, loadMap below finds nothing and that is all.
-- * Nothing here changes a rack or a stored part: it only READS the same list the rack's own info box reads
--   (spec_objectStorage.storedObjects on the server / in single player, objectInfos on a multiplayer client).
-- * No per-frame work: the two functions only run while the laptop or the phone is showing this section.
OSE_RFCLink = {}

local MOD_DIR = g_currentModDirectory
local RFC_MOD = "FS25_RealFarmContracts"

local function dbg(...)
    if OSE_Debug ~= nil then OSE_Debug.log(...) end
end

--- the name of a stored part, the same way the rack's info box names it
local function nameOf(entry)
    if entry == nil then return "?" end
    if entry.oseLabel ~= nil then return tostring(entry.oseLabel) end
    local a = entry.palletAttributes
    if a ~= nil and a.configFileName ~= nil then
        local ok, name = pcall(OSE_Catalog.describe, a.configFileName, a.configurations)
        if ok and name ~= nil then return tostring(name) end
    end
    return "?"
end

--- every stored part of one rack as { name =, board =, count = } (one line per name per board)
local function stockOf(rack)
    local storage = rack.spec_objectStorage
    local lines, index = {}, {}
    local function add(name, board, count)
        local key = tostring(board) .. "|" .. name
        local line = index[key]
        if line == nil then
            line = { name = name, board = board, count = 0 }
            index[key] = line
            lines[#lines + 1] = line
        end
        line.count = line.count + count
    end
    if storage == nil then return lines end
    if rack.isServer then
        for _, entry in ipairs(storage.storedObjects or {}) do
            add(nameOf(entry), entry.oseBoard or 1, 1)
        end
    else
        for _, info in ipairs(storage.objectInfos or {}) do
            local first = info.objects ~= nil and info.objects[1] or nil
            if first ~= nil then add(nameOf(first), first.oseBoard or 1, info.numObjects or 0) end
        end
    end
    table.sort(lines, function(x, y)
        if x.board ~= y.board then return x.board < y.board end
        return x.name < y.name
    end)
    return lines
end

--- the farm's racks, in an order that stays the same from one look to the next
local function racksOf(farmId)
    local list = {}
    for placeable, info in pairs(OSE_Registry.racks or {}) do
        if placeable.spec_objectStorage ~= nil and placeable.getOseBoardCount ~= nil
            and (placeable.getOwnerFarmId == nil or placeable:getOwnerFarmId() == farmId) then
            list[#list + 1] = { rack = placeable, kind = info.kind }
        end
    end
    table.sort(list, function(x, y) return tostring(x.rack.uniqueId) < tostring(y.rack.uniqueId) end)
    return list
end

local function partsText(count)
    return string.format("%d part%s", count, count == 1 and "" or "s")
end

--- At a glance: how many racks, how many parts, then every part name with how many the farm holds in all its racks.
function OSE_RFCLink.glance(farmId)
    local racks = racksOf(farmId)
    local total, byName, names = 0, {}, {}
    for _, each in ipairs(racks) do
        for _, line in ipairs(stockOf(each.rack)) do
            total = total + line.count
            if byName[line.name] == nil then
                byName[line.name] = 0
                names[#names + 1] = line.name
            end
            byName[line.name] = byName[line.name] + line.count
        end
    end
    table.sort(names)
    local rows = {
        { title = "Racks", right = tostring(#racks), sub = "" },
        { title = "Parts in the racking", right = tostring(total), sub = "" },
    }
    for _, name in ipairs(names) do
        rows[#rows + 1] = { title = name, right = tostring(byName[name]), sub = "" }
    end
    return rows
end

--- One section per rack: what is on each board.
function OSE_RFCLink.sections(farmId)
    local sections = {}
    for i, each in ipairs(racksOf(farmId)) do
        local rack = each.rack
        local boards = rack:getOseBoardCount() or 0
        local stock = stockOf(rack)
        local total = 0
        for _, line in ipairs(stock) do total = total + line.count end
        local kindName = each.kind ~= nil and each.kind.nameKey ~= nil and g_i18n:getText(each.kind.nameKey) or "Rack"
        local lines = {}
        for board = 1, boards do
            lines[#lines + 1] = { heading = string.format("Board %d%s", board, board == 1 and " (bottom)" or "") }
            local any = false
            for _, line in ipairs(stock) do
                if line.board == board then
                    lines[#lines + 1] = { label = line.name, text = tostring(line.count) }
                    any = true
                end
            end
            if not any then lines[#lines + 1] = { para = "Empty" } end
        end
        sections[#sections + 1] = {
            title = string.format("Rack %d", i),
            right = partsText(total),
            sub = string.format("%s, %d board%s", kindName, boards, boards == 1 and "" or "s"),
            lines = lines,
        }
    end
    return sections
end

--- Sign in with Real Farm Contracts, if it is loaded. Called on every map load: by then every mod's scripts are in,
--- so the order the two mods load in does not matter, and a second sign-in simply replaces the first.
function OSE_RFCLink:loadMap()
    local env = g_modIsLoaded ~= nil and g_modIsLoaded[RFC_MOD] and _G[RFC_MOD] or nil
    local apps = env ~= nil and env.RFCModApps or nil
    if apps == nil or apps.register == nil then
        dbg("RFC link: Real Farm Contracts is not loaded (or has no sign-in); nothing to do")
        return
    end
    local ok, result = pcall(apps.register, {
        id = "OSE",
        label = "Rack storage",
        icon = Utils.getFilename("icon_OSE.dds", MOD_DIR),
        glance = OSE_RFCLink.glance,
        sections = OSE_RFCLink.sections,
    })
    dbg("RFC link: sign-in %s", (ok and result) and "accepted" or ("refused: " .. tostring(result)))
end

addModEventListener(OSE_RFCLink)
