--!nonstrict
-- Prototype of DataState's typed handles (a Luau user-defined type function).
-- Checked with luau-analyze, new solver. See DataState/DESIGN.md section 6.
-- nonstrict: strict mode reports false positives inside type function bodies.

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
	Destroy: (self: Connection) -> (),
}

type function _Node(value, connection, readOnlyFlag)
	local readOnly = readOnlyFlag:is("singleton") and readOnlyFlag:value() == true

	-- Handles already built, so self-referencing data types terminate.
	local built: { { from: type, to: type } } = {}
	local function lookup(t: type): type?
		for _, entry in built do
			if entry.from == t then
				return entry.to
			end
		end
		return nil
	end

	local function withoutNil(t: type): type?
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

	local function fn(params: { type }, returns: { type }): type
		return types.newfunction({ head = params }, { head = returns })
	end

	-- Methods take self as `any`; the handle type is the receiver.
	local function method(params: { type }, returns: { type }): type
		local head = { types.any }
		for _, p in params do
			table.insert(head, p)
		end
		return fn(head, returns)
	end

	local build: (type, boolean) -> type

	build = function(v: type, isEntry: boolean): type
		if v:is("any") or v:is("unknown") then
			return types.any
		end

		local existing = lookup(v)
		if existing then
			return existing
		end

		local node = types.newtable()
		table.insert(built, { from = v, to = node })

		local changedArg = if isEntry then types.optional(v) else v
		node:setreadproperty(types.singleton("Read"), method({}, { v }))
		node:setreadproperty(
			types.singleton("Changed"),
			method({ fn({ changedArg, changedArg }, {}) }, { connection })
		)
		if not readOnly then
			-- Entries under a dynamic key can be deleted by writing nil.
			node:setreadproperty(types.singleton("Write"), method({ if isEntry then types.optional(v) else v }, {}))
		end

		local inner = withoutNil(v)

		if inner and inner:is("table") then
			for key, prop in inner:properties() do
				local fieldType = prop.read or prop.write
				if fieldType then
					node:setreadproperty(key, build(fieldType, false))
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
				-- so dynamic keys read as handles and are written with :Write().
				node:setindexer(key, build(element, true))

				local childCallback = fn({ key, element }, {})
				node:setreadproperty(types.singleton("ChildAdded"), method({ childCallback }, { connection }))
				node:setreadproperty(types.singleton("ChildRemoved"), method({ childCallback }, { connection }))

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
			end
		end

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

	return build(value, false)
end

export type State<T> = _Node<T, Connection, false>
export type ReadOnlyState<T> = _Node<T, Connection, true>

local DataState = {}

-- Untyped by default: callers opt in by annotating the result as State<T>.
function DataState.new(initial: {}): State<any>
	return nil :: any
end

-- Stand-in for a ReadOnly controlled state (DataStream's client mirrors).
function DataState.readOnly(initial: {}): ReadOnlyState<any>
	return nil :: any
end

return DataState
