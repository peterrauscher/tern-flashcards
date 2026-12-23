-- Standalone Luau CLI assertions for scheduler.luau.
-- Run: TZ=UTC luau tests/scheduler.luau
-- Tern's os.time(table) interprets local dates; stock Luau always uses UTC.

local scheduler = require("../scheduler")

local function localDate(year, month, day, hour, minute, second)
	return os.time({
		year = year,
		month = month,
		day = day,
		hour = hour or 0,
		min = minute or 0,
		sec = second or 0,
	})
end

local function expectedDue(now, days)
	local t = os.date("*t", now)
	return os.time({
		year = t.year,
		month = t.month,
		day = t.day + days,
		hour = 0,
		min = 0,
		sec = 0,
	})
end

local function assertEqual(actual, expected, label)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local FIELDS = { "phase", "due", "interval", "ease", "step", "reps", "lapses" }

local function assertSchedule(actual, expected, label)
	for _, field in ipairs(FIELDS) do
		assertEqual(actual[field], expected[field], label .. "." .. field)
	end
end

local function reviewCard(interval, ease, due, reps, lapses)
	local s = scheduler.new()
	s.phase = "review"
	s.interval = interval
	s.ease = ease or 250
	s.due = due
	s.reps = reps or 5
	s.lapses = lapses or 2
	return s
end

-- Fixed calendar dates in the test process's UTC timezone.
local NOW = localDate(2026, 3, 15, 12, 0, 0)
local MIDNIGHT_TODAY = localDate(2026, 3, 15, 0, 0, 0)
local TOMORROW = localDate(2026, 3, 16, 0, 0, 0)

-- New schedule shape.
assertSchedule(scheduler.new(), {
	phase = "new",
	due = 0,
	interval = 0,
	ease = 250,
	step = 0,
	reps = 0,
	lapses = 0,
}, "new")

-- New card ratings: Again 1m, Hard 5m30s, Good 10m, Easy 4d.
local fresh = scheduler.new()

local newAgain = scheduler.rate(fresh, 1, NOW)
assertSchedule(newAgain, {
	phase = "learning",
	due = NOW + 60,
	interval = 0,
	ease = 250,
	step = 0,
	reps = 1,
	lapses = 0,
}, "new.again")
assertEqual(scheduler.interval(newAgain, NOW), "1m", "new.again interval")

local newHard = scheduler.rate(fresh, 2, NOW)
assertSchedule(newHard, {
	phase = "learning",
	due = NOW + 330,
	interval = 0,
	ease = 250,
	step = 0,
	reps = 1,
	lapses = 0,
}, "new.hard")
assertEqual(scheduler.interval(newHard, NOW), "5m30s", "new.hard interval")

local newGood = scheduler.rate(fresh, 3, NOW)
assertSchedule(newGood, {
	phase = "learning",
	due = NOW + 600,
	interval = 0,
	ease = 250,
	step = 1,
	reps = 1,
	lapses = 0,
}, "new.good")
assertEqual(scheduler.interval(newGood, NOW), "10m", "new.good interval")

local newEasy = scheduler.rate(fresh, 4, NOW)
assertSchedule(newEasy, {
	phase = "review",
	due = localDate(2026, 3, 19, 0, 0, 0),
	interval = 4,
	ease = 250,
	step = 0,
	reps = 1,
	lapses = 0,
}, "new.easy")
assertEqual(scheduler.interval(newEasy, NOW), "4d", "new.easy interval")

-- Original schedule is never mutated.
assertSchedule(fresh, scheduler.new(), "new unchanged")

-- Learning step behavior.
local afterAgain = scheduler.rate(newGood, 1, NOW + 600)
assertSchedule(afterAgain, {
	phase = "learning",
	due = NOW + 600 + 60,
	interval = 0,
	ease = 250,
	step = 0,
	reps = 2,
	lapses = 0,
}, "learning.again")

