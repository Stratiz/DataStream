--[[
    Stream.luau
    Authors: Stratiz

    Description:
        One replicated stream: a DataState state, its targets and key, and its
        cleanup. Game code holds the DataState root handle, which also carries
        the target methods.
--]]

--= Root =--
local Stream = {}
Stream.__index = Stream

--= Roblox Services =--

local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--= Dependencies =--

local DataState = require(script.Parent.Parent:WaitForChild("Packages"):WaitForChild("DataState"))
local Remotes = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("Remotes"))
local Registry = require(script.Parent:WaitForChild("Registry"))
local Queue = require(script.Parent:WaitForChild("Queue"))

--= Variables =--

local NextEpoch = 0

--= Internal Functions =--

local function IsPlayer(value : any) : boolean
    return typeof(value) == "Instance" and value:IsA("Player")
end

-- Instances that never replicate to clients can't be stream keys clients see.
-- Unparented keys are allowed: they're often parented right after.
local function IsServerOnly(instance : Instance) : boolean
    return instance:IsDescendantOf(ServerStorage) or instance:IsDescendantOf(ServerScriptService)
end

--= API Functions =--

-- Errors unless the player (any player, when nil) can receive a stream with
-- this name and key. Runs before anything changes, so a failed call leaves no trace.
function Stream:CheckTargetable(name : string, key : any, player : Player?)
    if typeof(key) == "Instance" and IsServerOnly(key) then
        error(string.format("can't target %s: stream %s is keyed by %s, which never replicates to clients",
            if player then player.Name else "players", name, key:GetFullName()), 0)
    end
    if player then
        Registry:CheckFree(player, name, key)
    end
end

function Stream.new(name : string, key : any, initial : { [any] : any })
    NextEpoch += 1
    local self = setmetatable({
        _name = name,
        _key = key,
        _epoch = NextEpoch,
        _targets = {},
        _destroyed = false,
        _connections = {},
        _remote = Remotes:Get("Event", name),
    }, Stream)

    self._handle = DataState.new(initial, {
        Name = if key == nil then name else string.format("%s[%s]", name, tostring(key)),
        -- Remotes drop metatables and functions, and changes inside a leaf are never seen.
        AllowLeaves = false,
        OnWrite = function(change)
            Queue:Write(self, change)
        end,
        OnDestroy = function()
            self:_Cleanup()
        end,
        RootMethods = {
            AddTarget = function(_, player)
                self:AddTarget(player)
            end,
            RemoveTarget = function(_, player)
                self:RemoveTarget(player)
            end,
            GetTargets = function()
                return self:GetTargets()
            end,
            HasTarget = function(_, player)
                return self:HasTarget(player)
            end,
            GetKey = function()
                return self._key
            end,
        },
    })

    if typeof(key) == "Instance" then
        table.insert(self._connections, key.Destroying:Connect(function()
            self._handle:Destroy()
        end))
        if key:IsA("Player") then
            -- Deferred so PlayerRemoving handlers (saving) can still read it.
            table.insert(self._connections, Players.PlayerRemoving:Connect(function(player)
                if player == key then
                    task.defer(function()
                        self._handle:Destroy()
                    end)
                end
            end))
        end
    end

    return self
end

function Stream:GetName() : string
    return self._name
end

function Stream:GetKey() : any
    return self._key
end

function Stream:GetEpoch() : number
    return self._epoch
end

function Stream:GetHandle()
    return self._handle
end

function Stream:GetRemote() : RemoteEvent
    return self._remote
end

function Stream:IsDestroyed() : boolean
    return self._destroyed
end

function Stream:HasTarget(player : Player) : boolean
    return self._targets[player] == true
end

function Stream:GetTargets() : { Player }
    local list = {}
    for player in self._targets do
        table.insert(list, player)
    end
    return list
end

function Stream:AddTarget(player : Player)
    if not IsPlayer(player) then
        error("AddTarget expects a Player, got " .. typeof(player), 0)
    end
    if self._destroyed then
        error(string.format("stream %s was destroyed", self._name), 0)
    end
    if self._targets[player] then
        return
    end
    Stream:CheckTargetable(self._name, self._key, player)

    Registry:Claim(player, self)
    self._targets[player] = true
    Queue:Subscribe(player, self)
end

function Stream:RemoveTarget(player : Player)
    if not self._targets[player] then
        return
    end
    self._targets[player] = nil
    Registry:Release(player, self)
    Queue:Unsubscribe(player, self)
end

-- A player who left: no message, nobody to send it to.
function Stream:DropTarget(player : Player)
    if self._targets[player] then
        self._targets[player] = nil
        Registry:Release(player, self)
    end
end

-- DataState's OnDestroy.
function Stream:_Cleanup()
    if self._destroyed then
        return
    end
    self._destroyed = true
    for player in self._targets do
        Registry:Release(player, self)
        Queue:Unsubscribe(player, self)
    end
    table.clear(self._targets)
    for _, connection in self._connections do
        connection:Disconnect()
    end
    table.clear(self._connections)
    Registry:Remove(self)
    Queue:Forget(self)
end

--= Return Module =--
return Stream
