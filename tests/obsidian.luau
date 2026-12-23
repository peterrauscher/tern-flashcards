-- Standalone Luau CLI assertions for obsidian.luau.
-- Run from the repository root: luau tests/obsidian.luau

local parse = require("../obsidian").parse

local function assertEqual(actual, expected, label)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local function localDate(year, month, day)
	return os.time({
		year = year,
		month = month,
		day = day,
		hour = 0,
		min = 0,
		sec = 0,
	})
end

local function assertNew(card, label)
	local s = card.schedule
	assertEqual(s.phase, "new", label .. ".phase")
	assertEqual(s.due, 0, label .. ".due")
	assertEqual(s.interval, 0, label .. ".interval")
	assertEqual(s.ease, 250, label .. ".ease")
	assertEqual(s.step, 0, label .. ".step")
	assertEqual(s.reps, 0, label .. ".reps")
	assertEqual(s.lapses, 0, label .. ".lapses")
end

local function assertReview(card, due, interval, ease, label)
	local s = card.schedule
	assertEqual(s.phase, "review", label .. ".phase")
	assertEqual(s.due, due, label .. ".due")
	assertEqual(s.interval, interval, label .. ".interval")
	assertEqual(s.ease, ease, label .. ".ease")
	assertEqual(s.step, 0, label .. ".step")
	assertEqual(s.reps, 1, label .. ".reps")
	assertEqual(s.lapses, 0, label .. ".lapses")
end

