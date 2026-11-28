"""Recompute every trained causal attention row and encode its independent hardware comparison vectors."""
import argparse
from collections import Counter
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile

from prepare_tri_oracle_broker_context_fixture import FRAME, ROOT, digest, packed
from prepare_tri_oracle_context_spool_vectors import context_reference
from prepare_tri_oracle_qkv_cache_path_fixture import SOURCE, RECEIPT_SHA
from run_tri_oracle_committed_frame_row import ROW_SHA


def prepare(destination):
    import torch
    out = destination.resolve()
    if out.exists() or not out.is_relative_to((ROOT/'.cache').resolve()):
        raise ValueError('Use a fresh project-cache directory')
    retained = ROOT/'.cache/attention_post_online_causal_sizes_v1'
    late = ROOT/'.cache/broker_context_integration/late_v1'
    if digest(late/'reference.json') != ROW_SHA or digest(SOURCE/'receipt.json') != RECEIPT_SHA:
        raise ValueError('Expected the verified late row and original trained layer')
    late_ref = json.loads((late/'reference.json').read_bytes())
    ref = json.loads((SOURCE/'receipt.json').read_bytes())
    def pinned(path):
        if digest(path) != late_ref['input_sha256'][str(path.relative_to(ROOT))]:
            raise ValueError(f'Changed trained input {path.name}')
        return path
    def array(name,dtype,shape):
        path = pinned(SOURCE/'data'/(name+'.bin'))
        return torch.frombuffer(bytearray(path.read_bytes()),dtype=dtype).reshape(shape)
    def hex_values(name,expected_sha):
        p = retained/name
        if digest(p) != expected_sha:
            raise ValueError(name)
        return [int(s,16) for s in p.read_text().splitlines()]

    positions = hex_values('positions.hex','bd9ec57e3819f19653638cc895ec355af2dc6a216cf0ae2ff676c0f0b0ce4ff9')
    triangular = hex_values('lookup_gold.hex','536176d71243f26204a9564ef5389f88cffdf6e7778a60a7cd6d54f3f0b750cc')
    cap = torch.load(pinned(FRAME/'current_attention_capture_v1/capture.pt'),map_location='cpu',weights_only=True,mmap=True)
    origins = cap['tensors']['origins'].tolist()
    start = cap['metadata']['image_start']
    roots = [i for i,r in enumerate(origins) if i==r]
    if not (positions==cap['tensors']['positions'].tolist() and len(positions)==281 and len(origins)==576 and
            [p-start for p in positions if start<=p<start+576]==roots and all(r in roots for r in origins)):
        raise ValueError('Retained original positions and image merge roots differ')
    fractions = torch.zeros((281,281),dtype=torch.int64)
    for rank,position in enumerate(positions):
        counts = Counter(origins[:max(0,min(576,position-start+1))])
        sizes = [counts[p-start] if start<=p<start+576 else 1 for p in positions[:rank+1]]
        begin=rank*(rank+1)//2
        if sizes!=triangular[begin:begin+rank+1] or min(sizes)<1:
            raise ValueError(f'Causal size differs at rank {rank}')
        fractions[rank,:rank+1]=torch.tensor(sizes)

    coefficients = json.loads(pinned(FRAME/'context_output_projection_fixture_v1/receipt.json').read_bytes())
    source = pinned(SOURCE/'arithmetic.py')
    spec=importlib.util.spec_from_file_location('frozen_frame_arithmetic',source)
    arithmetic=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(arithmetic)
    projected=array('projected',torch.int8,(40,281,64)).to(device='cuda',dtype=torch.int64)
    stored_prob=array('attention_probabilities',torch.uint16,(32,281,281))
    stored_raw=array('attention_accumulators',torch.int32,(32,281,64))
    stored_codes=array('output_input',torch.int8,(281,2048))
    groups=torch.arange(32,device='cuda')//8
    keys,values=projected[32+groups],projected[36+groups]
    classifiers=ref['head_classifiers']
    if [r['head'] for r in classifiers]!=list(range(32)):
        raise ValueError('Incomplete trained head configuration')
    streaming=torch.tensor([r['streaming'] for r in classifiers],device='cuda',dtype=torch.bool)
    shifts=torch.tensor([r['score_shift'] for r in classifiers],device='cuda')
    exponents=ref['projection_output_exponents'][36:40]
    head_units=[exponents[h//8] for h in range(32)]
    slots=torch.arange(281,device='cuda')
    causal_mass=fractions.to('cuda')
    reports=[]
    out.parent.mkdir(exist_ok=True,parents=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as temporary:
        stage=Path(temporary)/'frame';stage.mkdir()
        with (stage/'raw.hex').open('x') as raw_file,(stage/'codes.hex').open('x') as code_file,(stage/'units.hex').open('x') as unit_file:
            for first in range(0,281,8):
                end=min(281,first+8)
                ranks=slots[first:end]
                # [head, query, key, lane], bounded to eight simultaneous queries.
                dots=(projected[:32,first:end,None,:]*keys[:,None,:,:]).sum(-1)
                scores=arithmetic.score_codes(dots,shifts[:,None,None])
                window=(slots[None,:]<32) | (slots[None,:]>=ranks[:,None]-31)
                visible=slots[None,:]<=ranks[:,None]
                selected=(~streaming[:,None,None] | window[None,:,:]) & visible[None,:,:]
                mass=causal_mass[None,first:end,:]*selected
                prob=arithmetic.probabilities(scores,mass)
                if not torch.equal(prob.cpu(),stored_prob[:,first:end].to(torch.int64)):
                    raise ValueError(f'Probability differs in rows {first}..{end-1}')
                acc=(prob[:,:,:,None]*values[:,None,:,:]).sum(2).cpu()
                if not torch.equal(acc,stored_raw[:,first:end].to(torch.int64)):
                    raise ValueError(f'Raw accumulator differs in rows {first}..{end-1}')
                heads_per_row=selected.sum(2).cpu().tolist()
                nonunit=(mass>1).sum((0,2)).cpu().tolist()
                for j,rank in enumerate(range(first,end)):
                    row=acc[:,j].tolist()
                    common,codes=context_reference(row,head_units,coefficients['weight_exponents'],coefficients['output_exponents'])
                    if common!=ref['output_input_exponents'][rank] or codes!=stored_codes[rank].tolist():
                        raise ValueError(f'Published context differs at row {rank}')
                    for h,vector in enumerate(row):
                        raw_file.write(f'{packed(vector,32):0512x}\n')
                        code_file.write(f'{packed(codes[h*64:h*64+64],8):0128x}\n')
                    unit_file.write(f'{common&1023:03x}\n')
                    lengths=[x[j] for x in heads_per_row]
                    pairs=sum(lengths);queries=sum((n+31)//32 for n in lengths)
                    reports.append(dict(rank=rank,original_position=positions[rank],common_unit=common,
                                        pairs=pairs,nonunit_sizes=nonunit[j],query_reloads=queries,cache_reads=2*pairs+queries))
        artifacts={p.name:digest(p) for p in stage.iterdir()}
        result=dict(schema='trained_causal_all_row_reference_v1',layer=19,rows=281,heads=32,lanes=64,
                    gpu=torch.cuda.get_device_name(),cuda_peak_bytes=torch.cuda.max_memory_allocated(),
                    receipt_sha256=RECEIPT_SHA,window_reference_sha256=ROW_SHA,
                    visible_sizes=len(triangular),matched_probability_entries=32*281*281,
                    matched_raw_lanes=32*281*64,matched_output_bytes=32*281*64,
                    selected_pairs=sum(r['pairs'] for r in reports),total_cache_reads=sum(r['cache_reads'] for r in reports),
                    rows_detail=reports,artifact_sha256=artifacts,
                    inputs='Captured trained projected vectors, trained head decisions and original image merge mapping.')
        (stage/'reference.json').write_text(json.dumps(result,indent=2)+'\n')
        stage.rename(out)
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out',type=Path,required=True)
    result=prepare(parser.parse_args().out)
    print('Compared',result['matched_probability_entries'],'probability entries and',result['matched_output_bytes'],'context bytes.')
