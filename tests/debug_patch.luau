--!nocheck
-- Harness-only source patch: makes the client say why it re-syncs.
local function replaceOnce(source, old, new, label)
	local start, finish = string.find(source, old, 1, true)
	assert(start, "debug patch anchor not found: " .. label)
	return string.sub(source, 1, start - 1) .. new .. string.sub(source, finish + 1)
end

local HELPER = "local function DebugPath(path) local parts = {} for _, key in path or {} do "
	.. "table.insert(parts, tostring(key)) end return table.concat(parts, \".\") end\n"

return function(path, source)
	if not path:match("Client/Apply%.luau$") then
		return source
	end
	source = HELPER .. source
	source = replaceOnce(source,
		"            if not path or not ApplyUpdate(",
		"            if not path then warn(\"DEBUG no path\", pathMode, entry.PathId, DebugPath(entry.Path)) end\n"
			.. "            if not path or not ApplyUpdate(",
		"apply")
	source = replaceOnce(source,
		"        if type(array) ~= \"table\" then\n            return false",
		"        if type(array) ~= \"table\" then\n            warn(\"DEBUG op target not a table\", DebugPath(path), opKind, position)\n            return false",
		"op target")
	source = replaceOnce(source,
		"            if position < 1 or position > length + 1 then\n                return false",
		"            if position < 1 or position > length + 1 then\n                warn(\"DEBUG insert position\", DebugPath(path), position, length)\n                return false",
		"insert")
	source = replaceOnce(source,
		"            if position < 1 or position > length then\n                return false",
		"            if position < 1 or position > length then\n                warn(\"DEBUG remove position\", DebugPath(path), position, length)\n                return false",
		"remove")
	source = replaceOnce(source,
		"        if type(controller:Get(ParentOf(path))) ~= \"table\" then\n",
		"        if type(controller:Get(ParentOf(path))) ~= \"table\" then\n            warn(\"DEBUG parent not a table\", DebugPath(path))\n",
		"parent")
	return source
end
