--[[
LuCI - Lua Configuration Interface
Edit a docker compose project file
]]--

local docker = require "luci.model.docker"
local compose = require "luci.model.compose"
local http = require "luci.http"

local project = http.formvalue("project") or ""

-- 安全检查：项目名只允许字母数字、下划线、点、横线
if not project:match("^[%w_%-%.]+$") then
	http.status(400, "invalid project name")
	http.prepare_content("text/plain")
	http.write("invalid project name")
	return
end

local m, s, o

m = SimpleForm("docker",
	translate("Docker - Compose"),
	translate("Edit the docker-compose.yml of this project."))
m.redirect = luci.dispatcher.build_url("admin", "docker", "compose")
m.submit = translate("Save")
m.reset = translate("Reset")

s = m:section(SimpleSection, translate("Compose file") .. " - " .. project)

o = s:option(TextValue, "yaml", "docker-compose.yml")
o.template = "dockerman/compose_editor"
o.monospace = true
o.rows = 20
o.forcewrite = true
o.cfgvalue = function(self, section)
	return compose.read(project) or ""
end
o.write = function(self, section, value)
	local ok, err = compose.write(project, value or "")
	if ok then
		docker:clear_status()
	else
		docker:write_status("Compose: failed to save " .. project .. ": " .. tostring(err) .. "\n")
	end
end

return m
