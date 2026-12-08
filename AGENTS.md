# Codebase Guide for Agents

This repository runs Nintendo Switch and Switch 2 binaries natively on Apple silicon: guest AArch64 code is rewritten offline only where Apple's kernel or ABI requires it (`dm/tools/patch_nso.py`), then executed on a Horizon/SDK host (`dm/host`) with NVN/NVN2, Vulkan, and OpenGL translated to Metal 4 (`dm/gfx`).

> **Python environment:** Always run Python tools and tests with the project venv (`<repo>/../toolchains/nxnative-venv/bin/python3` or an environment with `capstone>=5,<6`, `lz4`, and `fonttools`), **never** `/usr/bin/python3`. Build/graphics tests require Xcode 27.2+ and an Apple silicon Metal 4 device.

---

## Quick Routing

| If you are working on… | Start at |
|---|---|
| NSO/NRO rewriting, `x18`/TLS/SVC gates, `MATCH_CUTS` | [`dm/tools/patch_nso.py`](dm/tools/patch_nso.py), [`docs/reference/rewriter.md`](docs/reference/rewriter.md) |
| Guest memory, SVCs, Unreal allocator/CVars, threads | [`dm/host/`](dm/host), [`docs/reference/memory.md`](docs/reference/memory.md) |
| NVN/NVN2 command recording & Metal 4 replay | [`dm/gfx/nvn/hle_nvn.c`](dm/gfx/nvn/hle_nvn.c), [`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m), [`docs/agents/04-graphics.md`](docs/agents/04-graphics.md) |
| Shader extraction, SPIR-V → MSL, PSO archives | [`dm/gfx/tools/`](dm/gfx/tools), [`docs/reference/shaders.md`](docs/reference/shaders.md) |
| Game profiles (`game.tsv`, `patches.py`, `pso_manifest.tsv.gz`) | [`dm/games/README.md`](dm/games/README.md), `dm/games/<title_id>/README.md` |
| Debugging crashes, `[RED]` lines, or GPU bottlenecks | [`docs/agents/symptoms.md`](docs/agents/symptoms.md), [`docs/agents/05-debugging.md`](docs/agents/05-debugging.md) |
| Build, packing, prewarm, and dev workflow | [`docs/development.md`](docs/development.md), [`docs/agents/06-dev-loop.md`](docs/agents/06-dev-loop.md), [`docs/env_switches.tsv`](docs/env_switches.tsv) |

---

## Directory Layout & Critical Functions

### 1. Binary Rewriter & Tooling (`dm/tools/`)
- **`patch_nso.py`** — Offline AArch64 NSO/NRO rewriter (`patch_nso.py <NSO> <out_dir> <module_name>`). Emits `<name>.patched.bin` plus `fixups.tsv`, `gates.tsv`, `sites.tsv`, `cuts.tsv`, `obs.tsv`, `changed.tsv`.
  - **Patch loading (`SHARED`, `PATCH_FILES`, `load_patches()`):** Loads `sdk_patches.py`, `engine_patches.py`, `dm/games/*/patches.py`, and optional `DM_GAMES_DIR` provisional profiles. Shares `SDK_MATCH_CUTS`/`SDK_MATCH_STUBS` across `sdk` and any `subsdk<N>` containing `_nnSdk-`.
  - **ABI & kernel rewrites:** `x18` → thread slot `K18` (`select_x18()`, `site_slot_copy()`), `tpidr_el0` / `tpidrro_el0` → `KTLS` / `KTLR`, `svc #n` / `mrs cntpct_el0` → host gate via `KGATE`, `sp` 16-byte alignment (`site_sp_align()`), exclusive ordering (`ldxr`/`stxr` → `ldaxr`/`stlxr`), and spin-wait back-edge yielding.
  - **Layout (`mod_layout.py`, `NEAR_PATCH_OFF`, `FAR`, `TWO`, `GAP`):** Moves writable `.data` off shared 16 KB `.text` pages; places patch stubs after `.bss`, in front of `.text` (`FRONT`), or split front/back (`TWO`) when `±128 MB` `B` reach is exceeded.
- **`nso.py` / `nso_syms.py` / `nso_asm.py` / `nso_code.py`:** NSO/NRO parser (`nso.cli_read()`, `nso.load()`), `MOD0` dynamic symbol table scanner, AArch64 instruction encoders, and jump/switch analysis.
- **`nso_match.py` / `sdk_patches.py` / `engine_patches.py`:** Fingerprint matcher (`resolve()`, `validate()`, `validate_stub()`) for `MATCH_CUTS`, `MATCH_FRAME_STEP`, `MATCH_STUBS`; `sdk_patches.py` shrinks `nn::os::AddressRegionManager` node area (`1 GB → 62 MB`) and aligns `>= 4 MB` regions to `2 MB` so Switch/Switch 2 titles fit iOS `mem_alias`.
- **`exefs_patch.py`:** Parses `.ips`/`.ips32`/`.pchtxt` mod patches (`DM_EXEFS_PATCHES`) baked into `.image` before `mod_layout` and rewriting.
- **UE scanners:** `ue_malloc.py`, `ue_region.py`, `ue_cvar.py`, `ue_fixed_rate.py` locate `FMallocBinned3`, engine VA reservation, and CVars (`t.MaxFPS`, `rhi.SyncInterval`, `r.Streaming.PoolSize`).
- **Doc generators:** `docs_games.py`, `docs_patches.py`, `docs_symptoms.py`.

### 2. Host Runtime (`dm/host/`)
- **`loader.c` / `main.c` / `entry.S`:** Loads `<name>.patched.bin` + `fixups.tsv`; `dm_sdk_modules()` / `dm_sdk_ounce()` detect SDK layout (including Switch 2 `spec: Ounce` in `subsdk<N>`); `undo_alias_cuts()` restores `ALIAS_CUT` bytes on Mac when full alias space is available unless `DM_ALIAS_SIZE` or `DM_KEEP_ALIAS_CUTS=1` is set.
- **`hle_svc.c`:** Horizon SVCs and guest address space (`mem_init_once()`), `alias_room()`, hybrid anonymous/sparse-file tiers (`dm_guest_file_active()`, `dm_is_guest_file_range()`, `guest_file_thread()`).
- **`hle_uemalloc.c` / `hle_uecvar.c` / `hle_fpslock.c`:** Host `malloc_zone_t` backing for Unreal `FMallocBinned3`, CVar patching, and frame-rate locking (`dm_fps_lock_engine()`).
- **`hle_oodle.c` / `hle_codec.c`:** Guest `OodleLZ_Decompress` tool mode (`DM_OODLE_JOB` / `DM_OODLE_SERVE`) and host async HardwareOpus manager for Wwise (`h_codec_HwOpusMgr*`).
- **`telemetry.h` / `telemetry.m` / `memstat.m`:** Lifecycle telemetry (`dm_telemetry_start()`, `dm_telemetry_tick_frame()`, `dm_telemetry_flush_exit()`) and footprint reporting (`1 Hz` `telemetry.tsv`).
- **`hle_os.c` / `hle_thread.c` / `hle_fs.c` / `crash.c`:** Horizon sync/threading, RomFS/save mounts, Mach exception + write-protect fault handling.

### 3. Graphics & Shader Pipeline (`dm/gfx/`)
- **`nvn/hle_nvn.c`:** Guest NVN/NVN2 interface layer, command recording, swapchain pacing, and `DM_NVN_TSV` / `DM_SLOWFRAME` timing instrumentation (`trow()`, `dump_frame()`).
- **`nvn/nvn_mtl.h` / `nvn/nvn_mtl.m`:** Metal 4 replay backend: `mtl_init_once()` (`MTL4CommandQueue` `g_q4`, `MTL4Compiler` `g_host_comp4`, `MTLResidencySet` `g_res`), `mtl_sub_begin()` / `sub_cut_()` / `mtl_sub_commit()`, `m4_util_commit()`, `mtl_ws_guard()` working-set guardrail (`DM_MTL_EVICT_MB` + `nvn_mtl_set_cold_evict_hook()`), and built-in `MTL4CounterHeap` pass profiling (`DM_NVN_GPUPROF` → `gp_begin()`, `gp_end()`, `gp_report()`).
- **`nvn/nvn_owner.m` / `nvn_dirty.c` / `nvn_refl.m`:** Resource lifetime ownership, page-fault dirty tracking, and reflection parsing; `dmsh_chain.h` / `dmsh_abi.h` define the global shader chain version (`DMSH_CHAIN`) and driver-bank ABI.
- **`tex/nvn_deswizzle_gpu.m`:** Unified Metal 4 compute texture deswizzling (`nvn_deswz_gpu_init_m4()`).
- **`tools/`:** `uepak.py` (`OodleHost` pak/IoStore extraction), `shader_split.py` (builds `shader_map`/`facts`/`pairs`), `dmsh_build.py` / `dmsh_chain.py` (Switch Maxwell → SPIR-V → MSL → `.metallib`), `c1_guard.py`, `cb_extent.py`, `pso_offline.py`.

### 4. Packaging & Automation (`scripts/`)
- **`build_ipa_from_nsp.py`:** End-to-end NUP/NSP/dump builder (`--platform mac` / `--platform ios`).
- **`bench.py` / `regress.py` / `oot_baseline.py`:** Scripted route benchmarking (`DM_NVN_TSV`), multi-game regression checks, and telemetry baseline captures.

---

## Core Conventions & Commands

- **Per-game config stays in profiles:** Set `GAME=<id>` for `make` and `DM_GAME=<id>` for tools (no default game). Never hardcode title IDs in host code (`test_architecture.py` enforces this) or commit game containers/keys/local build paths.
- **Per-build safety:** Fixed addresses belong in `patches.py` / `sdk_patches.py` keyed by NSO `build_id` (or verified `MATCH_CUTS` fingerprints).
- **Shader chain updates:** When changing a shader chain tool, run `dmsh_chain.py --header`, rebuild affected profiles' shaders (`dmsh_build.py`), then rebuild `dmhost`.

```sh
# Rewriter & patch tests (uses capstone 5.x + lz4)
<venv>/bin/python3 -m unittest dm/tools/tests/test_nso.py dm/tools/tests/test_nso_match.py dm/tools/tests/test_patches.py dm/tools/tests/test_exefs_patch.py

# Run patch_nso directly on an extracted NSO/NRO
<venv>/bin/python3 dm/tools/patch_nso.py <path/to/main> <out_dir> main

# Build Mac host & run native host / gfx / doc tests (GAME=<title_id>, e.g. 04009570209F8000)
make -C dm/host GAME=<id> PYTHON=<venv>/bin/python3
make -C dm/host/tests GAME=<id> PYTHON=<venv>/bin/python3 run
make -C dm/gfx/tests GAME=<id> PYTHON=<venv>/bin/python3 run
<venv>/bin/python3 -m unittest dm/tools/tests/test_docs.py
```
