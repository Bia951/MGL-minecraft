#!/usr/bin/env python3
"""Summarize sampled-copy audit events; unobserved reads remain inconclusive."""
import argparse
from collections import Counter, defaultdict
import json
import re


def analyze(lines, first_frame=0, last_frame=None):
    counts, reasons, dimensions = Counter(), Counter(), Counter()
    fallback_reasons = Counter()
    coverage_counts, coverage_mips = Counter(), Counter()
    coverage_versions = defaultdict(set)
    pending = {}
    examples = []
    selected_frames = set()
    previous_frame = None
    for line in lines:
        if 'MGL COPY AUDIT ' not in line:
            continue
        fields = dict(re.findall(r'(\w+)=([^\s]+)', line))
        frame = int(fields['frame'])
        if frame < first_frame or (last_frame is not None and frame > last_frame):
            continue
        # Unsampled gaps and frame boundaries cannot establish an unused copy.
        if frame != previous_frame:
            pending.clear()
            previous_frame = frame
        selected_frames.add(frame)
        key = tuple(fields[x] for x in ('object', 'source', 'copy'))
        event = fields['event']
        counts[event + '_events'] += 1
        category = (event, fields.get('format', 'unknown'), fields['size'])
        coverage_counts[category] += 1
        coverage_versions[category].add((frame, fields['object'], fields['source'], fields['version']))
        if event == 'fallback':
            fallback_reasons[fields['reason']] += 1
        if event == 'bind':
            for level_key, entry in pending.items():
                if level_key[:3] == key:
                    entry['bound'] = True
            continue
        if event != 'copy':
            continue
        reasons[fields['reason']] += 1
        dimensions[fields['size']] += 1
        mask = int(fields['mask'], 0)
        counts['copied_mip_levels'] += mask.bit_count()
        coverage_mips[category] += mask.bit_count()
        for level in range(mask.bit_length()):
            if not mask & (1 << level):
                continue
            level_key = key + (level,)
            old = pending.get(level_key)
            if old and not old['bound']:
                kind = ('same_version_overlap' if old['version'] == fields['version']
                        else 'superseded_without_observed_bind')
                counts[kind] += 1
                if len(examples) < 12:
                    examples.append({'frame': frame, 'level': level, 'kind': kind,
                                     'object': fields['object'], 'size': fields['size'],
                                     'old_version': old['version'], 'new_version': fields['version'],
                                     'old_reason': old['reason'], 'new_reason': fields['reason']})
            pending[level_key] = {'bound': False, 'version': fields['version'],
                                  'reason': fields['reason']}
    for name in ('same_version_overlap', 'superseded_without_observed_bind'):
        counts.setdefault(name, 0)
    return {'frames': len(selected_frames), 'counts': dict(counts),
            'copy_reasons': dict(reasons), 'copy_sizes': dict(dimensions),
            'fallback_reasons': dict(fallback_reasons),
            'coverage': [{'event': key[0], 'format': key[1], 'size': key[2],
                          'events': n, 'source_versions': len(coverage_versions[key]),
                          'copied_mip_levels': coverage_mips[key]}
                         for key, n in sorted(coverage_counts.items())],
            'examples': examples,
            'limitations': ['Bindings are potential reads, not executed shader reads.',
                            'Binding caches and uninstrumented consumers can hide reads; superseded events are candidates only.',
                            'Only overlaps within the same sampled frame are compared.',
                            'Direct bindings and copy updates are different units; direct bindings are not a count of saved copies.',
                            'No optimization should be selected by texture names, IDs or dimensions.']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log')
    parser.add_argument('--start-frame', type=int, default=0)
    parser.add_argument('--end-frame', type=int)
    parser.add_argument('--start-byte', type=int, default=0)
    args = parser.parse_args()
    with open(args.log, 'rb') as stream:
        stream.seek(args.start_byte)
        lines = (raw.decode(errors='replace') for raw in stream)
        print(json.dumps(analyze(lines, args.start_frame, args.end_frame), indent=2))


if __name__ == '__main__':
    main()
