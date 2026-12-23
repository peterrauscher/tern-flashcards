-- Read-only rendering for the Flashcards block.
local store = require("./store")
local scheduler = require("./scheduler")
local fields = require("./fields")
local ui = tern.ui

local PAGE_HOME, PAGE_BROWSE = 8, 12
local ROLE = "plugin.tern-anki."

local function button(label, action, icon, key, variant, props)
	props = props or {}
	props.key = props.key or action:gsub("=", "-")
	props.icon, props.variant = icon, variant
	props.keys = key and { key } or nil
	props.actions = { click = action }
	return ui.button(label, props)
end

local function row(key, children, justify)
	return ui.node("row", {
		key = key,
		role = ROLE .. key,
		gap = "sm",
		align = "center",
		justify = justify,
		wrap = true,
	}, children)
end

local function col(key, children, gap)
	return ui.node("col", { key = key, role = ROLE .. key, gap = gap or "md" }, children)
end

local function text(key, spans, title)
	return ui.node("text", { key = key, role = ROLE .. key, spans = spans, title = title })
end

local function markdown(key, content)
	-- Center short prompts, but give paragraphs and multi-block notes a shared reading edge.
	local prose = utf8.len(content) > 160 or content:find("\n", 1, true)
	return ui.node("md", { key = key, role = ROLE .. (prose and "prose" or key), text = content, run = false })
end

