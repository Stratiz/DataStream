--[[
    Apply.luau
    Authors: Stratiz

    Description:
        Decodes replication batches (layout in Shared/Wire) and applies them to a
        mirror. Returns false when local state can't take an update; the caller
        re-syncs.
--]]

--= Root =--
local Apply = {}

--= Dependencies =--

local Wire = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("Wire"))
local Repairs = require(script.Parent:WaitForChild("Repairs"))

--= Constants =--

local ROOT_PATH = table.freeze({})

--= Internal Functions =--

local RawWarn = warn
local function warn(...)
    RawWarn("[DataStream]", ...)
end

local function ParentOf(path : { any }) : { any }
    return table.move(path, 1, #path - 1, 1, {})
end

-- Unpacks a batch without touching any state, so a malformed one can't leave
-- half its updates applied.
local function DecodeBatch(header : buffer, start : number, items : { any })
    local entries = {}
    local cursor = start
    local itemIndex = 0
    local sequence = 0

    local function nextItem() : any
        itemIndex += 1
        local item = items[itemIndex]
        if item == nil then
            error("batch is missing item " .. itemIndex)
        end
        return item
    end

    local function nextPath() : { any }
        local path = nextItem()
        if type(path) ~= "table" then
            error("batch path is a " .. type(path))
        end
        return path
    end

    while cursor < buffer.len(header) do
        local delta, flags
        delta, cursor = Wire:ReadVarint(header, cursor)
        flags, cursor = Wire:ReadU8(header, cursor)
        sequence += delta

        local entry = {
            Sequence = sequence,
            PathMode = bit32.band(flags, Wire.PATH_MODE_MASK),
            ClearsPaths = bit32.btest(flags, Wire.CLEAR_PATHS),
        }

        if entry.PathMode == Wire.PATH_BY_ID or entry.PathMode == Wire.PATH_DEFINE then
            entry.PathId, cursor = Wire:ReadVarint(header, cursor)
        end
        if entry.PathMode == Wire.PATH_INLINE or entry.PathMode == Wire.PATH_DEFINE then
            entry.Path = nextPath()
        end
        if bit32.btest(flags, Wire.HAS_REPAIRS) then
            entry.Repairs = nextItem()
        end
        if bit32.btest(flags, Wire.HAS_VALUE) then
            entry.Value = nextItem()
        end

        local opFlags = bit32.band(flags, Wire.OP_MASK)
        if opFlags == Wire.OP_INSERT then
            entry.OpKind = "i"
        elseif opFlags == Wire.OP_REMOVE then
            entry.OpKind = "r"
        elseif opFlags ~= 0 then
            error("unknown array op flags " .. opFlags)
        end
        if entry.OpKind then
            entry.Position, cursor = Wire:ReadVarint(header, cursor)
        end

        if bit32.btest(flags, Wire.HAS_FREES) then
            local count
            count, cursor = Wire:ReadVarint(header, cursor)
            local frees = {}
            for index = 1, count do
                frees[index], cursor = Wire:ReadVarint(header, cursor)
            end
            entry.Frees = frees
        end

        table.insert(entries, entry)
    end

    if itemIndex ~= #items then
        error("batch has " .. (#items - itemIndex) .. " unread items")
    end
    return entries
end

-- path is already decoded.
local function ApplyUpdate(mirror, path : { any }, value : any, repairs, opKind : string?, position : number?) : boolean
    Repairs:BeginUpdate()
    local controller = mirror.Controller

    if opKind then
        local array = controller:Get(path)
        if type(array) ~= "table" then
            return false
        end
        local length = #array
        if opKind == "i" then
            if position < 1 or position > length + 1 then
                return false
            end
            local elementPath = table.clone(path)
            table.insert(elementPath, position)
            local element = Repairs:Apply(mirror, elementPath, value, repairs)
            if element == nil then
                -- An Instance element that hasn't replicated: keep the slot open
                -- until it arrives, as the server's array has it.
                local newArray = table.clone(array)
                table.insert(newArray, position, nil)
                controller:Set(path, newArray)
            else
                controller:Insert(path, position, element)
            end
        else
            if position < 1 or position > length then
                return false
            end
            controller:Remove(path, position)
        end
        return true
    end

    value = Repairs:Apply(mirror, path, value, repairs)
    if #path == 0 then
        if type(value) ~= "table" then
            warn("Received a non-table root for", mirror.Name, value)
            return false
        end
        controller:Set(ROOT_PATH, value)
    else
        if type(controller:Get(ParentOf(path))) ~= "table" then
            warn("Path error |", mirror.Name)
            return false
        end
        controller:Set(path, value)
    end

    -- A set replaced the subtree at this path; pending refs under it that this
    -- update didn't re-register point at discarded data.
    Repairs:PruneUnder(mirror, path)
    return true
end

--= API Functions =--

-- Entries start at start (after the epoch). Per entry: define, update, then
-- frees, so an entry can use an id it frees. Updates a snapshot already
-- contains are skipped (array ops would double apply), but their defines and
-- frees still run. The whole batch is one DataState batch: listeners fire once,
-- after all of it is applied.
function Apply:Batch(mirror, header : buffer, start : number, items : { any }?) : boolean
    local decoded, entries = pcall(DecodeBatch, header, start, items or {})
    if not decoded then
        warn("Malformed update batch |", entries)
        return false
    end

    local applied = true
    local paths = mirror.Paths
    mirror.Controller:Batch(function()
        for _, entry in entries do
            local pathMode = entry.PathMode
            if pathMode == Wire.PATH_DEFINE then
                paths[entry.PathId] = table.freeze(entry.Path)
            end

            local lastSequence = mirror.LastSequence
            if lastSequence == nil or entry.Sequence > lastSequence then
                mirror.LastSequence = entry.Sequence

                local path
                if pathMode == Wire.PATH_ROOT then
                    path = ROOT_PATH
                elseif pathMode == Wire.PATH_INLINE then
                    path = Repairs:DecodePath(entry.Path)
                else
                    path = paths[entry.PathId]
                end

                -- What applied so far still lands; the caller re-syncs.
                if not path or not ApplyUpdate(mirror, path, entry.Value, entry.Repairs, entry.OpKind, entry.Position) then
                    applied = false
                    return
                end
            end

            if entry.Frees then
                for _, id in entry.Frees do
                    paths[id] = nil
                end
            end
            if entry.ClearsPaths then
                table.clear(paths)
            end
        end
    end)
    return applied
end

--= Return Module =--
return Apply
