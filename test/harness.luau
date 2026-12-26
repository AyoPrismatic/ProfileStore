--!strict
--!optimize 2
-- Offline stand-in for the Roblox runtime, used by the specs and benches next to it.
-- Runs on Lune (real Luau): `lune run test/spec`.
--
-- It is NOT Roblox: `task` is a deterministic virtual-time scheduler, instances are
-- plain tables with only the behaviour the packages need, and engine signals fire
-- immediately. Anything that depends on real engine behaviour still needs Studio.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local serde = require("@lune/serde")

local H = {}

-- Scheduler -------------------------------------------------------------------

type Callback = (...any) -> ...any
type Runnable = thread | Callback
type Deferred = { [number]: any, n: number, thread: thread, cancelled: boolean? }
type Timer = Deferred & { at: number, seq: number, start: number? }
type Fields = { [string]: any }
type Connection = { Connected: boolean, fn: Callback, Disconnect: (Connection) -> () }
type Signal = { list: {Connection}, read Connect: (Signal, Callback) -> Connection, read Once: (Signal, Callback) -> Connection }
type InstanceData = {
	class: string, props: Fields, children: {Fields}, parent: Fields?, events: {[string]: Signal},
	attributes: Fields, tags: {[string]: boolean}, methods: Fields?, nilable: {[string]: boolean}?,
	destroyed: boolean?, attributeSignals: {[string]: Signal}?, propSignals: {[string]: Signal}?,
	moduleSource: (string | ((Fields) -> any))?, moduleCache: {done: boolean?, value: any}?,
}

local S: {
	now: number, errors: {string}, warnings: {string}, deferred: {Deferred}, timers: {Timer}, seq: number,
} = { now = 0, errors = {}, warnings = {}, deferred = {}, timers = {}, seq = 0 }
H.scheduler = S

local function resume(thread: thread, ...: any)
	local ok, err = coroutine.resume(thread, ...)
	if not ok then
		table.insert(S.errors, tostring(err))
	end
end

local function toThread(fn: Runnable): thread
	if type(fn) == "thread" then
		return fn
	end
	assert(type(fn) == "function", "invalid argument #1 (function or thread expected)")
	return coroutine.create(fn)
end

local function flush()
	local rounds = 0
	while #S.deferred > 0 do
		rounds += 1
		if rounds > 100 then
			S.deferred = {}
			error("defer re-entrancy limit", 0)
		end
		local batch = S.deferred
		S.deferred = {}
		for _, item in batch do
			if not item.cancelled and coroutine.status(item.thread) == "suspended" then
				resume(item.thread, table.unpack(item, 1, item.n))
			end
		end
	end
end
H.flush = flush

local function addTimer(dt: number?, thread: thread, isWait: boolean, ...: any)
	S.seq += 1
	local timer = table.pack(...) :: Timer
	timer.at, timer.seq, timer.thread = S.now + math.max(dt or 0, 0), S.seq, thread
	timer.start = if isWait then S.now else nil
	table.insert(S.timers, timer)
end

-- Advance virtual time by dt and run everything due.
function H.step(dt: number?)
	dt = dt or 1 / 60
	flush() -- deferred work drains before the next frame starts
	S.now += dt
	local due: {Timer} = {}
	for i = #S.timers, 1, -1 do
		if S.timers[i].at <= S.now then
			table.insert(due, table.remove(S.timers, i) :: Timer)
		end
	end
	table.sort(due, function(a: Timer, b: Timer)
		if a.at ~= b.at then
			return a.at < b.at
		end
		return a.seq < b.seq
	end)
	for _, timer in due do
		if coroutine.status(timer.thread) == "suspended" and not timer.cancelled then
			if timer.start then
				resume(timer.thread, S.now - timer.start)
			else
				resume(timer.thread, table.unpack(timer, 1, timer.n))
			end
			flush()
		end
	end
	flush()
	local heartbeat = H.data[H.services.RunService].events.Heartbeat
	if heartbeat then
		H.fire(heartbeat, dt)
		flush()
	end
