-- Pure Markdown card patching for linked folder sync.
-- Resolves groups through obsidian.parse spans and verifies every result.

local obsidian = require("./obsidian")

local PHASES = { new = true, learning = true, review = true, relearning = true }
local PLACEHOLDER_SEGMENT = "2000-01-01,1,250"
local DEFAULT_EASE = 250
local FALLBACK_SOURCE = "__tern_markdown_patch__"
local STALE = "Card changed on disk; refresh the folder and try again."
local UNSAFE = "Cannot safely rewrite this card; edit the Markdown directly."

local function fail(message)
	error(message, 0)
end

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

local function normalizeText(value)
	value = string.gsub(value, "\r\n", "\n")
	value = string.gsub(value, "\r", "\n")
	local lines = {}
	local start = 1
	while true do
		local nl = string.find(value, "\n", start, true)
		local line
		if nl then
			line = string.sub(value, start, nl - 1)
		else
			line = string.sub(value, start)
		end
		lines[#lines + 1] = trimEnd(line)
		if not nl then
			break
		end
		start = nl + 1
	end
	return trim(table.concat(lines, "\n"))
end

local function splitValueLines(value)
	local lines = {}
	local start = 1
	while true do
		local nl = string.find(value, "\n", start, true)
		if nl then
			lines[#lines + 1] = string.sub(value, start, nl - 1)
			start = nl + 1
		else
			lines[#lines + 1] = string.sub(value, start)
			break
		end
	end
	return lines
end

local function splitFileLines(text)
	local lines = {}
	local i = 1
	local start = 1
	local n = #text
	while i <= n do
		local b = string.byte(text, i)
		if b == 13 then
			local eol = string.byte(text, i + 1) == 10 and "\r\n" or "\r"
			lines[#lines + 1] = { text = string.sub(text, start, i - 1), eol = eol }
			i = i + #eol
			start = i
		elseif b == 10 then
			lines[#lines + 1] = { text = string.sub(text, start, i - 1), eol = "\n" }
			i = i + 1
			start = i
		else
			i = i + 1
		end
	end
	if start <= n then
		lines[#lines + 1] = { text = string.sub(text, start), eol = "" }
	end
	return lines
end

local function joinLines(lines)
	local parts = {}
	for i = 1, #lines do
		local line = lines[i]
		parts[#parts + 1] = line.text .. line.eol
	end
	return table.concat(parts)
end

local function detectEol(lines)
	for i = 1, #lines do
		if lines[i].eol ~= "" then
			return lines[i].eol
		end
	end
	return "\n"
end

local function cloneLine(line)
	return { text = line.text, eol = line.eol }
end

local function spliceSpan(lines, first, last, replacementTexts, fileEol)
	local out = {}
	for i = 1, first - 1 do
		out[#out + 1] = cloneLine(lines[i])
	end
	local lastEol = lines[last] and lines[last].eol or ""
	local count = #replacementTexts
	for i = 1, count do
		local eol = i == count and lastEol or fileEol
		out[#out + 1] = { text = replacementTexts[i], eol = eol }
	end
	for i = last + 1, #lines do
		out[#out + 1] = cloneLine(lines[i])
	end
	return out
end

local function appendLines(lines, replacementTexts, fileEol)
	local out = {}
	for i = 1, #lines do
		out[#out + 1] = cloneLine(lines[i])
	end
	if #out == 0 then
		for i = 1, #replacementTexts do
			out[#out + 1] = { text = replacementTexts[i], eol = fileEol }
		end
		return out
	end
	local last = out[#out]
	if last.eol == "" then
		last.eol = fileEol
		out[#out + 1] = { text = "", eol = fileEol }
	elseif last.text ~= "" then
		out[#out + 1] = { text = "", eol = fileEol }
	end
	for i = 1, #replacementTexts do
		out[#out + 1] = { text = replacementTexts[i], eol = fileEol }
	end
	return out
end

local function validInt(value, minimum)
	if type(value) ~= "number" then
		return nil
	end
	if value ~= value or value == math.huge or value == -math.huge then
		return nil
	end
	if value ~= math.floor(value) then
		return nil
	end
	if value < minimum then
		return nil
	end
	return value
end

local function validateSchedule(value, label)
	if type(value) ~= "table" then
		fail(label .. " schedule is missing.")
	end
	local phase = value.phase
	if type(phase) ~= "string" or not PHASES[phase] then
		fail(label .. " schedule has an invalid phase.")
	end
	local due = validInt(value.due, 0)
	local interval = validInt(value.interval, 0)
	local ease = validInt(value.ease, 1)
	local step = validInt(value.step, 0)
	local reps = validInt(value.reps, 0)
	local lapses = validInt(value.lapses, 0)
	if not due or not interval or not ease or not step or not reps or not lapses then
		fail(label .. " schedule is invalid.")
	end
	if phase ~= "new" and due <= 0 then
		fail(label .. " schedule needs a due time.")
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

local function newSchedule()
	return {
		phase = "new",
		due = 0,
		interval = 0,
		ease = DEFAULT_EASE,
		step = 0,
		reps = 0,
		lapses = 0,
	}
end

local function copySchedule(schedule)
	return {
		phase = schedule.phase,
		due = schedule.due,
		interval = schedule.interval,
		ease = schedule.ease,
		step = schedule.step,
		reps = schedule.reps,
		lapses = schedule.lapses,
	}
end

local function sameSchedule(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	return a.phase == b.phase
		and a.due == b.due
		and a.interval == b.interval
		and a.ease == b.ease
		and a.step == b.step
		and a.reps == b.reps
		and a.lapses == b.lapses
end

local function formatDueDate(epoch)
	local t = os.date("*t", epoch)
	if not t then
		fail("Could not format the due date.")
	end
	return string.format("%04d-%02d-%02d", t.year, t.month, t.day)
end

local function srSegment(schedule)
	if schedule.phase == "new" then
		return PLACEHOLDER_SEGMENT
	end
	local interval = math.max(1, math.floor(schedule.interval))
	return formatDueDate(schedule.due) .. "," .. interval .. "," .. math.floor(schedule.ease)
end

local function metaEntry(schedule)
	if schedule.phase == "new" then
		return "-"
	end
	return table.concat({
		tostring(schedule.phase),
		tostring(schedule.due),
		tostring(schedule.interval),
		tostring(schedule.ease),
		tostring(schedule.step),
		tostring(schedule.reps),
		tostring(schedule.lapses),
	}, ",")
end

local function buildSrComment(schedules)
	local parts = { "<!--SR:" }
	for i = 1, #schedules do
		parts[#parts + 1] = "!" .. srSegment(schedules[i])
	end
	parts[#parts + 1] = "-->"
	return table.concat(parts)
end

local function buildMetaComment(schedules)
	local any = false
	local parts = { "<!--tern-anki:v1" }
	for i = 1, #schedules do
		if schedules[i].phase ~= "new" then
			any = true
		end
		parts[#parts + 1] = "!" .. metaEntry(schedules[i])
	end
	if not any then
		return nil
	end
	parts[#parts + 1] = "-->"
	return table.concat(parts)
end

local function removeMarkerComments(text, marker)
	local out = {}
	local pos = 1
	local count = 0
	while pos <= #text do
		local s, e = string.find(text, marker, pos, true)
		if not s then
			out[#out + 1] = string.sub(text, pos)
			break
		end
		local closeStart, closeEnd = string.find(text, "-->", e + 1, true)
		if not closeStart then
			out[#out + 1] = string.sub(text, pos)
			break
		end
		out[#out + 1] = string.sub(text, pos, s - 1)
		count = count + 1
		pos = closeEnd + 1
	end
	return table.concat(out), count
end

local function removeTernComments(line)
	return removeMarkerComments(line, "<!--tern-anki:")
end

local function isScheduleOnlyLine(line)
	local noSr, srCount = removeMarkerComments(line, "<!--SR:")
	local noTern, ternCount = removeMarkerComments(noSr, "<!--tern-anki:")
	return (srCount + ternCount) > 0 and trim(noTern) == ""
end

local function spanHasComment(lines, first, last, marker)
	for i = first, last do
		if string.find(lines[i].text, marker, 1, true) then
			return true
		end
	end
	return false
end

local function extractLeadingTag(line)
	local pos = 1
	local n = #line
	while pos <= n and isSpaceByte(string.byte(line, pos)) do
		pos = pos + 1
	end
	local startPos = pos
	local deck = nil
	local consumed = false
	local lastEnd = startPos - 1
	local function isTagChar(b)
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
	local function validTagName(name)
		if name == "" then
			return false
		end
		for i = 1, #name do
			if not isTagChar(string.byte(name, i)) then
				return false
			end
		end
		if string.sub(name, 1, 1) == "/" or string.sub(name, -1) == "/" then
			return false
		end
		return string.find(name, "//", 1, true) == nil
	end
	local function deckFromName(name)
		if not validTagName(name) then
			return nil
		end
		if name == "flashcards" then
			return "Default"
		end
		local prefix = "flashcards/"
		if string.sub(name, 1, #prefix) ~= prefix then
			return nil
		end
		local suffix = string.sub(name, #prefix + 1)
		if suffix == "" then
			return nil
		end
		return suffix
	end
	while pos <= n and string.byte(line, pos) == 35 do
		local j = pos + 1
		while j <= n and isTagChar(string.byte(line, j)) do
			j = j + 1
		end
		if j == pos + 1 then
			break
		end
		local name = string.sub(line, pos + 1, j - 1)
		local tagDeck = deckFromName(name)
		if not tagDeck then
			break
		end
		if not deck then
			deck = tagDeck
		end
		consumed = true
		pos = j
		while pos <= n and isSpaceByte(string.byte(line, pos)) do
			pos = pos + 1
		end
		lastEnd = pos - 1
	end
	if not consumed then
		return nil, nil
	end
	return deck, string.sub(line, startPos, lastEnd)
end

local function deckTag(deck)
	if deck == "Default" then
		return "#flashcards"
	end
	return "#flashcards/" .. deck
end

local function chooseTagPrefix(oldFirstLine, oldDeck, newDeck)
	local oldTagDeck, oldPrefix = extractLeadingTag(oldFirstLine)
	if oldPrefix then
		if newDeck == oldTagDeck then
			return trimEnd(oldPrefix) .. " "
		end
		return deckTag(newDeck) .. " "
	end
	if newDeck == oldDeck then
		return ""
	end
	return deckTag(newDeck) .. " "
end

local function cleanDeckValue(values, inheritedDeck)
	if type(values) ~= "table" then
		fail("Missing card values.")
	end
	local deck = values.deck
	if type(deck) ~= "string" then
		fail("Enter a deck name.")
	end
	deck = trim(deck)
	if deck == "" then
		fail("Enter a deck name.")
	end
	if deck == inheritedDeck then
		return deck
	end
	if not obsidian.isValidDeckName(deck) then
		fail("Deck names cannot contain spaces or #, and cannot start or end with /.")
	end
	return deck
end

local function cleanCardText(value, label)
	if type(value) ~= "string" then
		fail("Enter text for the " .. label .. ".")
	end
	local text = normalizeText(value)
	if text == "" then
		fail("Enter text for the " .. label .. ".")
	end
	return text
end

local function parseDoc(text, requireTag, source, defaultDeck)
	local ok, result = pcall(obsidian.parse, text, requireTag, source, defaultDeck)
	if not ok then
		return nil, tostring(result)
	end
	return result or {}, nil
end

local function sameCard(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	return a.front == b.front and a.back == b.back and a.deck == b.deck and sameSchedule(a.schedule, b.schedule)
end

local function groupCandidates(parsed, first, last)
	local list = {}
	for i = 1, #parsed do
		local card = parsed[i]
		local o = card.origin
		if o and o.kind == "markdown" and o.first == first and o.last == last then
			list[#list + 1] = card
		end
	end
	table.sort(list, function(a, b)
		return a.origin.slot < b.origin.slot
	end)
	return list
end

local function splitOthers(parsed, first, last)
	local prefix, suffix = {}, {}
	for i = 1, #parsed do
		local card = parsed[i]
		local o = card.origin
		if not o or o.kind ~= "markdown" then
			fail("Card source is not Markdown.")
		end
		if o.first == first and o.last == last then
			-- group member
		elseif o.last < first then
			prefix[#prefix + 1] = card
		elseif o.first > last then
			suffix[#suffix + 1] = card
		else
			fail(STALE)
		end
	end
	return prefix, suffix
end

local function verifyText(newText, requireTag, source, defaultDeck, prefix, expectedGroup, suffix, groupFirst)
	local parsed, err = parseDoc(newText, requireTag, source, defaultDeck)
	if not parsed then
		return false, err
	end
	if #parsed ~= #prefix + #expectedGroup + #suffix then
		return false, "card count changed"
	end
	for i = 1, #prefix do
		if not sameCard(parsed[i], prefix[i]) then
			return false, "unrelated card changed"
		end
	end
	local offset = #prefix
	for j = 1, #expectedGroup do
		local card = parsed[offset + j]
		local expected = expectedGroup[j]
		if expected.front ~= nil and card.front ~= expected.front then
			return false, "front mismatch"
		end
		if expected.back ~= nil and card.back ~= expected.back then
			return false, "back mismatch"
		end
		if expected.deck ~= nil and card.deck ~= expected.deck then
			return false, "deck mismatch"
		end
		if expected.schedule ~= nil and not sameSchedule(card.schedule, expected.schedule) then
			return false, "schedule mismatch"
		end
		local o = card.origin
		if not o or o.kind ~= "markdown" then
			return false, "missing origin"
		end
		if groupFirst and o.first ~= groupFirst then
			return false, "span start changed"
		end
		if o.slot ~= j or o.count ~= #expectedGroup then
			return false, "sibling layout changed"
		end
		if expected.format ~= nil and o.format ~= expected.format then
			return false, "format mismatch"
		end
		if expected.cloze ~= nil and o.cloze ~= expected.cloze then
			return false, "cloze text mismatch"
		end
	end
	for i = 1, #suffix do
		if not sameCard(parsed[offset + #expectedGroup + i], suffix[i]) then
			return false, "unrelated card changed"
		end
	end
	return true
end

local function validateCard(card)
	if type(card) ~= "table" then
		fail("Card is missing.")
	end
	local o = card.origin
	if type(o) ~= "table" or o.kind ~= "markdown" then
		fail("This card is not from a Markdown note.")
	end
	if type(o.first) ~= "number" or o.first ~= math.floor(o.first) or o.first < 1 then
		fail(STALE)
	end
	if type(o.last) ~= "number" or o.last ~= math.floor(o.last) or o.last < o.first then
		fail(STALE)
	end
	if type(o.slot) ~= "number" or o.slot ~= math.floor(o.slot) or o.slot < 1 then
		fail(STALE)
	end
	if type(o.count) ~= "number" or o.count ~= math.floor(o.count) or o.count < 1 then
		fail(STALE)
	end
	if o.slot > o.count then
		fail(STALE)
	end
	if o.format ~= "single" and o.format ~= "multi" and o.format ~= "cloze" then
		fail(STALE)
	end
	if type(card.front) ~= "string" or type(card.back) ~= "string" or type(card.deck) ~= "string" then
		fail("Card is incomplete.")
	end
	if card.source ~= nil and type(card.source) ~= "string" then
		fail("Card source is invalid.")
	end
end

local function guardSpan(lines, first, last)
	for i = first, last do
		local text = lines[i].text
		if trim(text) == "" then
			fail(UNSAFE)
		end
		local ltrim = trimStart(text)
		if string.sub(ltrim, 1, 4) == "<!--" then
			local startsSr = string.sub(ltrim, 1, 7) == "<!--SR:"
			local startsMeta = string.sub(ltrim, 1, #"<!--tern-anki:") == "<!--tern-anki:"
			if not startsSr and not startsMeta then
				fail(UNSAFE)
			end
		end
	end
end

local function loadGroupState(text, lines, card, requireTag, defaultDeck)
	validateCard(card)
	local o = card.origin
	if o.last > #lines then
		fail(STALE)
	end
	local source = type(card.source) == "string" and card.source ~= "" and card.source or FALLBACK_SOURCE
	local parsed, err = parseDoc(text, requireTag, source, defaultDeck)
	if not parsed then
		fail("Could not parse Markdown: " .. tostring(err))
	end
	guardSpan(lines, o.first, o.last)
	local group = groupCandidates(parsed, o.first, o.last)
	if #group ~= o.count then
		fail(STALE)
	end
	local current = nil
	local schedules = {}
	for i = 1, #group do
		local member = group[i]
		if member.origin.slot ~= i then
			fail(STALE)
		end
		if member.origin.count ~= o.count then
			fail(STALE)
		end
		schedules[i] = copySchedule(member.schedule)
		if i == o.slot then
			current = member
		end
	end
	if not current then
		fail(STALE)
	end
	if current.front ~= card.front or current.back ~= card.back or current.deck ~= card.deck then
		fail(STALE)
	end
	if current.origin.format ~= o.format then
		fail(STALE)
	end
	if o.format == "cloze" and o.cloze ~= current.origin.cloze then
		fail(STALE)
	end
	if card.schedule ~= nil and not sameSchedule(current.schedule, card.schedule) then
		fail(STALE)
	end
	local prefix, suffix = splitOthers(parsed, o.first, o.last)
	return {
		source = source,
		parsed = parsed,
		group = group,
		schedules = schedules,
		prefix = prefix,
		suffix = suffix,
	}
end

local function collectSrComments(spanTexts)
	local comments = {}
	local slot = 0
	for li = 1, #spanTexts do
		local line = spanTexts[li]
		local pos = 1
		while true do
			local s, e = string.find(line, "<!--SR:", pos, true)
			if not s then
				break
			end
			local closeStart = string.find(line, "-->", e + 1, true)
			if not closeStart then
				break
			end
			local innerStartAbs = s + #"<!--SR:"
			local inner = string.sub(line, innerStartAbs, closeStart - 1)
			local parts = {}
			local pstart = 1
			while true do
				local bang = string.find(inner, "!", pstart, true)
				local pend = bang and bang - 1 or #inner
				local raw = string.sub(inner, pstart, pend)
				if trim(raw) ~= "" then
					local lead = 1
					while lead <= #raw and isSpaceByte(string.byte(raw, lead)) do
						lead = lead + 1
					end
					local trail = #raw
					while trail >= lead and isSpaceByte(string.byte(raw, trail)) do
						trail = trail - 1
					end
					slot = slot + 1
					parts[#parts + 1] = {
						slot = slot,
						from = pstart + lead - 1,
						to = pstart + trail - 1,
					}
				end
				if not bang then
					break
				end
				pstart = bang + 1
			end
			comments[#comments + 1] = {
				line = li,
				innerStartAbs = innerStartAbs,
				innerEndAbs = closeStart - 1,
				parts = parts,
			}
			pos = closeStart + 3
		end
	end
	return comments, slot
end

local function scheduleNeedsMeta(schedule)
	if schedule.phase == "new" then
		return false
	end
	if schedule.phase ~= "review" then
		return true
	end
	local t = os.date("*t", schedule.due)
	if not t or t.hour ~= 0 or t.min ~= 0 or t.sec ~= 0 then
		return true
	end
	if schedule.interval < 1 then
		return true
	end
	return schedule.step ~= 0 or schedule.reps ~= 1 or schedule.lapses ~= 0
end

local function appendScheduleSuffix(bodyLines, schedules, hadSr, inlineSr, hadMeta)
	local meta = buildMetaComment(schedules)
	if meta and not hadMeta then
		local needed = false
		for i = 1, #schedules do
			if scheduleNeedsMeta(schedules[i]) then
				needed = true
				break
			end
		end
		if not needed then
			meta = nil
		end
	end
	if hadSr then
		local sr = buildSrComment(schedules)
		if inlineSr then
			bodyLines[#bodyLines] = bodyLines[#bodyLines] .. " " .. sr
		else
			bodyLines[#bodyLines + 1] = sr
		end
	end
	if meta then
		bodyLines[#bodyLines + 1] = meta
	end
	return bodyLines
end

local function updateSchedules(spanTexts, targetSlot, targetSchedule, schedules, hadSr)
	local newSchedules = {}
	for i = 1, #schedules do
		newSchedules[i] = copySchedule(schedules[i])
	end
	newSchedules[targetSlot] = copySchedule(targetSchedule)
	local srComments, totalParts = collectSrComments(spanTexts)
	local found = nil
	for i = 1, #srComments do
		local comment = srComments[i]
		for j = 1, #comment.parts do
			if comment.parts[j].slot == targetSlot then
				found = { comment = comment, part = comment.parts[j] }
				break
			end
		end
		if found then
			break
		end
	end
	local targetSegment = srSegment(targetSchedule)
	if found then
		local li = found.comment.line
		local line = spanTexts[li]
		local absFrom = found.comment.innerStartAbs + found.part.from - 1
		local absTo = found.comment.innerStartAbs + found.part.to - 1
		if absFrom < 1 or absTo < absFrom or absTo > #line then
			fail(UNSAFE)
		end
		spanTexts[li] = string.sub(line, 1, absFrom - 1) .. targetSegment .. string.sub(line, absTo + 1)
	elseif #srComments > 0 then
		local last = srComments[#srComments]
		local line = spanTexts[last.line]
		local pieces = {}
		for slot = totalParts + 1, targetSlot - 1 do
			pieces[#pieces + 1] = "!" .. PLACEHOLDER_SEGMENT
		end
		pieces[#pieces + 1] = "!" .. targetSegment
		local insertion = table.concat(pieces)
		spanTexts[last.line] = string.sub(line, 1, last.innerEndAbs)
			.. insertion
			.. string.sub(line, last.innerEndAbs + 1)
	end
	local anyNonNew = false
	for i = 1, #newSchedules do
		if newSchedules[i].phase ~= "new" then
			anyNonNew = true
		end
	end
	local allNew = not anyNonNew
	local cleaned = {}
	for i = 1, #spanTexts do
		local line, count = removeTernComments(spanTexts[i])
		if allNew then
			local withoutSr, srCount = removeMarkerComments(line, "<!--SR:")
			line = withoutSr
			count = count + srCount
		end
		if count > 0 then
			if trim(line) ~= "" then
				cleaned[#cleaned + 1] = line
			end
		else
			cleaned[#cleaned + 1] = line
		end
	end
	return appendScheduleSuffix(cleaned, newSchedules, not hadSr and anyNonNew, false, false), newSchedules
end

local function patch(text, op, card, values, requireTag, defaultDeck)
	if type(text) ~= "string" then
		fail("Markdown text must be a string.")
	end
	requireTag = requireTag == true
	local lines = splitFileLines(text)
	local fileEol = detectEol(lines)

	if op == "add" then
		if card ~= nil then
			fail("Adding a card does not take an existing card.")
		end
		if type(values) ~= "table" then
			fail("Missing card values.")
		end
		local deck = cleanDeckValue(values)
		local front = cleanCardText(values.front, "front")
		local back = cleanCardText(values.back, "back")
		local oldParsed = parseDoc(text, requireTag, FALLBACK_SOURCE, defaultDeck)
		if not oldParsed then
			fail("Could not parse Markdown.")
		end
		local tag = deckTag(deck) .. " "
		local function attempt(replacementLines, expectedFormat)
			local newLines = appendLines(lines, replacementLines, fileEol)
			local newText = joinLines(newLines)
			local parsed = parseDoc(newText, requireTag, FALLBACK_SOURCE, defaultDeck)
			if not parsed or #parsed ~= #oldParsed + 1 then
				return nil
			end
			for i = 1, #oldParsed do
				if not sameCard(parsed[i], oldParsed[i]) then
					return nil
				end
			end
			local added = parsed[#parsed]
			if added.front ~= front or added.back ~= back or added.deck ~= deck then
				return nil
			end
			if not sameSchedule(added.schedule, newSchedule()) then
				return nil
			end
			local o = added.origin
			if not o or o.format ~= expectedFormat or o.count ~= 1 or o.slot ~= 1 then
				return nil
			end
			return newText
		end
		if not string.find(front, "\n", 1, true) and not string.find(back, "\n", 1, true) then
			local result = attempt({ tag .. front .. "::" .. back }, "single")
			if result then
				return result
			end
		end
		local frontLines = splitValueLines(front)
		local backLines = splitValueLines(back)
		local replacement = { tag .. frontLines[1] }
		for i = 2, #frontLines do
			replacement[#replacement + 1] = frontLines[i]
		end
		replacement[#replacement + 1] = "?"
		for i = 1, #backLines do
			replacement[#replacement + 1] = backLines[i]
		end
		local result = attempt(replacement, "multi")
		if result then
			return result
		end
		fail(UNSAFE)
	end

	if op == "edit" and type(card) == "table" and type(card.origin) == "table" and card.origin.kind == "markdown" then
		local state = loadGroupState(text, lines, card, requireTag, defaultDeck)
		local o = card.origin
		local first, last = o.first, o.last
		local oldFirstLine = lines[first].text
		local deck = cleanDeckValue(values, card.deck)
		local spanTexts = {}
		for i = first, last do
			spanTexts[#spanTexts + 1] = lines[i].text
		end
		local hadSr = spanHasComment(lines, first, last, "<!--SR:")
		local hadMeta = spanHasComment(lines, first, last, "<!--tern-anki:")
		local hasSrOnly = false
		for i = first, last do
			local line = lines[i].text
			local withoutTern = removeTernComments(line)
			if trim(withoutTern) ~= trim(line) then
				line = withoutTern
			end
			if isScheduleOnlyLine(line) and string.find(line, "<!--SR:", 1, true) then
				hasSrOnly = true
				break
			end
		end
		local inlineSr = hadSr and not hasSrOnly
		local tagPrefix = chooseTagPrefix(oldFirstLine, card.deck, deck)
		if o.format == "cloze" then
			if type(values.cloze) ~= "string" then
				fail("Enter cloze text with markers.")
			end
			local clozeText = normalizeText(values.cloze)
			if clozeText == "" then
				fail("Enter cloze text with markers.")
			end
			local clozeLines = splitValueLines(clozeText)
			local body = { tagPrefix .. clozeLines[1] }
			for i = 2, #clozeLines do
				body[#body + 1] = clozeLines[i]
			end
			local trialLines = spliceSpan(lines, first, last, body, fileEol)
			local trialText = joinLines(trialLines)
			local trial = parseDoc(trialText, requireTag, state.source, defaultDeck)
			if not trial then
				fail(UNSAFE)
			end
			local trialGroup = {}
			for i = 1, #trial do
				local cand = trial[i]
				if cand.origin and cand.origin.first == first then
					if cand.origin.format ~= "cloze" then
						fail(UNSAFE)
					end
					trialGroup[#trialGroup + 1] = cand
				end
			end
			if #trialGroup == 0 then
				fail(UNSAFE)
			end
			table.sort(trialGroup, function(a, b)
				return a.origin.slot < b.origin.slot
			end)
			local count = #trialGroup
			for i = 1, count do
				if trialGroup[i].origin.slot ~= i or trialGroup[i].origin.count ~= count then
					fail(UNSAFE)
				end
			end
			for i = 1, count do
				if trialGroup[i].origin.cloze ~= clozeText then
					fail(UNSAFE)
				end
			end
			local newSchedules = {}
			for i = 1, count do
				newSchedules[i] = state.schedules[i] and copySchedule(state.schedules[i]) or newSchedule()
			end
			appendScheduleSuffix(body, newSchedules, hadSr, inlineSr, hadMeta)
			local newLines = spliceSpan(lines, first, last, body, fileEol)
			local newText = joinLines(newLines)
			local expectedGroup = {}
			for i = 1, count do
				expectedGroup[i] = {
					deck = deck,
					schedule = newSchedules[i],
					format = "cloze",
					cloze = clozeText,
				}
			end
			local ok, err = verifyText(
				newText,
				requireTag,
				state.source,
				defaultDeck,
				state.prefix,
				expectedGroup,
				state.suffix,
				first
			)
			if not ok then
				fail(UNSAFE .. " (" .. tostring(err) .. ")")
			end
			return newText
		end

		if values.cloze ~= nil then
			fail("Cloze text can only edit a cloze card.")
		end
		local front = cleanCardText(values.front, "front")
		local back = cleanCardText(values.back, "back")
		local reversed = o.count == 2
		if o.count ~= 1 and o.count ~= 2 then
			fail(UNSAFE)
		end
		local canonicalFront, canonicalBack = front, back
		if reversed and o.slot == 2 then
			canonicalFront, canonicalBack = back, front
		end
		local function buildBasic(format)
			local body = {}
			if format == "single" then
				if string.find(canonicalFront, "\n", 1, true) or string.find(canonicalBack, "\n", 1, true) then
					return nil
				end
				local separator = reversed and ":::" or "::"
				body[1] = tagPrefix .. canonicalFront .. separator .. canonicalBack
			else
				local frontLines = splitValueLines(canonicalFront)
				local backLines = splitValueLines(canonicalBack)
				body[1] = tagPrefix .. frontLines[1]
				for i = 2, #frontLines do
					body[#body + 1] = frontLines[i]
				end
				body[#body + 1] = reversed and "??" or "?"
				for i = 1, #backLines do
					body[#body + 1] = backLines[i]
				end
			end
			local schedules = {}
			for i = 1, #state.schedules do
				schedules[i] = copySchedule(state.schedules[i])
			end
			return appendScheduleSuffix(body, schedules, hadSr, inlineSr, hadMeta), schedules
		end
		local function tryBasic(format)
			local body, schedules = buildBasic(format)
			if not body then
				return nil
			end
			local newLines = spliceSpan(lines, first, last, body, fileEol)
			local newText = joinLines(newLines)
			local expectedGroup = {}
			if reversed then
				expectedGroup[1] = {
					deck = deck,
					front = canonicalFront,
					back = canonicalBack,
					schedule = schedules[1],
					format = format,
				}
				expectedGroup[2] = {
					deck = deck,
					front = canonicalBack,
					back = canonicalFront,
					schedule = schedules[2],
					format = format,
				}
			else
				expectedGroup[1] = {
					deck = deck,
					front = canonicalFront,
					back = canonicalBack,
					schedule = schedules[1],
					format = format,
				}
			end
			local ok = verifyText(
				newText,
				requireTag,
				state.source,
				defaultDeck,
				state.prefix,
				expectedGroup,
				state.suffix,
				first
			)
			if ok then
				return newText
			end
			return nil
		end
		if o.format == "single" then
			local result = tryBasic("single")
			if result then
				return result
			end
			result = tryBasic("multi")
			if result then
				return result
			end
			fail(UNSAFE)
		end
		local result = tryBasic("multi")
		if result then
			return result
		end
		fail(UNSAFE)
	end

	if op == "remove" then
		local state = loadGroupState(text, lines, card, requireTag, defaultDeck)
		local o = card.origin
		local newLines = spliceSpan(lines, o.first, o.last, {}, fileEol)
		local newText = joinLines(newLines)
		local ok, err = verifyText(newText, requireTag, state.source, defaultDeck, state.prefix, {}, state.suffix, nil)
		if not ok then
			fail(UNSAFE .. " (" .. tostring(err) .. ")")
		end
		return newText
	end

	if op == "rate" or op == "undo" then
		local state = loadGroupState(text, lines, card, requireTag, defaultDeck)
		local target = validateSchedule(values, "Target")
		local o = card.origin
		local first, last = o.first, o.last
		local spanTexts = {}
		for i = first, last do
			spanTexts[#spanTexts + 1] = lines[i].text
		end
		local hadSr = spanHasComment(lines, first, last, "<!--SR:")
		local cleaned, newSchedules = updateSchedules(spanTexts, o.slot, target, state.schedules, hadSr)
		local newLines = spliceSpan(lines, first, last, cleaned, fileEol)
		local newText = joinLines(newLines)
		local expectedGroup = {}
		for i = 1, #state.group do
			local member = state.group[i]
			expectedGroup[i] = {
				deck = member.deck,
				front = member.front,
				back = member.back,
				schedule = newSchedules[i],
				format = member.origin.format,
			}
		end
		local ok, err =
			verifyText(newText, requireTag, state.source, defaultDeck, state.prefix, expectedGroup, state.suffix, first)
		if not ok then
			fail(UNSAFE .. " (" .. tostring(err) .. ")")
		end
		return newText
	end

	return fail("Unknown Markdown edit operation: " .. tostring(op))
end

return {
	patch = patch,
}
