--!strict
--!optimize 2
-- lihfolk-ignore-file: datastore-no-pcall, datastore-setasync-player
-- (the calls go to the fake cloud, and an unexpected error must fail the test)
-- ProfileStore spec. Run from the repo root: `lune run test/spec` (optional arg: id filter).
-- Runs the upstream Studio suite (ProfileStoreTest.server.luau) offline in two modes, then
-- covers the API, session locking between servers, messages, versions, failures, shutdown
-- and auto-save against the fake cloud in test/cloud.luau. Results go to test/tests.json.

local fs = require("@lune/fs")
local H = require("./harness")
local Cloud = require("./cloud")
local eq, deepEq, throws = H.eq, H.deepEq, H.throws
local task, S = H.task, H.scheduler
H.options.maxSteps = 100000
Cloud.loadSources()

local function test(id: string, fn: () -> ())
	H.test(id, fn)
end

local function world(options: Cloud.Options?)
	local cloud = Cloud.new(options)
	Cloud.pump(cloud)
	return cloud
end
local function waitUntil(fn: () -> boolean, seconds: number?, label: string?)
	local start = S.now
	while not fn() do
		if S.now - start > (seconds or 30) then
			error(`timed out waiting for {label or "condition"}`, 2)
		end
		task.wait()
	end
	return S.now - start
end
local function idle(server: {read module: {[string]: any}})
	local state = server.module.Test()
	return next(state.ActiveSessionCheck) == nil
		and #state.AutoSaveList == 0
		and state.ActiveProfileLoadJobs == 0
		and state.ActiveProfileSaveJobs == 0
		and next(state.UpdateQueue) == nil
end

-- Upstream suite --------------------------------------------------------------

