local scheduler = require("./scheduler")
local store = require("./store")
local importer = require("./importer")
local linked = require("./linked")
local Fields = require("./fields")
local Views = require("./views")

local GRADES = { "Again", "Hard", "Good", "Easy" }
local MAX_TIMER_MS = 2147483647
local QUIET_REFRESH_MS = 6000
local SCHEDULE_KEYS = { "phase", "due", "interval", "ease", "step", "reps", "lapses" }
local SINGLE = {
	home = {
		a = "add",
		b = "browse",
		i = "import",
		p = "pin",
		r = "review",
		j = "down",
		k = "up",
		s = "sync",
		f = "refresh",
		x = "export",
	},
	browse = { a = "add", d = "delete", e = "edit", j = "down", k = "up", ["/"] = "search", slash = "search" },
	done = { r = "review" },
}

local function trim(text)
	return (string.match(text, "^%s*(.-)%s*$"))
end
local function cardDeck(card)
	local d = card.deck
	return type(d) == "string" and d ~= "" and d or "Default"
end
local function isPackageCard(card)
	return card ~= nil and type(card.origin) == "table" and card.origin.kind == "anki"
end
local function isPackageRoot(link)
	return link ~= nil and link.kind == "package"
end
local function emptyLibrary()
	return { cards = tern.json.array({}), nextId = 1, revision = 0 }
end
local function clearForm(s)
	s.fields, s.editId, s._from, s.busy = nil, nil, nil, false
end
local function inForm(s)
	return s.screen == "edit"
		or s.screen == "import"
		or s.screen == "search"
		or s.screen == "sync"
		or s.screen == "export"
end
local function cancelWake(s)
	if s._timer then
		s._timer:cancel()
		s._timer = nil
	end
	s._wake = nil
end
local function cancelQuiet(s)
	if s._quietTimer then
		s._quietTimer:cancel()
		s._quietTimer = nil
	end
	s._quietToken = nil
end
local function syncCurrent(s)
	if s.current then
		s.current = store.find(s.lib, s.current.id)
	end
end
local function sameSchedule(a, b)
	for _, key in ipairs(SCHEDULE_KEYS) do
		if a[key] ~= b[key] then
			return false
		end
	end
	return true
end
local function undoStillValid(link, newLink, undo)
	local oldCard = store.find(link.lib, undo.cardId)
	local newCard = store.find(newLink.lib, undo.cardId)
	if not oldCard or not newCard then
		return false
	end
	if oldCard.source ~= newCard.source or oldCard.front ~= newCard.front or oldCard.back ~= newCard.back then
		return false
	end
	if not sameSchedule(newCard.schedule, undo.next) then
		return false
	end
	local oldOrigin, newOrigin = oldCard.origin, newCard.origin
	if type(oldOrigin) == "table" and type(newOrigin) == "table" then
		if oldOrigin.kind ~= newOrigin.kind then
			return false
		end
		if oldOrigin.kind == "anki" then
			if oldOrigin.key ~= newOrigin.key then
				return false
			end
		elseif oldOrigin.first ~= newOrigin.first or oldOrigin.slot ~= newOrigin.slot then
			return false
		end
	end
	local oldEntry = link.entries and link.entries[newCard.source]
	local newEntry = newLink.entries and newLink.entries[newCard.source]
	if not oldEntry or not newEntry or oldEntry.kind ~= newEntry.kind then
		return false
	end
	if oldEntry.kind == "markdown" and oldEntry.hash ~= newEntry.hash then
		return false
	end
	return true
end
local function refreshLib(s)
	if s.link then
		s.lib = s.link.lib
		s._halted = false
		syncCurrent(s)
		return true
	end
	local wasHalted, ok, lib = s._halted, pcall(store.load)
	if not ok or type(lib) ~= "table" then
		s._halted, s.error = true, "Could not load flashcards: " .. tostring(lib)
		return false
	end
	s.lib, s._halted = lib, false
	if wasHalted then
		s.error = nil
	end
	syncCurrent(s)
	return true
end
local function saveLib(s)
	if s.link then
		s.error = "Cannot write to the local collection while a folder is linked."
		return false
	end
	local ok, err = pcall(store.save, s.lib)
	if ok then
		s.error = nil
		return true
	end
	local message, loaded, lib = tostring(err), pcall(store.load)
	if loaded and type(lib) == "table" then
		s.lib, s._halted = lib, false
		syncCurrent(s)
	else
		s._halted = true
	end
	s.error = message
	return false
end
local function loadOrder(s)
	local ok, order = pcall(store.deckOrder, s.lib, s.link)
	if ok then
		return order
	end
	s.error = "Could not read deck order: " .. tostring(order)
	return nil
