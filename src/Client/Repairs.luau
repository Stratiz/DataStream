--[[
    Repairs.luau
    Authors: Stratiz

    Description:
        Applies the server's transport repairs to fresh payloads and keeps
        Instance refs that haven't replicated yet pending on their mirror,
        patching them in when the Instance arrives (again, after streaming out).
--]]

--= Root =--
local Repairs = {}

--= Dependencies =--

local InstanceRefs = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("InstanceRefs"))
local Cleaner = require(script.Parent.Parent:WaitForChild("Packages"):WaitForChild("Cleaner"))

--= Constants =--

local PENDING_REF_WARN_SECONDS = 30
-- Placeholder keys whose Instance hasn't replicated yet.
local UNRESOLVED = newproxy(false)

--= Variables =--

-- Bumped per applied update; marks which pending refs that update (re)registered.
local Generation = 0

--= Internal Functions =--

local RawWarn = warn
local function warn(...)
    RawWarn("[DataStream]", ...)
end

local function StringifyPath(path : { any }) : string
    local parts = {}
    for _, fragment in path do
        table.insert(parts, tostring(fragment))
    end
    return table.concat(parts, ".")
end

local function IsPathPrefixOf(prefix : { any }, path : { any }) : boolean
    if #prefix > #path then
        return false
    end
    for index, fragment in prefix do
        if path[index] ~= fragment then
            return false
        end
    end
    return true
end

local function RemovePendingEntry(entry)
    local pending = entry.Mirror.PendingRefs
    if pending[entry.Key] == entry then
        pending[entry.Key] = nil
    end
    entry.Cleanup:Destroy()
end

local function Join(path : { any }, key : any) : { any }
    local joined = table.clone(path)
    table.insert(joined, key)
    return joined
end

