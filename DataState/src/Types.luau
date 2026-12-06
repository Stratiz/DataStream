--!nonstrict
--[[
    Types.luau
    Authors: Stratiz

    Description:
        Exported types. Typed handles come from the _Handle type function, which
        needs the new type solver. nonstrict: strict flags type function bodies.
--]]

--= Types =--

export type Connection = {
    Connected : boolean,
    Disconnect : (self : Connection) -> (),
    Destroy : (self : Connection) -> (),
}

export type Change = {
    Path : { any },
    Value : any,
    Op : "Set" | "Insert" | "Remove",
    Position : number?,
    NewLength : number?,
}

export type Options = {
    Name : string?,
    ReadOnly : boolean?,
    OnWrite : ((change : Change) -> ())?,
    OnDestroy : (() -> ())?,
    RootMethods : { [string] : (...any) -> ...any }?,
    AllowLeaves : boolean?,
}

export type Controller = {
    Get : (self : Controller, path : { any }) -> any,
    Set : (self : Controller, path : { any }, value : any) -> any,
    -- controller:Insert(path, value) or controller:Insert(path, position, value)
    Insert : (self : Controller, path : { any }, ...any) -> (),
    Remove : (self : Controller, path : { any }, position : number?) -> any,
    Batch : (self : Controller, fn : () -> ()) -> (),
    Touch : (self : Controller, path : { any }) -> (),
    Destroy : (self : Controller) -> (),
}

