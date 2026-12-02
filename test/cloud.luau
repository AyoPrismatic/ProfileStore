--!nocheck
-- lihfolk-ignore-file: datastore-no-pcall, datastore-setasync-player
-- (this file implements a fake DataStore; nothing here calls a real one)
-- Fake Roblox cloud for the ProfileStore spec: DataStores with versions, latency and
-- injected failures, plus MessagingService, shared by any number of fake servers. Each
-- server loads its own copy of the module with its own JobId. Time is virtual.

local fs = require("@lune/fs")

local H = require("./harness")
local task, S = H.task, H.scheduler

local Cloud = {}

local function copy(value)
	if type(value) ~= "table" then
		return value
	end
	local out = {}
	for k, v in value do
		out[k] = copy(v)
	end
	return out
end
Cloud.copy = copy

-- What a DataStore does to a value: JSON there and back, erroring on what it can't store.
local function toJson(value)
	local function check(v, path)
		local t = type(v)
		if t == "table" then
			for k, inner in v do
				if type(k) ~= "string" and type(k) ~= "number" then
					error(`104: Cannot store {typeof(k)} key in data store`, 0)
				end
				check(inner, path)
			end
		elseif t == "function" or t == "userdata" or t == "thread" then
			error(`104: Cannot store {t} in data store`, 0)
		end
	end
	check(value, "")
	return copy(value)
end

local moduleSource, upstreamSource
function Cloud.loadSources(baseline)
	moduleSource = fs.readFile("ProfileStore.luau")
	upstreamSource = fs.readFile(baseline or "test/upstream.luau")
end

local os_ = table.clone(os)
function os_.clock()
	return S.now + 5000
end
function os_.time(t)
	return if t then os.time(t) else math.floor(S.now) + 1700000000
end
Cloud.os = os_

local SortDirection = { Name = "SortDirection" }
local function enumItem(name)
	return H.setType({ Name = name, EnumType = SortDirection }, "EnumItem")
end
SortDirection.Ascending, SortDirection.Descending = enumItem("Ascending"), enumItem("Descending")
local DateTime = {
	fromUnixTimestamp = function(t)
		return H.setType({ UnixTimestampMillis = t * 1000 }, "DateTime")
	end,
}
H.class("DataStoreOptions")
H.methods.SetExperimentalFeatures = function() end

-- A cloud: { latency, fail(op, store, key) -> message?, stores, topics, calls, log }
function Cloud.new(options)
	local cloud = {
		latency = 0.1,
		stores = {},
		topics = {},
		calls = {},
		published = {},
		messaging = true,
	}
	for k, v in options or {} do
		cloud[k] = v
	end
	function cloud.store(name)
		cloud.stores[name] = cloud.stores[name] or {}
		return cloud.stores[name]
	end
	-- The raw stored value of a key (a copy), or nil.
	function cloud.raw(store, key)
		local entry = cloud.store(store)[key]
		return entry and copy(entry.value)
	end
	function cloud.put(store, key, value)
		local entry = cloud.store(store)[key] or { versions = {}, created = os_.time() * 1000 }
		cloud.store(store)[key] = entry
		entry.value = copy(value)
		table.insert(entry.versions, { value = copy(value), userIds = {}, metadata = {}, time = os_.time() * 1000 })
	end
	return cloud
end

local function keyInfo(entry, version)
	local v = entry.versions[version]
	local proxy = newproxy(true) -- DataStoreKeyInfo is userdata
	getmetatable(proxy).__index = {
		CreatedTime = entry.created,
		UpdatedTime = v.time,
		Version = tostring(version),
		GetMetadata = function()
			return copy(v.metadata)
		end,
		GetUserIds = function()
			return copy(v.userIds)
		end,
	}
	return proxy
end