end

local task = {}
H.task = task

function task.spawn(fn: Runnable, ...: any)
	local thread = toThread(fn)
	if coroutine.status(thread) ~= "suspended" then
		error("cannot spawn non-suspended coroutine with arguments", 2)
	end
	resume(thread, ...)
	return thread
end

function task.defer(fn: Runnable, ...: any)
	local thread = toThread(fn)
	local item = table.pack(...) :: Deferred
	item.thread = thread
	table.insert(S.deferred, item)
	return thread
end

function task.delay(dt: number, fn: Runnable, ...: any)
	local thread = toThread(fn)
	addTimer(dt, thread, false, ...)
	return thread
end

function task.wait(dt: number?): number
	addTimer(dt, coroutine.running(), true)
	return coroutine.yield()
end

function task.cancel(thread: thread)
	for _, list in { S.deferred, S.timers } do
		for _, item in list do
			if item.thread == thread then
				item.cancelled = true
			end
		end
	end
	local status = coroutine.status(thread)
	if status == "running" or status == "normal" then
		error("cannot cancel thread", 2)
	end
	coroutine.close(thread)
end

function task.synchronize() end
function task.desynchronize() end

-- Engine signals --------------------------------------------------------------

local types: {[any]: string} = setmetatable({}, { __mode = "k" })
local nativeTypeof = typeof
function H.typeof(v)
	return types[v] or nativeTypeof(v)
end
function H.setType<T>(v: T, name: string): T
	types[v] = name
	return v
end

local RBXSignal = {}
RBXSignal.__index = RBXSignal
function RBXSignal.Connect(self: Signal, fn: Callback): Connection
	assert(type(fn) == "function", "Attempt to connect failed: Passed value is not a function")
	local connection = H.setType({ Connected = true, fn = fn }, "RBXScriptConnection")
	local list = self.list
	function connection.Disconnect(conn)
		conn.Connected = false
		local i = table.find(list, conn)
		if i then
			table.remove(list, i)
		end
	end
	table.insert(list, connection)
	return connection
end
RBXSignal.ConnectParallel = RBXSignal.Connect
function RBXSignal.Once(self: Signal, fn: Callback): Connection
	local connection: Connection
	connection = self:Connect(function(...)
		connection:Disconnect()
		fn(...)
	end)
	return connection
end
function RBXSignal.Wait(self: Signal)
	local thread = coroutine.running()
	self:Once(function(...)
		task.spawn(thread, ...)
	end)
	return coroutine.yield()
end
function H.signal(): Signal
	return H.setType(setmetatable({ list = {} }, RBXSignal), "RBXScriptSignal")
end
function H.fire(signal: Signal, ...: any)
	for _, connection in table.clone(signal.list) do
		if connection.Connected then
			task.spawn(connection.fn, ...)
		end
	end
end

-- Instances -------------------------------------------------------------------

-- class -> { super, events, props }
local classes: {[string]: {super: string?, events: {string}, props: Fields}} = {
	Instance = {
		events = {
			"ChildAdded",
			"ChildRemoved",
			"DescendantAdded",
			"DescendantRemoving",
			"AncestryChanged",
			"Destroying",
			"Changed",
			"AttributeChanged",
		},
		props = { Archivable = true },
	},
}
H.classes = classes
function H.class(name: string, super: string?, events: {string}?, props: Fields?)
	classes[name] = { super = super or "Instance", events = events or {}, props = props or {} }
end
H.class("LuaSourceContainer")
H.class("ModuleScript", "LuaSourceContainer")
H.class("Folder")
H.class("Configuration")
H.class("Player", nil, {}, { UserId = 1 })
H.class("RemoteEvent", nil, { "OnServerEvent", "OnClientEvent" })
H.class("UnreliableRemoteEvent", nil, { "OnServerEvent", "OnClientEvent" })
H.class("RemoteFunction")
H.class("BindableEvent", nil, { "Event" })

