-- Pure classic Anki SM-2 scheduler.
-- Learning steps: 1m, 10m. Relearning: 10m. Graduating: 1d. Easy: 4d.
-- No fuzz, no randomness; review days are local calendar midnights.

local scheduler = {}

local MINUTE = 60
local HOUR = 60 * MINUTE
local DAY = 24 * HOUR

local INITIAL_EASE = 250
local MIN_EASE = 130
local EASY_BONUS = 1.3
local HARD_MULTIPLIER = 1.2
local NEW_INTERVAL = 0.0
local MAX_INTERVAL = 36500
local MIN_LAPSE_INTERVAL = 1

local LEARNING_STEPS = { 1 * MINUTE, 10 * MINUTE }
local RELEARNING_STEPS = { 10 * MINUTE }
local GRADUATING_INTERVAL = 1
local EASY_INTERVAL = 4

local function round(value)
	return math.floor(value + 0.5)
end

local function copySchedule(schedule)
	return {
		phase = schedule.phase or "new",
		due = schedule.due or 0,
		interval = schedule.interval or 0,
		ease = schedule.ease or INITIAL_EASE,
		step = schedule.step or 0,
		reps = schedule.reps or 0,
		lapses = schedule.lapses or 0,
	}
end

local function localMidnightAfter(epoch, days)
	local t = os.date("*t", epoch)
	return os.time({
		year = t.year,
		month = t.month,
		day = t.day + days,
		hour = 0,
		min = 0,
		sec = 0,
	})
end