-- readOnlyFlag drops everything that writes, rootFlag adds Destroy and Batch.
type function _Handle(value, connection, readOnlyFlag, rootFlag)
    local readOnly = readOnlyFlag:is("singleton") and readOnlyFlag:value() == true
    local isRoot = rootFlag:is("singleton") and rootFlag:value() == true

    -- Type == ignores property names ({ A : number } == { B : number }), so
    -- cache entries also match on this name aware outline, a few levels deep.
    local function outline(t : type, depth : number) : string
        if depth == 0 then
            return "~"
        end
        if t:is("singleton") then
            return "=" .. tostring(t:value())
        end
        if t:is("union") or t:is("intersection") then
            local parts = {}
            for _, component in t:components() do
                table.insert(parts, outline(component, depth - 1))
            end
            table.sort(parts)
            return t.tag .. "(" .. table.concat(parts, "|") .. ")"
        end
        if t:is("table") then
            local parts = {}
            for key, prop in t:properties() do
                local fieldType = prop.read or prop.write
                table.insert(parts, tostring(key:value()) .. ":" .. (if fieldType then outline(fieldType, depth - 1) else "?"))
            end
            table.sort(parts)
            local indexer = t:indexer()
            if indexer then
                table.insert(parts, "[" .. outline(indexer.index, depth - 1) .. "]" .. outline(indexer.readresult, depth - 1))
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return t.tag
    end

    -- Handles already built, so self-referencing data types terminate.
    local built : { { from : type, outline : string, to : type } } = {}
    local function lookup(t : type) : type?
        local shape = nil
        for _, entry in built do
            if entry.from == t then
                shape = shape or outline(t, 4)
                if entry.outline == shape then
                    return entry.to
                end
            end
        end
        return nil
    end

    local function withoutNil(t : type) : type?
        if t:is("union") then
            local parts = {}
            for _, component in t:components() do
                if not component:is("nil") then
                    table.insert(parts, component)
                end
            end
            if #parts == 1 then
                return parts[1]
            end
            return nil
        end
        return t
    end

    local function fn(params : { type }, returns : { type }) : type
        return types.newfunction({ head = params }, { head = returns })
    end

    -- Observe and Each callbacks may return a cleanup function, or nothing.
    local cleanup = fn({}, {})
    local function observer(params : { type }) : type
        return types.newfunction({ head = params }, { head = {}, tail = cleanup })
    end

    -- self is typed any.
    local function method(params : { type }, returns : { type }) : type
        local head = { types.any }
        for _, p in params do
            table.insert(head, p)
        end
        return fn(head, returns)
    end

    local build : (type, boolean, boolean) -> type

    build = function(v : type, isEntry : boolean, root : boolean) : type
        if v:is("any") or v:is("unknown") then
            return types.any
        end

        -- Not cached: nested occurrences of the root type mustn't get Destroy.
        if not root then
            local existing = lookup(v)
            if existing then
                return existing
            end
        end

        local node = types.newtable()
        if not root then
            table.insert(built, { from = v, outline = outline(v, 4), to = node })
        end

        local changedArg = if isEntry then types.optional(v) else v
        node:setreadproperty(types.singleton("Get"), method({}, { v }))
        node:setreadproperty(types.singleton("Changed"), method({ fn({ changedArg, changedArg }, {}) }, { connection }))
        node:setreadproperty(types.singleton("Observe"), method({ observer({ changedArg, types.optional(v) }) }, { connection }))
        if not readOnly then
            -- Entries under a dynamic key can be deleted by writing nil.
            node:setreadproperty(types.singleton("Set"), method({ if isEntry then types.optional(v) else v }, {}))
            node:setreadproperty(types.singleton("Touch"), method({}, {}))
        end
        if root then
            node:setreadproperty(types.singleton("Destroy"), method({}, {}))
            if not readOnly then
                node:setreadproperty(types.singleton("Batch"), method({ fn({}, {}) }, {}))
            end
        end

        local inner = withoutNil(v)

        -- A table type with a metatable is a leaf (an object, or Leaf<T>): opaque, like a number.
        if inner and inner:is("table") and inner:metatable() ~= nil then
            return node
        end

        if inner and inner:is("table") then
            for key, prop in inner:properties() do
                local fieldType = prop.read or prop.write
                if fieldType then
                    node:setreadproperty(key, build(fieldType, false, false))
                    if not readOnly then
                        node:setwriteproperty(key, fieldType)
                    end
                end
            end

            local indexer = inner:indexer()
            if indexer then
                local element = indexer.readresult
                local key = indexer.index
                -- Luau can't yet give an indexer different read and write types,
                -- so dynamic keys read as handles and are written with :Set().
                node:setindexer(key, build(element, true, false))

                local childCallback = fn({ key, element }, {})
                node:setreadproperty(types.singleton("ChildAdded"), method({ childCallback }, { connection }))
                node:setreadproperty(types.singleton("ChildRemoved"), method({ childCallback }, { connection }))
                node:setreadproperty(types.singleton("Each"), method({ observer({ key, element }) }, { connection }))

                if key:is("number") and not readOnly then
                    local insertAppend = method({ element }, {})
                    local insertAt = method({ types.number, element }, {})
                    node:setreadproperty(types.singleton("Insert"), types.intersectionof(insertAppend, insertAt))
                    node:setreadproperty(
                        types.singleton("Remove"),
                        method({ types.optional(types.number) }, { types.optional(element) })
                    )
                end
            else
                local childCallback = fn({ types.string, types.unknown }, {})
                node:setreadproperty(types.singleton("ChildAdded"), method({ childCallback }, { connection }))
                node:setreadproperty(types.singleton("ChildRemoved"), method({ childCallback }, { connection }))
                node:setreadproperty(types.singleton("Each"), method({ observer({ types.string, types.unknown }) }, { connection }))
            end
        end

        -- Luau checks `a.b += 1` against the read type of a.b (this handle), so
        -- arithmetic returns any; the operand is still checked.
        if not readOnly and inner and inner:is("number") then
            local arithmetic = fn({ node, types.number }, { types.any })
            node:setmetatable(types.newtable({
                [types.singleton("__add")] = arithmetic,
                [types.singleton("__sub")] = arithmetic,
                [types.singleton("__mul")] = arithmetic,
                [types.singleton("__div")] = arithmetic,
            }))
        end

        return node
    end

    return build(value, false, isRoot)
end

-- A state: the root handle.
export type State<T> = _Handle<T, Connection, false, true>
-- A state whose handles can't write (DataState.new with ReadOnly = true).
export type ReadOnlyState<T> = _Handle<T, Connection, true, true>
-- A handle below the root.
export type Node<T> = _Handle<T, Connection, false, false>
export type ReadOnlyNode<T> = _Handle<T, Connection, true, false>

export type New = (initial : {}, options : Options?) -> (State<any>, Controller)

-- A plain table marked with DataState:Leaf. The metatable is only in the type:
-- it makes typed handles treat the value as opaque, as they do objects.
export type Leaf<T> = setmetatable<T, { __leaf : true }>

--= Return Module =--
return {}