local methods = {}
H.methods = methods
-- Per-instance state lives on the instance: a weak-keyed table would keep every instance
-- alive, because its values point back at the keys.
local DATA = {}
local data: {[Fields]: InstanceData} = setmetatable({}, {
	__index = function(_, inst)
		return rawget(inst, DATA)
	end,
	__newindex = function(_, inst, value)
		rawset(inst, DATA, value)
	end,
})
H.data = data

local function superOf(class: string): string?
	if class == "Instance" then
		return nil
	end
	return classes[class] and classes[class].super or "Instance"
end

local function isA(class: string?, target: string)
	while class do
		if class == target then
			return true
		end
		class = superOf(class)
	end
	return false
end

local function findEvent(class: string?, name: string)
	while class do
		local info = classes[class]
		if info and table.find(info.events, name) then
			return true
		end
		class = superOf(class)
	end
	return false
end

local meta = {}
function meta.__index(self: Fields, key: string): any
	local d = data[self]
	if key == "Parent" then
		return d.parent
	end
	local value = d.props[key]
	if value ~= nil then
		return value
	end
	local method = (d.methods and d.methods[key]) or methods[key]
	if method then
		return method
	end
	if findEvent(d.class, key) then
		d.events[key] = d.events[key] or H.signal()
		return d.events[key]
	end
	for _, child in d.children do
		if data[child].props.Name == key then
			return child
		end
	end
	if d.nilable and d.nilable[key] then
		return nil
	end
	error(`{tostring(key)} is not a valid member of {d.class} "{d.props.Name}"`, 2)
end

local function emit(inst: Fields, name: string, ...: any)
	local event = data[inst].events[name]
	if event then
		H.fire(event, ...)
	end
end
H.emit = emit

local function setParent(self: Fields, parent: Fields?)
	local d = data[self]
	if d.parent == parent then
		return
	end
	if d.destroyed and parent then
		error(`The Parent property of {d.props.Name} is locked`, 3)
	end
	if d.parent then
		local old = d.parent
		local ancestor = old
		while ancestor do
			emit(ancestor, "DescendantRemoving", self)
			ancestor = data[ancestor].parent
		end
		table.remove(data[old].children, table.find(data[old].children, self))
		d.parent = nil
		emit(old, "ChildRemoved", self)
	end
	d.parent = parent
	if parent then
		table.insert(data[parent].children, self)
		emit(parent, "ChildAdded", self)
		local ancestor = parent
		while ancestor do
			emit(ancestor, "DescendantAdded", self)
			ancestor = data[ancestor].parent
		end
	end
	emit(self, "AncestryChanged", self, parent)
end

function meta.__newindex(self: Fields, key: string, value: any)
	if key == "Parent" then
		return setParent(self, value)
	end
	local d = data[self]
	local old = d.props[key]
	d.props[key] = value
	if value == nil then
		local nilable = d.nilable or {}
		d.nilable = nilable
		nilable[key] = true
	end
	if old ~= value then
		emit(self, "Changed", key)
		local signal = d.propSignals and d.propSignals[key]
		if signal then
			H.fire(signal)
		end
	end
end
function meta.__tostring(self: Fields)
	return data[self].props.Name
end

function H.instance(class: string, name: string?, parent: Fields?, props: Fields?): Fields
	local self: Fields = setmetatable({}, meta)
	local d: InstanceData = {
		class = class,
		props = { Name = name or class, ClassName = class },
		children = {},
		events = {},
		attributes = {},
		tags = {},
	}
	local c: string? = class
	while c do
		for key, value in if classes[c] then classes[c].props else {} do
			if d.props[key] == nil then
				d.props[key] = value
			end
		end
		c = superOf(c)
	end
	for key, value in props or {} do
		d.props[key] = value
	end
	data[self] = d
	types[self] = "Instance"
	if parent then
		setParent(self, parent)
	end
	return self
