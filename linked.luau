-- Live two-way link to a local Markdown folder or a read-only .apkg package.
local bridge = require("./bridge")
local markdown = require("./markdown")
local obsidian = require("./obsidian")
local store = require("./store")

local MAX_FILE_BYTES = 1024 * 1024
local READ_BATCH = 8
local NEW_NOTE = "Tern Flashcards.md"
local OVERLAY_PREFIX = "linkedAnki:"
local SCHEDULE_FIELDS = { "phase", "due", "interval", "ease", "step", "reps", "lapses" }
local PHASES = { new = true, learning = true, review = true, relearning = true }
local STALE = "This changed outside Tern. Refresh and try again."

local linked = {}

local function trim(text)
	return (string.gsub(text, "^%s*(.-)%s*$", "%1"))
end
local function isPackage(path)
	return string.lower(path):sub(-5) == ".apkg"
end
local function fileStem(path)
	local base = string.match(path, "([^/\\]+)$") or path
	local lower = string.lower(base)
	if #base > 3 and lower:sub(-3) == ".md" then
		return base:sub(1, #base - 3)
	elseif #base > 9 and lower:sub(-9) == ".markdown" then
		return base:sub(1, #base - 9)
	end
	return base
end
local function join(root, name)
	return (root:match("[/\\]$") and root or root .. "/") .. name
end
local function sortedPaths(entries)
	local paths = {}
	for path in pairs(entries) do
		paths[#paths + 1] = path
	end
	table.sort(paths)
	return paths
end

local function sameSchedule(a, b)
	if type(a) ~= "table" or type(b) ~= "table" or a.phase ~= b.phase then
		return false
	end
	for i = 2, #SCHEDULE_FIELDS do
		if a[SCHEDULE_FIELDS[i]] ~= b[SCHEDULE_FIELDS[i]] then
			return false
		end
	end
	return true
end
local function validSchedule(schedule)
	if type(schedule) ~= "table" or not PHASES[schedule.phase] then
		return false
	end
	for i = 2, #SCHEDULE_FIELDS do
		local value = schedule[SCHEDULE_FIELDS[i]]
		if type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then
			return false
		end
	end
	return true
end

local function overlayKey(packagePath)
	return OVERLAY_PREFIX .. tern.sha256(packagePath)
end

local function readOverlay(packagePath)
	local ok, raw = pcall(tern.kv.get, overlayKey(packagePath))
	if not ok then
		return nil, "Could not read review progress for " .. packagePath .. ": " .. tostring(raw)
	end
	if raw == nil then
		return {}
	end
	local bad = type(raw) ~= "table"
	if not bad then
		for key, schedule in pairs(raw) do
			if type(key) ~= "string" or not validSchedule(schedule) then
				bad = true
				break
			end
		end
	end
	if bad then
		return nil, "Review progress for " .. packagePath .. " is unreadable."
	end
	return raw
end

local function identity(card)
	local origin = card.origin
	if origin.kind == "anki" then
		return card.source .. "\0a\0" .. origin.key
	end
	return card.source .. "\0m\0" .. tostring(origin.first) .. "\0" .. tostring(origin.slot)
end
local function idContext(oldLib)
	local ctx = { byKey = {}, used = {}, nextId = oldLib and math.max(1, oldLib.nextId) or 1 }
	if oldLib then
		for _, card in ipairs(oldLib.cards) do
			ctx.byKey[identity(card)] = card.id
			ctx.nextId = math.max(ctx.nextId, card.id + 1)
		end
	end
	return ctx
end
local function assignId(ctx, card)
	local id = ctx.byKey[identity(card)]
	if id == nil or ctx.used[id] then
		id = ctx.nextId
		while ctx.used[id] do
			id += 1
		end
		ctx.nextId = id + 1
	end
	ctx.used[id] = true
	return id
end
local function toCard(candidate, source, schedule)
	return {
		id = 0,
		deck = candidate.deck,
		front = candidate.front,
		back = candidate.back,
		schedule = schedule or candidate.schedule,
		source = source,
		origin = candidate.origin,
	}
end

local function makeLink(root, requireTag, entries, oldLink, nextId)
	local files, cards = {}, {}
	for _, path in ipairs(sortedPaths(entries)) do
		local entry = entries[path]
		files[#files + 1] = { path = path, stamp = entry.stamp }
		for i = 1, #entry.cards do
			cards[#cards + 1] = entry.cards[i]
		end
	end
	return {
		root = root,
		kind = entries[root] and entries[root].kind == "package" and "package" or "folder",
		requireTag = requireTag == true,
		files = files,
		entries = entries,
		lib = { cards = cards, nextId = nextId, revision = oldLink and oldLink.lib.revision + 1 or 0 },
	}
end

local function refreshPackage(entry)
	local overlay, err = readOverlay(entry.path)
	if not overlay then
		return nil, err
	end
	local cards
	for i = 1, #entry.cards do
		local card = entry.cards[i]
		local saved = overlay[card.origin.key]
		if saved ~= nil and not sameSchedule(saved, card.schedule) then
			if not cards then
				cards = table.clone(entry.cards)
			end
			local copy = table.clone(card)
			copy.schedule = table.clone(saved)
			cards[i] = copy
		end
	end
	if not cards then
		return entry, nil
	end
	local updated = table.clone(entry)
	updated.cards = cards
	return updated, nil
end
local function refreshPackages(link)
	local entries
	for _, file in ipairs(link.files) do
		local entry = link.entries[file.path]
		if entry and entry.kind == "package" then
			local updated, err = refreshPackage(entry)
			if not updated then
				return nil, err
			end
			if updated ~= entry then
				if not entries then
					entries = table.clone(link.entries)
				end
				entries[file.path] = updated
			end
		end
	end
	if not entries then
		return link, nil
	end
	return makeLink(link.root, link.requireTag, entries, link, link.lib.nextId), nil
end

local function loadMarkdown(task, requireTag, ctx)
	local ok, text = pcall(tern.fs.read, task.path, MAX_FILE_BYTES)
	if not ok then
		return nil, "Could not read " .. task.path .. ": " .. tostring(text)
	end
	local defaultDeck
	if not requireTag then
		defaultDeck = fileStem(task.path)
	end
	local okParse, parsed = pcall(obsidian.parse, text, requireTag, task.path, defaultDeck)
	if not okParse then
		return nil, "Could not parse " .. task.path .. ": " .. tostring(parsed)
	end
	local cards = {}
	for _, candidate in ipairs(parsed) do
		local card = toCard(candidate, task.path)
		card.id = assignId(ctx, card)
		cards[#cards + 1] = card
	end
	return { path = task.path, stamp = task.stamp, kind = "markdown", hash = tern.sha256(text), cards = cards }
end
local function loadPackage(task, ctx, done)
	local overlay, err = readOverlay(task.path)
	if not overlay then
		return done(nil, err)
	end
	return bridge.call("package", { path = task.path }, function(result, callErr)
		if callErr then
			return done(nil, callErr)
		end
		local cards = {}
		for _, candidate in ipairs(result.cards) do
			local card = toCard(candidate, task.path, overlay[candidate.origin.key])
			card.id = assignId(ctx, card)
			cards[#cards + 1] = card
		end
		return done({ path = task.path, stamp = task.stamp, kind = "package", cards = cards })
	end)
end
local function loadEntries(oldLink, scan, done)
	local requireTag = scan.requireTag == true
	local oldEntries = oldLink and oldLink.entries or {}
	local sameMode = oldLink ~= nil and oldLink.requireTag == requireTag
	local ctx = idContext(oldLink and oldLink.lib)
	local built, pending = {}, {}
	for _, file in ipairs(scan.files) do
		local kind = isPackage(file.path) and "package" or "markdown"
		local old = oldEntries[file.path]
		if old and old.kind == kind and old.stamp == file.stamp and (kind == "package" or sameMode) then
			if kind == "package" then
				local updated, err = refreshPackage(old)
				if not updated then
					return done(nil, err)
				end
				built[file.path] = updated
			else
				built[file.path] = old
			end
		else
			pending[#pending + 1] = { path = file.path, stamp = file.stamp, kind = kind }
		end
	end
	local index, batch = 1, 0
	local function step()
		while index <= #pending do
			local task = pending[index]
			index += 1
			if task.kind == "package" then
				loadPackage(task, ctx, function(entry, err)
					if err then
						return done(nil, err)
					end
					built[task.path] = entry
					return step()
				end)
				return
			end
			local entry, err = loadMarkdown(task, requireTag, ctx)
			if not entry then
				return done(nil, err)
			end
			built[task.path] = entry
			batch += 1
			if batch >= READ_BATCH then
				batch = 0
				tern.timer(0, step)
				return
			end
		end
		local entries = {}
		for _, file in ipairs(scan.files) do
			entries[file.path] = built[file.path]
		end
		return done(makeLink(scan.root, requireTag, entries, oldLink, ctx.nextId), nil)
	end
	return step()
end

local function scanFolder(oldLink, params, done)
	bridge.call("scan", params, function(scan, err)
		if err then
			return done(nil, err)
		end
		if oldLink then
			local same = oldLink.root == scan.root
				and oldLink.requireTag == (scan.requireTag == true)
				and #oldLink.files == #scan.files
			for i = 1, same and #oldLink.files or 0 do
				local a, b = oldLink.files[i], scan.files[i]
				if a.path ~= b.path or a.stamp ~= b.stamp then
					same = false
					break
				end
			end
			if same then
				local updated, refreshErr = refreshPackages(oldLink)
				if not updated then
					return done(nil, refreshErr)
				end
				return done(updated, nil)
			end
		end
		return loadEntries(oldLink, scan, done)
	end)
end

function linked.connect(path, cwd, done)
	if type(done) ~= "function" then
		return
	end
	if type(path) ~= "string" or trim(path) == "" then
		return done(nil, "Enter a folder or .apkg path.")
	end
	local params = { path = path }
	if cwd ~= nil then
		params.cwd = cwd
	end
	return scanFolder(nil, params, done)
end
function linked.refresh(link, done)
	if type(done) ~= "function" then
		return
	end
	if type(link) ~= "table" or type(link.root) ~= "string" then
		return done(nil, "No folder is linked.")
	end
	return scanFolder(link, { path = link.root }, done)
end

local function writeMarkdown(link, file, entry, op, patchCard, values, done)
	local text, expected = "", ""
	if entry then
		expected = entry.hash
		local ok, raw = pcall(tern.fs.read, file, MAX_FILE_BYTES)
		if not ok then
			return done(nil, "Could not read " .. file .. ": " .. tostring(raw))
		end
		if tern.sha256(raw) ~= entry.hash then
			return done(nil, "This note changed outside Tern. Refresh before making changes.")
		end
		text = raw
	else
		local ok, exists = pcall(tern.fs.exists, file)
		if not ok then
			return done(nil, "Could not check " .. file .. ": " .. tostring(exists))
		end
		if exists then
			return done(nil, "Tern Flashcards.md already exists. Refresh the folder and try again.")
		end
	end
	local defaultDeck
	if not link.requireTag then
		defaultDeck = fileStem(file)
	end
	local okPatch, newText = pcall(markdown.patch, text, op, patchCard, values, link.requireTag, defaultDeck)
	if not okPatch then
		return done(nil, tostring(newText))
	end
	local okParse, parsed = pcall(obsidian.parse, newText, link.requireTag, file, defaultDeck)
	if not okParse then
		return done(nil, "Could not parse the updated note: " .. tostring(parsed))
	end
	local ctx = idContext(link.lib)
	local cards = {}
	for _, candidate in ipairs(parsed) do
		local card = toCard(candidate, file)
		card.id = assignId(ctx, card)
		cards[#cards + 1] = card
	end
	local hash = tern.sha256(newText)
	return bridge.call(
		"write",
		{ root = link.root, path = file, expected = expected, text = newText },
		function(result, err)
			if err then
				return done(nil, err)
			end
			local entries = table.clone(link.entries)
			entries[file] = { path = file, stamp = result.stamp, kind = "markdown", hash = hash, cards = cards }
			return done(makeLink(link.root, link.requireTag, entries, link, ctx.nextId), nil)
		end
	)
end

local function reviewAnki(link, current, target, done)
	local packagePath = current.source
	local overlay, err = readOverlay(packagePath)
	if not overlay then
		return done(nil, err)
	end
	local key = current.origin.key
	local saved = overlay[key]
	if saved ~= nil and not sameSchedule(saved, current.schedule) then
		return done(nil, "Review progress for this package changed elsewhere. Refresh and try again.")
	end
	local entry = link.entries[packagePath]
	local cards = table.clone(entry.cards)
	for i = 1, #cards do
		if cards[i].id == current.id then
			local card = table.clone(cards[i])
			card.schedule = table.clone(target)
			cards[i] = card
			break
		end
	end
	local entries = table.clone(link.entries)
	local newEntry = table.clone(entry)
	newEntry.cards = cards
	entries[packagePath] = newEntry
	local newLink = makeLink(link.root, link.requireTag, entries, link, link.lib.nextId)
	local updated = table.clone(overlay)
	updated[key] = table.clone(target)
	local ok, saveErr = pcall(tern.kv.set, overlayKey(packagePath), updated)
	if not ok then
		return done(nil, "Could not save review progress: " .. tostring(saveErr))
	end
	return done(newLink, nil)
end

function linked.mutate(link, op, card, values, done)
	if type(done) ~= "function" then
		return
	end
	if type(link) ~= "table" or type(link.lib) ~= "table" then
		return done(nil, "No folder is linked.")
	end
	if op == "add" then
		if card ~= nil then
			return done(nil, "Adding a card takes no source card.")
		end
		if link.kind == "package" then
			return done(nil, "Cannot add cards to a linked package.")
		end
		local file = join(link.root, NEW_NOTE)
		return writeMarkdown(link, file, link.entries[file], "add", nil, values, done)
	end
	local current = type(card) == "table" and store.find(link.lib, card.id) or nil
	if not current then
		return done(nil, "This card no longer exists. Refresh and try again.")
	end
	local review = op == "rate" or op == "undo"
	if card.source ~= current.source or (review and not sameSchedule(card.schedule, current.schedule)) then
		return done(nil, "This card changed since it was loaded. Refresh and try again.")
	end
	if op ~= "edit" and op ~= "remove" and not review then
		return done(nil, "Unknown card change: " .. tostring(op))
	end
	if current.origin.kind == "anki" then
		if review then
			return reviewAnki(link, current, values, done)
		end
		return done(nil, "Package cards are read-only.")
	end
	local entry = link.entries[current.source]
	if not entry or entry.kind ~= "markdown" then
		return done(nil, STALE)
	end
	return writeMarkdown(link, current.source, entry, op, current, values, done)
end

function linked.export(lib, deck, path, cwd, done)
	if type(done) ~= "function" then
		return
	end
	if type(path) ~= "string" or trim(path) == "" then
		return done(nil, "Enter a path ending in .apkg.")
	end
	if not isPackage(path) then
		return done(nil, "Export path must end in .apkg.")
	end
	local wanted = type(deck) == "string" and deck or ""
	local cards = {}
	for _, card in ipairs(lib.cards) do
		if wanted == "" or card.deck == wanted then
			cards[#cards + 1] = card
		end
	end
	if #cards == 0 then
		return done(nil, "No cards to export.")
	end
	local params = { path = path, cards = cards }
	if cwd ~= nil then
		params.cwd = cwd
	end
	return bridge.call("export", params, function(result, err)
		if err then
			return done(nil, err)
		end
		return done(result.count, nil)
	end)
end

return linked
