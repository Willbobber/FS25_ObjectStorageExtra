-- Object Storage Extra - the item list: what a board can be set to accept.
--
-- The list is DATA, not code: xml/items.xml in the mod (see the notes at the top of that file), plus the player's own
--     <Documents game folder>/modSettings/FS25_ObjectStorageExtra/items.xml
-- Every rack reads this one list. Adding an item or a whole new kind of storage needs no script change.
--
-- A board's setting ("rule") is a table { [itemId] = state }:
--     state 0 / nil  No
--     state 1, 2, 3  only that brand (default Lizard, Original, Premium; an item can name its own)
--     state 5        a fourth brand where an item has one (ADS spare parts: Used)
--     state 4        Any brand  (items without brands: Yes)
-- Saved as text "airFilterBox_L:1+battery_M:4" (ids, so the item list can grow or be reordered freely).
--
-- How ADS marks a part (read from its configurations - live item or stored entry; no ADS code is touched):
--     size grade  "design"   configuration (1 S, 2 M, 3 L)
--     brand       "design2"  (air filters, batteries) or "fillUnit" (tubs, grease, barrels): 1 Lizard, 2 Original, 3 Premium
--     spare parts boxes keep their tier in their own data; the caller passes it in as "quality"
OSE_Catalog = {}

local MOD_DIR = g_currentModDirectory
local dbg = function(...) if OSE_Debug ~= nil then OSE_Debug.log(...) end end

OSE_Catalog.GRADE_NAMES = { "S", "M", "L" }
OSE_Catalog.DEFAULT_BRAND_NAMES = { "Lizard", "Original", "Premium" }
OSE_Catalog.BRAND_L10N = { "ads_ws_quality_lizard", "ads_ws_quality_original", "ads_ws_quality_premium" }
OSE_Catalog.STATE_ANY = 4
OSE_Catalog.BRAND_STATES = { 1, 2, 3, 5 }          -- the states that mean "one brand", in the order of brandNames

OSE_Catalog.entries = {}            -- in file order
OSE_Catalog.byId = {}
OSE_Catalog.pages = {}              -- page names in the order they first appear
OSE_Catalog.notRackItems = {}

local function normPath(filename)
    return (string.lower(tostring(filename or "")):gsub("\\", "/"))
end

---------------------------------------------------------------------------------------------------
-- loading

