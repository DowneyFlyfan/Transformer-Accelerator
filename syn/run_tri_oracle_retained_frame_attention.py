"""Run the production retained-frame projection/attention join on pinned trained inputs."""
import argparse
from array import array
import hashlib
import json
from pathlib import Path
import re
import sys

from prepare_tri_oracle_qkv_tensor_operands import traffic
from tri_oracle_attention_xcelium import fabric_sources, file_hash, run_xcelium

FRAME_SHA='1283c9e7566a897c9325fedb1e7dcacd1f30121b4e011f23d85dd2519cb4a7e4'
ROW_SHA={2:'e6808fe40a9f4a46f604498bdd3116235fe0b588135dc2838851ca99a378ab2a',
         281:'f41d82541f533ba499042515397eb50702d62c7a5b62d9f518cee28ba29576b3'}
TOP='retained_frame_attention_e2e_tb'
CAUSAL_FILES={'positions.hex':'bd9ec57e3819f19653638cc895ec355af2dc6a216cf0ae2ff676c0f0b0ce4ff9',
              'lookup_gold.hex':'536176d71243f26204a9564ef5389f88cffdf6e7778a60a7cd6d54f3f0b750cc'}
MERGE_FILES={'signs.hex':'65c1f84dbf101dc8039fbdafbc93466d05fc6315836b00001bc71e42455916ca',
             'map.hex':'d585553241cd1bb93cd484d877b6711fa06c180a35743fde4c6a8cee499ab2ad',
             'sign_counts.hex':'2898a20e7c0613e7b096c7481667c4828bf7329cb84b6c45c2ecf860f8172d79'}
ALL_ROWS_SHA='e0579734f5c1f961684ee95a23a1be2dea970870e5569216e945be5fd25aa29d'


def online_inputs(merge,causal,comparisons,query):
    if type(query)is not int or query!=150:raise ValueError('This joined proof is pinned to query150')
    merge,causal,comparisons=(p.resolve(strict=True)for p in(merge,causal,comparisons))
    for directory,pins in ((merge,MERGE_FILES),(causal,CAUSAL_FILES)):
        for name,sha in pins.items():
            if file_hash(directory/name)!=sha:raise ValueError('Changed online merge/causal input '+name)
    if file_hash(comparisons/'reference.json')!=ALL_ROWS_SHA:raise ValueError('Changed all-query reference')
    record=json.loads((comparisons/'reference.json').read_bytes())
    for name in ('raw.hex','codes.hex','units.hex'):
        if file_hash(comparisons/name)!=record['artifact_sha256'][name]:raise ValueError('Changed query reference '+name)
    selected=record['rows_detail'][query]
    if (selected['original_position'],selected['pairs'],selected['nonunit_sizes'],selected['cache_reads'])!=(379,3005,1293,6107):raise ValueError('Changed pinned query150 comparison geometry')
    return merge,causal,comparisons,record


def reference_heads(comparisons, filename, rows):
    words = (comparisons / filename).read_text().splitlines()
    return [word for row in rows for word in words[32*row['rank']:32*(row['rank']+1)]]



def selected_inputs(frame,row,total):
    frame,row=(p.resolve(strict=True) for p in (frame,row))
    if file_hash(frame/'fixture.json')!=FRAME_SHA or file_hash(row/'reference.json')!=ROW_SHA[total]:
        raise ValueError('Use the qualified full281 projection fixture and matching early/late row')
    projection=json.loads((frame/'fixture.json').read_bytes())
    attention=json.loads((row/'reference.json').read_bytes())
    if projection['schema']!='full281_projection_simulation_v1' or projection['layer']!=19 or attention['query_rank']!=total-1 or attention['visible_keys']!=total:
        raise ValueError('Wrong layer or row geometry')
    for name,digest in projection['files'].items():
        if file_hash(frame/name)!=digest:raise ValueError('Changed projection input '+name)
    names=['cfg.hex','trained32_gold.hex','codes.hex']+(['sizes.hex'] if total==281 else [])
    for name in names:
        if file_hash(row/name)!=attention['artifact_sha256'][name]:raise ValueError('Changed row input '+name)
    return projection,attention