local afterHardOnLast = scheduler.rate(newGood, 2, NOW + 600)
assertSchedule(afterHardOnLast, {
	phase = "learning",
	due = NOW + 600 + 600,
	interval = 0,
	ease = 250,
	step = 1,
	reps = 2,
	lapses = 0,
}, "learning.hard.last")

local afterHardOnFirst = scheduler.rate(newAgain, 2, NOW + 60)
assertSchedule(afterHardOnFirst, {
	phase = "learning",
	due = NOW + 60 + 330,
	interval = 0,
	ease = 250,
	step = 0,
	reps = 2,
	lapses = 0,
}, "learning.hard.first")

local afterGoodFromFirst = scheduler.rate(newAgain, 3, NOW + 60)
assertSchedule(afterGoodFromFirst, {
	phase = "learning",
	due = NOW + 60 + 600,
	interval = 0,
	ease = 250,
	step = 1,
	reps = 2,
	lapses = 0,
}, "learning.good.first")

-- Good on the final learning step graduates to 1 day.
local graduated = scheduler.rate(newGood, 3, NOW + 600)
assertSchedule(graduated, {
	phase = "review",
	due = TOMORROW,
	interval = 1,
	ease = 250,
	step = 0,
	reps = 2,
	lapses = 0,
}, "learning.graduate")
assertEqual(scheduler.interval(graduated, NOW + 600), "1d", "graduated interval")

-- Easy graduates immediately from any learning step.
local easyFromLearning = scheduler.rate(newGood, 4, NOW + 600)
assertSchedule(easyFromLearning, {
	phase = "review",
	due = localDate(2026, 3, 19, 0, 0, 0),
	interval = 4,
	ease = 250,
	step = 0,
	reps = 2,
	lapses = 0,
}, "learning.easy")

-- Graduation at 23:40 is due at the next local midnight, not 24 hours later.
local lateNow = localDate(2026, 3, 15, 23, 30, 0)
local lateLearning = scheduler.rate(fresh, 3, lateNow)
local lateGraduated = scheduler.rate(lateLearning, 3, lateNow + 600)
assertEqual(lateGraduated.due, TOMORROW, "late graduation due midnight")

-- Review card intervals (10-day card, not overdue, ease 250%).
local tenDay = reviewCard(10, 250, MIDNIGHT_TODAY)

local reviewHard = scheduler.rate(tenDay, 2, NOW)
assertSchedule(reviewHard, {
	phase = "review",
	due = expectedDue(NOW, 12),
	interval = 12,
	ease = 235,
	step = 0,
	reps = 6,
	lapses = 2,
}, "review.hard")
assertEqual(scheduler.interval(reviewHard, NOW), "12d", "review.hard interval")

local reviewGood = scheduler.rate(tenDay, 3, NOW)
assertSchedule(reviewGood, {
	phase = "review",
	due = expectedDue(NOW, 25),
	interval = 25,
	ease = 250,
	step = 0,
	reps = 6,
	lapses = 2,
}, "review.good")
assertEqual(scheduler.interval(reviewGood, NOW), "25d", "review.good interval")

local reviewEasy = scheduler.rate(tenDay, 4, NOW)
assertSchedule(reviewEasy, {
	phase = "review",
	due = expectedDue(NOW, 33),
	interval = 33,
	ease = 265,
	step = 0,
	reps = 6,
	lapses = 2,
}, "review.easy")
assertEqual(scheduler.interval(reviewEasy, NOW), "33d", "review.easy interval")

-- Hard/Good/Easy are strictly increasing even from a 1-day card.
local oneDay = reviewCard(1, 250, MIDNIGHT_TODAY)
assertEqual(scheduler.rate(oneDay, 2, NOW).interval, 2, "1d hard")
assertEqual(scheduler.rate(oneDay, 3, NOW).interval, 3, "1d good")
assertEqual(scheduler.rate(oneDay, 4, NOW).interval, 4, "1d easy")

