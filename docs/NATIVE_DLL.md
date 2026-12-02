# Native route: in-place mesh updates (living document)

Status: **stages 1-6 done; in place whenever the mesh fits its buffer, lazy builder tables; addresses found by
signature scan at load, with a string-anchored fallback and split bridge/feature resolution so an
update is less likely to disable the Lua injection** (last update 2026-12-02).
This file is updated every time something new is found. Newest entries go to the log at the end.

## Why
The mod is CPU-bound. Of its ~7 ms per frame at speed, about 5 ms sit inside the engine and come
from `ProceduralMesh:createMesh`, called for every rut change:

| Cost per call | Cause (decompiled, see ENGINE_FINDINGS.md) |
|---|---|
| ~0.36 ms + 0.46 ms per submesh | new vertex and index buffers, CPU copies |
| +0.75 ms `RenderShadows`, part of `RenderReflections` on first draw | every MatInstance of the object is deleted and rebuilt |
| memory growth until `be:reloadCollision()` | a new physics collision mesh per call |

Lua has no way around any of these. The only fix is to stop calling `createMesh` when only the
vertex heights of an existing tile change, and to write the new vertices into the buffer the tile
already has.

## Goal
- A rut change on an existing tile costs one buffer copy, not a `createMesh`.
- No visual change (rule: no visual trade-offs).
- The mod still works without the native part: any failed check falls back to `createMesh`.

Not goals: an own renderer, moving the stamping maths to C (about 1.5 ms of Lua, later if at all),
skipping the collision build by patching the engine (that design was stopped on 2026-11-10: not
redone here).

## Approach
A. **Helper called from Lua, in-place vertex writes.** Chosen (user, 2026-11-14).
B. A plus the stamping in C. Later, only if a profile asks for it.
C. Own D3D12 renderer for the mud. Rejected: months of work, breaks hardest on game updates.

Reference: the free polarmoon.io graphics plugin. It is one proxy DLL (`mswsock.dll` in `Bin64`,
loaded in place of the system one), hooks DXGI / D3D, runs Lua snippets in the game and refuses to
start on a game version it does not know. What we take from it: the loading pattern works on
BeamNG, and a version gate is mandatory. Its protected code was not examined.

Loading order to try: `ffi.load` of a DLL from GE Lua first (no file in `Bin64`, no hijack); a
proxy DLL only if the game blocks that.

## Engine facts used (BeamNG 0.40.5, exe md5 `3c69af2b…`, D3D12)
Image base 0x140000000. Verified on 2026-11-14: the installed exe has the same md5 as the Ghidra
copy in `~/beamng-decomp`.

| What | Where |
|---|---|
| ProceduralMesh vtable | 0x141dacf98 |
| `createMesh` (Lua binding) | 0x1401a60b0 |
| vertex buffer handle of submesh i (0..2) | obj + 0x2a0 + 16 i (qword), locked pointer at +8 |
| index buffer handle of submesh i | obj + 0x2d0 + 8 i |
| `GFXd3d12VertexBuffer` vtable | 0x1421abb48 |
| vertex buffer: vertex count / stride / type | vb + 0x30 / + 0x70 (44) / + 0x74 (0 = static) |
| lock (vtable + 0x68) | 0x140e09e40: `(vb, ctx, start, count, &ptr)`, hands out upload-heap staging |
| unlock (vtable + 0x78) | 0x140e09f60: `(vb, ctx)`, barriers + `CopyBufferRegion` |
| `ctx` passed to lock / unlock | global 0x142a352a0 |
| MatInstance list | obj + 0x240 |
| CPU copies for ray casts | obj + 0x388 / + 0x3a0 |
| PhysicsRep | obj + 0x3d0 |

Vertex layout, 44 bytes: position (12), normal (12), tangent (12), uv (8).
An object has at most 3 submeshes.

## Open risks
1. **Bindless draws may not read the vertex buffer.** The G-buffer shaders read vertices from a
   byte arena (t10). If the buffer is copied into the arena only at `createMesh`, an in-place
   write will not show. This decides the whole route: stage 1 answers it.
2. **Threading.** Lock and unlock record on the frame command list. `createMesh` does this from GE
   Lua on the main thread, so the same call from GE Lua should be as safe. Not proven.