local function readItems(filename, source)
    if filename == nil or not fileExists(filename) then
        dbg("CATALOG %s file not found: %s", source, tostring(filename))
        return 0
    end
    local xml = loadXMLFile("oseItems", filename)
    if xml == nil or xml == 0 then
        Logging.warning("[OSE] could not read the item list %s", tostring(filename))
        return 0
    end
    local count, i = 0, 0
    while true do
        local key = string.format("oseItems.item(%d)", i)
        if not hasXMLProperty(xml, key) then break end
        local id = getXMLString(xml, key .. "#id")
        if id ~= nil and id ~= "" then
            local brand = getXMLString(xml, key .. "#brand")
            local entry = {
                id = id,
                name = getXMLString(xml, key .. "#name") or id,
                page = getXMLString(xml, key .. "#page") or "Other",
                path = getXMLString(xml, key .. "#path"),
                file = getXMLString(xml, key .. "#file"),
                gradeConfig = getXMLString(xml, key .. "#gradeConfig"),
                grade = getXMLInt(xml, key .. "#grade"),
                brand = (brand ~= nil and brand ~= "") and brand or nil,
                stackable = Utils.getNoNil(getXMLBool(xml, key .. "#stackable"), true),
                maxStack = getXMLInt(xml, key .. "#maxStack"),
                only = getXMLInt(xml, key .. "#only"),             -- the item counts for this row ONLY in this brand / tier (5 = used)
                usedRow = Utils.getNoNil(getXMLBool(xml, key .. "#usedRow"), false),   -- part of what the parts tub takes
                forklift = Utils.getNoNil(getXMLBool(xml, key .. "#forklift"), false),
                width = getXMLFloat(xml, key .. "#width"),
                height = getXMLFloat(xml, key .. "#height"),
                length = getXMLFloat(xml, key .. "#length"),
                source = source,
            }
            if entry.path ~= nil then entry.path = normPath(entry.path) end
            if entry.file ~= nil then entry.file = string.lower(entry.file) end
            local names = getXMLString(xml, key .. "#brandNames")
            if names ~= nil and names ~= "" then
                entry.brandNames = {}
                for name in names:gmatch("[^|]+") do entry.brandNames[#entry.brandNames + 1] = name end
            end
            entry.branded = entry.brand ~= nil
            -- an item of the same id replaces the earlier one (the player's file over the mod's)
            local existing = OSE_Catalog.byId[id]
            if existing ~= nil then
                for index, e in ipairs(OSE_Catalog.entries) do
                    if e == existing then OSE_Catalog.entries[index] = entry break end
                end
            else
                OSE_Catalog.entries[#OSE_Catalog.entries + 1] = entry
            end
            OSE_Catalog.byId[id] = entry
            count = count + 1
        end
        i = i + 1
    end
    i = 0
    while true do
        local key = string.format("oseItems.notRackItem(%d)", i)
        if not hasXMLProperty(xml, key) then break end
        local path = getXMLString(xml, key .. "#path")
        if path ~= nil and path ~= "" then OSE_Catalog.notRackItems[#OSE_Catalog.notRackItems + 1] = normPath(path) end
        i = i + 1
    end
    delete(xml)
    dbg("CATALOG %s: %d item(s) from %s", source, count, tostring(filename))
    return count
end

local PLAYER_TEMPLATE = [[<?xml version="1.0" encoding="utf-8" standalone="no" ?>
<!--
    Object Storage Extra - YOUR OWN items for the racks.
    Same format as xml/items.xml inside the mod (open that file for the full notes and examples).
    Items here are added after the mod's own; an item with the same id replaces the mod's.
    Take the comment marks away from an example to use it. The game must be restarted to read changes.

    <item id="myTwine" name="Bale twine" page="My items" path="data/objects/pallets/" file="twine" stackable="true"/>
    <notRackItem path="some/folder/"/>
-->
<oseItems>
</oseItems>
]]

function OSE_Catalog.getPlayerFile()
    local base = getUserProfileAppPath ~= nil and getUserProfileAppPath() or nil
    if base == nil then return nil end
    return base .. "modSettings/FS25_ObjectStorageExtra/items.xml", base .. "modSettings/FS25_ObjectStorageExtra/"
end

function OSE_Catalog.load()
    OSE_Catalog.entries, OSE_Catalog.byId, OSE_Catalog.pages, OSE_Catalog.notRackItems = {}, {}, {}, {}
    readItems(Utils.getFilename("xml/items.xml", MOD_DIR), "mod")

    local playerFile, playerDir = OSE_Catalog.getPlayerFile()
    if playerFile ~= nil then
        if not fileExists(playerFile) then
            -- first run: leave a template so the player can see where it goes and how it looks
            pcall(function()
                createFolder(getUserProfileAppPath() .. "modSettings/")
                createFolder(playerDir)
                local file = io.open(playerFile, "w")
                if file ~= nil then
                    file:write(PLAYER_TEMPLATE)
                    file:close()
                    dbg("CATALOG wrote the player template %s", playerFile)
                end
            end)
        end
        readItems(playerFile, "player")
    end

    if OSE_Catalog.byId["any"] == nil then
        -- the list must always have "Anything": every new board starts with it
        local entry = { id = "any", name = "Anything", page = "ADS parts", brand = "any", branded = true, stackable = true, forklift = false, source = "built in" }
        table.insert(OSE_Catalog.entries, 1, entry)
        OSE_Catalog.byId["any"] = entry
    end
    local seen = {}
    for index, entry in ipairs(OSE_Catalog.entries) do
        entry.index = index
        if not seen[entry.page] then
            seen[entry.page] = true
            OSE_Catalog.pages[#OSE_Catalog.pages + 1] = entry.page
        end
    end
    dbg("CATALOG ready: %d item(s) on %d page(s), %d never-stored path(s)", #OSE_Catalog.entries, #OSE_Catalog.pages, #OSE_Catalog.notRackItems)
end

---------------------------------------------------------------------------------------------------
-- rules

--- the setting of every new board: Anything, any brand
function OSE_Catalog.newAnyRule()
    return { any = OSE_Catalog.STATE_ANY }
end

function OSE_Catalog.copyRule(rule)
    local copy = {}
    for id, state in pairs(rule or {}) do copy[id] = state end
    return copy
end

function OSE_Catalog.getState(rule, entry)
    return (rule ~= nil and rule[entry.id]) or 0
end

function OSE_Catalog.setState(rule, entry, state)
    state = math.floor(tonumber(state) or 0)
    rule[entry.id] = (state > 0) and state or nil
    return rule
end

--- text form of a rule, saved with the rack and sent over the network ("none" when nothing is on)
function OSE_Catalog.ruleToText(rule)
    local parts = {}
    for id, state in pairs(rule or {}) do
        if state ~= nil and state > 0 then parts[#parts + 1] = id .. ":" .. state end
    end
    table.sort(parts)
    return #parts > 0 and table.concat(parts, "+") or "none"
end

--- reads the text form; also the two earlier save forms ("any", "airFilterBox_L+battery_M": no state = any brand).
-- Ids that are not in the item list (any more) are kept, so a removed player item does not wipe a board's setting.
function OSE_Catalog.textToRule(text)
    local rule = {}
    for part in tostring(text or ""):gmatch("[^+]+") do
        if part ~= "none" then
            local id, state = part:match("^([^:]+):(%d)$")
            if id == nil then id, state = part, OSE_Catalog.STATE_ANY end
            state = tonumber(state) or 0
            if state > 0 then rule[id] = state end
        end
    end
    return rule
end

---------------------------------------------------------------------------------------------------
-- what an item is

function OSE_Catalog.isRackItem(xmlFilename)
    local path = normPath(xmlFilename)
    for _, text in ipairs(OSE_Catalog.notRackItems) do
        if path:find(text, 1, true) ~= nil then return false end
    end
    return true
end

--- the ADS size grade of a part (1 / 2 / 3) or nil
function OSE_Catalog.getGrade(configurations)
    local design = type(configurations) == "table" and configurations.design or nil
    if type(design) == "number" and design >= 1 and design <= 3 then return design end
    return nil
end

local function kindMatches(entry, path, configurations)
    if entry.path == nil then return entry.id == "any" end
    if path:find(entry.path, 1, true) == nil then return false end
    if entry.file ~= nil then
        local file = path:match("([^/]+)$") or path
        if file:find(entry.file, 1, true) == nil then return false end
    end
    if entry.gradeConfig ~= nil and entry.grade ~= nil then
        local value = type(configurations) == "table" and configurations[entry.gradeConfig] or nil
        if value ~= entry.grade then return false end
    end
    return true
end

--- the item-list entry an item belongs to (the first specific one that matches; never "any"), or nil
function OSE_Catalog.findItem(xmlFilename, configurations)
    local path = normPath(xmlFilename)
    for _, entry in ipairs(OSE_Catalog.entries) do
        -- a "used only" row is a second row for an item that already has its own entry: never the item's entry
        if entry.path ~= nil and entry.only == nil and kindMatches(entry, path, configurations) then return entry end
    end
    return nil
end

--- brand / quality number of an item (1, 2, 3 or 5), or nil when it has none.
-- quality: given by the caller for items that keep it in their own data (ADS spare parts tier); it wins.
function OSE_Catalog.getQuality(xmlFilename, configurations, quality)
    if type(quality) == "number" and quality > 0 then return quality end
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    local source = entry ~= nil and entry.brand or nil
    local path = normPath(xmlFilename)
    if type(configurations) == "table" then
        local q = nil
        if source == "design2" or source == "fillUnit" then
            q = configurations[source]
        elseif source == nil then
            -- not in the list: the usual ADS places
            q = configurations.design2
            if q == nil and (path:find("objects/canister/", 1, true) or path:find("objects/greasecartridge/", 1, true)
                or path:find("objects/oilbarrel/", 1, true)) then
                q = configurations.fillUnit
            end
        end
        if type(q) == "number" and q >= 1 and q <= 3 then return q end
    end
    local file = path:match("([^/]+)$") or ""
    if file:find("_lizard", 1, true) then return 1 end
    if file:find("_original", 1, true) then return 2 end
    if file:find("_premium", 1, true) then return 3 end
    return nil
end

--- the name of a brand state for an item (entry may be nil: the general ADS brand names)
function OSE_Catalog.getQualityName(quality, entry)
    if quality == nil then return nil end
    local position = nil
    for i, state in ipairs(OSE_Catalog.BRAND_STATES) do
        if state == quality then position = i break end
    end
    if position == nil then return tostring(quality) end
    if entry ~= nil and entry.brandNames ~= nil then
        return entry.brandNames[position] or tostring(quality)
    end
    local key = OSE_Catalog.BRAND_L10N[position]
    if key ~= nil and g_i18n ~= nil then
        local ok, text = pcall(function()
            if g_i18n:hasText(key, "FS25_AdvancedDamageSystem") then return g_i18n:getText(key, "FS25_AdvancedDamageSystem") end
            return nil
        end)
        if ok and type(text) == "string" and text ~= "" then return text end
    end
    return OSE_Catalog.DEFAULT_BRAND_NAMES[position] or tostring(quality)
end

--- the choices of one item on the setup screen, in click order: { { state = 0, name = "No" }, ... }
function OSE_Catalog.getChoices(entry)
    local choices = { { state = 0, name = "No" } }
    if entry.branded and entry.only == nil then
        local count = entry.brandNames ~= nil and #entry.brandNames or 3
        for i = 1, math.min(count, #OSE_Catalog.BRAND_STATES) do
            local state = OSE_Catalog.BRAND_STATES[i]
            choices[#choices + 1] = { state = state, name = OSE_Catalog.getQualityName(state, entry) }
        end
        choices[#choices + 1] = { state = OSE_Catalog.STATE_ANY, name = "Any brand" }
    else
        choices[#choices + 1] = { state = OSE_Catalog.STATE_ANY, name = "Yes" }
    end
    return choices
end

--- does a board with this rule accept this item?
function OSE_Catalog.accepts(rule, xmlFilename, configurations, quality)
    if rule == nil or not OSE_Catalog.isRackItem(xmlFilename) then return false end
    local path = normPath(xmlFilename)
    local q = OSE_Catalog.getQuality(xmlFilename, configurations, quality)
    for _, entry in ipairs(OSE_Catalog.entries) do
        local state = rule[entry.id] or 0
        if state > 0 and kindMatches(entry, path, configurations) then
            if entry.only ~= nil then
                if q == entry.only then return true end            -- a "used only" row: nothing but that tier
            elseif state == OSE_Catalog.STATE_ANY or q == nil or q == state then
                return true
            end
        end
    end
    return false
end

--- the setting of a board that takes every kind of USED part and nothing else (the rows marked usedRow="true"):
--- what the parts tub is set to when it is put on a rack
function OSE_Catalog.newUsedRule()
    local rule = {}
    for _, entry in ipairs(OSE_Catalog.entries) do
        if entry.usedRow then rule[entry.id] = OSE_Catalog.STATE_ANY end
    end
    return rule
end

--- when a rule takes this KIND of item but only in another brand: that brand's state and the entry, else nil
function OSE_Catalog.getOtherBrandWanted(rule, xmlFilename, configurations, quality)
    local path = normPath(xmlFilename)
    local q = OSE_Catalog.getQuality(xmlFilename, configurations, quality)
    if q == nil or rule == nil then return nil end
    for _, entry in ipairs(OSE_Catalog.entries) do
        local state = rule[entry.id] or 0
        if state > 0 and entry.only == nil and state ~= OSE_Catalog.STATE_ANY and state ~= q and kindMatches(entry, path, configurations) then
            return state, entry
        end
    end
    return nil
end

--- may this item be put on top of another one? (item list "stackable"; default yes)
function OSE_Catalog.isStackable(xmlFilename, configurations)
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    return entry == nil or entry.stackable ~= false
end

--- how many of this item may stand on top of each other (item list "maxStack"; stackable="false" = 1;
--- nothing given = as many as the gap above the board allows)
function OSE_Catalog.getMaxStack(xmlFilename, configurations)
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    if entry == nil then return math.huge end
    if entry.stackable == false then return 1 end
    if entry.maxStack ~= nil and entry.maxStack >= 1 then return entry.maxStack end
    return math.huge
end

--- is this a forklift item (taken in whole from its pallet, comes back out onto the floor)?
function OSE_Catalog.isForklift(xmlFilename, configurations)
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    return entry ~= nil and entry.forklift == true
end

--- the real size from the item list ({ width, height, length }), or nil when the list gives none
function OSE_Catalog.getListedSize(xmlFilename, configurations)
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    if entry ~= nil and entry.width ~= nil and entry.height ~= nil and entry.length ~= nil then
        return { width = entry.width, height = entry.height, length = entry.length }
    end
    return nil
end

--- short text for a board's setting, for lists
function OSE_Catalog.describeRule(rule)
    local names = {}
    for _, entry in ipairs(OSE_Catalog.entries) do
        local state = OSE_Catalog.getState(rule, entry)
        if state > 0 then
            local brand = (state ~= OSE_Catalog.STATE_ANY) and (" [" .. OSE_Catalog.getQualityName(state, entry) .. "]") or ""
            names[#names + 1] = entry.name .. brand
        end
    end
    if #names == 0 then return "Nothing" end
    return table.concat(names, ", ")
end

--- a short name for an item: its shop name, plus the size letter and the brand
function OSE_Catalog.describe(xmlFilename, configurations)
    local name = nil
    local storeItem = g_storeManager ~= nil and g_storeManager:getItemByXMLFilename(xmlFilename) or nil
    if storeItem ~= nil then name = storeItem.name end
    if name == nil or name == "" then
        name = tostring(xmlFilename):match("([^/\\]+)%.xml$") or tostring(xmlFilename)
    end
    local grade = OSE_Catalog.getGrade(configurations)
    local path = normPath(xmlFilename)
    if grade ~= nil and (path:find("airfilter", 1, true) or path:find("battery", 1, true)) then
        name = name .. " (" .. OSE_Catalog.GRADE_NAMES[grade] .. ")"
    end
    local entry = OSE_Catalog.findItem(xmlFilename, configurations)
    local brand = OSE_Catalog.getQualityName(OSE_Catalog.getQuality(xmlFilename, configurations), entry)
    if brand ~= nil and string.find(string.lower(name), string.lower(brand), 1, true) == nil then
        name = name .. " - " .. brand
    end
    return name
end

OSE_Catalog.load()
