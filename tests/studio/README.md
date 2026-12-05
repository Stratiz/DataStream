# Studio test

DataStream 3.0 in a real place: remotes, Instance keys, StreamingEnabled, late joiners and players leaving. The Lune scenarios cover the logic; this covers the engine.

From the repository root, after `forest install`:

```
rojo build tests/studio/test.project.json -o <somewhere outside the repo>/DataStreamStudioTest.rbxl
```

Open the place in Studio and check that Workspace has `StreamingEnabled` on, `StreamingTargetRadius` 256 and `StreamOutBehavior` Opportunistic.

1. **Play Solo.** The server runs the single player checks. Wait for `[DataStreamTest] SINGLE PLAYER DONE`, which takes one to two minutes with the streaming checks.
2. **Test, Clients and Servers, 2 players.** After the single player checks, the multi player checks run with the second player. Close the first player's window when the server asks; then it prints `MULTI PLAYER DONE`.

Every result is a `[DataStreamTest] PASS`, `FAIL` (with the detail) or `SKIP` line in the server output. A SKIP for "stream out and back in" means the part didn't stream out within 45 s, not that DataStream failed.
