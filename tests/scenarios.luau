--!nocheck
--[[
    End-to-end scenarios: DataStream's real server and client code running
    against each other on the Roblox stand-in in runtime.luau.

    After each network round every loaded client's copy of every stream must
    equal the server's, with no thread errors, no re-syncs, and (from an
    independent decode of the wire) no path id used before it was defined.

    Usage, from the repository root (Lune is pinned in aftman.toml; run
    forest install first):
        lune run tests/scenarios.luau                    every scenario, 40 fuzz seeds
        lune run tests/scenarios.luau seeds=200          more fuzzing
        lune run tests/scenarios.luau only=leaderboard   scenarios whose name contains the text
        lune run tests/scenarios.luau seed=7 [cap] [debug]
            one fuzz seed, repeated (Instance-key hash order varies per run);
            prints the last server operations on failure. cap: 8-id cap.
            debug: the client warns why it re-syncs.
        lune run tests/scenarios.luau mutate=staledefs   re-introduce a known bug;
            the suite should fail (see MUTATIONS)
        src=<path>                                       another copy of the package (default: src)
]]
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")
local Runtime = require("./runtime")

local OPTIONS = {}
for _, arg in process.args do
	local key, value = arg:match("^(%w+)=(.*)$")
	if key then
		OPTIONS[key] = value
	else
		OPTIONS[arg] = true
	end
end

local SRC = OPTIONS.src or "src"
local FUZZ_SEEDS = tonumber(OPTIONS.seeds) or 40

local WIRE_PATH = SRC .. "/Shared/Wire.luau"
local Wire = if fs.isFile(WIRE_PATH) then luau.load(fs.readFile(WIRE_PATH), { debugName = "Wire" })() else nil

-- Without the wire module (an older copy of the package), the wire checks are skipped.

------------------------------------------------------------------ framework

local results = { passed = 0, failed = 0 }

local function fail(message)
	error(message, 0)
end

local function check(condition, message)
	if not condition then fail(message) end
end

local function expectError(fn, fragment)
	local ok, err = pcall(fn)
	check(not ok, "expected an error containing '" .. fragment .. "'")
	check(tostring(err):find(fragment, 1, true),
		"expected an error containing '" .. fragment .. "', got: " .. tostring(err))
end

-- Independent decoder: tracks the ids a client should hold, from the wire alone.
local function attachTap(client)
	local tap = { Live = {}, Names = {}, Slots = {}, Defines = 0, Frees = 0, Unsubscribes = 0, UnknownRefs = {} }
	client.TapState = tap
	if not Wire then return end
	local function liveFor(epoch)
		tap.Live[epoch] = tap.Live[epoch] or {}
		return tap.Live[epoch]
	end
	-- Its own reading of a snapshot (layout in Shared/Wire): epoch, key and ids.
	local function decodeSnapshot(packed)
		local header = packed[1]
		local epoch, cursor = Wire:ReadVarint(header, 0)
		local flags
		_, cursor = Wire:ReadVarint(header, cursor)
		flags, cursor = Wire:ReadU8(header, cursor)
		local itemIndex = 3
		if bit32.btest(flags, Wire.SNAPSHOT_HAS_REPAIRS) then itemIndex += 1 end
		local key = nil
		if bit32.btest(flags, Wire.SNAPSHOT_HAS_KEY) then
			key = packed[itemIndex]
			itemIndex += 1
		end
		local ids = {}
		if bit32.btest(flags, Wire.SNAPSHOT_HAS_PATHS) then
			local function node()
				local id, count
				id, cursor = Wire:ReadVarint(header, cursor)
				count, cursor = Wire:ReadVarint(header, cursor)
				if id > 0 then table.insert(ids, id) end
				for _ = 1, count do node() end
			end
			node()
		end
		return epoch, key, ids
	end
	local function subscribe(name, packed)
		local epoch, key, ids = decodeSnapshot(packed)
		local slot = name .. "|" .. (if type(key) == "table" then "ref:" .. tostring(key[1]) else tostring(key))
		local previous = tap.Slots[slot]
		if previous and previous ~= epoch then
			tap.Live[previous] = nil
			tap.Names[previous] = nil
		end
		tap.Slots[slot] = epoch
		tap.Names[epoch] = name
		local live = liveFor(epoch)
		for _, id in ids do
			live[id] = true
		end
	end
	client.Tap = function(message)
		if message.Kind == "result" then
			local value = message.Values[1]
			if type(value) ~= "table" then return end
			local requested = message.Request[1]
			if requested ~= nil then
				subscribe(tap.Names[requested] or "?", value)
			else
				for name, group in value do
					for _, packed in group do
						subscribe(name, packed)
					end
				end
			end
			return
		end
		local first = message.Args[1]
		if type(first) == "table" then
			subscribe(message.Remote:GetAttribute("StreamTarget"), first)
			return
		elseif type(first) == "number" then
			tap.Unsubscribes += 1
			tap.Live[first] = nil
			tap.Names[first] = nil
			return
		end
		local header = first
		local epoch, cursor = Wire:ReadVarint(header, 0)
		local held = tap.Names[epoch] ~= nil
		local live = liveFor(epoch)
		while cursor < buffer.len(header) do
			local flags
			_, cursor = Wire:ReadVarint(header, cursor)
			flags, cursor = Wire:ReadU8(header, cursor)
			local mode = bit32.band(flags, Wire.PATH_MODE_MASK)
			if mode == Wire.PATH_BY_ID or mode == Wire.PATH_DEFINE then
				local id
				id, cursor = Wire:ReadVarint(header, cursor)
				if mode == Wire.PATH_DEFINE then
					live[id] = true
					tap.Defines += 1
				elseif not live[id] and client.Ready and held then
					table.insert(tap.UnknownRefs, id)
				end
			end
			if bit32.band(flags, Wire.OP_MASK) ~= 0 then
				_, cursor = Wire:ReadVarint(header, cursor)
			end
			if bit32.btest(flags, Wire.HAS_FREES) then
				local count
				count, cursor = Wire:ReadVarint(header, cursor)
				for _ = 1, count do
					local id
					id, cursor = Wire:ReadVarint(header, cursor)
					live[id] = nil
					tap.Frees += 1
				end
			end
			if bit32.btest(flags, Wire.CLEAR_PATHS) then
				table.clear(live)
			end
		end
	end
end

-- Live path ids the client holds for the stream(s) it has under this name.
local function liveCount(client, name)
	local count = 0
	for epoch, epochName in client.TapState.Names do
		if epochName == name then
			for _ in client.TapState.Live[epoch] or {} do count += 1 end
		end
	end
	return count
end

local DEBUG_PATCH = if OPTIONS.debug then require("./debug_patch") else nil

-- Re-introduce one known bug, to prove the suite catches it.
local MUTATIONS = {
	nocoalescefix = { "Server/Queue.luau",
		"if node.LastOp > barrier then",
		"if false then" },
	staledefs = { "Client/Apply.luau",
		"if pathMode == Wire.PATH_DEFINE then",
		"if pathMode == Wire.PATH_DEFINE and (mirror.LastSequence == nil or entry.Sequence > mirror.LastSequence) then" },
	nofrees = { "Server/PathIds.luau",
		"function PathIds:FreeStale(pathTable : {any}, value : any) : {number}?\n",
		"function PathIds:FreeStale(pathTable : {any}, value : any) : {number}?\n    do return nil end\n" },
	noholefix = { "Server/Transport.luau",
		"elseif sawInstance then\n                return false",
		"elseif sawInstance then" },
	noswitch = { "Server/Queue.luau",
		"            slot.After = if event.Kind == \"S\" then stream else nil",
		"            if event.Kind == \"U\" and slot.Before == stream and slot.After == nil then slot.Before:GetRemote():FireClient(player, stream:GetEpoch()) end\n            slot.After = if event.Kind == \"S\" then stream else nil" },
	noepochcheck = { "Client/init.luau",
		"if mirror.Epoch ~= epoch then",
		"if false then" },
	noreplay = { "Client/init.luau",
		"if mirror:IsMounted() and mirror.Announced then\n            StartObserver(observer, mirror)",
		"if false then\n            StartObserver(observer, mirror)" },
	nosnapshotpaths = { "Server/Queue.luau",
		"local hasPaths = state.PathIds:HasIds()",
		"local hasPaths = false" },
	noheartbeat = { "Server/Queue.luau",
		"    if FlushOverdue then",
		"    if false then" },
	noresend = { "Server/Queue.luau",
		"StateOf(stream).Resend = true",
		"" },
	nobatchapply = { "Client/Apply.luau",
		"mirror.Controller:Batch(function()",
		";(function(fn) fn() end)(function()" },
}
local MUTATION = if OPTIONS.mutate then assert(MUTATIONS[OPTIONS.mutate], "unknown mutation " .. OPTIONS.mutate) else nil