def planned_batches(frame,total,batch):
    words=array('Q',(int(line,16) for line in (frame/'activation.hex').read_text().split()))
    if len(words)!=281*256:raise ValueError('Wrong activation extent')
    if sys.byteorder!='little':words.byteswap()
    data=words.tobytes()
    return [dict(first=first,tokens=min(batch,total-first),
                 traffic=traffic(data[first*2048:min(first+batch,total)*2048],first))
            for first in range(0,total,batch)]


PREDICTOR_FILES = {
    'alpha.hex': '2ea52e87a1ebcd008fdf5d9d070843d7f54812b1d76ad9d05891389137d51c83',
    'counts.hex': 'd5b7c545130a85c5a54df35d4e64ff1b35e9cb19d17f8a3c7d0139b3ff38c9ab',
    'masks.hex': '776cf049c81ed735df5586b334ec9de77bcc80f2fe695893b9a320aabfdf1984',
    'scores.hex': 'e03c79995fae112e5d5477c08e3ec448cdeb1522f265058ff3017ef02e002895',
}


def source_lines(online=False, predict=False):
    lines=fabric_sources()
    for name in ('tri_oracle_fabric_owner_types.sv','tri_oracle_fabric_owner_mux.sv','tri_oracle_external_tensor390.sv'):
        lines.append(f'`include "verilog/{name}"')
    for name in ('tri_oracle_committed_qkv_cache_v1','tri_oracle_attention_post_qkv_path_v1',
                 'tri_oracle_qkv_tensor_cache_path','tri_oracle_qkv_attention_owner','tri_oracle_qkv_attention_fabric',
                 'tri_oracle_broker_qkv_reader','tri_oracle_context_spool','tri_oracle_broker_context_spool',
                 'tri_oracle_frame_attention_row','tri_oracle_retained_frame_attention','retained_frame_attention_e2e_tb'):
        lines.append(f'`include "verilog/attention_post/{name}.sv"')
    if online:
        lines.insert(0,'`define TRI_ORACLE_RETAINED_E2E_LIVE_SIZES')
        lines[-1:-1]=['`include "verilog/attention_post/tri_oracle_retained_position_map.sv"',
                       '`include "verilog/attention_post/tri_oracle_retained_row_sizes.sv"']
    if predict:
        lines.insert(0, '`define TRI_ORACLE_RETAINED_E2E_PREDICT_MASK')
        lines[-1:-1] = ['`include "verilog/tri_oracle_head_mask_commit.sv"',
                        '`include "verilog/attention_post/tri_oracle_retained_head_prediction.sv"']
    return lines


