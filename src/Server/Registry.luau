--[[
    Registry.luau
    Authors: Stratiz

    Description:
        Every live stream by name and key, and which stream each player holds
        under each name and key. A player holds at most one per name and key.
--]]

--= Root =--
local Registry = {}

--= Constants =--

-- Key slot for unkeyed streams.
local NO_KEY = newproxy(false)

--= Variables =--

-- [name] = { Keyed : boolean, Streams : { [stream] : true } }
local Names = {}
-- [epoch] = stream
local ByEpoch = {}
-- [player] = { [name] = { [keySlot] = stream } }
local Held = {}

--= Internal Functions =--

local function Slot(key : any) : any
    if key == nil then
        return NO_KEY
    end
    return key
end

local function Describe(name : string, key : any) : string
    if key == nil then
        return name
    end
    return string.format("%s[%s]", name, tostring(key))
end

--= API Functions =--

-- Errors if the name is already used the other way (keyed vs unkeyed).
function Registry:Add(stream)
    local name, keyed = stream:GetName(), stream:GetKey() ~= nil
    local entry = Names[name]
    if entry and next(entry.Streams) ~= nil and entry.Keyed ~= keyed then
        error(string.format("stream '%s' is %s elsewhere; a name is either keyed or unkeyed",
            name, if entry.Keyed then "keyed" else "unkeyed"), 0)
    end
    if not entry then
        entry = { Keyed = keyed, Streams = {} }
        Names[name] = entry
    end
    entry.Keyed = keyed
    entry.Streams[stream] = true
    ByEpoch[stream:GetEpoch()] = stream
end

-- The name stays known after its last stream goes, so keyed lookups keep working.
function Registry:Remove(stream)
    local entry = Names[stream:GetName()]
    if entry then
        entry.Streams[stream] = nil
    end
    ByEpoch[stream:GetEpoch()] = nil
end

-- nil when the name was never used, else whether its streams are keyed.
function Registry:IsKeyed(name : string) : boolean?
    local entry = Names[name]
    return entry and entry.Keyed
end

-- The one stream with this name and key, or nil. Errors when several match.
function Registry:Find(name : string, key : any)
    local entry = Names[name]
    if not entry then
        return nil
    end
    local found = nil
    for stream in entry.Streams do
        if stream:GetKey() == key then
            if found then
                error(string.format("several streams are named %s; keep their handles instead of looking them up",
                    Describe(name, key)), 0)
            end
            found = stream
        end
    end
    return found
end

function Registry:FindByEpoch(epoch : number)
    return ByEpoch[epoch]
end

-- Every stream with this name.
function Registry:Named(name : string) : { any }
    local list = {}
    local entry = Names[name]
    if entry then
        for stream in entry.Streams do
            table.insert(list, stream)
        end
    end
    return list
end

function Registry:All() : { any }
    local list = {}
    for _, stream in ByEpoch do
        table.insert(list, stream)
    end
    return list
end

-- Errors if the player holds a stream with this name and key.
function Registry:CheckFree(player : Player, name : string, key : any)
    local names = Held[player]
    local slots = names and names[name]
    if slots and slots[Slot(key)] then
        error(string.format("%s already holds a stream named %s; remove them from it first",
            player.Name, Describe(name, key)), 0)
    end
end

-- Errors if the player already holds another stream with this name and key.
function Registry:Claim(player : Player, stream)
    local name, slot = stream:GetName(), Slot(stream:GetKey())
    local names = Held[player]
    if not names then
        names = {}
        Held[player] = names
    end
    local slots = names[name]
    if not slots then
        slots = {}
        names[name] = slots
    end
    if slots[slot] ~= stream then
        self:CheckFree(player, name, stream:GetKey())
    end
    slots[slot] = stream
end

function Registry:Release(player : Player, stream)
    local names = Held[player]
    local slots = names and names[stream:GetName()]
    local slot = Slot(stream:GetKey())
    if slots and slots[slot] == stream then
        slots[slot] = nil
        if next(slots) == nil then
            names[stream:GetName()] = nil
        end
    end
end

-- Every stream the player holds.
function Registry:HeldBy(player : Player) : { any }
    local list = {}
    local names = Held[player]
    if names then
        for _, slots in names do
            for _, stream in slots do
                table.insert(list, stream)
            end
        end
    end
    return list
end

function Registry:ForgetPlayer(player : Player)
    Held[player] = nil
end

--= Return Module =--
return Registry
