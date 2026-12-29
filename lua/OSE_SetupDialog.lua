-- Object Storage Extra - the "Set up boards" screen (Shift+R at a rack). Layout: gui/OSE_SetupDialog.xml.
--
-- the spec (2026-11-15): a picture of the rack you stand at with the selected board highlighted; a list of the
-- items a board can accept, each with ONE click space (No / Lizard / Original / Premium / Any brand); OK locks the
-- selection in. Coming back later you select the board again and change it.
--
--   * Left: the rack drawn from the front - uprights and one bar per board of THIS rack's layout, the board being
--     edited in the highlight colour. If a photo exists at gui/racks/<group>.dds (e.g. gui/racks/3Shelf.dds,
--     gui/racks/5ShelfCorner.dds; 260 x 500 px, rack filling the frame) it is shown behind the bars.
--   * Right: the board selector, the PAGE selector, and up to 18 items of that page.
--     The items come from the item list (xml/items.xml + the player's own file, see OSE_Catalog.lua): one page per
--     "page" name in that list. Items whose listed size cannot fit any board of this rack are left out.
--   * OK sends the board's whole setting to the server and the screen stays open for the next board. Back closes.
--     Turning the page keeps what was clicked; switching to another BOARD without OK drops the unsaved changes.
OSE_SetupDialog = {}
local M = OSE_SetupDialog
local dialogMt = Class(M, MessageDialog)

local MOD_NAME = g_currentModName
local MOD_DIR = g_currentModDirectory
local function txt(key) return g_i18n:getText(key, MOD_NAME) end
local function dbg(...) if OSE_Debug ~= nil then OSE_Debug.log(...) end end

local NUM_ROWS = 18                                   -- item rows in the XML = items per page
local COLOR_BOARD = { 0.55, 0.57, 0.60, 1 }
local COLOR_SELECTED = { 0.20, 0.85, 0.25, 1 }

function M.new(target, customMt)
    local self = MessageDialog.new(target, customMt or dialogMt)
    self.rack, self.board, self.rule = nil, 1, {}
    self.pages, self.page, self.rows = {}, 1, {}
    return self
end

function M.register()
    local dialog = M.new()
    g_gui:loadGui(MOD_DIR .. "gui/OSE_SetupDialog.xml", "OSE_SetupDialog", dialog)
    M.INSTANCE = dialog
    dbg("SETUP screen loaded")
end

function M.show(rack)
    if rack == nil or rack.isDeleted then return end
    if rawget(M, "INSTANCE") == nil then M.register() end
    local dialog = M.INSTANCE
    dialog.rack = rack
    dialog.board = 1
    dialog.page = 1
    local ok, err = pcall(dialog.setupForRack, dialog)
    if not ok then
        Logging.warning("[OSE] setup screen could not be filled: %s", tostring(err))
    end
    g_gui:showDialog("OSE_SetupDialog")
end

--- the server confirmed a change: show the rack's real state again
function M.onServerApplied()
    local dialog = rawget(M, "INSTANCE")
    if dialog ~= nil and dialog.rack ~= nil and not dialog.rack.isDeleted then
        pcall(dialog.loadBoard, dialog)
    end
end

--- a rack's floor marker was switched (by anyone): if this screen shows that rack, show the new state
function M.onMarkerChanged(rack)
    local dialog = rawget(M, "INSTANCE")
    if dialog ~= nil and dialog.rack == rack and rack ~= nil and not rack.isDeleted then
        pcall(dialog.refreshMarker, dialog)
    end
end

--- a rack's parts tub was put on / taken off (by anyone), or a switch was refused (rack = nil): show the real state.
-- The tub changes the bottom board's room, so the whole screen is filled again.
function M.onTubChanged(rack)
    local dialog = rawget(M, "INSTANCE")
    if dialog ~= nil and dialog.rack ~= nil and (rack == nil or dialog.rack == rack) and not dialog.rack.isDeleted then
        local board, page = dialog.board, dialog.page
        pcall(dialog.setupForRack, dialog)
        dialog.board = math.max(1, math.min(board or 1, dialog.rack:getOseBoardCount()))
        dialog.page = math.max(1, math.min(page or 1, #dialog.pages))
        pcall(function()
            dialog.boardOption:setState(dialog.board)
            dialog.pageOption:setState(dialog.page)
            dialog:loadBoard()
        end)
    end
end

--- is this screen on show right now?
function M.isOpen()
    local dialog = rawget(M, "INSTANCE")
    return dialog ~= nil and dialog.rack ~= nil
end

-- the "Rack" choice (the GUI elements are still called tubLabel / tubOption): the same list the placer steps
-- through - the six board sets, then the 2-board rack with the used parts tub. Changing it changes the STANDING
-- rack at once (2026-12-29: the rack stays where it is, must be empty, free).
function M:refreshTub()
    if self.tubLabel ~= nil then self.tubLabel:setVisible(true) end
    if self.tubOption ~= nil then
        self.tubOption:setVisible(true)
        self.tubOption:setState(OSE_Rack.getChoice(self.rack))
    end
end

function M:refreshMarker()
    if self.markerOption ~= nil and self.rack ~= nil and self.rack.getOseMarker ~= nil then
        self.markerOption:setState(self.rack:getOseMarker() and 2 or 1)
    end
end

function M:onOpen()
    M:superClass().onOpen(self)
end

function M:onClose()
    self.rack = nil
    M:superClass().onClose(self)
end

---------------------------------------------------------------------------------------------------
-- filling

-- can an item of this listed size stand on any board of this rack? (no listed size = cannot tell = shown)
local function fitsRack(rack, entry)
    if entry.width == nil or entry.height == nil or entry.length == nil then return true end
    local storage = rack.spec_objectStorage
    for _, area in ipairs(storage ~= nil and storage.storageArea.area or {}) do
        if entry.width < area.sizeX and entry.length < area.sizeZ and entry.height <= (area.maxHeight or 0) + 0.001 then return true end
    end
    return false
end

function M:setupForRack()
    local rack = self.rack
    local kind = OSE_Registry.getKindOf(rack)
    local layoutIndex = rack:getOseLayout()
    local layout = OSE_Registry.LAYOUTS[layoutIndex]

    self.titleText:setText(string.format("%s - %s", txt("ose_menuSetupTitle"),
        txt(kind ~= nil and kind.nameKey or "ose_rackStraightName") .. ", " .. txt(rack:getOseTub() and "ose_layout2Tub" or layout.nameKey)))
    self.boardLabel:setText(txt("ose_setupBoardLabel"))
    self.pageLabel:setText(txt("ose_setupPageLabel"))
    self.hintText:setText(txt("ose_setupScreenHint"))
    -- the rack's floor marker: one switch for the whole rack, applied at once (not part of a board's OK)
    if self.markerLabel ~= nil then self.markerLabel:setText(txt("ose_setupMarkerLabel")) end
    if self.markerOption ~= nil then self.markerOption:setTexts({ txt("ose_setupMarkerOff"), txt("ose_setupMarkerOn") }) end
    self:refreshMarker()
    -- the "place a rack" line of the on-foot key help: this player's own choice, not the rack's (OSE_Placer)
    if self.placeKeyLabel ~= nil then self.placeKeyLabel:setText(txt("ose_setupPlaceKeyLabel")) end
    if self.placeKeyOption ~= nil then
        self.placeKeyOption:setTexts({ txt("ose_setupPlaceKeyHidden"), txt("ose_setupPlaceKeyShown") })
        self.placeKeyOption:setState(OSE_Placer.getShowStartKey() and 2 or 1)
    end
    -- the parts tub on the bottom board: also for the whole rack and applied at once; only while that board is empty
    if self.tubLabel ~= nil then self.tubLabel:setText(txt("ose_setupLayoutLabel")) end
    if self.tubOption ~= nil then
        local choiceTexts = {}
        for c, choice in ipairs(OSE_Registry.CHOICES) do choiceTexts[c] = txt(choice.nameKey) end
        self.tubOption:setTexts(choiceTexts)
    end
    self:refreshTub()

    local boardTexts = {}
    for b = 1, rack:getOseBoardCount() do boardTexts[b] = OSE_Interact.boardLabel(rack, b) end
    self.boardOption:setTexts(boardTexts)
    self.boardOption:setState(1)

    -- pages: the item list's pages, each cut into screens of NUM_ROWS; items that cannot fit this rack are left out
    self.pages = {}
    local hidden = 0
    for _, pageName in ipairs(OSE_Catalog.pages) do
        local items = {}
        for _, entry in ipairs(OSE_Catalog.entries) do
            if entry.page == pageName then
                if fitsRack(rack, entry) then items[#items + 1] = entry else hidden = hidden + 1 end
            end
        end
        local part = 0
        for first = 1, #items, NUM_ROWS do
            part = part + 1
            local page = { name = pageName .. (#items > NUM_ROWS and (" " .. part) or ""), items = {} }
            for i = first, math.min(first + NUM_ROWS - 1, #items) do page.items[#page.items + 1] = items[i] end
            self.pages[#self.pages + 1] = page
        end
    end
    if #self.pages == 0 then self.pages[1] = { name = "-", items = {} } end
    -- the board under the used parts tub only ever shows the used parts rows
    self.usedPage = { name = "-", items = {} }
    for _, entry in ipairs(OSE_Catalog.entries) do
        if entry.usedRow and #self.usedPage.items < NUM_ROWS then self.usedPage.items[#self.usedPage.items + 1] = entry end
    end
    local pageTexts = {}
    for i, page in ipairs(self.pages) do pageTexts[i] = page.name end
    self.pageOption:setTexts(pageTexts)
    self.page = math.min(self.page, #self.pages)
    self.pageOption:setState(self.page)

    -- the picture: a photo of this rack if one has been added, and the bars of this layout
    local group = kind ~= nil and OSE_Registry.getGroupName(kind, layoutIndex) or layout.group
    local photo = MOD_DIR .. "gui/racks/" .. group .. ".dds"
    local hasPhoto = fileExists(photo)
    if self.rackPhoto ~= nil then
        if hasPhoto then self.rackPhoto:setImageFilename(photo) end
        self.rackPhoto:setVisible(hasPhoto)
    end
    self.slots = OSE_Rack.getBoardSlots(rack)
    dbg("SETUP screen for '%s': %d board(s), %d page(s), %d item(s) hidden (cannot fit), photo %s", group, rack:getOseBoardCount(),
        #self.pages, hidden, hasPhoto and "shown" or "none (drawn rack only)")

    self:loadBoard()
end

-- show the rack's stored setting of the selected board
function M:loadBoard()
    self.rule = OSE_Catalog.copyRule(self.rack:getOseBoardMask(self.board))
    self:fillPage()
end

-- the rows of the current page: names, choices, and the current choice of each
function M:fillPage()
    local page = self.pages[self.page] or { items = {} }
    local tubBoard = self.rack ~= nil and self.rack:getOseTub() and self.board == OSE_Registry.TUB.board
    if tubBoard and self.usedPage ~= nil then page = self.usedPage end
    if self.pageOption ~= nil then self.pageOption:setDisabled(tubBoard == true) end
    self.rows = {}
    for i = 1, NUM_ROWS do
        local entry = page.items[i]
        local label, option = self["label" .. i], self["content" .. i]
        if label ~= nil and option ~= nil then
            label:setVisible(entry ~= nil)
            option:setVisible(entry ~= nil)
            if entry ~= nil then
                local choices = OSE_Catalog.getChoices(entry)
                local texts = {}
                for c, choice in ipairs(choices) do
                    texts[c] = (choice.state == 0 and txt("ose_setupNo")) or (choice.name == "Yes" and txt("ose_setupYes"))
                        or (choice.name == "Any brand" and txt("ose_setupAnyBrand")) or choice.name
                end
                self.rows[i] = { entry = entry, choices = choices }
                label:setText(entry.name)
                option:setTexts(texts)
            end
        end
    end
    self:refresh()
end

function M:refresh()
    local rack = self.rack
    for i = 1, NUM_ROWS do
        local row, option = self.rows[i], self["content" .. i]
        if row ~= nil and option ~= nil then
            local state = OSE_Catalog.getState(self.rule, row.entry)
            local position = 1
            for c, choice in ipairs(row.choices) do
                if choice.state == state then position = c break end
            end
            option:setState(position)
        end
    end
    -- bars: only this layout's boards, the selected one highlighted
    local selectedSlot = self.slots[self.board]
    local present = {}
    for _, slot in ipairs(self.slots) do present[slot] = true end
    for slot = 1, 5 do
        local bar = self["bar" .. slot]
        if bar ~= nil then
            bar:setVisible(present[slot] == true)
            local c = slot == selectedSlot and COLOR_SELECTED or COLOR_BOARD
            bar:setImageColor(nil, c[1], c[2], c[3], c[4])
        end
    end
    local onBoard = OSE_Rack.countOnBoard(rack, self.board)
    local saved = rack:getOseBoardMask(self.board)
    local changed = OSE_Catalog.ruleToText(saved) ~= OSE_Catalog.ruleToText(self.rule)
    self.subText:setText(string.format(txt("ose_setupSub"), OSE_Interact.boardLabel(rack, self.board),
        OSE_Catalog.describeRule(saved), onBoard) .. (changed and ("  " .. txt("ose_setupUnsaved")) or "")
        .. ((rack:getOseTub() and self.board == OSE_Registry.TUB.board) and ("  " .. txt("ose_setupTubBoard")) or ""))
    self.rackCaption:setText(OSE_Interact.boardLabel(rack, self.board))
end

---------------------------------------------------------------------------------------------------
-- input

function M:onClickBoard(state)
    if self.rack == nil or type(state) ~= "number" then return end
    self.board = math.max(1, math.min(state, self.rack:getOseBoardCount()))
    self:loadBoard()
end

-- the "place a rack" line in the on-foot key help shown / hidden: applied at once, kept for this player
function M:onClickPlaceKey(state)
    OSE_Placer.setShowStartKey(state == 2)
end

-- floor marker of this rack on / off: sent straight away, no OK needed
function M:onClickMarker(state)
    if self.rack == nil or type(state) ~= "number" then return end
    OSE_Interact.requestMarker(self.rack, state == 2)
end

-- the "Rack" choice: sent straight away, no OK needed (the server refuses while the rack holds anything)
function M:onClickTub(state)
    if self.rack == nil or type(state) ~= "number" then return end
    OSE_Interact.requestLayout(self.rack, state)
end

function M:onClickPage(state)
    if self.rack == nil or type(state) ~= "number" then return end
    self.page = math.max(1, math.min(state, #self.pages))
    self:fillPage()             -- the clicked settings (self.rule) are kept across pages
end

function M:onContentChanged(index, position)
    local row = self.rows[index]
    if row == nil or self.rack == nil then return end
    local choice = row.choices[position] or row.choices[1]
    OSE_Catalog.setState(self.rule, row.entry, choice.state)
    self:refresh()
end

for i = 1, NUM_ROWS do
    M["onClickContent" .. i] = function(self, state)
        self:onContentChanged(i, state)
    end
end

function M:onClickOk()
    if self.rack == nil then return end
    dbg("SETUP screen OK: board %d -> %s", self.board, OSE_Catalog.ruleToText(self.rule))
    OSE_Interact.requestSetup(self.rack, self.board, OSE_Catalog.copyRule(self.rule))
    -- stays open: the answer (OSE_Interact.showResult -> onServerApplied) refreshes it
end

function M:onClickBack()
    self:close()
end