def run(work,frame,row,full=False,online_merge=None,causal=None,comparisons=None,query=150,all_queries=False,predictor=None):
    work,frame,row=(p.resolve() for p in (work,frame,row))
    online=online_merge is not None
    if online and (causal is None or comparisons is None):raise ValueError('Online sizes require causal and independent query references')
    if not online and (causal is not None or comparisons is not None or all_queries):raise ValueError('Online-only inputs without merge producer')
    total,batch,position=(281,16,615) if full or online else (2,1,1)
    active_rank=total-1
    rows=[]
    if online:
        online_merge,causal,comparisons,reference=online_inputs(online_merge,causal,comparisons,query)
        rows = reference['rows_detail'] if all_queries else [reference['rows_detail'][query]]
        if all_queries and [row_info['rank'] for row_info in rows] != list(range(total)):
            raise ValueError('Incomplete all-query reference')
        active_rank=rows[0]['rank'];position=rows[0]['original_position']
    projection,attention=selected_inputs(frame,row,total)
    batches=planned_batches(frame,total,batch)
    trace=work/'accepted_headers.bin';codes=work/'actual_codes.bin'
    args=[f'+FRAME={frame}',f'+ROW={row}',f'+TRACE={trace}',f'+OUTPUT={codes}',
          f'+TOKENS={total}',f'+BATCH={batch}',f'+POSITION={position}']
    metadata=dict(frame_manifest_sha256=FRAME_SHA,row_manifest_sha256=ROW_SHA[total],total_tokens=total,batch=batch,
                  original_query_position=position,query_rank=active_rank,planned_batches=batches)
    if online:
        if all_queries:
            args.append('+ALL_QUERIES')
            metadata['query_count'] = len(rows)
        args.extend([f'+MERGE_SOURCE={online_merge}',f'+CAUSAL={causal}',f'+COMPARISONS={comparisons}',f'+QUERY_RANK={active_rank}'])
        metadata.update(online_merge_files=MERGE_FILES,causal_files=CAUSAL_FILES,all_query_reference_sha256=ALL_ROWS_SHA,
                        online_driver_sha256=file_hash(Path(__file__).resolve().parents[1]/'verilog/attention_post/retained_frame_attention_online_sizes.svh'))
    if predictor is not None:
        if not online:
            raise ValueError('Predictor requires a committed full frame and hardware size banks')
        predictor = predictor.resolve(strict=True)
        for name, digest in PREDICTOR_FILES.items():
            if file_hash(predictor/name) != digest:
                raise ValueError('Changed predictor input or reference '+name)
        args.append(f'+PREDICTOR={predictor}')
        metadata.update(predictor_files=PREDICTOR_FILES, predictor_driver_sha256=file_hash(
            Path(__file__).resolve().parents[1]/'verilog/attention_post/retained_frame_head_prediction.svh'))
    native=run_xcelium(work,TOP,source_lines(online,predictor is not None),args,metadata)
    log=(work/'xrun.log').read_text() if (work/'xrun.log').exists() else ''
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    observed=re.findall(r'^RETAINED_FRAME_BATCH first=(\d+) tokens=(\d+) headers=(\d+) beats=(\d+) commands=(\d+) raw=(\d+) acks=(\d+)$',log,re.M)
    match=re.findall(r'^RETAINED_FRAME_E2E_PASS tokens=(\d+) batch=(\d+) query=(\d+) raw_dots=(\d+) cache_acks=(\d+) cache_reads=(\d+) sizes=(\d+) contexts=(\d+) codes=(\d+) cycles=(\d+)$',log,re.M)
    mask=int((row/'cfg.hex').read_text().splitlines()[0],16)&0xffffffff
    ranks = [item['rank'] for item in rows] if online else [active_rank]
    pairs = 0
    cache_reads = 0
    for index,rank in enumerate(ranks):
        counts = [min(64, rank+1) if mask>>h&1 else rank+1 for h in range(32)]
        row_pairs = sum(counts)
        row_reads = 2*row_pairs + sum((count+31)//32 for count in counts)
        if online and (row_pairs,row_reads) != (rows[index]['pairs'],rows[index]['cache_reads']):
            raise ValueError(f'Independent query geometry disagrees at rank {rank}')
        pairs += row_pairs
        cache_reads += row_reads
    lanes = 2048*len(ranks)
    expected=(total,batch,ranks[-1],total*2560,total*40,cache_reads,pairs,lanes,lanes)
    metrics=tuple(map(int,match[0])) if len(match)==1 else ()
    errors=[]
    if native['exit'] or metrics[:-1]!=expected or len(observed)!=len(batches) or re.search(r'^\w+: \*[EF],',log,re.M):
        errors.append('Native exit, exact terminal or batch coverage differs')
    if set(warnings)-{'NODNTW'}:errors.append('Unexpected warning code')
    prediction = None
    if predictor is not None:
        summaries = re.findall(r'^RETAINED_HEAD_MASK heads=(\d+) rows=(\d+) beats=(\d+) values=(\d+) reads=(\d+) mask=([0-9a-fA-F]{8})$', log, re.M)
        retirements = re.findall(r'^RETAINED_HEAD_MASK_RETIRED rows=(\d+)$', log, re.M)
        if len(summaries) == 1:
            heads, packets, beats, values, reads = map(int, summaries[0][:5])
            prediction = dict(heads=heads, packets=packets, beats=beats, valid_scores=values,
                              cache_read_requests=reads, mask=summaries[0][5])
        if (prediction is None or (heads, packets, beats, values) != (32, 5920, 71040, 473760)
                or reads <= 0 or int(prediction['mask'],16) != mask or retirements != [str(len(ranks))]):
            errors.append('Committed-cache head calculation or mask consumption differs')
    checks=[]
    if trace.exists():
        with trace.open('rb') as f:
            for planned,actual in zip(batches,observed):
                first,tokens,headers,beats,commands,raw,acks=map(int,actual)
                count=planned['traffic']['counts']['total'];data=f.read(count['headers']*9)
                digest=hashlib.sha256(data).hexdigest()
                if ((first,tokens,headers,beats)!=(planned['first'],planned['tokens'],count['headers'],count['beats'])
                        or commands==0 or raw!=(first+tokens)*2560 or acks!=(first+tokens)*40
                        or len(data)!=9*headers or digest!=planned['traffic']['ordered_header_sha256']):
                    errors.append(f'Actual operand traffic differs at batch {first}')
                checks.append(dict(first=first,tokens=tokens,headers=headers,beats=beats,commands=commands,header_sha256=digest))
            if f.read(1):errors.append('Extra operand header bytes')
    else:errors.append('Missing actual operand trace')
    expected_codes=(b''.join(bytes.fromhex(word)[::-1] for word in reference_heads(comparisons,'codes.hex',rows))
                    if online else bytes(int(x,16) for x in (row/'codes.hex').read_text().split()))
    actual_codes=codes.read_bytes() if codes.exists() else b''
    if len(expected_codes)!=lanes or actual_codes!=expected_codes:errors.append('Actual calibrated output bytes differ')
    heads=re.findall(r'^RETAINED_CONTEXT head=(\d+) unit=-?\d+ raw=([0-9a-fA-F]{512})$',log,re.M)
    if [int(h) for h,_ in heads] != list(range(32))*len(ranks):errors.append('Missing or out-of-order raw context heads')
    if online:
        if [word.lower() for _,word in heads] != [word.lower() for word in reference_heads(comparisons,'raw.hex',rows)]:
            errors.append('Actual raw attention lanes differ')
        live=re.findall(r'^LIVE_SIZE_ROW rank=(\d+) position=(\d+) maps=(\d+) sizes=(\d+) nonunit=(\d+)$',log,re.M)
        wanted=[(r['rank'],r['original_position'],576,r['pairs'],r['nonunit_sizes']) for r in rows]
        if [tuple(map(int,x))for x in live]!=wanted:errors.append('Actual hardware map/position/causal-size coverage differs')
    result=dict(schema='retained_frame_attention_e2e_result_v1' ,passed=not errors,native=native,errors=errors,
                warning_codes=warnings,warning_free=not warnings,batches=checks,
                total_tokens=total,batch=batch,query_rank=None if all_queries else active_rank,
                query_position=None if all_queries else position,query_count=len(ranks),
                raw_dots=total*2560 if not errors else None,cache_acks=total*40 if not errors else None,
                cache_reads=expected[5] if not errors else None,size_reads=pairs if not errors else None,
                matched_context_lanes=lanes if not errors else None,matched_codes=lanes if not errors else None,
                actual_code_sha256=hashlib.sha256(actual_codes).hexdigest(),
                scope=(f'One trained projection frame through the shared fabric and cache. Hardware merge, position resolution and five size banks supply {len(ranks)} attention rows. Captured signs and head mask remain inputs.' if online else 'Actual trained operands through tensor390, rotary/recode, acknowledged append cache, production owner/reader and attention/spool. Head mask, rank-position and causal sizes are supplied inputs.'),
                paper_matching=False,physical_advancement_allowed=False)
    if predictor is not None:
        result['head_prediction'] = prediction
        result['scope'] = (f'One trained layer-19 projection frame. The shared array predicts heads from '
                           f'acknowledged cache writes and supplies the mask for {len(ranks)} attention rows. '
                           'Merge signs and classifier calibration are supplied inputs.')
    (work/'qualification.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result),flush=True)
    return not errors


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('work','frame','row'):p.add_argument('--'+name,type=Path,required=True)
    p.add_argument('--full',action='store_true',help='Durable full281 joined follow-on; default is two one-token append batches')
    p.add_argument('--online-merge',type=Path,help='Use the real cumulative merge/physical Size service after the computed frame completes')
    p.add_argument('--causal',type=Path)
    p.add_argument('--comparisons',type=Path)
    p.add_argument('--query',type=int,default=150)
    p.add_argument('--all-queries',action='store_true',help='Consume every causal row before retiring the computed frame')
    p.add_argument('--predictor', type=Path, help='Derive the head mask in hardware from this frame using trained calibration')
    a=p.parse_args();raise SystemExit(0 if run(a.work,a.frame,a.row,a.full,a.online_merge,a.causal,a.comparisons,a.query,a.all_queries,a.predictor) else 1)
