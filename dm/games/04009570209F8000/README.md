# Hogwarts Legacy (`04009570209F8000`)

Switch 2 release (`04009570209F8000`, base `v0`), built with Unreal Engine 4.27.2 (`SDK MW+EpicGames+UnrealEngine-4_27_2`), Nintendo SDK 20.5.7 (`spec: Ounce`), NVN2, Wwise audio, and Bink (`.bk2`) movies. The NUP container also carries accompanying add-on `04009570209F9001` (`preorderdata`).

**Status:** Boots on Mac under the iOS 4.375 GiB alias layout (`DM_ALIAS_SIZE=0x118000000`, `DM_KEEP_ALIAS_CUTS=1`) through the splash screen to the Select Language menu with zero `[RED]` lines (`1,232` frames in 45 s, `2.63 GiB` peak footprint); iPhone 16 Pro Max (`g17p`) build in progress.

## Modules and files

- [`game.tsv`](game.tsv) loads `main` (`cc7a50d7be519b885f078bc748fbc5a2`) and `subsdk0` (`733ddba7e891fa4d3d3e1c2e994adb41`), which holds `NintendoSdk_nnSdk-Generic_20_5_7-Release` (`spec: Ounce`) and `NintendoSDK_NVN-20_5_7` (`main` has 825 imports from `subsdk0`, 774 unhooked).
- `subsdk1` (`75818aaed9389047459eca904089d127`, NVIDIA NGX / DLSS) and `subsdk2` (`a2cf0a1465d286092a1c7ce0bfcc5d44`, NVIDIA CUDA 12040) are not loaded: `main` imports 0 symbols from either module.
- RomFS holds 193 files (~24.47 GB, `22.8 GB` packed `RomFS.img`): unencrypted UE4 v11 paks (`pakchunk0-Switch.pak` through `pakchunk11-Switch.pak`, using Zlib and Oodle compression) and IoStore containers (`.utoc` / `.ucas`). The largest file is `Phoenix/Content/Paks/pakchunk10-Switch.ucas` (~8.83 GB).
- Shader archives live in the unencrypted paks: `Engine/GlobalShaderCache-SF_GLSL_SWITCH.bin`, `Phoenix/Content/ShaderArchive-Global-SF_GLSL_SWITCH.ushaderbytecode` (`pakchunk0-Switch.pak`), and `Phoenix/Content/ShaderArchive-Phoenix_Chunk{0,9,10}-SF_GLSL_SWITCH.ushaderbytecode` (`pakchunk0`, `pakchunk9`, and `pakchunk10`). Oodle decoding in the Mac host extracts 78,178 records, deduplicating to 61,403 distinct shaders (25,165 vertex, 30,232 pixel, 5,790 compute, 216 geometry); all 61,403 translate and compile with zero failures and zero undecoded bindings.

## Memory and graphics

- `main.npdm` declares `0x1000000` (16 MiB) of system resource (virtual address memory enabled) and AArch64 (`Is64BitInstruction`).
- `ue_malloc.py` detects `FMallocBinned3` (constructor `main+0xf041f0`, call site `main+0xbc0`, vtable `main+0x93ef570`, name getter slot 23), backed by the host malloc zone (`hle_uemalloc.c` `UE4_27_ASYNC_TRIM`).
- `ue_region.py` detects `nninitStartup`'s engine region reservation (`main+0x1b76e50`, size store `main+0x1b76e4c`), giving the engine `4.06 GiB` at `alias +0.06 GiB` under the iOS layout.
- `game.tsv` uses the 5 GiB iOS guest block (`mem_reserve 0x140000000`, `mem_alias 0x118000000`, `mem_stack 0x10000000`) and the Switch 2 9 GiB application pool (`app_pool 0x240000000`). On Mac, `dm_sdk_ounce()` scans `subsdk0` via `dm_sdk_modules()` and automatically provides the Switch 2 128 GiB alias region.
- `dm/tools/patch_nso.py` applies `dm/tools/sdk_patches.py`'s `'sdk'` rules to any `subsdk<N>` carrying `b'_nnSdk-'`, matching `AddressRegionManager node area 1 GB → 62 MB` (implementation 8 of 9) on `subsdk0` at `0x14de78` / `0x14df04`.
- `depth_mode zero`, `pso_mtl4 on`, `pso_gpu g17p`, and `pad_layout full` configure Metal 4 pipelines for iPhone 16 Pro Max (`applegpu_g17p`).
- Wave 13M argument-block work is host-side and needs no profile change: compute dispatches no longer dirty stage 5 on every dispatch, dirty direct texture/storage slots patch in place, and registration-only changes no longer invalidate every block. Two memory behaviours ride the existing env: with `DM_NVN_EAGER_IMG_WRITE=1` R32Float render targets carry the pixel-format-view usage from creation (no copy-upgrade when taken as R32Uint atomics), and the working-set guardrail sweeps abandoned dynamic-resolution render targets by bytes stranded, not just entry count.