3. **Stale CPU data.** Ray-cast copies, world box and collision keep the old heights. Mud meshes
   are not vehicle collision, but the camera ray and the bounds must be checked.
4. **Game updates** move every address. Since 2026-11-23 the DLL finds all 17 by masked byte signature
   at load (`g_sigs` in dnnative.c, ~0.6 s). Since v10 (2026-12-02) a miss no longer takes everything
   down: resolution is split into the injection bridge's own critical set (gate, ffi.load site,
   GameEngineLua, and the 5 Lua C API functions registration uses) and the mesh-feature symbols. The
   bridge installs whenever its critical set resolves; a moved mesh symbol (VB vtable, lock/unlock, GFX
   context, ProceduralMesh vtable, touserdata/tolstring/pushfstring) disables only the call that needs
   it (`NEED(...)` -> false, message), not the injection or the raw-stack helpers (scan / slumpScan /
   tileCells / packGroup need none of them). The gate and ffi.load site also have a byte-signature-free
   fallback (`gateViaString`): the LuaJIT string `"sandbox: ffi.load denied"` is `lea`-loaded inside
   ffi.load, and the nearest preceding `call <gate>` checked by `test eax,eax; je near` (85 c0 0f 84;
   loadlib loads the same string but uses a short je) is the site; the gate target is validated as
   `mov eax,[rip+x]; ret` + int3 padding. Measured on the real 0.40.5 -> 0.40.6 update, NO signatured
   function's bytes changed -- only addresses moved, which the masked scan already absorbs; the fallback
   covers the residual case of a future build recompiling the gate or its neighbour.
   Struct offsets (ProceduralMesh +0x2a0 buffers, VB +0x30/+0x70, LuaJIT GC64 layout) are not scanned:
   `dnNative.probe` and the in-place fallback counter are the check after an update.
5. **Crashes.** A wrong pointer kills the game. Reads are checked with `VirtualQuery`; writes only
   after stage 0 confirmed every offset on the running build.

## Stages
| # | Step | Writes to engine memory | State |
|---|---|---|---|
| 0 | Read-only probe: is `ffi.load` allowed, find the C++ object behind the Lua userdata, check vtables, vertex count, stride | no | run 11-14: `ffi.load` and pointer cdefs blocked by the game's sandbox; checks must move into a proxy DLL |
| 1 | One test mesh, away from the mod: lock, change heights, unlock. Does the picture change? Do shadows follow? | test mesh only | passed 11-14: picture matches createMesh; shadows not tested |
| 2 | Measure: in-place write against `createMesh`, same mesh (ms per call, `RenderShadows`, memory) | test mesh only | done 11-14: 0.36 vs 8.05 ms/call, shadows +0 vs +1.8 ms; memory not resolved |
| 3 | Helper DLL: signature scan, build check, guarded write, one C function for Lua | - | proxy + build gate loading in game (11-14); Lua bridge works in game (11-14); scan, write open |
| 4 | Hook into `tileMesh.present` behind a config switch, fallback kept; only for same-size updates | mod meshes | done 11-14: 65-70 % of uploads in place, picture identical |
| 5 | Bench (2 runs per variant, gridmap_v2) and visual comparison | - | done 11-14: createMesh -33 %, shadows -0.6..-1.4 ms, fps +1.1 (noise); visual identical |
| 6 | Vertex packing in C from builder copies (cut the Lua byte build) | mod meshes | done 11-14: Lua -1 ms, fps +1.4..+2.0 |

Stage 0 tool: `tools/benchmark/ge_extensions/dntestNative.lua`
(`extensions.load('dntestNative'); dump(dntestNative.run())`, in a loaded level).

## Log
- 2026-11-14: route chosen. polarmoon.io zip inspected without running it (loading pattern
  above). Buffer handle offsets read from the saved `createMesh` decompile. Stage 0 probe written;
  the game was not running, so nothing is measured yet. `ffi.load` is not removed anywhere in the
  shipped Lua, and GE Lua already uses `ffi.C` (debug draw), so it is expected to work: unconfirmed.