end
H.Instance = {
	new = function(class: string, parent: Fields?)
		if not classes[class] then
			error(`Unable to create an Instance of type "{class}"`, 2)
		end
		return H.instance(class, nil, parent)
	end,
}

function methods.IsA(self: Fields, class: string)
	return isA(data[self].class, class)
end
function methods.GetChildren(self: Fields)
	return table.clone(data[self].children)
end
function methods.GetDescendants(self: Fields)
	local out: {Fields} = {}
	local function walk(inst: Fields)
		for _, child in data[inst].children do
			table.insert(out, child)
			walk(child)
		end
	end
	walk(self)
	return out
end
function methods.FindFirstChild(self: Fields, name: string, recursive: boolean?): Fields?
	for _, child in if recursive then self:GetDescendants() else data[self].children do
		if data[child].props.Name == name then
			return child
		end
	end
	return nil
end
function methods.FindFirstChildOfClass(self: Fields, class: string): Fields?
	for _, child in data[self].children do
		if data[child].class == class then
			return child
		end
	end
	return nil
end
function methods.FindFirstChildWhichIsA(self: Fields, class: string): Fields?
	for _, child in data[self].children do
		if child:IsA(class) then
			return child
		end
	end
	return nil
end
function methods.FindFirstAncestor(self: Fields, name: string)
	local a = data[self].parent
	while a and data[a].props.Name ~= name do
		a = data[a].parent
	end
	return a
end
function methods.WaitForChild(self: Fields, name: string, timeout: number?): Fields?
	local start = S.now
	while true do
		local child = self:FindFirstChild(name)
		if child then
			return child
		end
		if timeout and S.now - start >= timeout then
			return nil
		end
		task.wait()
	end
end
function methods.IsDescendantOf(self: Fields, ancestor: Fields?)
	local a = data[self].parent
	while a do
		if a == ancestor then
			return true
		end
		a = data[a].parent
	end
	return ancestor == nil
end
function methods.IsAncestorOf(self: Fields, other: Fields)
	return other:IsDescendantOf(self)
end
function methods.GetFullName(self: Fields): string
	local parent = data[self].parent
	return if parent and data[parent].class ~= "DataModel" then parent:GetFullName() .. "." .. self.Name else self.Name
end
function methods.Destroy(self: Fields)
	local d = data[self]
	if d.destroyed then
		return
	end
	emit(self, "Destroying")
	setParent(self, nil)
	d.destroyed = true
	for _, child in table.clone(d.children) do
		child:Destroy()
	end
	for _, event in d.events do
		for _, connection in table.clone(event.list) do
			connection:Disconnect()
		end
	end
end
methods.Remove = methods.Destroy
function methods.ClearAllChildren(self: Fields)
	for _, child in self:GetChildren() do
		child:Destroy()
	end
end
function methods.SetAttribute(self: Fields, name: string, value: any)
	local d = data[self]
	if d.attributes[name] ~= value then
		d.attributes[name] = value
		emit(self, "AttributeChanged", name)
		local signal = d.attributeSignals and d.attributeSignals[name]
		if signal then
			H.fire(signal)
		end
	end
end
function methods.GetAttribute(self: Fields, name: string)
	return data[self].attributes[name]
end
function methods.GetAttributes(self: Fields)
	return table.clone(data[self].attributes)
end
function methods.GetAttributeChangedSignal(self: Fields, name: string)
	local d = data[self]
	local signals = d.attributeSignals or {}
	d.attributeSignals = signals
	signals[name] = signals[name] or H.signal()
	return signals[name]
end
function methods.GetPropertyChangedSignal(self: Fields, name: string)
	local d = data[self]
	local signals = d.propSignals or {}
	d.propSignals = signals
	signals[name] = signals[name] or H.signal()
	return signals[name]