end
local function saveOrder(s, order)
	if not s.link then
		s.lib.deckOrder = order
		return saveLib(s)
	end
	local ok, err = pcall(store.saveLinkedOrder, s.link, order)
	if not ok then
		s.error = "Could not save deck order: " .. tostring(err)
	end
	return ok
end
local function syncHome(s)
	local order = loadOrder(s)
	s.sort = order and order.sort or "name"
	-- Render and hit-test the same ordering until a library or due-time change.
	local decks = store.decks(s.lib, os.time(), order)
	s.decks = decks
	for i, deck in ipairs(decks) do
		if deck.name == s.deck then
			s.index = i
			return
		end
	end
	s.index, s.deck = 1, decks[1].name or ""
end
local function nextDueFor(s, now, deck)
	local best
	for _, card in ipairs(s.lib.cards) do
		local due = card.schedule.due
		if due > now and (deck == nil or deck == "" or cardDeck(card) == deck) and (not best or due < best) then
			best = due
		end
	end
	return best
end
local wake, armQuiet, refreshLink
local function armWake(s)
	cancelWake(s)
	armQuiet(s)
	if s._stopped or (s.screen ~= "home" and s.screen ~= "done") then
		return
	end
	local now = os.time()
	local due = s.screen == "done" and (s.nextDue or nextDueFor(s, now, s.deck))
		or (s.screen == "home" and nextDueFor(s, now, nil))
	if not due or due <= now then
		return
	end
	local token = {}
	s._wake = token
	s._timer = tern.timer(math.min((due - now) * 1000 + 100, MAX_TIMER_MS), function()
		if s._stopped or s._wake ~= token then
			return
		end
		s._timer, s._wake = nil, nil
		wake(s)
	end)
end
armQuiet = function(s)
	cancelQuiet(s)
	if s._stopped or not s.link or (s.screen ~= "home" and s.screen ~= "done") then
		return
	end
	local token = {}
	s._quietToken = token
	s._quietTimer = tern.timer(QUIET_REFRESH_MS, function()
		if s._stopped or s._quietToken ~= token then
			return
		end
		s._quietTimer, s._quietToken = nil, nil
		if s.screen ~= "home" and s.screen ~= "done" then
			return
		end
		if s._refreshing then
			armQuiet(s)
			return
		end
		if not refreshLink(s, {}) then
			armQuiet(s)
		end
	end)
end
refreshLink = function(s, opts)
	opts = opts or {}
	if s._stopped or not s.link or s._refreshing then
		return false
	end
	local link = s.link
	local token = {}
	s._refreshing, s._refreshToken = true, token
	cancelQuiet(s)
	local ok, callErr = pcall(linked.refresh, link, function(newLink, err)
		if s._stopped or s._refreshToken ~= token then
			return
		end
		s._refreshing, s._refreshToken = false, nil
		if s.busy then
			return
		end
		local allowed = s.screen == "home" or s.screen == "done" or (opts.manual and s.screen == "sync")
		if not allowed or s.link ~= link then
			armQuiet(s)
			return
		end
		if err or not newLink then
			local msg = tostring(err or "Could not refresh folder.")
			s._refreshError = msg
			if s.error ~= msg then
				s.error = msg
				if s._cx then
					s._cx:render()
				end
			end
			armQuiet(s)
			return
		end
		local changed = newLink ~= link
		local clearedError = false
		local now = os.time()
		if changed then
			if s._refreshError and s.error == s._refreshError then
				s.error = nil
				clearedError = true
			end
			s._refreshError = nil
			s.link, s.lib = newLink, newLink.lib
			if s.screen == "home" then
				syncHome(s)
			elseif s.screen == "done" then
				if s._undo and not undoStillValid(link, newLink, s._undo) then
					s.canUndo, s._undo = false, nil
				end
				s.nextDue = nextDueFor(s, now, s.deck)
			end
		elseif s._refreshError then
			if s.error == s._refreshError then
				s.error = nil
				clearedError = true
			end
			s._refreshError = nil
		end
		if opts.manual then
			s.error, s.message = nil, "Folder refreshed"
		end
		if changed then
			armWake(s)
		else
			armQuiet(s)
		end
		if changed or opts.manual or clearedError then
			if s._cx then
				s._cx:render()
			end
		end
	end)
	if not ok then
		if s._refreshToken == token then
			s._refreshing, s._refreshToken = false, nil
		end
		local msg = tostring(callErr)
		if s.screen == "home" or s.screen == "done" or (opts.manual and s.screen == "sync") then
			s._refreshError = msg
			if s.error ~= msg then
				s.error = msg
				if s._cx then
					s._cx:render()
				end
			end
		end
		armQuiet(s)
		return false
	end
	return true
