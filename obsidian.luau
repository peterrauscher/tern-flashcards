local scheduler = require("./scheduler")

local FLASHCARD_TAG = "flashcards"
local DEFAULT_DECK = "Default"
local PLACEHOLDER_YEAR, PLACEHOLDER_MONTH, PLACEHOLDER_DAY = 2000, 1, 1

local function isSpaceByte(b)
	return b == 32 or (b ~= nil and b >= 9 and b <= 13)
end

local function trimStart(s)
	local i = 1
	local n = #s
	while i <= n and isSpaceByte(string.byte(s, i)) do
		i = i + 1
	end
	return string.sub(s, i)
end

local function trimEnd(s)
	local i = #s
	while i >= 1 and isSpaceByte(string.byte(s, i)) do
		i = i - 1
	end
	return string.sub(s, 1, i)
end

local function trim(s)
	return trimEnd(trimStart(s))
end

local function splitLines(text)
	text = string.gsub(text, "\r\n", "\n")
	text = string.gsub(text, "\r", "\n")
	local lines = {}
	local start = 1
	while true do
		local nl = string.find(text, "\n", start, true)
		if not nl then
			table.insert(lines, string.sub(text, start))
			break
		end
		table.insert(lines, string.sub(text, start, nl - 1))
		start = nl + 1
	end
	return lines
end

local function maskInlineCode(line)
	if not string.find(line, "`", 1, true) then
		return line
	end

	local out = {}
	local n = #line
	local i = 1
	while i <= n do
		local tick = string.find(line, "`", i, true)
		if not tick then
			table.insert(out, string.sub(line, i))
			break
		end
		if tick > i then
			table.insert(out, string.sub(line, i, tick - 1))
		end

		local j = tick
		while j <= n and string.byte(line, j) == 96 do
			j = j + 1
		end
		local runLen = j - tick
		local searchPos = j
		local closeStart, closeEnd
		while true do
			local c = string.find(line, "`", searchPos, true)
			if not c then
				break
			end
			local m = c
			while m <= n and string.byte(line, m) == 96 do
				m = m + 1
			end
			if m - c == runLen then
				closeStart, closeEnd = c, m - 1
				break
			end
			searchPos = m
		end

		if closeStart then
			table.insert(out, string.rep(" ", closeEnd - tick + 1))
			i = closeEnd + 1
		else
			table.insert(out, string.sub(line, tick, j - 1))
			i = j
		end
	end
	return table.concat(out)
end

local function maskInlineCodeText(text)
	local lines = splitLines(text)
	for i = 1, #lines do
		lines[i] = maskInlineCode(lines[i])
	end
	return table.concat(lines, "\n")
end

local function stripSrRaw(text)
	local parts = {}
	local pos = 1
	while true do
		local s, e = string.find(text, "<!--SR:", pos, true)
		if not s then
			table.insert(parts, string.sub(text, pos))
			break
		end
		local closeStart, closeEnd = string.find(text, "-->", e + 1, true)
		if not closeStart then
			table.insert(parts, string.sub(text, pos))
			break
		end
		table.insert(parts, string.sub(text, pos, s - 1))
		pos = closeEnd + 1
	end
	return table.concat(parts)
end

local function isSrOnlyLine(line)
	local found = false
	local pos = 1
	while true do
		local s, e = string.find(line, "<!--SR:", pos, true)
		if not s then
			break
		end
		found = true
		local closeStart = string.find(line, "-->", e + 1, true)
		if not closeStart then
			return false
		end
		pos = closeStart + 3
	end
	if not found then
		return false
	end
	return trim(stripSrRaw(line)) == ""
end