local function dataStore(cloud, name)
	local function begin(op, key)
		cloud.calls[op] = (cloud.calls[op] or 0) + 1
		task.wait(cloud.latency)
		local message = cloud.fail and cloud.fail(op, name, key)
		if message then
			error(message, 0)
		end
	end
	local function write(key, value, userIds, metadata)
		local entry = cloud.store(name)[key]
		if not entry or entry.value == nil then
			entry = entry or { versions = {} }
			entry.created = os_.time() * 1000
			cloud.store(name)[key] = entry
		end
		entry.value = toJson(value)
		table.insert(entry.versions, {
			value = copy(entry.value),
			userIds = copy(userIds or {}),
			metadata = copy(metadata or {}),
			time = os_.time() * 1000,
		})
		return entry
	end
	local store = {}
	function store:GetAsync(key)
		begin("Get", key)
		local entry = cloud.store(name)[key]
		if not entry or entry.value == nil then
			return nil, nil
		end
		return copy(entry.value), keyInfo(entry, #entry.versions)
	end
	function store:SetAsync(key, value)
		begin("Set", key)
		write(key, value)
	end
	function store:UpdateAsync(key, transform)
		begin("Update", key)
		local entry = cloud.store(name)[key]
		local has = entry and entry.value ~= nil
		local value, userIds, metadata = transform(
			if has then copy(entry.value) else nil,
			if has then keyInfo(entry, #entry.versions) else nil
		)
		if value == nil then
			return nil, nil
		end
		entry = write(key, value, userIds, metadata)
		if (cloud.loseResponse or 0) > 0 then
			cloud.loseResponse -= 1
			error("502: the write went through, the response was lost", 0)
		end
		return copy(entry.value), keyInfo(entry, #entry.versions)
	end
	function store:RemoveAsync(key)
		begin("Remove", key)
		local entry = cloud.store(name)[key]
		if entry then
			entry.value = nil
		end
	end
	function store:GetVersionAsync(key, version)
		begin("GetVersion", key)
		local entry = cloud.store(name)[key]
		local n = tonumber(version)
		if not n then
			error("version id is not valid", 0)
		end
		if not entry or not entry.versions[n] then
			return nil, nil
		end
		return copy(entry.versions[n].value), keyInfo(entry, n)
	end
	function store:ListVersionsAsync(key, direction, minDate, maxDate)
		begin("ListVersions", key)
		local entry = cloud.store(name)[key]
		local items = {}
		for i, v in if entry then entry.versions else {} do
			if (not minDate or v.time >= minDate) and (not maxDate or v.time <= maxDate) then
				table.insert(items, { Version = tostring(i), CreatedTime = v.time })
			end
		end
		if direction == SortDirection.Descending then
			table.sort(items, function(a, b)
				return tonumber(a.Version) > tonumber(b.Version)
			end)
		end
		local size = cloud.pageSize or 2
		local page = 1
		local pages = {}
		local function update()
			pages.IsFinished = page * size >= #items
		end
		update()
		function pages:GetCurrentPage()
			return table.move(items, (page - 1) * size + 1, math.min(page * size, #items), 1, {})
		end
		function pages:AdvanceToNextPageAsync()
			begin("Advance", key)
			page += 1
			update()
		end
		return pages
	end
	return store
end

-- Loads ProfileStore as server `jobId`. options: studio ("NoAccess" | "NoInternet" | "Access"),
-- upstream = true for the unmodified upstream source, script = a Script's source to run.
function Cloud.server(cloud, jobId, options)
	options = options or {}
	local server = { JobId = jobId, closing = {}, prints = {}, alive = true }
	local game = H.instance("DataModel", "Game", nil, { PlaceId = 1, JobId = jobId })
	server.game = game
	local heartbeat = H.signal()
	server.heartbeat = heartbeat

	local DataStoreService = {}
	function DataStoreService:GetDataStore(name)
		local store = dataStore(cloud, name)
		if options.studio and options.studio ~= "Access" then
			store.SetAsync = function()
				task.wait(cloud.latency)
				error(
					if options.studio == "NoInternet"
						then "ConnectFail"
						else "403: Cannot write to DataStore from studio if API access is not enabled",
					0
				)
			end
		end
		return store
	end

	local MessagingService = {}
	function MessagingService:SubscribeAsync(topic, fn)
		task.wait(cloud.latency)
		if not cloud.messaging then
			error("MessagingService is down", 0)
		end
		local subscription = { fn = fn, server = server }
		cloud.topics[topic] = cloud.topics[topic] or {}
		table.insert(cloud.topics[topic], subscription)
		return {
			Connected = true,
			Disconnect = function()
				local list = cloud.topics[topic]
				local i = list and table.find(list, subscription)
				if i then
					table.remove(list, i)
				end
			end,
		}
	end
	function MessagingService:PublishAsync(topic, message)
		table.insert(cloud.published, { topic = topic, message = message })
		task.wait(cloud.latency)
		if not cloud.messaging then
			error("MessagingService is down", 0)
		end
		for _, subscription in table.clone(cloud.topics[topic] or {}) do
			if subscription.server.alive then
				task.spawn(subscription.fn, { Data = copy(message), Sent = os_.time() })
			end
		end
	end

	local guid = 0
	local services = {
		DataStoreService = DataStoreService,
		MessagingService = MessagingService,
		HttpService = {
			GenerateGUID = function()
				guid += 1
				return `{jobId}-{guid}`
			end,
		},
		RunService = {
			IsStudio = function()
				return options.studio ~= nil
			end,
			Heartbeat = heartbeat,
		},
	}
	H.data[game].methods = {
		GetService = function(_, name)
			return services[name] or H.services[name] or error(`no service {name}`)
		end,
		BindToClose = function(_, fn)
			table.insert(server.closing, fn)
		end,
	}

	local saved = {}
	local globals = {
		game = game,
		os = os_,
		DateTime = DateTime,
		Enum = { SortDirection = SortDirection },
		wait = task.wait,
		print = function(...)
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring((select(i, ...)))
			end
			table.insert(server.prints, table.concat(parts, " "))
		end,
	}
	for k, v in globals do
		saved[k] = H.globals[k] or false
		H.globals[k] = v
	end
	local container = H.instance("Folder", "ServerScriptService", game)
	server.container = container
	server.node = H.module("ProfileStore", container, if options.upstream then upstreamSource else moduleSource)
	server.module = H.require(server.node)
	if options.script then
		server.scriptNode = H.module("Script", container, options.script)
		H.require(server.scriptNode)
	end
	for k, v in saved do
		H.globals[k] = v or nil
	end

	-- Heartbeats only run while the test steps time (see Cloud.pump).
	table.insert(cloud, server)
	-- Runs BindToClose like Roblox: all callbacks in parallel, 30 s budget. Returns seconds used.
	function server.close()
		local start, left = S.now, #server.closing
		for _, fn in server.closing do
			task.spawn(function()
				fn()
				left -= 1
			end)
		end
		while left > 0 and S.now - start < 30 do
			task.wait()
		end
		server.alive = false
		heartbeat.list = {}
		return S.now - start, left == 0
	end
	-- A crash: nothing runs any more on this server (no saves, no messages).
	function server.crash()
		server.alive = false
		heartbeat.list = {}
	end
	return server
end

-- Fires every live server's Heartbeat each virtual frame for as long as the test runs.
function Cloud.pump(cloud)
	task.spawn(function()
		while true do
			task.wait()
			for _, server in ipairs(cloud) do
				if server.alive then
					H.fire(server.heartbeat, 1 / 60)
				end
			end
		end
	end)
end


return Cloud
