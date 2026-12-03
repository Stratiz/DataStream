--[[
    Stratiz

    Signal.lua

    Description:
        Custom event/signal implementation that avoids Roblox's deferred
        BindableEvent behavior, dispatching listeners on their own threads.

--]]

--= Root =--

local Signal = {}
Signal.__index = Signal

--= Dependencies =--

local SignalConnection = require(script.SignalConnection)

--= Types =--

export type SignalConnection = SignalConnection.SignalConnection

export type Signal = {
    Connect : (self : Signal, callback : (...any) -> ()) -> SignalConnection,
    Once : (self : Signal, callback : (...any) -> ()) -> SignalConnection,
    Wait : (self : Signal) -> ...any,
    Fire : (self : Signal, ...any) -> (),
    Destroy : (self : Signal) -> ()
}

--= Constructor =--

function Signal.new() : Signal
    local self = setmetatable({}, Signal)

    self._listeners = {}

    return self
end

--= Internal Functions =--

function Signal:_connect(once : boolean, callback : (...any) -> ()) : SignalConnection
    local listener = {
        once = once,
        callback = callback
    }

    listener.connection = SignalConnection.new(function()
        local index = table.find(self._listeners, listener)
        if index then
            table.remove(self._listeners, index)
        end
    end)

    table.insert(self._listeners, listener)

    return listener.connection
end

--= Methods =--

function Signal:Connect(callback : (...any) -> ()) : SignalConnection
    return self:_connect(false, callback)
end

function Signal:Once(callback : (...any) -> ()) : SignalConnection
    return self:_connect(true, callback)
end

function Signal:Wait() : ...any
    local thread = coroutine.running()

    local connection
    connection = self:Connect(function(...)
        connection:Disconnect()
        task.spawn(thread, ...)
    end)

    return coroutine.yield()
end

function Signal:Fire(...)
    -- Snapshot so listeners added/removed mid-dispatch don't affect this fire.
    local listeners = table.clone(self._listeners)

    for _, listener in ipairs(listeners) do
        if listener.once then
            listener.connection:Disconnect()
        end

        task.spawn(listener.callback, ...)
    end
end

function Signal:Destroy()
    for _, listener in ipairs(self._listeners) do
        listener.connection:Disconnect()
    end

    self._listeners = {}
end

function Signal.connection(onDisconnect : () -> ()?) : SignalConnection
    return SignalConnection.new(onDisconnect)
end

return Signal