end
function methods.AddTag(self: Fields, tag: string)
	data[self].tags[tag] = true
end
function methods.HasTag(self: Fields, tag: string)
	return data[self].tags[tag] == true
end

-- game and services -----------------------------------------------------------

H.class("DataModel", nil, { "Close" })
H.game = H.instance("DataModel", "Game")
local services: {[string]: Fields} = {}
H.services = services
-- Register a fake service: `m` holds methods (called with self), `events` engine signals.
function H.service(name: string, events: {string}?, m: Fields?, props: Fields?)
	H.class(name, nil, events)
	local service = H.instance(name, name, H.game, props)
	data[service].methods = m
	services[name] = service
	return service
end
data[H.game].methods = {
	GetService = function(_, name: string)
		return services[name] or error(`'{name}' is not a valid Service name (harness)`, 2)
	end,
	BindToClose = function(_, fn)
		H.onClose = H.onClose or {}
		table.insert(H.onClose, fn)
	end,
}

-- What RunService reports; flip these before loading a module to test the other side.
H.env = { server = true, client = false, studio = false, running = true }
H.service(
	"RunService",
	{ "Heartbeat", "Stepped", "RenderStepped", "PreRender", "PreAnimation", "PreSimulation", "PostSimulation" },
	{
		IsServer = function()
			return H.env.server
		end,
		IsClient = function()
			return H.env.client
		end,
		IsStudio = function()
			return H.env.studio
		end,
		IsRunning = function()
			return H.env.running
		end,
		IsRunMode = function()
			return false
		end,
		IsEdit = function()
			return false
		end,
	}
)
H.service("ReplicatedStorage")
H.service("ServerScriptService")
H.service("ServerStorage")
H.service("Workspace")

-- Module loading --------------------------------------------------------------


-- Set PROFILESTORE_CODEGEN=1 to repeat the suite with Lune native codegen.
H.options = {
	optimizationLevel = 2,
	codegenEnabled = process.env.PROFILESTORE_CODEGEN == "1",
	maxSteps = nil :: number?,
}
local globals: Fields = {
	game = H.game,
	workspace = services.Workspace,
	task = task,
	typeof = H.typeof,
	Instance = H.Instance,
	warn = function(...)
		local parts = table.pack(...)
		for i = 1, parts.n do
			parts[i] = tostring(parts[i])
		end
		table.insert(S.warnings, table.concat(parts, " "))
	end,
}

H.globals = globals

local function resolve(from: Fields, path: string): Fields
	local parts = string.split(path, "/")
	local first = table.remove(parts, 1)
	local node
	if first == "@self" then
		node = from
	elseif first == "." then
		node = from.Parent
	elseif first == ".." then
		node = from.Parent.Parent
	else
		error(`harness: unsupported require path "{path}"`, 3)
	end
	for _, part in parts do
		node = if part == ".."
			then node.Parent
			else node:FindFirstChild(part) or error(`harness: "{path}" not found from {from:GetFullName()}`, 3)
	end
	return node
end

-- Runs the module's source with the fake globals in scope as locals, so builtins keep
-- their fast paths (a custom environment would turn those off and distort benches).
function H.require(node: Fields): any
	local entry = data[node].moduleCache
	if entry then
		assert(entry.done, "Requested module was required recursively")
		return entry.value
	end
	local source = data[node].moduleSource
	if not source then
		error(`harness: {tostring(node)} is not a loaded ModuleScript`, 2)
	end
	entry = { done = false :: boolean?, value = nil :: any }
	data[node].moduleCache = entry
	if type(source) == "function" then
		entry.value = source(node)
	else
		local names = { "script", "require" }
		local values: {any} = {
			node,
			function(target)
				return H.require(if type(target) == "string" then resolve(node, target) else target)
			end,
		}
		for name, value in H.globals do
			table.insert(names, name)
			table.insert(values, value)
		end
		local code = `local {table.concat(names, ",")}=... {source}`
		local bytecode = luau.compile(code, { optimizationLevel = H.options.optimizationLevel, debugLevel = 1 })
		local chunk = luau.load(bytecode, { debugName = node.Name, codegenEnabled = H.options.codegenEnabled })
		entry.value = chunk(table.unpack(values))
	end
	entry.done = true
	return entry.value
