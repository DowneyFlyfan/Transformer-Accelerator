"""Build a comparison-only 281-token, layer-19 query/key/value projection reference."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile

import numpy as np
import torch

from prepare_tri_oracle_qkv_cache_path_fixture import INPUTS_SHA, RECEIPT_SHA, ROOT, SOURCE, closed

TOKENS, HIDDEN, HEADS, LANES = 281, 2048, 40, 64
BATCH = 16


def digest(data):
    return hashlib.sha256(data).hexdigest()


def build(destination):
    if Path.cwd() != ROOT or Path('/.dockerenv').exists():
        raise ValueError('Run on the host from the project root.')
    destination = destination.resolve()
    if destination.exists() or not destination.is_relative_to((ROOT / '.cache').resolve()):
        raise ValueError('Choose a new output directory under the project cache.')
    destination.parent.mkdir(parents=True, exist_ok=True)
    host_free = int(next(row.split()[1] for row in Path('/proc/meminfo').read_text().splitlines()
                         if row.startswith('MemAvailable:'))) * 1024
    if host_free < 4 * 1024**3 or not torch.cuda.is_available() or torch.cuda.mem_get_info()[0] < 1024**3:
        raise RuntimeError('The reference requires host and graphics memory headroom.')

    receipt = json.loads(closed(SOURCE / 'receipt.json', RECEIPT_SHA)[0])
    closed(SOURCE / 'inputs.json', INPUTS_SHA)
    if (receipt['layer'], receipt['retained_tokens']) != (19, TOKENS):
        raise ValueError('Unexpected captured layer or frame length.')

    input_hashes = {}
    def load(name, dtype, shape):
        filename = 'data/' + name + '.bin'
        record = receipt['files'][filename]
        data, _ = closed(SOURCE / filename, record['sha256'])
        if len(data) != record['bytes']:
            raise ValueError(filename)
        input_hashes[filename] = record['sha256']
        return np.frombuffer(data, dtype=dtype).reshape(shape)

    activations = load('activation', 'i1', (TOKENS, HIDDEN))
    weights = load('weights', 'i1', (HEADS * LANES, HIDDEN))
    cos = load('cos', '<i2', (TOKENS, LANES // 2)).astype(np.int64)
    sin = load('sin', '<i2', (TOKENS, LANES // 2)).astype(np.int64)
    captured = load('projected', 'i1', (HEADS, TOKENS, LANES))
    biases = np.asarray(receipt['projection_biases'], dtype=np.int64)
    base_shifts = np.asarray(receipt['projection_base_shifts'], dtype=np.int64)
    exponents = receipt['projection_output_exponents']
    if (biases.shape != (TOKENS,) or base_shifts.shape != (HEADS,) or len(exponents) != HEADS
            or any(not -256 <= v < 256 for v in exponents) or np.any((biases < 0) | (biases > 63))):
        raise ValueError('Invalid projection metadata.')

    # Align the GPU row count for integer matrix multiplication. Padding is never published.
    padded = np.pad(activations, ((0, -TOKENS % 8), (0, 0)))
    left = torch.from_numpy(padded).to('cuda')
    right = torch.from_numpy(weights.copy()).to('cuda').T
    gpu_dots = torch._int_mm(left, right)[:TOKENS].cpu().numpy()
    # Every partial sum has magnitude <= 2048 * 128**2, so binary64 is integer-exact.
    cpu_dots = activations.astype(np.float64) @ weights.astype(np.float64).T
    if not np.array_equal(gpu_dots, cpu_dots):
        raise ValueError('CPU and GPU disagree on a raw signed dot product.')
    dots = gpu_dots.reshape(TOKENS, HEADS, LANES).transpose(1, 0, 2).astype('<i4', order='C')
    work = dots.astype(np.int64)
    low, high = work[:36, :, :LANES//2], work[:36, :, LANES//2:]
    rotated = work.copy()
    rotated[:36, :, :LANES//2] = low * cos - high * sin
    rotated[:36, :, LANES//2:] = high * cos + low * sin
    shifts = base_shifts[:, None, None] + biases[None, :, None]
    if np.any(shifts <= 0) or np.any(shifts >= 63) or np.any(np.abs(rotated) >= 2**48):
        raise ValueError('Captured row exceeds the rotary or shift range.')
    rounded = (np.abs(rotated) + (np.int64(1) << (shifts - 1))) >> shifts
    projected = np.clip(np.where(rotated < 0, -rounded, rounded), -128, 127).astype(np.int8)
    if not np.array_equal(projected, captured):
        raise ValueError('Full-frame rotary and requantization differ from captured projection codes.')

    batches = []
    for start in range(0, TOKENS, BATCH):
        end = min(TOKENS, start+BATCH)
        batches.append(dict(first_slot=start, tokens=end-start, activation_byte_offset=start*HIDDEN,
                            shift_biases=biases[start:end].tolist(),
                            dot_sha256=digest(dots[:, start:end].tobytes()),
                            projected_sha256=digest(projected[:, start:end].tobytes())))
    with tempfile.TemporaryDirectory(dir=destination.parent) as stage_dir:
        stage = Path(stage_dir)/'frame'
        stage.mkdir()
        raw = dots.tobytes()
        (stage/'raw_head_token_lane.i32le').write_bytes(raw)
        manifest = dict(schema='trained_full_qkv_host_reference_v1', layer=19, image=receipt['imageId'],
                        tokens=TOKENS, heads=HEADS, lanes=LANES, hidden=HIDDEN,
                        capture=str(SOURCE.relative_to(ROOT)), receipt_sha256=RECEIPT_SHA,
                        input_manifest_sha256=INPUTS_SHA, input_sha256=input_hashes,
                        raw_dot_count=dots.size, exact_integer_multiply_adds=dots.size*HIDDEN,
                        raw_dot_sha256=digest(raw), projected_sha256=digest(projected.tobytes()),
                        projection_base_shifts=base_shifts.tolist(), projection_output_exponents=exponents,
                        batches=batches, graphics_processor=torch.cuda.get_device_name(),
                        peak_tensor_bytes=torch.cuda.max_memory_allocated(), host_available_bytes_before=host_free,
                        scope='CPU/GPU comparison and hardware test vectors only. No chip execution.')
        (stage/'reference.json').write_text(json.dumps(manifest, indent=2)+'\n')
        os.rename(stage, destination)
    print(f'Verified {dots.size} signed dots and projected bytes across {len(batches)} batches.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True)
    build(parser.parse_args().out)
