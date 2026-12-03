# Installing DeepNode Exotic (mod + native helper DLL)

DeepNode Exotic is the normal DeepNode mod plus a small helper DLL. The DLL lets the mod update
mud meshes in place and runs some hot loops in C. On an 8-truck test that is a few fps more and
less shadow-pass time. Without the DLL, Exotic runs exactly like the Lua-only DeepNode.

**Read this first**

- Windows only, BeamNG.drive 0.40.6 (Steam build 312033, 2026-11-21). The helper checks the game at
  start and turns itself off on a build it does not recognise (the game then runs the plain Lua path).
- The DLL is installed **into the game folder** (`Bin64`), not into `mods/`. BeamNG's own mod manager
  does not install or remove it. You do that by hand (below).
- It is loaded in place of `mswsock.dll`. It forwards the two socket calls the game uses to the real
  Windows `mswsock.dll` and does nothing else to networking.
- It cannot be used together with another mod or tool that also installs `Bin64\mswsock.dll`
  (for example the old polarmoon.io graphics plugin). Only one file can have that name.
- Experimental. A wrong game build is caught by the check above, but use it at your own risk and
  remove it before reporting a game crash to BeamNG.
- Anti-virus tools may flag any unsigned DLL that replaces a system DLL name. The full source is in
  `native/dnnative.c`; you can build it yourself (last section).

## 1. Files in the release

| File | Goes to |
|---|---|
| `DeepNode-Exotic-vX.Y.Z.zip` | `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\` (do not unzip) |
| `mswsock.dll` | `<game folder>\Bin64\` |

## 2. Install the mod zip

1. Close BeamNG.drive.
2. Press `Win + R`, paste `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods` and press Enter.
3. Copy `DeepNode-Exotic-vX.Y.Z.zip` into that folder. Leave it zipped.
4. If a Lua-only `DeepNode-vX.Y.Z.zip` is also in there, delete it or deactivate it in the in-game
   mod manager later. **Only one DeepNode edition may be active**: both use the same Lua files.

## 3. Install the DLL

1. Find the game folder. In Steam: right-click BeamNG.drive -> **Manage** -> **Browse local files**.
   The default is `C:\Program Files (x86)\Steam\steamapps\common\BeamNG.drive`.
2. Open its `Bin64` folder (it holds `BeamNG.drive.x64.exe`).
3. If a `mswsock.dll` is **already** in `Bin64`, it belongs to another tool. Move it somewhere safe
   first (see the warning above); DeepNode's DLL replaces it.
4. Copy the release's `mswsock.dll` into `Bin64`. Windows asks for administrator rights because the
   game lives under `Program Files`: click **Continue**.
5. Right-click the copied file -> **Properties**. If there is an **Unblock** box at the bottom
   (files downloaded from the internet get one), tick it and click **OK**.

Never put the DLL into `C:\Windows\System32` or replace the Windows one there.

## 4. Start the game and check it works

1. Start BeamNG.drive the usual way, load any level with mud or sand (for example `gridmap_v2`).
2. In the mod manager, make sure **DeepNode Exotic** is active and the Lua-only DeepNode is not.
3. Check the helper's log file `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\deepnode_native.log`.
   A working install ends with lines like:

   ```
   dnnative 10 loaded in ...\Bin64\BeamNG.drive.x64.exe ... bridge=ok (550 ms)
   bridge: gate hooked, waiting for pcall(ffi.load, 'dnnative')
   bridge: dnNative registered on L=...
   ```

4. Optional, in the game's Lua console (`~` key, GE Lua):

   ```lua
   dump(dnNative and dnNative.version())             -- "dnnative 10"
   dump({extensions.deepnode_tileMesh.inPlaceStats()}) -- first value true; writes grow while you drive in mud
   ```

### If it does not work

| Log / symptom | Meaning | What to do |
|---|---|---|
| no `deepnode_native.log` at all | the DLL was not loaded | wrong folder (must be `Bin64`, next to `BeamNG.drive.x64.exe`), or the file was blocked (step 3.5) |
| `bridge=off` / `sigs: bridge MISSING` | game build not recognised (game updated) | nothing breaks: the mod runs its Lua path. Wait for a new helper release |
| `bridge: gate bytes differ, bridge off` | same, the game code changed | same as above |
| `dnNative registered` but `inPlaceStats()` first value `false` | `native.inPlace` is off in your settings, or the Lua-only edition is the active one | activate DeepNode Exotic only; reset the DeepNode settings |
| the game will not start or crashes at start | DLL conflict or a game build problem | uninstall the DLL (below) and report it with the log |

## 5. Uninstall

1. Close the game.
2. Delete `<game folder>\Bin64\mswsock.dll`. If you moved another tool's `mswsock.dll` away in step
   3.3, put it back.
3. Delete or deactivate `DeepNode-Exotic-vX.Y.Z.zip` in the mods folder.

Steam's **Verify integrity of game files** does not remove the DLL (it is not a game file), so do it
by hand. A game update does not remove it either; after an update the helper checks the new build
and turns itself off if it no longer matches.

## 6. Update

Close the game, replace `Bin64\mswsock.dll` and the mod zip with the new release's files. The DLL
is locked while the game runs, so it cannot be replaced with the game open.

## 7. Build the DLL yourself (optional)

Needs Visual Studio 2022 or newer with the "Desktop development with C++" workload.

```bat
cd native
build.bat
```

Output: `native\out\mswsock.dll`, plus offline tests. Run them before installing:

```bat
cd native\out
test_load.exe
test_bridge.exe
test_sigs.exe "C:\Program Files (x86)\Steam\steamapps\common\BeamNG.drive\Bin64\BeamNG.drive.x64.exe"
```

Each prints `OK`. `test_sigs` checks every engine address the helper needs against your installed game.
How the helper works, its engine addresses and measurements: [NATIVE_DLL.md](NATIVE_DLL.md).