-- Low ease still respects the minimum spacing and ease floor.
local lowEase = reviewCard(1, 130, MIDNIGHT_TODAY)
local lowHard = scheduler.rate(lowEase, 2, NOW)
assertEqual(lowHard.interval, 2, "low ease hard interval")
assertEqual(lowHard.ease, 130, "low ease hard ease")
local lowGood = scheduler.rate(lowEase, 3, NOW)
assertEqual(lowGood.interval, 3, "low ease good interval")
assertEqual(lowGood.ease, 130, "low ease good ease")
local lowEasy = scheduler.rate(lowEase, 4, NOW)
assertEqual(lowEasy.interval, 4, "low ease easy interval")
assertEqual(lowEasy.ease, 145, "low ease easy ease")

-- Overdue review: 5-day interval answered 20 days late.
local overdueDue = localDate(2026, 2, 23, 0, 0, 0)
local overdue = reviewCard(5, 250, overdueDue)

local overdueHard = scheduler.rate(overdue, 2, NOW)
assertEqual(overdueHard.interval, 6, "overdue hard interval")
assertEqual(overdueHard.ease, 235, "overdue hard ease")

local overdueGood = scheduler.rate(overdue, 3, NOW)
assertEqual(overdueGood.interval, 38, "overdue good interval")
assertEqual(overdueGood.ease, 250, "overdue good ease")

local overdueEasy = scheduler.rate(overdue, 4, NOW)
assertEqual(overdueEasy.interval, 81, "overdue easy interval")
assertEqual(overdueEasy.ease, 265, "overdue easy ease")
assertEqual(overdueEasy.due, expectedDue(NOW, 81), "overdue easy due")

-- Ease floor on review failure/hard.
local ease140 = reviewCard(10, 140, MIDNIGHT_TODAY)
local againFrom140 = scheduler.rate(ease140, 1, NOW)
assertEqual(againFrom140.ease, 130, "again ease floor 140")
assertEqual(scheduler.rate(reviewCard(10, 130, MIDNIGHT_TODAY), 1, NOW).ease, 130, "again ease floor 130")
assertEqual(scheduler.rate(ease140, 2, NOW).ease, 130, "hard ease floor 140")
assertEqual(scheduler.rate(reviewCard(10, 130, MIDNIGHT_TODAY), 2, NOW).ease, 130, "hard ease floor 130")
assertEqual(scheduler.rate(ease140, 3, NOW).ease, 140, "good keeps ease")
assertEqual(scheduler.rate(ease140, 4, NOW).ease, 155, "easy raises ease")

-- Review Again enters relearning, decrements ease, counts a lapse, resets
-- the post-relearning interval to 1 day, and schedules the 10m step.
local lapsed = scheduler.rate(tenDay, 1, NOW)
assertSchedule(lapsed, {
	phase = "relearning",
	due = NOW + 600,
	interval = 1,
	ease = 230,
	step = 0,
	reps = 6,
	lapses = 3,
}, "review.again")
assertEqual(scheduler.interval(lapsed, NOW), "10m", "relearning interval")
assertEqual(scheduler.dueLabel(lapsed, NOW), "in 10m", "relearning due label")

-- Relearning Again/Hard repeat the single step without extra lapses or ease loss.
local relearnAgain = scheduler.rate(lapsed, 1, NOW + 600)
assertSchedule(relearnAgain, {
	phase = "relearning",
	due = NOW + 600 + 600,
	interval = 1,
	ease = 230,
	step = 0,
	reps = 7,
	lapses = 3,
}, "relearning.again")

local relearnHard = scheduler.rate(lapsed, 2, NOW + 600)
assertSchedule(relearnHard, {
	phase = "relearning",
	due = NOW + 600 + 900,
	interval = 1,
	ease = 230,
	step = 0,
	reps = 7,
	lapses = 3,
}, "relearning.hard")
assertEqual(scheduler.interval(relearnHard, NOW + 600), "15m", "relearning hard interval")

