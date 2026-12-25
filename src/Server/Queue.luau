--[[
    Queue.luau
    Authors: Stratiz

    Description:
        Replication bookkeeping per stream (sequence, path ids, pending writes)
        and the per frame flush: target changes first, then one batch per stream.
--]]

--= Root =--
local Queue = {}

--= Roblox Services =--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--= Dependencies =--

local Wire = require(script.Parent.Parent:WaitForChild("Shared"):WaitForChild("Wire"))
local PathIds = require(script.Parent:WaitForChild("PathIds"))
local Transport = require(script.Parent:WaitForChild("Transport"))

--= Constants =--

-- Key slot for unkeyed streams.
local NO_KEY = newproxy(false)

--= Variables =--

-- Players who have fetched (called GetData). Nothing is sent to anyone else.
local Enabled = {}
-- [stream] = { Seq, PathIds, Pending, Index, Resend }
local Replication = {}
-- Streams with pending writes, in order of their first write this frame.
local Dirty = {}
local DirtySet = {}
-- [player] = ordered { { Kind = "S" | "U", Stream } }
local Control = {}
local ControlOrder = {}
local FlushScheduled = false
-- No flush has run since the last Heartbeat saw one scheduled.
local FlushOverdue = false

--= Internal Functions =--

-- Pending writes indexed by path: a node per path fragment, holding the
-- entries written at that exact path and the sequence of its latest array op.
local function NewIndexNode()
    return { Children = nil, Entries = nil, LastOp = 0 }
end

local function StateOf(stream)
    local state = Replication[stream]
    if not state then
        state = {
            Seq = 0,
            PathIds = PathIds.new(),
            Pending = {},
            Index = NewIndexNode(),
            Resend = false,
        }
        Replication[stream] = state
    end
    return state
end

-- Marks entries at or under node with a sequence after barrier as superseded.
-- Returns whether the node is left empty, so its parent can drop it.
local function Supersede(node, barrier : number) : boolean
    local entries = node.Entries
    if entries then
        -- Entries are in sequence order, so the superseded ones are a suffix.
        for index = #entries, 1, -1 do
            local entry = entries[index]
            if entry.Seq <= barrier then
                break
            end
            entry.Superseded = true
            entries[index] = nil
        end
        if #entries == 0 then
            node.Entries = nil
        end
    end
    local children = node.Children
    if children then
        for key, child in children do
            if Supersede(child, barrier) then
                children[key] = nil
            end
        end
        if next(children) == nil then
            node.Children = nil
        end
    end
    return node.Entries == nil and node.Children == nil
end