-- Cuts the path id cap to 8 so the inline-path fallback gets exercised.
local CAP_PATCH = {
	Patch = function(path, source)
		if path:match("PathIds%.luau$") then
			local patched, count = source:gsub("local MAX_LIVE_IDS = 65536", "local MAX_LIVE_IDS = 8")
			assert(count == 1, "cap constant not found")
			return patched
		end
		return source
	end,
}

local function newRuntime(options)
	options = table.clone(options or {})
	if MUTATION then
		local inner = options.Patch
		options.Patch = function(path, source)
			if inner then source = inner(path, source) end
			if path:sub(-#MUTATION[1]) == MUTATION[1] then
				local start, finish = source:find(MUTATION[2], 1, true)
				assert(start, "mutation anchor not found")
				source = source:sub(1, start - 1) .. MUTATION[3] .. source:sub(finish + 1)
			end
			return source
		end
	end
	if DEBUG_PATCH then
		local inner = options.Patch
		options.Patch = function(path, source)
			if inner then source = inner(path, source) end
			return DEBUG_PATCH(path, source)
		end
	end
	local rt = Runtime.new(SRC, options)
	local addClient = rt.AddClient
	rt.AddClient = function(...)
		local client = addClient(...)
		attachTap(client)
		return client
	end
	return rt
end

-- Every ready client's view of every stream must equal the server's, with no
-- re-syncs, errors, or unknown path ids along the way.
local function verify(rt, streams, label)
	for _, err in rt.Errors do
		fail((label or "") .. " error: " .. err)
	end
	for index, warning in rt.Warnings do
		local message = warning.Message
		if message:find("re%-syncing") or message:find("Path error") or message:find("Malformed")
			or message:find("Invalid repair") then
			local context = {}
			for back = math.max(1, index - 4), index - 1 do
				if rt.Warnings[back].World == warning.World then
					table.insert(context, "\n        before: " .. rt.Warnings[back].Message)
				end
			end
			fail((label or "") .. " warning in " .. warning.World .. ": " .. message .. table.concat(context))
		end
	end
	for _, client in rt.Clients do
		if not client.Ready then continue end
		check(#client.TapState.UnknownRefs == 0,
			(label or "") .. " client referenced unknown id " .. tostring(client.TapState.UnknownRefs[1]))
		for _, stream in streams do
			local serverValue, clientValue
			local clientStream
			if stream.Handles then
				for _, handle in stream.Handles do
					if handle:HasTarget(client.Player) then
						serverValue = handle:Get()
					end
				end
				clientStream = client.DataStream[stream.Name]
			elseif stream.Player then
				local owned = rt.DataStream[stream.Name][client.Player]
				serverValue = owned and owned:Get()
				local lookup = client.DataStream[stream.Name]
				clientStream = lookup and lookup[client.Player]
			else
				local server = rt.DataStream[stream.Name]
				serverValue = if server and server:HasTarget(client.Player) then server:Get() else nil
				clientStream = client.DataStream[stream.Name]
			end
			clientValue = clientStream and clientStream:Get()
			local same, where = Runtime.DeepEqual(serverValue, clientValue)
			check(same, (label or "") .. " " .. stream.Name .. " differs for client "
				.. client.UserId .. " at " .. tostring(where))
		end
	end
end

local ONLY_SEED = tonumber(OPTIONS.seed)

local function test(name, fn)
	if ONLY_SEED then return end
	if OPTIONS.only and not name:find(OPTIONS.only, 1, true) then return end
	local ok, err = pcall(fn)
	if ok then
		results.passed += 1
		print("PASS  " .. name)
	else
		results.failed += 1
		print("FAIL  " .. name .. "\n      " .. tostring(err))
	end
end

-- Server-side navigation helper: returns the catcher object at path.
local function at(stream, path)
	local node = stream
	for _, key in path do
		node = node[key]
	end
	return node
end

------------------------------------------------------------------ scenarios

test("nested writes, nil writes and Changed values reach clients", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Game", { Round = { Number = 1, Teams = { Red = { Score = 0 } } } }, { Default = true })
	local client = rt.AddClient()
	rt.Settle()
	check(client.Ready, "client never finished loading")

	local seen = {}
	client.DataStream.Game.Round.Teams.Red.Score:Changed(function(new, old)
		table.insert(seen, { new, old })
	end)

	local game = rt.DataStream.Game
	game.Round.Teams.Red.Score = 5
	rt.Frame()
	game.Round.Teams.Red.Score = 7
	game.Round.Teams.Blue = { Score = 3 }
	rt.Frame()
	game.Round.Teams.Blue = nil
	game.Round.Number = 2
	rt.Frame()
	game.Round.Teams = { Red = { Score = 1 } }
	rt.Settle()

	verify(rt, { { Name = "Game" } })
	check(#seen == 3, "expected 3 Changed calls, got " .. #seen)
	check(seen[1][1] == 5 and seen[1][2] == 0, "first Changed should be 5 (old 0)")
	check(seen[2][1] == 7 and seen[2][2] == 5, "second Changed should be 7 (old 5)")
	check(seen[3][1] == 1 and seen[3][2] == 7, "third Changed should be 1 (old 7)")
end)

test("repeat writes to one path send its id, not the path", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Stats", { Server = { Uptime = 0 } }, { Default = true })
	local client = rt.AddClient()
	rt.Settle()

	local defines = client.TapState.Defines
	for tick = 1, 20 do
		rt.DataStream.Stats.Server.Uptime = tick
		rt.Frame()
	end
	rt.Settle()
	verify(rt, { { Name = "Stats" } })
	check(client.TapState.Defines - defines == 1,
		"Uptime should be defined once, got " .. (client.TapState.Defines - defines))
end)

test("array ops and writes in the same frame (coalescing across ops)", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Lists", { Arr = { "a", "b", "c", "d" }, Nested = { { V = 1 }, { V = 2 } } }, { Default = true })
	rt.AddClient()
	rt.Settle()

	local lists = rt.DataStream.Lists
	-- write Arr[3], Remove(1) shifts it to Arr[2], write Arr[3] again
	lists.Arr[3] = "C1"
	lists.Arr:Remove(1)
	lists.Arr[3] = "D1"
	rt.Frame()
	-- a write that an Insert position depends on, then a write to the same path
	lists.Arr[4] = "E"
	lists.Arr:Insert(5, "F")
	lists.Arr[4] = "E2"
	rt.Frame()
	-- nested element tables shifting under interned paths
	lists.Nested[2].V = 20
	lists.Nested:Insert(1, { V = 0 })
	lists.Nested[2].V = 10
	lists.Nested:Remove(3)
	lists.Nested:Insert({ V = 99 })
	rt.Settle()
	verify(rt, { { Name = "Lists" } })
end)

test("snapshot taken between a write and its flush", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Live", { Counter = 0, Items = {} }, { Default = true })
	local early = rt.AddClient()
	rt.Settle()

	for round = 1, 30 do
		local live = rt.DataStream.Live
		live.Counter = round
		live.Items["item" .. round] = { Level = round }
		if round > 2 then
			live.Items["item" .. (round - 2)] = nil
		end
		if round % 3 == 0 then
			rt.AddClient()
		end
		-- serve GetData before the deferred flush: the snapshot contains writes
		-- whose ids are defined only by the batch that follows it
		rt.Frame(true)
	end
	rt.Settle()
	verify(rt, { { Name = "Live" } })
	check(early.Ready, "early client not ready")
end)

test("UserId-keyed leaderboard: ids are freed as players leave", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Leaderboard", {}, { Default = true })
	local observer = rt.AddClient()
	rt.Settle()

	local board = rt.DataStream.Leaderboard
	local active = {}
	for cycle = 1, 150 do
		local client = rt.AddClient()
		local key = tostring(client.UserId)
		board[key] = { Score = 0, Kills = 0, Name = "P" .. key }
		table.insert(active, client)
		for _, other in active do
			board[tostring(other.UserId)].Score = cycle
			board[tostring(other.UserId)].Kills = cycle % 7
		end
		if #active > 6 then
			local leaving = table.remove(active, 1)
			board[tostring(leaving.UserId)] = nil
			rt.RemoveClient(leaving)
		end
		rt.Frame(cycle % 2 == 0)
	end
	rt.Settle()
	verify(rt, { { Name = "Leaderboard" } })

	-- 6 entries x (entry + Score + Kills) = 18 live ids; anything near the
	-- 450 ever defined would mean frees aren't happening.
	local live = liveCount(observer, "Leaderboard")
	check(live <= 18, "observer holds " .. live .. " live ids, expected <= 18")
	check(observer.TapState.Defines > 300, "expected many defines over the churn")
	local newest = rt.Clients[#rt.Clients]
	check(liveCount(newest, "Leaderboard") == live,
		"newest client's snapshot ids (" .. liveCount(newest, "Leaderboard") .. ") should match observer (" .. live .. ")")
end)

test("player keyed streams: per-player data, stream destroyed and re-made", function()
	local rt = newRuntime()
	local function template()
		return { Coins = 0, Stats = { Level = 1, XP = 0 }, Inventory = {} }
	end
	rt.Server.Players.PlayerAdded:Connect(function(player)
		rt.DataStream:MakeKeyedStream("PlayerData", player, template(), { Targets = { player } })
	end)
	local a = rt.AddClient()
	local b = rt.AddClient()
	rt.Settle()
	check(a.Ready and b.Ready, "clients not ready")

	local data = rt.DataStream.PlayerData
	for tick = 1, 10 do
		data[a.Player].Coins = tick * 10
		data[a.Player].Stats.XP = tick
		data[b.Player].Stats.Level = tick
		data[b.Player].Inventory:Insert({ Id = tick, Durability = 100 })
		rt.Frame()
	end
	data[b.Player].Inventory[2].Durability = 50
	data[b.Player].Inventory:Remove(1)
	rt.Frame()
	verify(rt, { { Name = "PlayerData", Player = true } })
	check(a.DataStream.PlayerData[b.Player] == nil, "a must not receive b's data")

	-- destroy and re-make a's stream: ids clear, then get re-defined
	data[a.Player]:Destroy()
	rt.Settle()
	check(liveCount(a, "PlayerData") == 0, "ids should clear when the stream is destroyed, have " .. liveCount(a, "PlayerData"))
	check(a.DataStream.PlayerData[a.Player] == nil, "destroyed stream should be gone on the client")
	rt.DataStream:MakeKeyedStream("PlayerData", a.Player, { Coins = 5, Stats = { Level = 2, XP = 0 }, Inventory = {} },
		{ Targets = { a.Player } })
	rt.Settle()
	data[a.Player].Coins = 6
	data[a.Player].Stats.XP = 1
	rt.Settle()
	verify(rt, { { Name = "PlayerData", Player = true } })

	-- leaving destroys a Player keyed stream
	rt.RemoveClient(b)
	rt.Settle()
	check(data[b.Player] == nil, "b's stream should be destroyed when b leaves")
end)

test("Instance keys and values (inline paths, repairs)", function()
	local rt = newRuntime()
	local partA, partB = rt.NewPart("A"), rt.NewPart("B")
	rt.DataStream:MakeStream("World", { Owners = {}, Focus = false }, { Default = true })
	rt.AddClient()
	rt.Settle()

	local world = rt.DataStream.World
	world.Owners = { [partA] = { Health = 100 }, [partB] = { Health = 50 } }
	rt.Frame()
	world.Owners[partA].Health = 90 -- path through an Instance key: sent inline
	world.Focus = partB
	rt.Frame()
	world.Owners[partB] = nil
	world.Owners[partA].Health = 80
	rt.Settle()
	verify(rt, { { Name = "World" } })
end)

test("arrays with an Instance before other elements", function()
	local rt = newRuntime()
	local part = rt.NewPart("Sword")
	rt.DataStream:MakeStream("Loadout", { Slots = {} }, { Default = true })
	rt.AddClient()
	rt.Settle()

	rt.DataStream.Loadout.Slots = { part, "Shield", { Name = "Bow" } }
	rt.Frame()
	rt.DataStream.Loadout.Mixed = { "a", part, "b", part }
	rt.Settle()
	verify(rt, { { Name = "Loadout" } })

	-- and in a snapshot for a client that joins afterwards
	rt.AddClient()
	rt.Settle()
	verify(rt, { { Name = "Loadout" } })
end)

test("global root write frees ids for dropped keys", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Config", { A = { X = 1 }, B = { Y = 2 } }, { Default = true })
	local client = rt.AddClient()
	rt.Settle()

	rt.DataStream.Config.A.X = 2
	rt.DataStream.Config.B.Y = 3
	rt.Frame()
	check(liveCount(client, "Config") == 2, "expected 2 live ids, got " .. liveCount(client, "Config"))
	rt.DataStream.Config:Set({ A = { X = 5 } })
	rt.Settle()
	verify(rt, { { Name = "Config" } })
	check(liveCount(client, "Config") == 1, "B.Y's id should be freed, live = " .. liveCount(client, "Config"))
end)

-- Server listeners run inside the write that fired them. Their own writes
-- must still reach clients after it.

test("server Changed listener that clamps the value it heard", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Shop", { Coins = 0 }, { Default = true })
	rt.AddClient()
	rt.Settle()

	local shop = rt.DataStream.Shop
	shop.Coins:Changed(function(new)
		if new > 100 then
			shop.Coins = 100
		end
	end)

	shop.Coins = 150
	rt.Settle()
	check(shop.Coins:Get() == 100, "listener should clamp Coins to 100 after a set")
	verify(rt, { { Name = "Shop" } }, "after set:")

	shop.Coins:Set(200)
	rt.Settle()
	check(shop.Coins:Get() == 100, "listener should clamp Coins to 100 after :Write")
	verify(rt, { { Name = "Shop" } }, "after :Write:")
end)

test("server ChildAdded/ChildRemoved listeners that write back", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Lobby", { Rooms = {}, Channels = { General = { Topic = "hi" } } }, { Default = true })
	rt.AddClient()
	rt.Settle()

	local lobby = rt.DataStream.Lobby
	-- new rooms always start closed, whatever they were created with
	lobby.Rooms:ChildAdded(function(key)
		lobby.Rooms[key].Open = false
	end)
	-- General can't be removed
	lobby.Channels:ChildRemoved(function(key, old)
		if key == "General" then
			lobby.Channels.General = old
		end
	end)

	lobby.Rooms.Arena = { Open = true }
	rt.Settle()
	check(lobby.Rooms.Arena.Open:Get() == false, "ChildAdded listener should close the new room")
	verify(rt, { { Name = "Lobby" } }, "after add:")

	lobby.Channels.General = nil
	rt.Settle()
	check(lobby.Channels.General.Topic:Get() == "hi", "ChildRemoved listener should restore General")
	verify(rt, { { Name = "Lobby" } }, "after remove:")
end)

test("server Changed listeners that Insert/Remove during an array op", function()
	local rt = newRuntime()
	rt.DataStream:MakeStream("Feed", { Log = { "a", "b" }, Recent = { 1, 2, 3 } }, { Default = true })
	rt.AddClient()
	rt.Settle()

	local feed = rt.DataStream.Feed
	-- each append also puts a marker at the front; the guard stops the
	-- marker's own Insert from adding another
	local inserting = false
	feed.Log:Changed(function(new, old)
		if inserting or #new <= #old then return end
		inserting = true
		feed.Log:Insert(1, "marker")
		inserting = false
	end)
	-- Recent keeps the 3 newest entries
	feed.Recent:Changed(function(new)
		if #new > 3 then
			feed.Recent:Remove(1)
		end
	end)

	feed.Log:Insert("c")
	rt.Settle()
	check(Runtime.DeepEqual(feed.Log:Get(), { "marker", "a", "b", "c" }), "Log should be marker, a, b, c")
	verify(rt, { { Name = "Feed" } }, "after Insert:")

	feed.Recent:Insert(4)
	feed.Recent:Insert(5)
	rt.Settle()
	check(Runtime.DeepEqual(feed.Recent:Get(), { 3, 4, 5 }), "Recent should be trimmed to 3, 4, 5")
	verify(rt, { { Name = "Feed" } }, "after trim:")
end)

------------------------------------------------------------------ v3 targets and keys

-- Epoch of the unkeyed stream a client holds under a name, from the wire.
local function epochOf(client, name)
	return client.TapState.Slots[name .. "|nil"]
end

test("Default streams reach every player and late joiners; others only their targets", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local shared = rt.DataStream:MakeStream("Shared", { V = 1 }, { Default = true })
	local private = rt.DataStream:MakeStream("Private", { V = 1 }, { Targets = { a.Player } })
	rt.Settle()
	check(a.DataStream.Shared ~= nil and a.DataStream.Private ~= nil, "a should have both streams")
	shared.V = 2
	private.V = 2
	local b = rt.AddClient()
	rt.Settle()
	check(b.DataStream.Shared ~= nil and b.DataStream.Shared.V:Get() == 2, "a late joiner should get the Default stream")
	check(b.DataStream.Private == nil, "a late joiner should not get a targeted stream")
	verify(rt, { { Name = "Shared" }, { Name = "Private" } })
end)

test("targets added and removed with writes in flight", function()
	local rt = newRuntime()
	local a, b = rt.AddClient(), rt.AddClient()
	rt.Settle()
	local feed = rt.DataStream:MakeStream("Feed", { Count = 0, Log = {} })
	for round = 1, 40 do
		local client = if round % 2 == 0 then a else b
		feed.Count = round
		if feed:HasTarget(client.Player) then
			feed.Log:Insert("r" .. round)
			feed:RemoveTarget(client.Player)
			feed.Count += 1
		else
			feed:AddTarget(client.Player)
			feed.Log:Insert("a" .. round)
		end
		if #feed.Log:Get() > 5 then
			feed.Log:Remove(1)
		end
		rt.Frame(round % 3 == 0)
		verify(rt, { { Name = "Feed" } }, "round " .. round .. ":")
	end
	rt.Settle()
	verify(rt, { { Name = "Feed" } })
end)

test("removed and added back in one frame: same handle, no events, latest writes", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local status = rt.DataStream:MakeStream("Status", { Mode = "idle", Score = 1 }, { Targets = { a.Player } })
	rt.Settle()
	local handle = a.DataStream.Status
	local added, removed, scoreChanges = 0, 0, 0
	a.DataStream.StreamAdded:Connect(function() added += 1 end)
	a.DataStream.StreamRemoved:Connect(function() removed += 1 end)
	handle.Score:Changed(function() scoreChanges += 1 end)

	status.Mode = "busy"
	status:RemoveTarget(a.Player)
	status.Mode = "away"
	status:AddTarget(a.Player)
	status.Mode = "back"
	rt.Settle()
	check(a.DataStream.Status == handle, "the client handle should stay the same")
	check(handle.Mode:Get() == "back", "Mode should be 'back', got " .. tostring(handle.Mode:Get()))
	check(added == 0 and removed == 0, "expected no StreamAdded/StreamRemoved, got " .. added .. "/" .. removed)
	check(scoreChanges == 0, "Score didn't change, but Changed fired " .. scoreChanges .. " times")
	check(a.TapState.Unsubscribes == 0, "a same-frame re-add shouldn't send an unsubscribe")
	verify(rt, { { Name = "Status" } })
end)

test("switching between two streams of one name in a frame: one snapshot, one Changed per value", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local red = rt.DataStream:MakeStream("Team", { Name = "Red", Score = 3, Roster = { "x" } }, { Targets = { a.Player } })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue", Score = 7, Roster = { "y", "z" } })
	rt.Settle()
	red.Score = 4
	rt.Settle()

	local team = a.DataStream.Team
	check(team ~= nil and team.Name:Get() == "Red", "a should start on Red")
	local scores, names, added, removed = {}, 0, 0, 0
	team.Score:Changed(function(new, old) table.insert(scores, { new, old }) end)
	team.Name:Changed(function() names += 1 end)
	a.DataStream.StreamAdded:Connect(function() added += 1 end)
	a.DataStream.StreamRemoved:Connect(function() removed += 1 end)

	red.Score = 5
	red:RemoveTarget(a.Player)
	blue.Score = 8
	blue:AddTarget(a.Player)
	blue.Score = 9
	rt.Settle()

	local spec = { { Name = "Team", Handles = { red, blue } } }
	verify(rt, spec)
	check(a.DataStream.Team == team, "the held handle should now read Blue")
	check(team.Name:Get() == "Blue", "Name should be Blue")
	check(#scores == 1 and scores[1][1] == 9 and scores[1][2] == 4,
		"expected one Score change 4 -> 9, got " .. #scores)
	check(names == 1, "expected one Name change, got " .. names)
	check(added == 0 and removed == 0, "a switch shouldn't fire StreamAdded/StreamRemoved")
	check(a.TapState.Unsubscribes == 0, "a switch should send only the new snapshot")
	check(liveCount(a, "Team") == 1, "only Blue's ids should be live, have " .. liveCount(a, "Team"))

	red.Score = 100
	blue.Roster:Insert("w")
	rt.Settle()
	verify(rt, spec, "after switch:")
	check(team.Score:Get() == 9, "Red's writes must not reach a")
end)

test("Destroy: clients drop the stream, and the name can be made again", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local round = rt.DataStream:MakeStream("Round", { N = 1 }, { Default = true })
	rt.Settle()
	local handle = a.DataStream.Round
	local removed = {}
	a.DataStream.StreamRemoved:Connect(function(name) table.insert(removed, name) end)

	round.N = 2
	round:Destroy()
	rt.Settle()
	check(a.DataStream.Round == nil, "the client lookup should be nil after Destroy")
	check(next(handle:Get()) == nil, "a held handle should read empty")
	check(#removed == 1 and removed[1] == "Round", "StreamRemoved should fire once")
	check(rt.DataStream.Round == nil, "the server lookup should be nil after Destroy")
	expectError(function() round.N = 3 end, "destroyed")

	rt.DataStream:MakeStream("Round", { N = 10 }, { Default = true })
	rt.AddClient()
	rt.Settle()
	check(a.DataStream.Round == handle and handle.N:Get() == 10, "the remade stream should reach the same handle")
	verify(rt, { { Name = "Round" } })
end)

test("one stream per name and key per player; a name keeps its shape; misuse errors and leaves nothing behind", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local red = rt.DataStream:MakeStream("Team", { Name = "Red" }, { Targets = { a.Player } })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue" })
	expectError(function() blue:AddTarget(a.Player) end, "already holds a stream named Team")
	expectError(function() return rt.DataStream.Team end, "several streams are named Team")

	local solo = rt.DataStream:MakeStream("Solo", { V = 1 }, { Targets = { a.Player } })
	expectError(function()
		rt.DataStream:MakeStream("Solo", { V = 2 }, { Targets = { a.Player } })
	end, "already holds a stream named Solo")
	check(rt.DataStream.Solo == solo, "a failed MakeStream must not register a stream")

	expectError(function() rt.DataStream:MakeKeyedStream("Team", a.Player, {}) end, "'Team' is an unkeyed stream name")
	expectError(function() rt.DataStream:MakeStream("MakeStream", {}) end, "DataStream has a member with that name")
	expectError(function() rt.DataStream:MakeStream("Odd", {}, { Bogus = true }) end, "unknown stream option 'Bogus'")
	expectError(function() rt.DataStream:MakeStream("Odd", {}, { Key = a.Player }) end, "unknown stream option 'Key'")
	expectError(function() rt.DataStream:MakeKeyedStream("Odd", nil, {}) end, "needs a key")
	expectError(function() rt.DataStream:MakeKeyedStream("Odd", {}, {}) end, "can't be a table")
	expectError(function() return rt.DataStream.Nope end, "WaitForStream")
	expectError(function() rt.DataStream.Team = {} end, "can't assign")

	-- the same key under another name, and another key under the same name, are fine
	rt.DataStream:MakeKeyedStream("Loadout", a.Player, { Slot = 1 }, { Targets = { a.Player } })
	rt.DataStream:MakeKeyedStream("Loadout", "spare", { Slot = 2 }, { Targets = { a.Player } })
	expectError(function() rt.DataStream:MakeStream("Loadout", {}) end, "'Loadout' is a keyed stream name")
	expectError(function() rt.DataStream:WaitForStream("Loadout") end, "'Loadout' is a keyed stream name")
	expectError(function() rt.DataStream:WaitForStream("Solo", "x") end, "'Solo' is an unkeyed stream name")

	-- a name keeps its shape after its last stream is gone
	local temp = rt.DataStream:MakeKeyedStream("Temp", "a", { V = 1 })
	temp:Destroy()
	expectError(function() rt.DataStream:MakeStream("Temp", {}) end, "'Temp' is a keyed stream name")
	rt.DataStream:MakeKeyedStream("Temp", "b", { V = 2 })
	red:RemoveTarget(a.Player)
	blue:AddTarget(a.Player)
	rt.Settle()
	check(a.DataStream.Team.Name:Get() == "Blue", "a should be on Blue")
	check(a.DataStream.Loadout[a.Player].Slot:Get() == 1 and a.DataStream.Loadout.spare.Slot:Get() == 2,
		"both Loadout keys should reach a")
	verify(rt, { { Name = "Team", Handles = { red, blue } }, { Name = "Solo" } })
end)

test("Instance keyed streams: replicated, arriving late, streamed out and back, destroyed", function()
	local rt = newRuntime({ RealInstances = true })
	local a = rt.AddClient()
	rt.Settle()
	local added, removed = {}, {}
	a.DataStream.StreamAdded:Connect(function(name, key) table.insert(added, key) end)
	a.DataStream.StreamRemoved:Connect(function(name, key) table.insert(removed, key) end)

	local function newModel(name, parent)
		local model = rt.NewInstance("Model", name, rt.Server)
		rt.InstanceState[model].RuntimeCreated = true
		rt.SetParent(model, parent)
		return model
	end

	-- replicated before the stream is made
	local npc = newModel("Npc", rt.Server.ReplicatedStorage)
	local npcHealth = rt.DataStream:MakeKeyedStream("Health", npc, { Value = 100 }, { Targets = { a.Player } })
	rt.Settle()
	local clientNpc = a.World.ReplicatedStorage:FindFirstChild("Npc")
	check(clientNpc ~= nil and clientNpc ~= npc, "the client should have its own copy of Npc")
	check(a.DataStream.Health[clientNpc] ~= nil and a.DataStream.Health[clientNpc].Value:Get() == 100,
		"lookup by the client's Instance")
	check(#added == 1 and added[1] == clientNpc, "StreamAdded should carry the client's Instance")
	check(rt.DataStream.Health[npc] == npcHealth, "server lookup by key")

	-- made before its key reaches the client (Workspace doesn't replicate here)
	local boss = newModel("Boss", rt.Server.Workspace)
	local bossHealth = rt.DataStream:MakeKeyedStream("Health", boss, { Value = 500 }, { Targets = { a.Player } })
	bossHealth.Value = 450
	npcHealth.Target = boss
	rt.Settle()
	check(#added == 1, "no StreamAdded until the key replicates")
	check(rt.Errors[1] == nil, "errors: " .. tostring(rt.Errors[1]))
	rt.SetParent(boss, rt.Server.ReplicatedStorage)
	bossHealth.Value = 400
	rt.Settle()
	local clientBoss = a.World.ReplicatedStorage:FindFirstChild("Boss")
	check(clientBoss ~= nil, "Boss should replicate")
	check(#added == 2 and added[2] == clientBoss, "StreamAdded once the key arrives")
	check(a.DataStream.Health[clientBoss].Value:Get() == 400, "Boss health should be 400")
	check(a.DataStream.Health[clientNpc].Target:Get() == clientBoss, "an Instance value resolves when it arrives")

	-- streamed out and back in: the same stream, now under the new copy
	rt.StreamOut(npc, a)
	npcHealth.Value = 90
	rt.Settle()
	rt.StreamIn(npc, a)
	rt.Settle()
	local returned = a.World.ReplicatedStorage:FindFirstChild("Npc")
	check(returned ~= nil and returned ~= clientNpc, "Npc should come back as a new object")
	check(a.DataStream.Health[returned].Value:Get() == 90, "lookup by the returned Instance")
	check(#added == 2, "streaming back in isn't a new stream")

	-- destroying the key destroys the stream everywhere
	boss:Destroy()
	rt.Settle()
	check(rt.DataStream.Health[boss] == nil, "the server stream should go with its key")
	check(#removed == 1 and removed[1] == clientBoss, "StreamRemoved with the key, got " .. #removed)
	check(a.DataStream.Health[clientBoss] == nil, "the client stream should go with its key")
	expectError(function() bossHealth.Value = 1 end, "destroyed")
	check(#rt.Errors == 0, "errors: " .. tostring(rt.Errors[1]))
end)

test("a key that never replicates errors when targeted; unparented keys are fine", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local secret = rt.NewInstance("Folder", "Secret", rt.Server)
	rt.SetParent(secret, rt.Server.ServerStorage)
	expectError(function()
		rt.DataStream:MakeKeyedStream("Vault", secret, { Gold = 1 }, { Targets = { a.Player } })
	end, "never replicates to clients")
	expectError(function()
		rt.DataStream:MakeKeyedStream("Vault", secret, { Gold = 1 }, { Default = true })
	end, "never replicates to clients")
	local vault = rt.DataStream:MakeKeyedStream("Vault", secret, { Gold = 1 })
	expectError(function() vault:AddTarget(a.Player) end, "never replicates to clients")
	check(rt.DataStream.Vault[secret] == vault, "an untargeted server only stream is fine")

	local loose = rt.NewInstance("Model", "Loose", rt.Server)
	local looseStream = rt.DataStream:MakeKeyedStream("Vault", loose, { Gold = 2 }, { Targets = { a.Player } })
	rt.Settle()
	check(looseStream:HasTarget(a.Player), "an unparented key can be targeted")
end)

test("Player keyed streams go when the key player leaves", function()
	local rt = newRuntime()
	local a, b = rt.AddClient(), rt.AddClient()
	rt.Settle()
	-- b spectates a: keyed by a, sent to b
	local spectate = rt.DataStream:MakeKeyedStream("Spectate", a.Player, { Health = 100 }, { Targets = { b.Player } })
	rt.Settle()
	check(b.DataStream.Spectate[a.Player] ~= nil, "b should see a's Spectate stream")
	spectate.Health = 50
	rt.RemoveClient(a)
	rt.Settle()
	check(b.DataStream.Spectate[a.Player] == nil, "b's copy should go when a leaves")
	check(rt.DataStream.Spectate[a.Player] == nil, "the server stream should go when a leaves")
	check(#rt.Errors == 0, "errors: " .. tostring(rt.Errors[1]))
end)

test("GetData only serves streams the player receives", function()
	local rt = newRuntime()
	local a, b = rt.AddClient(), rt.AddClient()
	rt.Settle()
	rt.DataStream:MakeStream("Secret", { Code = 42 }, { Targets = { a.Player } })
	rt.DataStream:MakeStream("Open", { V = 1 }, { Default = true })
	rt.Settle()
	local folder = rt.Server.ReplicatedStorage:FindFirstChild("_TABLE_REPLICATION_REMOTES")
	local getData = rt.InstanceState[folder:FindFirstChild("FunctionGetData")].Props.OnServerInvoke
	local epoch = epochOf(a, "Secret")
	check(epoch ~= nil, "a should hold Secret")

	check(getData(a.Player, epoch)[2].Code == 42, "a can re-sync Secret")
	check(getData(b.Player, epoch) == nil, "b must not get Secret by its epoch")
	local initial = getData(b.Player)
	check(initial.Secret == nil and initial.Open ~= nil, "b's initial fetch must have Open and not Secret")
	check(getData(b.Player, "junk") == nil and getData(b.Player, {}) == nil and getData(b.Player, 1e9) == nil,
		"bad epochs get nothing")
end)

test("a re-sync reply that arrives after a switch is ignored", function()
	local rt = newRuntime({
		Patch = function(path, source)
			if path:match("Client/Apply%.luau$") then
				local anchor = "function Apply:Batch(mirror, header : buffer, start : number, items : { any }?) : boolean\n"
				local start, finish = source:find(anchor, 1, true)
				assert(start, "Apply:Batch anchor not found")
				source = source:sub(1, finish)
					.. "    if _G.DataStreamFailBatch and _G.DataStreamFailBatch(mirror) then return false end\n"
					.. source:sub(finish + 1)
			end
			return source
		end,
	})
	local a = rt.AddClient()
	rt.Settle()
	local red = rt.DataStream:MakeStream("Team", { Name = "Red" }, { Targets = { a.Player } })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue" })
	rt.Settle()

	-- Red's next batch fails on the client, which asks for a fresh Red snapshot.
	_G.DataStreamFailBatch = function(mirror)
		_G.DataStreamFailBatch = nil
		return true
	end
	red.Score = 1
	rt.Frame()
	check(#rt.ServerInbound == 1, "the client should be re-syncing")
	-- The server answers with Red, then switches a to Blue; the answer lands last.
	a.HoldResults = true
	rt.ProcessServerInbound()
	red:RemoveTarget(a.Player)
	blue:AddTarget(a.Player)
	rt.Settle()
	check(a.DataStream.Team.Name:Get() == "Blue", "a should be on Blue")
	a.HoldResults = false
	rt.Settle()
	_G.DataStreamFailBatch = nil
	check(a.DataStream.Team.Name:Get() == "Blue", "a stale re-sync reply must not undo the switch")
	check(#rt.Errors == 0, "errors: " .. tostring(rt.Errors[1]))
end)

------------------------------------------------------------------ batches and observers

test("client listeners fire once per update and see all of it", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local wallet = rt.DataStream:MakeStream("Wallet", { Coins = 0, Gems = 0, Items = {} }, { Default = true })
	rt.Settle()

	local mine = a.DataStream.Wallet
	local rootCalls, coinCalls, gemsSeen = 0, 0, nil
	mine:Changed(function()
		rootCalls += 1
	end)
	mine.Coins:Changed(function()
		coinCalls += 1
		gemsSeen = mine.Gems:Get()
	end)

	wallet.Coins = 10
	wallet.Gems = 5
	wallet.Items:Insert("Sword")
	wallet.Coins += 1
	rt.Settle()
	verify(rt, { { Name = "Wallet" } })
	check(rootCalls == 1, "the root should change once per update, got " .. rootCalls)
	check(coinCalls == 1, "Coins should change once, got " .. coinCalls)
	check(gemsSeen == 5, "a listener should see the whole update, Gems was " .. tostring(gemsSeen))
end)

test("server Batch: many writes, one update; an error sends nothing", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local scores = {}
	for index = 1, 200 do
		scores["p" .. index] = { Score = index }
	end
	local board = rt.DataStream:MakeStream("Board", { Scores = scores, Round = 1 }, { Default = true })
	rt.Settle()
	local scoreCalls = 0
	a.DataStream.Board.Scores:Changed(function()
		scoreCalls += 1
	end)

	board:Batch(function()
		for id in board.Scores:Get() do
			board.Scores[id].Score = 0
		end
		board.Round += 1
	end)
	rt.Settle()
	verify(rt, { { Name = "Board" } })
	check(scoreCalls == 1, "Scores should change once on the client, got " .. scoreCalls)
	check(a.DataStream.Board.Scores.p7.Score:Get() == 0, "the reset should reach the client")

	local calls = a.Stats.EventCalls
	expectError(function()
		board:Batch(function()
			board.Round = 99
			error("abort")
		end)
	end, "abort")
	rt.Settle()
	check(board.Round:Get() == 2 and a.DataStream.Board.Round:Get() == 2, "a failed batch applies nothing")
	check(a.Stats.EventCalls == calls, "a failed batch sends nothing")
end)

test("Observe and Each on client streams follow changes, a switch and removal", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local red = rt.DataStream:MakeStream("Team", { Name = "Red", Members = { Ann = true } }, { Targets = { a.Player } })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue", Members = { Bo = true, Cy = true } })
	rt.Settle()

	local team = a.DataStream.Team
	local names, live = {}, {}
	team.Name:Observe(function(name)
		table.insert(names, tostring(name))
	end)
	team.Members:Each(function(member)
		live[member] = true
		return function()
			live[member] = nil
		end
	end)
	local function members()
		local list = {}
		for member in live do
			table.insert(list, member)
		end
		table.sort(list)
		return table.concat(list, ",")
	end
	check(members() == "Ann" and names[1] == "Red", "initial: " .. members() .. " / " .. table.concat(names, ","))

	red.Members.Dee = true
	red.Members.Ann = nil
	rt.Settle()
	check(members() == "Dee", "after add and remove: " .. members())

	red:RemoveTarget(a.Player)
	blue:AddTarget(a.Player)
	rt.Settle()
	check(members() == "Bo,Cy", "after the switch: " .. members())
	check(table.concat(names, ",") == "Red,Blue", "names: " .. table.concat(names, ","))

	blue:RemoveTarget(a.Player)
	rt.Settle()
	check(members() == "", "after removal: " .. members())
	check(names[#names] == "nil", "Name should be nil once removed, got " .. names[#names])
	check(#rt.Errors == 0, "errors: " .. tostring(rt.Errors[1]))
end)

------------------------------------------------------------------ observing streams

test("ObserveStreams: streams held on join, added, removed, re-keyed, switched, disconnected", function()
	local rt = newRuntime({ RealInstances = true })
	local function newModel(name)
		local model = rt.NewInstance("Model", name, rt.Server)
		rt.InstanceState[model].RuntimeCreated = true
		rt.SetParent(model, rt.Server.ReplicatedStorage)
		return model
	end
	local m1, m2 = newModel("M1"), newModel("M2")
	rt.DataStream:MakeKeyedStream("Health", m1, { Value = 1 }, { Default = true })
	rt.DataStream:MakeKeyedStream("Health", m2, { Value = 2 }, { Default = true })
	rt.DataStream:MakeStream("Round", { N = 1 }, { Default = true })
	rt.Settle()

	-- The player joins with the streams already there; game code connects afterwards.
	local a = rt.AddClient()
	rt.Settle()
	check(a.Ready, "client not ready")
	local lateAdded = 0
	a.DataStream.StreamAdded:Connect(function()
		lateAdded += 1
	end)

	local calls, cleanups = {}, {}
	local connection = a.DataStream:ObserveStreams("Health", function(key, stream)
		table.insert(calls, { Key = key, Value = stream.Value:Get() })
		return function()
			table.insert(cleanups, key)
		end
	end)
	local rounds = {}
	a.DataStream:ObserveStreams("Round", function(key, stream)
		table.insert(rounds, { Key = key, N = stream.N:Get() })
	end)

	local clientM1 = a.World.ReplicatedStorage:FindFirstChild("M1")
	local clientM2 = a.World.ReplicatedStorage:FindFirstChild("M2")
	check(clientM1 and clientM2 and clientM1 ~= m1, "the client should have its own copies of the models")
	check(#calls == 2, "expected a call per Health stream held on join, got " .. #calls)
	local byKey = {}
	for _, call in calls do
		byKey[call.Key] = call.Value
	end
	check(byKey[clientM1] == 1 and byKey[clientM2] == 2, "calls should carry the client's Instances and working handles")
	check(#rounds == 1 and rounds[1].Key == nil and rounds[1].N == 1, "an unkeyed stream is one call with key nil")
	rt.Settle()
	check(lateAdded == 0, "StreamAdded connected after joining hears nothing, which is why ObserveStreams exists")

	-- A key destroyed: its cleanup, once.
	m1:Destroy()
	rt.Settle()
	check(#cleanups == 1 and cleanups[1] == clientM1, "expected one cleanup for M1, got " .. #cleanups)

	-- A stream added later: one more call.
	local m3 = newModel("M3")
	rt.DataStream:MakeKeyedStream("Health", m3, { Value = 3 }, { Default = true })
	rt.Settle()
	check(#calls == 3 and calls[3].Value == 3 and calls[3].Key == a.World.ReplicatedStorage:FindFirstChild("M3"),
		"expected one call for M3")

	-- Streamed out and back in: cleanup for the old Instance, a call with the new one.
	rt.StreamOut(m2, a)
	rt.Settle()
	rt.StreamIn(m2, a)
	rt.Settle()
	local returnedM2 = a.World.ReplicatedStorage:FindFirstChild("M2")
	check(returnedM2 ~= nil and returnedM2 ~= clientM2, "M2 should come back as a new object")
	check(#cleanups == 2 and cleanups[2] == clientM2, "expected a cleanup for the old M2")
	check(#calls == 4 and calls[4].Key == returnedM2 and calls[4].Value == 2, "expected a call with the returned M2")

	-- A switch keeps the handle: no cleanup and no new call.
	local red = rt.DataStream:MakeStream("Team", { Name = "Red" }, { Targets = { a.Player } })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue" })
	rt.Settle()
	local teamCalls, teamCleanups = 0, 0
	a.DataStream:ObserveStreams("Team", function()
		teamCalls += 1
		return function()
			teamCleanups += 1
		end
	end)
	red:RemoveTarget(a.Player)
	blue:AddTarget(a.Player)
	rt.Settle()
	check(teamCalls == 1 and teamCleanups == 0, "a switch is not a new stream: calls " .. teamCalls .. ", cleanups " .. teamCleanups)
	blue:RemoveTarget(a.Player)
	rt.Settle()
	check(teamCleanups == 1, "removal runs the cleanup")

	-- A callback that yields and returns its cleanup after its stream is gone: it runs at once.
	local m4 = newModel("M4")
	rt.DataStream:MakeKeyedStream("Mana", m4, { Value = 9 }, { Default = true })
	rt.Settle()
	local waiting, lateCleanup = nil, false
	a.DataStream:ObserveStreams("Mana", function()
		waiting = coroutine.running()
		coroutine.yield()
		return function()
			lateCleanup = true
		end
	end)
	check(waiting ~= nil, "the Mana callback should have started")
	m4:Destroy()
	rt.Settle()
	task.spawn(waiting)
	check(lateCleanup, "a cleanup returned after its stream went should run right away")

	-- Disconnect: the remaining cleanups run, and nothing is called after.
	connection:Disconnect()
	check(#cleanups == 4, "disconnect should clean up M3 and M2, cleanups " .. #cleanups)
	rt.DataStream:MakeKeyedStream("Health", newModel("M5"), { Value = 5 }, { Default = true })
	rt.Settle()
	check(#calls == 4, "no calls after Disconnect")
	check(#rt.Errors == 0, "errors: " .. tostring(rt.Errors[1]))
end)

test("streams take plain data: a leaf errors at the write and nothing is sent", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local Counter = {}
	Counter.__index = Counter
	local stream = rt.DataStream:MakeStream("Shelf", { Items = {} }, { Default = true })
	rt.Settle()
	local calls = a.Stats.EventCalls
	expectError(function()
		stream.Items.Thing = setmetatable({ Count = 1 }, Counter)
	end, "DataState(Shelf).Items.Thing: can't store a leaf")
	expectError(function()
		stream.Items:Set({ Nested = { setmetatable({}, Counter) } })
	end, "can't store a leaf")
	expectError(function()
		rt.DataStream:MakeStream("Bad", { Thing = setmetatable({}, Counter) })
	end, "can't store a leaf")
	rt.Settle()
	check(next(stream.Items:Get()) == nil, "nothing should be written")
	check(a.Stats.EventCalls == calls, "nothing should be sent")
	verify(rt, { { Name = "Shelf" } })
end)

test("a flush Roblox drops goes out a frame later, and later writes keep going out", function()
	local rt = newRuntime()
	local a = rt.AddClient()
	rt.Settle()
	local game = rt.DataStream:MakeStream("Game", { Round = 1 }, { Default = true })
	rt.Settle()

	rt.DropDefers = true
	game.Round = 2
	local late = rt.DataStream:MakeStream("Late", { Open = true }, { Targets = { a.Player } })
	rt.DropDefers = false
	rt.Settle()
	verify(rt, { { Name = "Game" }, { Name = "Late" } }, "dropped")
	check(a.DataStream.Game.Round:Get() == 2, "the write should reach the client")

	game.Round = 3
	late.Open = false
	rt.Settle()
	verify(rt, { { Name = "Game" }, { Name = "Late" } }, "after")

	-- Nothing dropped: one update per frame, no extra flush.
	local calls = a.Stats.EventCalls
	for round = 4, 13 do
		game.Round = round
		rt.Frame()
	end
	rt.Settle()
	check(a.Stats.EventCalls - calls == 10, "expected 10 updates, got " .. (a.Stats.EventCalls - calls))
end)

test("a stream that can't be sent costs the others nothing, and goes out whole with its next write", function()
	local rt = newRuntime({
		Patch = function(path, source)
			if path:match("Server/Transport%.luau$") then
				local patched, count = source:gsub("local function walk%b()\n",
					"%0        if targetValue == \"unsendable\" then error(\"unsendable value\") end\n")
				assert(count == 1, "walk not found")
				return patched
			end
			return source
		end,
	})
	local a, b = rt.AddClient(), rt.AddClient()
	rt.Settle()
	local first = rt.DataStream:MakeStream("First", { N = 0 }, { Default = true })
	local broken = rt.DataStream:MakeStream("Broken", { Slot = { N = 0 }, Other = 0 }, { Default = true })
	local last = rt.DataStream:MakeStream("Last", { N = 0 }, { Default = true })
	rt.Settle()
	local changes = {}
	a.DataStream.Broken.Slot.N:Changed(function(new)
		table.insert(changes, new)
	end)

	first.N = 1
	broken.Slot.N = 1
	broken.Other = "unsendable"
	broken.Slot.Late = true
	last.N = 1
	rt.Frame()
	check(#rt.Errors == 1 and rt.Errors[1]:find("Broken", 1, true) and rt.Errors[1]:find("unsendable value", 1, true),
		"expected one error that names the stream, got " .. #rt.Errors .. ": " .. tostring(rt.Errors[1]))
	-- Joining and being added now, with the bad value still in the stream.
	local late = rt.AddClient()
	rt.Settle()
	check(late.Ready, "a joining player should still load")
	local held = rt.DataStream:MakeStream("Held", { Bad = "unsendable" }, { Targets = { b.Player } })
	last.N = 2
	rt.Settle()
	check(#rt.Errors == 3, "expected an error each for the join and the new target, got " .. #rt.Errors)
	table.clear(rt.Errors)
	verify(rt, { { Name = "First" }, { Name = "Last" } }, "others")
	held.Bad = nil

	-- The failed update defined path ids no client heard of.
	broken.Other = 1
	broken.Slot.Late = false
	rt.Settle()
	broken.Slot.Late = nil
	broken.Slot.N = 2
	rt.Settle()
	verify(rt, { { Name = "First" }, { Name = "Broken" }, { Name = "Last" }, { Name = "Held" } }, "after")
	check(#changes == 2 and changes[1] == 1 and changes[2] == 2, "the client should see N go to 1, then 2")
	check(b.DataStream.Broken.Other:Get() == 1, "every client should have it")
end)

------------------------------------------------------------------ fuzz

local KEYS = { "a", "b", "c", 1, 2, 3, 101, 102 }

local function randomTree(rng, depth, parts)
	if depth == 0 or rng:NextNumber() < 0.3 then
		if parts and rng:NextNumber() < 0.05 then
			return parts[rng:NextInteger(1, #parts)]
		end
		return rng:NextInteger(0, 9)
	end
	local tree = {}
	for _ = 1, rng:NextInteger(0, 3) do
		tree[KEYS[rng:NextInteger(1, #KEYS)]] = randomTree(rng, depth - 1, parts)
	end
	return tree
end

local function tablePaths(value, path, out)
	table.insert(out, path)
	for key, child in pairs(value) do
		if type(child) == "table" and #path < 3 then
			local childPath = table.clone(path)
			table.insert(childPath, key)
			tablePaths(child, childPath, out)
		end
	end
	return out
end

-- True sequences only (keys exactly 1..n): # is ambiguous on anything else,
-- and Insert/Remove on a non-sequence is undefined in Lua itself.
local function isArray(value)
	local count = 0
	for key in pairs(value) do
		count += 1
		if type(key) ~= "number" or key % 1 ~= 0 or key < 1 then return false end
	end
	for index = 1, count do
		if value[index] == nil then return false end
	end
	return true
end

local function valueAt(root, path)
	local node = root
	for _, key in path do node = node[key] end
	return node
end

local Rng = {}
Rng.__index = Rng
function Rng.new(seed)
	return setmetatable({ state = seed * 2654435761 % 4294967296 + 1 }, Rng)
end
function Rng:NextNumber()
	self.state = (self.state * 1103515245 + 12345) % 2147483648
	return self.state / 2147483648
end
function Rng:NextInteger(low, high)
	return low + math.floor(self:NextNumber() * (high - low + 1))
end

-- Server operation log, kept only for seed= runs.
local fuzzLog = nil
local function log(...)
	if fuzzLog then
		local parts = {}
		for index = 1, select("#", ...) do parts[index] = tostring((select(index, ...))) end
		table.insert(fuzzLog, table.concat(parts, " "))
	end
end

local function pathString(path)
	local parts = {}
	for _, key in path do table.insert(parts, tostring(key) .. ":" .. typeof(key)) end
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function keyList(value)
	local keys = {}
	for key in pairs(value) do table.insert(keys, tostring(key)) end
	return table.concat(keys, ",")
end

local function fuzz(seed, options)
	local rng = Rng.new(seed)
	local rt = newRuntime(options)
	local parts = { rt.NewPart("P1"), rt.NewPart("P2") }
	rt.DataStream:MakeStream("Fuzz", { arr = {} }, { Default = true })
	-- two streams named Team; each player is on at most one
	local red = rt.DataStream:MakeStream("Team", { Name = "Red", Roster = {} })
	local blue = rt.DataStream:MakeStream("Team", { Name = "Blue", Roster = {} })
	local teams = { red, blue }
	rt.Server.Players.PlayerAdded:Connect(function(player)
		rt.DataStream:MakeKeyedStream("Mine", player, { Coins = 0, Bag = {} }, { Targets = { player } })
	end)
	local specs = { { Name = "Fuzz" }, { Name = "Team", Handles = teams }, { Name = "Mine", Player = true } }
	rt.AddClient()
	rt.Settle(2)

	for frame = 1, 60 do
		for _ = 1, rng:NextInteger(0, 6) do
			local root = rt.DataStream.Fuzz:Get()
			local roll = rng:NextNumber()
			if roll < 0.02 then
				log("frame", frame, "ROOT write")
				rt.DataStream.Fuzz:Set({ arr = {}, x = randomTree(rng, 2, parts) })
				continue
			end
			local tables = tablePaths(root, {}, {})
			local arrays = {}
			for _, path in tables do
				if isArray(valueAt(root, path)) and #path > 0 then table.insert(arrays, path) end
			end
			if roll < 0.25 and #arrays > 0 then
				local path = arrays[rng:NextInteger(1, #arrays)]
				local array = valueAt(root, path)
				if #array > 0 and rng:NextNumber() < 0.45 then
					local position = rng:NextInteger(1, #array)
					log("frame", frame, "Remove", pathString(path), position, "len", #array)
					at(rt.DataStream.Fuzz, path):Remove(position)
				else
					local position = rng:NextInteger(1, #array + 1)
					local element = randomTree(rng, 2, parts)
					log("frame", frame, "Insert", pathString(path), position, "len", #array, "keys", keyList(array))
					at(rt.DataStream.Fuzz, path):Insert(position, element)
				end
				continue
			end
			local parentPath = tables[rng:NextInteger(1, #tables)]
			local parent = valueAt(root, parentPath)
			local key = KEYS[rng:NextInteger(1, #KEYS)]
			if roll < 0.3 then
				key = parts[rng:NextInteger(1, #parts)] -- Instance key
			end
			local node = at(rt.DataStream.Fuzz, parentPath)
			if roll < 0.45 and parent[key] ~= nil then
				log("frame", frame, "nil", pathString(parentPath), tostring(key) .. ":" .. typeof(key), "parent keys", keyList(parent))
				node[key] = nil
			else
				local value = randomTree(rng, 2, parts)
				log("frame", frame, "set", pathString(parentPath), tostring(key) .. ":" .. typeof(key), "=", type(value) == "table" and rt.Describe(value) or tostring(value))
				node[key] = value
			end
		end
		for _ = 1, rng:NextInteger(0, 2) do
			local team = teams[rng:NextInteger(1, 2)]
			local roll = rng:NextNumber()
			local roster = team.Roster:Get()
			if roll < 0.4 then
				team.Roster:Insert(rng:NextInteger(0, 9))
			elseif roll < 0.6 and #roster > 0 then
				team.Roster:Remove(rng:NextInteger(1, #roster))
			else
				team[KEYS[rng:NextInteger(1, #KEYS)]] = randomTree(rng, 2, parts)
			end
		end
		-- target changes, with writes between the removal and the addition
		if rng:NextNumber() < 0.4 then
			local client = rt.Clients[rng:NextInteger(1, #rt.Clients)]
			local player = client.Player
			local current = if red:HasTarget(player) then red elseif blue:HasTarget(player) then blue else nil
			local roll = rng:NextNumber()
			if current and roll < 0.5 then
				local other = if current == red then blue else red
				log("frame", frame, "SWITCH", client.UserId, current.Name:Get(), "->", other.Name:Get())
				current:RemoveTarget(player)
				other.Score = frame
				other:AddTarget(player)
			elseif current and roll < 0.7 then
				log("frame", frame, "READD", client.UserId, current.Name:Get())
				current:RemoveTarget(player)
				current.Score = frame
				current:AddTarget(player)
			elseif current then
				log("frame", frame, "LEAVE TEAM", client.UserId, current.Name:Get())
				current:RemoveTarget(player)
			else
				local team = teams[rng:NextInteger(1, 2)]
				log("frame", frame, "JOIN TEAM", client.UserId, team.Name:Get())
				team:AddTarget(player)
			end
		end
		-- per player keyed streams: writes, destroys and remakes
		if rng:NextNumber() < 0.5 then
			local client = rt.Clients[rng:NextInteger(1, #rt.Clients)]
			local mine = rt.DataStream.Mine[client.Player]
			local roll = rng:NextNumber()
			if not mine then
				log("frame", frame, "REMAKE Mine", client.UserId)
				rt.DataStream:MakeKeyedStream("Mine", client.Player, { Coins = 100, Bag = {} }, { Targets = { client.Player } })
			elseif roll < 0.05 then
				log("frame", frame, "DESTROY Mine", client.UserId)
				mine:Destroy()
			elseif roll < 0.5 then
				mine.Coins += 1
			elseif roll < 0.7 and #mine.Bag:Get() > 0 then
				mine.Bag:Remove(1)
			else
				mine.Bag:Insert(randomTree(rng, 1, parts))
			end
		end
		if rng:NextNumber() < 0.1 then
			local joined = rt.AddClient()
			log("frame", frame, "JOIN", joined.UserId)
		end
		if #rt.Clients > 1 and rng:NextNumber() < 0.05 then
			rt.RemoveClient(rt.Clients[rng:NextInteger(1, #rt.Clients)])
		end
		local invokesFirst = rng:NextNumber() < 0.5
		log("frame", frame, "flush; invokesFirst", invokesFirst)
		rt.Frame(invokesFirst)
		verify(rt, specs, "seed " .. seed .. " frame " .. frame)
	end
	rt.Settle()
	verify(rt, specs, "seed " .. seed .. " final")
	return #rt.Clients
end

test("fuzz: random writes, array ops, Instance keys, target changes, keyed streams, joins and leaves", function()
	for seed = 1, FUZZ_SEEDS do
		fuzz(seed)
	end
end)

test("fuzz with an 8-id cap (inline fallback)", function()
	for seed = 1, math.max(1, FUZZ_SEEDS // 4) do
		fuzz(1000 + seed, CAP_PATCH)
	end
end)

if ONLY_SEED then
	-- Instance keys hash by address, so the same seed can take different paths
	-- from run to run: repeat it.
	for attempt = 1, 30 do
		fuzzLog = {}
		local ok, err = pcall(fuzz, ONLY_SEED, if OPTIONS.cap then CAP_PATCH else nil)
		if not ok then
			print("attempt " .. attempt .. " failed: " .. tostring(err))
			for index = math.max(1, #fuzzLog - 30), #fuzzLog do print("  " .. fuzzLog[index]) end
			process.exit(1)
		end
	end
	print("seed " .. ONLY_SEED .. " passed 30 attempts")
	process.exit(0)
end

print(string.format("\n%d passed, %d failed", results.passed, results.failed))
process.exit(if results.failed == 0 then 0 else 1)