local function isTernMetaOnlyLine(line)
	local found = false
	local pos = 1
	while true do
		local s, e = string.find(line, "<!--tern-anki:", pos, true)
		if not s then
			break
		end
		found = true
		local closeStart = string.find(line, "-->", e + 1, true)
		if not closeStart then
			return false
		end
		pos = closeStart + 3
	end
	if not found then
		return false
	end
	local removed = {}
	pos = 1
	while true do
		local s, e = string.find(line, "<!--tern-anki:", pos, true)
		if not s then
			table.insert(removed, string.sub(line, pos))
			break
		end
		local _, closeEnd = string.find(line, "-->", e + 1, true)
		table.insert(removed, string.sub(line, pos, s - 1))
		pos = closeEnd + 1
	end
	return trim(table.concat(removed)) == ""
end

local function isAttachedMetaLine(line)
	return isSrOnlyLine(line) or isTernMetaOnlyLine(line)
end

local META_PHASES = { new = true, learning = true, review = true, relearning = true }

local function parseMetaInt(value, minimum)
	if type(value) ~= "string" or not string.match(value, "^%d+$") then
		return nil
	end
	local n = tonumber(value)
	if not n or n < minimum then
		return nil
	end
	return n
end

local function parseMetaSlot(value)
	if value == "-" then
		return false
	end
	local fields = {}
	local start = 1
	while true do
		local comma = string.find(value, ",", start, true)
		if not comma then
			table.insert(fields, string.sub(value, start))
			break
		end
		table.insert(fields, string.sub(value, start, comma - 1))
		start = comma + 1
	end
	if #fields ~= 7 then
		return nil
	end
	local phase = trim(fields[1])
	if not META_PHASES[phase] then
		return nil
	end
	if phase == "new" then
		return false
	end
	local due = parseMetaInt(trim(fields[2]), 0)
	local interval = parseMetaInt(trim(fields[3]), 0)
	local ease = parseMetaInt(trim(fields[4]), 1)
	local step = parseMetaInt(trim(fields[5]), 0)
	local reps = parseMetaInt(trim(fields[6]), 0)
	local lapses = parseMetaInt(trim(fields[7]), 0)
	if not due or not interval or not ease or not step or not reps or not lapses then
		return nil
	end
	if due <= 0 or interval > 365000 or ease > 100000 or step > 10000 or reps > 100000000 or lapses > 100000000 then
		return nil
	end
	return {
		phase = phase,
		due = due,
		interval = interval,
		ease = ease,
		step = step,
		reps = reps,
		lapses = lapses,
	}
end

local function parseTernInner(inner, metas)
	if #inner > 65536 then
		return
	end
	local parts = {}
	local start = 1
	while true do
		local bang = string.find(inner, "!", start, true)
		if not bang then
			table.insert(parts, string.sub(inner, start))
			break
		end
		table.insert(parts, string.sub(inner, start, bang - 1))
		start = bang + 1
	end
	if trim(parts[1] or "") ~= "v1" then
		return
	end
	local parsed = {}
	for i = 2, #parts do
		local slot = parseMetaSlot(trim(parts[i]))
		if slot == nil then
			return
		end
		parsed[i - 1] = slot
	end
	for k, value in pairs(parsed) do
		metas[k] = value
	end
end

local function extractTernMeta(text)
	local parts = {}
	local metas = {}
	local pos = 1
	while true do
		local s, e = string.find(text, "<!--tern-anki:", pos, true)
		if not s then
			table.insert(parts, string.sub(text, pos))
			break
		end
		local closeStart, closeEnd = string.find(text, "-->", e + 1, true)
		if not closeStart then
			table.insert(parts, string.sub(text, pos))
			break
		end
		table.insert(parts, string.sub(text, pos, s - 1))
		parseTernInner(string.sub(text, e + 1, closeStart - 1), metas)
		pos = closeEnd + 1
	end
	return table.concat(parts), metas
end

local function metaMatchesSchedule(meta, info)
	if not info or meta.phase == "new" then
		return false
	end
	local a = os.date("*t", meta.due)
	local b = os.date("*t", info.due)
	if not a or not b then
		return false
	end
	if a.year ~= b.year or a.month ~= b.month or a.day ~= b.day then
		return false
	end
	if math.max(1, meta.interval) ~= info.interval then
		return false
	end
	return meta.ease == info.ease
