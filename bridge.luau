-- Process bridge: stdlib scripts via python3 -I; Anki package/export via uv --script.
local MAX_OUTPUT = 16 * 1024 * 1024
local TIMEOUT_MS = { scan = 60000, write = 30000, package = 300000, export = 300000 }
local PY_OPS = { scan = true, write = true }

local function script_path(name)
	return tern.plugin.dir .. "/" .. name
end

local function find_uv()
	local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
	if type(home) == "string" and home ~= "" then
		local local_uv = (home:gsub("[/\\]+$", "")) .. "/.local/bin/uv"
		if tern.fs.exists(local_uv) then
			return local_uv
		end
	end
	return "uv"
end

local function call(op, params, done)
	local function finish(result, err)
		if done then
			return done(result, err)
		end
		return nil
	end
	local argv
	if PY_OPS[op] then
		argv = { "python3", "-I", script_path("sync_files.py"), op }
	elseif op == "package" or op == "export" then
		argv = { find_uv(), "run", "--script", script_path("anki_package.py"), op }
	else
		return finish(nil, "Unknown sync operation: " .. tostring(op))
	end
	local ok, err = pcall(tern.process.run, argv, {
		stdin = tern.json.encode(params or {}),
		timeout_ms = TIMEOUT_MS[op],
	}, function(result)
		if result.timed_out then
			return finish(nil, "Sync operation timed out after " .. tostring(TIMEOUT_MS[op]) .. " ms")
		end
		if result.status ~= 0 then
			local detail = result.stderr
			if detail == "" then
				detail = "Sync process exited with status " .. tostring(result.status)
			end
			return finish(nil, detail)
		end
		if #result.stdout >= MAX_OUTPUT then
			return finish(nil, "Sync script output exceeded 16 MiB")
		end
		local decoded_ok, decoded = pcall(tern.json.decode, result.stdout)
		if not decoded_ok then
			return finish(nil, "Invalid sync response: " .. tostring(decoded))
		end
		if type(decoded) ~= "table" then
			return finish(nil, "Invalid sync response: expected a JSON object")
		end
		return finish(decoded, nil)
	end)
	if not ok then
		return finish(nil, tostring(err))
	end
	return nil
end

return { call = call }
