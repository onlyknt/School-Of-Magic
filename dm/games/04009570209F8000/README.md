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

## Frame rate

- `SwitchDeviceProfiles.ini` sets `rhi.syncinterval=2` (30 fps stock) and `r.Streaming.PoolSize=2000`.
- `ue_cvar.py` detects `t.MaxFPS` (`main+0xa96fcf8`), `rhi.SyncInterval` (`main+0xa7c92a8`), and `r.Streaming.PoolSize` (`main+0xa96e260`), so the profile sets `fps_target 60` via the shared Unreal frame-rate control path.

## Found on this game

- `dm/tools/patch_nso.py`: extended `SDK_MATCH_CUTS` / `SDK_MATCH_STUBS` lookup so `subsdk<N>` modules containing `b'_nnSdk-'` receive `sdk_patches.py`'s `'sdk'` rules (required on iOS so `subsdk0`'s `AddressRegionManager` node area shrinks from 1 GB to 62 MB).
- `dm/host/hle_codec.c`: added `nn::codec::GetHardwareOpusDecoderManagerUsingIoBufferCount` (`h_codec_HwOpusMgrUsingIo`), which previously fell through to Nintendo's `subsdk0` implementation and dereferenced the host `opus_mgr`'s `pthread_mutex_t` signature (`0x4d55545a`) during Wwise audio startup.
- `dm/gfx/nvn/hle_nvn.c`: added `nvnWindowBuilderSetHdrDisplayMetadata`, `nvnWindowBuilderSetHdrContentMetadata`, `nvnWindowSetHdrDisplayMetadata`, and `nvnWindowSetHdrContentMetadata` for NVN2 HDR metadata hints.

## Open

- iPhone 16 Pro Max (`g17p`) device boot, setup screens, gameplay, memory/Jetsam tuning, prewarm seed manifest (`pso_manifest.tsv.gz`), and Phase 3 MTLIO + `bc_packed` cold-texture streaming.
