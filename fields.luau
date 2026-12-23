-- Native editor fields for main.form.<name>; byte cursors internally, UTF-16 at Tern edges.
local PREFIX = "main.form."

local function utf16Len(s, limit)
	limit = limit or #s
	local n = 0
	for pos, cp in utf8.codes(s) do
		if pos > limit then
			break
		end
		n += cp > 0xFFFF and 2 or 1
	end
	return n
end

local function byteOfU16(s, off)
	off = math.max(0, math.floor(tonumber(off) or 0))
	local n = 0
	for pos, cp in utf8.codes(s) do
		local w = cp > 0xFFFF and 2 or 1
		if n + w > off then
			return pos - 1
		end
		n += w
		if n == off then
			local nxt = utf8.offset(s, 2, pos)
			return nxt and nxt - 1 or #s
		end
	end
	return #s
end

local function charBefore(s, b)
	local pos = b > 0 and utf8.offset(s, -1, b + 1)
	return pos and pos - 1 or 0
end
local function charAfter(s, b)
	local pos = b < #s and utf8.offset(s, 2, b + 1)
	return pos and math.min(pos - 1, #s) or #s
end
local function lineStart(s, b)
	while b > 0 and s:byte(b) ~= 10 do
		b -= 1
	end
	return b
end
local function lineEnd(s: string, b: number)
	local n = #s
	b += 1
	while b <= n and s:byte(b) ~= 10 do
		b += 1
	end
	return b - 1
end

local function moveLine(s, b, delta)
	local start = lineStart(s, b)
	local targetStart = start
	for _ = 1, math.abs(delta) do
		if delta < 0 then
			if targetStart <= 0 then
				return b
			end
			targetStart = lineStart(s, targetStart - 1)
		else
			local e = lineEnd(s, targetStart)
			if e >= #s then
				return b
			end
			targetStart = e + 1
		end
	end
	local target = math.min(targetStart + b - start, lineEnd(s, targetStart))
	local snapped = utf8.offset(s, 0, target + 1)
	return math.clamp(snapped and snapped - 1 or target, 0, #s)
end

local function nameOf(id)
	if type(id) ~= "string" or id:sub(1, #PREFIX) ~= PREFIX then
		return nil
	end
	local name = id:sub(#PREFIX + 1)
	return name ~= "" and name or nil
end

local function pushUndo(f, name, cursor)
	local stack = f.history[name] or {}
	f.history[name] = stack
	stack[#stack + 1] = { text = f.values[name] or "", cursor = cursor }
	if #stack > 100 then
		table.remove(stack, 1)
	end
end

local function replace(f, name, fromB, toB, insert)
	local text = f.values[name] or ""
	local new = text:sub(1, fromB) .. insert .. text:sub(toB + 1)
	f.values[name] = new
	f.cursors[name] = math.clamp(fromB + #insert, 0, #new)
	return new
end

local M = {}

function M.new(order, initial)
	local f = { order = order or {}, values = {}, cursors = {}, history = {}, focused = nil }
	for _, name in ipairs(f.order) do
		local value = initial and initial[name]
		value = type(value) == "string" and value or ""
		f.values[name], f.cursors[name] = value, #value
	end
	f.focused = f.order[1]
	return f
end

function M.node(f, name, placeholder, maxLines)
	local text = f.values[name] or ""
	local cursorByte = math.clamp(f.cursors[name] or #text, 0, #text)
	return tern.ui.node("editor", {
		key = name,
		text = text,
		cursor = utf16Len(text, cursorByte),
		placeholder = placeholder or "",
		maxLines = maxLines,
	})
end

function M.focus(f, cx, name)
	local target = name
	if not target or f.values[target] == nil then
		target = f.order[1]
	end
	if not target then
		return
	end
	f.focused = target
	if cx then
		cx:frame({ { "focus", PREFIX .. target } })
	end
end

function M.key(f, key, cx)
	if not f or not key then
		return false
	end
	local name = f.focused
	if not name or f.values[name] == nil then
		name = f.order[1]
		if not name then
			return false
		end
		f.focused = name
	end
	local text = f.values[name] or ""
	local cursor = math.clamp(f.cursors[name] or #text, 0, #text)
	local k = key.name
	if k == "tab" then
		local count = #f.order
		local idx = table.find(f.order, name) or 1
		idx = key.shift and (idx - 2) % count + 1 or idx % count + 1
		local target = f.order[idx]
		if target == name then
			return false
		end
		f.focused = target
		if cx then
			cx:frame({ { "focus", PREFIX .. target } })
		end
		return true
	end
	if k == "escape" or (k == "enter" and not key.shift) then
		return false
	end
	local function change(fromB, toB, insert)
		pushUndo(f, name, cursor)
		replace(f, name, fromB, toB, insert)
		return true
	end
	if k == "enter" then
		return change(cursor, cursor, "\n")
	end
	if k == "paste" then
		local txt = (key.text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
		return txt ~= "" and change(cursor, cursor, txt) or false
	end
	if k == "backspace" then
		local from = charBefore(text, cursor)
		return from < cursor and change(from, cursor, "")
	end
	if k == "delete" then
		local to = charAfter(text, cursor)
		return to > cursor and change(cursor, to, "")
	end
	local target
	if k == "left" then
		target = charBefore(text, cursor)
	elseif k == "right" then
		target = charAfter(text, cursor)
	elseif k == "home" then
		target = (key.ctrl or key.meta) and 0 or lineStart(text, cursor)
	elseif k == "end" then
		target = (key.ctrl or key.meta) and #text or lineEnd(text, cursor)
	elseif k == "up" then
		target = moveLine(text, cursor, -1)
	elseif k == "down" then
		target = moveLine(text, cursor, 1)
	end
	if target then
		target = math.clamp(target, 0, #text)
		if target == cursor then
			return false
		end
		f.cursors[name] = target
		return true
	end
	local txt = key.text
	if txt and txt ~= "" and not key.ctrl and not key.meta then
		return change(cursor, cursor, txt)
	end
	return false
end

function M.event(f, ev, cx)
	if not f or not ev then
		return false
	end
	local kind = ev.ev
	if kind ~= "focus" and kind ~= "edit" and kind ~= "undo" then
		return false
	end
	local name = nameOf(ev.id)
	if kind == "undo" and (not name or f.values[name] == nil) then
		name = f.focused
	end
	if not name or f.values[name] == nil then
		return false
	end
	if kind == "focus" then
		f.focused = name
		if cx then
			cx:frame({ { "focus", PREFIX .. name } })
		end
		return true
	end
	if kind == "undo" then
		local stack = f.history[name]
		if not stack or #stack == 0 then
			return false
		end
		local snap = table.remove(stack)
		f.values[name] = snap.text
		f.cursors[name] = math.clamp(snap.cursor or #snap.text, 0, #snap.text)
		f.focused = name
		return true
	end
	local text = f.values[name] or ""
	local len = utf16Len(text)
	if ev.len ~= nil and ev.len ~= len then
		return false
	end
	local from = math.clamp(math.floor(tonumber(ev.from) or 0), 0, len)
	local to = math.clamp(math.floor(tonumber(ev.to) or from), 0, len)
	local fromB, toB = byteOfU16(text, from), byteOfU16(text, to)
	local insert = type(ev.text) == "string" and ev.text or ""
	local before = f.focused
	f.focused = name
	if fromB == toB and insert == "" then
		local cb = math.clamp(ev.cursor ~= nil and byteOfU16(text, ev.cursor) or fromB, 0, #text)
		if cb == f.cursors[name] and before == name then
			return false
		end
		f.cursors[name] = cb
		return true
	end
	if fromB > toB then
		fromB, toB = toB, fromB
	end
	pushUndo(f, name, math.clamp(f.cursors[name] or #text, 0, #text))
	local new = replace(f, name, fromB, toB, insert)
	if ev.cursor ~= nil then
		f.cursors[name] = math.clamp(byteOfU16(new, ev.cursor), 0, #new)
	end
	return true
end

return M
