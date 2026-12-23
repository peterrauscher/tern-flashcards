local obsidian = require("./obsidian")

local MAX_FILE_BYTES = 1024 * 1024
local MAX_TOTAL_BYTES = 32 * 1024 * 1024
local MAX_CARDS = 50000

local function trim(s)
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

local function stripSlash(path)
	if path == "/" or path == "\\" or path:match("^%a:[\\/]?$") then
		return path
	end
	local trimmed = string.gsub(path, "[/\\]+$", "")
	return trimmed ~= "" and trimmed or path
end

local function isAbsolute(path)
	return path:sub(1, 1) == "/" or path:match("^%a:[\\/]") ~= nil or path:sub(1, 2) == "\\\\"
end

local function resolvePath(path, cwd)
	if path == "~" or path:match("^~[/\\]") then
		local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
		if type(home) ~= "string" or home == "" then
			return nil, "Cannot expand ~: HOME is not set"
		end
		path = path == "~" and home or home .. path:sub(2)
	end
	if isAbsolute(path) then
		return stripSlash(path)
	end
	local base = cwd
	if type(base) ~= "string" or base == "" then
		base = tern.getenv("PWD")
	end
	if type(base) ~= "string" or base == "" then
		return stripSlash(path)
	end
	if path:sub(1, 2) == "./" then
		path = path:sub(3)
	end
	if path == "" or path == "." then
		return stripSlash(base)
	end
	if base:match("[/\\]$") then
		return stripSlash(base .. path)
	end
	return stripSlash(base .. "/" .. path)
end

local function isExplicitPath(path)
	return path == "."
		or path == ".."
		or path == "~"
		or path:match("^~[/\\]") ~= nil
		or path:match("^%.[/\\]") ~= nil
		or path:match("^%.%.[/\\]") ~= nil
		or isAbsolute(path)
end

local function isPackage(path)
	return string.lower(path):match("%.apkg$") ~= nil
end

local function finish(job, cards, err, targetPath)
	if job.finished then
		return
	end
	job.finished = true
	job.done(cards, err, targetPath)
end

local function parseText(text, requireTag, source)
	if #text > MAX_TOTAL_BYTES then
		return nil, "Markdown is too large to import"
	end
	local ok, result = pcall(obsidian.parse, text, requireTag, source)
	if not ok then
		return nil, tostring(result)
	end
	result = result or {}
	if #result > MAX_CARDS then
		return nil, "Import exceeds " .. tostring(MAX_CARDS) .. " cards"
	end
	return result, nil
end

local function readFile(job, path)
	local ok, text = pcall(tern.fs.read, path, MAX_FILE_BYTES)
	if not ok then
		return finish(job, nil, "Could not read file: " .. tostring(text))
	end
	local cards, err = parseText(text, false, path)
	if not cards then
		return finish(job, nil, "Could not parse " .. path .. ": " .. err)
	end
	return finish(job, cards, nil)
end

local function read(input, cwd, done)
	local job = { done = done, finished = false }
	if type(input) ~= "string" then
		return finish(job, nil, "Enter Markdown or a file or folder path")
	end
	local trimmed = trim(input)
	local path = nil
	if trimmed ~= "" and not string.find(trimmed, "[\r\n]") then
		if isExplicitPath(trimmed) then
			local resolved, err = resolvePath(trimmed, cwd)
			if not resolved then
				return finish(job, nil, err)
			end
			path = resolved
		else
			local resolved = resolvePath(trimmed, cwd)
			local ok, exists = pcall(tern.fs.exists, resolved)
			if ok and exists then
				path = resolved
			end
		end
	end
	if not path then
		local cards, err = parseText(input, false, nil)
		if not cards then
			return finish(job, nil, "Could not parse Markdown: " .. err)
		end
		return finish(job, cards, nil)
	end
	if not tern.fs.exists(path) then
		return finish(job, nil, "Path not found: " .. trimmed)
	end
	if pcall(tern.fs.list, path) then
		return finish(job, nil, nil, path)
	end
	if isPackage(path) then
		return finish(job, nil, nil, path)
	end
	return readFile(job, path)
end

return { read = read }