-- Civil date to a day number so overdue days are calendar days, not 24h spans
-- (which would be off across daylight-saving changes).
local function daysFromCivil(year, month, day)
	if month <= 2 then
		year = year - 1
	end
	local era = math.floor(year / 400)
	local yoe = year - era * 400
	local mp = month + (month > 2 and -3 or 9)
	local doy = math.floor((153 * mp + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function localDayNumber(epoch)
	local t = os.date("*t", epoch)
	return daysFromCivil(t.year, t.month, t.day)
end

local function overdueDays(due, now)
	return math.max(0, localDayNumber(now) - localDayNumber(due))
end

local function constrainInterval(value, minimum)
	local interval = round(value)
	local minInterval = math.min(math.max(minimum, 1), MAX_INTERVAL)
	if interval < minInterval then
		interval = minInterval
	end
	if interval > MAX_INTERVAL then
		interval = MAX_INTERVAL
	end
	return interval
end

local function maybeRoundInDays(seconds)
	if seconds > DAY then
		return round(seconds / DAY) * DAY
	end
	return seconds
end

-- Matches Anki's learning step behavior: Hard averages the first two steps on
-- the first step, repeats the current step otherwise, and uses 1.5x (at most
-- one day more) when there is only one step.
local function hardStepDelay(steps, step)
	local index = math.max(0, math.min(step, #steps - 1))
	local current = steps[index + 1]
	if index == 0 then
		local nextStep = steps[2]
		if nextStep then
			return maybeRoundInDays(math.floor((current + nextStep) / 2))
		end
		return maybeRoundInDays(math.min(math.floor(current * 3 / 2), current + DAY))
	end
	return current
end

local function graduate(schedule, interval, now)
	schedule.phase = "review"
	schedule.step = 0
	schedule.interval = interval
	schedule.due = localMidnightAfter(now, interval)
	return schedule
end

local function reviewPassingIntervals(interval, ease, late)
	local current = math.max(1, interval)
	local hard = constrainInterval(current * HARD_MULTIPLIER, interval + 1)
	local good = constrainInterval((current + late / 2) * (ease / 100), hard + 1)
	local easy = constrainInterval((current + late) * (ease / 100) * EASY_BONUS, good + 1)
	return hard, good, easy
end

local function rate(schedule, grade, now)
	assert(type(schedule) == "table", "schedule must be a table")
	assert(type(now) == "number", "now must be epoch seconds")
	assert(
		type(grade) == "number" and grade >= 1 and grade <= 4 and grade == math.floor(grade),
		"grade must be an integer from 1 to 4"
	)

	local s = copySchedule(schedule)
	s.reps = s.reps + 1

	if s.phase == "new" then
		if grade == 1 then
			s.phase = "learning"
			s.step = 0
			s.interval = 0
			s.due = now + LEARNING_STEPS[1]
		elseif grade == 2 then
			s.phase = "learning"
			s.step = 0
			s.interval = 0
			s.due = now + hardStepDelay(LEARNING_STEPS, 0)
		elseif grade == 3 then
			s.phase = "learning"
			s.step = 1
			s.interval = 0
			s.due = now + LEARNING_STEPS[2]
		else
			graduate(s, EASY_INTERVAL, now)
		end
		return s
	end

	if s.phase == "learning" then
		local step = math.max(0, math.min(s.step, #LEARNING_STEPS - 1))
		s.interval = 0
		if grade == 1 then
			s.step = 0
			s.due = now + LEARNING_STEPS[1]
		elseif grade == 2 then
			s.step = step
			s.due = now + hardStepDelay(LEARNING_STEPS, step)
		elseif grade == 3 then
			if step < #LEARNING_STEPS - 1 then
				s.step = step + 1
				s.due = now + LEARNING_STEPS[s.step + 1]
			else
				graduate(s, GRADUATING_INTERVAL, now)
			end
		else
			graduate(s, EASY_INTERVAL, now)
		end
		return s
	end

	if s.phase == "review" then
		local interval = math.max(1, math.floor(s.interval))
		local ease = s.ease
		local late = overdueDays(s.due, now)

		if grade == 1 then
			s.phase = "relearning"
			s.step = 0
			s.lapses = s.lapses + 1
			s.ease = math.max(MIN_EASE, ease - 20)
			-- Anki's default new interval is 0%, so a lapse resets the future
			-- review interval to the 1-day minimum; Easy from relearning adds 1.
			s.interval = constrainInterval(interval * NEW_INTERVAL, MIN_LAPSE_INTERVAL)
			s.due = now + RELEARNING_STEPS[1]
			return s
		end

		local hard, good, easy = reviewPassingIntervals(interval, ease, late)
		if grade == 2 then
			s.interval = hard
			s.ease = math.max(MIN_EASE, ease - 15)
		elseif grade == 3 then
			s.interval = good
		else
			s.interval = easy
			s.ease = ease + 15
		end
		s.phase = "review"
		s.step = 0
		s.due = localMidnightAfter(now, s.interval)
		return s
	end

	if s.phase == "relearning" then
		local step = math.max(0, math.min(s.step, #RELEARNING_STEPS - 1))
		local postInterval = math.max(MIN_LAPSE_INTERVAL, math.floor(s.interval))
		if grade == 1 then
			s.step = 0
			s.due = now + RELEARNING_STEPS[1]
		elseif grade == 2 then
			s.step = step
			s.due = now + hardStepDelay(RELEARNING_STEPS, step)
		elseif grade == 3 then
			if step < #RELEARNING_STEPS - 1 then
				s.step = step + 1
				s.due = now + RELEARNING_STEPS[s.step + 1]
			else
				graduate(s, postInterval, now)
			end
		else
			graduate(s, constrainInterval(postInterval + 1, 1), now)
		end
		return s
	end

	error("unknown schedule phase: " .. tostring(s.phase))
end

local function formatDuration(seconds)
	seconds = math.max(0, math.floor(seconds + 0.5))
	if seconds < MINUTE then
		return seconds .. "s"
	end
	if seconds < HOUR then
		local minutes = math.floor(seconds / MINUTE)
		local remainder = seconds % MINUTE
		if remainder == 0 then
			return minutes .. "m"
		end
		return minutes .. "m" .. remainder .. "s"
	end
	if seconds < DAY then
		local hours = math.floor(seconds / HOUR)
		local minutes = math.floor((seconds % HOUR) / MINUTE)
		if minutes == 0 then
			return hours .. "h"
		end
		return hours .. "h" .. minutes .. "m"
	end
	local days = math.floor(seconds / DAY)
	local hours = math.floor((seconds % DAY) / HOUR)
	if hours == 0 then
		return days .. "d"
	end
	return days .. "d" .. hours .. "h"
end

local function intervalLabel(schedule, now)
	local phase = schedule.phase or "new"
	if phase == "new" then
		return "0m"
	end
	if phase == "review" then
		local days = math.max(1, math.floor(schedule.interval or 1))
		return days .. "d"
	end
	return formatDuration((schedule.due or now) - now)
end

local function dueLabel(schedule, now)
	local phase = schedule.phase or "new"
	if phase == "new" then
		return "New"
	end
	local due = schedule.due or 0
	if due <= now then
		return "Due"
	end
	if phase == "learning" or phase == "relearning" then
		return "in " .. formatDuration(due - now)
	end
	local dueDate = os.date("*t", due)
	local today = os.date("*t", now)
	if dueDate.year == today.year then
		return os.date("%b %d", due)
	end
	return os.date("%b %d, %Y", due)
end

function scheduler.new()
	return {
		phase = "new",
		due = 0,
		interval = 0,
		ease = INITIAL_EASE,
		step = 0,
		reps = 0,
		lapses = 0,
	}
end

scheduler.rate = rate
scheduler.interval = intervalLabel
scheduler.dueLabel = dueLabel

return scheduler
