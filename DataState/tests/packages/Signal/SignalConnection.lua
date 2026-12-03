--[[
    Stratiz

    SignalConnection.lua

    Description:
        Lightweight connection handle returned by Signal:Connect, mirroring the
        surface of an RBXScriptConnection.

--]]

--= Root =--

local SignalConnection = {}
SignalConnection.__index = SignalConnection

--= Types =--

export type SignalConnection = {
    Connected : boolean,
    Disconnect : (self : SignalConnection) -> ()
}

--= Constructor =--

function SignalConnection.new(onDisconnect : (() -> ())?)
    local self = setmetatable({}, SignalConnection)

    self.Connected = onDisconnect ~= nil
    self._onDisconnect = onDisconnect

    return self
end

--= Methods =--

function SignalConnection:Disconnect()
    if not self.Connected then
        return
    end

    self.Connected = false

    if self._onDisconnect then
        self._onDisconnect()
    end
end

SignalConnection.Destroy = SignalConnection.Disconnect

return SignalConnection
