# Changelog

## 1.0.2

- Enabled strict type checking and optimization level 2 in the module and test scripts.
- Enabled native code generation for deep copying and reconciliation.
- Reduced allocations in shared profile loads and message processing. A shared load now generates one session ID per request.
- Simplified the shutdown snapshot and added a regression test for a failed load shared by three callers.
- Kept the public API and saved data format unchanged.

## 1.0.1

- Reduced repeated type checks when copying profile data.
- Added regression coverage for nested buffers and snapshot isolation.

## 1.0.0

Fork of `lm-loleris/profilestore@1.0.3` (MadStudioRoblox/ProfileStore commit 45c9847). Same
public API and the same saved data format. Every fix has a test in `test/spec.luau` that
fails on 1.0.3. Everything was tested offline against a fake cloud (`test/cloud.luau`), not
in Roblox Studio or on live servers.

### Fixed: data safety
- A player who rejoined the same server while a failed last save was waiting for its retry got old data, and the retried save was dropped. New sessions now wait for that save.
- Two `StartSessionAsync` calls for one key could both return a profile when the first was waiting out a session conflict, or when they came from two `ProfileStore.New()` objects with the same name. Only the newest call gets it.
- After a stolen load job or a lost DataStore response, the server listened under the wrong MessagingService topic. Other servers then stole the session after about 45 seconds and unsaved data was lost.
- One failed `SubscribeAsync` was final, with the same result. It is retried every 10 seconds.
- Players leaving could stretch the time between two auto-saves of one profile to 785 seconds, past the 630 seconds after which other servers assume the session is dead. The gap is now at most 5% over `AUTO_SAVE_PERIOD`.
- A late save could overwrite a key that had been removed and created again by the same server. The session id is checked too.
- Buffers in templates, `LastSavedData`, mock data and messages were shared instead of copied.
- `Profile:SetAsync()` silently saved nothing when the key was removed, corrupted or only held messages. It now restores the profile.
- A cancelled thread in the per-key queue blocked every later call for that key, including saves.

### Fixed: sessions and shutdown
- A key removed during its session made every save fail while `IsActive()` stayed true, the last save repeat forever and shutdown take 30 seconds. The session now ends, one `OnError` is reported and the key is not recreated.
- A start that took over a cancelled call's load returned nil instead of loading.
- Calling `EndSession()` from `OnSave` or `OnLastSave` fired `OnLastSave` and `OnSessionEnd` again for every call.
- Another server's request to end a session was dropped within 6 seconds of an ordinary message.
- Shutdown waited out a save or load backoff of up to 20 seconds.
- A profile with non-table `Data` held up shutdown for 30 seconds.
- The auto-save loop errored when an `OnSave` listener ended other profiles.
- A cancelled idle runner thread broke every signal in the module, and the runner kept its first listener in memory.
- `ProfileStore.Mock:StartSessionAsync` ignored `params`.
- The `StartSessionAsync` type required `params` and did not know `Cancel`.

### Faster
Medians of 11 alternating runs on Lune 0.11.1 (Luau 0.740, -O2), against 1.0.3.
- Copying tables with `table.clone`: mock save of 20 big profiles x5 29.3 -> 20.7 ms (-29%), mock view of 20 big profiles 5.3 -> 3.7 ms (-30%), starting 20 sessions with a big template 11.0 -> 9.3 ms (-15%).
- A save that clears 1,000 processed messages: 4.8 -> 3.6 ms (-25%).
- Reading versions skips the per-key queue: 10 parallel reads take one DataStore round trip instead of ten.
- Heartbeat, start + end and queued updates are 3 to 7% slower, which is close to the bench's noise.

### Known and unchanged
These would change behaviour or the saved format:
- `MessageAsync` can deliver a message twice when a DataStore write succeeds but its response is lost.
- A failed version read looks like a missing version, and a failed page turn ends a `VersionQuery` early.
- `SetConstant` accepts 0 (`AUTO_SAVE_PERIOD = 0` freezes the server).
- A cancelled `StartSessionAsync` can leave its request behind, so the owning server still ends the session.
- Two Studio instances with an empty `JobId` count as the same server.
- A `Cancel` callback that errors leaves a load job open until shutdown.
