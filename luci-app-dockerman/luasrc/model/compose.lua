--[[
LuCI - Lua Configuration Interface
Docker Compose support for luci-app-dockerman
]]--

local docker = require "luci.model.docker"
local fs = require "nixio.fs"

local compose = {}

-- 默认存放 compose 文件的根目录，可在 UCI dockerd.dockerman.compose_path 修改
compose.base_path = function()
	local uci = (require "luci.model.uci").cursor()
	local remote = uci:get_bool("dockerd", "dockerman", "remote_endpoint")
	if remote then
		return nil
	end
	return uci:get("dockerd", "dockerman", "compose_path") or "/opt/docker/compose"
end

compose.project_path = function(name)
	if not name or not name:match("^[%w_%-%.]+$") then
		return nil
	end
	local base = compose.base_path()
	if not base then
		return nil
	end
	return base .. "/" .. name
end

compose.project_file = function(name)
	local path = compose.project_path(name)
	return path and (path .. "/docker-compose.yml")
end

-- 返回 compose 命令名；找不到或远程端点时返回 nil（结果缓存）
local _cmd_cache = false
compose.command = function()
	if _cmd_cache ~= false then
		return _cmd_cache or nil
	end
	local uci = (require "luci.model.uci").cursor()
	if uci:get_bool("dockerd", "dockerman", "remote_endpoint") then
		_cmd_cache = nil
		return nil
	end
	local found = luci.util.exec("command -v docker-compose 2>/dev/null") or ""
	local cmd = found:match("^%s*(.-)%s*$")
	if cmd and cmd ~= "" then
		_cmd_cache = cmd
		return cmd
	end
	-- docker cli plugin 形式
	if fs.access("/usr/lib/docker/cli-plugins/docker-compose") then
		_cmd_cache = "docker compose"
		return _cmd_cache
	end
	return nil
end

-- 执行 compose 命令，返回 {code=, out=}
compose.run = function(project, args)
	local base = compose.base_path()
	local cmd = compose.command()
	if not cmd or not base then
		return {code = 1, out = "docker compose is not available"}
	end

	local workdir = project and compose.project_path(project) or base
	if not fs.access(workdir) then
		return {code = 1, out = "project directory not found: " .. workdir}
	end

	local socket = (require "luci.model.uci").cursor():get("dockerd", "dockerman", "socket_path") or "/var/run/docker.sock"
	local full = string.format("cd %q && DOCKER_HOST=unix://%s %s %s 2>&1", workdir, socket, cmd, args or "")
	local p = io.popen(full)
	local out = p:read("*a") or ""
	local ok = p:close()
	return {code = ok and 0 or 1, out = out}
end

-- 读取项目列表，返回按名字排序的 table
compose.list = function()
	local base = compose.base_path()
	local result = {}
	if not base or not fs.access(base) then
		return result
	end

	local names = {}
	for name in fs.dir(base) do
		if name ~= "." and name ~= ".." then
			local file = compose.project_file(name)
			if file and fs.access(file) then
				names[#names + 1] = name
			end
		end
	end
	table.sort(names)

	-- 用容器 label 识别哪些项目当前在运行
	local dk = docker.new()
	local projects = {}
	local res = dk.containers:list({query = {all = true}})
	local containers = (res and res.code == 200 and type(res.body) == "table") and res.body or {}
	for _, v in ipairs(containers) do
		local labels = v.Labels or {}
		local p = labels["com.docker.compose.project"]
		if p then
			projects[p] = projects[p] or {running = 0, total = 0}
			projects[p].total = projects[p].total + 1
			if v.State == "running" then
				projects[p].running = projects[p].running + 1
			end
		end
	end

	for _, name in ipairs(names) do
		local info = projects[name] or {running = 0, total = 0}
		local file = compose.project_file(name)
		result[#result + 1] = {
			name = name,
			path = file,
			running = info.running,
			total = info.total,
			status = info.total == 0 and "down" or (info.running == info.total and "up" or "partial"),
			config = fs.readfile(file) or ""
		}
	end

	return result
end

-- 读取某个项目的 compose 文件内容
compose.read = function(name)
	local file = compose.project_file(name)
	if not file then
		return nil
	end
	return fs.readfile(file)
end

-- 保存 compose 文件
compose.write = function(name, content)
	local path = compose.project_path(name)
	if not path then
		return false, "invalid project name"
	end
	if not fs.mkdirr(path) then
		return false, "cannot create directory: " .. path
	end
	local file = path .. "/docker-compose.yml"
	local f, err = io.open(file, "w")
	if not f then
		return false, tostring(err)
	end
	f:write(content or "")
	f:close()
	return true
end

-- 删除项目目录
compose.remove = function(name)
	local path = compose.project_path(name)
	if not path then
		return false, "invalid project name"
	end
	if not fs.access(path) then
		return false, "project directory not found"
	end
	local ok = os.execute(string.format("rm -rf %q", path))
	return ok == 0
end

return compose
