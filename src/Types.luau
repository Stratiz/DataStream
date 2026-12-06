--!nonstrict
--[[
    Types.luau
    Authors: Stratiz

    Description:
        Exported types: definitions, server and client streams, and both APIs.
        Typed streams need the new type solver. nonstrict: strict flags type
        function bodies.
--]]

--= Dependencies =--

local DataState = require(script.Parent:WaitForChild("Packages"):WaitForChild("DataState"))

--= Types =--

-- An argument that's checked against T without taking part in inferring it,
-- so MakeStream checks the initial value against the definition's type.
type function _NoInfer(t)
    return t
end

-- any for streams looked up by a plain name, else the typed handle.
type function _Typed(t, typed)
    if t:is("any") or t:is("unknown") then
        return types.any
    end
    return typed
end

export type Connection = DataState.Connection

-- DataStream:Define(name) cast to carry the stream's data type to both sides.
export type Definition<T> = { Name : string, read _Type : T }

export type Options = {
    Targets : { Player }?,
    Default : boolean?,
}

export type StreamMethods = {
    AddTarget : (self : any, player : Player) -> (),
    RemoveTarget : (self : any, player : Player) -> (),
    GetTargets : (self : any) -> { Player },
    HasTarget : (self : any, player : Player) -> boolean,
    GetKey : (self : any) -> any,
}

-- A server stream: a DataState state plus the target methods.
export type Stream<T> = _Typed<T, DataState.State<T> & StreamMethods>
-- A client stream: a read-only DataState state.
export type ClientStream<T> = _Typed<T, DataState.ReadOnlyState<T>>

-- StreamAdded and StreamRemoved: (name, key), key nil for unkeyed streams.
export type StreamSignal = {
    Connect : (self : any, callback : (name : string, key : any) -> ()) -> Connection,
    Once : (self : any, callback : (name : string, key : any) -> ()) -> Connection,
    Wait : (self : any) -> (string, any),
}

-- Generic methods take self as unknown: a self typed any stops T being inferred.
export type Server = {
    MakeStream : <T>(self : unknown, nameOrDefinition : Definition<T> | string, initial : _NoInfer<T>, options : Options?) -> Stream<T>,
    MakeKeyedStream : <T>(self : unknown, nameOrDefinition : Definition<T> | string, key : any, initial : _NoInfer<T>, options : Options?) -> Stream<T>,
    WaitForStream : <T>(self : unknown, nameOrDefinition : Definition<T> | string, key : any?) -> Stream<T>,
    -- DataStream.Name, DataStream.Name[key]
    [string] : any,
}

export type Client = {
    WaitForStream : <T>(self : unknown, nameOrDefinition : Definition<T> | string, key : any?) -> ClientStream<T>,
    -- callback(key, stream) may return a cleanup function, or nothing.
    ObserveStreams : <T>(self : unknown, nameOrDefinition : Definition<T> | string,
        callback : (key : any, stream : ClientStream<T>) -> ...(() -> ())) -> Connection,
    StreamAdded : StreamSignal,
    StreamRemoved : StreamSignal,
    -- DataStreamClient.Name, DataStreamClient.Name[key]
    [string] : any,
}

--= Return Module =--
return {}
