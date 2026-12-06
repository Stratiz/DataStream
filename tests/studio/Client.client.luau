--[[
    Client.client.luau
    Authors: Stratiz

    Description:
        DataStream 3.0 Studio test, client side. Answers the server's checks:
        "Expect" polls until this client's copy of a stream matches the
        server's, "Probe" runs one of the named probes below and returns a
        short string the server compares.
--]]

--= Roblox Services =--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

--= Dependencies =--

local DataStreamClient = require(ReplicatedStorage:WaitForChild("Packages"):WaitForChild("DataStream")).Client

--= Object References =--

local Control = ReplicatedStorage:WaitForChild("DataStreamTestControl")
local Report = ReplicatedStorage:WaitForChild("DataStreamTestReport")
local LocalPlayer = Players.LocalPlayer

--= Constants =--

local EXPECT_TIMEOUT = 8
local SHOWN_LENGTH = 300

--= Variables =--

-- [name] = count of StreamAdded / StreamRemoved, and the keys StreamAdded gave.
local Added = {}
local Removed = {}
local AddedKeys = {}
local Consistency = nil
local BoardCalls = 0
local Observed = nil
local Switch = nil
-- Keys ObserveStreams gave for Round, which the player has before this script connects.
local JoinedRounds = {}
local Probes = {}

--= Internal Functions =--

-- Same as the server's: sorted keys, types kept apart, Instances by full name.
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

local function Shorten(text : string) : string
    if #text <= SHOWN_LENGTH then
        return text
    end
    return string.sub(text, 1, SHOWN_LENGTH) .. "... (" .. #text .. " chars)"
end

-- This client's current value of a stream, or nil while it doesn't have it.
local function Lookup(name : string, key : any) : any
    local stream = DataStreamClient[name]
    if stream ~= nil and key ~= nil then
        stream = stream[key]
    end
    return if stream ~= nil then stream:Get() else nil
end

local function Expect(request) : (boolean, string)
    local deadline = os.clock() + EXPECT_TIMEOUT
    local got
    repeat
        got = Canonical(Lookup(request.Name, request.Key))
        if got == request.Expected then
            return true, ""
        end
        task.wait(0.1)
    until os.clock() > deadline
    return false, "client has " .. Shorten(got) .. " but the server has " .. Shorten(request.Expected)
end

local function Count(map, name : string) : number
    return map[name] or 0
end

--= Probes =--

function Probes.ObservedOnJoin() : string
    return string.format("calls=%d key=%s", #JoinedRounds, tostring(JoinedRounds[1]))
end

function Probes.Counts(request) : string
    return string.format("added=%d removed=%d", Count(Added, request.Arg), Count(Removed, request.Arg))
end

function Probes.AddedKeyNames(request) : string
    local names = {}
    for _, key in AddedKeys[request.Arg] or {} do
        table.insert(names, if typeof(key) == "Instance" then key.Name else tostring(key))
    end
    return table.concat(names, ",")
end

function Probes.ConsistencyStart() : string
    local mine = DataStreamClient.PlayerData[LocalPlayer]
    Consistency = { Root = 0, Coins = 0, Gems = nil }
    mine:Changed(function()
        Consistency.Root += 1
    end)
    mine.Coins:Changed(function()
        Consistency.Coins += 1
        Consistency.Gems = mine.Gems:Get()
    end)
    return "ok"
end

function Probes.ConsistencyReport() : string
    return string.format("root=%d coins=%d gems=%s", Consistency.Root, Consistency.Coins, tostring(Consistency.Gems))
end

function Probes.BoardStart() : string
    BoardCalls = 0
    DataStreamClient.Board.Scores:Changed(function()
        BoardCalls += 1
    end)
    return "ok"
end

function Probes.BoardReport() : string
    return tostring(BoardCalls)
end

function Probes.ObserversStart() : string
    Observed = { Phases = {}, Live = {} }
    DataStreamClient.Round.Phase:Observe(function(phase)
        table.insert(Observed.Phases, tostring(phase))
    end)
    DataStreamClient.PlayerData[LocalPlayer].Inventory:Each(function(index)
        Observed.Live[index] = true
        return function()
            Observed.Live[index] = nil
        end
    end)
    return "ok"
end

function Probes.ObserversReport() : string
    local live = {}
    for index in Observed.Live do
        table.insert(live, index)
    end
    table.sort(live)
    return string.format("phases=%s live=%s", table.concat(Observed.Phases, ","), table.concat(live, ","))
end

function Probes.SwitchStart() : string
    Added.Team, Removed.Team = 0, 0
    Switch = { Scores = {} }
    DataStreamClient.Team.Score:Changed(function(new)
        table.insert(Switch.Scores, tostring(new))
    end)
    return "ok"
end

function Probes.SwitchReport() : string
    return string.format("added=%d removed=%d scores=%s", Count(Added, "Team"), Count(Removed, "Team"),
        table.concat(Switch.Scores, ","))
end

function Probes.HasPart(request) : string
    return tostring(workspace:FindFirstChild(request.Arg) ~= nil)
end

function Probes.HealthFor(request) : string
    local part = workspace:FindFirstChild(request.Arg)
    if not part then
        return "no part"
    end
    local health = DataStreamClient.Health and DataStreamClient.Health[part]
    if not health then
        return "no stream"
    end
    return tostring(health.Value:Get())
end

function Probes.TargetName() : string
    local mine = DataStreamClient.PlayerData[LocalPlayer]
    local target = mine and mine.Target:Get()
    if typeof(target) == "Instance" then
        return target.Name
    end
    return tostring(target)
end

function Probes.LookupOther(request) : string
    local lookup = DataStreamClient[request.Arg]
    local other = lookup and lookup[request.Other]
    return if other == nil then "nil" else "present"
end

--= Initializers =--

do
    DataStreamClient.StreamAdded:Connect(function(name, key)
        Added[name] = Count(Added, name) + 1
        AddedKeys[name] = AddedKeys[name] or {}
        table.insert(AddedKeys[name], key)
    end)
    DataStreamClient.StreamRemoved:Connect(function(name)
        Removed[name] = Count(Removed, name) + 1
    end)

    -- Like game code that connects after require returns.
    DataStreamClient:ObserveStreams("Round", function(key)
        table.insert(JoinedRounds, tostring(key))
    end)

    Control.OnClientEvent:Connect(function(id : number, kind : string, request)
        task.spawn(function()
            local ok, detail
            if kind == "Expect" then
                -- A check that throws answers at once instead of timing out on the server.
                local ran, result, message = pcall(Expect, request)
                if ran then
                    ok, detail = result, message
                else
                    ok, detail = false, "the check threw: " .. tostring(result)
                end
            else
                local probe = Probes[request.Probe]
                if probe then
                    ok, detail = pcall(probe, request)
                    detail = tostring(detail)
                else
                    ok, detail = false, "no probe named " .. tostring(request.Probe)
                end
            end
            Report:InvokeServer("Result", id, ok, detail)
        end)
    end)

    Report:InvokeServer("Ready")
end