do
	local script = fs.readFile("ProfileStoreTest.server.luau")
	for _, mode in { "Access", "NoAccess" } do
		local lines = {}
		test(`upstream/{mode}/suite-runs`, function()
			local cloud = world()
			local server = Cloud.server(cloud, "job", { studio = mode, script = script })
			waitUntil(function()
				return string.find(server.prints[#server.prints] or "", "Test %a+ ") ~= nil
			end, 1500, "the upstream suite")
			for _, line in server.prints do
				local name, result = string.match(line, "^%[PS_TEST%]: (.+): (%u+) ")
				if result then
					table.insert(lines, { name = name, ok = result == "PASS" })
				end
			end
			H.takeErrors()
		end)
		for _, line in lines do
			test(`upstream/{mode}/{line.name}`, function()
				eq(line.ok, true)
			end)
		end
		test(`upstream/{mode}/count`, function()
			eq(#lines, if mode == "Access" then 13 else 12)
		end)
	end
end

-- Module surface --------------------------------------------------------------

test("module/surface", function()
	local M = Cloud.server(world(), "a").module
	eq(M.IsClosing, false)
	eq(M.IsCriticalState, false)
	eq(M.DataStoreState, "Access")
	for _, name in { "OnError", "OnOverwrite", "OnCriticalToggle" } do
		eq(type(M[name].Connect), "function")
	end
end)

test("module/studio-states", function()
	for _, mode in { "Access", "NoAccess", "NoInternet" } do
		local server = Cloud.server(world(), "a", { studio = mode })
		eq(server.module.DataStoreState, "NotReady")
		task.wait(0.5)
		eq(server.module.DataStoreState, mode)
	end
end)

test("module/new-validation", function()
	local M = Cloud.server(world(), "a").module
	throws(function()
		M.New(1)
	end, 'Invalid or missing "store_name"')
	throws(function()
		M.New("")
	end, "store_name cannot be an empty string")
	throws(function()
		M.New(string.rep("x", 51))
	end, "store_name is too long")
	throws(function()
		M.New("a", 5)
	end, "Invalid template argument")
	eq(M.New("a").Name, "a")
	eq(M.New("a").Mock.Name, "a")
end)

test("module/set-constant-validation", function()
	local M = Cloud.server(world(), "a").module
	throws(function()
		M.SetConstant("AUTO_SAVE_PERIOD", "x")
	end, "Invalid value type")
	throws(function()
		M.SetConstant("NOPE", 1)
	end, "Invalid constant name")
	for _, name in {
		"AUTO_SAVE_PERIOD",
		"LOAD_REPEAT_PERIOD",
		"FIRST_LOAD_REPEAT",
		"SESSION_STEAL",
		"ASSUME_DEAD",
		"START_SESSION_TIMEOUT",
		"CRITICAL_STATE_ERROR_COUNT",
		"CRITICAL_STATE_ERROR_EXPIRE",
		"CRITICAL_STATE_EXPIRE",
		"MAX_MESSAGE_QUEUE",
	} do
		M.SetConstant(name, 100)
	end
end)

test("keys/validation", function()
	local store = Cloud.server(world(), "a").module.New("s")
	for _, method in { "StartSessionAsync", "MessageAsync", "GetAsync", "RemoveAsync", "VersionQuery" } do
		throws(function()
			store[method](store, 5, {})
		end, "profile_key")
		throws(function()
			store[method](store, "", {})
		end, "Invalid profile_key")
	end
	for _, method in { "StartSessionAsync", "MessageAsync", "GetAsync" } do
		throws(function()
			store[method](store, string.rep("k", 51), {})
		end, "profile_key is too long")
	end
	throws(function()
		store:MessageAsync("k", "text")
	end, "message must be a table")
	throws(function()
		store:StartSessionAsync("k", 5)
	end, "Invalid params")
end)

-- Sessions on one server ------------------------------------------------------

test("session/new-profile-fields", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s", { Coins = 5, Nested = { x = 1 } })
	local p = store:StartSessionAsync("k")
	deepEq(p.Data, { Coins = 5, Nested = { x = 1 } })
	deepEq(p.LastSavedData, p.Data)
	eq(p.LastSavedData ~= p.Data, true)
	eq(p.LastSavedData.Nested ~= p.Data.Nested, true)
	eq(p.SessionLoadCount, 1)
	deepEq(p.Session, { PlaceId = 1, JobId = "a" })
	eq(p.Key, "k")
	eq(p.ProfileStore, store)
	eq(p:IsActive(), true)
	deepEq(p.UserIds, {})
	deepEq(p.RobloxMetaData, {})
	local raw = cloud.raw("s", "k")
	deepEq(raw.Data, { Coins = 5, Nested = { x = 1 } })
	eq(raw.MetaData.ActiveSession[2], "a")
	eq(raw.MetaData.SessionLoadCount, 1)
	deepEq(raw.GlobalUpdates, { 0, {} })
end)

test("session/template-not-shared", function()
	local template = { List = {} }
	local store = Cloud.server(world(), "a").module.New("s", template)
	local a, b = store:StartSessionAsync("a"), store:StartSessionAsync("b")
	table.insert(a.Data.List, 1)
	eq(#b.Data.List, 0)
	eq(#template.List, 0)
end)

test("session/end-saves-and-releases", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { Coins = 0 })
	local p = store:StartSessionAsync("k")
	p.Data.Coins = 7
	local log = {}
	p.OnSave:Connect(function()
		table.insert(log, "save")
		p.Data.Coins += 1
	end)
	p.OnLastSave:Connect(function(reason: string)
		table.insert(log, "last:" .. reason)
	end)
	p.OnSessionEnd:Connect(function()
		table.insert(log, "end")
	end)
	p.OnAfterSave:Connect(function(data: {Coins: number})
		table.insert(log, "after:" .. data.Coins)
	end)
	p:EndSession()
	eq(p:IsActive(), false)
	task.wait(1)
	deepEq(log, { "save", "last:Manual", "end", "after:8" })
	local raw = cloud.raw("s", "k")
	eq(raw.Data.Coins, 8)
	eq(raw.MetaData.ActiveSession, nil)
	eq(p.LastSavedData.Coins, 8)
	p:EndSession() -- no-op
	task.wait(1)
	eq(#log, 4)
	eq(idle(server), true)
end)

test("session/already-loaded-errors", function()
	local store = Cloud.server(world(), "a").module.New("s")
	store:StartSessionAsync("k")
	throws(function()
		store:StartSessionAsync("k")
	end, "is already loaded in this session")
end)

test("session/reload-after-end", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { n = 0 })
	for i = 1, 5 do
		local p = store:StartSessionAsync("k")
		eq(p.Data.n, i - 1)
		eq(p.SessionLoadCount, i)
		p.Data.n = i
		p:EndSession()
	end
	task.wait(1)
	eq(cloud.raw("s", "k").Data.n, 5)
	eq(idle(server), true)
end)

test("session/concurrent-starts-last-wins", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s")
	local results: {{[string]: any} | false}, done = {}, 0
	for i = 1, 4 do
		task.spawn(function()
			results[i] = store:StartSessionAsync("k") or false
			done += 1
		end)
	end
	waitUntil(function()
		return done == 4
	end)
	deepEq({ results[1], results[2], results[3] }, { false, false, false })
	local winner = assert(results[4])
	eq(winner:IsActive(), true)
	eq(cloud.calls.Update, 1)
	winner:EndSession()
	task.wait(1)
	eq(idle(server), true)
end)

test("session/shared-load-failure-retries-for-newest-caller", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { Coins = 0 })
	local initial = store:StartSessionAsync("k")
	initial.Data.Coins = 42
	initial:EndSession()
	waitUntil(function()
		return idle(server)
	end)

	local attempts = 0
	cloud.fail = function(op: string): string?
		if op == "Update" then
			attempts += 1
			if attempts == 1 then
				return "502"
			end
		end
		return nil
	end
	local superseded = 0
	for _ = 1, 2 do
		task.spawn(function()
			eq(store:StartSessionAsync("k"), nil)
			superseded += 1
		end)
	end
	local winner = store:StartSessionAsync("k")
	eq(superseded, 2)
	eq(attempts, 2)
	eq(winner.Data.Coins, 42)
	eq(winner:IsActive(), true)
	eq(#server.module.Test().AutoSaveList, 1)
	winner:EndSession()
	waitUntil(function()
		return idle(server)
	end)
end)

test("session/cancel", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s")
	eq(
		store:StartSessionAsync("k", {
			Cancel = function()
				return true
			end,
		}),
		nil
	)
	eq(cloud.calls.Update, nil)
	-- Cancelled while loading: the session must be released again.
	local cancelled = false
	task.delay(0.05, function()
		cancelled = true
	end)
	eq(
		store:StartSessionAsync("k", {
			Cancel = function()
				return cancelled
			end,
		}),
		nil
	)
	task.wait(1)
	local raw = cloud.raw("s", "k")
	eq(raw and raw.MetaData.ActiveSession, nil)
	eq(idle(server), true)
end)

test("session/reconcile", function()
	local cloud = world()
	cloud.put("s", "k", {
		Data = { a = 1, nested = { x = 1 }, [1] = "keep" },
		MetaData = { ProfileCreateTime = 1, SessionLoadCount = 3, MetaTags = {} },
		GlobalUpdates = { 0, {} },
	})
	local template = { a = 5, b = { 1, 2 }, nested = { x = 9, y = 2 }, [2] = "number keys are skipped" }
	local p = Cloud.server(cloud, "a").module.New("s", template):StartSessionAsync("k")
	p:Reconcile()
	deepEq(p.Data, { a = 1, b = { 1, 2 }, nested = { x = 1, y = 2 }, [1] = "keep" })
	eq(p.Data.b ~= template.b, true)
	eq(p.SessionLoadCount, 4)
	eq(p.FirstSessionTime, 1)
end)

test("session/user-ids", function()
	local cloud = world()
	local p = Cloud.server(cloud, "a").module.New("s"):StartSessionAsync("k")
	p:AddUserId(10)
	p:AddUserId(10)
	p:AddUserId(-5) -- ignored on the live store
	p:AddUserId(1.5)
	p:AddUserId("x")
	p:AddUserId(20)
	p:RemoveUserId(20)
	p:RemoveUserId(99)
	p:RemoveUserId("x")
	eq(#S.warnings, 3)
	p.RobloxMetaData = { tag = "v" }
	p:EndSession()
	task.wait(1)
	deepEq(p.KeyInfo:GetUserIds(), { 10 })
	deepEq(p.KeyInfo:GetMetadata(), { tag = "v" })
end)

test("save/manual", function()
	local cloud = world()
	local p = Cloud.server(cloud, "a").module.New("s", { n = 0 }):StartSessionAsync("k")
	p.Data.n = 3
	p:Save()
	p.OnAfterSave:Wait()
	eq(cloud.raw("s", "k").Data.n, 3)
	eq(cloud.raw("s", "k").MetaData.ActiveSession[2], "a")
	p:EndSession()
	p:Save()
	eq(#S.warnings, 1)
end)

test("save/non-table-data-errors", function()
	local p = Cloud.server(world(), "a").module.New("s"):StartSessionAsync("k")
	p.Data = 5
	p:Save()
	local errors = H.takeErrors()
	eq(#errors, 1)
	eq(string.find(errors[1], 'set "Profile.Data" to a non%-table value') ~= nil, true)
end)

test("save/auto-save-round-robin", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	server.module.SetConstant("AUTO_SAVE_PERIOD", 60)
	local store = server.module.New("s", { n = 0 })
	local saves = {}
	for i = 1, 6 do
		local p = store:StartSessionAsync(`k{i}`)
		saves[i] = 0
		p.OnAfterSave:Connect(function()
			saves[i] += 1
		end)
	end
	task.wait(400)
	for i = 1, 6 do
		eq(saves[i] >= 5 and saves[i] <= 7, true, `saves of profile {i} ({saves[i]})`)
	end
end)

test("save/auto-save-survives-removals", function()
	local server = Cloud.server(world(), "a")
	server.module.SetConstant("AUTO_SAVE_PERIOD", 10)
	local store = server.module.New("s", { n = 0 })
	local profiles = {}
	for i = 1, 20 do
		profiles[i] = store:StartSessionAsync(`k{i}`)
	end
	for i = 1, 20, 2 do
		profiles[i]:EndSession()
		task.wait(1)
	end
	for i = 20, 2, -2 do
		profiles[i]:EndSession()
		task.wait(1)
	end
	task.wait(2)
	eq(idle(server), true)
end)

-- Between servers -------------------------------------------------------------

test("lock/second-server-takes-over-through-messaging", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	local pa = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	task.wait(1)
	pa.Data.n = 42
	local reason
	pa.OnLastSave:Connect(function(r)
		reason = r
	end)
	local start = S.now
	local pb = b.module.New("s", { n = 0 }):StartSessionAsync("k")
	eq(reason, "External")
	eq(pa:IsActive(), false)
	eq(pb.Data.n, 42)
	eq(pb:IsActive(), true)
	eq(S.now - start < 10, true, "take-over time")
	eq(cloud.raw("s", "k").MetaData.ActiveSession[2], "b")
end)

test("lock/take-over-without-messaging-uses-auto-save", function()
	local cloud = world({ messaging = false })
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	a.module.SetConstant("AUTO_SAVE_PERIOD", 10)
	local pa = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	pa.Data.n = 42
	local pb = b.module.New("s", { n = 0 }):StartSessionAsync("k")
	eq(pa:IsActive(), false)
	eq(pb.Data.n, 42)
	H.takeErrors() -- MessagingService is down
end)

test("lock/crashed-server-is-stolen-after-session-steal", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	local pa = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	pa.Data.n = 42
	pa:Save()
	task.wait(1)
	a.crash()
	local start = S.now
	local pb = b.module.New("s", { n = 0 }):StartSessionAsync("k")
	eq(pb.Data.n, 42)
	local took = S.now - start
	eq(took > 35 and took < 60, true, `steal after {took}`)
end)

test("lock/assume-dead", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	a.module.New("s"):StartSessionAsync("k")
	a.crash()
	task.wait(640)
	local start = S.now
	eq(b.module.New("s"):StartSessionAsync("k"):IsActive(), true)
	eq(S.now - start < 1, true)
end)

test("lock/steal-param", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	local pa = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	pa.Data.n = 1
	local start = S.now
	local pb = b.module.New("s", { n = 0 }):StartSessionAsync("k", { Steal = true })
	eq(S.now - start < 1, true)
	eq(pb.Data.n, 0)
	-- The old owner must not overwrite the new one.
	pb.Data.n = 2
	pb:Save()
	task.wait(1)
	pa:Save()
	task.wait(1)
	eq(pa:IsActive(), false)
	eq(cloud.raw("s", "k").Data.n, 2)
end)

test("lock/newer-request-wins-between-two-waiting-servers", function()
	local cloud = world({ messaging = false })
	local a, b, c = Cloud.server(cloud, "a"), Cloud.server(cloud, "b"), Cloud.server(cloud, "c")
	a.module.New("s"):StartSessionAsync("k")
	a.crash()
	local rb, rc = nil, nil
	task.spawn(function()
		rb = b.module.New("s"):StartSessionAsync("k") or false
	end)
	task.wait(2)
	task.spawn(function()
		rc = c.module.New("s"):StartSessionAsync("k") or false
	end)
	waitUntil(function()
		return rb ~= nil and rc ~= nil
	end, 200)
	eq(rb, false)
	eq(rc and rc:IsActive(), true)
	H.takeErrors()
end)

test("lock/old-owner-cannot-write-after-same-server-reload", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local store = a.module.New("s", { n = 0 })
	local p1 = store:StartSessionAsync("k")
	p1.Data.n = 1
	p1:EndSession()
	local p2 = store:StartSessionAsync("k")
	p2.Data.n = 2
	p2:Save()
	task.wait(2)
	eq(cloud.raw("s", "k").Data.n, 2)
	eq(p2:IsActive(), true)
end)

test("bug/waiting-start-and-second-start-on-same-server", function()
	-- Two calls for one key while another (dead) server holds the lock: at most one active
	-- profile may come out, and nothing may be left behind.
	local cloud = world({ messaging = false })
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	a.module.New("s"):StartSessionAsync("k")
	a.crash()
	local store = b.module.New("s")
	local results: {{[string]: any} | false}, done = {}, 0
	for i = 1, 2 do
		task.spawn(function()
			results[i] = store:StartSessionAsync("k") or false
			done += 1
		end)
		task.wait(2)
	end
	waitUntil(function()
		return done == 2
	end, 200)
	local active = 0
	for _, p in results do
		if p and p:IsActive() then
			active += 1
		end
	end
	eq(active, 1, "active profiles")
	H.takeErrors()
	eq(#b.module.Test().AutoSaveList, 1, "auto-save entries")
end)

-- Messages --------------------------------------------------------------------

test("message/offline-then-loaded", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s")
	for i = 1, 3 do
		eq(store:MessageAsync("k", { id = i }), true)
	end
	local p = store:StartSessionAsync("k")
	local got = {}
	p:MessageHandler(function(message, processed)
		table.insert(got, message.id)
		if message.id == 2 then
			processed()
		end
	end)
	deepEq(got, { 1, 2, 3 })
	local again = {}
	p:MessageHandler(function(message)
		table.insert(again, message.id)
	end)
	deepEq(again, { 1, 3 })
	p:EndSession()
	task.wait(1)
	eq(#cloud.raw("s", "k").GlobalUpdates[2], 2)
	throws(function()
		store:StartSessionAsync("k"):MessageHandler(5)
	end, "fn argument is not a function")
end)

test("message/to-active-profile-here-and-elsewhere", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	local store = a.module.New("s")
	local p = store:StartSessionAsync("k")
	task.wait(1)
	local got = {}
	p:MessageHandler(function(message, processed)
		table.insert(got, message.id)
		processed()
	end)
	store:MessageAsync("k", { id = "local" })
	waitUntil(function()
		return #got == 1
	end, 5)
	b.module.New("s"):MessageAsync("k", { id = "remote" })
	waitUntil(function()
		return #got == 2
	end, 10)
	deepEq(got, { "local", "remote" })
	p:EndSession()
	task.wait(1)
	eq(#cloud.raw("s", "k").GlobalUpdates[2], 0)
end)

test("message/queue-limit-keeps-newest", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	server.module.SetConstant("MAX_MESSAGE_QUEUE", 3)
	local store = server.module.New("s")
	for i = 1, 5 do
		store:MessageAsync("k", { id = i })
	end
	local ids = {}
	for _, update in cloud.raw("s", "k").GlobalUpdates[2] do
		table.insert(ids, update[2].id)
	end
	deepEq(ids, { 3, 4, 5 })
end)

test("message/handlers-get-their-own-copy", function()
	local store = Cloud.server(world(), "a").module.New("s")
	store:MessageAsync("k", { list = {} })
	local p = store:StartSessionAsync("k")
	local seen = {}
	for _ = 1, 2 do
		p:MessageHandler(function(message)
			table.insert(seen, #message.list)
			table.insert(message.list, 1)
		end)
	end
	deepEq(seen, { 0, 0 })
end)

-- GetAsync / SetAsync / versions / remove -------------------------------------

test("view/missing-key-and-view-mode", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
	eq(store:GetAsync("k"), nil)
	eq(cloud.raw("s", "k"), nil)
	local p = store:StartSessionAsync("k")
	p.Data.n = 1
	p:Save()
	task.wait(1)
	local v = store:GetAsync("k")
	eq(v.Data.n, 1)
	eq(v:IsActive(), false)
	throws(function()
		v:Save()
	end, "Can't save profile in view mode")
	throws(function()
		p:SetAsync()
	end, ":SetAsync%(%) can only be used in view mode")
	v.Data.n = 50
	v:SetAsync()
	eq(cloud.raw("s", "k").Data.n, 50)
	eq(cloud.raw("s", "k").MetaData.ActiveSession, nil)
	p:Save()
	task.wait(1)
	eq(p:IsActive(), false)
	eq(cloud.raw("s", "k").Data.n, 50)
end)

test("remove/live", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s")
	store:StartSessionAsync("k"):EndSession()
	eq(store:RemoveAsync("k"), true)
	eq(cloud.raw("s", "k"), nil)
	cloud.fail = function()
		return "boom"
	end
	eq(store:RemoveAsync("k"), false)
end)

test("versions/query-both-directions-and-dates", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	for i = 1, 4 do
		p.Data.n = i
		p:Save()
		task.wait(10)
	end
	local function all(...)
		local out = {}
		local query = store:VersionQuery("k", ...)
		while true do
			local profile = query:NextAsync()
			if not profile then
				break
			end
			table.insert(out, profile.Data.n)
		end
		eq(query:NextAsync(), nil)
		return out
	end
	deepEq(all(), { 0, 1, 2, 3, 4 })
	throws(function()
		store:VersionQuery("k", "up")
	end, "Invalid sort_direction")
	throws(function()
		store:VersionQuery("k", nil, "x")
	end, "Invalid min_date")
	throws(function()
		store:VersionQuery("k", nil, nil, "x")
	end, "Invalid max_date")
	local middle = (Cloud.os.time() - 25) * 1000
	deepEq(all(nil, middle), { 3, 4 })
	deepEq(all(nil, nil, middle), { 0, 1, 2 })
end)

test("versions/parallel-next-keeps-order", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	for i = 1, 5 do
		p.Data.n = i
		p:Save()
		task.wait(1)
	end
	local query, out, done = store:VersionQuery("k"), {}, 0
	for i = 1, 7 do
		task.spawn(function()
			local profile = query:NextAsync()
			out[i] = profile and profile.Data.n or "nil"
			done += 1
		end)
	end
	waitUntil(function()
		return done == 7
	end, 30)
	deepEq(out, { 0, 1, 2, 3, 4, 5, "nil" })
end)

test("versions/get-specific-and-invalid", function()
	local cloud = world()
	local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	p.Data.n = 1
	p:Save()
	task.wait(1)
	eq(store:GetAsync("k", "1").Data.n, 0)
	eq(store:GetAsync("k", "2").Data.n, 1)
	eq(store:GetAsync("k", "99"), nil)
	eq(store:GetAsync("k", "bad"), nil)
	eq(#S.warnings, 1)
end)

-- Mock ------------------------------------------------------------------------

test("mock/isolated-from-live", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { n = 0 })
	local live, mock = store:StartSessionAsync("k"), store.Mock:StartSessionAsync("k")
	live.Data.n, mock.Data.n = 1, 2
	live:EndSession()
	mock:AddUserId(-5) -- allowed in mock mode
	mock:EndSession()
	task.wait(1)
	eq(store:GetAsync("k").Data.n, 1)
	local view = store.Mock:GetAsync("k")
	eq(view.Data.n, 2)
	deepEq(view.KeyInfo:GetUserIds(), { -5 })
	eq(store.Mock:MessageAsync("k", {}), true)
	eq(store.Mock:VersionQuery("k"):NextAsync(), nil)
	eq(store.Mock:RemoveAsync("k"), true)
	eq(store.Mock:GetAsync("k"), nil)
	eq(idle(server), true)
end)

-- Failures --------------------------------------------------------------------

test("fail/start-retries-with-backoff", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local errors, left = {}, 3
	server.module.OnError:Connect(function(message, store, key)
		table.insert(errors, `{message}|{store}|{key}`)
	end)
	cloud.fail = function()
		left -= 1
		return if left >= 0 then "502" else nil
	end
	local p = server.module.New("s"):StartSessionAsync("k")
	eq(p:IsActive(), true)
	deepEq(errors, { "502|s|k", "502|s|k", "502|s|k" })
end)

test("fail/start-times-out", function()
	local cloud = world({
		fail = function()
			return "down"
		end,
	})
	local server = Cloud.server(cloud, "a")
	local start = S.now
	eq(server.module.New("s"):StartSessionAsync("k"), nil)
	local took = S.now - start
	eq(took >= 120 and took < 145, true, `timeout after {took}`)
	eq(idle(server), true)
end)

test("fail/last-save-repeats-until-it-works", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local p = server.module.New("s", { n = 0 }):StartSessionAsync("k")
	p.Data.n = 9
	cloud.fail = function()
		return "down"
	end
	p:EndSession()
	task.wait(100)
	cloud.fail = nil
	task.wait(25)
	eq(cloud.raw("s", "k").Data.n, 9)
	eq(cloud.raw("s", "k").MetaData.ActiveSession, nil)
	eq(idle(server), true)
end)

test("fail/critical-state-toggles", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local toggles = {}
	server.module.OnCriticalToggle:Connect(function(state)
		table.insert(toggles, state)
	end)
	local p = server.module.New("s"):StartSessionAsync("k")
	cloud.fail = function()
		return "down"
	end
	for _ = 1, 6 do
		p:Save()
		task.wait(1)
	end
	eq(server.module.IsCriticalState, true)
	cloud.fail = nil
	task.wait(300)
	eq(server.module.IsCriticalState, false)
	deepEq(toggles, { true, false })
end)

test("fail/corrupted-data-is-replaced-and-reported", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local overwrites = {}
	server.module.OnOverwrite:Connect(function(store, key)
		table.insert(overwrites, `{store}/{key}`)
	end)
	local store = server.module.New("s", { n = 0 })
	for i, bad in { "text", 5, { "ThisAintRight" }, { Data = {} } } do
		cloud.put("s", `k{i}`, bad)
		local p = store:StartSessionAsync(`k{i}`)
		eq(p.Data.n, 0)
		p:EndSession()
	end
	task.wait(1)
	eq(#overwrites, 4)
	eq(cloud.raw("s", "k1").WasOverwritten, false)
end)

test("fail/update-order-per-key", function()
	-- Overlapping saves of one key must reach the DataStore in call order.
	local cloud = world()
	local latencies = { 0.5, 0.1, 0.4, 0.1, 0.1 }
	local server = Cloud.server(cloud, "a")
	local p = server.module.New("s", { n = 0 }):StartSessionAsync("k")
	for i = 1, 5 do
		p.Data.n = i
		cloud.latency = latencies[i]
		p:Save()
	end
	task.wait(3)
	local last = 0
	for _, v in cloud.store("s").k.versions do
		eq(v.value.Data.n >= last, true)
		last = v.value.Data.n
	end
	eq(last, 5)
end)

-- Shutdown --------------------------------------------------------------------

test("close/saves-everything", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { n = 0 })
	local reasons: {[string]: number} = {}
	for i = 1, 30 do
		local p = store:StartSessionAsync(`k{i}`)
		p.Data.n = i
		p.OnLastSave:Connect(function(reason: string)
			reasons[reason] = (reasons[reason] or 0) + 1
		end)
	end
	local took, done = server.close()
	eq(done, true)
	eq(took < 2, true)
	deepEq(reasons, { Shutdown = 30 })
	for i = 1, 30 do
		eq(cloud.raw("s", `k{i}`).Data.n, i)
		eq(cloud.raw("s", `k{i}`).MetaData.ActiveSession, nil)
	end
	eq(store:StartSessionAsync("k1"), nil)
	eq(store:GetAsync("k1"), nil)
	eq(store:MessageAsync("k1", {}), false)
	eq(store:RemoveAsync("k1"), false)
end)

test("close/listener-ending-other-profiles", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { n = 0 })
	local a, b = store:StartSessionAsync("a"), store:StartSessionAsync("b")
	a.OnSessionEnd:Connect(function()
		b:EndSession()
	end)
	b.OnSessionEnd:Connect(function()
		a:EndSession()
	end)
	local _, done = server.close()
	eq(done, true)
	eq(cloud.raw("s", "a").MetaData.ActiveSession, nil)
	eq(cloud.raw("s", "b").MetaData.ActiveSession, nil)
end)

test("close/while-loading", function()
	local cloud = world({ latency = 1 })
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s")
	local result
	task.spawn(function()
		result = store:StartSessionAsync("k") or false
	end)
	task.wait(0.5)
	local _, done = server.close()
	eq(done, true)
	eq(result, false)
	local raw = cloud.raw("s", "k")
	eq(raw and raw.MetaData.ActiveSession, nil)
end)

-- More upstream bugs -----------------------------------------------------------

test("bug/rejoin-while-last-save-retries-keeps-data", function()
	local cloud = world()
	local server = Cloud.server(cloud, "a")
	local store = server.module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	p.Data.n = 1
	local fails = 1
	cloud.fail = function()
		fails -= 1
		return if fails >= 0 then "502" else nil
	end
	p:EndSession() -- the first attempt fails and is retried a second later
	local p2 = store:StartSessionAsync("k")
	eq(p2.Data.n, 1)
	p2:EndSession()
	task.wait(5)
	eq(cloud.raw("s", "k").Data.n, 1)
	eq(idle(server), true)
end)

test("bug/two-store-handles-one-session", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local results: {{[string]: any} | false}, done = {}, 0
	for i = 1, 2 do
		task.spawn(function()
			results[i] = a.module.New("s"):StartSessionAsync("k") or false
			done += 1
		end)
	end
	waitUntil(function()
		return done == 2
	end)
	eq(results[1], false)
	eq(assert(results[2]):IsActive(), true)
	eq(#a.module.Test().AutoSaveList, 1)
end)

for _, how in { "stolen-job", "lost-response" } do
	test(`bug/messaging-topic-after-{how}`, function()
		local cloud = world()
		local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
		local store = a.module.New("s", { n = 0 })
		if how == "stolen-job" then
			task.spawn(function()
				store:StartSessionAsync("k")
			end)
		else
			cloud.loseResponse = 1
		end
		local p = store:StartSessionAsync("k")
		task.wait(1)
		p.Data.n = 42
		local start = S.now
		local pb = b.module.New("s", { n = 0 }):StartSessionAsync("k")
		eq(pb.Data.n, 42)
		eq(S.now - start < 10, true, "take-over time")
	end)
end

test("bug/start-after-cancelled-start", function()
	local store = Cloud.server(world(), "a").module.New("s", { n = 0 })
	local gone = false
	task.spawn(function()
		store:StartSessionAsync("k", {
			Cancel = function()
				return gone
			end,
		})
	end)
	gone = true
	eq(store:StartSessionAsync("k") ~= nil, true)
end)

test("bug/key-removed-while-active", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local store = a.module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	local ended = 0
	p.OnSessionEnd:Connect(function()
		ended += 1
	end)
	store:RemoveAsync("k")
	p:Save()
	task.wait(1)
	eq(p:IsActive(), false)
	eq(ended, 1)
	eq(cloud.raw("s", "k"), nil)
	local q = store:StartSessionAsync("k")
	store:RemoveAsync("k")
	q:EndSession()
	store:StartSessionAsync("k2")
	store:RemoveAsync("k2")
	task.wait(1)
	eq(a.module.Test().ActiveProfileSaveJobs, 0)
	local _, done = a.close()
	eq(done, true, "shutdown finished")
	eq(cloud.raw("s", "k"), nil)
	eq(cloud.raw("s", "k2"), nil)
end)

test("bug/recreated-key-is-not-overwritten", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local store = a.module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	local raw = cloud.raw("s", "k")
	-- The same server id and load count, but another session.
	raw.MetaData.ActiveSession = { 1, "a", "another-session" }
	raw.Data = { n = 5 }
	cloud.put("s", "k", raw)
	p.Data.n = 77
	p:Save()
	task.wait(1)
	eq(cloud.raw("s", "k").Data.n, 5)
	eq(cloud.raw("s", "k").MetaData.ActiveSession[3], "another-session")
	eq(p:IsActive(), false)
end)

for _, how in { "removed", "corrupted", "messages-only" } do
	test(`bug/restore-version-of-{how}-key`, function()
		local cloud = world()
		local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
		local p = store:StartSessionAsync("k")
		p.Data.n = 7
		p:EndSession()
		task.wait(1)
		if how == "corrupted" then
			cloud.put("s", "k", "text")
		else
			store:RemoveAsync("k")
		end
		if how == "messages-only" then
			store:MessageAsync("k", { 1 })
		end
		store:GetAsync("k", "2"):SetAsync()
		eq(cloud.raw("s", "k").Data.n, 7)
		eq(#cloud.raw("s", "k").GlobalUpdates[2], if how == "messages-only" then 1 else 0)
		eq(store:StartSessionAsync("k").Data.n, 7)
	end)
end

test("bug/buffers-are-copied", function()
	local template = { b = buffer.create(1), nested = {} }
	local store = Cloud.server(world(), "a").module.New("s", template)
	local p, q = store.Mock:StartSessionAsync("k"), store.Mock:StartSessionAsync("k2")
	buffer.writeu8(p.Data.b, 0, 9)
	eq(buffer.readu8(p.LastSavedData.b, 0), 0)
	eq(buffer.readu8(q.Data.b, 0), 0)
	eq(buffer.readu8(template.b, 0), 0)
	p.Data.b = nil
	p:Reconcile()
	buffer.writeu8(p.Data.b, 0, 9)
	eq(buffer.readu8(template.b, 0), 0)
end)

test("bug/end-session-inside-listeners", function()
	for _, name in { "OnSave", "OnLastSave" } do
		local p = Cloud.server(world(), "a").module.New("s", { n = 0 }):StartSessionAsync("k")
		local ends, lasts, depth = 0, 0, 0
		p.OnSessionEnd:Connect(function()
			ends += 1
		end)
		p.OnLastSave:Connect(function()
			lasts += 1
		end)
		p[name]:Connect(function()
			depth += 1
			if depth < 20 then
				p:EndSession()
			end
		end)
		p:EndSession()
		task.wait(2)
		eq(ends, 1, "OnSessionEnd")
		eq(lasts, 1, "OnLastSave")
	end
end)

test("bug/cancelled-queued-thread-does-not-stall-the-key", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local store = a.module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	p:Save()
	for _ = 1, 2 do
		task.cancel(task.spawn(function()
			store:GetAsync("k")
		end))
	end
	p.Data.n = 5
	p:EndSession()
	task.wait(2)
	eq(cloud.raw("s", "k").Data.n, 5)
	eq(idle(a), true)
end)

test("bug/end-session-request-after-a-message", function()
	local cloud = world()
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	a.module.New("s", { n = 0 }):StartSessionAsync("k").Data.n = 42
	task.wait(1)
	local store = b.module.New("s", { n = 0 })
	store:MessageAsync("k", { 1 })
	task.wait(1)
	local start = S.now
	eq(store:StartSessionAsync("k").Data.n, 42)
	eq(S.now - start < 6, true, "take-over time")
end)

test("bug/mock-start-keeps-params", function()
	eq(
		Cloud.server(world(), "a").module.New("s").Mock:StartSessionAsync("k", {
			Cancel = function()
				return true
			end,
		}),
		nil
	)
end)

test("bug/shutdown-during-save-backoff", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local p = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	p.Data.n = 5
	local down = true
	cloud.fail = function()
		return if down then "down" else nil
	end
	p:EndSession()
	task.wait(32)
	down = false
	local took, done = a.close()
	eq(done, true)
	eq(took < 2, true, `close took {took}`)
	eq(cloud.raw("s", "k").Data.n, 5)
end)

test("bug/shutdown-during-load-backoff", function()
	local down = true
	local cloud = world({
		fail = function()
			return if down then "down" else nil
		end,
	})
	local a = Cloud.server(cloud, "a")
	local result
	task.spawn(function()
		result = a.module.New("s"):StartSessionAsync("k") or false
	end)
	task.wait(32)
	down = false
	local took, done = a.close()
	eq(done, true)
	eq(took < 2, true, `close took {took}`)
	eq(result, false)
end)

test("bug/subscription-is-retried", function()
	local cloud = world({ messaging = false })
	local a, b = Cloud.server(cloud, "a"), Cloud.server(cloud, "b")
	local p = a.module.New("s", { n = 0 }):StartSessionAsync("k")
	task.wait(1)
	cloud.messaging = true
	task.wait(15)
	p.Data.n = 42
	local start = S.now
	eq(b.module.New("s", { n = 0 }):StartSessionAsync("k").Data.n, 42)
	eq(S.now - start < 10, true, "take-over time")
end)

test("bug/auto-save-while-listeners-end-profiles", function()
	local a = Cloud.server(world(), "a")
	local store = a.module.New("s", { n = 0 })
	local ps = {}
	for i = 1, 4 do
		ps[i] = store:StartSessionAsync(`k{i}`)
	end
	for i = 1, 4 do
		ps[i].OnSave:Connect(function()
			for _, p in ps do
				if p ~= ps[i] then
					p:EndSession()
				end
			end
		end)
	end
	a.module.SetConstant("AUTO_SAVE_PERIOD", 0.02)
	task.wait(2)
end)

test("bug/shutdown-with-non-table-data", function()
	local cloud = world()
	local a = Cloud.server(cloud, "a")
	local store = a.module.New("s", { n = 0 })
	store:StartSessionAsync("bad").Data = 5
	store:StartSessionAsync("good").Data.n = 1
	local took, done = a.close()
	eq(done, true)
	eq(took < 2, true)
	eq(cloud.raw("s", "good").Data.n, 1)
	eq(#H.takeErrors(), 1) -- still reported
end)

test("bug/auto-save-gap-stays-under-assume-dead", function()
	local a = Cloud.server(world(), "a")
	local store = a.module.New("s", { n = 0 })
	local ps, last, gap = {}, {}, 0
	for i = 1, 30 do
		ps[i] = store:StartSessionAsync(`k{i}`)
		last[i] = S.now
		ps[i].OnAfterSave:Connect(function()
			gap = math.max(gap, S.now - last[i])
			last[i] = S.now
		end)
	end
	-- Everyone but two players leaves in waves.
	task.wait(590)
	for i = 1, 14 do
		ps[i]:EndSession()
	end
	task.wait(150)
	for i = 16, 29 do
		ps[i]:EndSession()
	end
	task.wait(900)
	eq(gap < 330, true, `longest gap {gap}`)
end)

test("copy/metatables-and-frozen-tables", function()
	local template = {
		meta = setmetatable({ a = 1 }, { __index = { b = 2 }, __metatable = "locked" }),
		frozen = table.freeze({ list = table.freeze({ 1, 2 }) }),
	}
	local p = Cloud.server(world(), "a").module.New("s", template).Mock:StartSessionAsync("k")
	eq(getmetatable(p.Data.meta), nil)
	deepEq(p.Data, { meta = { a = 1 }, frozen = { list = { 1, 2 } } })
	table.insert(p.Data.frozen.list, 3)
	eq(#template.frozen.list, 2)
end)

test("copy/nested-values-stay-isolated-across-sessions-and-snapshots", function()
	local leaf = table.freeze({ buf = buffer.create(1), n = 1, s = "x", off = false })
	local template = { deep = setmetatable({ list = table.freeze({ leaf }) }, {}) }
	local store = Cloud.server(world(), "a").module.New("s", template).Mock
	local function holds(data, value: number)
		local copy = data.deep.list[1]
		eq(buffer.readu8(copy.buf, 0), value)
		deepEq({ copy.n, copy.s, copy.off }, { 1 + value, "x", false })
	end
	local function set(data, value: number)
		local copy = data.deep.list[1]
		buffer.writeu8(copy.buf, 0, value)
		copy.n = 1 + value
	end
	local a, b = store:StartSessionAsync("a"), store:StartSessionAsync("b")

	set(a.Data, 2)
	for _, data in { a.LastSavedData, b.Data, store:GetAsync("a").Data, template } do
		holds(data, 0)
	end

	a:Save()
	task.wait(1)
	set(a.Data, 3)
	holds(a.LastSavedData, 2)
	local view = store:GetAsync("a")
	holds(view.Data, 2)
	set(view.Data, 4)
	holds(store:GetAsync("a").Data, 2)

	b.Data.deep = nil
	b:Reconcile()
	eq(getmetatable(b.Data.deep), nil)
	holds(b.Data, 0)
	set(b.Data, 5)
	holds(template, 0)
end)

test("bug/cancelled-runner-keeps-signals-working", function()
	local M = Cloud.server(world(), "a").module
	local store = M.New("s")
	local p, thread: thread?, n = store:StartSessionAsync("k"), nil, 0
	p.OnSave:Connect(function()
		thread = coroutine.running()
	end)
	p:Save()
	task.cancel(assert(thread))
	p.OnAfterSave:Connect(function()
		n += 1
	end)
	p:Save()
	task.wait(1)
	eq(n, 2)
end)

test("versions/reads-do-not-queue", function()
	local cloud = world({ latency = 1 })
	local store = Cloud.server(cloud, "a").module.New("s", { n = 0 })
	local p = store:StartSessionAsync("k")
	p:Save()
	task.wait(2)
	local start, done = S.now, 0
	for i = 1, 10 do
		task.spawn(function()
			eq(store:GetAsync("k", tostring(i % 2 + 1)).Data.n, 0)
			done += 1
		end)
	end
	waitUntil(function()
		return done == 10
	end)
	eq(S.now - start < 1.5, true)
end)

-- Random play between servers --------------------------------------------------

-- Players hop between three servers. Every session adds 1 to a counter it reads from the
-- profile, so a lost or doubled save shows up in the total. failRate = 1/n calls fail.
local function hop(seed: number, failRate: number?, loseRate: number?)
	local x = seed * 104729
	local function rand(n: number)
		x = (x * 1103515245 + 12345) % 2147483648
		return (x // 65536) % n + 1
	end
	local cloud = world()
	cloud.fail = failRate and function()
		return if rand(failRate) == 1 then "random failure" else nil
	end
	if loseRate then
		cloud.fail = function(op)
			cloud.loseResponse = if op == "Update" and rand(loseRate) == 1 then 1 else 0
			return nil
		end
	end
	local servers = {}
	for i = 1, 3 do
		local server = Cloud.server(cloud, `job{i}`)
		servers[i] = { module = server.module, store = server.module.New("s", { visits = 0 }) }
	end
	local done = 0
	for player = 1, 4 do
		task.spawn(function()
			local visits, current, home = 0, nil, nil
			for _ = 1, 8 do
				local server = servers[rand(3)]
				-- Half the time (and always on the same server) the player leaves first.
				if current and (rand(2) == 1 or home == server) then
					current:EndSession()
				end
				local p = server.store:StartSessionAsync(`p{player}`)
				if p then
					visits += 1
					eq(p.Data.visits, visits - 1, `visits of player {player}`)
					p.Data.visits = visits
					current, home = p, server
					task.wait(rand(30))
					eq(p:IsActive(), true, "still active")
				end
			end
			if current then
				current:EndSession()
			end
			done += 1
		end)
	end
	waitUntil(function()
		return done == 4 or #S.errors > 0
	end, 3000, "players")
	task.wait(if #S.errors > 0 then 0 else 120)
	for _, server in servers do
		eq(#S.errors > 0 or idle(server), true)
	end
end
for seed = 1, 10 do
	test(`fuzz/hopping-{seed}`, function()
		hop(seed)
	end)
end
for seed = 1, 40 do
	test(`fuzz/hopping-with-failures-{seed}`, function()
		hop(seed, 10)
	end)
end

-- The write goes through but the response is lost: the retry must not change the outcome.
for seed = 1, 20 do
	test(`fuzz/hopping-with-lost-responses-{seed}`, function()
		hop(seed, nil, 8)
	end)
end

H.finish("test/tests.json")