local function ApplyResolvedInstance(entry, instance : Instance)
    local mirror = entry.Mirror
    if mirror.Epoch ~= entry.Epoch then
        RemovePendingEntry(entry)
        return
    end
    local controller = mirror.Controller

    if entry.IsKey then
        -- entry.Path is the parent table; the resolved Instance is the key.
        local parent = controller:Get(entry.Path)
        if type(parent) ~= "table" then
            RemovePendingEntry(entry)
            return
        end
        if parent[instance] ~= nil then
            entry.Applied = true
            return
        end

        -- A previous incarnation of the same ref (streamed out and back in).
        local staleKey = nil
        for key in pairs(parent) do
            if typeof(key) == "Instance" and key ~= instance
                and key:GetAttribute(InstanceRefs.ID_ATTRIBUTE) == entry.Id then
                staleKey = key
                break
            end
        end

        if staleKey ~= nil then
            local moved = parent[staleKey]
            controller:Set(Join(entry.Path, instance), moved)
            controller:Set(Join(entry.Path, staleKey), nil)
        elseif not entry.Applied and entry.Value ~= nil then
            controller:Set(Join(entry.Path, instance), entry.Value)
        else
            return
        end
    else
        -- entry.Path is the value slot itself.
        local current = controller:Get(entry.Path)
        if current == instance then
            entry.Applied = true
            return
        end
        local isStale = typeof(current) == "Instance"
            and current:GetAttribute(InstanceRefs.ID_ATTRIBUTE) == entry.Id
        if current ~= nil and not isStale then
            -- Overwritten by newer data; this ref is obsolete.
            RemovePendingEntry(entry)
            return
        end
        local parentPath = table.move(entry.Path, 1, #entry.Path - 1, 1, {})
        if type(controller:Get(parentPath)) ~= "table" then
            RemovePendingEntry(entry)
            return
        end
        controller:Set(entry.Path, instance)
    end

    entry.Applied = true
end

local function RegisterPendingInstance(mirror, id : string, path : { any }, isKey : boolean, parkedValue : any)
    local entryKey = (if isKey then "K|" else "V|") .. id .. "|" .. StringifyPath(path)
    local pending = mirror.PendingRefs

    local existing = pending[entryKey]
    if existing then
        if isKey then
            existing.Value = parkedValue
        end
        existing.Generation = Generation
        return
    end

    local entry = {
        Mirror = mirror,
        Epoch = mirror.Epoch,
        Id = id,
        Key = entryKey,
        Path = path,
        IsKey = isKey,
        Value = parkedValue,
        Applied = false,
        Generation = Generation,
        Cleanup = Cleaner.new(),
    }
    pending[entryKey] = entry

    entry.Cleanup:Add(InstanceRefs:OnResolved(id, function(instance)
        ApplyResolvedInstance(entry, instance)
    end))
    entry.Cleanup:Add(task.delay(PENDING_REF_WARN_SECONDS, function()
        if pending[entryKey] == entry and not entry.Applied then
            warn("Instance reference still unresolved after " .. PENDING_REF_WARN_SECONDS .. "s |",
                mirror.Name, "|", StringifyPath(path), "| id:", id)
        end
    end))
end

--= API Functions =--

-- Starts an update: pending refs it registers are marked as current.
function Repairs:BeginUpdate()
    Generation += 1
end

-- A set-write replaced the subtree at path: pending refs under it that this
-- update didn't re-register point at data that no longer exists.
function Repairs:PruneUnder(mirror, path : { any })
    for _, entry in pairs(mirror.PendingRefs) do
        if entry.Generation ~= Generation and IsPathPrefixOf(path, entry.Path) then
            RemovePendingEntry(entry)
        end
    end
end

-- Drops every pending ref of a mirror (unmounted, or mounted from another stream).
function Repairs:Clear(mirror)
    for _, entry in pairs(mirror.PendingRefs) do
        RemovePendingEntry(entry)
    end
end

-- Path fragments can be encoded Instance refs ({refId, instance}). Returns nil
-- when one can't be resolved; the caller re-syncs.
function Repairs:DecodePath(path : { any }) : { any }?
    local decoded = table.clone(path or {})
    for index, fragment in decoded do
        if type(fragment) == "table" then
            local instance = fragment[2] or InstanceRefs:Resolve(fragment[1])
            if not instance then
                return nil
            end
            decoded[index] = instance
        end
    end
    return decoded
end

-- Applies repairs to a fresh, still mutable payload and parks anything whose
-- Instance hasn't replicated yet. Returns the repaired value (a bare Instance
-- slot can replace the value itself). Repair layout: see Server/Transport.
function Repairs:Apply(mirror, basePath : { any }, value : any, repairs) : any
    if not repairs or #repairs == 0 then
        return value
    end

    local keyMap = {} -- placeholder -> real key (or UNRESOLVED)
    local toClear = {}
    local parkedKeys = {}

    local function mapFragment(fragment)
        local mapped = keyMap[fragment]
        if mapped ~= nil then
            return mapped
        end
        return fragment
    end

    -- Absolute path for a repair, with placeholders mapped to real keys. nil when
    -- it sits under an unresolved Instance key (it lives in that parked subtree).
    local function makeAbsolutePath(repairPath, dropLast) : { any }?
        local absolutePath = table.clone(basePath)
        local count = #repairPath - (if dropLast then 1 else 0)
        for index = 1, count do
            local realFragment = mapFragment(repairPath[index])
            if realFragment == UNRESOLVED then
                return nil
            end
            table.insert(absolutePath, realFragment)
        end
        return absolutePath
    end

    for _, repair in ipairs(repairs) do
        -- [1] kind, [2] path, [3] ref id ("V"/"K") or original key ("I"), [4] Instance
        local kind, pathKeys, instance = repair[1], repair[2], repair[4]

        if #pathKeys == 0 then
            -- The payload itself is an Instance slot.
            if kind == "V" then
                if instance then
                    value = instance
                else
                    value = nil
                    if #basePath > 0 then
                        RegisterPendingInstance(mirror, repair[3], table.clone(basePath), false, nil)
                    else
                        warn("Cannot defer an unreplicated instance at a stream root")
                    end
                end
            end
            continue
        end

        local current = value
        for index = 1, #pathKeys - 1 do
            current = if type(current) == "table" then current[pathKeys[index]] else nil
        end
        local lastKey = pathKeys[#pathKeys]

        if type(current) ~= "table" then
            warn("Invalid repair path | " .. StringifyPath(pathKeys))
        elseif kind == "I" then
            current[repair[3]] = current[lastKey]
            keyMap[lastKey] = repair[3]
            table.insert(toClear, { current, lastKey })
        elseif kind == "K" then
            if instance then
                current[instance] = current[lastKey]
                keyMap[lastKey] = instance
                table.insert(toClear, { current, lastKey })
            else
                keyMap[lastKey] = UNRESOLVED
                table.insert(parkedKeys, { Parent = current, Placeholder = lastKey, Repair = repair })
            end
        elseif kind == "V" then
            if instance then
                -- The slot key may itself be a placeholder an earlier repair moved.
                local realKey = mapFragment(lastKey)
                current[if realKey == UNRESOLVED then lastKey else realKey] = instance
            else
                local absolutePath = makeAbsolutePath(pathKeys, false)
                if absolutePath then
                    RegisterPendingInstance(mirror, repair[3], absolutePath, false, nil)
                end
            end
        end
    end

    -- Placeholders are cleared after every repair ran: nested repair paths
    -- traverse the payload as shipped.
    for _, clear in ipairs(toClear) do
        local parent, key = clear[1], clear[2]
        if parent[key] ~= nil then
            parent[key] = nil
        end
    end

    -- Parked Instance-keyed entries, deepest first.
    for index = #parkedKeys, 1, -1 do
        local parked = parkedKeys[index]
        local parkedValue = parked.Parent[parked.Placeholder]
        parked.Parent[parked.Placeholder] = nil

        local repairPath = parked.Repair[2]
        local parentAbsolutePath = makeAbsolutePath(repairPath, true)
        if parentAbsolutePath then
            RegisterPendingInstance(mirror, parked.Repair[3], parentAbsolutePath, true, parkedValue)
        else
            warn("Dropping instance-keyed entry nested under another unresolved instance key |",
                StringifyPath(repairPath))
        end
    end

    return value
end

--= Return Module =--
return Repairs