## Frame rate

- `SwitchDeviceProfiles.ini` sets `rhi.syncinterval=2` (30 fps stock) and `r.Streaming.PoolSize=2000`.
- `ue_cvar.py` detects `t.MaxFPS` (`main+0xa96fcf8`), `rhi.SyncInterval` (`main+0xa7c92a8`), and `r.Streaming.PoolSize` (`main+0xa96e260`), so the profile sets `fps_target 60` via the shared Unreal frame-rate control path.

## Opt-in rendering controls for profiling

**The launcher's Dev tab** (third tab) exposes the game's own settings — all twelve Phoenix scalability groups (View distance, Anti-aliasing, Shadow, Post process, Texture, Effects, Foliage, Shading, Volumetrics, Sky, Population, Ray tracing) plus the post-effect, ray-tracing and frame toggles from `GameUserSettings.ini` — at their stock defaults. The switch defaults are **Low/0** for every group (the `[Switch DeviceProfile]` in `Phoenix/Platforms/Switch/Config/SwitchDeviceProfiles.ini`, mirrored by the save's `[ScalabilityGroups]`); the stored `Rec*Quality=3` values are the unapplied PC recommendation. Each group steps Minimum/Low/Medium/High/Cinematic (Epic is not offered: on this profile it carries Cinematic's values), where **Minimum is half of Low's values** (density 1 → 0.5, population 0.4 → 0.2, 10 station walkers → 5): UE scalability has no digit below Low, so at Minimum the ini digit stays 0 and the halved values ride the host overrides below. The tab's Presets row offers **A18**, **Default**, **Med**, **High** and **Cine**: Default restores Low everywhere and unsets every export; Med/High/Cine set every group to that level, toggles untouched; **A18** applies the tuned iPhone 16 Pro Max profile (View distance/Population/Foliage/Shadow/Sky/Effects/Shading at Minimum, Texture/Anti-aliasing/Post process/Volumetrics/Ray tracing at Low, post effects off, ray tracing off, VSync + dynamic resolution on, frame rate capped) and **greys out every manual control below** until another preset is tapped (any manual edit makes the tab Custom again). Five of its CVars sit **between Minimum (0.5×) and Low (1.0×)** instead of inheriting the flat halving — `r.ShadowQuality=3`, `r.Shadow.DistanceScale=0.50`, `r.Shadow.MaxResolution=512`, `foliage.LODDistanceScale=0.55`, `r.ViewDistanceScale=0.65` — exported by the preset itself (`applyToEnvironment`); the draw/fillrate savers keep Minimum (`foliage.DensityScale=0.25`, `pm.PopulationDensityScale=0.2`, `r.EmitterSpawnRateScale=0.125`, `r.AvaVolumetricClouds.Quality=1`, `r.MaterialQualityLevel=0` via Shading Minimum). The same five values can be dialled in zero-rebuild through `Documents/env.txt` (env-file keys override launcher exports) for on-device A/B before baking. On Play the tab writes the `sg.` digits and toggles into the save's `GameUserSettings.ini`, exports the non-shader overrides at the chosen level, and logs `[dev] Dev tab settings: …`, the toggles, the active preset, plus `[dev] Switch defaults are Low/0 …` to `log.txt`. The **Memory** row (**8 GB / 12 GB / 16 GB**, default 8 GB) sizes the host budgets for the device instead of the game: 8 GB keeps the tuned eviction bands and this profile's 4 GiB app pool and mapping; 12 GB (for ~12 GB devices with ~8 GB free) raises the guardrail target and bands (target 5600 MB, bands +1200 MB) and the app pool to 6 GiB in a 6.375 GiB alias region; 16 GB uncaps eviction entirely (only reactive system-pressure trims remain) and restores the console-native 9 GiB app pool in a 9.375 GiB alias region. It sits outside the preset lock — A18 does not grey it out and no preset changes it (Reset returns it to 8 GB) — and exports `DM_NVN_MEM_MODE`/`DM_ALIAS_SIZE` (`DM_MTL_EVICT_MB` in `env.txt` still re-caps the eviction target).

