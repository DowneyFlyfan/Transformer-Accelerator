"""Run a trained row from an acknowledged 281-token cache through one physical compute fabric."""
import argparse
import hashlib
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


def verify_rows(work, comparisons, reference, first, stop, log):
    match = re.findall(r'^CAUSAL_ROW rank=(\d+) position=(\d+) reads=(\d+) pairs=(\d+) nonunit=(\d+) commands=(\d+) cycles=(\d+)$', log,re.M)
    terminal = f'CAUSAL_ROWS_PASS first={first} stop={stop} frame_writes=11240 rejected=3'
    observed = [tuple(map(int,row)) for row in match]
    trace=work/'published_lanes.bin'
    if log.splitlines().count(terminal)!=1 or len(observed)!=stop-first or not trace.is_file():
        return False, {'rows_observed':len(observed),'terminal_seen':terminal in log}
    raw=(comparisons/'raw.hex').read_text().splitlines()
    codes=(comparisons/'codes.hex').read_text().splitlines()
    evidence=[]
    with trace.open('rb') as payload:
        for rank,row in zip(range(first,stop),observed):
            gold=reference['rows_detail'][rank]
            if row[:5]!=(rank,gold['original_position'],gold['cache_reads'],gold['pairs'],gold['nonunit_sizes']) or min(row[5:])<=0:
                return False, {'mismatch':'physical row, size or query selection','rank':rank,'observed':row}
            expected=bytearray()
            for head in range(32):
                r=bytes.fromhex(raw[32*rank+head])[::-1]
                c=bytes.fromhex(codes[32*rank+head])[::-1]
                for lane,code in enumerate(c):
                    expected.extend(r[lane*4:lane*4+4]); expected.append(code)
            actual=payload.read(10240)
            if actual!=expected:
                return False, {'mismatch':'acknowledged raw/code trace','rank':rank}
            evidence.append(dict(rank=rank,original_position=row[1],cache_reads=row[2],size_reads=row[3],
                                 nonunit_sizes=row[4],physical_commands=row[5],cycles=row[6],
                                 payload_sha256=hashlib.sha256(actual).hexdigest()))
        if payload.read(1):
            return False, {'mismatch':'extra physical payload'}
    return True, dict(first=first,stop=stop,accepted_frame_writes=11240,rows=evidence,
                      verified_raw_lanes=2048*len(evidence),verified_code_bytes=2048*len(evidence),
                      payload_sha256=file_hash(trace))


def run(work, frame, row, causal, fault, comparisons=None, first=None, stop=None):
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
    args=[f'+FRAME={frame}',f'+ROW={row}',f'+CAUSAL={causal}',f'+FAULT={fault}']
    metadata=dict(frame_files=frame_files,row_files=row_files,causal_files=causal_files,size_fault_mode=fault,frame_manifest=FRAME_SHA,row_manifest=ROW_SHA)
    if comparisons is not None:
        if fault or first is None or stop is None or not 0<=first<stop<=281:
            raise ValueError('Choose a healthy nonempty interval in the trained frame')
        comparisons=comparisons.resolve()
        all_rows,files=inputs(comparisons,'reference.json','e0579734f5c1f961684ee95a23a1be2dea970870e5569216e945be5fd25aa29d',
                              'artifact_sha256',('raw.hex','codes.hex','units.hex'))
        args.extend([f'+COMPARISONS={comparisons}',f'+FIRST_ROW={first}',f'+STOP_ROW={stop}',f'+ROW_TRACE={work/"published_lanes.bin"}'])
        metadata.update(comparison_files=files,first_row=first,exclusive_stop_row=stop)
    elif first is not None or stop is not None:
        raise ValueError('A row interval requires an independent comparison fixture')
    native=run_xcelium(work,'trained_committed_frame_row_tb',lines,args,metadata)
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
    if comparisons is not None:
        correct,observations=verify_rows(work,comparisons,all_rows,first,stop,log)
        passed=correct and native['exit']==0 and not set(warning_codes)-{'NODNTW'} and not re.search(r'\*[EF],',log)
        result.update(passed=passed,observed=observations,expected_cache_reads=sum(x['cache_reads'] for x in all_rows['rows_detail'][first:stop]),
                      expected_size_reads=sum(x['pairs'] for x in all_rows['rows_detail'][first:stop]))
    (work/'qualification.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result),flush=True)
    return passed


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for option in ('work','frame','row','causal'):
        parser.add_argument('--'+option,type=Path,required=True)
    parser.add_argument('--fault',type=int,choices=(0,1,2),default=0)
    parser.add_argument('--comparisons',type=Path)
    parser.add_argument('--first',type=int)
    parser.add_argument('--stop',type=int)
    args=parser.parse_args()
    raise SystemExit(0 if run(args.work,args.frame,args.row,args.causal,args.fault,args.comparisons,args.first,args.stop) else 1)
