--[[
    Snapshot.luau
    Authors: Stratiz

    Description:
        Unpacks a stream snapshot (layout in Shared/Wire) into its parts, with
        the path id tree rebuilt as { [id] = path }. Errors on malformed input.
--]]

--= Root =--
local Snapshot = {}

--= Dependencies =--

local Wire = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("Wire"))

--= API Functions =--

function Snapshot:Decode(name : string, packed : { any })
    if type(packed) ~= "table" or type(packed[1]) ~= "buffer" then
        error("snapshot is not { header, data, ... }")
    end
    local header = packed[1]
    local cursor = 0
    local epoch, sequence, flags
    epoch, cursor = Wire:ReadVarint(header, cursor)
    sequence, cursor = Wire:ReadVarint(header, cursor)
    flags, cursor = Wire:ReadU8(header, cursor)

    local data = packed[2]
    if type(data) ~= "table" then
        error("snapshot data is a " .. type(data))
    end
    local itemIndex = 3
    local function nextItem() : any
        local item = packed[itemIndex]
        if item == nil then
            error("snapshot is missing item " .. itemIndex)
        end
        itemIndex += 1
        return item
    end

    local repairs = if bit32.btest(flags, Wire.SNAPSHOT_HAS_REPAIRS) then nextItem() else nil
    local key = if bit32.btest(flags, Wire.SNAPSHOT_HAS_KEY) then nextItem() else nil

    local paths = {}
    if bit32.btest(flags, Wire.SNAPSHOT_HAS_PATHS) then
        local keys = nextItem()
        local keyIndex = 0
        local path = {}
        local function readNode()
            local id, count
            id, cursor = Wire:ReadVarint(header, cursor)
            count, cursor = Wire:ReadVarint(header, cursor)
            if id > 0 then
                paths[id] = table.freeze(table.clone(path))
            end
            for _ = 1, count do
                keyIndex += 1
                local childKey = keys[keyIndex]
                if childKey == nil then
                    error("snapshot path keys ran out")
                end
                table.insert(path, childKey)
                readNode()
                table.remove(path)
            end
        end
        readNode()
        if keyIndex ~= #keys then
            error("snapshot has unused path keys")
        end
    end

    if cursor ~= buffer.len(header) then
        error("snapshot header has trailing bytes")
    end
    if packed[itemIndex] ~= nil then
        error("snapshot has unread items")
    end

    return {
        Name = name,
        Key = key,
        Epoch = epoch,
        Seq = sequence,
        Data = data,
        Repairs = repairs,
        Paths = paths,
    }
end

--= Return Module =--
return Snapshot
