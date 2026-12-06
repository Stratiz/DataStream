--[[
    Server.server.luau
    Authors: Stratiz

    Description:
        DataStream 3.0 Studio test, server side. Runs the single player checks
        against the first player to join, then the multi player checks once a
        second player is in. Every result prints with the [DataStreamTest]
        prefix; the DONE lines are the summaries. The client half is
        Client.client.luau; tests/studio/README.md says how to run it.
--]]

--= Roblox Services =--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")

--= Dependencies =--

local DataStream = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("DataStream")).Server

--= Constants =--

local PREFIX = "[DataStreamTest]"
local ANSWER_TIMEOUT = 15
local READY_TIMEOUT = 60

--= Object References =--

-- Server to client: (id, kind, request). Client to server: Report:InvokeServer.
local Control = Instance.new("RemoteEvent")
Control.Name = "DataStreamTestControl"
Control.Parent = ReplicatedStorage

local Report = Instance.new("RemoteFunction")
Report.Name = "DataStreamTestReport"
Report.Parent = ReplicatedStorage

--= Variables =--

local Results = { Passed = 0, Failed = 0, Skipped = 0 }
local Pending = {}
local NextId = 0
local Ready = {}
local SoloPlayer = nil
local SoloDone = false
local MultiStarted = false

--= Internal Functions =--

local function Log(...)
    print(PREFIX, ...)
end

local function Pass(label : string)
    Results.Passed += 1
    Log("PASS", label)
end

local function Fail(label : string, detail : any)
    Results.Failed += 1
    warn(PREFIX, "FAIL", label, "|", tostring(detail))
end

local function Skip(label : string, reason : string)
    Results.Skipped += 1
    Log("SKIP", label, "|", reason)
end

local function Check(label : string, ok : boolean, detail : any)
    if ok then
        Pass(label)
    else
        Fail(label, detail)
    end
end

-- Same on both sides: sorted keys, types kept apart, Instances by full name.
local function Canonical(value : any) : string
    local kind = typeof(value)
    if kind == "table" then
        local entries = {}
        for key, child in value do
            table.insert(entries, { Canonical(key), Canonical(child) })
        end
        table.sort(entries, function(a, b)
            return a[1] < b[1]
        end)
        local parts = {}
        for _, entry in entries do
            table.insert(parts, entry[1] .. "=" .. entry[2])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    elseif kind == "Instance" then
        return "I:" .. value:GetFullName()
    elseif kind == "string" then
        return "s:" .. value
    end
    return kind .. ":" .. tostring(value)
end

-- Sends a request to a player's test client and yields for its answer.
local function Ask(player : Player, kind : string, request : { [string] : any }) : (boolean, string)
    NextId += 1
    local id = NextId
    Pending[id] = coroutine.running()
    task.delay(ANSWER_TIMEOUT, function()
        local thread = Pending[id]
        if thread then
            Pending[id] = nil
            task.spawn(thread, false, "no answer from the client in " .. ANSWER_TIMEOUT .. " s")
        end
    end)
    Control:FireClient(player, id, kind, request)
    return coroutine.yield()
end

-- The client polls until its copy of the stream matches.
local function Expect(player : Player, label : string, name : string, key : any, expected : any)
    local ok, detail = Ask(player, "Expect", { Name = name, Key = key, Expected = Canonical(expected) })
    Check(label, ok, detail)
end

local function Probe(player : Player, probe : string, request : { [string] : any }?) : string
    local fields = request or {}
    fields.Probe = probe
    local ok, value = Ask(player, "Probe", fields)
    if not ok then
        return "probe failed: " .. tostring(value)
    end
    return value
end

-- Asks a probe until it returns expected or seconds pass; returns its last answer.
local function Poll(player : Player, probe : string, request : { [string] : any }?, expected : string, seconds : number) : string
    local deadline = os.clock() + seconds
    local value
    repeat
        value = Probe(player, probe, request and table.clone(request))
        if value == expected then
            return value
        end
        task.wait(0.5)
    until os.clock() > deadline
    return value