end
wake = function(s)
	if s._stopped or not refreshLib(s) then
		if not s._stopped and s._cx then
			s._cx:render()
		end
		return
	end
	local now = os.time()
	if s.screen == "done" then
		local queue = store.queue(s.lib, s.deck, now)
		if #queue > 0 then
			s.screen, s.current, s.revealed, s.remaining, s.nextDue, s.message =
				"review", queue[1], false, #queue, nil, nil
		else
			s.remaining, s.nextDue = 0, nextDueFor(s, now, s.deck)
		end
	elseif s.screen == "home" then
		syncHome(s)
	else
		return
	end
	if s._cx then
		s._cx:render()
	end
	armWake(s)
end
local function settleReview(s, now)
	local queue = store.queue(s.lib, s.deck, now)
	if #queue > 0 then
		s.screen, s.current, s.revealed, s.remaining, s.nextDue = "review", queue[1], false, #queue, nil
	else
		s.screen, s.current, s.revealed, s.remaining, s.nextDue = "done", nil, false, 0, nextDueFor(s, now, s.deck)
	end
	armWake(s)
	return #queue
end
local function enterHome(s, message)
	s.error, s.message = nil, message
	refreshLib(s)
	clearForm(s)
	s.screen, s.current, s.revealed = "home", nil, false
	s.reviewed, s.remaining, s.nextDue, s.canUndo, s._undo, s.query = 0, 0, nil, false, nil, ""
	syncHome(s)
	armWake(s)
