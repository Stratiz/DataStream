--[[
    Observers.luau
    Authors: Stratiz

    Description:
        Observe and Each, built on a state's listeners. Callbacks may return a
        cleanup function: Observe runs it before the next call, Each when the
        key goes, and both when disconnected.
--]]

--= Root =--
local Observers = {}

--= Dependencies =--

local Signal = require(script.Parent:WaitForChild("Packages"):WaitForChild("Signal"))
local Tree = require(script.Parent:WaitForChild("Tree"))

--= Internal Functions =--

local function RunCleanup(cleanup : any)
    if type(cleanup) == "function" then
        task.spawn(cleanup)
    end
end

--= API Functions =--

-- Calls back with the value now, then with (new, old) on each change.
function Observers:Observe(state, path : { any }, callback : (any, any) -> any)
    local connected = true
    local cleanup = nil
    -- Bumped per call, so a call that yielded past a newer one can't keep its cleanup.
    local generation = 0

    local function run(value : any, old : any)
        generation += 1
        local mine = generation
        local previous = cleanup
        cleanup = nil
        RunCleanup(previous)

        local result = callback(value, old)
        if type(result) == "function" then
            if connected and mine == generation then
                cleanup = result
            else
                RunCleanup(result)
            end
        end
    end

    local changed = state:Connect(path, "Changed", run)
    task.spawn(run, state:Release(Tree:GetAt(state.Root, path)), nil)

    return Signal.connection(function()
        connected = false
        changed:Disconnect()
        local previous = cleanup
        cleanup = nil
        RunCleanup(previous)
    end)
end

-- Calls back with (key, value) for each key now and each key added later, and
-- runs its cleanup when the key goes. Arrays go by index: Insert adds the last
-- index, Remove drops it. A key whose value changes keeps its call.
function Observers:Each(state, path : { any }, callback : (any, any) -> any)
    local connected = true
    -- [key] = a token per call: { Cleanup = function? }
    local live = {}

    local function start(key : any, value : any)
        if live[key] ~= nil or not connected then
            return
        end
        local token = {}
        live[key] = token
        task.spawn(function()
            local result = callback(key, value)
            if type(result) == "function" then
                -- The key may have gone, or come back as a new call, while this one yielded.
                if connected and live[key] == token then
                    token.Cleanup = result
                else
                    RunCleanup(result)
                end
            end
        end)
    end

    local function stop(key : any)
        local token = live[key]
        if token == nil then
            return
        end
        live[key] = nil
        RunCleanup(token.Cleanup)
    end

    local function stopAll()
        for key in table.clone(live) do
            stop(key)
        end
    end

    -- From the listeners' internal Keys event: one written key, or all of them.
    local function onKeys(new : any, _old : any, key : any)
        if type(new) ~= "table" then
            stopAll()
        elseif key ~= nil then
            local value = rawget(new, key)
            if value == nil then
                stop(key)
            else
                start(key, value)
            end
        else
            for liveKey in table.clone(live) do
                if rawget(new, liveKey) == nil then
                    stop(liveKey)
                end
            end
            for newKey, value in next, new do
                start(newKey, value)
            end
        end
    end

    local keys = state:Connect(path, "Keys", onKeys)

    local current = state:Release(Tree:GetAt(state.Root, path))
    if type(current) == "table" then
        for key, value in next, current do
            start(key, value)
        end
    end

    return Signal.connection(function()
        connected = false
        keys:Disconnect()
        stopAll()
    end)
end

--= Return Module =--
return Observers
