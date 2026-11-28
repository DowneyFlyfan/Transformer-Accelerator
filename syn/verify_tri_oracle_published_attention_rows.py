"""Replay trained output projection and residual arithmetic from Xcelium's published lanes."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np

from prepare_tri_oracle_context_spool_vectors import context_reference
from prepare_tri_oracle_qkv_cache_path_fixture import FRAME, HIDDEN, RECEIPT_SHA, SOURCE, TOKENS, closed
from run_tri_oracle_committed_frame_row import FRAME_SHA, ROW_SHA


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_outputs(native, first, stop):
    result = json.loads((native / 'qualification.json').read_bytes())
    command = json.loads((native / 'command.json').read_bytes())
    observed = result['observed']
    if not (result['passed'] and result['native']['exit'] == 0 and result['size_fault_mode'] == 0
            and (command['frame_manifest'], command['row_manifest']) == (FRAME_SHA, ROW_SHA)
            and (command['first_row'], command['exclusive_stop_row']) == (first, stop)
            and (observed['first'], observed['stop']) == (first, stop)
            and observed['accepted_frame_writes'] == TOKENS * 40):
        raise ValueError('Expected the completed native interval from the trained frame')
    payload = (native / 'published_lanes.bin').read_bytes()
    stride = HIDDEN * 5
    rows = observed['rows']
    if (len(payload) != (stop - first) * stride or digest(payload) != observed['payload_sha256']
            or [row['rank'] for row in rows] != list(range(first, stop))):
        raise ValueError('Incomplete or changed published attention interval')
    for index, row in enumerate(rows):
        if digest(payload[index * stride:(index + 1) * stride]) != row['payload_sha256']:
            raise ValueError(f"Published data changed at row {row['rank']}")
    lanes = np.frombuffer(payload, dtype=[('raw', '<i4'), ('code', 'i1')]).reshape(stop - first, HIDDEN)
    return lanes, rows, observed['payload_sha256']


def rounded(value, shifts, bits):
    magnitude = (np.abs(value) + (np.int64(1) << (shifts - 1))) >> shifts
    return np.clip(np.where(value < 0, -magnitude, magnitude), -(1 << (bits - 1)), (1 << (bits - 1)) - 1)


def replay(native, first, stop):
    import torch

    lanes, rows, payload_sha = read_outputs(native, first, stop)
    receipt = json.loads(closed(SOURCE / 'receipt.json', RECEIPT_SHA)[0])
    coeff_sha = '17bc89ab270fcf7fb208aeb5c95325330bd2e17f9bca01a9143b7daef098289f'
    coefficients = json.loads(closed(FRAME / 'context_output_projection_fixture_v1/receipt.json', coeff_sha)[0])
    if receipt['imageId'] != 'n54424' or receipt['layer'] != 19 or receipt['output_exponents'] != coefficients['output_exponents']:
        raise ValueError('Wrong captured output configuration')

    input_hashes = {}

    def trained(name, dtype, shape):
        path = 'data/' + name + '.bin'
        sha = receipt['files'][path]['sha256']
        data = closed(SOURCE / path, sha)[0]
        input_hashes[path] = sha
        return np.frombuffer(data, dtype=dtype).reshape(shape)

    value_units = [receipt['projection_output_exponents'][36 + head // 8] for head in range(32)]
    weight_units = coefficients['weight_exponents']
    output_units = coefficients['output_exponents']
    common_units = []
    for index, row in enumerate(rows):
        raw = lanes['raw'][index].reshape(32, 64)
        common, codes = context_reference(raw.tolist(), value_units, weight_units, output_units)
        if common != receipt['output_input_exponents'][row['rank']] or codes != lanes['code'][index].tolist():
            raise ValueError(f"Raw-to-code calibration differs at row {row['rank']}")
        common_units.append(common)

    # The only projection activation comes from the bytes published by the simulated memory port.
    activations = np.ascontiguousarray(lanes['code'])
    weights = trained('output_weights', 'i1', (HIDDEN, HIDDEN))
    # The installed GPU kernel requires more than 16 rows and an eight-row multiple.
    kernel_rows = max(24, len(rows) + (-len(rows) % 8))
    padded = np.pad(activations, ((0, kernel_rows - len(rows)), (0, 0)))
    left = torch.from_numpy(padded).to('cuda')
    right = torch.from_numpy(weights.copy()).to('cuda').T
    dots = torch._int_mm(left, right)[:len(rows)].cpu().numpy()
    # Even the sum of absolute products is <= 2048 * 128**2, so binary64 sums are exact.
    np.testing.assert_array_equal(dots, activations.astype(np.float64) @ weights.astype(np.float64).T)
    shifts = np.asarray(output_units) - np.asarray(weight_units) - np.asarray(common_units)[:, None]
    if shifts.min() < 1 or shifts.max() > 48:
        raise ValueError('Unsupported trained output shift')
    output = rounded(dots.astype(np.int64).reshape(-1, 32, 64), shifts[:, :, None], 8)
    output = output.reshape(len(rows), HIDDEN).astype(np.int8)
    np.testing.assert_array_equal(output, trained('output_codes', 'i1', (TOKENS, HIDDEN))[first:stop])

    # Add the independent, captured pre-attention input at the residual boundary.
    residual_in = trained('residual_q32', '<i8', (TOKENS, HIDDEN))[first:stop]
    residual_shifts = np.asarray(output_units) + 26 - receipt['residual_scale_power']
    if (residual_shifts.tolist() != receipt['residual_projection_shifts']
            or residual_shifts.min() < 0 or residual_shifts.max() > 31):
        raise ValueError('Unsupported residual scale')
    summed = residual_in + (output.astype(np.int64) << np.repeat(residual_shifts + 6, 64))
    residual = rounded(summed, 6, 29).astype('<i4')
    normalization_input = rounded(summed, 19, 16).astype('<i2')
    np.testing.assert_array_equal(residual, trained('residual_q26', '<i4', (TOKENS, HIDDEN))[first:stop])
    np.testing.assert_array_equal(normalization_input, trained('normalization_q13', '<i2', (TOKENS, HIDDEN))[first:stop])
    return dict(image=receipt['imageId'], layer=19, first=first, stop=stop,
                original_positions=[r['original_position'] for r in rows],
                checked_values_per_stage=int(output.size), common_units=common_units,
                native_payload_sha256=payload_sha, capture_sha256=RECEIPT_SHA, coefficients_sha256=coeff_sha,
                inputs_sha256=input_hashes, gpu=torch.cuda.get_device_name(),
                gpu_peak_bytes=torch.cuda.max_memory_allocated(), gpu_dot_sha256=digest(dots.astype('<i4').tobytes()),
                output_code_sha256=digest(output.tobytes()), residual_sha256=digest(residual.tobytes()),
                normalization_input_sha256=digest(normalization_input.tobytes()),
                scope='Xcelium raw attention and signed code bytes feed host output projection and residual checks.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native', type=Path, required=True)
    parser.add_argument('--first', type=int, required=True)
    parser.add_argument('--stop', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    if not 0 <= args.first < args.stop <= TOKENS or args.out.exists():
        parser.error('Select a valid interval and fresh output file')
    result = replay(args.native, args.first, args.stop)
    with args.out.open('x') as file:
        file.write(json.dumps(result, indent=2) + '\n')
