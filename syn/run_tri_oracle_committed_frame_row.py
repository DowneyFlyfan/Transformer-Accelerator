"""Run a trained row from an acknowledged 281-token cache through one physical compute fabric."""
import argparse
import json
from pathlib import Path
import re

from tri_oracle_attention_xcelium import fabric_sources, file_hash, run_xcelium

FRAME_SHA = '1283c9e7566a897c9325fedb1e7dcacd1f30121b4e011f23d85dd2519cb4a7e4'
ROW_SHA = 'f41d82541f533ba499042515397eb50702d62c7a5b62d9f518cee28ba29576b3'


def inputs(directory, name, digest, key, files):
    manifest = directory/name
    if file_hash(manifest) != digest:
        raise ValueError(f'Unexpected trained manifest in {directory}')
    record = json.loads(manifest.read_bytes())
    digests = {n: record[key][n] for n in files}
    for filename, sha in digests.items():
        if file_hash(directory/filename) != sha:
            raise ValueError(f'Trained input has changed: {filename}')
    return record, digests


def run(work, frame, row, causal, fault):
    work, frame, row = (p.resolve() for p in (work, frame, row))
    _, frame_files = inputs(frame, 'fixture.json', FRAME_SHA, 'files', ('expected.hex','constants.hex','bias.hex'))
    reference, row_files = inputs(row, 'reference.json', ROW_SHA, 'artifact_sha256',
                                  ('cfg.hex','trained32_gold.hex','codes.hex','sizes.hex'))
    causal = causal.resolve()
    causal_files = {'positions.hex':'bd9ec57e3819f19653638cc895ec355af2dc6a216cf0ae2ff676c0f0b0ce4ff9',
                    'lookup_gold.hex':'536176d71243f26204a9564ef5389f88cffdf6e7778a60a7cd6d54f3f0b750cc'}
    if any(file_hash(causal/name) != sha for name,sha in causal_files.items()):
        raise ValueError('Unexpected retained-position or per-query causal size table')
    lines = fabric_sources()
    lines.append('`include "verilog/tri_oracle_fabric_owner_types.sv"')
    for name in ('tri_oracle_committed_qkv_cache_v1','tri_oracle_broker_qkv_reader','tri_oracle_context_spool',
                 'tri_oracle_broker_context_spool','tri_oracle_frame_attention_row','trained_committed_frame_row_tb'):
        lines.append(f'`include "verilog/attention_post/{name}.sv"')
    native = run_xcelium(work,'trained_committed_frame_row_tb',lines,[f'+FRAME={frame}',f'+ROW={row}',f'+CAUSAL={causal}',f'+FAULT={fault}'],
                         dict(frame_files=frame_files,row_files=row_files,causal_files=causal_files,size_fault_mode=fault,frame_manifest=FRAME_SHA,row_manifest=ROW_SHA))
    log = (work/'xrun.log').read_text()
    warning_codes=sorted(set(re.findall(r'\*W,(\w+)',log)))
    match = re.findall(r'^TRAINED_COMMITTED_ROW_PASS writes=(\d+) reads=(\d+) sizes=(\d+) nonunit=(\d+) raw=(\d+) codes=(\d+) rejected=(\d+) physical_commands=(\d+) cycles=(\d+)$',log,re.M)
    # Each 32-key tile reloads the query. Each selected pair needs one key and one value.
    pairs = reference['selected_pairs']
    queries = reference['streaming_heads']*2 + reference['retrieval_heads']*((281+31)//32)
    expected = (40*281,queries+2*pairs,pairs,1492,2048,2048,3)
    metrics = tuple(map(int,match[0])) if len(match)==1 else ()
    if fault:
        verdict = re.findall(r'^TRAINED_BAD_SIZE_PASS mode=(\d+) query=150 original_position=379 key=127 correct=4 injected=7 published_words=0$',log,re.M)==[str(fault)]
    else:
        verdict = metrics[:7]==expected and metrics[7]>0 and metrics[8]>0
    passed = (native['exit']==0 and verdict
              and not (set(warning_codes)-{'NODNTW'}) and not re.search(r'\*[EF],',log))
    result = dict(native=native,passed=passed,scope='Captured trained projection vectors and per-key sizes; actual acknowledged store, public cache reader, 20-core attention and scratch/output memory interface.',warning_codes=warning_codes,
                  size_fault_mode=fault,observed=dict(zip(('cache_writes','cache_reads','size_reads','nonunit_reads','raw_lanes','output_bytes','invalid_descriptors','physical_commands','cycles'),metrics)),
                  expected_cache_reads=expected[1],expected_size_reads=pairs)
    (work/'qualification.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result),flush=True)
    return passed


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for option in ('work','frame','row','causal'):
        parser.add_argument('--'+option,type=Path,required=True)
    parser.add_argument('--fault',type=int,choices=(0,1,2),default=0)
    args=parser.parse_args()
    raise SystemExit(0 if run(args.work,args.frame,args.row,args.causal,args.fault) else 1)