end

local function WaitForReady(player : Player) : boolean
    local deadline = os.clock() + READY_TIMEOUT
    while not Ready[player] do
        if os.clock() > deadline or player.Parent ~= Players then
            return false
        end
        task.wait(0.1)
    end
    return true
end

local function Summary(section : string)
    Log(string.format("%s DONE: %d passed, %d failed, %d skipped", section, Results.Passed, Results.Failed, Results.Skipped))
end

local function RunStreaming(player : Player, data)
    if not workspace.StreamingEnabled then
        Skip("streaming checks", "Workspace.StreamingEnabled is off")
        return
    end
    local character = player.Character or player.CharacterAdded:Wait()
    local root = character:WaitForChild("HumanoidRootPart", 10)
    if not root then
        Skip("streaming checks", "no HumanoidRootPart")
        return
    end

    local far = Instance.new("Part")
    far.Name = "FarPart"
    far.Anchored = true
    far.Size = Vector3.new(4, 4, 4)
    far.Position = Vector3.new(0, 4, 4000)
    far.Parent = workspace
    local farHealth = DataStream:MakeKeyedStream("Health", far, { Value = 50 }, { Default = true })
    data.Target = far
    task.wait(1)

    if Probe(player, "HasPart", { Arg = "FarPart" }) == "true" then
        Skip("streaming checks", "FarPart is already on the client; check the streaming radius")
        far:Destroy()
        return
    end
    local farKeys = Probe(player, "AddedKeyNames", { Arg = "Health" })
    Check("a stream keyed by a part that isn't streamed in waits", not string.find(farKeys, "FarPart", 1, true), farKeys)
    local target = Probe(player, "TargetName")
    Check("an Instance value that isn't streamed in reads nil", target == "nil", target)

    player:RequestStreamAroundAsync(far.Position)
    root.CFrame = CFrame.new(far.Position + Vector3.new(0, 4, 12))
    local arrived = Poll(player, "HealthFor", { Arg = "FarPart" }, "50", 15)
    Check("the stream appears when its part streams in", arrived == "50", arrived)
    local resolved = Poll(player, "TargetName", nil, "FarPart", 15)
    Check("the Instance value resolves when its part streams in", resolved == "FarPart", resolved)

    root.CFrame = CFrame.new(0, 6, 0)
    local present = Poll(player, "HasPart", { Arg = "FarPart" }, "false", 45)
    if present ~= "false" then
        Skip("stream out and back in", "FarPart didn't stream out within 45 s (StreamOutBehavior is Opportunistic?)")
    else
        farHealth.Value = 40
        player:RequestStreamAroundAsync(far.Position)
        root.CFrame = CFrame.new(far.Position + Vector3.new(0, 4, 12))
        local again = Poll(player, "HealthFor", { Arg = "FarPart" }, "40", 15)
        Check("the stream follows its part back in, with writes made while it was out", again == "40", again)
        local back = Poll(player, "TargetName", nil, "FarPart", 15)
        Check("the Instance value follows its part back in", back == "FarPart", back)
        root.CFrame = CFrame.new(0, 6, 0)
    end
    far:Destroy()
end

