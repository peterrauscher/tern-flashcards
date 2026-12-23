-- Standalone pure Luau CLI assertions for obsidian origins and markdown.patch.
-- Run from the repository root: luau tests/markdown.luau

local obsidian = require("../obsidian")
local markdown = require("../markdown")

local parse = obsidian.parse
local patch = markdown.patch

local function assertEqual(actual, expected, label)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local function localDate(year, month, day, hour, min, sec)
	return os.time({
		year = year,
		month = month,
		day = day,
		hour = hour or 0,
		min = min or 0,
		sec = sec or 0,
	})
end

local function expectError(fn, label)
	local ok = pcall(fn)
	if ok then
		error(label .. ": expected an error", 2)
	end
end

local function join(lines)
	return table.concat(lines, "\n")
end

local function newSchedule()
	return { phase = "new", due = 0, interval = 0, ease = 250, step = 0, reps = 0, lapses = 0 }
end

local function reviewSchedule(due, interval, ease, reps, lapses)
	return {
		phase = "review",
		due = due,
		interval = interval,
		ease = ease,
		step = 0,
		reps = reps or 1,
		lapses = lapses or 0,
	}
end

local function hasOnlyCrlf(text)
	for i = 1, #text do
		if string.byte(text, i) == 10 and (i == 1 or string.byte(text, i - 1) ~= 13) then
			return false
		end
	end
	return true
end