The host supports the following environment overrides (the Dev tab exports the ones marked †; the rest are for `Documents/env.txt` by hand). **All are unset by default**: leaving them absent (or setting `default`) preserves the game's settings, including its device profile. Values are read once at the first present; restart the app after editing `Documents/env.txt` on iOS, or use launch environment variables on Mac.

| Switch | Unreal variable | Accepted values | Lower-work direction |
|---|---|---|---|
| `DM_UE_VIEW_DISTANCE_SCALE` † | `r.ViewDistanceScale` | float `0–10` | smaller: nearer distance-culling for eligible objects |
| `DM_UE_FOLIAGE_DENSITY_SCALE` † | `foliage.DensityScale` | float `0–1` | smaller: fewer density-scalable foliage instances |
| `DM_UE_FOLIAGE_LOD_DISTANCE_SCALE` † | `foliage.LODDistanceScale` | float `0.01–10` | smaller: coarser foliage LODs sooner |
| `DM_UE_STATIC_MESH_LOD_DISTANCE_SCALE` | `r.StaticMeshLODDistanceScale` | float `0.01–10` | larger: coarser static-mesh LODs sooner |
| `DM_UE_SHADOW_QUALITY` † (Minimum only) | `r.ShadowQuality` | integer `0–5` | smaller: lower dynamic shadow quality; `0` requests off |
| `DM_UE_SHADOW_DISTANCE_SCALE` † | `r.Shadow.DistanceScale` | float `0–10` | smaller: shorter cascaded shadow distance |
| `DM_UE_SHADOW_MAX_RESOLUTION` † | `r.Shadow.MaxResolution` | integer `0–8192` | smaller: lower shadow-map resolution cap |
| `DM_UE_POPULATION_DENSITY_SCALE` † | `pm.PopulationDensityScale` | float `0–4` | smaller: fewer wandering NPCs (the PopulationManager may still throttle by frame time) |
| `DM_UE_STATION_WALKERS` † | `SplineTraffic.MaxStationWalkers` | integer `0–500` | smaller: fewer pedestrians gathered at stations |
| `DM_UE_STATION_WALKER_DISTANCE` † | `SplineTraffic.MaxStationDistance` | float `0–500` | smaller: station walkers spawn nearer their station |
| `DM_UE_SEAT_FILLER_T3_SCALE` † | `SeatFiller.PerTickerT3Scale` | float `0–4` | smaller: fewer seated background NPCs (tier 3) |
| `DM_UE_SEAT_FILLER_T4_SCALE` † | `SeatFiller.PerTickerT4Scale` | float `0–4` | smaller: fewer seated background NPCs (tier 4) |
| `DM_UE_EMITTER_SPAWN_SCALE` † | `r.EmitterSpawnRateScale` | float `0–4` | smaller: fewer particles spawned |
| `DM_UE_CLOUD_QUALITY` † | `r.AvaVolumetricClouds.Quality` | integer `0–5` | smaller: fewer volumetric-cloud raymarch steps |
| `DM_UE_TEXTURE_POOL` † | `r.Streaming.PoolSize` | megabytes | smaller: less texture resident (the streamer drops top mips past the pool) |
| `DM_UE_AA_QUALITY` | `r.PostProcessAAQuality` | integer `0–6` | smaller: cheaper temporal AA |
| `DM_UE_BLOOM_QUALITY` | `r.BloomQuality` | integer `0–5` | smaller: cheaper bloom |
| `DM_UE_MATERIAL_QUALITY` † (Minimum only) | `r.MaterialQualityLevel` | integer `0–3`, host-clamped (below) | non-linear: `0`=Low (Handheld), `1`=High, `2`=Medium (stock), `3`=Epic |

