#!/usr/bin/env python3
"""Summarize DM_FS_TRACE without confusing concurrent read sums with wall time.

Optional frames/telemetry are summarized independently: neither first present nor
P2_TITLE proves first playable. No row-order join with DM_FSLOG is performed;
concurrent readers can write the two logs in different orders.
"""
import argparse
import collections
import csv
import json
import math
from pathlib import Path


def read_tsv(path):
    with Path(path).open() as stream:
        return list(csv.DictReader((line for line in stream if not line.startswith('#')),
                                   delimiter='\t'))


def percentiles(values):
    ordered = sorted(values)
    return {name: ordered[max(0, math.ceil(p * len(ordered)) - 1)] if ordered else None
            for name, p in [('p50', .5), ('p95', .95), ('p99', .99), ('max', 1)]}


def interval_stats(intervals):
    events = collections.Counter()
    for start, end in intervals:
        if end < start:
            raise ValueError('read ends before it starts')
        events[start] += 1
        events[end] -= 1
    active = peak = union = overlap = 0
    previous = None
    for time, change in sorted(events.items()):
        if previous is not None:
            if active:
                union += time - previous
            if active > 1:
                overlap += time - previous
        active += change
        peak = max(peak, active)
        previous = time
    return {'union_ms': union / 1e6, 'overlap_ms': overlap / 1e6,
            'peak_concurrent': peak}


def summarize(rows):
    durations = [r['end_ns'] - r['start_ns'] for r in rows]
    return dict(reads=len(rows), actual_bytes=sum(max(0, r['actual']) for r in rows),
                unknown_actual=sum(r['actual'] < 0 for r in rows),
                sum_ms=sum(durations) / 1e6,
                latency_us=percentiles([d / 1e3 for d in durations]),
                **interval_stats([(r['start_ns'], r['end_ns']) for r in rows]))


def analyze_source(rows, origin_ns=None, window_seconds=10):
    numeric = ('start_ns', 'end_ns', 'thread', 'device', 'inode', 'mount_generation',
               'logical_offset', 'physical_offset', 'requested', 'bounded',
               'actual', 'result', 'wait_ns')
    rows = [dict(r, **{key: int(r[key]) for key in numeric}) for r in rows]
    if not rows:
        raise ValueError('empty source trace')
    for r in rows:
        if not 0 <= r['bounded'] <= r['requested']:
            raise ValueError('invalid request bounds')
        if r['actual'] < -1 or (r['actual'] >= 0 and r['actual'] > r['bounded']):
            raise ValueError('invalid actual bytes')
    first = min(r['start_ns'] for r in rows)
    last = max(r['end_ns'] for r in rows)
    result = summarize(rows)
    result.update(span_ms=(last - first) / 1e6,
                  backend=dict(collections.Counter(r['backend'] for r in rows)),
                  results=dict(collections.Counter(r['result'] for r in rows)),
                  clamped_reads=sum(r['bounded'] != r['requested'] for r in rows),
                  wait_ms=sum(r['wait_ns'] for r in rows) / 1e6)
    result['threads'] = {str(tid): summarize([r for r in rows if r['thread'] == tid])
                         for tid in sorted({r['thread'] for r in rows})}
    result['sources'] = {source: summarize([r for r in rows if r['source'] == source])
                         for source in sorted({r['source'] for r in rows})}
    result['sizes'] = {label: summarize([r for r in rows if low <= r['bounded'] < high])
                       for label, low, high in [('lt16k', 0, 16384),
                                                ('16k_lt256k', 16384, 262144),
                                                ('ge256k', 262144, math.inf)]}
    previous = {}
    pairs = adjacent = nearby = 0
    gaps = []
    for r in sorted(rows, key=lambda r: r['start_ns']):
        key = tuple(r[k] for k in ('thread', 'source', 'device', 'inode', 'mount_generation'))
        if key in previous:
            p = previous[key]
            delta = r['physical_offset'] - p['physical_offset'] - p['actual']
            if p['result'] == 0 and r['result'] == 0 and p['actual'] > 0 and r['actual'] > 0:
                pairs += 1
                adjacent += delta == 0
                nearby += 0 <= delta <= 65536
                if delta == 0:
                    gaps.append((r['start_ns'] - p['end_ns']) / 1e6)
        previous[key] = r
    result['locality'] = dict(same_thread_source_pairs=pairs, adjacent=adjacent,
                              forward_gap_le64k=nearby, adjacent_gap_ms=percentiles(gaps))
    # Default windows are relative to first traced read, NOT process boot.
    base = first if origin_ns is None else origin_ns
    groups = collections.defaultdict(list)
    for r in rows:
        groups[math.floor((r['start_ns'] - base) / (window_seconds * 1e9))].append(r)
    result['window_clock'] = 'first_read' if origin_ns is None else 'explicit_origin'
    result['windows'] = [dict(start_s=index * window_seconds,
                              end_s=(index + 1) * window_seconds, **summarize(group))
                          for index, group in sorted(groups.items())]
    result['slowest'] = sorted(rows, key=lambda r: r['end_ns'] - r['start_ns'], reverse=True)[:10]
    return result


def analyze_frames(rows):
    probes = collections.defaultdict(list)
    frames = collections.defaultdict(dict)
    malformed = 0
    for row in rows:
        try:
            if None in row or any(row.get(k) is None for k in ('frame', 'name', 'value')):
                raise ValueError('incomplete row')
            value = float(row['value'])
            frame = int(row['frame'])
        except (ValueError, TypeError):
            malformed += 1
            continue
        probes[row['name']].append(value)
        frames[frame][row['name']] = value
    return dict(malformed_rows=malformed, frames=len(frames),
                probes={name: dict(samples=len(values), sum=sum(values), **percentiles(values))
                        for name, values in sorted(probes.items())},
                worst_frames=[dict(frame=frame, probes=values) for frame, values in
                              sorted(frames.items(), key=lambda item: item[1].get('@frame_ms', 0),
                                     reverse=True)[:10]])


def analyze_telemetry(rows):
    fields = ('phys_footprint_mb', 'metal_alloc_mb', 'compressed_mb', 'lifetime_peak_fp_mb',
              'thermal', 'romfs_pread_calls', 'romfs_pread_bytes', 'romfs_pread_ms')
    return dict(samples=len(rows), phases=dict(collections.Counter(r['phase'] for r in rows)),
                peaks={key: max(float(r[key]) for r in rows) for key in fields},
                first=rows[0], last=rows[-1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source')
    parser.add_argument('--frames')
    parser.add_argument('--telemetry')
    parser.add_argument('--origin-ns', type=int, help='verified process-clock origin; no automatic log join')
    parser.add_argument('--window-seconds', type=float, default=10)
    args = parser.parse_args()
    if args.window_seconds <= 0 or not math.isfinite(args.window_seconds):
        parser.error('--window-seconds must be positive and finite')
    result = {'source': analyze_source(read_tsv(args.source), args.origin_ns, args.window_seconds)}
    if args.frames:
        result['frames'] = analyze_frames(read_tsv(args.frames))
    if args.telemetry:
        result['telemetry'] = analyze_telemetry(read_tsv(args.telemetry))
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
