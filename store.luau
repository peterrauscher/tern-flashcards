-- Library persistence and collection operations.
local scheduler = require("./scheduler")

local store = {}
local PHASES = { new = true, learning = true, review = true, relearning = true }
local SCHEDULE_FIELDS = { "due", "interval", "ease", "step", "reps", "lapses" }

local function trim(text)
	return (string.match(text, "^%s*(.-)%s*$"))
end

local function cleanDeck(deck)
	local text = type(deck) == "string" and trim(deck) or ""
	return text == "" and "Default" or text
end

local function cleanText(value, label)
	local text = type(value) == "string" and trim(value) or ""
	if text == "" then
		error("Enter text for the " .. label .. " of the card.", 0)
	end
	return text
end

local function cardDeck(card)
	return card.deck ~= nil and card.deck ~= "" and card.deck or "Default"
end
local function isInteger(value)
	return type(value) == "number" and value == math.floor(value)
end
local function corrupt(message)
	error("corrupt library: " .. message, 2)
end

local function validateLibrary(lib)
	if type(lib) ~= "table" then
		corrupt("not a table")
	end
	local cards = lib.cards
	if type(cards) ~= "table" then
		corrupt("cards is not an array")
	end
	local count = 0
	for key in pairs(cards) do
		if not isInteger(key) or key < 1 then
			corrupt("cards is not an array")
		end
		count += 1
	end
	if count ~= #cards then
		corrupt("cards is not an array")
	end
	if not isInteger(lib.nextId) or lib.nextId < 1 then
		corrupt("invalid nextId")
	end
	if not isInteger(lib.revision) or lib.revision < 0 then
		corrupt("invalid revision")
	end
	local seen, maxId = {}, 0
	for i = 1, #cards do
		local card = cards[i]
		if type(card) ~= "table" then
			corrupt("invalid card")
		end
		local id = card.id
		if not isInteger(id) or id < 1 or seen[id] then
			corrupt("invalid card id")
		end
		seen[id] = true
		if id > maxId then
			maxId = id
		end
		if type(card.deck) ~= "string" then
			corrupt("invalid deck")
		end
		if type(card.front) ~= "string" or trim(card.front) == "" then
			corrupt("invalid front")
		end
		if type(card.back) ~= "string" or trim(card.back) == "" then
			corrupt("invalid back")
		end
		if card.source ~= nil and type(card.source) ~= "string" then
			corrupt("invalid source")
		end
		local schedule = card.schedule
		if type(schedule) ~= "table" or not PHASES[schedule.phase] then
			corrupt("invalid schedule")
		end
		for j = 1, #SCHEDULE_FIELDS do
			if type(schedule[SCHEDULE_FIELDS[j]]) ~= "number" then
				corrupt("invalid schedule")
			end
		end
	end
	if lib.nextId <= maxId then
		corrupt("nextId out of range")
	end
	return lib
end

function store.load()
	local lib = tern.kv.get("library")
	if lib == nil then
		return { cards = tern.json.array({}), nextId = 1, revision = 0 }
	end
	return validateLibrary(lib)
end

function store.save(lib)
	local latest = tern.kv.get("library")
	if latest ~= nil and type(latest) ~= "table" then
		error("corrupt library", 2)
	end
	local latestRevision = latest == nil and 0 or latest.revision
	if latestRevision ~= lib.revision then
		error("Another pane changed this collection. Check your changes and try again.", 0)
	end
	local previous = lib.revision
	lib.revision = previous + 1
	local ok, err = pcall(tern.kv.set, "library", lib)
	if not ok then
		lib.revision = previous
		error(err, 0)
	end
end

function store.find(lib, id)
	for _, card in ipairs(lib.cards) do
		if card.id == id then
			return card
		end
	end
	return nil
end