end

-- A ModuleScript from source text, or from a function returning the module's value.
function H.module(name: string, parent: Fields?, source: string | ((Fields) -> any))
	local node = H.instance("ModuleScript", name, parent)
	data[node].moduleSource = source
	return node
end

-- Mirrors how Rojo maps a file or folder to ModuleScripts/Folders.
function H.tree(path: string, name: string, parent: Fields?): Fields
	if fs.isFile(path) then
		return H.module(name, parent, fs.readFile(path))
	end
	local node
	for _, ext in { "luau", "lua" } do
		if fs.isFile(`{path}/init.{ext}`) then
			node = H.module(name, parent, fs.readFile(`{path}/init.{ext}`))
		end
	end
	node = node or H.instance("Folder", name, parent)
	for _, file in fs.readDir(path) do
		local full = `{path}/{file}`
		if fs.isDir(full) then
			H.tree(full, file, node)
		else
			local base = string.match(file, "^(.+)%.luau$") or string.match(file, "^(.+)%.lua$")
			if base and base ~= "init" and not string.match(base, "%.test$") and not string.match(base, "%.spec$") then
				H.module(base, node, fs.readFile(full))
			end
		end
	end
	return node
end

-- Tests -----------------------------------------------------------------------

local results: {{ id: string, status: string, note: string? }} = {}
local seen = {}
local filter = process.args[1]

function H.reset()
	S.errors, S.warnings, S.deferred, S.timers = {}, {}, {}, {}
end

-- Takes (and clears) the errors raised inside scheduled threads so far.
function H.takeErrors()
	local errors = S.errors
	S.errors = {}
	return errors
end

local function runTest(fn: () -> ...any): string?
	H.reset()
	local finished, failure: string? = false, nil
	local thread = coroutine.create(function()
		local ok, err = xpcall(fn, function(e)
			return `{tostring(e)}\n{debug.traceback("", 2)}`
		end)
		finished, failure = true, if ok then nil else err
	end)
	local ok, err = coroutine.resume(thread)
	local steps = 0
	while ok and not finished and coroutine.status(thread) == "suspended" and steps < (H.options.maxSteps or 20000) do
		steps += 1
		H.step()
	end
	if not ok then
		failure = tostring(err)
	elseif not finished then
		failure = "test never finished (thread yielded forever or was cancelled)"
	end
	if #S.errors > 0 then
		failure = `{if failure then failure .. "\nalso " else ""}unexpected error in a scheduled thread: {S.errors[1]}`
	end
	return failure
end

local function record(id: string, status: string, note: string?)
	assert(not seen[id], `duplicate test id {id}`)
	seen[id] = true
	table.insert(results, { id = id, status = status, note = note })
	if status ~= "pass" then
		print(`[{status}] {id}{if note then `: {note}` else ""}`)
	end
end

function H.test(id: string, fn: () -> ())
	if filter and not string.find(id, filter, 1, true) then
		return
	end
	local failure = runTest(fn)
	record(id, if failure then "fail" else "pass", failure)
end

-- A test that documents an existing bug: it must fail, and turns red once it passes,
-- so it gets promoted to H.test together with the fix.
function H.known(id: string, reason: string, fn: () -> ())
	if filter and not string.find(id, filter, 1, true) then
		return
	end
	local failure = runTest(fn)
	-- A hang is never an accepted repro: it usually means the test itself is broken.
	if failure and string.find(failure, "^test never finished") then
		return record(id, "fail", failure)
	end
	record(
		id,
		if failure then "known_failure" else "fail",
		if failure then reason else "known failure now passes; promote it to a normal test"
	)