local function RunSolo(player : Player)
    if not WaitForReady(player) then
        Fail("client loaded", "the test client never reported ready")
        return
    end
    Log("single player checks with", player.Name)
    local round = DataStream.Round

    -- A Default stream made before anyone joined.
    Expect(player, "a Default stream reaches the player", "Round", nil, round:Get())
    local joined = Probe(player, "ObservedOnJoin")
    Check("ObserveStreams sees a stream the player had on joining", joined == "calls=1 key=nil", joined)
    for _ = 1, 5 do
        round.Timer -= 1
        task.wait()
    end
    round.Phase = "Playing"
    Expect(player, "writes over several frames", "Round", nil, round:Get())

    -- Keyed player data.
    local data = DataStream.PlayerData[player]
    Expect(player, "keyed player data arrives", "PlayerData", player, data:Get())
    data.Coins += 10
    data.Inventory:Insert({ Id = "Sword", Durability = 100 })
    data.Inventory:Insert(1, { Id = "Shield", Durability = 50 })
    data.Inventory[2].Durability -= 5
    data.Inventory:Remove(1)
    data.Stats.Level = 2
    Expect(player, "array ops and nested writes", "PlayerData", player, data:Get())

    -- One update from the server applies at once.
    Probe(player, "ConsistencyStart")
    data.Coins = 50
    data.Gems = 7
    task.wait(1)
    local consistency = Probe(player, "ConsistencyReport")
    Check("client listeners fire once per update and see all of it", consistency == "root=1 coins=1 gems=7", consistency)

    -- A large stream and a Batch.
    local scores = {}
    for index = 1, 2000 do
        scores["p" .. index] = { Score = index }
    end
    local board = DataStream:MakeStream("Board", { Scores = scores }, { Default = true })
    Expect(player, "a 2000 entry stream arrives", "Board", nil, board:Get())
    Probe(player, "BoardStart")
    local started = os.clock()
    board:Batch(function()
        for id in board.Scores:Get() do
            board.Scores[id].Score = 0
        end
    end)
    Log(string.format("Batch of 2000 writes took %.1f ms on the server", (os.clock() - started) * 1000))
    Expect(player, "a Batch reaches the client", "Board", nil, board:Get())
    local boardCalls = Probe(player, "BoardReport")
    Check("a Batch is one update on the client", boardCalls == "1", boardCalls)

    -- Observe and Each.
    Probe(player, "ObserversStart")
    round.Phase = "Ending"
    data.Inventory:Insert({ Id = "Bow", Durability = 10 })
    task.wait(0.5)
    data.Inventory:Remove(1)
    task.wait(1)
    local observed = Probe(player, "ObserversReport")
    Check("Observe and Each follow changes", observed == "phases=Playing,Ending live=1", observed)

    -- Two streams with one name: a switch in one go, then a removal.
    local red = DataStream:MakeStream("Team", { Name = "Red", Score = 3 }, { Targets = { player } })
    local blue = DataStream:MakeStream("Team", { Name = "Blue", Score = 7 })
    Expect(player, "a targeted stream arrives", "Team", nil, red:Get())
    Probe(player, "SwitchStart")
    red:RemoveTarget(player)
    blue:AddTarget(player)
    Expect(player, "a switch delivers the other stream", "Team", nil, blue:Get())
    local switch = Probe(player, "SwitchReport")
    Check("a switch is one change, with no StreamAdded or StreamRemoved", switch == "added=0 removed=0 scores=7", switch)
    blue:RemoveTarget(player)
    Expect(player, "removing the target removes the stream", "Team", nil, nil)
    local teamCounts = Probe(player, "Counts", { Arg = "Team" })
    Check("StreamRemoved fires on removal", teamCounts == "added=0 removed=1", teamCounts)

    -- A stream keyed by a part near the player.
    local near = Instance.new("Part")
    near.Name = "NearPart"
    near.Anchored = true
    near.Position = Vector3.new(12, 4, 12)
    near.Parent = workspace
    local health = DataStream:MakeKeyedStream("Health", near, { Value = 100 }, { Default = true })
    health.Value -= 10
    -- Expect sends the key in a remote, and a part that hasn't streamed in yet arrives there as nil.
    Poll(player, "HasPart", { Arg = "NearPart" }, "true", 10)
    Expect(player, "a stream keyed by a replicated part", "Health", near, health:Get())
    near:Destroy()
    task.wait(1)
    local healthCounts = Probe(player, "Counts", { Arg = "Health" })
    Check("destroying the key part removes the stream on the client", healthCounts == "added=1 removed=1", healthCounts)
    Check("destroying the key part removes the stream on the server", DataStream.Health[near] == nil, "still registered")

    -- Keys that never reach clients.
    local secret = Instance.new("Folder")
    secret.Name = "Secret"
    secret.Parent = ServerStorage
    local ok, err = pcall(function()
        DataStream:MakeKeyedStream("Vault", secret, { Gold = 1 }, { Targets = { player } })
    end)
    Check("a ServerStorage key can't be sent to players", not ok and string.find(tostring(err), "never replicates", 1, true) ~= nil, err)
    secret:Destroy()

    RunStreaming(player, data)