-- Relearning Good returns to review at the 1-day minimum interval.
local relearnGood = scheduler.rate(lapsed, 3, NOW + 600)
assertSchedule(relearnGood, {
	phase = "review",
	due = TOMORROW,
	interval = 1,
	ease = 230,
	step = 0,
	reps = 7,
	lapses = 3,
}, "relearning.good")
assertEqual(scheduler.interval(relearnGood, NOW + 600), "1d", "relearning good interval")

-- Relearning Easy returns one day longer than the post-relearning interval.
local relearnEasy = scheduler.rate(lapsed, 4, NOW + 600)
assertSchedule(relearnEasy, {
	phase = "review",
	due = localDate(2026, 3, 17, 0, 0, 0),
	interval = 2,
	ease = 230,
	step = 0,
	reps = 7,
	lapses = 3,
}, "relearning.easy")
assertEqual(scheduler.interval(relearnEasy, NOW + 600), "2d", "relearning easy interval")

-- Maximum interval cap applies to Hard, Good, and Easy, even when overdue.
local huge = reviewCard(40000, 250, localDate(2025, 1, 1, 0, 0, 0))
for grade = 2, 4 do
	local capped = scheduler.rate(huge, grade, NOW)
	assertEqual(capped.interval, 36500, "cap grade " .. grade)
	assertEqual(capped.due, expectedDue(NOW, 36500), "cap due grade " .. grade)
	assertEqual(scheduler.interval(capped, NOW), "36500d", "cap interval string grade " .. grade)
end

-- dueLabel cases.
assertEqual(scheduler.dueLabel(scheduler.new(), NOW), "New", "due label new")
assertEqual(scheduler.dueLabel(reviewCard(10, 250, MIDNIGHT_TODAY), NOW), "Due", "due label due today")
assertEqual(scheduler.dueLabel(reviewCard(10, 250, localDate(2026, 3, 14, 0, 0, 0)), NOW), "Due", "due label overdue")
assertEqual(scheduler.dueLabel(reviewCard(10, 250, TOMORROW), NOW), os.date("%b %d", TOMORROW), "due label future date")
local nextYear = localDate(2027, 1, 5, 0, 0, 0)
assertEqual(
	scheduler.dueLabel(reviewCard(10, 250, nextYear), NOW),
	os.date("%b %d, %Y", nextYear),
	"due label future date other year"
)
assertEqual(scheduler.dueLabel(newAgain, NOW), "in 1m", "due label learning")
assertEqual(scheduler.dueLabel(newHard, NOW), "in 5m30s", "due label hard learning")
assertEqual(
	scheduler.dueLabel(
		{ phase = "learning", due = NOW - 1, interval = 0, ease = 250, step = 0, reps = 0, lapses = 0 },
		NOW
	),
	"Due",
	"due label past learning"
)
assertEqual(scheduler.interval(scheduler.new(), NOW), "0m", "new interval label")

-- Determinism and fresh tables.
local snapshot = reviewCard(10, 250, MIDNIGHT_TODAY)
local snapshotCopy = {}
for _, field in ipairs(FIELDS) do
	snapshotCopy[field] = snapshot[field]
end
local resultA = scheduler.rate(snapshot, 3, NOW)
local resultB = scheduler.rate(snapshot, 3, NOW)
assertSchedule(snapshot, snapshotCopy, "input not mutated")
assertSchedule(resultA, resultB, "deterministic result")
assert(resultA ~= snapshot and resultA ~= resultB, "rate returns fresh schedule tables")

-- Invalid grades are rejected rather than silently scheduled.
assert(not pcall(scheduler.rate, scheduler.new(), 0, NOW), "grade 0 rejected")
assert(not pcall(scheduler.rate, scheduler.new(), 5, NOW), "grade 5 rejected")
assert(not pcall(scheduler.rate, scheduler.new(), 1.5, NOW), "fractional grade rejected")

print("scheduler tests passed")