local function legend(entries)
	local spans = {}
	for _, entry in ipairs(entries) do
		for i = 2, #entry do
			spans[#spans + 1] = ui.span(entry[i], "key")
		end
		spans[#spans + 1] = ui.span(" " .. entry[1] .. "    ", "muted")
	end
	return text("legend", spans)
end

local function deckLabel(name)
	return name == "" and "All decks" or name
end

local function cardCount(n)
	return n == 1 and "1 card" or (tostring(n) .. " cards")
end

local function packageCard(card)
	return card and card.origin and card.origin.kind == "anki"
end

local function packageLink(s)
	return s.link and s.link.kind == "package"
end

local function sourceLabel(s)
	if not s.link then
		return "Local library"
	end
	return s.link.root:match("([^/]+)$") or s.link.root
end

local function nextDueLabel(epoch, now)
	return scheduler.dueLabel({ phase = epoch - now < 86400 and "learning" or "review", due = epoch }, now)
end

local function backButton(label)
	return button(label or "Back", "back", "arrow-left", "esc", "quiet")
end

local function status(s)
	if s.error then
		return row("error", {
			ui.node("icon", { name = "warn", tone = "error" }),
			text("reason", { ui.span(s.error, "error") }),
		})
	end
	if s.busy or s.connecting then
		local labels =
			{ sync = "Linking source", import = "Reading cards", export = "Exporting deck", confirm = "Deleting card" }
		local label = s.connecting and "Opening linked decks" or labels[s.screen] or "Saving changes"
		return ui.node("spinner", { key = "busy", style = "orbit", label = label })
	end
	if s.message and s.message ~= "" then
		return text("feedback", { ui.span(s.message, "muted") })
	end
	return nil
end

-- Keep transient feedback out of the document flow. A rating must not move the next question.
local function page(s, title, meta, body, tools, shortcuts, controls)
	local heading = { ui.span(title, "title") }
	if meta and meta ~= "" then
		heading[2] = ui.span("   " .. meta, "muted")
	end
	local head = { text("heading", heading) }
	if tools and #tools > 0 then
		head[2] = row("tools", tools)
	end
	local foot = {}
	local info = status(s)
	if info then
		foot[1] = info
	end
	if controls then
		foot[#foot + 1] = controls
	end
	if shortcuts and #shortcuts > 0 then
		foot[#foot + 1] = legend(shortcuts)
	end
	return {
		main = ui.col({ row("head", head, "between"), body }),
		dock = #foot > 0 and ui.col({ col("foot", foot, "sm") }) or nil,
	}
end

local function list(children, key, total, index, paneRows, query, makeItem)
	local home = key == "decks"
	local size = home and PAGE_HOME or PAGE_BROWSE
	local prefix = home and "main.home.decks." or "main.browse.list."
	local first = math.floor((index - 1) / size) * size + 1
	local rows, selected = {}, nil
	for i = first, math.min(total, first + size - 1) do
		local item = makeItem(i)
		if i == index then
			selected = prefix .. item.key
		end
		rows[#rows + 1] = ui.node("item", item)
	end
	-- Only a bounded Tern list follows keyboard selection. Reserve room for the
	-- overview or search toolbar, then budget two terminal lines per item.
	local available = paneRows - (home and 18 or 12)
	children[#children + 1] = ui.node("list", {
		key = key,
		role = ROLE .. key,
		filter = query,
		selected = selected,
		max = { lines = math.max(3, math.floor(available / 2)) },
	}, rows)
	if total > size then
		children[#children + 1] = ui.node("pager", {
			key = "pager",
			page = math.ceil(index / size),
			size = size,
			total = total,
		})
	end
end

local function libraryTools(s)
	local items = {}
	if s.link then
		items[1] = { id = "refresh", label = "Refresh", icon = "repeat", keys = { "f" } }
	else
		items[1] = { id = "import", label = "Import Markdown", icon = "download", keys = { "i" } }
	end
	if #s.lib.cards > 0 then
		items[#items + 1] = { id = "export", label = "Export .apkg", icon = "box", keys = { "x" } }
	end
	items[#items + 1] = "-"
	if s.link then
		items[#items + 1] = { id = "unlink", label = "Unlink", icon = "x" }
	else
		items[#items + 1] = { id = "demo", label = "Add Night Sky demo", icon = "layers" }
	end
	return {
		button(s.link and "Manage sync" or "Sync folder", "sync", packageLink(s) and "box" or "folder", "s", "quiet", {
			title = s.link and s.link.root or "Link a folder or Anki package",
		}),
		ui.node("menu", { key = "more", title = "Library actions", align = "end", items = items }),
	}
end

local function emptyHome(s)
	local title, hint = "Start a deck", "Create a card, paste Markdown or link a folder of notes and Anki decks."
	local actions = {}
	if packageLink(s) then
		title, hint = "No cards in this package", "Choose another .apkg file or link a folder."
		actions[1] = button("Change source", "sync", "folder", "s", "primary")
	elseif s.link then
		title = "No cards in this folder"
		hint = s.link.requireTag and "Tag notes with #flashcards or add an Anki package to this vault."
			or "Add Markdown notes or an .apkg file to this folder."
		actions[1] = button("Add card", "add", "plus", "a", "primary")
		actions[2] = button("Refresh", "refresh", "repeat", "f")
	else
		actions[1] = button("Add card", "add", "plus", "a", "primary")
		actions[2] = button("Sync folder", "sync", "folder", "s")
		actions[3] = button("Import", "import", "download", "i", "quiet")
		actions[4] = button("Add Night Sky demo", "demo", "layers", nil, "quiet")
	end
	local body = col("home", {
		ui.node("empty", { key = "empty", icon = "layers", title = title, text = hint }),
		row("start", actions),
	})
	return page(s, "Flashcards", sourceLabel(s), body, s.link and libraryTools(s) or nil)
end

local SORTS = {
	{ "name", "Name" },
	{ "recent", "Last reviewed" },
	{ "due", "Most ready" },
	{ "total", "Most cards" },
}

local function deckTools(sort, selected)
	local tools = {}
	if selected.name ~= "" then
		tools[1] = button(selected.pinned and "Unpin" or "Pin", "pin", "pin", "p", "quiet", { size = "sm" })
	end
	local items = { { header = "Sort decks by" } }
	local label
	for _, option in ipairs(SORTS) do
		local active = sort == option[1]
		if active then
			label = option[2]
		end
		items[#items + 1] = { id = option[1], label = option[2], checked = active, radio = "sort" }
	end
	tools[#tools + 1] = ui.node("menu", {
		key = "sort",
		title = "Sort decks",
		text = label,
		icon = "swap",
		caret = true,
		size = "sm",
		trigger = "quiet",
		align = "end",
		items = items,
	})
	return row("order", tools)
end

local function home(s, now, cx)
	if s.connecting then
		return page(s, "Flashcards", nil, ui.node("skeleton", { key = "home", shape = "rows", rows = 4 }))
	end
	if #s.lib.cards == 0 then
		return emptyHome(s)
	end
	local decks, idx = s.decks, s.index
	local selected = decks[idx]
	local ready = selected.due > 0
	local scope = deckLabel(selected.name)
	local summary = { ui.span(scope, "strong") }
	if not ready and selected.nextDue then
		summary[2] = ui.span("   Next review: " .. nextDueLabel(selected.nextDue, now), "muted")
	end
	local actions = {}
	if ready then
		actions[1] = button("Review " .. selected.due, "review", "play", "enter", "primary")
	end
	actions[#actions + 1] = button("Browse", "browse", "list", "b", not ready and "primary" or nil)
	if not packageLink(s) then
		actions[#actions + 1] = button("Add card", "add", "plus", "a", "quiet")
	end
	local overview = col("overview", {
		text("scope", summary),
		ui.node("stats", {
			key = "stats",
			items = {
				{ label = "New", value = tostring(selected.new) },
				{ label = "Due reviews", value = tostring(selected.due - selected.new) },
				{ label = "Later", value = tostring(selected.total - selected.due), title = "Cards due later" },
			},
		}),
		row("actions", actions),
	})
	local body = {
		overview,
		row("section", {
			text("label", { ui.span("Decks", "strong"), ui.span("   " .. (#decks - 1), "muted") }),
			deckTools(s.sort, selected),
		}, "between"),
	}
	list(body, "decks", #decks, idx, cx.rows, nil, function(i)
		local d = decks[i]
		local value = d.due > 0 and { ui.span(d.due .. " ready", i == idx and "accent strong" or "muted") }
			or { ui.span(d.nextDue and nextDueLabel(d.nextDue, now) or "Caught up", "muted") }
		return {
			key = "d" .. i,
			icon = i == 1 and "layers" or (d.pinned and "pin" or "folder"),
			label = deckLabel(d.name),
			detail = cardCount(d.total),
			value = value,
			actions = { click = "deck=" .. i },
		}
	end)
	local keys = { { "select deck", "up", "down" }, { "review", "r" }, { "export", "x" } }
	if s.link then
		keys[#keys + 1] = { "refresh", "f" }
	else
		keys[#keys + 1] = { "import", "i" }
	end
	return page(s, "Flashcards", sourceLabel(s), col("home", body, "sm"), libraryTools(s), keys)
end

local function browse(s, now, cx)
	local cards = store.browse(s.lib, s.deck, s.query)
	local total = #cards
	local idx = math.clamp(s.index, 1, math.max(1, total))
	local selected = cards[idx]
	local actions = { button("Search", "search", "search", "/") }
	local keys = {}
	if selected then
		local label = packageCard(selected) and "View card" or "Edit card"
		table.insert(actions, 1, button(label, "edit", packageCard(selected) and "eye" or "pen", "enter", "primary"))
		keys[1] = { "select card", "up", "down" }
	end
	if not packageLink(s) then
		actions[#actions + 1] = button("Add card", "add", "plus", "a", "quiet")
	end
	if selected and not packageCard(selected) then
		actions[#actions + 1] = button("Delete", "delete", "trash", "d", "quiet")
	end
	local body = { row("actions", actions) }
	if s.query ~= "" then
		body[#body + 1] = row("filter", {
			text("query", { ui.span("Matching  ", "muted"), ui.span(s.query, "strong") }),
			button("Clear", "clear", "x", nil, "quiet", { size = "sm" }),
		}, "between")
	end
	if total == 0 then
		body[#body + 1] = ui.node("empty", {
			key = "empty",
			icon = "search",
			title = s.query ~= "" and "No matching cards" or "No cards yet",
			text = s.query ~= "" and "Try a different search or clear the filter."
				or "Choose another deck or add a card.",
		})
	else
		list(body, "list", total, idx, cx.rows, s.query, function(i)
			local card = cards[i]
			local due = scheduler.dueLabel(card.schedule, now)
			local front = card.front:gsub("%s+", " ")
			local detail = s.deck == "" and card.deck or ""
			if packageCard(card) then
				detail = detail == "" and "Read-only" or detail .. "  ·  Read-only"
			end
			return {
				key = "c" .. card.id,
				label = front ~= "" and front or "(empty)",
				detail = detail,
				value = { ui.span(due, due == "Due" and "accent strong" or "muted") },
				actions = { click = "card=" .. card.id },
			}
		end)
	end
	return page(
		s,
		"Browse",
		deckLabel(s.deck) .. "  ·  " .. cardCount(total),
		col("browse", body),
		{ backButton() },
		keys
	)
end

local function sourceNote(card)
	local origin = card.origin
	local spans = { ui.path(card.source) }
	if origin.first then
		local range = origin.first == origin.last and ("line " .. origin.first)
			or ("lines " .. origin.first .. "–" .. origin.last)
		spans[#spans + 1] = ui.span("   " .. range, "muted")
	end
	return text("source", spans, card.source)
end

local function form(s, title, meta, defs, submit, icon, notes, extra)
	local body = {}
	local multiline = false
	for _, def in ipairs(defs) do
		local spans = { ui.span(def.label, "strong") }
		if def.hint then
			spans[2] = ui.span("   " .. def.hint, "muted")
		end
		body[#body + 1] = text(def.name .. "-label", spans)
		body[#body + 1] = fields.node(s.fields, def.name, def.placeholder, def.lines or 1)
		multiline = multiline or def.lines ~= nil
	end
	if notes then
		body[#body + 1] = col("help", notes, "sm")
	end
	body[#body + 1] = row("actions", {
		button("Cancel", "back", nil, "esc", "quiet", { disabled = s.busy }),
		button(submit, "submit", icon, "enter", "primary", { busy = s.busy }),
	}, "end")
	if extra then
		body[#body + 1] = extra
	end
	local keys = {}
	if #defs > 1 then
		keys[1] = { "next field", "tab" }
	end
	if multiline then
		keys[#keys + 1] = { "new line", "shift+enter" }
	end
	return page(s, title, meta, col("form", body, "sm"), nil, keys)
end

local function help(key, label, detail)
	return text(key, { ui.span(label .. "  ", "strong"), ui.span(detail, "muted") })
end

local function editScreen(s)
	local card = s.editId and store.find(s.lib, s.editId)
	local cloze = s.fields.values.cloze ~= nil
	local notes = {}
	if s.link and card then
		notes[1] = sourceNote(card)
		if card.origin.count > 1 then
			notes[2] = help(
				"shared",
				"Shared note",
				"Your edits change all " .. card.origin.count .. " cards from this passage."
			)
		end
	elseif s.link then
		notes[1] = help("target", "Save to", "Tern Flashcards.md in " .. sourceLabel(s))
	end
	local defs = {}
	if cloze then
		defs[1] =
			{ name = "cloze", label = "Cloze text", lines = 8, placeholder = "{{c1::Paris}} is the capital of France." }
		notes[#notes + 1] = help("markers", "Cloze", "Keep the {{c1::answer}} markers around each hidden answer.")
	else
		defs[1] = { name = "front", label = "Front", hint = "Markdown", placeholder = "Question", lines = 8 }
		defs[2] = { name = "back", label = "Back", placeholder = "Answer", lines = 8 }
	end
	defs[#defs + 1] = {
		name = "deck",
		label = "Deck",
		hint = s.link and "Use / for subdecks" or "Blank uses Default",
		placeholder = "Default",
	}
	return form(
		s,
		cloze and "Edit cloze" or (card and "Edit card" or "Add card"),
		sourceLabel(s),
		defs,
		"Save card",
		"save",
		#notes > 0 and notes or nil
	)
end

local function importScreen(s)
	return form(
		s,
		"Import",
		"Local library",
		{
			{ name = "input", label = "Markdown or file path", placeholder = "Question::Answer", lines = 10 },
		},
		"Import",
		"download",
		{
			help("copy", "One-time copy", "Paste one card per line or enter the path to a Markdown file."),
			help("link", "Live link", "Enter a folder or .apkg path to link it instead."),
		}
	)
end

local function searchScreen(s)
	return form(s, "Search", deckLabel(s.deck), {
		{ name = "query", label = "Front or back", placeholder = "Search cards" },
	}, "Search", "search")
end

local function syncScreen(s)
	local extra
	if s.link then
		extra = col("connection", {
			text("source", { ui.span("Linked to   ", "muted"), ui.path(s.link.root) }),
			row("manage", {
				button("Refresh", "refresh", "repeat", nil, "default", { disabled = s.busy }),
				button("Unlink", "unlink", "x", nil, "quiet", { disabled = s.busy }),
			}),
			text("unlink-help", { ui.span("Unlink returns to your local library without deleting files.", "muted") }),
		}, "sm")
	end
	return form(
		s,
		"Sync folder",
		nil,
		{
			{ name = "path", label = "Folder or Anki package", placeholder = "~/Notes or ~/Downloads/deck.apkg" },
		},
		s.link and "Apply" or "Link",
		"folder",
		{
			help(
				"markdown",
				"Markdown",
				"Edits, deletions and review dates update your notes. New cards go in Tern Flashcards.md."
			),
			help(
				"decks",
				"Deck names",
				"Use #flashcards or #flashcards/spanish in Obsidian vaults. Elsewhere, untagged notes use the filename."
			),
			help("anki", "Anki", "Study .apkg files without changing them. Tern saves your reviews locally."),
			text("watch", { ui.span("The deck list refreshes automatically when files change.", "muted") }),
		},
		extra
	)
end

local function exportScreen(s)
	local total = 0
	for _, card in ipairs(s.lib.cards) do
		if s.deck == "" or card.deck == s.deck then
			total += 1
		end
	end
	local notes = {
		help(
			"format",
			"Anki package",
			"Exports new Basic cards with your review progress, not the original templates."
		),
	}
	if s.link and not packageLink(s) then
		notes[2] = help("target", "Avoid duplicates", "Save outside your linked folder.")
	end
	return form(s, "Export .apkg", deckLabel(s.deck) .. "  ·  " .. cardCount(total), {
		{ name = "path", label = "New file path", placeholder = "~/Desktop/Flashcards.apkg" },
	}, "Export .apkg", "box", notes)
end

local function confirmScreen(s)
	local card = s.current
	local count = s.link and card.origin.count or 1
	local label = count > 1 and ("Delete all " .. count .. " cards") or "Delete card"
	local message = "This deletes the card and its review history. You can’t undo this."
	local body = { markdown("preview", card.front) }
	if s.link then
		body[2] = sourceNote(card)
		local what = count > 1 and ("all " .. count .. " cards from this passage") or "this card"
		message = "This removes "
			.. what
			.. " from the Markdown file and deletes the review history. You can’t undo this."
	end
	body[#body + 1] = text("warning", { ui.span(message) })
	body[#body + 1] = row("actions", {
		button("Cancel", "back", nil, "esc", "quiet", { disabled = s.busy }),
		button(label, "confirm", "trash", "y", "danger", { busy = s.busy }),
	}, "end")
	return page(s, "Delete card", card.deck, col("confirm", body, "lg"))
end

local function faces(card, revealed)
	local parts = { markdown("question", card.front) }
	if revealed then
		parts[2] = ui.node("rule", { key = "rule", label = "Answer" })
		parts[3] = markdown("answer", card.back)
	end
	return col("faces", parts, "lg")
end

local function previewScreen(s)
	local card = s.current
	return page(
		s,
		"View card",
		card.deck,
		col("study", {
			text("origin", { ui.span("Read-only package   ", "muted"), ui.path(card.source) }),
			faces(card, true),
		}),
		{ backButton() }
	)
end

local function sessionTools(s, reviewing)
	local tools = {}
	if s.canUndo then
		tools[1] = button("Undo", "undo", "undo", "u", "quiet", { disabled = s.busy })
	end
	if reviewing then
		tools[#tools + 1] = button("End", "back", "x", "esc", "quiet", { disabled = s.busy })
	end
	return tools
end

local GRADES = { "Again", "Hard", "Good", "Easy" }
local function studyControls(s, now)
	if not s.revealed then
		return row("reveal", { button("Show answer", "reveal", "eye", "space", "primary") })
	end
	local grades = {}
	for i, label in ipairs(GRADES) do
		local interval = scheduler.interval(scheduler.rate(s.current.schedule, i, now), now)
		grades[i] = col("grade" .. i, {
			button(label, "rate=" .. i, nil, tostring(i), nil, {
				disabled = s.busy,
				title = label .. " · " .. interval,
				aria = label .. ", " .. interval,
			}),
			text("interval", { ui.span(interval, "muted") }),
		}, "xs")
	end
	return row("grades", grades)
end

local function reviewScreen(s, now)
	local card = s.current
	local total = s.reviewed + s.remaining
	local progress = ui.node("progress", {
		key = "progress",
		value = s.reviewed / total,
		label = s.reviewed .. " reviewed  ·  " .. s.remaining .. " left",
	})
	local context = { ui.span(card.deck, "strong"), ui.span("   " .. scheduler.dueLabel(card.schedule, now), "muted") }
	return page(
		s,
		"Review",
		nil,
		col("study", {
			progress,
			text("context", context),
			faces(card, s.revealed),
		}, "lg"),
		sessionTools(s, true),
		nil,
		studyControls(s, now)
	)
end

local function doneScreen(s, now)
	local ready = false
	for _, deck in ipairs(store.decks(s.lib, now)) do
		if deck.name == s.deck then
			ready = deck.due > 0
			break
		end
	end
	local nextText = "No more cards due."
	if ready then
		nextText = "More cards are ready to review."
	elseif s.nextDue then
		nextText = "Next review: " .. nextDueLabel(s.nextDue, now)
	end
	local actions = { button("Back to decks", "back", "arrow-left", "enter", ready and "default" or "primary") }
	if ready then
		actions[2] = button("Review again", "review", "repeat", "r", "primary")
	end
	local body = col("done", {
		ui.node("empty", {
			key = "summary",
			icon = "check",
			tone = "success",
			title = s.reviewed > 0 and (cardCount(s.reviewed) .. " reviewed") or "All caught up",
			text = nextText,
		}),
		row("finish", actions),
	})
	return page(s, "Session complete", deckLabel(s.deck), body, sessionTools(s, false))
end

local SCREENS = {
	home = home,
	browse = browse,
	preview = previewScreen,
	edit = editScreen,
	import = importScreen,
	search = searchScreen,
	sync = syncScreen,
	export = exportScreen,
	confirm = confirmScreen,
	review = reviewScreen,
	done = doneScreen,
}

local function render(s, cx)
	return SCREENS[s.screen](s, os.time(), cx)
end

return { render = render, PAGE_HOME = PAGE_HOME, PAGE_BROWSE = PAGE_BROWSE }
