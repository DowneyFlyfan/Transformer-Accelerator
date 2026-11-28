"""Run real tensor projection batches and validate the accepted bus trace against the trained reference."""
import argparse
import hashlib
import json
from pathlib import Path
import re

from tri_oracle_attention_xcelium import fabric_sources, file_hash, run_xcelium


def run(fixture, work, first, stop):
    fixture = fixture.resolve(strict=True)
    manifest = fixture / 'fixture.json'
    reference = json.loads(manifest.read_bytes())
    if reference['schema'] != 'full281_projection_simulation_v1' or reference['layer'] != 19:
        raise ValueError('Expected the trained layer-19 frame fixture')
    if not 0 <= first < stop <= 281 or first % 16 or (stop != 281 and stop % 16):
        raise ValueError('Select whole batches in slots 0..280')
    if any(file_hash(fixture / name) != digest for name, digest in reference['files'].items()):
        raise ValueError('Input fixture changed')
    batches = [row for row in reference['batches'] if first <= row['first_slot'] < stop]
    if [r['first_slot'] for r in batches] != list(range(first, stop, 16)) or sum(r['tokens'] for r in batches) != stop-first:
        raise ValueError('Incomplete trained interval')
    lines = fabric_sources()
    for filename in ('tri_oracle_fabric_owner_types.sv', 'tri_oracle_external_tensor390.sv',
                     'attention_post/tri_oracle_committed_qkv_cache_v1.sv', 'attention_post/tri_oracle_attention_post_qkv_path_v1.sv',
                     'attention_post/tri_oracle_qkv_tensor_cache_path.sv', 'attention_post/trained_frame_projection_tb.sv'):
        lines.append(f'`include "verilog/{filename}"')
    work = work.resolve()
    trace = work / 'accepted_headers.bin'
    plusargs = [f'+FIXTURE={fixture}', f'+TRACE={trace}', f'+FIRST={first}', f'+STOP={stop}']
    status = run_xcelium(work, 'trained_frame_projection_tb', lines, plusargs,
                         dict(fixture_sha256=file_hash(manifest), first_slot=first, exclusive_stop=stop))
    transcript = work / 'xrun.log'
    log = transcript.read_text() if transcript.is_file() else ''
    warnings = sorted(set(re.findall(r'\*W,(\w+)', log)))
    markers = re.findall(r'^TRAINED_BATCH first=(\d+) tokens=(\d+) headers=(\d+) beats=(\d+) commands=(\d+)$', log, re.M)
    n = stop-first
    terminal = re.findall(rf'^TRAINED_FRAME_PASS first={first} stop={stop} dots={n*2560} writes={n*40} reads={n*40} cycles=(\d+)$', log, re.M)
    errors = []
    if status['exit'] or len(terminal) != 1 or len(markers) != len(batches) or re.search(r'\*[EF],', log):
        errors.append('native exit, batch coverage, terminal marker or simulator error')
    if set(warnings) - {'NODNTW'}:
        errors.append('unexpected simulator warning')
    observations = []
    if trace.exists():
        with trace.open('rb') as f:
            for batch, marker in zip(batches, markers):
                slot, tokens, headers, beats, commands = map(int, marker)
                count = batch['counts']['total']
                data = f.read(9*count['headers'])
                digest = hashlib.sha256(data).hexdigest()
                if ((slot, tokens, headers, beats) != (batch['first_slot'], batch['tokens'], count['headers'], count['beats'])
                        or commands == 0 or len(data) != 9*headers or digest != batch['ordered_header_sha256']):
                    errors.append(f'operand traffic differs for slot {slot}')
                observations.append(dict(first_slot=slot, tokens=tokens, headers=headers, beats=beats,
                                         physical_commands=commands, observed_header_sha256=digest))
            if f.read(1):
                errors.append('unaccounted accepted headers')
    else:
        errors.append('missing accepted-header trace')
    passed = not errors
    result = dict(native=status, passed=passed, errors=errors, warning_codes=warnings, first_slot=first, exclusive_stop=stop,
                  scope='Trained operand memory through tensor, shared 20-core fabric, rotary/cache and acknowledged public readback. One generation per run.',
                  batches=observations, cycles=int(terminal[0]) if terminal else None,
                  matched_raw_dots=n*2560 if passed else None, matched_cache_bytes=n*2560 if passed else None,
                  acknowledged_writes=n*40 if passed else None, checked_reads=n*40 if passed else None)
    (work/'result.json').write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps(result), flush=True)
    return passed


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--fixture', type=Path, required=True)
    parser.add_argument('--work', type=Path, required=True)
    parser.add_argument('--first', type=int, required=True)
    parser.add_argument('--stop', type=int, required=True)
    args = parser.parse_args()
    raise SystemExit(0 if run(args.fixture,args.work,args.first,args.stop) else 1)
