--[[
    DataStream.luau
    Authors: Stratiz

    Description:
        Entry point. Server and Client hold each side's API; Define makes a
        stream definition both sides can share.

    Usage:
        local DataStream = require(Packages.DataStream).Server
        local DataStreamClient = require(Packages.DataStream).Client
        local PlayerData = require(Packages.DataStream):Define("PlayerData") :: DataStream.Definition<PlayerData>
--]]

--= Root =--
local DataStream = {}

--= Roblox Services =--

local RunService = game:GetService("RunService")

--= Dependencies =--

local Types = require(script:WaitForChild("Types"))

--= Types =--

export type Definition<T> = Types.Definition<T>
export type Stream<T> = Types.Stream<T>
export type ClientStream<T> = Types.ClientStream<T>
export type Options = Types.Options
export type Connection = Types.Connection

--= Constants =--

local IS_SERVER = RunService:IsServer()

--= API Functions =--

-- A definition names a stream once for both sides; cast it to carry a type:
-- DataStream:Define("PlayerData") :: DataStream.Definition<PlayerData>
function DataStream:Define(name : string) : Definition<any>
    if type(name) ~= "string" then
        error("Define expects a stream name, got " .. typeof(name), 2)
    end
    return table.freeze({ Name = name }) :: any
end

DataStream.Server = ((if IS_SERVER then require(script.Server) else nil) :: any) :: Types.Server
DataStream.Client = ((if not IS_SERVER then require(script.Client) else nil) :: any) :: Types.Client

--= Return Module =--
return setmetatable(DataStream, {
    __index = function(_, key)
        if key == "Server" or key == "Client" then
            error(`Attempt to access DataStream.{key} while in a {if IS_SERVER then "server" else "client"} context.`, 2)
        end
        return nil
    end,
})
