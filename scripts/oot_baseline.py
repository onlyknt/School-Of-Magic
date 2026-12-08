#!/usr/bin/env python3
"""Hero Of Time (0400486024DEC000) Phase 0 Baseline Stager, Puller & Unified Analyzer.

Orders all outputs strictly by the confirmed priority hierarchy:
  (0) Measurement Hygiene & A18 Pro Device Envelope
  (1) GPU Baseline (True GPU span, FPS/1%-low, encoder union/overlap/gaps, pass shapes, Apple9 limiters)
  (2) Memory Baseline (Capacity, Jetsam headroom, DM_GUEST_FILE, VM classes, TBDR bandwidth)
  (3) Load-Times & Storage / RomFS I/O Baseline (P0..P4 durations, RomFS pread & size buckets, rusage disk I/O)
  (4) CPU Baseline (Per-frame work/submit/present CPU, M-instr/draw, P-core %, power & top threads)
"""
from __future__ import annotations
import argparse
import collections
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
from typing import Any

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / 'dm/tools'))
import gpuprof  # noqa: E402

GAME_ID = '0400486024DEC000'
DEFAULT_BUNDLE_ID = f'org.nxnative.{GAME_ID.lower()}'

CAP_RE = re.compile(r'\[phase0\] capability:\s*(.*)$')
PHASE_RE = re.compile(
    r'\[phase0\] phase (\S+) -> (\S+) at ([0-9.]+)s \(dt \+([0-9.]+)s, frames \+(\d+), ([^)]+)\):\s*(.*)$'
)
PREP_RE = re.compile(
    r'pipeline prepare: (\d+) lines \((\d+) shaders, (\d+) render pipelines, (\d+) compute pipelines\) '
    r'in ([0-9.]+) s on (\d+) workers.*bases (\d+) compiled, (\d+) from the archive[^;]*, (\d+) reused; (\d+) specializations'
)
SPEED_RE = re.compile(r'frame step: game time ([0-9.]+) s in ([0-9.]+) s \(([0-9.]+) of real time\)')
POWER_RE = re.compile(
    r'\[nvn\] power up to frame (\d+): CPU energy ([0-9.]+) W, ([0-9.]+) mJ per frame \(([0-9.]+) fps\); '
    r'CPU ([0-9.]+)% \(100 = one core\), ([0-9.]+)% of it on performance cores; '
    r'wakeups ([0-9.]+)/s \(out of platform idle ([0-9.]+)\); GPU ([0-9.]+) ms/s; thermal (-?\d+)'
)
KV_TOKEN_RE = re.compile(r'([A-Za-z0-9_]+)=("[^"]*"|\S+)')


def pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = (len(s) - 1) * (p / 100.0)
    lo = int(math.floor(idx))
    hi = min(len(s) - 1, lo + 1)
    return s[lo] + (s[hi] - s[lo]) * (idx - lo)


def med(vals: list[float]) -> float:
    return float(statistics.median(vals)) if vals else 0.0


def mean(vals: list[float]) -> float:
    return float(sum(vals) / len(vals)) if vals else 0.0


def parse_kv(text: str) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for k, raw in KV_TOKEN_RE.findall(text):
        v = raw[1:-1] if len(raw) >= 2 and raw.startswith('"') and raw.endswith('"') else raw
        if re.fullmatch(r'-?\d+', v):
            out[k] = int(v)
        elif re.fullmatch(r'-?\d+\.\d+', v):
            out[k] = float(v)
        else:
            out[k] = v
    return out


def union_intervals(iv: list[tuple[float, float]]) -> list[tuple[float, float]]:
    if not iv:
        return []
    s = sorted(iv)
    merged = [s[0]]
    for a, b in s[1:]:
        pa, pb = merged[-1]
        if a <= pb:
            merged[-1] = (pa, max(pb, b))
        else:
            merged.append((a, b))
    return merged


def sum_iv(iv: list[tuple[float, float]]) -> float:
    return sum(b - a for a, b in iv)


def intersect_sum(a: list[tuple[float, float]], b: list[tuple[float, float]]) -> float:
    i, j, tot = 0, 0, 0.0
    while i < len(a) and j < len(b):
        lo = max(a[i][0], b[j][0])
        hi = min(a[i][1], b[j][1])
        if hi > lo:
            tot += hi - lo
        if a[i][1] < b[j][1]:
            i += 1
        else:
            j += 1
    return tot


def parse_frames_tsv(path: Path) -> dict[int, dict[str, float]]:
    frames: dict[int, dict[str, float]] = {}
    if not path.is_file():
        return frames
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        if not line or line.startswith('#') or line.startswith('frame\t'):
            continue
        parts = line.split('\t')
        if len(parts) < 3 or not parts[1].startswith('@'):
            continue
        try:
            f = int(parts[0])
            v = float(parts[2])
        except ValueError:
            continue
        frames.setdefault(f, {})[parts[1]] = v
    return frames


def parse_tsv_table(path: Path) -> list[dict[str, Any]]:
    if not path.is_file():
        return []
    headers: list[str] | None = None
    rows: list[dict[str, Any]] = []
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        if not line or line.startswith('#'):
            continue
        cols = line.split('\t')
        if headers is None:
            headers = cols
            continue
        row: dict[str, Any] = {}
        for h, val in zip(headers, cols):
            if re.fullmatch(r'-?\d+', val):
                row[h] = int(val)
            elif re.fullmatch(r'-?\d+\.\d+', val):
                row[h] = float(val)
            else:
                row[h] = val
        rows.append(row)
    return rows


def parse_log(path: Path, t0: float, t1: float, frame_ts: dict[int, float]) -> dict[str, Any]:
    info: dict[str, Any] = {
        'capabilities': {},
        'phases': [],
        'prepare': {},
        'red_lines': [],
        'hygiene_warnings': [],
        'game_speed': [],
        'power': [],
        'ram_donor_log': [],
        'guest_file_log': [],
        'gpuprof_frames': [],
    }
    if not path.is_file():
        return info

    lines = path.read_text(encoding='utf-8', errors='replace').splitlines()
    gp_frames, _ = gpuprof.parse(lines)
    for fnum, encs in gp_frames.items():
        ft = frame_ts.get(fnum)
        if (ft is None or (t0 <= ft < t1)) and encs:
            info['gpuprof_frames'].append({
                'frame': fnum,
                'encoders': [{
                    'kind': e.kind,
                    'idx': e.idx,
                    'shape': gpuprof.shape_key(e),
                    'dur_us': e.us,
                    'start_us': e.start,
                    'end_us': e.start + e.us,
                    'draws': e.draws,
                    'load_kb': e.load_kb,
                    'store_kb': e.store_kb,
                } for e in encs],
            })

    for line in lines:
        if '[RED]' in line:
            info['red_lines'].append(line.strip())
        if 'measurement hygiene warning' in line:
            info['hygiene_warnings'].append(line.strip())
        if '[mem] ram donor:' in line:
            info['ram_donor_log'].append(line.strip())
        if '[mem] guest memory:' in line or '[mem] guest file:' in line:
            info['guest_file_log'].append(line.strip())

        m = CAP_RE.search(line)
        if m:
            info['capabilities'] = parse_kv(m.group(1))
            continue
        m = PHASE_RE.search(line)
        if m:
            info['phases'].append({
                'from': m.group(1),
                'to': m.group(2),
                't_s': float(m.group(3)),
                'dt_s': float(m.group(4)),
                'd_frames': int(m.group(5)),
                'detail': m.group(6),
                'metrics': parse_kv(m.group(7)),
            })
            continue
        m = PREP_RE.search(line)
        if m:
            info['prepare'] = {
                'lines': int(m.group(1)),
                'shaders': int(m.group(2)),
                'render_psos': int(m.group(3)),
                'compute_psos': int(m.group(4)),
                'wall_s': float(m.group(5)),
                'workers': int(m.group(6)),
                'compiled': int(m.group(7)),
                'arch_hits': int(m.group(8)),
                'reused': int(m.group(9)),
                'specializations': int(m.group(10)),
            }
            continue
        m = SPEED_RE.search(line)
        if m:
            info['game_speed'].append({
                'game_s': float(m.group(1)),
                'wall_s': float(m.group(2)),
                'ratio': float(m.group(3)),
            })
            continue
        m = POWER_RE.search(line)
        if m:
            fnum = int(m.group(1))
            ft = frame_ts.get(fnum)
            if ft is None or (t0 <= ft <= t1 + 10.0):
                info['power'].append({
                    'frame': fnum,
                    'watts': float(m.group(2)),
                    'mj_per_frame': float(m.group(3)),
                    'fps': float(m.group(4)),
                    'cpu_pct': float(m.group(5)),
                    'pcore_pct': float(m.group(6)),
                    'wakeups_s': float(m.group(7)),
                    'idle_wakeups_s': float(m.group(8)),
                'gpu_ms_s': float(m.group(9)),
                'thermal': int(m.group(10)),
            })
    return info