-- Packs one stream's entries into a batch (layout in Wire). Path ids are
-- assigned and freed at send time: coalescing can drop an entry with its define.
local function EncodeBatch(epoch : number, pathIds, entries) : (buffer, { any }?)
    local writer = Wire.NewWriter()
    local items = {}
    local previousSeq = 0
    Wire:WriteVarint(writer, epoch)

    for _, entry in entries do
        if entry.Superseded then
            continue
        end
        local path, value, op = entry.Path, entry.Value, entry.Op
        local isRoot = #path == 0
        local flags
        local pathId = nil

        if isRoot then
            flags = Wire.PATH_ROOT
        else
            local isNew = false
            if op == nil and value == nil then
                -- A removal never defines: the id would be freed right after.
                pathId = pathIds:Lookup(path)
            else
                pathId, isNew = pathIds:Intern(path)
            end

            if pathId == nil then
                flags = Wire.PATH_INLINE
                table.insert(items, Transport:EncodePath(path))
            elseif isNew then
                flags = Wire.PATH_DEFINE
                table.insert(items, path)
            else
                flags = Wire.PATH_BY_ID
            end
        end

        local repairs, valueForTransport = Transport:PrepareValue(value)
        if #repairs > 0 then
            flags += Wire.HAS_REPAIRS
            table.insert(items, repairs)
        end
        if valueForTransport ~= nil then
            flags += Wire.HAS_VALUE
            table.insert(items, valueForTransport)
        end
        if op then
            flags += if op[1] == "i" then Wire.OP_INSERT else Wire.OP_REMOVE
        end

        -- Clients apply frees after the update, so this entry can still use its id.
        local frees = nil
        if op == nil then
            if isRoot and type(value) ~= "table" then
                pathIds:Reset()
                flags += Wire.CLEAR_PATHS
            else
                frees = pathIds:FreeStale(path, value)
            end
        elseif op[1] == "r" then
            frees = pathIds:FreeArrayTail(path, op[3])
        end
        if frees then
            flags += Wire.HAS_FREES
        end

        Wire:WriteVarint(writer, entry.Seq - previousSeq)
        previousSeq = entry.Seq
        Wire:WriteU8(writer, flags)
        if pathId then
            Wire:WriteVarint(writer, pathId)
        end
        if op then
            Wire:WriteVarint(writer, op[2])
        end
        if frees then
            Wire:WriteVarint(writer, #frees)
            for _, id in frees do
                Wire:WriteVarint(writer, id)
            end
        end
    end

    return Wire:Finish(writer), if #items > 0 then items else nil
end

-- Who gets a stream's batch: everyone at once when every player is a target,
-- else each target that has fetched.
local function Receivers(stream) : ({ Player }, boolean)
    local players = Players:GetPlayers()
    local everyone = #players > 0
    local receivers = {}
    for _, player in players do
        if stream:HasTarget(player) then
            if Enabled[player] then
                table.insert(receivers, player)
            end
        else
            everyone = false
        end
    end
    return receivers, everyone
end

-- An error with one stream's data can't stop the others. What its clients hold is
-- unknown from here, so its next write sends them all of it.
local function ReportUnsent(stream, err : any)
    StateOf(stream).Resend = true
    task.spawn(error, string.format("[DataStream] couldn't send stream %s: %s", stream:GetName(), tostring(err)), 0)
end

local function SendTargetChanges()
    local control, order = Control, ControlOrder
    Control, ControlOrder = {}, {}

    for _, player in order do
        if not Enabled[player] then
            continue
        end

        -- Per name and key: what the client had before this frame and what it
        -- should have now. A removal plus an addition becomes one snapshot.
        local slots = {}
        local slotOrder = {}
        for _, event in control[player] do
            local stream = event.Stream
            local byName = slots[stream:GetName()]
            if not byName then
                byName = {}
                slots[stream:GetName()] = byName
            end
            local key = stream:GetKey()
            local slotKey = if key == nil then NO_KEY else key
            local slot = byName[slotKey]
            if not slot then
                slot = { Before = if event.Kind == "U" then stream else nil }
                byName[slotKey] = slot
                table.insert(slotOrder, slot)
            end
            slot.After = if event.Kind == "S" then stream else nil
        end

        for _, slot in slotOrder do
            if slot.After then
                local snapshot = Queue:TrySnapshot(slot.After)
                if snapshot then
                    slot.After:GetRemote():FireClient(player, snapshot)
                end
            elseif slot.Before then
                slot.Before:GetRemote():FireClient(player, slot.Before:GetEpoch())
            end
        end
    end
end

local function SendBatch(stream, state, entries)
    local receivers, everyone = Receivers(stream)
    if not everyone and #receivers == 0 then
        return
    end

    local remote = stream:GetRemote()
    if state.Resend then
        local snapshot = Queue:Snapshot(stream)
        state.Resend = false
        for _, player in receivers do
            remote:FireClient(player, snapshot)
        end
        return
    end

    local header, items = EncodeBatch(stream:GetEpoch(), state.PathIds, entries)
    if everyone then
        remote:FireAllClients(header, items)
    else
        for _, player in receivers do
            remote:FireClient(player, header, items)
        end
    end
end

local function SendBatches()
    local dirty = Dirty
    Dirty, DirtySet = {}, {}

    for _, stream in dirty do
        local state = Replication[stream]
        if not state or stream:IsDestroyed() then
            continue
        end
        local entries = state.Pending
        state.Pending = {}
        state.Index = NewIndexNode()
        if #entries == 0 then
            continue
        end

        local ok, err = pcall(SendBatch, stream, state, entries)
        if not ok then
            ReportUnsent(stream, err)
        end
    end
end

local function Flush()
    FlushScheduled = false
    FlushOverdue = false
    -- Target changes go first, so a new target's snapshot precedes the batch.
    SendTargetChanges()
    SendBatches()
end

local function Schedule()
    if not FlushScheduled then
        FlushScheduled = true
        task.defer(Flush)
    end
end

local function QueueControl(player : Player, kind : string, stream)
    if not Enabled[player] then
        return
    end
    local list = Control[player]
    if not list then
        list = {}
        Control[player] = list
        table.insert(ControlOrder, player)
    end
    table.insert(list, { Kind = kind, Stream = stream })
    Schedule()
end

--= API Functions =--

function Queue:Enable(player : Player)
    Enabled[player] = true
end

function Queue:IsEnabled(player : Player) : boolean
    return Enabled[player] == true
end

function Queue:Disable(player : Player)
    Enabled[player] = nil
    Control[player] = nil
    local index = table.find(ControlOrder, player)
    if index then
        table.remove(ControlOrder, index)
    end
end

-- Takes a DataState change from the stream's OnWrite. A plain set supersedes
-- queued writes at or under its path, back to the last array op above it.
function Queue:Write(stream, change)
    local op = nil
    if change.Op == "Insert" then
        op = { "i", change.Position }
    elseif change.Op == "Remove" then
        op = { "r", change.Position, change.NewLength }
    end

    local state = StateOf(stream)
    local path = change.Path

    -- Find the path's node; an array op above it shifts positions, so nothing
    -- queued before the latest one is superseded.
    local node = state.Index
    local barrier = 0
    for _, fragment in path do
        if node.LastOp > barrier then
            barrier = node.LastOp
        end
        local children = node.Children
        if not children then
            children = {}
            node.Children = children
        end
        local child = children[fragment]
        if not child then
            child = NewIndexNode()
            children[fragment] = child
        end
        node = child
    end
    if not op then
        Supersede(node, barrier)
    end

    -- Assigned at write time, so a snapshot taken now accounts for everything queued.
    state.Seq += 1
    local entry = {
        Path = path,
        Value = change.Value,
        Op = op,
        Seq = state.Seq,
        Superseded = false,
    }
    table.insert(state.Pending, entry)
    if node.Entries then
        table.insert(node.Entries, entry)
    else
        node.Entries = { entry }
    end
    if op then
        node.LastOp = state.Seq
    end

    if not DirtySet[stream] then
        DirtySet[stream] = true
        table.insert(Dirty, stream)
    end
    Schedule()
end

function Queue:Subscribe(player : Player, stream)
    QueueControl(player, "S", stream)
end

function Queue:Unsubscribe(player : Player, stream)
    QueueControl(player, "U", stream)
end

-- Everything a client needs to start mirroring a stream.
-- { header, data, repairs?, key?, pathKeys? } (layout in Wire), without the
-- name: the receiver knows it from the remote or the GetData reply.
function Queue:Snapshot(stream) : { any }
    local state = StateOf(stream)
    local repairs, data = Transport:PrepareValue(stream:GetHandle():Get())
    local key = stream:GetKey()
    local hasPaths = state.PathIds:HasIds()

    local flags = 0
    if #repairs > 0 then
        flags += Wire.SNAPSHOT_HAS_REPAIRS
    end
    if key ~= nil then
        flags += Wire.SNAPSHOT_HAS_KEY
    end
    if hasPaths then
        flags += Wire.SNAPSHOT_HAS_PATHS
    end

    local writer = Wire.NewWriter()
    Wire:WriteVarint(writer, stream:GetEpoch())
    Wire:WriteVarint(writer, state.Seq)
    Wire:WriteU8(writer, flags)
    local pathKeys = nil
    if hasPaths then
        pathKeys = {}
        state.PathIds:WriteTree(writer, pathKeys)
    end

    local packed = { Wire:Finish(writer), data }
    if #repairs > 0 then
        table.insert(packed, repairs)
    end
    if key ~= nil then
        table.insert(packed, Transport:EncodeKey(key))
    end
    if pathKeys then
        table.insert(packed, pathKeys)
    end
    return packed
end

-- A snapshot, or nil after reporting why there is none.
function Queue:TrySnapshot(stream) : { any }?
    local ok, result = pcall(Queue.Snapshot, Queue, stream)
    if not ok then
        ReportUnsent(stream, result)
        return nil
    end
    return result
end

-- Drops a destroyed stream's replication state.
function Queue:Forget(stream)
    Replication[stream] = nil
end

--= Initializers =--

-- Roblox drops a task.defer 80 deep and the caller can't tell, so a flush that is
-- still waiting a whole frame later runs here.
RunService.Heartbeat:Connect(function()
    if FlushOverdue then
        Flush()
    elseif FlushScheduled then
        FlushOverdue = true
    end
end)

--= Return Module =--
return Queue
