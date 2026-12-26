--!strict
--!optimize 2
-- lihfolk-ignore-file: datastore-no-pcall, datastore-setasync-player
-- (the calls go to the fake cloud)
-- A/B bench: upstream 1.0.3 (test/upstream.luau) vs the working copy, medians.
-- From the repo root: `lune run test/benches/review_bench [case filter]`; BASE=<file>
-- compares against another baseline. The fake cloud's own copying is on both sides, so
-- real differences are larger than shown for the DataStore cases.

local process = require("@lune/process")
local H = require("../harness")
local Cloud = require("../cloud")
Cloud.loadSources(process.env.BASE)

local function bigData()
	local data = { Coins = 5, Settings = { Music = true, Sfx = false }, Items = {}, Pets = {} }
	for i = 1, 60 do
		data.Items[i] = { Id = `item{i}`, Count = i, Tags = { "a", "b" } }
		data.Pets[`pet{i}`] = { Level = i, Xp = i * 10, Stats = { Str = 1, Dex = 2 } }
	end
	return data
end

-- Runs fn in a thread and steps virtual time until it finishes.
local function run(fn: () -> ())
	local done = false
	H.task.spawn(function()
		fn()
		done = true
	end)
	while not done do
		H.step()
	end
	assert(#H.scheduler.errors == 0, H.scheduler.errors[1])
end

local function setup(n: number, data: (() -> typeof(bigData()))?, mock: boolean?)
	return function(which)
		H.reset()
		local cloud = Cloud.new({ latency = 0 })
		local server = Cloud.server(cloud, "job", { upstream = which.upstream })
		local store = server.module.New("s", data and data() or {})
		local state = { cloud = cloud, server = server, store = if mock then store.Mock else store, profiles = {}, profile = nil :: {[string]: any}? }
		run(function()
			for i = 1, n do
				state.profiles[i] = state.store:StartSessionAsync(`k{i}`)
			end
		end)
		return state
	end
end

H.bench({ upstream = true }, {}, {
	{
		"start 20 sessions, big template",
		setup(0, bigData),
		function(_, state)
			run(function()
				for i = 1, 20 do
					state.store:StartSessionAsync(`k{i}`)
				end
			end)
		end,
	},
	{
		"mock: save 20 big profiles x5",
		setup(20, bigData, true),
		function(_, state)
			run(function()
				for _ = 1, 5 do
					for _, profile in state.profiles do
						profile:Save()
					end
					H.task.wait()
					H.task.wait()
				end
			end)
		end,
	},
	{
		"mock: view 20 big profiles",
		setup(1, bigData, true),
		function(_, state)
			run(function()
				for _ = 1, 20 do
					state.store:GetAsync("k1")
				end
			end)
		end,
	},
	{
		"reconcile big profile x200",
		setup(1, bigData),
		function(_, state)
			for _ = 1, 200 do
				state.profiles[1]:Reconcile()
			end
		end,
	},
	{
		"heartbeat x5000, 50 profiles",
		setup(50),
		function(_, state)
			for _ = 1, 5000 do
				H.fire(state.server.heartbeat, 1 / 60)
			end
		end,
	},
	{
		"start+end 60 sessions",
		setup(0),
		function(_, state)
			run(function()
				for i = 1, 60 do
					state.store:StartSessionAsync(`k{i}`):EndSession()
				end
			end)
		end,
	},
	{
		"300 queued updates on one key",
		setup(1),
		function(_, state)
			run(function()
				for _ = 1, 300 do
					state.profiles[1]:Save()
				end
				for _ = 1, 340 do
					H.task.wait()
				end
			end)
		end,
	},
	{
		"save that clears 1000 messages",
		function(which)
			local state = setup(0)(which)
			run(function()
				for i = 1, 1000 do
					state.store:MessageAsync("k", { id = i })
				end
				state.profile = state.store:StartSessionAsync("k")
				assert(state.profile):MessageHandler(function(_, processed)
					processed()
				end)
			end)
			return state
		end,
		function(_, state)
			run(function()
				state.profile:Save()
				H.task.wait()
				H.task.wait()
			end)
		end,
	},
	{
		"read 500 messages, 3 handlers",
		function(which)
			local state = setup(0)(which)
			run(function()
				for i = 1, 500 do
					state.store:MessageAsync("k", { id = i, payload = { a = 1 } })
				end
				state.profile = state.store:StartSessionAsync("k")
			end)
			return state
		end,
		function(_, state)
			for _ = 1, 3 do
				state.profile:MessageHandler(function() end)
			end
		end,
	},
}, 11)