- 2026-11-14, stage 0 run (gridmap_v2): **the Lua route is dead.** BeamNG's LuaJIT build
  (`LuaJIT 2.1.1788767029`) has a sandbox compiled in: `ffi.cdef`/`ffi.load` are C functions (no Lua
  wrapper to get around). Measured in GE Lua (MCP and a file extension alike):
  `ffi.load('kernel32')` = "sandbox: ffi.load denied"; `ffi.cdef` rejects every pointer type and
  every function declaration ("invalid C type"; plain `typedef int/uint32_t/size_t` pass);
  `ffi.new('uint8_t*')` rejected, `ffi.new('uint8_t[4]')` allowed; `ffi.cast('void*', 0)` gives a
  number. So Lua cannot read engine memory at all: the probe's checks must move into the DLL.
  The exe exports no `lua_*` symbols (LuaJIT linked in statically): a DLL that wants to give Lua a
  function must find the Lua C API by signature scan. Exe imports `VERSION.dll`, `WINMM.dll`,
  `MSWSOCK.dll`, `dxgi.dll`, `d3d11.dll`, `d3d12.dll`; none is a KnownDLL on this PC, so any can be
  proxied from `Bin64`. polarmoon.io takes `mswsock.dll`; it is no longer supported, so ours takes
  `mswsock.dll` too (user, 2026-11-14): the two cannot be installed together. Toolchain: VS 18 Community (MSVC) is installed.
  polarmoon.io zip, static look only: 10.8 MB, wxWidgets UI, 6 MB `.vlizer` protected section,
  exports the mswsock pair + `CreateDXGIFactory*` + `D3D11CreateDevice`, strings "Plugin is not
  compatible with game version", `hookInit`, embedded `"lua": ""` snippets, D3D12 draw diagnostics.
- 2026-11-14: **own proxy built** (`native/`, not a patched polarmoon.io: its code is protected and
  licensed, and the only part we need is the loading trick). `native/dnnative.c` = `Bin64\mswsock.dll`:
  forwards the two imports the exe takes from mswsock (`AcceptEx`, `GetAcceptExSockaddrs`; checked
  with pefile) to `System32\mswsock.dll`, loaded on first call (not in `DllMain`). Build gate: exe
  `TimeDateStamp 0x6aec5214` + `SizeOfImage 0x4cec000` (0.40.5, md5 `3c69af2b…`), exported as
  `dn_build_ok()`. Writes one line to `<user folder>\deepnode_native.log` on load.
  `native/build.bat` builds it plus `test_load.exe` (offline check: exports present, forwarding
  reaches the real AcceptEx, gate off outside BeamNG): passes. Installed to `Bin64` 2026-11-14;
  first in-game load not checked yet (needs a game restart). Uninstall = delete `Bin64\mswsock.dll`.
  Next: the Lua bridge (find the Lua C API in the exe by signature, register `dnNative` in GE Lua).
- 2026-11-14, after a restart: **proxy loads in game.** Log shows `BeamNG.drive.x64.exe ts=0x6aec5214
  size=0x4cec000 build=known`; gridmap_v2 loads, DeepNode runs, no crash. Both `Bin64\MSWSOCK.dll`
  (ours) and `System32\mswsock.dll` are mapped in the game process. The DLL also loaded in the 6 CEF
  helper processes (same exe, `--type=renderer`, `--type=gpu-process`, ...): the gate now skips any
  process whose command line has `--type=` (rebuilt + offline test passes; that build goes in on the
  next restart, since the loaded DLL is locked).
- 2026-11-14: **moved to its own edition.** Branch `exotic` = DeepNode Exotic (Lua mod + native
  helper); `test`/`main` stay Lua-only (native commit reverted there, `exotic` merged that revert with
  `-s ours`, so later `git merge test` on exotic keeps `native/`). Local mod folder
  `mods/unpacked/deepnode_exotic` is a git worktree of `exotic`. Both editions share every Lua path:
  enable only one in the mod manager.