def summarize_gpuprof(gp_frames: list[dict[str, Any]]) -> dict[str, Any]:
    if not gp_frames:
        return {}
    unions, r_unions, c_unions, overlaps, spans, gaps = [], [], [], [], [], []
    shape_us: dict[str, list[float]] = collections.defaultdict(list)
    border_gaps: list[tuple[float, str]] = []

    for gpf in gp_frames:
        encs = gpf['encoders']
        r_iv = union_intervals([(e['start_us'], e['end_us']) for e in encs if e['kind'] == 'R'])
        c_iv = union_intervals([(e['start_us'], e['end_us']) for e in encs if e['kind'] == 'C'])
        all_iv = union_intervals(r_iv + c_iv)
        if not all_iv:
            continue
        u_ms = sum_iv(all_iv) / 1000.0
        r_ms = sum_iv(r_iv) / 1000.0
        c_ms = sum_iv(c_iv) / 1000.0
        ov_ms = intersect_sum(r_iv, c_iv) / 1000.0
        sp_ms = (all_iv[-1][1] - all_iv[0][0]) / 1000.0
        unions.append(u_ms)
        r_unions.append(r_ms)
        c_unions.append(c_ms)
        overlaps.append(ov_ms)
        spans.append(sp_ms)
        gaps.append(max(0.0, sp_ms - u_ms))

        by_shape: dict[str, float] = collections.defaultdict(float)
        for e in encs:
            by_shape[f"{e['kind']}:{e['shape']}"] += e['dur_us'] / 1000.0
        for sh, ms in by_shape.items():
            shape_us[sh].append(ms)

        ordered = sorted(encs, key=lambda x: x['start_us'])
        max_end = ordered[0]['end_us']
        prev_label = f"{ordered[0]['kind']}{ordered[0]['idx']}({ordered[0]['shape']})"
        for e in ordered[1:]:
            cur_label = f"{e['kind']}{e['idx']}({e['shape']})"
            if e['start_us'] - max_end > 500.0:
                border_gaps.append(((e['start_us'] - max_end) / 1000.0, f'{prev_label} -> {cur_label}'))
            if e['end_us'] > max_end:
                max_end = e['end_us']
                prev_label = cur_label

    n_frames = len(unions)
    top_shapes = sorted(
        ({'shape': k, 'mean_ms_per_sampled_frame': round(sum(v) / max(1, n_frames), 3)} for k, v in shape_us.items()),
        key=lambda x: x['mean_ms_per_sampled_frame'],
        reverse=True,
    )[:10]
    border_gaps.sort(key=lambda x: x[0], reverse=True)
    top_gaps = [{'gap_ms': round(g, 3), 'transition': tr} for g, tr in border_gaps[:5]]
    return {
        'sampled_frames': n_frames,
        'gpu_union_p50_ms': round(med(unions), 3),
        'gpu_union_p95_ms': round(pct(unions, 95), 3),
        'render_union_p50_ms': round(med(r_unions), 3),
        'compute_union_p50_ms': round(med(c_unions), 3),
        'rc_overlap_p50_ms': round(med(overlaps), 3),
        'timeline_span_p50_ms': round(med(spans), 3),
        'in_frame_idle_gap_p50_ms': round(med(gaps), 3),
        'top_pass_shapes': top_shapes,
        'top_idle_gaps_gt_500us': top_gaps,
    }