function store.add(lib, deck, front, back)
	local card = {
		id = lib.nextId,
		deck = cleanDeck(deck),
		front = cleanText(front, "front"),
		back = cleanText(back, "back"),
		schedule = scheduler.new(),
	}
	lib.nextId = lib.nextId + 1
	lib.cards[#lib.cards + 1] = card
	return card
end

function store.edit(lib, id, deck, front, back)
	local card = store.find(lib, id)
	if not card then
		error("card not found: " .. tostring(id), 0)
	end
	local newDeck = cleanDeck(deck)
	local newFront = cleanText(front, "front")
	local newBack = cleanText(back, "back")
	card.deck, card.front, card.back = newDeck, newFront, newBack
end

function store.remove(lib, id)
	for i = 1, #lib.cards do
		if lib.cards[i].id == id then
			table.remove(lib.cards, i)
			return
		end
	end
	error("card not found: " .. tostring(id), 0)
end

local function keyOf(deck, front, back)
	return #deck .. ":" .. deck .. #front .. ":" .. front .. back
end

function store.merge(lib, candidates)
	local seen = {}
	for _, card in ipairs(lib.cards) do
		seen[keyOf(cardDeck(card), trim(card.front), trim(card.back))] = true
	end
	local pending = {}
	local nextId = lib.nextId
	local added, skipped = 0, 0
	for i = 1, #candidates do
		local candidate = candidates[i]
		if type(candidate) ~= "table" then
			error("candidate " .. tostring(i) .. " must be a table", 2)
		end
		local deck = cleanDeck(candidate.deck)
		local front = cleanText(candidate.front, "front")
		local back = cleanText(candidate.back, "back")
		local key = keyOf(deck, front, back)
		if seen[key] then
			skipped += 1
		else
			seen[key] = true
			pending[#pending + 1] = {
				id = nextId,
				deck = deck,
				front = front,
				back = back,
				schedule = candidate.schedule or scheduler.new(),
				source = candidate.source,
			}
			nextId += 1
			added += 1
		end
	end
	for _, card in ipairs(pending) do
		lib.cards[#lib.cards + 1] = card
	end
	if added > 0 then
		lib.nextId = nextId
	end
	return added, skipped
end

-- Linked library snapshots are rebuilt from files. Keep their preferences in
-- Tern, scoped to the source, and local preferences in the library transaction.
local function orderKey(link)
	return "deckOrder:" .. tern.sha256(link.root)
end

function store.deckOrder(lib, link)
	local order = if link then tern.kv.get(orderKey(link)) else lib.deckOrder
	return order or { sort = "name", pinned = {}, recent = {}, serial = 0 }
end

function store.saveLinkedOrder(link, order)
	tern.kv.set(orderKey(link), order)
end

local function sortDecks(names, stats, order)
	local pins, recent, sort = order.pinned, order.recent, order.sort
	local function rank(name)
		if sort == "recent" then
			return recent[name] or 0
		elseif sort == "due" or sort == "total" then
			return stats[name][sort]
		end
		return 0
	end
	table.sort(names, function(a, b)
		if pins[a] ~= pins[b] then
			return pins[a] == true
		end
		local x, y = rank(a), rank(b)
		if x ~= y then
			return x > y
		end
		local left, right = stats[a].lower, stats[b].lower
		if left ~= right then
			return left < right
		end
		return a < b
	end)
end

function store.decks(lib, now, order)
	local stats = {}
	for _, card in ipairs(lib.cards) do
		local name = cardDeck(card)
		local stat = stats[name] or { name = name, total = 0, due = 0, new = 0 }
		stats[name] = stat
		stat.total += 1
		local schedule = card.schedule
		if schedule.phase == "new" then
			stat.new += 1
			stat.due += 1
		elseif schedule.due <= now then
			stat.due += 1
		elseif stat.nextDue == nil or schedule.due < stat.nextDue then
			stat.nextDue = schedule.due
		end
	end
	local all: { name: string, total: number, due: number, new: number, nextDue: number? } = {
		name = "",
		total = 0,
		due = 0,
		new = 0,
	}
	local names = {}
	for name, stat in pairs(stats) do
		names[#names + 1] = name
		if order then
			stat.lower = string.lower(name)
			stat.pinned = order.pinned[name] == true
		end
		all.total += stat.total
		all.due += stat.due
		all.new += stat.new
		if stat.nextDue and (not all.nextDue or stat.nextDue < all.nextDue) then
			all.nextDue = stat.nextDue
		end
	end
	if order then
		sortDecks(names, stats, order)
	end
	local result = { all }
	for i = 1, #names do
		result[#result + 1] = stats[names[i]]
	end
	return result
end

function store.browse(lib, deck, query)
	local result = {}
	local needle = string.lower(trim(query))
	for _, card in ipairs(lib.cards) do
		local match = needle == ""
			or string.find(string.lower(card.front), needle, 1, true) ~= nil
			or string.find(string.lower(card.back), needle, 1, true) ~= nil
		if match and (deck == "" or cardDeck(card) == deck) then
			result[#result + 1] = card
		end
	end
	return result
end

function store.queue(lib, deck, now)
	local learning, review, fresh = {}, {}, {}
	for _, card in ipairs(lib.cards) do
		if deck == "" or cardDeck(card) == deck then
			local schedule = card.schedule
			if schedule.phase == "new" then
				fresh[#fresh + 1] = card
			elseif schedule.due <= now then
				local bucket = schedule.phase == "review" and review or learning
				bucket[#bucket + 1] = card
			end
		end
	end
	local function byDue(a, b)
		if a.schedule.due ~= b.schedule.due then
			return a.schedule.due < b.schedule.due
		end
		return a.id < b.id
	end
	table.sort(learning, byDue)
	table.sort(review, byDue)
	local result = {}
	for _, list in ipairs({ learning, review, fresh }) do
		for _, card in ipairs(list) do
			result[#result + 1] = card
		end
	end
	return result
end

return store