- 2026-11-14: **Lua bridge built** (offline tests pass, not yet run in game). Trigger: the sandbox
  gate 0x141215780 is `mov eax,[0x144a676e0]; ret` + 10 bytes int3 padding. On a known build the DLL
  checks those bytes and that the `call` at 0x14126caea (inside `ffi.load`) targets it, then
  overwrites the gate with `mov rax, dn_gate; jmp rax`. `dn_gate` returns the same flag; only when
  its return address is the `ffi.load` site and the thread is the main thread (the one that ran
  `DllMain`: mswsock is a static import) it reads the GE `lua_State` (global 0x142c274f8, +0x30,
  checks `gct == 6` at +9 = LuaJIT GC64 thread) and sets global `dnNative` = { `buildOk`, `version`,
  `probe` }. `ffi.load` itself stays denied. So GE Lua does `pcall(ffi.load, 'dnnative')`, then uses
  `dnNative`. Re-registers on every such call, so a Lua reload (new state) just calls it again.
  `dnNative.probe(proceduralMesh)` = the stage 0 read-only checks moved into C (object behind the
  userdata, VB vtable / count / stride / type per submesh), returned as strings (`lua_pushnumber` not
  pinned yet; `lua_pushfstring` `%d`/`%p`). Addresses hardcoded behind the build gate (shortcut until a
  second build). Test: `tools/benchmark/ge_extensions/dntestNative.lua`; offline: `native/out/test_bridge.exe`.
  Open: GE Lua on the main thread? (the log says "ffi.load off the main thread" if not.)
- 2026-11-14, in game (gridmap_v2): **bridge works.** First run failed safe ("gate bytes differ":
  the check compared 11 bytes after the `mov`, only 10 exist; fixed). Then: `dnNative` registered on the
  main thread, `buildOk() = true`, `version()`, `ffi.load` still denied. GE Lua IS on the DllMain thread.
  **Lua object -> C++ object:** the userdata payload is a LuaIntf holder `{vtable 0x141e55e10, id}`, not
  a pointer. Holder vtable slot +0x10 (0x1407a9620) = `mov ecx,[holder+8]; jmp 0x140ab2e70`
  (Sim::findObject(id)); the engine's method thunk 0x1406c3eb0 calls the same slot. `probe` calls it
  (holder vtable and getter checked inside the exe image first); 0 = object deleted.
  Probe on a 4x4-quad test mesh (25 verts sent): object found inline, vb0 vtable ok, **count 96**,
  stride 44, type 0 (static). 96 = 16 quads x 6: `createMesh` writes one vertex per face corner (no
  shared vertices), so an in-place height write must update every corner copy of a grid point.

- 2026-11-14, **stage 1 passed** (gridmap_v2). `dnNative.writeVerts(mesh, submesh, bytes)` replaces a
  submesh's vertex buffer in place with createMesh's own sequence: `lock(vb, ctx, 0, count, &p)`
  (vtable +0x68), memcpy, `unlock(vb, ctx)` (+0x78), pointer parked at obj+0x2a8+16i while locked;
  ctx = `*0x142a352a0`. Guards: live ProceduralMesh, VB vtable, stride 44, static, byte count exact,
  lock/unlock slots = 0x140e09e40 / 0x140e09f60, ctx set, not already locked.
  Facts from the createMesh decompile: the lock hands out a **fresh** upload-heap staging buffer, so a
  write must send all `count x 44` bytes. The object keeps **no CPU copy** of them (obj+0x388 = positions
  only, for ray casts): Lua builds every byte. Per face corner, in face order: pos +0, normal +0xc,
  tangent +0x18, uv +0x24; tangent = per-triangle sdir, Gram-Schmidt vs normal, normalised
  (0x1401a5670). Test (`dntestNative.place/bump`, 16x16-cell grid, 1536 corners): bump written in
  place looks the same as the same bump from createMesh (diff 0.34-0.42 % px > 8, noise between two
  identical shots 0.22 %), close-up and low silhouette. writeVerts 0.15 ms vs createMesh ~15 ms
  for this mesh (single calls, Lua build 1.2 ms not included; not a benchmark). No crash.
  Not checked: shadows (the test mesh casts none in either path); world box / ray-cast copy stay at
  the old shape (a bump taller than the old box may be culled at screen edges: stage 4 must keep
  heights inside the createMesh-time box or refresh it).

