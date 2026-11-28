"""Encode real projection inputs and independent full-frame comparison data for Xcelium."""
import argparse
import hashlib
import json
import tempfile
from pathlib import Path

from prepare_tri_oracle_qkv_cache_path_fixture import ROOT, SOURCE, RECEIPT_SHA, closed, packed
from prepare_tri_oracle_qkv_tensor_operands import ROW_BYTES, encode_and_verify, traffic


# Independent integer matrix products on the host processor and graphics processor
# agreed on this head-major, little-endian raw accumulator capture.
RAW_DOT_SHA256 = "85d844e5f27de258ef5337ff07ce886661a02d2fa8ee82afbc1547397c055894"


def words(path, data, width):
    """Input is little-endian lane order; the first byte belongs in the lowest simulation bits."""
    if len(data) % width:
        raise ValueError(f'Incomplete {width}-byte word')
    with path.open('x') as out:
        for start in range(0, len(data), width):
            out.write(data[start:start+width][::-1].hex() + '\n')


def prepare(reference, destination):
    meta = json.loads((reference/'reference.json').read_text())
    receipt = json.loads(closed(SOURCE/'receipt.json', RECEIPT_SHA)[0])
    identity = (meta['schema'], meta['receipt_sha256'], meta['image'], meta['layer'], meta['tokens'],
                meta['heads'], meta['lanes'], meta['hidden'], meta['raw_dot_sha256'], meta['raw_dot_count'])
    if identity != ('trained_full_qkv_host_reference_v1', RECEIPT_SHA, 'n54424', 19, 281,
                    40, 64, 2048, RAW_DOT_SHA256, 719360) or len(meta['batches']) != 18:
        raise ValueError('Expected the complete 281-token layer-19 trained reference.')
    def operand(name):
        key = f'data/{name}.bin'
        sha = receipt['files'][key]['sha256']
        if meta['input_sha256'][key] != sha:
            raise ValueError(key)
        return closed(SOURCE/key, sha)[0]

    activation, weight = operand('activation'), operand('weights')
    expected = operand('projected')
    raw = closed(reference/'raw_head_token_lane.i32le', meta['raw_dot_sha256'])[0]
    if len(raw) != 4*len(expected) or len(expected) != 281*40*64:
        raise ValueError('Incorrect reference dimensions.')
    if meta['projection_base_shifts'] != receipt['projection_base_shifts'] or meta['projection_output_exponents'] != receipt['projection_output_exponents']:
        raise ValueError('Projection scales disagree with the capture.')
    dest = destination.resolve()
    if dest.exists() or not dest.is_relative_to((ROOT/'.cache').resolve()):
        raise ValueError('Use a fresh project-cache output.')
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
        stage = Path(scratch)/'frame'
        stage.mkdir()
        encode_and_verify(stage/'activation.hex', activation)
        encode_and_verify(stage/'weights.hex', weight)
        words(stage/'angles_cos.hex', operand('cos'), 64)
        words(stage/'angles_sin.hex', operand('sin'), 64)
        words(stage/'expected.hex', expected, 64)
        words(stage/'raw.hex', raw, 256)
        units = packed(receipt['projection_output_exponents'], 9)
        shifts = packed(receipt['projection_base_shifts'], 6)
        (stage/'constants.hex').write_text(f'{shifts:090x}\n{units:090x}\n')
        biases = receipt['projection_biases']
        if len(biases) != 281 or any(not 0 <= value <= 63 for value in biases):
            raise ValueError('Expected one six-bit shift bias per trained slot.')
        (stage/'bias.hex').write_text(''.join(f'{n:02x}\n' for n in biases))
        batches = []
        for first in range(0, 281, 16):
            end = min(281, first+16)
            previous = meta['batches'][first//16]
            if (first, end-first, biases[first:end]) != (previous['first_slot'], previous['tokens'], previous['shift_biases']):
                raise ValueError(f'Batch metadata mismatch at {first}')
            expected_traffic = traffic(activation[first*ROW_BYTES:end*ROW_BYTES], first)
            batches.append(dict(first_slot=first, tokens=end-first, counts=expected_traffic['counts'],
                                ordered_header_sha256=expected_traffic['ordered_header_sha256']))
        files = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in stage.iterdir()}
        result = dict(schema='full281_projection_simulation_v1', layer=19, cpu_gpu_reference_sha256=meta['raw_dot_sha256'],
                      receipt_sha256=RECEIPT_SHA, files=files, batches=batches)
        (stage/'fixture.json').write_text(json.dumps(result, indent=2)+'\n')
        stage.rename(dest)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--reference', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    result = prepare(args.reference, args.out)
    print(f'Encoded {len(result["batches"])} trained projection batches.')