-- Parser: defaultDeck only applies to untagged standalone files.
assertEqual(parse("Q::A", false, nil, "My Note")[1].deck, "My Note", "default deck fallback")
assertEqual(parse("#flashcards Q::A", false, nil, "My Note")[1].deck, "Default", "explicit root tag")
assertEqual(#parse("Q::A", true, nil, "My Note"), 0, "requireTag ignores default deck")

-- Parser: origins, spans, slots, counts, formats, and cloze text.
local originLines = {
	"#flashcards/Deck", -- 1
	"Q::A", -- 2
	"<!--SR:!2024-05-01,6,270-->", -- 3
	"", -- 4
	"Cat:::Animal", -- 5
	"<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->", -- 6
	"", -- 7
	"Line 1", -- 8
	"Line 2", -- 9
	"?", -- 10
	"Answer", -- 11
	"<!--SR:!2024-06-01,8,255-->", -- 12
	"", -- 13
	"The ==mito== is ==power==.", -- 14
	"<!--SR:!2024-07-01,2,251!2000-01-01,1,250-->", -- 15
}
local originText = join(originLines) .. "\n"
local originCards = parse(originText, true, "notes/Vault.md")
assertEqual(#originCards, 6, "origin card count")

local c1 = originCards[1].origin
assertEqual(c1.kind, "markdown", "origin kind")
assertEqual(c1.first, 2, "basic first")
assertEqual(c1.last, 3, "basic last")
assertEqual(c1.slot, 1, "basic slot")
assertEqual(c1.count, 1, "basic count")
assertEqual(c1.format, "single", "basic format")
assertEqual(originCards[1].origin.cloze, nil, "basic no cloze")

local c2 = originCards[2].origin
assertEqual(c2.first, 5, "reverse first")
assertEqual(c2.last, 6, "reverse last")
assertEqual(c2.slot, 1, "reverse slot 1")
assertEqual(c2.count, 2, "reverse count")
assertEqual(originCards[3].origin.slot, 2, "reverse slot 2")
assertEqual(originCards[3].origin.count, 2, "reverse count 2")

local c4 = originCards[4].origin
assertEqual(c4.first, 8, "multi first")
assertEqual(c4.last, 12, "multi last")
assertEqual(c4.format, "multi", "multi format")
assertEqual(c4.slot, 1, "multi slot")
assertEqual(c4.count, 1, "multi count")

local c5 = originCards[5].origin
assertEqual(c5.first, 14, "cloze first")
assertEqual(c5.last, 15, "cloze last")
assertEqual(c5.format, "cloze", "cloze format")
assertEqual(c5.slot, 1, "cloze slot 1")
assertEqual(c5.count, 2, "cloze count")
assertEqual(c5.cloze, "The ==mito== is ==power==.", "cloze raw text")
assertEqual(originCards[6].origin.slot, 2, "cloze slot 2")
assertEqual(parse("Q::A", false)[1].origin, nil, "no origin without source")

-- Parser: restores exact schedule from metadata only when it matches SR.
local reviewDue = localDate(2024, 5, 1)
local intraday = localDate(2024, 5, 1, 12, 30)
local exactText = join({
	"#flashcards/Deck",
	"Q::A",
	"<!--SR:!2024-05-01,6,270-->",
	"<!--tern-anki:v1!review," .. reviewDue .. ",6,270,0,3,2-->",
}) .. "\n"
local exactCard = parse(exactText, true, "note.md")[1]
assertEqual(exactCard.schedule.phase, "review", "meta phase")
assertEqual(exactCard.schedule.due, reviewDue, "meta due")
assertEqual(exactCard.schedule.interval, 6, "meta interval")
assertEqual(exactCard.schedule.ease, 270, "meta ease")
assertEqual(exactCard.schedule.reps, 3, "meta reps")
assertEqual(exactCard.schedule.lapses, 2, "meta lapses")
assertEqual(exactCard.origin.last, 4, "metadata included in span")

local changedSr = join({
	"#flashcards/Deck",
	"Q::A",
	"<!--SR:!2024-05-02,6,270-->",
	"<!--tern-anki:v1!review," .. reviewDue .. ",6,270,0,3,2-->",
}) .. "\n"
local changedCard = parse(changedSr, true, "note.md")[1]
assertEqual(changedCard.schedule.due, localDate(2024, 5, 2), "external SR date wins")
assertEqual(changedCard.schedule.reps, 1, "stale metadata ignored reps")
assertEqual(changedCard.schedule.lapses, 0, "stale metadata ignored lapses")

local learningText = join({
	"#flashcards/Deck",
	"Q::A",
	"<!--SR:!2024-05-01,1,250-->",
	"<!--tern-anki:v1!learning," .. intraday .. ",0,250,1,4,1-->",
}) .. "\n"
local learningCard = parse(learningText, true, "note.md")[1]
assertEqual(learningCard.schedule.phase, "learning", "learning phase restored")
assertEqual(learningCard.schedule.due, intraday, "learning intraday restored")
assertEqual(learningCard.schedule.interval, 0, "learning interval restored")
assertEqual(learningCard.schedule.step, 1, "learning step restored")
assertEqual(learningCard.schedule.reps, 4, "learning reps restored")
assertEqual(learningCard.schedule.lapses, 1, "learning lapses restored")

-- Edit single card with inline SR, preserving formatting and sibling text.
local inlineNote = "#flashcards/Deck\nReal::Card <!--SR:!2024-09-01,4,270-->\n\nKeep::Me"
local inlineCard = parse(inlineNote, true, "note.md")[1]
local editedInline = patch(inlineNote, "edit", inlineCard, {
	front = "New",
	back = "Text",
	deck = "Deck",
}, true)
assertEqual(editedInline, "#flashcards/Deck\nNew::Text <!--SR:!2024-09-01,4,270-->\n\nKeep::Me", "inline SR edit")
local editedInlineCard = parse(editedInline, true, "note.md")[1]
assertEqual(editedInlineCard.front, "New", "inline edit front")
assertEqual(editedInlineCard.back, "Text", "inline edit back")
assertEqual(editedInlineCard.schedule.due, localDate(2024, 9, 1), "inline edit schedule")

-- Edit reversed sibling (slot 2) swaps text and preserves both schedules.
local reverseNote = "#flashcards/Deck\nCat:::Animal\n<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->"
local reverseCards = parse(reverseNote, true, "note.md")
assertEqual(#reverseCards, 2, "reverse parse count")
local editedReverse = patch(reverseNote, "edit", reverseCards[2], {
	front = "WildAnimal",
	back = "Cat",
	deck = "Deck",
}, true)
assertEqual(
	editedReverse,
	"#flashcards/Deck\nCat:::WildAnimal\n<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->",
	"reversed slot 2 edit"
)
local reverseAfter = parse(editedReverse, true, "note.md")
assertEqual(reverseAfter[1].front, "Cat", "reverse first front")
assertEqual(reverseAfter[1].back, "WildAnimal", "reverse first back")
assertEqual(reverseAfter[2].front, "WildAnimal", "reverse second front")
assertEqual(reverseAfter[2].back, "Cat", "reverse second back")
assertEqual(reverseAfter[2].schedule.due, localDate(2024, 5, 3), "reverse sibling schedule")

-- Deck tag edits replace explicit tag when changed and preserve scoped tags.
local tagNote = "#flashcards/Deck\n#flashcards/Old Q::A\n\nProse here.\n"
local tagCard = parse(tagNote, true, "note.md")[1]
local retagged = patch(tagNote, "edit", tagCard, {
	front = "Q",
	back = "A",
	deck = "NewDeck",
}, true)
assertEqual(retagged, "#flashcards/Deck\n#flashcards/NewDeck Q::A\n\nProse here.\n", "deck tag rewrite")
local retaggedCard = parse(retagged, true, "note.md")[1]
assertEqual(retaggedCard.deck, "NewDeck", "new deck parsed")
assertEqual(retaggedCard.origin.first, 2, "scoped tag line preserved")

-- Standalone filename-derived decks may be edited without changing the deck.
local standaloneNote = "Q::A\n"
local standaloneCard = parse(standaloneNote, false, "note.md", "World History")[1]
assertEqual(standaloneCard.deck, "World History", "standalone inherited deck")
assertEqual(
	patch(standaloneNote, "edit", standaloneCard, {
		front = "Q",
		back = "B",
		deck = "World History",
	}, false, "World History"),
	"Q::B\n",
	"standalone edit keeps inherited deck"
)
expectError(function()
	patch(standaloneNote, "edit", standaloneCard, {
		front = "Q",
		back = "B",
		deck = "New Deck",
	}, false, "World History")
end, "standalone edit rejects invalid changed deck")
local standaloneRetagged = patch(standaloneNote, "edit", standaloneCard, {
	front = "Q",
	back = "B",
	deck = "Deck",
}, false, "World History")
assertEqual(standaloneRetagged, "#flashcards/Deck Q::B\n", "standalone edit explicit valid deck")

-- Multiline edit preserves following SR and unrelated cards.
local multiNote = join({
	"#flashcards/Deck",
	"Line 1",
	"Line 2",
	"?",
	"Answer 1",
	"<!--SR:!2024-06-01,8,255-->",
	"",
	"Next::Card",
}) .. "\n"
local multiCard = parse(multiNote, true, "note.md")[1]
local editedMulti = patch(multiNote, "edit", multiCard, {
	front = "New 1\nNew 2",
	back = "Answer",
	deck = "Deck",
}, true)
local multiAfter = parse(editedMulti, true, "note.md")
assertEqual(#multiAfter, 2, "multi edit count")
assertEqual(multiAfter[1].front, "New 1\nNew 2", "multi edit front")
assertEqual(multiAfter[1].back, "Answer", "multi edit back")
assertEqual(multiAfter[1].schedule.due, localDate(2024, 6, 1), "multi edit schedule")
assertEqual(multiAfter[2].front, "Next", "multi edit next card")
assert(string.find(editedMulti, "New 1\nNew 2\n?\nAnswer\n<!--SR:!2024-06-01,8,255-->", 1, true), "multi edit format")

-- Single-line edit with a multiline value converts to Obsidian multiline ?.
local singleToMultiNote = "#flashcards/Deck\nQ::A\n"
local singleCard = parse(singleToMultiNote, true, "note.md")[1]
local converted = patch(singleToMultiNote, "edit", singleCard, {
	front = "Q",
	back = "A1\nA2",
	deck = "Deck",
}, true)
assertEqual(converted, "#flashcards/Deck\nQ\n?\nA1\nA2\n", "single to multiline")
local convertedCard = parse(converted, true, "note.md")[1]
assertEqual(convertedCard.origin.format, "multi", "converted format")
assertEqual(convertedCard.back, "A1\nA2", "converted back")

-- Cloze edit preserves raw markers and sibling schedules, and can add a slot.
local clozeNote = join({
	"#flashcards/Deck",
	"The ==mito== is ==power==.",
	"<!--SR:!2024-08-01,2,251!2024-08-03,3,240-->",
}) .. "\n"
local clozeCard = parse(clozeNote, true, "note.md")[1]
local clozeEdit = patch(clozeNote, "edit", clozeCard, {
	cloze = "The {{mito}} is ==power==.",
	deck = "Deck",
}, true)
local clozeAfter = parse(clozeEdit, true, "note.md")
assertEqual(#clozeAfter, 2, "cloze edit count")
assertEqual(clozeAfter[1].back, "The mito is power.", "cloze edit rendered back")
assertEqual(clozeAfter[1].schedule.due, localDate(2024, 8, 1), "cloze slot 1 schedule")
assertEqual(clozeAfter[2].schedule.due, localDate(2024, 8, 3), "cloze slot 2 schedule")
assertEqual(clozeAfter[1].origin.cloze, "The {{mito}} is ==power==.", "cloze edit raw text")

local clozeGrow = patch(clozeNote, "edit", clozeCard, {
	cloze = "The ==mito== is ==power== and ==energy==.",
	deck = "Deck",
}, true)
local clozeGrowCards = parse(clozeGrow, true, "note.md")
assertEqual(#clozeGrowCards, 3, "cloze grow count")
assertEqual(clozeGrowCards[1].schedule.due, localDate(2024, 8, 1), "cloze grow slot 1")
assertEqual(clozeGrowCards[2].schedule.due, localDate(2024, 8, 3), "cloze grow slot 2")
assertEqual(clozeGrowCards[3].schedule.phase, "new", "cloze grow new slot")

-- Duplicate questions: edit and remove only the selected group.
local dupNote = "#flashcards/Deck\nDup::Q\n\nDup::Q\n"
local dupCards = parse(dupNote, true, "note.md")
assertEqual(#dupCards, 2, "duplicate count")
local dupEdit = patch(dupNote, "edit", dupCards[2], {
	front = "Unique",
	back = "Q",
	deck = "Deck",
}, true)
local dupAfter = parse(dupEdit, true, "note.md")
assertEqual(#dupAfter, 2, "duplicate edit count")
assertEqual(dupAfter[1].front, "Dup", "duplicate first untouched")
assertEqual(dupAfter[2].front, "Unique", "duplicate second edited")
local dupRemove = patch(dupEdit, "remove", dupAfter[1], {}, true)
local dupRemoved = parse(dupRemove, true, "note.md")
assertEqual(#dupRemoved, 1, "duplicate remove count")
assertEqual(dupRemoved[1].front, "Unique", "duplicate remove kept other")

-- Removing a shared note removes all siblings and preserves surrounding text.
local sharedNote =
	"Intro prose.\n\n#flashcards/Deck\nCat:::Animal\n<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->\n\nOutro::Card\n"
local sharedCard = parse(sharedNote, true, "note.md")[1]
local sharedRemoved = patch(sharedNote, "remove", sharedCard, {}, true)
local sharedAfter = parse(sharedRemoved, true, "note.md")
assertEqual(#sharedAfter, 1, "shared remove count")
assertEqual(sharedAfter[1].front, "Outro", "shared remove other card")
assert(string.find(sharedRemoved, "Intro prose.", 1, true), "shared remove prose")
assert(string.find(sharedRemoved, "Cat", 1, true) == nil, "shared remove first sibling")
assert(string.find(sharedRemoved, "Animal", 1, true) == nil, "shared remove second sibling")

-- Rate and undo write standard SR plus Tern metadata, preserve siblings, and
-- keep duplicate questions separate.
local rateNote = "#flashcards/Deck\nQ::A\n\nQ::A\n\nOther::Note\n"
local rateCards = parse(rateNote, true, "note.md")
assertEqual(#rateCards, 3, "rate parse count")
local targetSchedule = reviewSchedule(localDate(2024, 5, 1), 6, 270, 2, 1)
local rated = patch(rateNote, "rate", rateCards[2], targetSchedule, true)
local ratedCards = parse(rated, true, "note.md")
assertEqual(#ratedCards, 3, "rated count")
assertEqual(ratedCards[1].schedule.phase, "new", "rated first duplicate untouched")
assertEqual(ratedCards[2].schedule.phase, "review", "rated phase")
assertEqual(ratedCards[2].schedule.due, localDate(2024, 5, 1), "rated due")
assertEqual(ratedCards[2].schedule.interval, 6, "rated interval")
assertEqual(ratedCards[2].schedule.ease, 270, "rated ease")
assertEqual(ratedCards[2].schedule.reps, 2, "rated reps")
assertEqual(ratedCards[2].schedule.lapses, 1, "rated lapses")
assertEqual(ratedCards[3].front, "Other", "rated other note")
assert(string.find(rated, "<!--SR:!2024-05-01,6,270-->", 1, true), "rate SR line")
assert(string.find(rated, "<!--tern-anki:v1", 1, true), "rate metadata line")
assert(
	string.find(rated, "<!--tern-anki:v1!review," .. localDate(2024, 5, 1) .. ",6,270,0,2,1-->", 1, true),
	"rate metadata slot"
)

local undone = patch(rated, "undo", ratedCards[2], newSchedule(), true)
local undoneCards = parse(undone, true, "note.md")
assertEqual(undoneCards[2].schedule.phase, "new", "undo phase new")
assertEqual(undoneCards[2].schedule.due, 0, "undo due zero")
assertEqual(undoneCards[2].schedule.reps, 0, "undo reps zero")
assertEqual(undoneCards[2].schedule.lapses, 0, "undo lapses zero")
assert(string.find(undone, "tern-anki", 1, true) == nil, "undo clears metadata")
assertEqual(undone, rateNote, "undo restores initially unscheduled note")

local crlfUndoNote = "#flashcards/Deck\r\nWar ended::1783\r\n"
local crlfUndoCard = parse(crlfUndoNote, true, "note.md")[1]
local crlfUndoRated = patch(crlfUndoNote, "rate", crlfUndoCard, targetSchedule, true)
assertEqual(
	patch(crlfUndoRated, "undo", parse(crlfUndoRated, true, "note.md")[1], newSchedule(), true),
	crlfUndoNote,
	"undo restores CRLF note"
)

local bareUndoNote = "#flashcards/Deck\nWar ended::1783"
local bareUndoCard = parse(bareUndoNote, true, "note.md")[1]
local bareUndoRated = patch(bareUndoNote, "rate", bareUndoCard, targetSchedule, true)
assertEqual(
	patch(bareUndoRated, "undo", parse(bareUndoRated, true, "note.md")[1], newSchedule(), true),
	bareUndoNote,
	"undo restores note without final newline"
)

-- Rating reversed siblings preserves the other sibling's schedule and exact
-- learning state (intraday due, step/reps/lapses).
local siblingNote = "#flashcards/Deck\nCat:::Animal\n<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->"
local siblingCards = parse(siblingNote, true, "note.md")
local learning = {
	phase = "learning",
	due = intraday,
	interval = 0,
	ease = 250,
	step = 1,
	reps = 2,
	lapses = 0,
}
local ratedSibling = patch(siblingNote, "rate", siblingCards[1], learning, true)
local siblingAfter = parse(ratedSibling, true, "note.md")
assertEqual(#siblingAfter, 2, "sibling rate count")
assertEqual(siblingAfter[1].schedule.phase, "learning", "sibling learned phase")
assertEqual(siblingAfter[1].schedule.due, intraday, "sibling learned intraday")
assertEqual(siblingAfter[1].schedule.interval, 0, "sibling learned interval")
assertEqual(siblingAfter[1].schedule.step, 1, "sibling learned step")
assertEqual(siblingAfter[1].schedule.reps, 2, "sibling learned reps")
assertEqual(siblingAfter[2].schedule.due, localDate(2024, 5, 3), "sibling other due")
assertEqual(siblingAfter[2].schedule.interval, 8, "sibling other interval")
assertEqual(siblingAfter[2].schedule.ease, 260, "sibling other ease")

local undoOne = patch(ratedSibling, "undo", siblingAfter[1], newSchedule(), true)
local undoOneCards = parse(undoOne, true, "note.md")
assertEqual(undoOneCards[1].schedule.phase, "new", "sibling undo new")
assertEqual(undoOneCards[2].schedule.due, localDate(2024, 5, 3), "sibling undo keeps other")
assertEqual(
	undoOne,
	"#flashcards/Deck\nCat:::Animal\n<!--SR:!2000-01-01,1,250!2024-05-03,8,260-->",
	"sibling undo preserves schedule and spacing"
)

-- CRLF line endings are preserved across edit, rate, and add.
local crlfNote = "#flashcards/Deck\r\nQ::A\r\n\r\nOther::Card\r\n"
local crlfCard = parse(crlfNote, true, "note.md")[1]
local crlfEdit = patch(crlfNote, "edit", crlfCard, {
	front = "New",
	back = "Text",
	deck = "Deck",
}, true)
assertEqual(crlfEdit, "#flashcards/Deck\r\nNew::Text\r\n\r\nOther::Card\r\n", "crlf edit")
assert(hasOnlyCrlf(crlfEdit), "crlf edit endings")
local crlfRated = patch(crlfNote, "rate", crlfCard, learning, true)
assert(hasOnlyCrlf(crlfRated), "crlf rate endings")
local crlfAdded = patch(crlfNote, "add", nil, {
	front = "Added",
	back = "Card",
	deck = "Deck",
}, true)
assert(hasOnlyCrlf(crlfAdded), "crlf add endings")
local crlfAddedCards = parse(crlfAdded, true, "note.md")
assertEqual(#crlfAddedCards, 3, "crlf add count")
assertEqual(crlfAddedCards[3].deck, "Deck", "crlf add deck")

-- Add: explicit deck tag, default deck tag, multiline fallback, empty file.
local addBase = "#flashcards/Deck\nExisting::Card\n"
local added = patch(addBase, "add", nil, {
	front = "New",
	back = "Answer",
	deck = "Added",
}, true)
assertEqual(added, "#flashcards/Deck\nExisting::Card\n\n#flashcards/Added New::Answer\n", "add explicit tag")
local addedCards = parse(added, true, "note.md")
assertEqual(#addedCards, 2, "add count")
assertEqual(addedCards[2].deck, "Added", "add deck")
assertEqual(addedCards[2].front, "New", "add front")
assertEqual(addedCards[2].back, "Answer", "add back")

local addedEmpty = patch("", "add", nil, {
	front = "Q",
	back = "A",
	deck = "Default",
}, false)
assertEqual(addedEmpty, "#flashcards Q::A\n", "add empty file root deck")
local addedEmptyCard = parse(addedEmpty, false)[1]
assertEqual(addedEmptyCard.deck, "Default", "add root deck")

local addedMulti = patch("A::B", "add", nil, {
	front = "Q1\nQ2",
	back = "A1\nA2",
	deck = "Deck",
}, false)
local addedMultiCards = parse(addedMulti, false)
assertEqual(#addedMultiCards, 2, "add multiline count")
assertEqual(addedMultiCards[2].front, "Q1\nQ2", "add multiline front")
assertEqual(addedMultiCards[2].back, "A1\nA2", "add multiline back")
assertEqual(addedMultiCards[2].deck, "Deck", "add multiline deck")
assertEqual(addedMultiCards[1].front, "A", "add multiline keeps existing")

-- Unsafe inputs and stale cards are refused.
expectError(function()
	patch(inlineNote, "bogus", inlineCard, {}, true)
end, "unknown operation")
expectError(function()
	patch(inlineNote, "edit", { front = "A", back = "B", deck = "Deck" }, {}, true)
end, "edit without card")
local staleCard = parse(inlineNote, true, "note.md")[1]
staleCard.front = "NotTheCurrentFront"
expectError(function()
	patch(inlineNote, "edit", staleCard, { front = "X", back = "Y", deck = "Deck" }, true)
end, "stale card edit")
expectError(function()
	patch(inlineNote, "rate", staleCard, newSchedule(), true)
end, "stale card rate")
expectError(function()
	patch(inlineNote, "edit", inlineCard, { front = "A", back = "B", deck = "Bad Deck" }, true)
end, "invalid deck spacing")
expectError(function()
	patch(inlineNote, "edit", inlineCard, { front = "A", back = "B", deck = "Bad#" }, true)
end, "invalid deck hash")
expectError(function()
	patch(inlineNote, "add", nil, { front = "A", back = "B", deck = "Bad Deck" }, true)
end, "invalid add deck")
expectError(function()
	patch(inlineNote, "add", nil, { front = "", back = "B", deck = "Deck" }, true)
end, "empty add front")
expectError(function()
	patch(inlineNote, "rate", inlineCard, { phase = "review" }, true)
end, "incomplete schedule")
expectError(function()
	patch(inlineNote, "edit", inlineCard, { front = "A::B", back = "B", deck = "Deck" }, true)
end, "ambiguous separator in front")
expectError(function()
	local clozeAsBasic = parse(originText, true, "note.md")[5]
	patch(originText, "edit", clozeAsBasic, { front = "A", back = "B", deck = "Deck" }, true)
end, "basic edit on cloze")
expectError(function()
	patch(originText, "edit", originCards[1], { cloze = "Q ==A==", deck = "Deck" }, true)
end, "cloze edit on basic")

-- A card whose parser span swallowed an HTML comment cannot be rewritten safely.
local skippedCommentNote = join({
	"#flashcards/Deck",
	"Question",
	"?",
	"Answer",
	"<!-- hidden -->",
	"More answer",
}) .. "\n"
local skippedCard = parse(skippedCommentNote, true, "note.md")[1]
assertEqual(skippedCard.back, "Answer\nMore answer", "skipped comment parsed")
expectError(function()
	patch(skippedCommentNote, "edit", skippedCard, {
		front = "Question",
		back = "Answer\nMore answer",
		deck = "Deck",
	}, true)
end, "refuse span with skipped comment")
expectError(function()
	patch(skippedCommentNote, "remove", skippedCard, {}, true)
end, "refuse remove span with skipped comment")
expectError(function()
	patch(skippedCommentNote, "rate", skippedCard, learning, true)
end, "refuse rate span with skipped comment")

print("markdown tests passed")
