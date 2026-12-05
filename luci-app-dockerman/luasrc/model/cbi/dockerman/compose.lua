--[[
LuCI - Lua Configuration Interface
Docker Compose projects page for luci-app-dockerman
]]--

local docker = require "luci.model.docker"
local compose = require "luci.model.compose"

local m, s, o
local dk = docker.new()
local lost_state = (dk:_ping().code ~= 200)
local compose_cmd = compose.command()

local projects = (not lost_state) and compose.list() or {}

m = SimpleForm("docker",
	translate("Docker - Compose"),
	translate("Manage docker compose projects on the connected docker host."))
m.submit = false
m.reset = false

s = m:section(SimpleSection)
s.template = "dockerman/apply_widget"
s.err = docker:read_status()
s.err = s.err and s.err:gsub("\n", "<br>"):gsub(" ", "&nbsp;")
if s.err then
	docker:clear_status()
end

if not compose_cmd then
	s = m:section(SimpleSection, translate("Warning"))
	o = s:option(DummyValue, "_warn")
	o.rawhtml = true
	o.value = '<font color="red">' ..
		(lost_state and translate("Docker daemon is not running.") or
			translate("docker compose / docker-compose is not installed or remote endpoint is enabled. Compose features are disabled.")) ..
		'</font>'
end

-- 编辑 / 新建 项目
s = m:section(SimpleSection,
	translate("Compose file"),
	translate("Each project lives in its own directory under the compose path with a docker-compose.yml file."))
s.template = "cbi/nullsection"

-- 暂存表单里输入的项目名和 YAML，由各选项的 write 填入
local form_project, form_yaml = "", ""

o = s:option(Value, "_project")
o.template = "dockerman/cbi/inlinevalue"
o.placeholder = translate("Project name")
o.write = function(self, section, value)
	form_project = (value or ""):trim()
end

o = s:option(TextValue, "_yaml")
o.template = "dockerman/compose_editor"
o.monospace = true
o.rows = 12
o.write = function(self, section, value)
	form_yaml = value or ""
end

o = s:option(Button, "_save")
o.inputtitle = translate("Save")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "apply"
o.disable = not compose_cmd
o.forcewrite = true
o.write = function(self, section)
	local name = form_project
	local yaml = form_yaml

	if not name:match("^[%w_%-%.]+$") then
		docker:write_status("Compose: invalid project name \"" .. name .. "\" (only letters, digits, _ - . are allowed)\n")
		luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose"))
		return
	end

	local ok, err = compose.write(name, yaml)
	if ok then
		docker:clear_status()
	else
		docker:write_status("Compose: failed to save " .. name .. ": " .. tostring(err) .. "\n")
	end
	luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose"))
end

-- 项目列表
local data = {}
for i, p in ipairs(projects) do
	data[p.name] = {
		_selected = 0,
		_name = p.name,
		_status = p.status == "up" and '<font color="green">up</font>' or
			(p.status == "partial" and '<font color="orange">partial</font>' or
			'<font color="red">down</font>'),
		_containers = string.format("%d / %d", p.running, p.total),
		_path = p.path
	}
end

s = m:section(Table, data, translate("Compose projects"))
s.nodescr = true
s.config = "compose"

o = s:option(Flag, "_selected", "")
o.disabled = 0
o.enabled = 1
o.default = 0
o.width = "1%"
o.write = function(self, section, value)
	data[section]._selected = value
end

o = s:option(DummyValue, "_name", translate("Project"))
o.rawhtml = true
o.width = "20%"
o.cfgvalue = function(self, section)
	return '<a href="' .. luci.dispatcher.build_url("admin/docker/compose/edit") .. '?project=' .. section .. '">' .. section .. '</a>'
end

o = s:option(DummyValue, "_status", translate("Status"))
o.rawhtml = true
o.width = "10%"

o = s:option(DummyValue, "_containers", translate("Containers"))
o.width = "10%"

o = s:option(DummyValue, "_path", translate("Path"))
o.width = "40%"

s = m:section(Table, {{}})
s.notitle = true
s.rowcolors = false
s.template = "cbi/nullsection"

local compose_action = function(args, need_selected)
	local selected = {}
	for k in pairs(data) do
		if data[k]._selected == 1 then
			selected[#selected + 1] = k
		end
	end

	if need_selected and #selected == 0 then
		docker:write_status("Compose: please select at least one project\n")
		luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose"))
		return
	end

	docker:clear_status()
	for _, name in ipairs(selected) do
		docker:append_status("Compose: " .. args .. " " .. name .. "...\n")
		local res = compose.run(name, args)
		docker:append_status((res.out or "") .. "\n")
	end

	luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose"))
end

o = s:option(Button, "_up")
o.inputtitle = translate("Up")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "add"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	compose_action("up -d", true)
end

o = s:option(Button, "_down")
o.inputtitle = translate("Down")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "remove"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	compose_action("down", true)
end

o = s:option(Button, "_pull")
o.inputtitle = translate("Pull")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "apply"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	compose_action("pull", true)
end

o = s:option(Button, "_restart")
o.inputtitle = translate("Restart")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "reload"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	compose_action("restart", true)
end

o = s:option(Button, "_log")
o.inputtitle = translate("Log")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "button"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	local selected = {}
	for k in pairs(data) do
		if data[k]._selected == 1 then
			selected[#selected + 1] = k
		end
	end
	if #selected == 0 then
		return
	end
	luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose/logs") .. "?project=" .. selected[1])
end

o = s:option(Button, "_remove")
o.inputtitle = translate("Remove")
o.template = "dockerman/cbi/inlinebutton"
o.inputstyle = "remove"
o.forcewrite = true
o.disable = not compose_cmd
o.write = function()
	local selected = {}
	for k in pairs(data) do
		if data[k]._selected == 1 then
			selected[#selected + 1] = k
		end
	end
	if #selected == 0 then
		return
	end

	docker:clear_status()
	for _, name in ipairs(selected) do
		docker:append_status("Compose: down " .. name .. "...\n")
		local res = compose.run(name, "down")
		docker:append_status((res.out or "") .. "\n")
		local ok, err = compose.remove(name)
		docker:append_status(ok and "removed\n" or ("remove failed: " .. tostring(err) .. "\n"))
	end

	luci.http.redirect(luci.dispatcher.build_url("admin/docker/compose"))
end

return m