end

local function RunMulti(first : Player, second : Player)
    if not WaitForReady(second) then
        Fail("second client loaded", "the second test client never reported ready")
        return
    end
    Log("multi player checks with", first.Name, "and", second.Name)
    Expect(second, "a late joiner gets Default streams", "Round", nil, DataStream.Round:Get())
    Expect(second, "a late joiner gets a large stream", "Board", nil, DataStream.Board:Get())
    local other = Probe(second, "LookupOther", { Arg = "PlayerData", Other = first })
    Check("a player can't see another player's keyed data", other == "nil", other)

    local spectate = DataStream:MakeKeyedStream("Spectate", first, { Health = 100 }, { Targets = { second } })
    spectate.Health -= 25
    Expect(second, "a stream keyed by one player, sent to another", "Spectate", first, spectate:Get())

    Log("Close " .. first.Name .. "'s client window to finish the multi player checks")
    while first.Parent == Players do
        task.wait(0.5)
    end
    task.wait(1)
    local counts = Probe(second, "Counts", { Arg = "Spectate" })
    Check("a Player keyed stream goes when that player leaves (client)", counts == "added=1 removed=1", counts)
    Check("a Player keyed stream goes when that player leaves (server)", DataStream.Spectate[first] == nil, "still registered")
end

local function OnPlayerAdded(player : Player)
    DataStream:MakeKeyedStream("PlayerData", player, {
        Coins = 0,
        Gems = 0,
        Inventory = {},
        Stats = { Level = 1 },
    }, { Targets = { player } })

    if not SoloPlayer then
        SoloPlayer = player
        task.spawn(function()
            local ok, err = xpcall(RunSolo, debug.traceback, player)
            if not ok then
                Fail("single player run", "stopped with an error: " .. tostring(err))
            end
            SoloDone = true
            Summary("SINGLE PLAYER")
        end)
    elseif not MultiStarted then
        MultiStarted = true
        task.spawn(function()
            while not SoloDone do
                task.wait(0.5)
            end
            local ok, err = xpcall(RunMulti, debug.traceback, SoloPlayer, player)
            if not ok then
                Fail("multi player run", "stopped with an error: " .. tostring(err))
            end
            Summary("MULTI PLAYER")
        end)
    end
end

--= Initializers =--

do
    Report.OnServerInvoke = function(player : Player, kind : string, id : number?, ok : boolean?, detail : string?)
        if kind == "Ready" then
            Ready[player] = true
            return
        end
        local thread = id and Pending[id]
        if thread then
            Pending[id] = nil
            task.spawn(thread, ok == true, detail or "")
        end
    end

    local baseplate = Instance.new("Part")
    baseplate.Name = "Baseplate"
    baseplate.Anchored = true
    baseplate.Size = Vector3.new(512, 4, 512)
    baseplate.Position = Vector3.new(0, -2, 0)
    baseplate.Parent = workspace

    local spawn = Instance.new("SpawnLocation")
    spawn.Anchored = true
    spawn.Position = Vector3.new(0, 1, 0)
    spawn.Parent = workspace

    DataStream:MakeStream("Round", { Phase = "Lobby", Timer = 30 }, { Default = true })

    Players.PlayerAdded:Connect(OnPlayerAdded)
    for _, player in Players:GetPlayers() do
        task.spawn(OnPlayerAdded, player)
    end
    Log("server ready")
end