def slice_telemetry_phases(telem_rows: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    if not telem_rows:
        return {}
    by_phase: dict[str, list[dict[str, Any]]] = collections.defaultdict(list)
    for r in telem_rows:
        by_phase[str(r.get('phase', 'UNKNOWN'))].append(r)

    phases_order = ['P0_BOOT', 'P1_PREPARE', 'P2_TITLE', 'P3_LOAD_STREAM', 'P4_SETTLED_GAMEPLAY', 'P5_DONE']
    ordered_keys = [p for p in phases_order if p in by_phase] + [p for p in by_phase if p not in phases_order]
    out: dict[str, dict[str, Any]] = {}
    M = 1048576.0
    for idx, ph in enumerate(ordered_keys):
        rows = by_phase[ph]
        first = rows[0]
        last = by_phase[ordered_keys[idx + 1]][0] if idx + 1 < len(ordered_keys) else rows[-1]
        dt = max(0.0, float(last.get('t_s', 0.0)) - float(first.get('t_s', 0.0)))
        out[ph] = {
            'start_s': round(float(first.get('t_s', 0.0)), 3),
            'end_s': round(float(last.get('t_s', 0.0)), 3),
            'duration_s': round(dt, 3),
            'peak_footprint_mb': round(max(float(x.get('phys_footprint_mb', 0.0)) for x in rows), 1),
            'min_avail_mem_mb': round(min(float(x.get('avail_mem_mb', 0.0)) for x in rows), 1),
            'disk_read_mb': round(max(0.0, float(last.get('disk_read_bytes', 0)) - float(first.get('disk_read_bytes', 0))) / M, 2),
            'disk_write_mb': round(max(0.0, float(last.get('disk_write_bytes', 0)) - float(first.get('disk_write_bytes', 0))) / M, 2),
            'logical_write_mb': round(max(0.0, float(last.get('logical_write_bytes', 0)) - float(first.get('logical_write_bytes', 0))) / M, 2),
            'pageins': int(max(0, int(last.get('pageins', 0)) - int(first.get('pageins', 0)))),
            'romfs_calls': int(max(0, int(last.get('romfs_pread_calls', 0)) - int(first.get('romfs_pread_calls', 0)))),
            'romfs_mb': round(max(0.0, float(last.get('romfs_pread_bytes', 0)) - float(first.get('romfs_pread_bytes', 0))) / M, 2),
            'romfs_ms': round(max(0.0, float(last.get('romfs_pread_ms', 0.0)) - float(first.get('romfs_pread_ms', 0.0))), 2),
            'romfs_max_us': int(max(int(x.get('romfs_pread_max_us', 0)) for x in rows)),
            'romfs_sz_lt16k': int(max(0, int(last.get('romfs_sz_lt16k', 0)) - int(first.get('romfs_sz_lt16k', 0)))),
            'romfs_sz_16_256k': int(max(0, int(last.get('romfs_sz_16_256k', 0)) - int(first.get('romfs_sz_16_256k', 0)))),
            'romfs_sz_gt256k': int(max(0, int(last.get('romfs_sz_gt256k', 0)) - int(first.get('romfs_sz_gt256k', 0)))),
            'save_commits': int(max(0, int(last.get('save_commits', 0)) - int(first.get('save_commits', 0)))),
            'pso_compiled': int(max(0, int(last.get('pso_compiled', 0)) - int(first.get('pso_compiled', 0)))),
            'pso_arch_hit': int(max(0, int(last.get('pso_arch_hit', 0)) - int(first.get('pso_arch_hit', 0)))),
        }
    return out


def classify_bottleneck(gpu_span_p50: float, frame_p50: float, cpu_work_p50: float,
                        drawable_p95: float, pso_new: int, pageins_settled: int,
                        thermal_max: int) -> str:
    if thermal_max >= 2:
        return 'THERMAL_CAPPED (thermalState >= Serious)'
    if pso_new > 0:
        return f'PSO_COMPILE_HITCH ({pso_new} runtime PSOs compiled inside settled window)'
    if pageins_settled > 500 and frame_p50 > 18.0 and gpu_span_p50 < frame_p50 * 0.75:
        return f'IO_OR_GUEST_FILE_STALL ({pageins_settled} page-ins during settled window)'
    if frame_p50 > 0 and gpu_span_p50 >= 0.80 * frame_p50 and gpu_span_p50 >= 13.0:
        return 'GPU_BOUND (true GPU span consumes >=80% of frame interval)'
    if drawable_p95 > 6.0 and gpu_span_p50 < 12.0 and cpu_work_p50 < 12.0:
        return 'PRESENT_LINK_WAIT (neither GPU nor CPU saturated; waiting on drawable/display link)'
    if cpu_work_p50 > gpu_span_p50 and frame_p50 > 17.5:
        return 'CPU_BOUND (host/guest CPU frame work exceeds GPU span with GPU idle gaps)'
    return 'PACED_60FPS_HEADROOM (holding target budget cleanly with GPU & CPU headroom)'


def parse_atrc(atrc_path: Path | None) -> dict[str, Any]:
    if not atrc_path or not atrc_path.exists() or not shutil.which('metalperftrace'):
        return {}
    r = subprocess.run(['metalperftrace', 'overview', '--json', str(atrc_path)], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        return {'error': r.stderr.strip()[:400]}
    try:
        return json.loads(r.stdout)
    except ValueError:
        return {'raw': r.stdout[:1000]}


def parse_gputrace(gputrace_path: Path | None, gpu_state: str) -> dict[str, Any]:
    if not gputrace_path or not gputrace_path.exists() or not shutil.which('gpudebug'):
        return {}
    out: dict[str, Any] = {'trace': str(gputrace_path)}
    for label, cmd in (
        ('encoders', 'go performance/encoders'),
        ('shaders', 'go performance/shaders'),
        ('counters', 'go performance/timeline/counters'),
    ):
        full = ['gpudebug', '--oneshot', '--json', '-t', str(gputrace_path), '-c', 'profile load', '-c', cmd]
        r = subprocess.run(full, capture_output=True, text=True, timeout=90)
        if r.returncode == 0 and r.stdout.strip():
            try:
                out[label] = json.loads(r.stdout)
            except ValueError:
                out[label] = r.stdout[:800]
    if 'encoders' not in out and gpu_state:
        out['note'] = f'No embedded profile loaded; run `gpudebug -t {gputrace_path} -c "profile run --gpu-state {gpu_state} --embed"` with A18 Pro attached.'
    return out


def analyze_single_run(run_dir: Path, t0: float, t1: float) -> dict[str, Any]:
    frames_map = parse_frames_tsv(run_dir / 'frames.tsv')
    frame_ts = {f: d['@t_s'] for f, d in frames_map.items() if '@t_s' in d}
    log_info = parse_log(run_dir / 'log.txt', t0, t1, frame_ts)
    telem_rows = parse_tsv_table(run_dir / 'telemetry.tsv')
    mem_rows = parse_tsv_table(run_dir / 'memstat.tsv')
    thr_rows = parse_tsv_table(run_dir / 'thrcpu.tsv')

    load_t0 = next((float(p['t_s']) for p in log_info['phases'] if p.get('to') == 'P3_LOAD_STREAM'), 35.0)
    win_frames = [d for _, d in sorted(frames_map.items()) if '@t_s' in d and t0 <= d['@t_s'] < t1]
    load_frames = [d for _, d in sorted(frames_map.items()) if '@t_s' in d and load_t0 <= d['@t_s'] < t0]

    fr_ms = [d['@frame_ms'] for d in win_frames if '@frame_ms' in d]
    pres_raw = [d['@presented_ms'] for d in win_frames if '@presented_ms' in d]
    shown_ms = [v for v in pres_raw if v > 0]
    dropped = sum(1 for v in pres_raw if v < 0)
    gpu_sum = [d['@gpu_ms'] for d in win_frames if d.get('@gpu_ms', -1) >= 0]
    gpu_span = [d['@gpu_end_ms'] - d['@gpu_beg_ms'] for d in win_frames
                if '@gpu_end_ms' in d and '@gpu_beg_ms' in d and d['@gpu_end_ms'] >= d['@gpu_beg_ms']]
    if not gpu_span:
        gpu_span = gpu_sum

    link_late = [d['@pres_at_ms'] - d['@link_target_ms'] for d in win_frames
                 if '@pres_at_ms' in d and '@link_target_ms' in d]
    draw_wait = [d['@drawable_ms'] for d in win_frames if '@drawable_ms' in d]
    passes = [d['@passes'] for d in win_frames if '@passes' in d]
    draws = [d['@draws'] for d in win_frames if '@draws' in d]
    pso_new = int(sum(d.get('@pso_new', 0.0) for d in win_frames))
    lib_new = int(sum(d.get('@lib_new', 0.0) for d in win_frames))

    rt_load = [d['@rt_load_mb'] for d in win_frames if '@rt_load_mb' in d]
    rt_store = [d['@rt_store_mb'] for d in win_frames if '@rt_store_mb' in d]
    full_rw = [d['@pass_full_rw'] for d in win_frames if '@pass_full_rw' in d]
    udc_saved = [d['@unwritten_dc_mb'] for d in win_frames if '@unwritten_dc_mb' in d]
    up_ms = [d['@upload_ms'] for d in win_frames if '@upload_ms' in d]
    up_gpu_ms = [d['@upload_gpu_ms'] for d in win_frames if '@upload_gpu_ms' in d]
    faults = int(sum(d.get('@faults', 0.0) for d in win_frames))
    reuploads = int(sum(d.get('@reuploads', 0.0) for d in win_frames))

    work_ms = [d['@work_ms'] for d in win_frames if '@work_ms' in d]
    nvn_ms = [d['@nvn_ms'] for d in win_frames if '@nvn_ms' in d]
    sub_cpu = [d['@sub_cpu_ms'] for d in win_frames if '@sub_cpu_ms' in d]
    sub_wall = [d['@sub_wall_ms'] for d in win_frames if '@sub_wall_ms' in d]
    sub_instr = [d['@sub_instr'] for d in win_frames if '@sub_instr' in d]
    cpu_ms = [d['@cpu_ms'] for d in win_frames if d.get('@cpu_ms', -1) >= 0]
    proc_cpu = [d['@proc_cpu_ms'] for d in win_frames if '@proc_cpu_ms' in d]
    acq_wait = [d['@wait_ms'] for d in win_frames if '@wait_ms' in d]
    mp_ms = [d['@mprotect_ms'] for d in win_frames if '@mprotect_ms' in d]

    def fcol(name: str) -> list[float]:
        return [d[name] for d in win_frames if name in d]

    def fstat(name: str, scale: float = 1.0) -> dict[str, float]:
        vals = [v * scale for v in fcol(name)]
        return {
            'mean': round(mean(vals), 3),
            'p50': round(med(vals), 3),
            'p95': round(pct(vals, 95), 3),
        }

    has_m1_attr = any('@rep_wall_ms' in d for d in win_frames)
    rep_cpu_v = fcol('@rep_cpu_ms')
    rep_cyc_v = fcol('@rep_cyc')
    rep_ghz = (sum(rep_cyc_v) / (sum(rep_cpu_v) * 1e6)) if sum(rep_cpu_v) > 0 else 0.0
    attribution: dict[str, Any] = {
        'present': has_m1_attr,
        'work_ms': fstat('@work_ms'),
        'frame_ms': fstat('@frame_ms'),
        'sync_ms': fstat('@sync_ms'),
        'sync_main_ms': fstat('@sync_main_ms'),
        'sync_other_ms': fstat('@sync_other_ms'),
        'sync_enc_ms': fstat('@sync_enc_ms'),
        'sync_gpu_ms': fstat('@sync_gpu_ms'),
        'sync_wake_ms': fstat('@sync_wake_ms'),
        'sync_wake_n': fstat('@sync_wake_n'),
        'main_cpu_ms': fstat('@main_cpu_ms'),
        'main_yield_ms': fstat('@main_yield_ms'),
        'main_yields': fstat('@main_yields'),
        'main_lock_ms': fstat('@main_lock_ms'),
        'main_cond_ms': fstat('@main_cond_ms'),
        'main_addr_ms': fstat('@main_addr_ms'),
        'main_ev_ms': fstat('@main_ev_ms'),
        'main_sleep_ms': fstat('@main_sleep_ms'),
        'pres_cpu_ms': {'mean': round(mean(cpu_ms), 3), 'p50': round(med(cpu_ms), 3), 'p95': round(pct(cpu_ms, 95), 3)},
        'pres_hwait_ms': fstat('@pres_hwait_ms'),
        'sub_mu_guest_ms': fstat('@sub_mu_guest_ms'),
        'sub_mu_rep_ms': fstat('@sub_mu_rep_ms'),
        'flat_wall_ms': fstat('@flat_wall_ms'),
        'flat_cpu_ms': fstat('@flat_cpu_ms'),
        'flat_minstr': fstat('@flat_instr', 1e-6),
        'rep_wall_ms': fstat('@rep_wall_ms'),
        'rep_cpu_ms': fstat('@rep_cpu_ms'),
        'rep_sys_ms': fstat('@rep_sys_ms'),
        'rep_minstr': fstat('@rep_instr', 1e-6),
        'rep_mean_ghz': round(rep_ghz, 3),
        'rep_begin_ms': fstat('@rep_begin_ms'),
        'rep_ftpoll_ms': fstat('@rep_ftpoll_ms'),
        'rep_sdx_ms': fstat('@rep_sdx_ms'),
        'rep_exec_ms': fstat('@rep_exec_ms'),
        'rep_cmt_ms': fstat('@rep_cmt_ms'),
        'rep_pres_ms': fstat('@rep_pres_ms'),
        'rep_wait_ms': fstat('@rep_wait_ms'),
        'rep_begin_minstr': fstat('@rep_begin_ins', 1e-6),
        'rep_ftpoll_minstr': fstat('@rep_ftpoll_ins', 1e-6),
        'rep_sdx_minstr': fstat('@rep_sdx_ins', 1e-6),
        'rep_exec_minstr': fstat('@rep_exec_ins', 1e-6),
        'rep_cmt_minstr': fstat('@rep_cmt_ins', 1e-6),
        'nq_cmds': fstat('@nq_cmds'),
        'nq_waits': fstat('@nq_waits'),
        'nq_park_empty_ms': fstat('@nq_park_empty_ms'),
        'nq_park_ev_ms': fstat('@nq_park_ev_ms'),
        'nq_park_sync_ms': fstat('@nq_park_sync_ms'),
        'ex_other_ms': fstat('@ex_other_ms'),
        'ex_state_ms': fstat('@ex_state_ms'),
        'ex_denc_ms': fstat('@ex_denc_ms'),
        'ex_look_ms': fstat('@ex_look_ms'),
        'ex_rp_ms': fstat('@ex_rp_ms'),
        'ex_pso_ms': fstat('@ex_pso_ms'),
        'args_reuse_ms': fstat('@args_reuse_ms'),
        'args_patch_ms': fstat('@args_patch_ms'),
        'args_full_ms': fstat('@args_full_ms'),
        'args_texslow_ms': fstat('@args_texslow_ms'),
        'args_texslow_n': fstat('@args_texslow_n'),
        'args_enc_n': fstat('@args_enc'),
        'args_patch_n': fstat('@args_patch'),
        'args_reuse_n': fstat('@args_reuse'),
        'ex_disp_ms': fstat('@ex_disp_ms'),
        'ex_wait_ms': fstat('@ex_wait_ms'),
        'enc_wall_ms': fstat('@enc_wall_ms'),
        'enc_cpu_ms': fstat('@enc_cpu_ms'),
        'enc_minstr': fstat('@enc_instr', 1e-6),
        'enc_re_ms': fstat('@enc_re_ms'),
        'enc_bind_ms': fstat('@enc_bind_ms'),
        'enc_draw_ms': fstat('@enc_draw_ms'),
        'enc_cmt_ms': fstat('@enc_cmt_ms'),
        'enc_hold_ms': fstat('@enc_hold_ms'),
        'rx_cbs': fstat('@rx_cbs'),
        'rx_merged': fstat('@rx_merged'),
    }

    dur_s = sum(fr_ms) / 1000.0 if fr_ms else max(1e-6, t1 - t0)
    fps = len(fr_ms) / dur_s if fr_ms else 0.0
    p99_frame = pct(shown_ms or fr_ms, 99)
    low_1pct_fps = 1000.0 / p99_frame if p99_frame > 0 else 0.0
    over_budget = sum(1 for v in fr_ms if v > 25.0)

    win_telem = [r for r in telem_rows if t0 <= float(r.get('t_s', 0.0)) <= t1] or telem_rows
    phase_slices = slice_telemetry_phases(telem_rows)
    settled_io = phase_slices.get('P4_SETTLED_GAMEPLAY', {})

    fp_vals = [float(r.get('phys_footprint_mb', 0.0)) for r in win_telem]
    avail_vals = [float(r.get('avail_mem_mb', 0.0)) for r in telem_rows if 'avail_mem_mb' in r]
    metal_vals = [float(r.get('metal_alloc_mb', 0.0)) for r in win_telem]
    rec_ws = max([float(r.get('metal_rec_ws_mb', 0.0)) for r in telem_rows] + [float(log_info['capabilities'].get('rec_ws_mib', 0.0))])
    peak_fp = max([float(r.get('lifetime_peak_fp_mb', 0.0)) for r in telem_rows] + fp_vals + [0.0])
    gf_disk = max([float(r.get('gf_disk_mb', 0.0)) for r in telem_rows] + [0.0])
    gf_dirty = max([float(r.get('gf_dirty_mb', 0.0)) for r in telem_rows] + [0.0])
    gf_punched = max([float(r.get('gf_punched_mb', 0.0)) for r in telem_rows] + [0.0])
    gf_free_gb = min([float(r.get('gf_free_gb', 0.0)) for r in telem_rows if float(r.get('gf_free_gb', 0.0)) > 0] or [0.0])
    ios_swap_used = max([float(r.get('ios_swap_used_mb', 0.0)) for r in telem_rows] + [0.0])
    ios_swap_moved = max([float(r.get('ios_swap_moved_mb', 0.0)) for r in telem_rows] + [0.0])
    metal_swap_used = max([float(r.get('metal_swap_used_mb', 0.0)) for r in telem_rows] + [0.0])

    thermals = [int(r.get('thermal', 0)) for r in telem_rows] + [p['thermal'] for p in log_info['power']]
    thermal_max = max(thermals) if thermals else int(log_info['capabilities'].get('thermal', 0))

    vm_classes: dict[str, str] = {}
    if mem_rows:
        last_mem = mem_rows[-1]
        for cls in ('guest', 'gpu', 'malloc', 'code', 'stack', 'file', 'other', 'charged total', 'unattributed'):
            if cls in last_mem:
                vm_classes[cls] = str(last_mem[cls])

    thr_by_name: dict[str, list[float]] = collections.defaultdict(list)
    thr_samples = 0
    for r in thr_rows:
        sec = float(r.get('seconds', 0.0))
        if win_frames and not (t0 <= sec <= t1 + 5.0):
            continue
        nm = str(r.get('thread name', '-'))
        if nm == 'total':
            thr_samples += 1
        else:
            thr_by_name[nm].append(float(r.get('CPU%', 0.0)))
    top_threads = sorted(
        ({'thread': k, 'mean_cpu_pct': round(sum(v) / max(thr_samples, len(v), 1), 1), 'max_cpu_pct': round(max(v), 1)}
         for k, v in thr_by_name.items()),
        key=lambda x: x['mean_cpu_pct'],
        reverse=True,
    )[:8]

    shot_path = next((p for p in (run_dir / 'shot_130s.png', run_dir / 'shot_end.png') if p.is_file()), None)
    caps = log_info['capabilities']
    tainted_reasons = []
    if caps.get('capture', 0):
        tainted_reasons.append('capture_enabled')
    if caps.get('validation', 0):
        tainted_reasons.append('validation_enabled')
    if thermal_max >= 2:
        tainted_reasons.append(f'thermal_state_{thermal_max}')
    if caps.get('low_power', 0):
        tainted_reasons.append('low_power_mode')

    rt_total_mb_p50 = med([a + b for a, b in zip(rt_load, rt_store)]) if rt_load and rt_store else (med(rt_load) + med(rt_store))
    rt_gbps = (rt_total_mb_p50 * fps) / 1024.0
    mean_draws = mean(draws)
    mean_sub_instr = mean(sub_instr)

    load_fr = [d['@frame_ms'] for d in load_frames if '@frame_ms' in d]
    load_hitches = sum(1 for v in load_fr if v > 33.333)

    triage = classify_bottleneck(
        gpu_span_p50=med(gpu_span),
        frame_p50=med(fr_ms),
        cpu_work_p50=med(work_ms),
        drawable_p95=pct(draw_wait, 95),
        pso_new=pso_new,
        pageins_settled=int(settled_io.get('pageins', 0)),
        thermal_max=thermal_max,
    )

    return {
        'run_dir': str(run_dir),
        'meta_and_hygiene': {
            'verdict': 'TAINTED_HYGIENE' if tainted_reasons else 'CLEAN',
            'tainted_reasons': tainted_reasons,
            'capabilities': caps,
            'thermal_min': min(thermals) if thermals else 0,
            'thermal_max': thermal_max,
            'red_line_count': len(log_info['red_lines']),
            'red_lines_sample': log_info['red_lines'][:10],
            'game_speed_ratio': log_info['game_speed'][-1]['ratio'] if log_info['game_speed'] else None,
            'screenshot_verified': str(shot_path) if shot_path else None,
            'window_s': [t0, t1],
            'measured_frames': len(fr_ms),
        },
        '1_gpu': {
            'triage': triage,
            'fps': round(fps, 2),
            'low_1pct_fps': round(low_1pct_fps, 2),
            'frame_p50_ms': round(med(fr_ms), 3),
            'frame_p95_ms': round(pct(fr_ms, 95), 3),
            'frame_p99_ms': round(pct(fr_ms, 99), 3),
            'frame_max_ms': round(max(fr_ms) if fr_ms else 0.0, 3),
            'shown_p50_ms': round(med(shown_ms), 3),
            'shown_p95_ms': round(pct(shown_ms, 95), 3),
            'shown_p99_ms': round(pct(shown_ms, 99), 3),
            'shown_max_ms': round(max(shown_ms) if shown_ms else 0.0, 3),
            'dropped_frames': dropped,
            'over_1_5x_budget_frames': over_budget,
            'gpu_span_p50_ms': round(med(gpu_span), 3),
            'gpu_span_p95_ms': round(pct(gpu_span, 95), 3),
            'gpu_span_p99_ms': round(pct(gpu_span, 99), 3),
            'gpu_span_max_ms': round(max(gpu_span) if gpu_span else 0.0, 3),
            'gpu_cb_sum_p50_ms': round(med(gpu_sum), 3),
            'gpu_cb_sum_p95_ms': round(pct(gpu_sum, 95), 3),
            'drawable_wait_p50_ms': round(med(draw_wait), 3),
            'drawable_wait_p95_ms': round(pct(draw_wait, 95), 3),
            'link_lateness_p50_ms': round(med(link_late), 3),
            'link_lateness_p95_ms': round(pct(link_late, 95), 3),
            'passes_p50': round(med(passes), 1),
            'draws_p50': round(med(draws), 1),
            'pso_new_in_window': pso_new,
            'lib_new_in_window': lib_new,
            'gpuprof': summarize_gpuprof(log_info['gpuprof_frames']),
        },
        '2_memory': {
            'capacity': {
                'settled_footprint_p50_mb': round(med(fp_vals), 1),
                'settled_footprint_max_mb': round(max(fp_vals) if fp_vals else 0.0, 1),
                'lifetime_peak_footprint_mb': round(peak_fp, 1),
                'min_os_available_headroom_mb': round(min(avail_vals) if avail_vals else 0.0, 1),
                'metal_allocated_p50_mb': round(med(metal_vals), 1),
                'metal_recommended_max_ws_mb': round(rec_ws, 1),
                'metal_ws_ratio_pct': round((med(metal_vals) / rec_ws * 100.0) if rec_ws > 0 else 0.0, 1),
                'guest_file_disk_mb': round(gf_disk, 1),
                'guest_file_dirty_mb': round(gf_dirty, 1),
                'guest_file_punched_mb': round(gf_punched, 1),
                'guest_file_volume_free_gb': round(gf_free_gb, 2),
                'ios_swap_used_peak_mb': round(ios_swap_used, 1),
                'ios_swap_moved_total_mb': round(ios_swap_moved, 1),
                'metal_swap_buffers_peak_mb': round(metal_swap_used, 1),
                'vm_classes_virtual_resident_charged_mib': vm_classes,
            },
            'bandwidth': {
                'rt_load_p50_mb_per_frame': round(med(rt_load), 2),
                'rt_store_p50_mb_per_frame': round(med(rt_store), 2),
                'rt_total_p50_mb_per_frame': round(rt_total_mb_p50, 2),
                'rt_estimated_dram_gbps': round(rt_gbps, 2),
                'full_load_store_passes_p50': round(med(full_rw), 1),
                'unwritten_dontcare_saved_p50_mb': round(med(udc_saved), 2),
                'tex_upload_cpu_p95_ms': round(pct(up_ms, 95), 3),
                'tex_upload_gpu_p95_ms': round(pct(up_gpu_ms, 95), 3),
                'dirty_page_faults_in_window': faults,
                'tex_reuploads_in_window': reuploads,
            },
        },
        '3_load_times_and_io': {
            'prepare_summary': log_info['prepare'],
            'phase_transitions_log': log_info['phases'],
            'phase_io_slices': phase_slices,
            'load_stream_35_85s_hitches_gt_33ms': load_hitches,
            'load_stream_35_85s_max_frame_ms': round(max(load_fr) if load_fr else 0.0, 2),
        },
        '4_cpu': {
            'frame_work_p50_ms': round(med(work_ms), 3),
            'frame_work_p95_ms': round(pct(work_ms, 95), 3),
            'nvn_submit_present_p50_ms': round(med(nvn_ms), 3),
            'submit_thread_cpu_p50_ms': round(med(sub_cpu), 3),
            'submit_thread_wall_p50_ms': round(med(sub_wall), 3),
            'present_thread_cpu_p50_ms': round(med(cpu_ms), 3),
            'process_cpu_per_frame_p50_ms': round(med(proc_cpu), 3),
            'acquire_wait_p50_ms': round(med(acq_wait), 3),
            'mprotect_p95_ms': round(pct(mp_ms, 95), 3),
            'submit_minstr_per_frame': round(mean_sub_instr / 1e6, 3),
            'submit_instr_per_draw': round(mean_sub_instr / mean_draws, 1) if mean_draws > 0 else 0.0,
            'power_and_cores': {
                'cpu_watts_mean': round(mean([p['watts'] for p in log_info['power']]), 2),
                'mj_per_frame_mean': round(mean([p['mj_per_frame'] for p in log_info['power']]), 2),
                'cpu_pct_mean': round(mean([p['cpu_pct'] for p in log_info['power']]), 1),
                'pcore_share_pct_mean': round(mean([p['pcore_pct'] for p in log_info['power']]), 1),
                'wakeups_per_s_mean': round(mean([p['wakeups_s'] for p in log_info['power']]), 1),
            },
            'top_threads': top_threads,
            'attribution': attribution,
        },
    }


def aggregate_runs(runs: list[dict[str, Any]], warmup: dict[str, Any] | None,
                   atrc: dict[str, Any], gputrace: dict[str, Any]) -> dict[str, Any]:
    primary = runs[0]
    if len(runs) == 1:
        agg = dict(primary)
    else:
        agg = json.loads(json.dumps(primary))
        for sec, keys in (
            ('1_gpu', ('fps', 'low_1pct_fps', 'frame_p50_ms', 'frame_p95_ms', 'frame_p99_ms',
                       'shown_p50_ms', 'shown_p95_ms', 'shown_p99_ms',
                       'gpu_span_p50_ms', 'gpu_span_p95_ms', 'gpu_span_p99_ms', 'gpu_cb_sum_p50_ms',
                       'drawable_wait_p50_ms', 'drawable_wait_p95_ms', 'passes_p50', 'draws_p50')),
            ('4_cpu', ('frame_work_p50_ms', 'frame_work_p95_ms', 'submit_thread_cpu_p50_ms',
                       'present_thread_cpu_p50_ms', 'process_cpu_per_frame_p50_ms', 'submit_minstr_per_frame')),
        ):
            for k in keys:
                agg[sec][k] = round(med([float(r[sec][k]) for r in runs]), 3)
        for sub, keys in (
            ('capacity', ('settled_footprint_p50_mb', 'lifetime_peak_footprint_mb', 'min_os_available_headroom_mb',
                          'metal_allocated_p50_mb', 'guest_file_disk_mb', 'guest_file_dirty_mb')),
            ('bandwidth', ('rt_load_p50_mb_per_frame', 'rt_store_p50_mb_per_frame', 'rt_total_p50_mb_per_frame',
                           'rt_estimated_dram_gbps', 'unwritten_dontcare_saved_p50_mb')),
        ):
            for k in keys:
                agg['2_memory'][sub][k] = round(med([float(r['2_memory'][sub][k]) for r in runs]), 2)
    agg['run_count'] = len(runs)
    agg['individual_runs'] = [r['run_dir'] for r in runs]
    if warmup:
        agg['3_load_times_and_io']['cold_warmup_prepare'] = warmup['3_load_times_and_io'].get('prepare_summary', {})
        agg['3_load_times_and_io']['cold_warmup_phases'] = warmup['3_load_times_and_io'].get('phase_io_slices', {})
    if atrc:
        agg['1_gpu']['metalperftrace_atrc'] = atrc
    if gputrace:
        agg['1_gpu']['apple9_gputrace'] = gputrace
    return agg


def render_markdown(data: dict[str, Any]) -> str:
    mh = data['meta_and_hygiene']
    caps = mh.get('capabilities', {})
    g = data['1_gpu']
    mc = data['2_memory']['capacity']
    mb = data['2_memory']['bandwidth']
    ld = data['3_load_times_and_io']
    c = data['4_cpu']
    pw = c['power_and_cores']

    lines = [
        f'# Hero Of Time (`{GAME_ID}`) — Phase 0 All-Metrics Baseline Report',
        '',
        '## 0. Measurement Hygiene & Physical A18 Pro Envelope',
        f'- **Hygiene Verdict**: **{mh["verdict"]}**' + (f' (`{", ".join(mh["tainted_reasons"])}`)' if mh['tainted_reasons'] else ''),
        f'- **Runs Aggregated**: `{data.get("run_count", 1)}` | **Settled Window**: `{mh["window_s"][0]}..{mh["window_s"][1]}s` (`{mh["measured_frames"]}` frames)',
        f'- **Device & OS**: `{caps.get("machine", "?")}` (`{caps.get("model", "?")}`) | iOS `{caps.get("os", "?")}` (`{caps.get("build", "?")}`) | RAM `{caps.get("ram_mib", "?")} MiB` | Screen `{caps.get("screen", "?")}`',
        f'- **GPU & Apple9 Features**: `{caps.get("gpu", "?")}` (`{caps.get("arch", "?")}`) | `Apple9={caps.get("apple9", "?")}` | `Metal4={caps.get("metal4", "?")}` | `BC={caps.get("bc", "?")}` | `RT={caps.get("rt", "?")}` | `Metal4FX(S/T/I)={caps.get("m4fx_spatial", "?")}/{caps.get("m4fx_temporal", "?")}/{caps.get("m4fx_interp", "?")}` | `PSO4={caps.get("pso4", "?")}`',
        f'- **Thermal & Pacing Sanity**: Thermal `{mh["thermal_min"]} -> {mh["thermal_max"]}` | Low Power `{caps.get("low_power", 0)}` | Game Speed `{mh["game_speed_ratio"] or "n/a"}` | `[RED]` lines `{mh["red_line_count"]}` | Screenshot `{mh["screenshot_verified"] or "none"}`',
        '',
        '---',
        '',
        '## 1. GPU Baseline *(Priority 1)*',
        f'- **Primary Triage**: **{g["triage"]}**',
        '',
        '| Metric | Value | Notes |',
        '|---|---:|---|',
        f'| **Mean FPS / 1% Low FPS** | **{g["fps"]:.2f}** / **{g["low_1pct_fps"]:.2f}** | Target 60.00 FPS (`16.667 ms` budget) |',
        f'| **True GPU Span (`@gpu_end - @gpu_beg`) p50 / p95 / p99 / max** | **{g["gpu_span_p50_ms"]:.3f}** / **{g["gpu_span_p95_ms"]:.3f}** / **{g["gpu_span_p99_ms"]:.3f}** / **{g["gpu_span_max_ms"]:.3f} ms** | Non-overlapping wall GPU active span |',
        f'| **Command-Buffer Sum (`@gpu_ms`) p50 / p95** | `{g["gpu_cb_sum_p50_ms"]:.3f}` / `{g["gpu_cb_sum_p95_ms"]:.3f} ms` | Summed across CBs (includes overlap) |',
        f'| **Frame Interval (`@frame_ms`) p50 / p95 / p99 / max** | `{g["frame_p50_ms"]:.3f}` / `{g["frame_p95_ms"]:.3f}` / `{g["frame_p99_ms"]:.3f}` / `{g["frame_max_ms"]:.3f} ms` | `>1.5x` budget frames: `{g["over_1_5x_budget_frames"]}` |',
        f'| **On-Screen (`@presented_ms`) p50 / p95 / p99 / dropped** | `{g["shown_p50_ms"]:.3f}` / `{g["shown_p95_ms"]:.3f}` / `{g["shown_p99_ms"]:.3f} ms` / `{g["dropped_frames"]}` | Display-link lateness p50/p95: `{g["link_lateness_p50_ms"]:.2f}` / `{g["link_lateness_p95_ms"]:.2f} ms` |',
        f'| **Drawable Wait (`@drawable_ms`) p50 / p95** | `{g["drawable_wait_p50_ms"]:.3f}` / `{g["drawable_wait_p95_ms"]:.3f} ms` | Passes/frame: `{g["passes_p50"]:.1f}`, Draws/frame: `{g["draws_p50"]:.1f}` |',
        f'| **In-Window Runtime Compiles (`@pso_new` / `@lib_new`)** | `{g["pso_new_in_window"]}` / `{g["lib_new_in_window"]}` | Must be `0` for hitch-free steady state |',
    ]
    gp = g.get('gpuprof') or {}
    if gp:
        lines += [
            '',
            f'### Sampled Encoder Timeline (`[gpuprof]`, {gp["sampled_frames"]} frames)',
            f'- **GPU Union Busy p50 / p95**: `{gp["gpu_union_p50_ms"]:.3f}` / `{gp["gpu_union_p95_ms"]:.3f} ms` '
            f'(Render `{gp["render_union_p50_ms"]:.3f} ms`, Compute `{gp["compute_union_p50_ms"]:.3f} ms`, R∩C Overlap `{gp["rc_overlap_p50_ms"]:.3f} ms`, In-Frame Idle Gap `{gp["in_frame_idle_gap_p50_ms"]:.3f} ms`)',
        ]
        if gp.get('top_pass_shapes'):
            lines += ['', '| Top Pass Shape | Mean GPU ms / frame |', '|---|---:|']
            for s in gp['top_pass_shapes']:
                lines.append(f'| `{s["shape"]}` | `{s["mean_ms_per_sampled_frame"]:.3f}` |')
        if gp.get('top_idle_gaps_gt_500us'):
            lines += ['', '| Top In-Frame Idle Gap (>0.5 ms) | Bordering Encoders |', '|---:|---|']
            for x in gp['top_idle_gaps_gt_500us']:
                lines.append(f'| `{x["gap_ms"]:.3f} ms` | `{x["transition"]}` |')

    lines += [
        '',
        '---',
        '',
        '## 2. Memory Baseline — Capacity & Bandwidth *(Priority 2)*',
        '',
        '### 2A. Unified Memory Capacity & Jetsam Headroom',
        '| Metric | Value | Notes |',
        '|---|---:|---|',
        f'| **App Settled / Lifetime Peak `phys_footprint`** | **{mc["settled_footprint_p50_mb"]:.1f}** / **{mc["lifetime_peak_footprint_mb"]:.1f} MiB** | Charged to `DmIOS` process |',
        f'| **Minimum `os_proc_available_memory` Headroom** | **{mc["min_os_available_headroom_mb"]:.1f} MiB** | Remaining budget before iOS Jetsam kill |',
        f'| **Metal `currentAllocatedSize` / `recommendedMaxWorkingSetSize`** | `{mc["metal_allocated_p50_mb"]:.1f}` / `{mc["metal_recommended_max_ws_mb"]:.1f} MiB` | Working-set ratio: **{mc["metal_ws_ratio_pct"]:.1f}%** |',
        f'| **iOS File-Backed Swap (CPU Used / Moved / Metal Buf Swap)** | **{mc.get("ios_swap_used_peak_mb", 0.0):.1f}** / `{mc.get("ios_swap_moved_total_mb", 0.0):.1f}` / **{mc.get("metal_swap_buffers_peak_mb", 0.0):.1f} MiB** | Dynamic watermark CPU swap (`DM_IOS_SWAP`) + Metal buffer file swap (`DM_METAL_SWAP`) |',
        f'| **`DM_GUEST_FILE` Disk / Dirty / Punched / Free** | `{mc["guest_file_disk_mb"]:.1f}` / `{mc["guest_file_dirty_mb"]:.1f}` / `{mc["guest_file_punched_mb"]:.1f} MiB` | Free APFS volume space: `{mc["guest_file_volume_free_gb"]:.2f} GiB` |',
    ]
    if mc.get('vm_classes_virtual_resident_charged_mib'):
        vm_str = ', '.join(f'`{k}={v}`' for k, v in mc['vm_classes_virtual_resident_charged_mib'].items())
        lines.append(f'- **Deduplicated VM Classes (`virtual/resident/charged` MiB)**: {vm_str}')

    lines += [
        '',
        '### 2B. TBDR Render-Target & Upload Bandwidth',
        '| Metric | Value | Notes |',
        '|---|---:|---|',
        f'| **Attachment Load / Store / Total per Frame (p50)** | `{mb["rt_load_p50_mb_per_frame"]:.2f}` / `{mb["rt_store_p50_mb_per_frame"]:.2f}` / **{mb["rt_total_p50_mb_per_frame"]:.2f} MiB** | Est. RT DRAM traffic: **{mb["rt_estimated_dram_gbps"]:.2f} GB/s** |',
        f'| **Full Load+Store Passes / Unwritten `DontCare` Saved** | `{mb["full_load_store_passes_p50"]:.1f}` passes / `{mb["unwritten_dontcare_saved_p50_mb"]:.2f} MiB` | Per-frame TBDR tile-to-DRAM churn indicator |',
        f'| **Texture Upload CPU / GPU p95 (`@upload_ms`)** | `{mb["tex_upload_cpu_p95_ms"]:.3f}` / `{mb["tex_upload_gpu_p95_ms"]:.3f} ms` | Window dirty faults: `{mb["dirty_page_faults_in_window"]}`, re-uploads: `{mb["tex_reuploads_in_window"]}` |',
        '',
        '---',
        '',
        '## 3. Load-Times & Storage / RomFS I/O Baseline *(Priority 3)*',
    ]
    prep = ld.get('prepare_summary') or {}
    if prep:
        lines.append(
            f'- **Startup Pipeline Prepare**: `{prep["wall_s"]:.2f} s` on `{prep["workers"]}` workers '
            f'(`{prep["lines"]}` lines: `{prep["compiled"]}` bases compiled, `{prep["arch_hits"]}` archive hits, '
            f'`{prep["reused"]}` reused, `{prep["specializations"]}` specializations)'
        )
    lines.append(
        f'- **Save-Load & Streaming Window (`35..85s`)**: `{ld["load_stream_35_85s_hitches_gt_33ms"]}` hitch frames `>33.3 ms` '
        f'(max frame `{ld["load_stream_35_85s_max_frame_ms"]:.1f} ms`)'
    )
    if ld.get('phase_io_slices'):
        lines += [
            '',
            '| Phase | Duration (s) | Disk Read (MiB) | Disk Write (MiB) | Logical Write (MiB) | Page-ins | RomFS `pread` (MiB / calls / ms) | Read Buckets (`<16K / 16-256K / >256K`) | PSOs (+comp / +hit) |',
            '|---|---:|---:|---:|---:|---:|---:|---:|---:|',
        ]
        for ph, s in ld['phase_io_slices'].items():
            lines.append(
                f'| `{ph}` | `{s["duration_s"]:.2f}` | `{s["disk_read_mb"]:.1f}` | `{s["disk_write_mb"]:.1f}` | '
                f'`{s["logical_write_mb"]:.1f}` | `{s["pageins"]}` | '
                f'`{s["romfs_mb"]:.1f}` / `{s["romfs_calls"]}` / `{s["romfs_ms"]:.1f}` | '
                f'`{s["romfs_sz_lt16k"]}/{s["romfs_sz_16_256k"]}/{s["romfs_sz_gt256k"]}` | '
                f'`+{s["pso_compiled"]} / +{s["pso_arch_hit"]}` |'
            )

    lines += [
        '',
        '---',
        '',
        '## 4. CPU Baseline *(Priority 4)*',
        '| Metric | Value | Notes |',
        '|---|---:|---|',
        f'| **Guest+Host Frame Work (`@work_ms`) p50 / p95** | **{c["frame_work_p50_ms"]:.3f}** / **{c["frame_work_p95_ms"]:.3f} ms** | NVN submit+present p50: `{c["nvn_submit_present_p50_ms"]:.3f} ms` |',
        f'| **Submit Thread CPU / Wall (`@sub_cpu_ms` / `@sub_wall_ms`)** | `{c["submit_thread_cpu_p50_ms"]:.3f}` / `{c["submit_thread_wall_p50_ms"]:.3f} ms` | `{c["submit_minstr_per_frame"]:.3f} M-instr/frame` (`{c["submit_instr_per_draw"]:.0f}` instr/draw) |',
        f'| **Present Thread CPU / All-Threads CPU per Frame** | `{c["present_thread_cpu_p50_ms"]:.3f}` / `{c["process_cpu_per_frame_p50_ms"]:.3f} ms` | Acquire wait p50: `{c["acquire_wait_p50_ms"]:.3f} ms`, `mprotect` p95: `{c["mprotect_p95_ms"]:.3f} ms` |',
        f'| **Process CPU% / P-Core Share / CPU Power** | `{pw["cpu_pct_mean"]:.1f}%` / **{pw["pcore_share_pct_mean"]:.1f}% P-core** / `{pw["cpu_watts_mean"]:.2f} W` | `{pw["mj_per_frame_mean"]:.2f} mJ/frame`, `{pw["wakeups_per_s_mean"]:.0f}` wakeups/s |',
    ]
    if c.get('top_threads'):
        lines += ['', '| Top Thread (`thrcpu.tsv`) | Mean CPU% | Max CPU% |', '|---|---:|---:|']
        for t in c['top_threads']:
            lines.append(f'| `{t["thread"]}` | `{t["mean_cpu_pct"]:.1f}%` | `{t["max_cpu_pct"]:.1f}%` |')
    att = c.get('attribution') or {}
    if att.get('present'):
        lines += [
            '',
            '### 4A. Fine-Grained Frame-Work, Replay & Wait Attribution (`P4` Settled)',
            '| Thread / Stage | Mean (ms) | p50 (ms) | p95 (ms) | Notes / Instructions |',
            '|---|---:|---:|---:|---|',
            f'| **Guest `0x1001 main thread` CPU** | `{att["main_cpu_ms"]["mean"]:.3f}` | `{att["main_cpu_ms"]["p50"]:.3f}` | `{att["main_cpu_ms"]["p95"]:.3f}` | Yields: `{att["main_yields"]["mean"]:.1f}/frame` (`{att["main_yield_ms"]["mean"]:.3f} ms`) |',
            f'| **Guest `0x1001` Horizon Waits (`lock/cond/addr/ev/sleep`)** | `{att["main_lock_ms"]["mean"] + att["main_cond_ms"]["mean"] + att["main_addr_ms"]["mean"] + att["main_ev_ms"]["mean"] + att["main_sleep_ms"]["mean"]:.3f}` | `-` | `-` | `lock={att["main_lock_ms"]["mean"]:.2f}`, `cond={att["main_cond_ms"]["mean"]:.2f}`, `addr={att["main_addr_ms"]["mean"]:.2f}`, `ev={att["main_ev_ms"]["mean"]:.2f}`, `sleep={att["main_sleep_ms"]["mean"]:.2f} ms` |',
            f'| **NVN `SyncWait` (`@sync_ms`: `enc` + `gpu`)** | **{att["sync_ms"]["mean"]:.3f}** | **{att["sync_ms"]["p50"]:.3f}** | `{att["sync_ms"]["p95"]:.3f}` | `main={att["sync_main_ms"]["mean"]:.2f}` / `other={att["sync_other_ms"]["mean"]:.2f} ms`; `enc_wait={att["sync_enc_ms"]["mean"]:.2f}` + `gpu_wait={att["sync_gpu_ms"]["mean"]:.2f} ms` (wake `{att["sync_wake_ms"]["mean"]:.3f} ms`, `{att["sync_wake_n"]["mean"]:.1f}x`) |',
            f'| **Guest `Presentation` CPU / Horizon Wait / `g_sub_mu` Wait** | `{att["pres_cpu_ms"]["mean"]:.3f}` | `{att["pres_cpu_ms"]["p50"]:.3f}` | `{att["pres_cpu_ms"]["p95"]:.3f}` | Horizon wait `{att["pres_hwait_ms"]["mean"]:.2f} ms`; `g_sub_mu` wait `{att["sub_mu_guest_ms"]["mean"]:.2f} ms`; `nq_flatten` `{att["flat_cpu_ms"]["mean"]:.2f} ms` (`{att["flat_minstr"]["mean"]:.2f} M-ins`) |',
            f'| **`NVN queue replay` Total (`@rep_cpu_ms` / `@rep_wall_ms`)** | **{att["rep_cpu_ms"]["mean"]:.3f}** / **{att["rep_wall_ms"]["mean"]:.3f}** | `{att["rep_cpu_ms"]["p50"]:.3f}` / `{att["rep_wall_ms"]["p50"]:.3f}` | `{att["rep_cpu_ms"]["p95"]:.3f}` / `{att["rep_wall_ms"]["p95"]:.3f}` | `{att["rep_minstr"]["mean"]:.2f} M-ins/frame` @ `{att["rep_mean_ghz"]:.2f} GHz`, kernel `{att["rep_sys_ms"]["mean"]:.2f} ms`, `g_sub_mu` `{att["sub_mu_rep_ms"]["mean"]:.2f} ms`, host waits `{att["rep_wait_ms"]["mean"]:.2f} ms` |',
            f'| ↳ `mtl_sub_begin` + `nvn_ft_poll` + `mtl_sub_index` | `{att["rep_begin_ms"]["mean"] + att["rep_ftpoll_ms"]["mean"] + att["rep_sdx_ms"]["mean"]:.3f}` | `-` | `-` | `begin={att["rep_begin_ms"]["mean"]:.2f} ms` (`{att["rep_begin_minstr"]["mean"]:.2f}M`), `ft_poll={att["rep_ftpoll_ms"]["mean"]:.2f} ms` (`{att["rep_ftpoll_minstr"]["mean"]:.2f}M`), `sdx={att["rep_sdx_ms"]["mean"]:.2f} ms` (`{att["rep_sdx_minstr"]["mean"]:.2f}M`) |',
            f'| ↳ `mtl_exec` Total (`@rep_exec_ms`) | **{att["rep_exec_ms"]["mean"]:.3f}** | `{att["rep_exec_ms"]["p50"]:.3f}` | `{att["rep_exec_ms"]["p95"]:.3f}` | `{att["rep_exec_minstr"]["mean"]:.2f} M-ins/frame` across `{att["nq_cmds"]["mean"]:.1f}` `NQ_COMMANDS` (`{att["nq_waits"]["mean"]:.1f}` queue waits) |',
            f'| &nbsp;&nbsp;• `encode_args` (`full` + `tex_slow` + `patch` + `reuse`) | **{att["args_full_ms"]["mean"] + att["args_texslow_ms"]["mean"] + att["args_patch_ms"]["mean"] + att["args_reuse_ms"]["mean"]:.3f}** | `-` | `-` | `full={att["args_full_ms"]["mean"]:.2f}` (`{att["args_enc_n"]["mean"]:.0f}`), `tex_slow={att["args_texslow_ms"]["mean"]:.2f}` (`{att["args_texslow_n"]["mean"]:.0f}`), `patch={att["args_patch_ms"]["mean"]:.2f}` (`{att["args_patch_n"]["mean"]:.0f}`), `reuse={att["args_reuse_ms"]["mean"]:.2f} ms` (`{att["args_reuse_n"]["mean"]:.0f}`) |',
            f'| &nbsp;&nbsp;• `draw` body / `rp_begin+end` / `pso+dss` / `lookahead` | `{att["ex_denc_ms"]["mean"] + att["ex_rp_ms"]["mean"] + att["ex_pso_ms"]["mean"] + att["ex_look_ms"]["mean"]:.3f}` | `-` | `-` | `draw_body={att["ex_denc_ms"]["mean"]:.2f}`, `rp={att["ex_rp_ms"]["mean"]:.2f}`, `pso={att["ex_pso_ms"]["mean"]:.2f}`, `look={att["ex_look_ms"]["mean"]:.2f} ms` |',
            f'| &nbsp;&nbsp;• `state_op` / `dispatch+copy` / `other` / `exec_wait` | `{att["ex_state_ms"]["mean"] + att["ex_disp_ms"]["mean"] + att["ex_other_ms"]["mean"] + att["ex_wait_ms"]["mean"]:.3f}` | `-` | `-` | `state={att["ex_state_ms"]["mean"]:.2f}`, `disp/copy={att["ex_disp_ms"]["mean"]:.2f}`, `loop={att["ex_other_ms"]["mean"]:.2f}`, `wait={att["ex_wait_ms"]["mean"]:.2f} ms` |',
            f'| ↳ `mtl_sub_commit` + `NQ_PRESENT` | `{att["rep_cmt_ms"]["mean"] + att["rep_pres_ms"]["mean"]:.3f}` | `-` | `-` | `commit={att["rep_cmt_ms"]["mean"]:.2f} ms` (`{att["rep_cmt_minstr"]["mean"]:.2f}M`), `present={att["rep_pres_ms"]["mean"]:.2f} ms` |',
            f'| **`NVN queue replay` Parked (`empty / event / sync`)** | `{att["nq_park_empty_ms"]["mean"] + att["nq_park_ev_ms"]["mean"] + att["nq_park_sync_ms"]["mean"]:.3f}` | `-` | `-` | `no_work={att["nq_park_empty_ms"]["mean"]:.2f}`, `event={att["nq_park_ev_ms"]["mean"]:.2f}`, `sync={att["nq_park_sync_ms"]["mean"]:.2f} ms` |',
            f'| **`dm-encode` (`@enc_cpu_ms` / `@enc_wall_ms`)** | **{att["enc_cpu_ms"]["mean"]:.3f}** / **{att["enc_wall_ms"]["mean"]:.3f}** | `{att["enc_cpu_ms"]["p50"]:.3f}` / `{att["enc_wall_ms"]["p50"]:.3f}` | `{att["enc_cpu_ms"]["p95"]:.3f}` / `{att["enc_wall_ms"]["p95"]:.3f}` | `{att["enc_minstr"]["mean"]:.2f} M-ins/frame`; `re={att["enc_re_ms"]["mean"]:.2f}`, `bind={att["enc_bind_ms"]["mean"]:.2f}`, `draw={att["enc_draw_ms"]["mean"]:.2f}`, `cmt={att["enc_cmt_ms"]["mean"]:.2f}`, `hold={att["enc_hold_ms"]["mean"]:.2f} ms` (`{att["rx_cbs"]["mean"]:.1f}` CBs, `{att["rx_merged"]["mean"]:.1f}` merged) |',
        ]
    return '\n'.join(lines) + '\n'


def afc_cmd(udid: str, bundle_id: str, *args: str) -> subprocess.CompletedProcess[str]:
    if not shutil.which('afcclient'):
        sys.exit('[RED] oot_baseline: afcclient not found (install via `brew install libimobiledevice`)')
    return subprocess.run(['afcclient', '-u', udid, '--container', bundle_id, '--', *args],
                          capture_output=True, text=True)


def afc_type(udid: str, bundle_id: str, remote: str) -> str:
    r = afc_cmd(udid, bundle_id, 'info', remote)
    m = re.search(r'"st_ifmt":\s*"([A-Z_]+)"', r.stdout)
    return m.group(1) if m else ''


def afc_size(udid: str, bundle_id: str, remote: str) -> int:
    r = afc_cmd(udid, bundle_id, 'info', remote)
    m = re.search(r'"st_size":\s*(\d+)', r.stdout)
    return int(m.group(1)) if m else -1


def cmd_seed_device(args: argparse.Namespace) -> int:
    from build_oot_ipa import render_env_preset
    if not args.build_dir:
        sys.exit('[RED] oot_baseline: pass --build-dir or set DM_OOT_BUILD')
    build_dir = args.build_dir.resolve()
    if afc_type(args.udid, args.bundle_id, '/Documents') != 'S_IFDIR':
        sys.exit(f'[RED] oot_baseline: cannot open /Documents of {args.bundle_id} on UDID {args.udid} over USB AFC')

    romfs_local = build_dir / 'extract/v131072/RomFS.img'
    if romfs_local.is_file():
        want_sz = romfs_local.stat().st_size
        got_sz = max(afc_size(args.udid, args.bundle_id, '/Documents/romfs.img'),
                     afc_size(args.udid, args.bundle_id, '/Documents/RomFS.img'))
        if got_sz != want_sz:
            print(f'[RED] Warning: Documents/romfs.img on device is {got_sz} bytes (expected {want_sz}).')
            print(f'      Push RomFS first: bash "{REPO / "scripts/push_romfs.sh"}" {args.udid} {args.bundle_id} "{romfs_local}"')

    save_src = (args.save or (build_dir / 'run/save')).resolve()
    if save_src.is_dir():
        afc_cmd(args.udid, args.bundle_id, 'rm', '-rf', '/Documents/save')
        afc_cmd(args.udid, args.bundle_id, 'rm', '-rf', '/Documents/save.work')
        afc_cmd(args.udid, args.bundle_id, 'put', '-r', '-f', str(save_src), '/Documents/save')
        print(f'[oot_baseline] seeded clean reference save from {save_src} -> /Documents/save')

    for stale in ('frames.tsv', 'telemetry.tsv', 'memstat.tsv', 'thrcpu.tsv', 'shot_130s.png', 'shot_end.png'):
        afc_cmd(args.udid, args.bundle_id, 'rm', f'/Documents/{stale}')

    env_txt = render_env_preset(args.preset)
    tmp_env = build_dir / 'ipa' / f'.stage_env_{args.preset}.txt'
    tmp_env.parent.mkdir(parents=True, exist_ok=True)
    tmp_env.write_text(env_txt, encoding='utf-8')
    afc_cmd(args.udid, args.bundle_id, 'put', '-f', str(tmp_env), '/Documents/env.txt')
    tmp_env.unlink(missing_ok=True)
    print(f'[oot_baseline] uploaded /Documents/env.txt (preset={args.preset})')
    return 0


def cmd_pull(args: argparse.Namespace) -> int:
    out_dir = args.out.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    if afc_type(args.udid, args.bundle_id, '/Documents') != 'S_IFDIR':
        sys.exit(f'[RED] oot_baseline: cannot open /Documents of {args.bundle_id} on UDID {args.udid}')
    pulled = []
    for name in ('log.txt', 'log.prev.txt', 'frames.tsv', 'telemetry.tsv', 'memstat.tsv',
                 'thrcpu.tsv', 'shot_130s.png', 'pso_user.tsv'):
        if afc_type(args.udid, args.bundle_id, f'/Documents/{name}') == 'S_IFREG':
            dst = out_dir / name
            afc_cmd(args.udid, args.bundle_id, 'get', f'/Documents/{name}', str(dst))
            if dst.is_file():
                pulled.append(name)
    if args.with_captures and afc_type(args.udid, args.bundle_id, '/Documents/gpu_captures') == 'S_IFDIR':
        cap_out = out_dir / 'gpu_captures'
        cap_out.mkdir(exist_ok=True)
        afc_cmd(args.udid, args.bundle_id, 'get', '-r', '/Documents/gpu_captures', str(cap_out))
        pulled.append('gpu_captures/')
    if not pulled:
        sys.exit(f'[RED] oot_baseline: no diagnostic artifacts found in /Documents of {args.bundle_id}')
    print(f'[oot_baseline] pulled {", ".join(pulled)} -> {out_dir}')
    return 0


def cmd_analyze(args: argparse.Namespace) -> int:
    w_parts = [float(x) for x in args.window.split(',')]
    if len(w_parts) != 2 or w_parts[1] <= w_parts[0]:
        sys.exit(f'[RED] oot_baseline: invalid --window {args.window} (expected start,end)')
    t0, t1 = w_parts[0], w_parts[1]

    run_dirs: list[Path] = []
    for p in args.runs:
        rp = p.resolve()
        if (rp / 'log.txt').is_file() or (rp / 'frames.tsv').is_file():
            run_dirs.append(rp)
        elif rp.is_dir():
            subs = sorted(d for d in rp.iterdir() if d.is_dir() and ((d / 'log.txt').is_file() or (d / 'frames.tsv').is_file()))
            run_dirs.extend(subs)
    if not run_dirs:
        sys.exit('[RED] oot_baseline: no valid run directories containing log.txt or frames.tsv')

    parsed_runs = [analyze_single_run(d, t0, t1) for d in run_dirs]
    warmup = analyze_single_run(args.warmup.resolve(), t0, t1) if args.warmup else None
    atrc = parse_atrc(args.atrc)
    gputrace = parse_gputrace(args.gputrace, args.gpu_state)
    agg = aggregate_runs(parsed_runs, warmup, atrc, gputrace)

    default_base = run_dirs[0] if len(run_dirs) == 1 else run_dirs[0].parent
    json_out = (args.json or (default_base / 'baseline_metrics.json')).resolve()
    md_out = (args.out or (default_base / 'baseline_report.md')).resolve()
    json_out.parent.mkdir(parents=True, exist_ok=True)
    md_out.parent.mkdir(parents=True, exist_ok=True)

    json_out.write_text(json.dumps(agg, indent=2) + '\n', encoding='utf-8')
    md_text = render_markdown(agg)
    md_out.write_text(md_text, encoding='utf-8')
    print(f'[oot_baseline] wrote {json_out} and {md_out}')
    print('\n' + md_text)
    return 0


def cmd_compare(args: argparse.Namespace) -> int:
    a = json.loads(args.before.read_text(encoding='utf-8'))
    b = json.loads(args.after.read_text(encoding='utf-8'))
    rows = [
        ('1. GPU — Mean FPS', a['1_gpu']['fps'], b['1_gpu']['fps'], True),
        ('1. GPU — 1% Low FPS', a['1_gpu']['low_1pct_fps'], b['1_gpu']['low_1pct_fps'], True),
        ('1. GPU — True GPU Span p50 (ms)', a['1_gpu']['gpu_span_p50_ms'], b['1_gpu']['gpu_span_p50_ms'], False),
        ('1. GPU — True GPU Span p95 (ms)', a['1_gpu']['gpu_span_p95_ms'], b['1_gpu']['gpu_span_p95_ms'], False),
        ('1. GPU — Frame Interval p99 (ms)', a['1_gpu']['frame_p99_ms'], b['1_gpu']['frame_p99_ms'], False),
        ('2. Mem — Settled Footprint p50 (MiB)', a['2_memory']['capacity']['settled_footprint_p50_mb'], b['2_memory']['capacity']['settled_footprint_p50_mb'], False),
        ('2. Mem — Min OS Headroom (MiB)', a['2_memory']['capacity']['min_os_available_headroom_mb'], b['2_memory']['capacity']['min_os_available_headroom_mb'], True),
        ('2. Mem — RT Load+Store/frame (MiB)', a['2_memory']['bandwidth']['rt_total_p50_mb_per_frame'], b['2_memory']['bandwidth']['rt_total_p50_mb_per_frame'], False),
        ('3. Load — Stream Hitches >33ms', a['3_load_times_and_io']['load_stream_35_85s_hitches_gt_33ms'], b['3_load_times_and_io']['load_stream_35_85s_hitches_gt_33ms'], False),
        ('4. CPU — Frame Work p50 (ms)', a['4_cpu']['frame_work_p50_ms'], b['4_cpu']['frame_work_p50_ms'], False),
        ('4. CPU — Submit CPU p50 (ms)', a['4_cpu']['submit_thread_cpu_p50_ms'], b['4_cpu']['submit_thread_cpu_p50_ms'], False),
    ]
    lines = [
        '# Phase 0 vs Candidate Optimization Comparison',
        f'- **Before**: `{args.before}`',
        f'- **After**: `{args.after}`',
        '',
        '| Metric | Before | After | Delta | Change % |',
        '|---|---:|---:|---:|---:|',
    ]
    for label, va, vb, higher_better in rows:
        d = float(vb) - float(va)
        pct_d = (d / float(va) * 100.0) if float(va) != 0 else 0.0
        good = (d > 0) if higher_better else (d < 0)
        tag = ' (better)' if abs(pct_d) >= 1.0 and good else (' (worse)' if abs(pct_d) >= 1.0 and d != 0 else '')
        lines.append(f'| {label} | `{va}` | `{vb}` | `{d:+.3f}` | `{pct_d:+.1f}%`{tag} |')
    md = '\n'.join(lines) + '\n'
    if args.out:
        args.out.write_text(md, encoding='utf-8')
    print(md)
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description='Hero Of Time (0400486024DEC000) Phase 0 Baseline Tool')
    sub = ap.add_subparsers(dest='cmd', required=True)

    p_seed = sub.add_parser('seed-device', help='seed reference save & env.txt onto iPhone over USB AFC')
    p_seed.add_argument('--udid', required=True, help='iPhone UDID (from `idevice_id -l`)')
    p_seed.add_argument('--bundle-id', default=DEFAULT_BUNDLE_ID, help=f'installed app bundle ID (default: {DEFAULT_BUNDLE_ID})')
    p_seed.add_argument('--build-dir', type=Path,
                        default=Path(os.environ['DM_OOT_BUILD']) if os.environ.get('DM_OOT_BUILD') else None)
    p_seed.add_argument('--save', type=Path, help='reference save directory (default: <build-dir>/run/save)')
    p_seed.add_argument('--preset', choices=('timing', 'warmup', 'capture'), default='timing')
    p_seed.set_defaults(func=cmd_seed_device)

    p_pull = sub.add_parser('pull', help='pull Documents/ baseline artifacts from iPhone over USB AFC')
    p_pull.add_argument('--udid', required=True, help='iPhone UDID')
    p_pull.add_argument('--bundle-id', default=DEFAULT_BUNDLE_ID)
    p_pull.add_argument('--out', type=Path, required=True, help='destination folder on Mac')
    p_pull.add_argument('--with-captures', action='store_true', help='also copy Documents/gpu_captures/*.gputrace')
    p_pull.set_defaults(func=cmd_pull)

    p_an = sub.add_parser('analyze', help='generate unified 1->2->3->4 Phase 0 baseline JSON & Markdown report')
    p_an.add_argument('runs', nargs='+', type=Path, help='one or more pulled run folders (or parent folder)')
    p_an.add_argument('--warmup', type=Path, help='optional cold warmup run folder')
    p_an.add_argument('--atrc', type=Path, help='optional metalperftrace .atrc file')
    p_an.add_argument('--gputrace', type=Path, help='optional Apple9 .gputrace file')
    p_an.add_argument('--gpu-state', default='medium', choices=('default', 'low', 'medium', 'high'))
    p_an.add_argument('--window', default='85,130', help='settled window start,end seconds (default: 85,130)')
    p_an.add_argument('--out', type=Path, help='output Markdown report path')
    p_an.add_argument('--json', type=Path, help='output JSON metrics path')
    p_an.set_defaults(func=cmd_analyze)

    p_cmp = sub.add_parser('compare', help='compare two baseline_metrics.json snapshots')
    p_cmp.add_argument('before', type=Path)
    p_cmp.add_argument('after', type=Path)
    p_cmp.add_argument('--out', type=Path)
    p_cmp.set_defaults(func=cmd_compare)

    args = ap.parse_args(argv)
    return int(args.func(args))


if __name__ == '__main__':
    sys.exit(main())
