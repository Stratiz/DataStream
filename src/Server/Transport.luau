--[[
    Transport.luau
    Authors: Stratiz

    Description:
        Turns stream data into remote-safe payloads: values with repair lists,
        paths and stream keys with Instances sent as ref ids.
--]]

--= Root =--
local Transport = {}

--= Dependencies =--

local InstanceRefs = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("InstanceRefs"))

--= API Functions =--

-- Rebuilds a value into a remote-safe transport table plus a repair list the
-- client applies after deserialization. Repair entries are positional arrays to
-- keep the wire lean:
--   [1] kind: "V" Instance value | "K" Instance key | "I" other non-string key
--   [2] path fragments (placeholders as shipped in the transport table)
--   [3] "V"/"K": ref id; "I": the original key value
--   [4] "V"/"K": the Instance (arrives nil on the client iff not replicated yet;
--       the ref id lets the client resolve it later)
-- Kinds:
--   "V" -> Instance value stripped from the transport table; the repair entry is
--          the source of truth
--   "K" -> Instance key moved to a unique placeholder ("\1" .. refId), so two
--          same-named instances can never collide
--   "I" -> non-string, non-Instance key moved to a unique placeholder ("\2" .. n)
-- Dense arrays keep their numeric keys as-is (the serializer handles them
-- faithfully), so they don't generate per-element repair entries, unless
-- stripping an Instance element would leave a hole (see below).
function Transport:PrepareValue(value : any) : ({{any}}, any)
    local repairs = {}
    local placeholderCounter = 0

    local function isDenseArray(targetValue : {[any] : any}) : boolean
        local arrayLength = #targetValue
        local keyCount = 0
        for index in pairs(targetValue) do
            keyCount += 1
            if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > arrayLength then
                return false
            end
        end
        if keyCount ~= arrayLength then
            return false
        end

        -- Instance elements ship as nil (their "V" repair restores them), so one
        -- before a non-Instance element leaves a hole remotes don't carry. Those
        -- arrays take the keyed path. Trailing Instances are fine.
        local sawInstance = false
        for _, child in ipairs(targetValue) do
            if typeof(child) == "Instance" then
                sawInstance = true
            elseif sawInstance then
                return false
            end
        end
        return true
    end

    local function walk(targetValue, targetPathTable)
        if typeof(targetValue) == "Instance" then
            table.insert(repairs, {
                "V",
                table.clone(targetPathTable),
                InstanceRefs:GetId(targetValue),
                targetValue,
            })
            return nil
        elseif type(targetValue) ~= "table" then
            return targetValue
        end

        local newTargetValue = {}

        if isDenseArray(targetValue) then
            for index, child in ipairs(targetValue) do
                local newPathTable = table.clone(targetPathTable)
                table.insert(newPathTable, index)
                newTargetValue[index] = walk(child, newPathTable)
            end
            return newTargetValue
        end

        for index, child in pairs(targetValue) do
            local newPathTable = table.clone(targetPathTable)

            if type(index) == "string" then
                table.insert(newPathTable, index)
                newTargetValue[index] = walk(child, newPathTable)
            elseif typeof(index) == "Instance" then
                local refId = InstanceRefs:GetId(index)
                local placeholder = "\1" .. refId

                table.insert(newPathTable, placeholder)
                table.insert(repairs, {
                    "K",
                    newPathTable,
                    refId,
                    index,
                })
                newTargetValue[placeholder] = walk(child, newPathTable)
            else
                placeholderCounter += 1
                local placeholder = "\2" .. placeholderCounter

                table.insert(newPathTable, placeholder)
                table.insert(repairs, {
                    "I",
                    newPathTable,
                    index,
                })
                newTargetValue[placeholder] = walk(child, newPathTable)
            end
        end
        return newTargetValue
    end

    local newValue = walk(value, {})
    return repairs, newValue
end

-- Path fragments can themselves be Instance keys (a write nested under an
-- instance-keyed entry). Encode those as {refId, instance} so the client can
-- resolve them by ref id instead of receiving a bare nil for unreplicated
-- instances. Real path fragments are never tables, so a table fragment is
-- unambiguously an encoded ref.
function Transport:EncodePath(pathTable : {any}) : {any}
    local encoded = table.clone(pathTable)
    for index, fragment in encoded do
        if typeof(fragment) == "Instance" then
            encoded[index] = {InstanceRefs:GetId(fragment), fragment}
        end
    end
    return encoded
end

-- Stream keys: Instances go as {refId, instance}, like path fragments, so a
-- client that hasn't replicated the Instance still gets its ref id.
function Transport:EncodeKey(key : any) : any
    if typeof(key) == "Instance" then
        return { InstanceRefs:GetId(key), key }
    end
    return key
end

--= Return Module =--
return Transport