end
local function showBrowse(s, fresh)
	if fresh then
		if s._halted and not refreshLib(s) then
			return
		end
		s.error, s.message, s.query, s.index = nil, nil, "", 1
	end
	clearForm(s)
	s.current, s.revealed, s.screen = nil, false, "browse"
	s.index = math.clamp(s.index, 1, math.max(1, #store.browse(s.lib, s.deck, s.query)))
	armWake(s)
end
local function openForm(s, cx, screen, order, initial, focus, editId, from)
	s.error, s.message, s.current, s.revealed = nil, nil, nil, false
	clearForm(s)
	s.editId, s._from, s.fields, s.screen = editId, from, Fields.new(order, initial), screen
	armWake(s)
	Fields.focus(s.fields, cx, focus)
end
local function openEdit(s, cx, card, from)
	if s._halted then
		return
	end
	if isPackageCard(card) then
		s.screen, s.current = "preview", card
		s.error, s.message = nil, nil
		return
	end
	if not card and isPackageRoot(s.link) then
		s.error, s.message = "Cards cannot be added to a linked .apkg file. Link a folder instead.", nil
		if s._cx then
			s._cx:render()
		end
		return
	end
	local deck = card and cardDeck(card) or (s.deck ~= "" and s.deck or "Default")
	if card and type(card.origin) == "table" and card.origin.kind == "markdown" and card.origin.format == "cloze" then
		openForm(
			s,
			cx,
			"edit",
			{ "cloze", "deck" },
			{ cloze = card.origin.cloze or card.front or "", deck = deck },
			"cloze",
			card.id,
			from
		)
		return
	end
	openForm(
		s,
		cx,
		"edit",
		{ "front", "back", "deck" },
		{ front = card and card.front or "", back = card and card.back or "", deck = deck },
		"front",
		card and card.id or nil,
		from
	)
end
local function openImport(s, cx)
	if not s._halted then
		openForm(s, cx, "import", { "input" }, { input = "" }, "input", nil, nil)
	end
end
local function openSync(s, cx)
	openForm(s, cx, "sync", { "path" }, { path = s.link and s.link.root or "" }, "path", nil, nil)
end
local function openExport(s, cx)
	if #s.lib.cards == 0 then
		s.error, s.message = "No cards to export.", nil
		if s._cx then
			s._cx:render()
		end
		return
	end
	openForm(s, cx, "export", { "path" }, { path = "" }, "path", nil, nil)
end
local function openSearch(s, cx)
	if s._halted and not refreshLib(s) then
		return
	end
	openForm(s, cx, "search", { "query" }, { query = s.query or "" }, "query", nil, nil)
end
local function openConfirm(s, card)
	if s._halted then
		return
	end
	if isPackageCard(card) then
		s.error, s.message =
			"This card belongs to a read-only .apkg package. You can study, grade, and export it, but not delete it.",
			nil
		if s._cx then
			s._cx:render()
		end
		return
	end
	s.error, s.message, s.current, s.revealed = nil, nil, card, false
	clearForm(s)
	s.screen = "confirm"
	armWake(s)
end
local function cancelForm(s)
	if s._halted then
		enterHome(s)
		return
	end
	s.error, s.message = nil, nil
	showBrowse(s, false)
end
local function cancelEdit(s)
	local from = s._from
	clearForm(s)
	if s._halted or from ~= "browse" then
		enterHome(s)
		return
	end
	s.error, s.message = nil, nil
	showBrowse(s, false)
end
local function cancelImport(s)
	s._op = s._op + 1
	clearForm(s)
	enterHome(s)
end
local function linkConnect(s, path, cx, origin)
	path = type(path) == "string" and trim(path) or ""
	if path == "" then
		if origin ~= "startup" then
			s.busy = false
		end
		s.error, s.message = "Enter a folder or .apkg path.", nil
		if s._cx then
			s._cx:render()
		end
		return false
	end
	local startup = origin == "startup"
	local prevRoot = s.link and s.link.root or nil
	local op = s._op + 1
	s._op = op
	local cwd = cx and cx.cwd or nil
	s.connecting = startup
	s.error, s.message, s.busy = nil, nil, true
	cancelQuiet(s)
	s._refreshing, s._refreshToken = false, nil
	if not startup and s._cx then
		s._cx:render()
	end
	local function done(link, err)
		if s._stopped or s._op ~= op then
			return
		end
		s.busy, s.connecting = false, false
		if err or not link then
			s.error = tostring(err or "Could not link folder.")
			if s._cx then
				s._cx:render()
			end
			return
		end
		s.link, s.lib = link, link.lib
		s._halted = false
		s._refreshError = nil
		s._refreshing, s._refreshToken = false, nil
		local kvOk, kvErr = pcall(tern.kv.set, "linkedFolder", link.root)
		local message = prevRoot ~= nil and prevRoot == link.root and "Folder refreshed" or "Folder linked"
		if startup then
			s.current, s.revealed = nil, false
			s.reviewed, s.remaining, s.nextDue, s.canUndo, s._undo, s.query = 0, 0, nil, false, nil, ""
			if kvOk then
				s.error, s.message = nil, nil
			else
				s.error, s.message = message .. ", but could not save it for next launch: " .. tostring(kvErr), nil
			end
			if s.screen == "home" then
				syncHome(s)
			end
			armWake(s)
			if s._cx then
				s._cx:render()
			end
			return
		end
		clearForm(s)
		s.current, s.revealed = nil, false
		s.reviewed, s.remaining, s.nextDue, s.canUndo, s._undo, s.query = 0, 0, nil, false, nil, ""
		s.screen = "home"
		if kvOk then
			s.error, s.message = nil, message
		else
			s.error, s.message = message .. ", but could not save it for next launch: " .. tostring(kvErr), nil
		end
		syncHome(s)
		armWake(s)
		if s._cx then
			s._cx:render()
		end
	end
	local ok, callErr = pcall(linked.connect, path, cwd, done)
	if not ok then
		done(nil, callErr)
	end
	return true
end
local function unlinkFolder(s)
	if s.busy or not s.link then
		return false
	end
	s._op = s._op + 1
	s._refreshing, s._refreshToken = false, nil
	cancelQuiet(s)
	s.link = nil
	s._halted = false
	s._refreshError = nil
	s.lib = emptyLibrary()
	local kvOk, kvErr = pcall(tern.kv.set, "linkedFolder", nil)
	local loaded = refreshLib(s)
	clearForm(s)
	s.screen, s.current, s.revealed = "home", nil, false
	s.reviewed, s.remaining, s.nextDue, s.canUndo, s._undo, s.query = 0, 0, nil, false, nil, ""
	if not kvOk then
		s.error, s.message = "Folder disconnected, but could not clear the saved link: " .. tostring(kvErr), nil
	elseif loaded then
		s.error, s.message = nil, "Folder disconnected"
	else
		s.message = nil
	end
	syncHome(s)
	armWake(s)
	return true
end
local function mutateLinked(s, mutationOp, card, values, failMessage, onSuccess)
	local link = s.link
	s.error, s.message, s.busy = nil, nil, true
	s._op = s._op + 1
	local op = s._op
	cancelQuiet(s)
	if s._cx then
		s._cx:render()
	end
	local finished = false
	local function done(newLink, err)
		if finished then
			return
		end
		finished = true
		if s._stopped or s._op ~= op then
			return
		end
		s.busy = false
		if err or not newLink then
			s.error = tostring(err or failMessage)
			armQuiet(s)
			if s._cx then
				s._cx:render()
			end
			return
		end
		s.link, s.lib = newLink, newLink.lib
		s._refreshing, s._refreshToken = false, nil
		onSuccess()
		if s._cx then
			s._cx:render()
		end
	end
	local ok, callErr = pcall(linked.mutate, link, mutationOp, card, values, done)
	if not ok then
		done(nil, callErr)
	end
end
local function submitEdit(s)
	if s._halted or not s.fields or s.busy then
		return
	end
	local f, id = s.fields, s.editId
	local from = s._from
	if s.link then
		local card = id and store.find(s.link.lib, id) or nil
		if id and not card then
			s.error = "That card changed in another pane; reopen it and try again."
			return
		end
		if card and isPackageCard(card) then
			s.error = "This card belongs to a read-only .apkg package and cannot be edited."
			return
		end
		if not id and isPackageRoot(s.link) then
			s.error = "Cards cannot be added to a linked .apkg file. Link a folder instead."
			return
		end
		local values
		if
			card
			and type(card.origin) == "table"
			and card.origin.kind == "markdown"
			and card.origin.format == "cloze"
		then
			values = { cloze = f.values.cloze or "", deck = f.values.deck or "" }
		else
			values = { front = f.values.front or "", back = f.values.back or "", deck = f.values.deck or "" }
		end
		mutateLinked(s, id and "edit" or "add", id and card or nil, values, "Could not save card.", function()
			local message = id and "Card updated" or "Card added"
			clearForm(s)
			if from == "browse" then
				showBrowse(s, false)
				s.message = message
			else
				enterHome(s, message)
			end
		end)
		return
	end
	local ok, res
	if id then
		ok, res = pcall(store.edit, s.lib, id, f.values.deck, f.values.front, f.values.back)
	else
		ok, res = pcall(store.add, s.lib, f.values.deck, f.values.front, f.values.back)
	end
	if not ok then
		s.error = tostring(res)
		return
	end
	if not saveLib(s) then
		return
	end
	local message = id and "Card updated" or "Card added"
	clearForm(s)
	if from == "browse" then
		showBrowse(s, false)
		s.message = message
	else
		enterHome(s, message)
	end
end
local function importStop(s, message)
	s.busy, s.error = false, message
	s._cx:render()
end
local function submitImport(s, cx, input)
	if s._halted or s.busy then
		return
	end
	if input:match("^%s*$") then
		s.error, s.message = "Paste Markdown or enter a file or folder path.", nil
		return
	end
	s.error, s.message, s.busy = nil, nil, true
	s._op = s._op + 1
	local op = s._op
	local ok, err = pcall(importer.read, input, cx and cx.cwd, function(cards, readErr, targetPath)
		if s._stopped or s._op ~= op then
			return
		end
		if targetPath then
			linkConnect(s, targetPath, cx, "import")
			return
		end
		if s.link then
			importStop(s, "Unlink the folder before importing pasted Markdown or a single file.")
			return
		end
		if readErr or cards == nil or #cards == 0 then
			local msg = readErr or (cards and "No flashcards were found." or "Could not import cards.")
			importStop(s, tostring(msg))
			return
		end
		local merged, added, skipped = pcall(store.merge, s.lib, cards)
		if not merged then
			importStop(s, tostring(added))
			return
		end
		if not saveLib(s) then
			importStop(s, s.error)
			return
		end
		local message = added > 0 and string.format("Imported %d card%s", added, added == 1 and "" or "s")
			or string.format("No new cards (%d duplicate%s skipped)", skipped, skipped == 1 and "" or "s")
		if added > 0 and skipped > 0 then
			message = message .. string.format(" (%d skipped)", skipped)
		end
		s.busy = false
		enterHome(s, message)
		s._cx:render()
	end)
	if not ok and s._op == op then
		s._op = s._op + 1
		importStop(s, tostring(err))
	end
end
local function submitSync(s, cx)
	if s.busy or not s.fields then
		return
	end
	local path = trim(s.fields.values.path or "")
	if path == "" then
		s.error, s.message = "Enter a folder or .apkg path.", nil
		if s._cx then
			s._cx:render()
		end
		return
	end
	linkConnect(s, path, cx, "sync")
end
local function submitExport(s, cx)
	if s.busy or not s.fields then
		return
	end
	local path = trim(s.fields.values.path or "")
	if path == "" then
		s.error, s.message = "Enter a file path for the exported .apkg.", nil
		if s._cx then
			s._cx:render()
		end
		return
	end
	s.error, s.message, s.busy = nil, nil, true
	s._op = s._op + 1
	local op = s._op
	local cwd = cx and cx.cwd or nil
	local lib, deck = s.lib, s.deck or ""
	if s._cx then
		s._cx:render()
	end
	local finished = false
	local function done(count, err)
		if finished then
			return
		end
		finished = true
		if s._stopped or s._op ~= op then
			return
		end
		s.busy = false
		if err or count == nil then
			s.error = tostring(err or "Could not export cards.")
			if s._cx then
				s._cx:render()
			end
			return
		end
		local message = string.format("Exported %d card%s to %s", count, count == 1 and "" or "s", path)
		enterHome(s, message)
		if s._cx then
			s._cx:render()
		end
	end
	local ok, callErr = pcall(linked.export, lib, deck, path, cwd, done)
	if not ok then
		done(nil, callErr)
	end
end
local function submitSearch(s)
	if not s.fields then
		return
	end
	s.query, s.index = s.fields.values.query, 1
	showBrowse(s, false)
end
local function confirmDelete(s)
	if s._halted or s.busy then
		return
	end
	local card = s.current
	if not card then
		showBrowse(s, false)
		return
	end
	if s.link then
		if isPackageCard(card) then
			s.error = "This card belongs to a read-only .apkg package and cannot be deleted."
			if s._cx then
				s._cx:render()
			end
			return
		end
		mutateLinked(s, "remove", card, {}, "Could not delete card.", function()
			s.error, s.current = nil, nil
			showBrowse(s, false)
			s.message = "Card deleted"
		end)
		return
	end
	local ok, err = pcall(store.remove, s.lib, card.id)
	if not ok then
		s.error = tostring(err)
		if refreshLib(s) then
			showBrowse(s, false)
		else
			enterHome(s)
		end
		return
	end
	if not saveLib(s) then
		if s._halted then
			enterHome(s)
		else
			showBrowse(s, false)
		end
		return
	end
	s.error, s.current = nil, nil
	showBrowse(s, false)
	s.message = "Card deleted"
end
-- A sequence orders rapid ratings even within one second. Undo restores only
-- this deck's previous position, never a later review from another pane.
local function persistRating(s, card, schedule, undo, restoring)
	s.error = nil
	local order = loadOrder(s)
	if order then
		local deck = undo.deck
		if restoring then
			if undo.serial and order.recent[deck] == undo.serial then
				order.recent[deck] = undo.previous
			elseif s.link then
				return true
			end
		else
			order.serial += 1
			undo.previous, undo.serial = order.recent[deck], order.serial
			order.recent[deck] = order.serial
		end
		if not s.link then
			card.schedule = schedule
		end
		if saveOrder(s, order) then
			return true
		end
	end
	-- The linked source has already committed the rating.
	if s.link then
		s.error = "Rating saved. " .. s.error
		return true
	end
	return false
end
local function rateCard(s, grade)
	if s._halted or s.busy or s.screen ~= "review" or not s.revealed or not s.current then
		return
	end
	grade = math.floor(tonumber(grade) or 0)
	if grade < 1 or grade > 4 then
		return
	end
	local now, card = os.time(), s.current
	local nextSchedule = scheduler.rate(card.schedule, grade, now)
	local undo = { cardId = card.id, deck = cardDeck(card), schedule = card.schedule, reviewed = s.reviewed }
	local function finish()
		local updated = if s.link then store.find(s.lib, card.id) else card
		if not updated then
			s.error = "That card no longer exists."
			settleReview(s, now)
			return
		end
		if not persistRating(s, updated, nextSchedule, undo, false) then
			if s._halted then
				enterHome(s)
			else
				settleReview(s, now)
			end
			return
		end
		undo.next = updated.schedule
		s._undo, s.canUndo, s.reviewed = undo, true, s.reviewed + 1
		s.message = GRADES[grade] .. " · " .. scheduler.interval(nextSchedule, now)
		settleReview(s, now)
	end
	if s.link then
		mutateLinked(s, "rate", card, nextSchedule, "Could not save rating.", finish)
	else
		finish()
	end
end
local function undoLast(s)
	if s._halted or s.busy or not s.canUndo or not s._undo then
		return
	end
	if s.screen ~= "review" and s.screen ~= "done" then
		return
	end
	local undo, now = s._undo, os.time()
	if not refreshLib(s) then
		return
	end
	local card = store.find(s.lib, undo.cardId)
	if not card or not sameSchedule(card.schedule, undo.next) then
		s.error = not card and "That card no longer exists."
			or "That card changed in another pane; the last rating cannot be undone."
		s.canUndo, s._undo = false, nil
		settleReview(s, now)
		if s._cx then
			s._cx:render()
		end
		return
	end
	local function finish()
		local restored = if s.link then store.find(s.lib, undo.cardId) else card
		if not restored then
			s.error = "That card no longer exists."
			s.canUndo, s._undo = false, nil
			settleReview(s, now)
			return
		end
		if not persistRating(s, restored, undo.schedule, undo, true) then
			if s._halted then
				enterHome(s)
			else
				settleReview(s, now)
			end
			return
		end
		s.canUndo, s._undo = false, nil
		s.screen, s.current, s.revealed = "review", restored, true
		s.reviewed = undo.reviewed or 0
		s.remaining, s.nextDue, s.message = math.max(1, #store.queue(s.lib, s.deck, now)), nil, "Rating undone"
		armWake(s)
	end
	if s.link then
		mutateLinked(s, "undo", card, undo.schedule, "Could not undo rating.", finish)
	else
		finish()
	end
end
local function startSession(s, again)
	s.error, s.message = nil, nil
	if not refreshLib(s) then
		armWake(s)
		return
	end
	clearForm(s)
	s.canUndo, s._undo, s.reviewed = false, nil, 0
	if settleReview(s, os.time()) == 0 and again then
		s.message = "No cards are due yet."
	end
end
local function selectDeck(s, i)
	i = math.floor(tonumber(i) or 0)
	local deck = s.decks[i]
	if not deck or i == s.index then
		return false
	end
	s.index, s.deck = i, deck.name
	return true
end
local function changeOrder(s, sort)
	if s._halted or #s.decks < 2 or (not sort and s.deck == "") then
		return false
	end
	local order = loadOrder(s)
	if not order then
		return true
	end
	s.error, s.message = nil, nil
	if sort then
		order.sort = sort
	elseif order.pinned[s.deck] then
		order.pinned[s.deck] = nil
	else
		order.pinned[s.deck] = true
	end
	saveOrder(s, order)
	syncHome(s)
	armWake(s)
	return true
end
local function moveBrowse(s, delta)
	local cards = store.browse(s.lib, s.deck, s.query)
	if #cards == 0 then
		return false
	end
	local i = math.clamp(math.clamp(s.index, 1, #cards) + delta, 1, #cards)
	if i == s.index then
		return false
	end
	s.index = i
	return true
end
local function browseCard(s, value)
	if value ~= nil and value ~= "" then
		return store.find(s.lib, tonumber(value) or 0)
	end
	return store.browse(s.lib, s.deck, s.query)[s.index]
end
local function dispatch(s, act, value, cx)
	if not act or act == "" then
		return false
	end
	local screen = s.screen
	if screen == "home" then
		if act == "up" or act == "down" then
			return selectDeck(s, s.index + (act == "up" and -1 or 1))
		end
		if act == "deck" then
			return selectDeck(s, value)
		end
		if act == "pin" then
			return changeOrder(s, nil)
		elseif act == "demo" and not s.link then
			submitImport(s, cx, tern.plugin.dir .. "/demo/Night Sky.md")
		elseif act == "review" then
			startSession(s, false)
		elseif act == "browse" then
			showBrowse(s, true)
		elseif act == "add" then
			openEdit(s, cx, nil, "home")
		elseif act == "import" then
			openImport(s, cx)
		elseif act == "sync" then
			openSync(s, cx)
		elseif act == "export" then
			if #s.lib.cards == 0 then
				return false
			end
			openExport(s, cx)
		elseif act == "refresh" then
			return refreshLink(s, { manual = true })
		elseif act == "unlink" then
			return unlinkFolder(s)
		else
			return false
		end
	elseif screen == "browse" then
		if act == "up" or act == "down" then
			return moveBrowse(s, act == "up" and -1 or 1)
		end
		if act == "card" or act == "edit" then
			local card = browseCard(s, act == "card" and value or nil)
			if card then
				openEdit(s, cx, card, "browse")
			end
		elseif act == "add" then
			openEdit(s, cx, nil, "browse")
		elseif act == "delete" then
			local card = browseCard(s, value)
			if card then
				openConfirm(s, card)
			end
		elseif act == "search" then
			openSearch(s, cx)
		elseif act == "clear" then
			showBrowse(s, true)
		elseif act == "back" or act == "home" then
			enterHome(s)
		else
			return false
		end
	elseif screen == "preview" then
		if act ~= "back" then
			return false
		end
		showBrowse(s, false)
	elseif screen == "confirm" then
		if act == "confirm" then
			confirmDelete(s)
		elseif act == "back" or act == "cancel" then
			cancelForm(s)
		else
			return false
		end
	elseif screen == "review" then
		if act == "reveal" then
			if s.current and not s.revealed then
				s.revealed = true
			end
		elseif act == "rate" then
			rateCard(s, value)
		elseif act == "undo" then
			undoLast(s)
		elseif act == "back" or act == "home" or act == "end" then
			enterHome(s)
		else
			return false
		end
	elseif screen == "done" then
		if act == "back" or act == "home" then
			enterHome(s)
		elseif act == "review" then
			startSession(s, true)
		elseif act == "undo" then
			undoLast(s)
		else
			return false
		end
	elseif screen == "sync" then
		if act == "back" or act == "cancel" then
			clearForm(s)
			enterHome(s)
		elseif act == "submit" then
			submitSync(s, cx)
		elseif act == "unlink" then
			return unlinkFolder(s)
		elseif act == "refresh" then
			return refreshLink(s, { manual = true })
		else
			return false
		end
	elseif screen == "export" then
		if act == "back" or act == "cancel" then
			clearForm(s)
			enterHome(s)
		elseif act == "submit" then
			submitExport(s, cx)
		else
			return false
		end
	elseif screen == "edit" or screen == "import" or screen == "search" then
		if act == "back" or act == "cancel" then
			if screen == "edit" then
				cancelEdit(s)
			elseif screen == "import" then
				cancelImport(s)
			else
				cancelForm(s)
			end
		elseif act == "submit" then
			if screen == "edit" then
				submitEdit(s)
			elseif screen == "import" then
				submitImport(s, cx, s.fields.values.input)
			else
				submitSearch(s)
			end
		else
			return false
		end
	else
		return false
	end
	return true
end
local function keyAction(s, key)
	local name = key.name
	if not key.shift then
		local map = SINGLE[s.screen]
		if map and map[name] then
			return map[name]
		end
		if (name == "up" or name == "down") and (s.screen == "home" or s.screen == "browse") then
			return name
		end
	end
	if s.screen == "home" and name == "enter" then
		return "review"
	end
	if s.screen == "browse" and name == "enter" then
		return "edit"
	end
	if (s.screen == "browse" or s.screen == "preview") and name == "escape" then
		return "back"
	end
	if s.screen == "confirm" then
		if name == "y" and not key.shift then
			return "confirm"
		end
		if name == "escape" or (name == "n" and not key.shift) then
			return "back"
		end
	elseif s.screen == "review" then
		if name == "escape" then
			return "back"
		end
		if name == "u" and not key.shift then
			return s.canUndo and "undo" or nil
		end
		if name == "space" or name == " " or name == "enter" then
			return not s.revealed and "reveal" or nil
		end
		if s.revealed and not key.shift and (name == "1" or name == "2" or name == "3" or name == "4") then
			return "rate=" .. name
		end
	elseif s.screen == "done" then
		if name == "enter" or name == "escape" then
			return "back"
		end
		if name == "u" and not key.shift then
			return s.canUndo and "undo" or nil
		end
	end
	return nil
end
local block = {
	init = function(cx)
		local s = {
			screen = "home",
			lib = emptyLibrary(),
			_halted = false,
			deck = "",
			index = 1,
			query = "",
			message = nil,
			error = nil,
			busy = false,
			fields = nil,
			editId = nil,
			current = nil,
			revealed = false,
			reviewed = 0,
			remaining = 0,
			nextDue = nil,
			canUndo = false,
			link = nil,
			_refreshing = false,
			_refreshToken = nil,
			_refreshError = nil,
			_quietTimer = nil,
			_quietToken = nil,
			_cx = cx,
			_stopped = false,
			_op = 0,
		}
		refreshLib(s)
		syncHome(s)
		armWake(s)
		local kvOk, saved = pcall(tern.kv.get, "linkedFolder")
		if kvOk and type(saved) == "string" and trim(saved) ~= "" then
			linkConnect(s, saved, cx, "startup")
		end
		return s
	end,
	view = function(s, cx)
		return Views.render(s, cx)
	end,
	title = function()
		return "Flashcards"
	end,
	features = { "edit", "undo" },
	font = "sans",
	unmount = function(s)
		s._stopped = true
		s._op = s._op + 1
		clearForm(s)
		s.current = nil
		cancelWake(s)
		cancelQuiet(s)
		s._refreshing, s._refreshToken = false, nil
	end,
	key = function(s, key, cx)
		if s._stopped then
			return false
		end
		s._cx = cx
		if s.busy then
			return false
		end
		if inForm(s) then
			if key.name == "escape" then
				dispatch(s, "back", nil, cx)
				return true
			end
			if s.fields and Fields.key(s.fields, key, cx) then
				return true
			end
			if key.name == "enter" and not key.shift and not key.ctrl and not key.alt and not key.meta then
				return dispatch(s, "submit", nil, cx)
			end
			return false
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local action = keyAction(s, key)
		if not action then
			return false
		end
		local eq = action:find("=", 1, true)
		if eq then
			return dispatch(s, action:sub(1, eq - 1), action:sub(eq + 1), cx)
		end
		return dispatch(s, action, nil, cx)
	end,
	event = function(s, ev, cx)
		if s._stopped or s.busy then
			return
		end
		s._cx = cx
		if inForm(s) and s.fields and Fields.event(s.fields, ev, cx) then
			return
		end
		if ev.ev == "action" then
			if s.screen == "home" and ev.id == "main.home.section.order.sort" then
				changeOrder(s, ev.act)
			else
				dispatch(s, ev.act, ev.value, cx)
			end
		elseif ev.ev == "change" then
			if s.screen == "home" and ev.id == "main.home.pager" then
				selectDeck(s, (ev.value - 1) * Views.PAGE_HOME + 1)
			elseif s.screen == "browse" and ev.id == "main.browse.pager" then
				moveBrowse(s, (ev.value - 1) * Views.PAGE_BROWSE + 1 - s.index)
			end
		end
	end,
}

tern.block.define("cards", block)
