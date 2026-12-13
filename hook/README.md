# CrossOver hook

Runs LSFG frame generation inside a Windows game under CrossOver (D3DMetal), with nothing in `CrossOver.app` modified.

First result: The Witcher 3 (DX12, D3DMetal, capped at 30 fps) on an M4 Max showed a median of 30 real fps → **60 fps on screen**, frame-time spread ±4.6 ms, over a 5-minute session.

## How it gets into the game

`DYLD_INSERT_LIBRARIES` doesn't work: CrossOver's `wineloader` uses the hardened runtime without the entitlement for it. Instead, the hook uses Wine's own way of loading builtin DLLs (the same one CrossOver uses for D3DMetal):

1. **`lsfghook.dll`** is a tiny Windows DLL marked as a Wine builtin. It lives in `~/Library/Application Support/Lightscale/wine/x86_64-windows/`, which the bottle's `cxbottle.conf` adds to Wine's DLL search path (`[Wine] LibPath`). A placeholder copy in the bottle's `system32` makes Wine look it up there.
2. When it loads, Wine loads its native side, **`lsfghook.so`** (x86_64 macOS code, run under Rosetta like `wineloader`), into the game process.
3. **A proxy DLL in the game folder** triggers that: `dinput8.dll`, `version.dll` or `winmm.dll`. It forwards every call to the real system DLL and also loads `lsfghook.dll`. A per-game registry override (`<proxy> = native,builtin`) makes Wine use it.

## How frames are generated and shown

D3DMetal draws each finished frame into a drawable with a render pass, submits it, then calls `-[CAMetalDrawable present]`. GPTK 3 submits Metal 3 command buffers (`commit`); GPTK 4 submits Metal 4 ones (`-[MTL4CommandQueue commit:count:]`, between `waitForDrawable:` and `signalDrawable:`). The hook picks the path per frame:

