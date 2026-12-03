# DeepNode Exotic v0.9.0 — mud drag, smoother frames, native helper v10 (2026-12-03)

DeepNode Exotic = the DeepNode v0.9.0 mod plus a native helper DLL that updates mud meshes in place
and builds rut tiles in C. Windows only, BeamNG.drive 0.40.6. Without the DLL it runs like the
Lua-only DeepNode v0.9.0.

## Install (two files)
1. `DeepNode-Exotic-v0.9.0.zip` -> `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\` (do not unzip).
   Remove or deactivate any Lua-only `DeepNode-v*.zip`: only one edition may be active.
2. `mswsock.dll` -> `<game folder>\Bin64\` (Steam: right-click BeamNG.drive -> Manage -> Browse local
   files -> `Bin64`, next to `BeamNG.drive.x64.exe`). Admin rights needed; if the file's Properties
   show **Unblock**, tick it. If a `mswsock.dll` from another tool is already there, move it away first.
3. Start the game. `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\deepnode_native.log` should end with
   `bridge=ok` and `dnNative registered`.

Full guide with checks, troubleshooting, uninstall and building it yourself:
[docs/INSTALL_NATIVE.md](https://github.com/BeefyEarlGrey97/DeepNode---BeamNG-terrain-deformation-mod/blob/exotic/docs/INSTALL_NATIVE.md).
Uninstall: delete `Bin64\mswsock.dll` with the game closed.

`mswsock.dll` sha256: `b12325b79ecb5b33d3db50998b53af671ee1e912057e063256dd28136ab24145`
(built from `native/dnnative.c` at this tag with `native/build.bat`, MSVC x64).

## New (all editions)
- **Bulldozing drag** (`physics.plow`): tyres and chassis pushing through the drawn mud feel the
  Bekker / Wong bulldozing resistance; a rocking Kamaz 6x6 bogs in ~25 s in fresh mud.
- **Mud weight** (`clods.mass`): the tyre mud cake adds its mass to the tread.
- **Smooth berms** (`stamp.bermSmooth`).

## New (Exotic)
- **Helper v10**: engine addresses found by signature scan at load, with a fallback for the Lua
  injection so a future game update is less likely to switch the helper off. On a build it does
  not recognise it turns itself off and the mod runs its Lua path.
- Native tile build and slump scan in C (byte-identical to the Lua path).

## Fixed
- **Stutter with the fps limiter or vsync on** (`ring.digMsMax`). Limiter 60, 2 Percherons,
  gridmap_v2, cold start: frames over 20 ms 800 -> 43, low 1 % 43.4 -> 52.0 fps, same rut lag.
- **Frame rate after BeamNG 0.40.6** (LuaJIT stopped compiling ffi array loops): arrays are Lua
  tables now; the helper reads them directly.
- Plow drag no longer shakes a parked vehicle.

## Measured (heavy physics, gridmap_v2, 2 Percherons, vsync / limiter off, run 2 of 2)
| edition | fps | low 1 % | in-place writes / createMesh fallbacks |
|---|---|---|---|
| Exotic + helper v10 | 94.2 | 57.8 | 4029 / 0 |
| Lua-only v0.9.0 | 89.0 | 40.4 | - |

Vanilla physics mode was not re-benchmarked for this release.

## Known
- Under a frame cap ~4 % of frames still run 18-20 ms (sector uploads).
- The DLL cannot coexist with another tool that installs `Bin64\mswsock.dll` (e.g. polarmoon.io).
- Experimental: remove the DLL before reporting game crashes to BeamNG.
