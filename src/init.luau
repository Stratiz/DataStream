--[[
    DataStream.luau
    Authors: Stratiz

    Description:
        Entry point. Server and Client hold each side's API; Define makes a
        stream definition both sides can share.

    Usage:
        local DataStream = require(Packages.DataStream).Server
        local DataStreamClient = require(Packages.DataStream).Client
        local PlayerData = require(Packages.DataStream):Define("PlayerData")
--]]

--= Root =--
local DataStream = {}

--= Roblox Services =--

local RunService = game:GetService("RunService")

--= Constants =--

local IS_SERVER = RunService:IsServer()

--= API Functions =--

-- A definition names a stream once for both sides; cast it to carry a type:
-- DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>
function DataStream:Define(name : string)
    if type(name) ~= "string" then
        error("Define expects a stream name, got " .. typeof(name), 2)
    end
    return table.freeze({ Name = name })
end

DataStream.Server = if IS_SERVER then require(script.Server) else nil
DataStream.Client = if not IS_SERVER then require(script.Client) else nil

--= Return Module =--
return setmetatable(DataStream, {
    __index = function(_, key)
        if key == "Server" or key == "Client" then
            error(`Attempt to access DataStream.{key} while in a {if IS_SERVER then "server" else "client"} context.`, 2)
        end
        return nil
    end,
})