end

local function daysInMonth(year, month)
	if month == 2 then
		local leap = (year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0
		return leap and 29 or 28
	elseif month == 4 or month == 6 or month == 9 or month == 11 then
		return 30
	end
	return 31
end

local function parseDueDate(dateStr)
	local year, month, day = string.match(dateStr, "^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
	if not year then
		return nil
	end
	year = tonumber(year)
	month = tonumber(month)
	day = tonumber(day)
	if not year or not month or not day then
		return nil
	end
	if year < 1 or month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month) then
		return nil
	end
	if year == PLACEHOLDER_YEAR and month == PLACEHOLDER_MONTH and day == PLACEHOLDER_DAY then
		return nil
	end
	local epoch = os.time({ year = year, month = month, day = day, hour = 0, min = 0, sec = 0 })
	if type(epoch) ~= "number" then
		return nil
	end
	return epoch
end

local function splitCommaFields(value)
	local fields = {}
	local start = 1
	while true do
		local comma = string.find(value, ",", start, true)
		if not comma then
			table.insert(fields, string.sub(value, start))
			break
		end
		table.insert(fields, string.sub(value, start, comma - 1))
		start = comma + 1
	end
	return fields
end

local function parseScheduleSegment(segment)
	local fields = splitCommaFields(segment)
	local firstField = trim(fields[1] or "")
	if firstField == "" then
		return false
	end

	if firstField == "fsrs" then
		-- No FSRS engine here: keep the sibling slot and its due day as a
		-- classic review card so scheduling order is preserved on migration.
		local dueRaw = trim(fields[2] or "")
		local dateStr = string.match(dueRaw, "^(%d%d%d%d%-%d%d%-%d%d)")
		local due = parseDueDate(dateStr or "")
		if not due then
			return false
		end
		local interval = tonumber(trim(fields[3] or "")) or 0
		interval = math.floor(interval)
		if interval < 1 then
			interval = 1
		end
		return { due = due, interval = interval, ease = 250 }
	end

	local dueStr = firstField
	local intervalStr = trim(fields[2] or "")
	local easeStr = trim(fields[3] or "")
	local due = parseDueDate(dueStr)
	local interval = tonumber(intervalStr)
	local ease = tonumber(easeStr)
	if not due or not interval or not ease then
		return false
	end
	interval = math.floor(interval)
	ease = math.floor(ease)
	if interval < 1 or ease < 1 then
		return false
	end
	return { due = due, interval = interval, ease = ease }
end

local function parseSegments(inner, segments)
	local start = 1
	while true do
		local bang = string.find(inner, "!", start, true)
		local part
		if bang then
			part = string.sub(inner, start, bang - 1)
			start = bang + 1
		else
			part = string.sub(inner, start)
		end
		part = trim(part)
		if part ~= "" then
			table.insert(segments, parseScheduleSegment(part) or false)
		end
		if not bang then
			break
		end
	end
end

local function extractSr(text)
	local parts = {}
	local segments = {}
	local pos = 1
	while true do
		local s, e = string.find(text, "<!--SR:", pos, true)
		if not s then
			table.insert(parts, string.sub(text, pos))
			break
		end
		local closeStart, closeEnd = string.find(text, "-->", e + 1, true)
		if not closeStart then
			table.insert(parts, string.sub(text, pos))
			break
		end
		table.insert(parts, string.sub(text, pos, s - 1))
		local inner = string.sub(text, e + 1, closeStart - 1)
		parseSegments(inner, segments)
		pos = closeEnd + 1
	end
	return table.concat(parts), segments
end

local function prepareNoSrText(text)
	local lines = splitLines(text)
	local kept = {}
	for i = 1, #lines do
		kept[i] = trimEnd(lines[i])
	end

	local first = 1
	while first <= #kept and trim(kept[first]) == "" do
		first = first + 1
	end
	local last = #kept
	while last >= first and trim(kept[last]) == "" do
		last = last - 1
	end
	if first > last then
		return ""
	end

	local out = {}
	for i = first, last do
		table.insert(out, kept[i])
	end
	return trim(table.concat(out, "\n"))
end

local function isTagCharByte(b)
	return b ~= nil
		and (
			(b >= 48 and b <= 57)
			or (b >= 65 and b <= 90)
			or (b >= 97 and b <= 122)
			or b == 95
			or b == 45
			or b == 47
			or b >= 128
		)
end

local function scanTagToken(masked, pos)
	if string.byte(masked, pos) ~= 35 then
		return nil
	end
	local j = pos + 1
	while j <= #masked and isTagCharByte(string.byte(masked, j)) do
		j = j + 1
	end
	if j == pos + 1 then
		return nil
	end
	return string.sub(masked, pos + 1, j - 1), j
end

local function isValidTagName(name)
	if name == "" then
		return false
	end
	for i = 1, #name do
		if not isTagCharByte(string.byte(name, i)) then
			return false
		end
	end
	if string.sub(name, 1, 1) == "/" or string.sub(name, -1) == "/" then
		return false
	end
	return string.find(name, "//", 1, true) == nil
end

local function isValidDeckName(deck)
	if type(deck) ~= "string" or deck == "" then
		return false
	end
	if deck == DEFAULT_DECK then
		return true
	end
	return isValidTagName(FLASHCARD_TAG .. "/" .. deck)
end

local function deckFromTagName(name)
	if not name or not isValidTagName(name) then
		return nil
	end
	if name == FLASHCARD_TAG then
		return DEFAULT_DECK
	end
	local prefix = FLASHCARD_TAG .. "/"
	if string.sub(name, 1, #prefix) ~= prefix then
		return nil
	end
	local suffix = string.sub(name, #prefix + 1)
	if suffix == "" then
		return nil
	end
	return suffix
end

local function parseTagOnlyLine(line)
	local content = stripSrRaw(line)
	local masked = maskInlineCode(content)
	local names = {}
	local pos = 1
	local n = #masked
	while true do
		while pos <= n and isSpaceByte(string.byte(masked, pos)) do
			pos = pos + 1
		end
		if pos > n then
			break
		end
		if string.byte(masked, pos) ~= 35 then
			return nil
		end
		local name, after = scanTagToken(masked, pos)
		if not name then
			return nil
		end
		if after <= n and not isSpaceByte(string.byte(masked, after)) then
			return nil
		end
		table.insert(names, name)
		pos = after
	end
	if #names == 0 then
		return nil
	end
	return names
end

local function stripLeadingCardTags(block)
	local firstNl = string.find(block, "\n", 1, true)
	local firstLine = firstNl and string.sub(block, 1, firstNl - 1) or block
	local rest = firstNl and string.sub(block, firstNl + 1) or nil
	local masked = maskInlineCode(firstLine)
	local pos = 1
	local n = #masked
	while pos <= n and isSpaceByte(string.byte(masked, pos)) do
		pos = pos + 1
	end

	local deck = nil
	local consumed = false
	while pos <= n and string.byte(masked, pos) == 35 do
		local name, after = scanTagToken(masked, pos)
		if not name then
			break
		end
		local tagDeck = deckFromTagName(name)
		if not tagDeck then
			break
		end
		if not deck then
			deck = tagDeck
		end
		consumed = true
		pos = after
		while pos <= n and isSpaceByte(string.byte(masked, pos)) do
			pos = pos + 1
		end
	end

	if not consumed then
		return nil, block
	end

	local restFirst = trimStart(string.sub(firstLine, pos))
	local newBlock
	if rest and rest ~= "" then
		if restFirst ~= "" then
			newBlock = restFirst .. "\n" .. rest
		else
			newBlock = rest
		end
	else
		newBlock = restFirst
	end
	return deck, trim(newBlock)
end

local function findSingleLineSeparator(masked)
	local revPos = string.find(masked, ":::", 1, true)
	if revPos then
		return revPos, 3, true
	end
	local basicPos = string.find(masked, "::", 1, true)
	if basicPos then
		return basicPos, 2, false
	end
	return nil
end

local function scanClozeMasked(masked)
	local deletions = {}
	local n = #masked
	local i = 1
	while i <= n do
		local b = string.byte(masked, i)
		if (b == 61 or b == 123) and string.byte(masked, i + 1) == b then
			local lineEnd = string.find(masked, "\n", i, true)
			if not lineEnd then
				lineEnd = n + 1
			end
			local closeDelim = b == 61 and "==" or "}}"
			local closeStart = string.find(masked, closeDelim, i + 2, true)
			if closeStart and closeStart > i + 2 and closeStart + 1 < lineEnd then
				table.insert(deletions, {
					openStart = i,
					closeStart = closeStart,
					innerStart = i + 2,
					innerEnd = closeStart - 1,
				})
				i = closeStart + 2
			else
				i = i + 1
			end
		else
			i = i + 1
		end
	end
	return deletions
end

local function hasClozeMasked(masked)
	return #scanClozeMasked(masked) > 0
end

local function renderCloze(block, deletions, placeholderIndex)
	local out = {}
	local pos = 1
	for k = 1, #deletions do
		local d = deletions[k]
		if d.openStart > pos then
			table.insert(out, string.sub(block, pos, d.openStart - 1))
		end
		if k == placeholderIndex then
			table.insert(out, "[...]")
		else
			table.insert(out, string.sub(block, d.innerStart, d.innerEnd))
		end
		pos = d.closeStart + 2
	end
	if pos <= #block then
		table.insert(out, string.sub(block, pos))
	end
	return table.concat(out)
end

local function fenceStart(line)
	local s = trimStart(line)
	local b = string.byte(s, 1)
	if b ~= 96 and b ~= 126 then
		return nil
	end
	local count = 0
	while count < #s and string.byte(s, count + 1) == b do
		count = count + 1
	end
	if count < 3 then
		return nil
	end
	return { byte = b, count = count }
end

local function isFenceClose(line, fence)
	local s = trimStart(line)
	local count = 0
	while count < #s and string.byte(s, count + 1) == fence.byte do
		count = count + 1
	end
	if count < fence.count then
		return false
	end
	return trim(string.sub(s, count + 1)) == ""
end

local function skipHtmlComment(lines, index)
	local k = index
	while k <= #lines do
		if string.find(lines[k], "-->", 1, true) then
			return k + 1
		end
		k = k + 1
	end
	return k
end

local function splitCommaValues(value)
	local result = {}
	local start = 1
	while true do
		local c = string.find(value, ",", start, true)
		local part
		if c then
			part = string.sub(value, start, c - 1)
			start = c + 1
		else
			part = string.sub(value, start)
		end
		part = trim(part)
		if part ~= "" then
			table.insert(result, part)
		end
		if not c then
			break
		end
	end
	return result
end

local function cleanFrontmatterTagValue(value, out)
	value = trim(value)
	if value == "" then
		return
	end
	if string.sub(value, 1, 1) == "[" and string.sub(value, -1) == "]" then
		value = string.sub(value, 2, -2)
	end
	for _, item in ipairs(splitCommaValues(value)) do
		item = trim(item)
		local first = string.sub(item, 1, 1)
		if (first == '"' or first == "'") and string.sub(item, -1) == first and #item >= 2 then
			item = trim(string.sub(item, 2, -2))
		end
		if string.sub(item, 1, 1) == "#" then
			item = string.sub(item, 2)
		end
		if item ~= "" then
			table.insert(out, item)
		end
	end
end

local function parseFrontmatterTags(lines, startLine, endLine)
	local tags = {}
	local i = startLine
	while i <= endLine do
		local line = lines[i]
		local key, value = string.match(line, "^%s*([%w_%-]+)%s*:%s*(.-)%s*$")
		if key then
			local lowerKey = string.lower(key)
			if lowerKey == "tags" or lowerKey == "tag" then
				value = trim(value)
				if value ~= "" then
					cleanFrontmatterTagValue(value, tags)
				else
					local j = i + 1
					while j <= endLine do
						local item = string.match(lines[j], "^%s*%-%s*(.-)%s*$")
						if item then
							cleanFrontmatterTagValue(item, tags)
							j = j + 1
						elseif trim(lines[j]) == "" then
							j = j + 1
						else
							break
						end
					end
					i = j - 1
				end
			end
		end
		i = i + 1
	end
	return tags
end

local function firstDeckFromTags(names)
	for i = 1, #names do
		local deck = deckFromTagName(names[i])
		if deck then
			return deck
		end
	end
	return nil
end

local function parse(text, requireTag, source, defaultDeck)
	requireTag = requireTag == true
	if type(text) ~= "string" then
		return {}
	end

	local lines = splitLines(text)
	local contentStart = 1
	local frontmatterTags = {}

	if #lines >= 2 and trimEnd(lines[1]) == "---" then
		local closeLine = nil
		for j = 2, #lines do
			if trimEnd(lines[j]) == "---" then
				closeLine = j
				break
			end
		end
		if closeLine then
			frontmatterTags = parseFrontmatterTags(lines, 2, closeLine - 1)
			contentStart = closeLine + 1
		end
	end

	local frontmatterDeck = firstDeckFromTags(frontmatterTags)
	local currentScopedDeck = nil
	local scopedTagCount = 0
	local singleScopedDeck = nil
	local records = {}

	local function record(deck, front, back, info, group, meta)
		if front == "" or back == "" then
			return
		end
		local slot = 1
		if group then
			group.count = group.count + 1
			slot = group.count
		end
		table.insert(records, {
			deck = deck,
			front = front,
			back = back,
			info = info,
			group = group,
			slot = slot,
			meta = meta,
		})
	end

	local function effectiveDeck(cardDeck)
		return cardDeck or currentScopedDeck or frontmatterDeck
	end

	local function addSingle(rawLines, first, last)
		local rawText = table.concat(rawLines, "\n")
		local noMeta, metas = extractTernMeta(rawText)
		local noSr, segments = extractSr(noMeta)
		local group = { first = first, last = last, format = "single", count = 0 }
		local block = prepareNoSrText(noSr)
		if block == "" then
			return
		end
		local cardDeck, cleanBlock = stripLeadingCardTags(block)
		if cleanBlock == "" then
			return
		end
		local masked = maskInlineCode(cleanBlock)
		local pos, sepLen, reversed = findSingleLineSeparator(masked)
		if not pos then
			return
		end
		local front = trim(string.sub(cleanBlock, 1, pos - 1))
		local back = trim(string.sub(cleanBlock, pos + sepLen))
		if front == "" or back == "" then
			return
		end
		local deck = effectiveDeck(cardDeck)
		record(deck, front, back, segments[1], group, metas[1])
		if reversed then
			record(deck, back, front, segments[2], group, metas[2])
		end
	end

	local function addMultiline(frontLines, answerLines, reversed, first, last)
		local frontRaw = table.concat(frontLines, "\n")
		local answerRaw = table.concat(answerLines, "\n")
		local frontNoMeta, frontMetas = extractTernMeta(frontRaw)
		local answerNoMeta, answerMetas = extractTernMeta(answerRaw)
		local metas = {}
		for k, value in pairs(frontMetas) do
			metas[k] = value
		end
		for k, value in pairs(answerMetas) do
			metas[k] = value
		end
		local frontNoSr, frontSegments = extractSr(frontNoMeta)
		local answerNoSr, answerSegments = extractSr(answerNoMeta)
		local group = { first = first, last = last, format = "multi", count = 0 }
		local segments = {}
		for i = 1, #frontSegments do
			table.insert(segments, frontSegments[i])
		end
		for i = 1, #answerSegments do
			table.insert(segments, answerSegments[i])
		end

		local front = prepareNoSrText(frontNoSr)
		if front == "" then
			return
		end
		local cardDeck, cleanFront = stripLeadingCardTags(front)
		local back = prepareNoSrText(answerNoSr)
		if cleanFront == "" or back == "" then
			return
		end

		local deck = effectiveDeck(cardDeck)
		record(deck, cleanFront, back, segments[1], group, metas[1])
		if reversed then
			record(deck, back, cleanFront, segments[2], group, metas[2])
		end
	end

	local function addCloze(rawLines, first, last)
		local rawText = table.concat(rawLines, "\n")
		local noMeta, metas = extractTernMeta(rawText)
		local noSr, segments = extractSr(noMeta)
		local group = { first = first, last = last, format = "cloze", count = 0 }
		local block = prepareNoSrText(noSr)
		if block == "" then
			return
		end
		local cardDeck, cleanBlock = stripLeadingCardTags(block)
		if cleanBlock == "" then
			return
		end

		local masked = maskInlineCodeText(cleanBlock)
		local deletions = scanClozeMasked(masked)
		if #deletions == 0 then
			return
		end

		group.cloze = cleanBlock
		local deck = effectiveDeck(cardDeck)
		local back = trim(renderCloze(cleanBlock, deletions, 0))
		if back == "" then
			return
		end
		for k = 1, #deletions do
			local front = trim(renderCloze(cleanBlock, deletions, k))
			record(deck, front, back, segments[k], group, metas[k])
		end
	end

	local n = #lines
	local i = contentStart
	local pending = {}
	local pendingFirst = nil
	local pendingFence = nil
	local active = nil

	local function pushPending(line, index)
		if #pending == 0 then
			pendingFirst = index
		end
		table.insert(pending, line)
	end

	local function clearPending()
		pending = {}
		pendingFirst = nil
	end

	local function appendActive(line, index)
		if index then
			active.last = math.max(active.last or index, index)
		end
		if active.kind == "cloze" then
			table.insert(active.lines, line)
		else
			table.insert(active.answer, line)
		end
	end

	local function flushActive()
		if not active then
			return
		end
		local first = active.first or 1
		local last = active.last or first
		if active.kind == "cloze" then
			addCloze(active.lines, first, last)
		else
			addMultiline(active.front, active.answer, active.kind == "multi_reversed", first, last)
		end
		active = nil
	end

	while i <= n do
		local line = lines[i]

		if pendingFence then
			pushPending(line, i)
			if isFenceClose(line, pendingFence) then
				pendingFence = nil
			end
			i = i + 1
		elseif active and active.inFence then
			appendActive(line, i)
			if isFenceClose(line, active.inFence) then
				active.inFence = nil
			end
			i = i + 1
		else
			local ltrim = trimStart(line)
			local startsComment = string.sub(ltrim, 1, 4) == "<!--"
			local startsSr = string.sub(ltrim, 1, 7) == "<!--SR:"

			if startsComment and not startsSr and not isTernMetaOnlyLine(line) then
				i = skipHtmlComment(lines, i)
			elseif active then
				if isAttachedMetaLine(line) then
					appendActive(line, i)
					local j = i + 1
					while j <= n and isAttachedMetaLine(lines[j]) do
						appendActive(lines[j], j)
						j = j + 1
					end
					flushActive()
					i = j
				elseif trim(line) == "" then
					flushActive()
					i = i + 1
				else
					local fence = fenceStart(line)
					if fence then
						active.inFence = fence
					end
					appendActive(line, i)
					i = i + 1
				end
			else
				if trim(line) == "" then
					clearPending()
					i = i + 1
				elseif isAttachedMetaLine(line) then
					i = i + 1
				else
					local tagNames = parseTagOnlyLine(line)
					if tagNames then
						local deck = firstDeckFromTags(tagNames)
						if deck then
							currentScopedDeck = deck
							scopedTagCount = scopedTagCount + 1
							if scopedTagCount == 1 then
								singleScopedDeck = deck
							end
						end
						clearPending()
						i = i + 1
					else
						local fence = fenceStart(line)
						if fence then
							pushPending(line, i)
							pendingFence = fence
							i = i + 1
						else
							local contentLine = stripSrRaw(line)
							local masked = maskInlineCode(contentLine)
							local sepPos, _, _ = findSingleLineSeparator(masked)
							if sepPos then
								local rawLines = { line }
								local j = i + 1
								while j <= n and isAttachedMetaLine(lines[j]) do
									table.insert(rawLines, lines[j])
									j = j + 1
								end
								addSingle(rawLines, i, j - 1)
								clearPending()
								i = j
							else
								local trimmed = trim(line)
								if trimmed == "?" or trimmed == "??" then
									local frontText = trim(table.concat(pending, "\n"))
									if frontText ~= "" then
										active = {
											kind = trimmed == "??" and "multi_reversed" or "multi",
											front = pending,
											answer = {},
											inFence = nil,
											first = pendingFirst or i,
											last = i,
										}
										clearPending()
									else
										clearPending()
									end
									i = i + 1
								elseif hasClozeMasked(masked) then
									local clozeLines = {}
									for k = 1, #pending do
										table.insert(clozeLines, pending[k])
									end
									table.insert(clozeLines, line)
									active = {
										kind = "cloze",
										lines = clozeLines,
										inFence = nil,
										first = pendingFirst or i,
										last = i,
									}
									clearPending()
									i = i + 1
								else
									pushPending(line, i)
									i = i + 1
								end
							end
						end
					end
				end
			end
		end
	end

	if active then
		flushActive()
	end

	local fallbackDeck = DEFAULT_DECK
	if type(defaultDeck) == "string" and trim(defaultDeck) ~= "" then
		fallbackDeck = defaultDeck
	end

	local result = {}
	for r = 1, #records do
		local rec = records[r]
		local deck = rec.deck
		if deck == nil then
			if scopedTagCount == 1 and singleScopedDeck then
				deck = singleScopedDeck
			elseif requireTag then
				deck = nil
			else
				deck = fallbackDeck
			end
		end
		if deck ~= nil then
			local schedule = scheduler.new()
			if rec.meta and rec.info and metaMatchesSchedule(rec.meta, rec.info) then
				schedule.phase = rec.meta.phase
				schedule.due = rec.meta.due
				schedule.interval = rec.meta.interval
				schedule.ease = rec.meta.ease
				schedule.step = rec.meta.step
				schedule.reps = rec.meta.reps
				schedule.lapses = rec.meta.lapses
			elseif rec.info then
				schedule.phase = "review"
				schedule.due = rec.info.due
				schedule.interval = rec.info.interval
				schedule.ease = rec.info.ease
				schedule.step = 0
				schedule.reps = 1
				schedule.lapses = 0
			end
			local candidate = {
				deck = deck,
				front = rec.front,
				back = rec.back,
				schedule = schedule,
			}
			if source ~= nil then
				candidate.source = source
				if rec.group then
					local group = rec.group
					local origin = {
						kind = "markdown",
						first = group.first,
						last = group.last,
						slot = rec.slot,
						count = group.count,
						format = group.format,
					}
					if group.format == "cloze" then
						origin.cloze = group.cloze
					end
					candidate.origin = origin
				end
			end
			table.insert(result, candidate)
		end
	end
	return result
end

return {
	parse = parse,
	isValidDeckName = isValidDeckName,
}