AA/bloom quality select **shader permutations**: forcing them at runtime on this cooked Switch build makes materials fall back to grey checkerboard (verified on device), so the Dev tab does not export them — those groups apply through the ini `sg.` digits at boot instead. Material quality is the measured exception: UE4's `EMaterialQualityLevel` is non-monotonic (`0`=Low, `1`=High, `2`=Medium, `3`=Epic), and the Switch 2 cook holds only the Handheld Low (`0`, probe-confirmed on device with full color) and the stock Medium (`2`); High (`1`) and Epic (`3`) are stripped and render grey checkerboard. The Dev tab therefore exports `DM_UE_MATERIAL_QUALITY=0` **only at Shading Minimum** (never `1`/`3`), and the host (`hle_uecvar.c`) clamps any other value — including a manual `env.txt` line — back to `2` with a log line. Shadow quality and cloud quality tune safely on device and are kept.

The scanner verified each variable's registration in the base `v0` main binary, and `main` has been rewritten with the updated `dm/tools/ue_cvar.py` (the `v0` fixups now name 20 `UE_CVAR:` variables; the patched binary itself is unchanged). A switch whose variable is missing is logged and skipped, as is an invalid value. No title-specific addresses are hardcoded in the host. (The loader's CVar-name buffer is 64 chars: `SplineTraffic.MaxStationDistance` is exactly 32.)

These use the existing direct-value mechanism, writing both game/render copies only when different and reapplying if the game resets them. They do not execute Unreal console callbacks or sinks: a subsystem with cached settings may not respond immediately or at all; foliage density may require a new scene/rebuild, and only foliage authored for density scaling participates. They do not disable actor classes, AI, collision, quests or baked shadows. Visual effects and performance savings remain unvalidated on device.

For the initial Instruments baseline, keep the Dev tab at its defaults (every group Low) and all switches absent. For later A/B runs, move **one** Dev-tab group at a time (or uncomment **one** line at a time in `Documents/env.txt`), restart and use the same gameplay route:

```ini
# DM_UE_VIEW_DISTANCE_SCALE=0.75
# DM_UE_FOLIAGE_DENSITY_SCALE=0.5
# DM_UE_FOLIAGE_LOD_DISTANCE_SCALE=0.75
# DM_UE_STATIC_MESH_LOD_DISTANCE_SCALE=1.5
# DM_UE_SHADOW_QUALITY=2
# DM_UE_SHADOW_DISTANCE_SCALE=0.75
```

## Found on this game

- `dm/tools/patch_nso.py`: extended `SDK_MATCH_CUTS` / `SDK_MATCH_STUBS` lookup so `subsdk<N>` modules containing `b'_nnSdk-'` receive `sdk_patches.py`'s `'sdk'` rules (required on iOS so `subsdk0`'s `AddressRegionManager` node area shrinks from 1 GB to 62 MB).
- `dm/host/hle_codec.c`: added `nn::codec::GetHardwareOpusDecoderManagerUsingIoBufferCount` (`h_codec_HwOpusMgrUsingIo`), which previously fell through to Nintendo's `subsdk0` implementation and dereferenced the host `opus_mgr`'s `pthread_mutex_t` signature (`0x4d55545a`) during Wwise audio startup.
- `dm/gfx/nvn/hle_nvn.c`: added `nvnWindowBuilderSetHdrDisplayMetadata`, `nvnWindowBuilderSetHdrContentMetadata`, `nvnWindowSetHdrDisplayMetadata`, and `nvnWindowSetHdrContentMetadata` for NVN2 HDR metadata hints.

- [DLSS motion vectors at the output's size](../../../docs/reference/rendering.md#dlss-motion-vectors-at-the-outputs-size): PR [#3870](https://github.com/seedds/nxnative/pull/3870) converts the game's output-size motion map to input-size texels and input-pixel units before MetalFX. This replaces the local synthesized depth/luminance reactive mask and motion/jitter overrides; the game's own bias mask remains supported.
- [The default display resolution docked](../../../docs/reference/services.md#the-default-display-resolution-docked): PR [#3871](https://github.com/seedds/nxnative/pull/3871) makes `oe::GetDefaultDisplayResolution` follow the docked Switch 2 TV tier, matching `vi` and `DM_DISPLAY_RES`. Handheld and Switch 1 resolutions are unchanged. Higher tiers increase GPU work; select 1080p when prioritizing frame rate.

- iPhone gameplay validation: the player confirmed smearing and aliasing are gone with PRs #3870 and #3871 integrated. This is visual acceptance, not a GPU timing measurement.

## Open

- iPhone 16 Pro Max (`g17p`) device boot, setup screens, gameplay, memory/Jetsam tuning, and prewarm seed manifest (`pso_manifest.tsv.gz`).