- 2026-11-14, **stage 2 measured** (gridmap_v2, parked Ural in view, vsync/limiter on as the user
  plays, so fps is capped at 60 and per-part ms are the measure). `dntestNative.loop(mode)` rewrites
  the 16x16-cell bump (1536 corners, 67 KB) EVERY frame; 20 s per run after 3 s warm-up, runs
  interleaved off / cm / w twice (run 2 quoted, run 1 in brackets):

  | mode | Lua ms/frame | RenderShadows | Render | call ms | Lua build ms |
  |---|---|---|---|---|---|
  | off | 0.67 (0.73) | 0.58 (0.57) | 1.20 | - | - |
  | createMesh | 9.79 (9.77) | **2.44** (2.35) | 1.26 | **8.05** (8.22) | 0.95 |
  | writeVerts | 2.41 (2.89) | **0.55** (0.61) | 1.19 | **0.36** (1.00) | 1.19 |

  writeVerts removes the per-call shadow cost (+1.8 ms with createMesh, +0 in place) and is ~22x
  cheaper per call. Both keep 59-60 updates/s. Memory (`physUsed`, bytes): +0.2..+0.3 MB/min for
  createMesh, -0.4 MB/min for writeVerts over 20 s: inside noise, this test cannot show the
  collision-store growth; measure it in stage 5 with the mod's real upload rate.
  Lua byte build (1.2 ms for 1536 corners) is now the larger part of writeVerts: stage 4 should build
  bytes from the mod's own vertex arrays, not via per-corner Lua tables.