- **On commit (Metal 3):** appends to that same command buffer, so the GPU runs it after the game's work. It copies the frame into LSFG, runs LSFG 3.1 (the `LSFGBridge` engine, `liblsfgbridge.dylib`, with shaders from your own `Lossless.dll`), and copies the real and generated frames into a small ring of textures.
- **On commit (Metal 4):** a game can draw into the drawable in several submissions per frame (TLOU Part II: scene, then UI), so a submit only records the drawable, and frame generation runs once, when the game calls `signalDrawable:` (or `present` if it doesn't), on the finished image. Metal 4 command buffers take no Metal 3 encoders, so the hook runs the same work on its own queue, ordered with the game's queue by two shared events: the game's queue signals once the frame is submitted, and our command buffer waits for that; it signals again as soon as it has copied the frame, and the game's queue waits for that before anything that follows, so the game can't draw into the image before it's read. LSFG itself overlaps the game's next frame.
- **On present (standard path):** doesn't present the game's drawable when Lightscale takes over. The game gets it back without waiting for the display.
- **On our own overlay layer** (a `CAMetalLayer` on top of the game's layer): once the GPU finishes, the generated frames and the real one are queued evenly across one real-frame interval, on a steady cadence with a buffer, so the game's frame-time jitter doesn't reach the screen. The buffer setting is a minimum: when a batch of frames arrives later than its slot on the cadence, the buffer grows by that much (up to 30 ms) and then shrinks back by 0.1 ms per frame. A `CAMetalDisplayLink` on its own thread shows the newest frame due at each display refresh.
- **2× or 4×:** with 4× the hook generates three frames per real one. When the display can't show them all (60 Hz, or Low Power Mode, which caps the display at 60 Hz), it picks evenly spaced frames, so 4× falls back to a clean 2× instead of dropping frames. When the game itself runs above about half the display's refresh rate (e.g. 80 fps menus on 120 Hz), no generated frame fits, so the hook steps aside: the game shows its own frames and LSFG does no work until the game slows down again (with hysteresis, logged both ways).

Things that didn't work, and why (useful for other games):

| Approach | Problem |
| --- | --- |
| Chained `presentAfterMinimumDuration:` | Display rounding queued frames, the game waited for drawables, and it throttled itself (30 → 12–15 fps). |
| `presentAtTime:` from `present` | Witcher 3 is GPU-bound: frames weren't finished by their time, and the display dropped the generated ones. |
| Presenting the game's own drawables | Only 3 drawables, held until the compositor showed them (~25 ms), so the game waited in `nextDrawable`. |

## Setup

Requirements: Lossless Scaling owned and installed through Steam in a CrossOver bottle, and the shaders translated once (`scripts/translate-shaders.sh`, see the main README).

```bash
hook/build.sh
B=~/"Library/Application Support/CrossOver/Bottles/Steam"   # with CXPatcher's CrossOver: B=~/CXPBottles/Steam
hook/install.sh --bottle "$B" \
    --game-dir "$B/drive_c/Program Files (x86)/Steam/steamapps/common/The Witcher 3/bin/x64_dx12" \
    --exe witcher3.exe --proxy dinput8
```

Bottles can live anywhere: CrossOver keeps them in `~/Library/Application Support/CrossOver/Bottles` unless its
settings (`BottlePath`) or `CX_BOTTLE_PATH` say otherwise, which is how CXPatcher builds use `~/CXPBottles`. The app
looks in all of these.

Pick the proxy from the game exe's imports (`llvm-objdump -p game.exe | grep 'DLL Name'`): `dinput8`, `version` or `winmm` (in that order of preference). The installer refuses to overwrite a proxy DLL that isn't ours (another mod).

`--uninstall` with the same arguments removes everything and restores `cxbottle.conf` byte for byte.

Cap the game at half your display's refresh rate (30 on 60 Hz, 60 on 120 Hz, or 30 on 120 Hz) for perfectly even pacing.

## Settings

Each game's settings live in `.lsfg/profile.json` in the game's folder, next to the proxy DLL. The hook's PE side tells the native side the running .exe's path, and the hook looks for that file in the .exe's folder and up to 3 folders above, so launchers, renamed and helper .exes share it. `~/Library/Application Support/Lightscale/profiles.json` holds the default (and, from older versions, settings keyed by .exe name, used only when a game has no folder profile). The app edits both. The hook checks them once a second while the game runs: on/off and the pacing buffer apply at once; multiplier, mode and motion detail rebuild the LSFG context in the background (0.05–0.2 s) and swap it in on the next frame, whose output only primes the new context:

```json
// <game folder>/.lsfg/profile.json
{ "enabled": true, "multiplier": 4, "performance": false, "flowScale": 0.75, "bufferMs": 8 }

// ~/Library/Application Support/Lightscale/profiles.json
{ "default": { "enabled": true, "multiplier": 2, "performance": true, "flowScale": 1.0, "bufferMs": 8 },
  "games": {}, "custom": [] }
```

The hook reads them when the game starts, matching on the exe name. These environment variables override them (for example in the bottle's `[EnvironmentVariables]`):

| Variable | Default | Effect |
| --- | --- | --- |
| `LSFG_ENABLE=0` | on | Load, but install no hooks |
| `LSFG_FG=0` | on | Observe only (logging), no frame generation |
| `LSFG_MULTIPLIER` | 2 | Frames on screen per real frame: 2 or 4 (3 also works) |
| `LSFG_PERFORMANCE=0` | performance | LSFG quality mode |
| `LSFG_FLOW_SCALE` | 1.0 | Motion-estimation resolution, 0.25–1.0 |
| `LSFG_BUFFER_MS` | 8 | Scheduling headroom: higher is smoother, lower has less lag |
| `LSFG_HUD=1` | off | Performance HUD in the game (the profile's `hud`) |
| `LSFG_HUD_SCALE=1.5` | 1 | The HUD's size, 0.5–3 (the profile's `hudScale`) |
| `LSFG_TRACE=1` | off | Per-frame timing for the first frames |
| `LSFG_METAL4_SAME_QUEUE_COPY=1` | off | Metal 4 only: show private snapshots with display scaling, the HUD, or explicit 2× frame generation. |
| `LSFG_LOG` | `~/Library/Logs/Lightscale.log` | Log file; every second it records presents, generated frames, on-screen fps, frame-time spread and drops; every 10 s the process's memory footprint |

### Metal 4 same-queue snapshots

Opt in per game at launch. This path was tested with Path of Exile 2 under NotProton's CrossOver/D3DMetal runner. It copies the finished drawable into a private texture on the game's Metal 4 queue just before `signalDrawable:`. Lightscale reads only the finished copy. The game still presents its own drawables and never waits for Lightscale's frame generation.

Set `LSFG_METAL4_SAME_QUEUE_COPY=1` and choose one of these launch settings:

| Mode | Settings |
| --- | --- |
| Display scaling only | `LSFG_FG=0 LSFG_HUD=0 LSFG_SCALER=nearest` |
| HUD only | `LSFG_FG=0 LSFG_HUD=1 LSFG_SCALER=off` |
| 2× frame generation | `LSFG_FG=1 LSFG_MULTIPLIER=2 LSFG_HUD=0 LSFG_SCALER=off` |
| 2× frame generation + HUD | `LSFG_FG=1 LSFG_MULTIPLIER=2 LSFG_HUD=1 LSFG_SCALER=off` |

In any row, select `nearest`, `nis`, `ls1`, `fsr`, `bcas`, or `bicubic` with `LSFG_SCALER` to enable scaling. Scaling needs the LSS bridge; modes other than nearest and NIS also need Lossless.dll. Set the game to render below the window's native pixel size. Lightscale scales the private snapshots to fit the window, adding black bars if the aspect ratios differ. If the aspect-fit image would be the same size as the source or smaller, the HUD and FG still work at the original size; scaling on its own leaves the game visible.

For 2×, leave room for a generated frame between real frames: for example, set `LSFG_FPS_CAP=28` at 60 Hz or `LSFG_FPS_CAP=55` at 120 Hz. Lightscale continues showing real frames with scaling or the HUD while FG warms up or pauses because the game is running too fast. Snapshot scaling (including sharpness and performance mode), FG, HUD and pacing settings are fixed at launch; the FPS cap and DLSS replacement still use the game profile. Capture plans are unavailable once snapshots activate; ordinary pre-scale reference captures still work only while snapshot FG is running.

**Verify:** Check that a below-native game frame fills the expected area, including black bars if needed. Check the HUD if enabled, and in 2× mode look for sustained `mtl4.fg.presented` in the log. It counts generated frames with display presentation feedback, not frames merely submitted. Open and close the Steam overlay with Shift+Tab at least five times, leaving it open for 30 seconds each time. Check that Steam is visible and clickable, that the game keeps moving, and that it recovers after closing Steam. Keep checking by eye even if the presentation count looks healthy: the snapshot does not order Metal 3 or other-queue Steam writes, which may be missing from the copied frame.

**Limits and rollback:** The flag does not change the standard HUD or FG in a Metal 3 game. Snapshots activate only after Lightscale matches a Metal 4 render submission and signal to the same drawable acquisition. It also checks observed Metal 4 drawable waits for competing queues. This cannot verify work that bypasses those hooks. If a standard presenter already owns the display when Metal 4 work is detected, Lightscale leaves the game visible rather than switching presenters mid-session.

The game stays visible while Lightscale starts or output goes stale. If Lightscale observes competing queues or loses the writer match after activation, or if the drawable size, device, format or layer changes, it stops the snapshot presenter. With a scaler selected, a change to the window's native pixel size (including a move to a screen with a different backing scale) also stops it; there is no live scaler rebuild. Scaler setup or encode failures reported by the LSS bridge and GPU command-buffer failures stop it too. The bridge can silently skip work if a compute encoder is unavailable and can abort on some internal allocation failures; the hook cannot fall back in those cases.

Lightscale never switches back to the cross-queue copy after snapshot activation. Restart after a stop; remove `LSFG_METAL4_SAME_QUEUE_COPY` before restarting to return to standard behavior.

## Limits

- **2× only** for now (one generated frame per real frame).
- **HUD and UI are interpolated with the scene.** LSFG only sees finished frames.
- **Latency:** each real frame is shown about half a frame plus 8 ms later than without frame generation.
- **Resolution changes:** if the game changes resolution mid-session, frame generation switches off until restart.
- **Few games tested:** The Witcher 3 and The Last of Us Part II under D3DMetal (GPTK 3; the Metal 4 path is tested with `fake_game FAKE_MTL4=1`). Other presentation paths (`presentDrawable:` on a command buffer) are logged but not taken over yet.
- **64-bit games only.** Never use it with online games that have anti-cheat.

## Tests

- `build/bridge_test`: runs the LSFG engine under Rosetta on synthetic RGB10A2 frames.
- `build/fake_game`: imitates D3DMetal's present pattern in a window. Load the hook with `DYLD_INSERT_LIBRARIES=$PWD/build/lsfghook.so`. `FAKE_FPS`, `FAKE_JITTER=1` and `FAKE_GPU_MS` simulate real-game conditions. `FAKE_MTL4=1` presents through Metal 4 like GPTK 4 (`FAKE_MTL4_PASSES=2`: two submissions per frame, like TLOU Part II). `FAKE_FPS_PLAN=30:8,95:8,30:8` (with `FAKE_THREAD=1`) changes the frame rate over time. The window floats above others, since macOS throttles the display link for covered windows. `FAKE_THREAD=1` renders from a plain thread, like Wine's (`FAKE_THREAD=2`: without a per-frame autorelease pool), and `FAKE_SECONDS` sets how long it runs.
- `build/present_order`: shows which presentation patterns Core Animation drops.
- `test/hud_preview.sh [out.png]`: draws the performance HUD with sample numbers into a PNG (default `build/hud_preview.png`), to check its look without a game.

## Upscaling: NSS in place of MetalFX

`unix/lsfg_nss_hook.m` catches `-[<MetalFX temporal scaler> encodeToCommandBuffer:]` (D3DMetal turns a game's DLSS
calls into MetalFX temporal upscaling). When the game's profile says `"upscaler": "nss"`, it hands the same inputs to
an `NSSUpscaler` from [nss-metal](../vendor/nss-metal) (compiled into `lsfghook.so`), a Metal port of Arm's
[Neural Super Sampling](https://huggingface.co/Arm/neural-super-sampling) and encodes that instead;
otherwise MetalFX runs as usual. Either way it times the call for the log's `upscale GPU` figure. Kernels and Arm's weights
(shipped with nss-metal, under the Arm AI Model Community License; the app shows its acceptable-use terms) are
installed to `~/Library/Application Support/Lightscale/nss/` (`LSFG_NSS_DIR` overrides it). `test/nss_perf.sh` drives a
real Metal 4 MetalFX scaler with the hook loaded, without a game.

## Reference frames

`unix/lsfg_capture.m` saves the game's own frames, before frame generation, scaling and the HUD, for judging
upscalers. Trigger: Control-Option-C in the game (Shift: 10 consecutive frames), seen through an AppKit local event
monitor in Wine's Mac driver and kept from the game; or a file `~/Library/Application Support/Lightscale/capture`
containing `COUNT [EVERY_MS]`, picked up by the stats timer. The frame is copied to a shared buffer on the game's
command buffer and written on a background queue once the GPU is done, so the game doesn't wait: BGRA8/RGBA8 as
8-bit PNG, RGB10A2/BGR10A2 as 16-bit PNG, RGBA16F as half-float OpenEXR, each tagged with the layer's colour space.

**Capture plans** (a developer tool, not in the app): with `~/Library/Application Support/Lightscale/capture-plan.json`
present, Control-Option-C runs it instead. Each variant's settings go on top of the game's profile (same keys,
plus `name`); after `settleMs` the next `frames` real frames are saved as shown, after upscaling and before the HUD
and badge, into `captures/<game>-<date>/<name>-<n>.png`, with `plan.txt` listing what each variant ran. Your settings
come back at the end (a "Glass" sound; "Basso" if a variant got no frames). Example:

```json
{"frames": 3, "settleMs": 2000, "variants": [
  {"name": "metalfx", "upscaler": "metalfx", "scaler": "off"},
  {"name": "nss-mid", "upscaler": "nss", "nssQuality": "mid", "scaler": "off"},
  {"name": "nss+nis", "upscaler": "nss", "nssQuality": "mid", "scaler": "nis", "scalerSharpness": 0.25}]}
```

Display-scaling variants only differ from the rest when the game renders below the window's size. Stand still or
pause, so the variants see the same scene.