end

function H.eq(actual: unknown, expected: unknown, label: string?)
	if actual ~= expected then
		error(`{label or "value"}: expected {tostring(expected)}, got {tostring(actual)}`, 2)
	end
end

function H.deepEq(actual: unknown, expected: unknown, label: string?)
	local function same(a: any, b: any): boolean
		if a == b or (a ~= a and b ~= b) then
			return true
		end
		if type(a) ~= "table" or type(b) ~= "table" then
			return false
		end
		for k, v in a do
			if not same(v, b[k]) then
				return false
			end
		end
		for k in b do
			if a[k] == nil then
				return false
			end
		end
		return true
	end
	if not same(actual, expected) then
		local function show(v)
			local ok, s = pcall(serde.encode, "json", v)
			return if ok then s else tostring(v)
		end
		error(`{label or "value"}: expected {show(expected)}, got {show(actual)}`, 2)
	end
end

function H.throws(fn: () -> ...any, pattern: string?)
	local ok, err = pcall(fn)
	if ok then
		error("expected an error", 2)
	end
	if pattern and not string.find(tostring(err), pattern) then
		error(`expected an error matching "{pattern}", got "{tostring(err)}"`, 2)
	end
	return err
end

-- Prints totals, writes every result by test id to `jsonPath`, exits 1 on failures.
function H.finish(jsonPath: string?)
	local counts: {[string]: number} = { pass = 0, fail = 0, known_failure = 0 }
	local lines = {}
	for _, result in results do
		counts[result.status] += 1
		local id = serde.encode("json", result.id)
		local note = if result.note then `, "note": {serde.encode("json", string.split(result.note, "\n")[1])}` else ""
		table.insert(lines, `\t\t\{"id": {id}, "status": "{result.status}"{note}}`)
	end
	print(`{counts.pass} passed, {counts.fail} failed, {counts.known_failure} known failures`)
	if jsonPath and not filter then
		fs.writeFile(
			jsonPath,
			`\{\n\t"passed": {counts.pass},\n\t"failed": {counts.fail},\n\t"known_failures": {counts.known_failure},\n\t"tests": [\n{table.concat(
				lines,
				",\n"
			)}\n\t]\n}\n`
		)
	end
	process.exit(if counts.fail > 0 then 1 else 0)
end

-- Benches ---------------------------------------------------------------------

-- Lune cannot force a collection, so allocate until a weak reference dies (twice = full cycle).
function H.collect()
	for _ = 1, 2 do
		local weak = setmetatable({ {} }, { __mode = "v" })
		while weak[1] do
			for _ = 1, 100 do
				table.create(1000)
			end
		end
	end
end

-- cases: array of { name, setup(impl) -> state, run(impl, state) }. Runs baseline and
-- current alternately, GC before each timed region, prints the median of `runs` each.
function H.bench(baseline: Fields, current: Fields, cases: {{any}}, runs: number?)
	runs = runs or 15
	local function median(list: {number})
		table.sort(list)
		return list[(#list + 1) // 2]
	end
	for _, case in cases do
		if filter and not string.find(case[1], filter, 1, true) then
			continue
		end
		local times: {{number}} = { {}, {} }
		for i = 1, runs + 2 do
			for side = 1, 2 do
				local which = if i % 2 == 0 then side else 3 - side
				local impl = if which == 1 then baseline else current
				local state = case[2](impl)
				H.reset()
				H.collect()
				local start = os.clock()
				case[3](impl, state)
				local elapsed = os.clock() - start
				if i > 2 then
					table.insert(times[which], elapsed)
				end
			end
		end
		local a, b = median(times[1]), median(times[2])
		print(
			string.format("%-36s base %9.3f ms   now %9.3f ms   %+6.1f%%", case[1], a * 1e3, b * 1e3, (b / a - 1) * 100)
		)
	end
end

return H