- 2026-11-14, **stage 4 built and tested** (`tileMesh.present`, `native.inPlace`, default on;
  `native.boxMargin` 0.5). In place only when the chunk's shown object has the same padded-size key
  and materials and the new vertices lie inside the box stored at its last createMesh; else the old
  createMesh path (also after a failed write). Submeshes with one material share one vertex buffer
  (first-seen order, createMesh's FNV map), so writes are grouped the same way. **World box = drawn
  corners only** (an unreferenced vertex does not count, measured): createMesh stretches it with two
  degenerate padding triangles on vertices at zmin - margin / zmax + margin.
  gridmap_v2, 2 Urals (`bench2.py`, vsync off), interleaved on/off/on/off, 2 runs each:
  createMesh calls 1339 / 3802 / 1127 / 3781; in-place writes 2343 + 2702, 0 failed, 475 + 390
  outside the box; RenderShadows 0.99 / 1.15 / 1.01 / 1.30 ms; RenderReflections 0.54 / 0.82 / 0.65 /
  0.85 ms; fps run 2 132.9 / 124.7 / 127.2 / 129.6 (noise). Learned cost per vertex: in place 1.28 us,
  createMesh 3.57 us. Rut-front latency looked worse at first (0.035 vs 0.020 s); split by path
  (wrapper on present): in-place presents avg 17 ms / max 57 ms, the slow ones are createMesh
  presents for size-class or material changes, and a rerun gave off 0.037 / on 0.038 s: session drift,
  not the native path. Visual: rutted mud pit drawn in place vs all 72 tiles re-uploaded through
  createMesh: mud region max diff 10, 0 % px > 8 (two in-place shots: max 13).
  Not done: stage 5 bench (8 trucks, memory growth), shadows of mud meshes, Lua byte build cost
  (string copy per write).

- 2026-11-14, **stage 5** (gridmap_v2, 8 Percherons, interleaved on/off/on/off, 2 runs each; table in
  docs/BENCHMARK.md): createMesh calls -33 % (2583 / 2555 vs 3820 / 3889), RenderShadows -0.6..-1.4 ms,
  total work -0.8 ms, fps +1.1 on average (inside noise), rut latency unchanged, memory growth not
  resolved (noise). 36-38 % of in-place attempts fell outside the 0.5 m box with 8 trucks digging:
  try `native.boxMargin` 1.0. The frame is dominated by Lua (~11 ms) and RenderShadows (~6-7 ms).

- 2026-11-14, **box = whole tile**: boxMargin 1.0 did nothing; 942 of 966 misses were x/y (a rutted
  tile draws only its dug cells, the area spreads). createMesh now puts the two margin pad vertices
  on the tile / sector rectangle corners (+ margin): misses 31-41 per bench, createMesh -65 % vs off,
  RenderShadows -1.0..-2.0 ms, total work -1.1..-1.6 ms, Lua +0.8..+1.7 ms (byte build). See BENCHMARK.md.

- 2026-11-14, **C packing** (`native.cMesh`, helper v3/v4): tileMesh's builder keeps flat copies
  (`double[8]` per vertex, `uint16` per corner); `dnNative.scan` = present's hash + bounds,
  `dnNative.writeGroup` packs corners, padding and tangents into the locked buffer (no Lua string).
  In game (`dntestNative.packCheck`): hash 5/5 equal, bytes equal where the call ran. Helper calls
  return `false, msg` instead of `lua_error` (a raised error crashed the game in the engine's unwind
  path, exe 0x140143396) and run under `__try`. Bug found: `readable()` required the buffer in one
  VirtualQuery region; big ffi arrays span two -> "bad arguments" (~1 per 1000 writes, falls back to
  createMesh). v4 walks regions (self-test in test_bridge.c). v4 in game: packCheck bytes 5/5 and
  hash 5/5 equal (C pack 0.15 ms vs Lua 0.94 ms for 11700 corners), 8-truck bench 3307 in-place
  writes, 0 fallbacks, 0 helper errors. Bench in BENCHMARK.md: fps +1.4..+2.0 run 2, Lua -1 ms.

- 2026-11-14, **in place whenever it fits + lazy tables** (8 Percherons, gridmap_v2, interleaved, run 2
  of `bench2.py` + counters over both runs). Present now checks the shown object's createMesh-time
  buffers (`objSubs`: corners per submesh, materials) instead of the size key: a smaller mesh is padded
  up to the buffer (the buffer holds one vertex per corner, so only corners count). Reasons left
  for createMesh per bench: grow 715-842, new 471-491 (first mesh of a tile), outside 15-87, mat 0.
  `native.growClasses` 2 (headroom on grow): grow 497-533, createMesh 985-1041 vs old code 1560-1576
  (-34 %). Lazy builder tables (flat copies only, Lua tables on read): buildTile 0.267 -> 0.17 ms.
  present stays ~1.1-2.2 ms per call wall time (createMesh dominated, noisy). fps inside noise
  (new 37.9-42.9, old 38.7-39.0); the session drifted up over time. Visual: rutted mud pit normal.
  dntestProf's present wrapper reads `#verts` and so fills lazy tables: use a wrapper that does not
  (scratch dnLeanProf). Next: the 'new' reason (first mesh per tile) cannot go in place; the rest
  of the frame is Lua ~11 ms and RenderShadows ~5.5 ms.

- 2026-11-23, **game update broke the hardcoded table** (Steam, exe 2026-11-21, ts 0x6afb6bf3, buildbot
  312033). The build gate turned native off silently ("build=UNKNOWN") since then: exotic ran the Lua path.
  `native/sigmap.py OLD NEW` (the 0.40.5 exe kept in ~/beamng-decomp) found every address again: Lua API and
  sandbox gate +0xb0, vtables / GFX context / GameEngineLua -0x1000/-0xff0, VB lock/unlock unchanged.
  `sigmap.py --c` emits the signature table (each checked unique in both builds); the DLL (v5) scans .text at
  load and uses the matches; the build gate is now "all 17 found once". `test_sigs.exe <exe>` = offline check
  (17 found, 0 mismatches vs sigmap). In game: sigs all found (578 ms), bridge registered, 8 Percherons:
  5473 in-place writes, 0 fallbacks, picture normal. When a later update breaks a signature: rerun
  sigmap.py with the last working exe as OLD.
  Cost split measured the same session (8 Percherons digging, per frame, dnSplitProf wrappers): onMudReport
  5.1 ms (stampWheel 3.3 of which slump 2.7, berm 0.7, hull 0.54), liquid 3.2, tiles 3.27 (buildTile 1.47,
  present 1.38 incl. createMesh 1.0 per call), onPreRender 1.5. Parked: Lua 1.0 ms. bench2's Lua metric (28 ms)
  is biased by when it samples (metric total 47 ms vs a 34.6 ms frame): use wrapper totals.

- 2026-11-24, **Lua work moved into C** (helper v7). Targets from the 11-23 split. Both keep every side effect
  in Lua and are bit-identical (double arithmetic in Lua's order, no FMA; LuaJIT `bit.tobit` = add 2^52+2^51,
  low 32 bits of the double, also for products past 2^53: test_hash.exe vs luajit 20000 lines, JIT on/off).
  `dnNative.slumpScan`: first vertex of a tile row segment the slump pass would write, or -1; Lua runs its
  body there. Verify 2.0 M skipped vertices, 0 misses. slump 1.76 -> 0.93 ms/frame (C, Lua, C interleaved).
  Left: call overhead (~18 calls per slump) and the Lua writes.
  `dnNative.tileCells`: emitTileCells (stride 1, merged plain squares) per material into the lazy sub's
  fb/ib; zbuf/vidx live in C. Tiles with road copies (tileMesh.rec) and sector copies stay Lua. Verify 1397
  builds byte-equal. buildTile 0.84 -> 0.046 ms/call, rebuildTiles 3.77 -> 2.1-2.4 ms/frame, fps run 2
  31.6/33.3 vs 28.6. Array arguments are validated once (64-entry cache), SEH covers stale ones.
  Next by measured ms: liquid (3.2 ms/frame when the pits are wet), onMudReport writes (writeOne
  bookkeeping, berm 0.7), present/createMesh (engine).

- 2026-11-24, **helper v8 reads Lua tables**: the mod's tile arrays moved from ffi arrays to 0-based Lua
  tables (BeamNG 0.40.6 stopped JIT-compiling ffi indexing). tileCells / slumpScan read a table's array
  part directly (LuaJIT GC64 GCtab: gct 11 at +9, array at +16, asize at +48; numbers are doubles), the
  C zbuf is double like the Lua emitter's. Verify: 2.36 M slump vertices, 1968 tile builds, 0 misses.
  8 Percherons run 2: 36.7-36.8 fps (Lua-only path 34.3, old ffi code 30.6, old game exe 39.0).

- 2026-12-02, **helper v10 hardens the Lua injection against the next update** (proactive; no break on the
  current build). Diffing the two consecutive builds (0.40.5 kept at ~/beamng-decomp vs 0.40.6 installed)
  showed the real update changed no signatured function's bytes -- only addresses, already absorbed. So the
  residual risk is a future recompile of a signatured function. Two changes: (1) `resolveSigs` splits the
  17 symbols into the bridge-critical set (`g_bridgeSet`) and mesh features; the bridge installs on the
  critical set alone, and each mesh function guards its own addresses with `NEED(...)` (clean false,message
  fallback to the Lua path) so a moved graphics symbol no longer disables the injection or the raw-stack
  helpers. (2) `gateViaString` recovers the gate + ffi.load site from the stable string
  `"sandbox: ffi.load denied"` when their byte signatures move (see risk 4). Offline self-check extended:
  `test_sigs.exe` now also asserts `dn_gatefix` returns the same gate (0x1215830) and site (0x126cbba) the
  signatures do on the current exe. Behaviour on the current build is identical to v9 (all 17 still resolve;
  fallback and NEED guards do not fire). Full Ghidra re-analysis of the 0.40.6 exe was also started this
  session for later work.

## Lua C API (from the existing Ghidra project, 2026-11-14, NOT re-analysed)
Found in the already-decompiled sandbox output (`~/beamng-decomp/out_sbx2/`), no new Ghidra run.
`FUN_14124e3f0` is LuaJIT's `ll_loadfunc` (lib_package.c): the strings `LOADLIB: %s`, `_LOADLIB`,
`luaopen_%s`, `luaJIT_BC_%s` fix it against LuaJIT source, so each helper it calls is a public Lua
C API function. Addresses absolute (image base 0x140000000); RVA = addr - base.

| Address | RVA | Lua C API | Confidence |
|---|---|---|---|
| 0x141211f10 | 0x1211f10 | `lua_pushfstring(L,fmt,...)` | high (two call sites, "LOADLIB: %s") |
| 0x1412117e0 | 0x12117e0 | `lua_gettable(L,idx)` | high (reg cache lookup) |
| 0x141212ba0 | 0x1212ba0 | `lua_isnil`/type check (L,idx)->int | med |
| 0x141212b20 | 0x1212b20 | `lua_touserdata(L,idx)` | high |
| 0x1412127b0 | 0x12127b0 | `lua_settop` (= lua_pop) | high |
| 0x141211b40 | 0x1211b40 | `lua_newuserdata(L,sz)` | high |
| 0x141210fb0 | 0x1210fb0 | `luaL_setmetatable`/getmetatable("_LOADLIB") | med |
| 0x1412121a0 | 0x12121a0 | `lua_pushvalue(L,idx)` | high |
| 0x141212740 | 0x1212740 | `lua_settable(L,idx)` | high |
| 0x1412120c0 | 0x12120c0 | `lua_pushstring(L,s)` | high |
| 0x141211e00 | 0x1211e00 | `lua_pushboolean(L,b)` | high ('*' branch) |
| 0x141211e40 | 0x1211e40 | `lua_pushcclosure(L,fn,n)` | high — the registration anchor |
| 0x141215780 | 0x1215780 | sandbox gate ()->int, 0 = denied | high (44 callers: all loadlib/os/io) |

The registration anchor is `lua_pushcclosure` (0x141211e40): push our C function, then `lua_setfield`
to hang it on a global table. These RVAs are per-build; the DLL must signature-scan, not hardcode.
Still to find for the bridge: the **GE `lua_State*` global**, `lua_setfield`/`lua_setglobal`,
`lua_gettop`, `lua_tonumber`/`tointeger`, `lua_pushnumber`/`pushinteger`. `lua_touserdata`
(0x141212b20) already gives the ProceduralMesh pointer from a Lua userdata.
Flipping 0x141215780 to non-zero would let `ffi.load` work from Lua, but that is not the plan
(fragile global patch); we register our own cfunction instead.

### Rest of the bridge (same Ghidra project, read-only, 2026-11-14 pass 2)
Found by callers/strings sweeps over the existing `bng` project (`out_lua2`, `out_ns`, `out_si`), no
re-analysis. New `run_script.bat` passes (DecompByStrings / DecompCallers, `-noanalysis -readOnly`).

| Address | RVA | Symbol | How found | Conf |
|---|---|---|---|---|
| 0x141212530 | 0x1212530 | `lua_setfield(L,idx,k)` | reg template FUN_14011abf0, right after pushcclosure | high |
| 0x141211260 | 0x1211260 | `lua_createtable(L,na,nh)` | same, builds module table | med |
| 0x1412129e0 | 0x12129e0 | `lua_tolstring(L,idx,len)` | Lua panic fn reads error msg | high |
| 0x1412131e0 | 0x12131e0 | `lua_error(L)` (no return) | end of luaL_argerror | high |
| 0x141214a70 | 0x1214a70 | `luaL_ref(L,t)` | reg template, stores into REGISTRYINDEX | med |
| 0x141212ca0 | 0x1212ca0 | `luaL_argerror(L,n,msg)` | string "bad argument #%d.." | high |
| 0x141214690 | 0x1214690 | `luaL_newstate()` | installs the panic fn as atpanic | high |

**GE lua_State (the bootstrap target):** `engine::GameEngineLua` global at **0x142c274f8**
(RVA 0x2c274f8); its ctor path (`FUN_140798370`, calls `luaSandboxInit` with `"lua/ge/main.lua"`)
stores the state from `luaL_newstate` at **object + 0x30**. So in the DLL:
`lua_State* L = *(void**)(*(uintptr_t*)(base+0x2c274f8) + 0x30);` (verify both derefs before use).

**Bootstrap path now complete:** get L (above) -> `lua_createtable` / push a global table ->
`lua_pushcclosure`(0x141211e40) + `lua_setfield`(0x141212530) per function. Inside a call:
`lua_touserdata`(0x141212b20) gives the ProceduralMesh ptr, `lua_tolstring`(0x1412129e0) a packed
data string, `lua_error`(0x1412131e0) to fail.

**Still to pin** (generic, high-volume; entry region = callers of typerror 0x1412130a0): `lua_gettop`,
`lua_tonumber`/`tointeger`, `lua_pushnumber`/`pushinteger`. Needed only once the arg/return data path
(Lua table vs packed string) is chosen.

**Aside — `engine::luaSandboxInit` (FUN_14079cde0):** the sandbox is ON by default; launching BeamNG
with **`-disable-sandbox`** turns it off, which would make `ffi.load` work from Lua and skip the DLL
bridge entirely. Rejected for shipping (disables all sandbox protection, is a per-user launch flag),
but useful for local bring-up/testing of the write logic in plain Lua before the DLL is ready.