-- Untagged input is allowed for pasted/direct files and falls back to Default.
local plain = parse("Plain::Card", false)
assertEqual(#plain, 1, "plain count")
assertEqual(plain[1].deck, "Default", "plain deck")
assertEqual(plain[1].front, "Plain", "plain front")
assertEqual(plain[1].back, "Card", "plain back")
assertNew(plain[1], "plain")

assertEqual(#parse("Plain::Card", true), 0, "untagged rejected when required")
local tagged = parse("#flashcards\nTagged::Card", true)
assertEqual(#tagged, 1, "root tag accepted")
assertEqual(tagged[1].deck, "Default", "root tag deck")

-- False and malformed tags never scope decks.
local falseTags = [[
#flashcardsx
#flashcard
#notflashcards/Deck
#flashcards/
#flashcard/Deck
#flashcards-foo
Q::A
]]
assertEqual(#parse(falseTags, true), 0, "false tags rejected when required")
local falseAllowed = parse(falseTags, false)
assertEqual(#falseAllowed, 1, "false tags allowed count")
assertEqual(falseAllowed[1].deck, "Default", "false tags deck")

-- Frontmatter tags: block list and inline list, first flashcard tag wins.
local frontmatterBlock = parse(
	[[
---
tags:
  - "#flashcards/Science/Astronomy"
  - extra
sr-due: 2024-01-01
sr-interval: 9
sr-ease: 230
---
Planet::Mars
]],
	false
)
assertEqual(#frontmatterBlock, 1, "frontmatter block count")
assertEqual(frontmatterBlock[1].deck, "Science/Astronomy", "frontmatter block deck")
assertEqual(frontmatterBlock[1].front, "Planet", "frontmatter metadata not a card")
assertNew(frontmatterBlock[1], "frontmatter block schedule")

local frontmatterInline = parse(
	[[
---
tags: [extra, flashcards/Biology, "#flashcards/Other"]
---
Cell::Nucleus
]],
	true
)
assertEqual(#frontmatterInline, 1, "frontmatter inline count")
assertEqual(frontmatterInline[1].deck, "Biology", "frontmatter inline first tag")

local frontmatterRoot = parse("---\ntags: [flashcards]\n---\nQ::A", true)
assertEqual(frontmatterRoot[1].deck, "Default", "frontmatter root tag")

-- Card-specific tags override and are stripped; they do not change scope.
local override = parse(
	[[
---
tags: [flashcards/Base]
---
#flashcards/DeckB Q2::A2
Q1::A1
]],
	false
)
assertEqual(#override, 2, "override count")
assertEqual(override[1].deck, "DeckB", "card-specific deck")
assertEqual(override[1].front, "Q2", "card-specific tag stripped")
assertEqual(override[2].deck, "Base", "card-specific tag not sticky")

-- Scoped tags apply to all subsequent cards until the next scoped tag.
local scoped = parse(
	[[
#flashcards/DeckA
Q1::A1

#flashcards/DeckB Q2::A2
Q3::A3

#flashcards/DeckC
Q4::A4
]],
	true
)
assertEqual(#scoped, 4, "scoped count")
assertEqual(scoped[1].deck, "DeckA", "scoped deck A")
assertEqual(scoped[2].deck, "DeckB", "scoped card-specific B")
assertEqual(scoped[2].front, "Q2", "scoped card-specific stripped")
assertEqual(scoped[3].deck, "DeckA", "card-specific does not leak")
assertEqual(scoped[4].deck, "DeckC", "scoped deck C")

local scopedOverrideFrontmatter = parse(
	[[
---
tags: [flashcards/Base]
---
#flashcards/Scoped
Q::A
]],
	false
)
assertEqual(scopedOverrideFrontmatter[1].deck, "Scoped", "scoped overrides frontmatter")

-- A single standalone tag at the end still acts as the file-wide fallback.
local lateTag = parse("Q1::A1\n\nQ2::A2\n\n#flashcards/OnlyDeck", true)
assertEqual(#lateTag, 2, "late single tag fallback")
assertEqual(lateTag[1].deck, "OnlyDeck", "late tag first card")
assertEqual(lateTag[2].deck, "OnlyDeck", "late tag second card")

local lateTwoTags = parse("Q::A\n\n#flashcards/One\n#flashcards/Two", true)
assertEqual(#lateTwoTags, 0, "multiple late tags do not become a fallback")

-- Single-line basic, reversed, and sibling schedule alignment.
local bidirectional = parse(
	[[
#flashcards/Bidirectional
Capital of France::Paris
<!--SR:!2024-05-01,6,270-->

Cat:::Animal
<!--SR:!2024-05-02,3,240!2024-05-03,8,260-->

Placeholder:::Sibling
<!--SR:!2000-01-01,1,250!2024-05-04,4,265-->

Missing:::Sibling
<!--SR:!2024-05-05,5,255-->
]],
	true
)
assertEqual(#bidirectional, 7, "bidirectional count")
assertEqual(bidirectional[1].front, "Capital of France", "basic front")
assertEqual(bidirectional[1].back, "Paris", "basic back")
assertEqual(bidirectional[1].deck, "Bidirectional", "basic deck")
assertReview(bidirectional[1], localDate(2024, 5, 1), 6, 270, "basic review")

assertEqual(bidirectional[2].front, "Cat", "reversed first front")
assertEqual(bidirectional[2].back, "Animal", "reversed first back")
assertReview(bidirectional[2], localDate(2024, 5, 2), 3, 240, "reversed first review")
assertEqual(bidirectional[3].front, "Animal", "reversed second front")
assertEqual(bidirectional[3].back, "Cat", "reversed second back")
assertReview(bidirectional[3], localDate(2024, 5, 3), 8, 260, "reversed second review")

assertEqual(bidirectional[4].front, "Placeholder", "placeholder first front")
assertNew(bidirectional[4], "placeholder first new")
assertEqual(bidirectional[5].front, "Sibling", "placeholder second front")
assertReview(bidirectional[5], localDate(2024, 5, 4), 4, 265, "placeholder second review")

assertReview(bidirectional[6], localDate(2024, 5, 5), 5, 255, "missing sibling first review")
assertEqual(bidirectional[7].front, "Sibling", "missing sibling reverse front")
assertNew(bidirectional[7], "missing sibling second new")

-- Multiline basic/reversed, scoped tags without blank lines, and code fences inside answers.
local multiline = parse(
	[[
#flashcards/Multi
Line 1
Line 2
?
Answer 1
Answer 2
<!--SR:!2024-06-01,8,255-->

Question A
??
Answer B
<!--SR:!2024-06-02,2,230!2024-06-03,9,280-->

Code question
?
```
line one

line two
```
<!--SR:!2024-07-01,5,250-->
]],
	true
)
assertEqual(#multiline, 4, "multiline count")
assertEqual(multiline[1].deck, "Multi", "multiline scoped deck")
assertEqual(multiline[1].front, "Line 1\nLine 2", "multiline front")
assertEqual(multiline[1].back, "Answer 1\nAnswer 2", "multiline back")
assertReview(multiline[1], localDate(2024, 6, 1), 8, 255, "multiline review")

assertEqual(multiline[2].front, "Question A", "multiline reversed first front")
assertEqual(multiline[2].back, "Answer B", "multiline reversed first back")
assertReview(multiline[2], localDate(2024, 6, 2), 2, 230, "multiline reversed first")
assertEqual(multiline[3].front, "Answer B", "multiline reversed second front")
assertEqual(multiline[3].back, "Question A", "multiline reversed second back")
assertReview(multiline[3], localDate(2024, 6, 3), 9, 280, "multiline reversed second")

assertEqual(multiline[4].front, "Code question", "code card front")
assertEqual(multiline[4].back, "```\nline one\n\nline two\n```", "code card back")
assertReview(multiline[4], localDate(2024, 7, 1), 5, 250, "code card review")

-- Cloze deletions for both ==text== and {{text}}, including sibling schedules.
local cloze = parse(
	[[
#flashcards/Cloze
The ==mitochondria== is the {{powerhouse}} of the cell.
<!--SR:!2024-08-01,2,251!2000-01-01,1,250-->

Line A ==one==
Line B ==two==
<!--SR:!2024-08-03,3,240-->

Literal `==not a cloze==` and ==real== inline marker
<!--SR:!2024-08-04,4,230-->
]],
	true
)
assertEqual(#cloze, 5, "cloze count")
assertEqual(cloze[1].deck, "Cloze", "cloze deck")
assertEqual(cloze[1].front, "The [...] is the powerhouse of the cell.", "cloze first front")
assertEqual(cloze[1].back, "The mitochondria is the powerhouse of the cell.", "cloze first back")
assertReview(cloze[1], localDate(2024, 8, 1), 2, 251, "cloze first review")
assertEqual(cloze[2].front, "The mitochondria is the [...] of the cell.", "cloze second front")
assertEqual(cloze[2].back, "The mitochondria is the powerhouse of the cell.", "cloze second back")
assertNew(cloze[2], "cloze second new")

assertEqual(cloze[3].front, "Line A [...]\nLine B two", "multiline cloze front")
assertEqual(cloze[3].back, "Line A one\nLine B two", "multiline cloze back")
assertReview(cloze[3], localDate(2024, 8, 3), 3, 240, "multiline cloze review")
assertEqual(cloze[4].front, "Line A one\nLine B [...]", "multiline cloze sibling front")
assertNew(cloze[4], "multiline cloze sibling new")

assertEqual(cloze[5].front, "Literal `==not a cloze==` and [...] inline marker", "inline code cloze front")
assertEqual(cloze[5].back, "Literal `==not a cloze==` and real inline marker", "inline code cloze back")
assertReview(cloze[5], localDate(2024, 8, 4), 4, 230, "inline code cloze review")

-- HTML comments, inline code, and fenced code are excluded, including fake tags.
local excluded = parse(
	[[
#flashcards/Real
<!-- Hidden::Card -->
<!--
Hidden::Multi
-->
`Inline::Card`

```markdown
Fenced::Card
#flashcards/Fake
```

`#flashcards/InlineFake` InlineTag::Card
Real::Card <!--SR:!2024-09-01,4,270-->
]],
	true
)
assertEqual(#excluded, 2, "excluded count")
assertEqual(excluded[1].deck, "Real", "inline fake tag did not scope")
assertEqual(excluded[1].front, "`#flashcards/InlineFake` InlineTag", "inline fake tag front")
assertEqual(excluded[1].back, "Card", "inline fake tag back")
assertEqual(excluded[2].deck, "Real", "fenced fake tag did not scope")
assertEqual(excluded[2].front, "Real", "real card front")
assertEqual(excluded[2].back, "Card", "real card back")
assertReview(excluded[2], localDate(2024, 9, 1), 4, 270, "real card review")

-- Inline/following metadata, legacy comments, FSRS slots, and metadata removal.
local meta = parse(
	[[
#flashcards/Meta
Inline::Card <!--SR:!2024-09-01,4,270-->
Following::Card
<!--SR:!2024-09-02,5,260-->
Legacy::Card
<!--SR:2024-09-03,6,270-->
FSRS::Card
<!--SR:!fsrs,2023-09-06T00:10:00.000Z,0,0.4,5.5,1,1,0,1,2023-09-06T00:00:00.000Z-->
FSRSOne:::FSRSTwo
<!--SR:!fsrs,2023-09-06T00:10:00.000Z,0,0.4,5.5,1,1,0,1,2023-09-06T00:00:00.000Z!2024-09-05,7,280-->
]],
	true
)
assertEqual(#meta, 6, "metadata count")
assertEqual(meta[1].front, "Inline", "inline metadata front")
assertEqual(meta[1].back, "Card", "inline metadata back")
assertReview(meta[1], localDate(2024, 9, 1), 4, 270, "inline metadata schedule")
assertEqual(meta[2].front, "Following", "following metadata front")
assertReview(meta[2], localDate(2024, 9, 2), 5, 260, "following metadata schedule")
assertEqual(meta[3].front, "Legacy", "legacy metadata front")
assertReview(meta[3], localDate(2024, 9, 3), 6, 270, "legacy metadata schedule")
assertEqual(meta[4].front, "FSRS", "fsrs metadata front")
assertReview(meta[4], localDate(2023, 9, 6), 1, 250, "fsrs due preserved")
assertEqual(meta[5].front, "FSRSOne", "fsrs sibling front")
assertReview(meta[5], localDate(2023, 9, 6), 1, 250, "fsrs sibling slot")
assertEqual(meta[6].front, "FSRSTwo", "sm2 sibling front")
assertReview(meta[6], localDate(2024, 9, 5), 7, 280, "sm2 sibling after fsrs")

-- Source propagation, independent schedules, and determinism.
local sourced = parse("#flashcards/Deck\nQ:::A\n<!--SR:!2024-01-01,2,250!2024-01-02,3,250-->", true, "notes/Test.md")
assertEqual(#sourced, 2, "sourced count")
assertEqual(sourced[1].source, "notes/Test.md", "source set")
assertEqual(sourced[2].source, "notes/Test.md", "source sibling set")
assert(sourced[1].schedule ~= sourced[2].schedule, "sibling schedules are independent")

local unsourced = parse("Q::A", false)
assertEqual(unsourced[1].source, nil, "source omitted when absent")

local repeatA = parse("#flashcards/Deck\nQ::A\n<!--SR:!2024-01-01,2,250-->", true)
local repeatB = parse("#flashcards/Deck\nQ::A\n<!--SR:!2024-01-01,2,250-->", true)
assertEqual(#repeatA, #repeatB, "deterministic count")
assertEqual(repeatA[1].front, repeatB[1].front, "deterministic front")
assertEqual(repeatA[1].schedule.due, repeatB[1].schedule.due, "deterministic due")
assertEqual(repeatA[1].schedule.interval, repeatB[1].schedule.interval, "deterministic interval")
assertEqual(repeatA[1].schedule.ease, repeatB[1].schedule.ease, "deterministic ease")

print("obsidian tests passed")
