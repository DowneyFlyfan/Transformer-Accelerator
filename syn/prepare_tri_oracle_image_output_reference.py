"""Prepare layer-19 image-row output projection and residual references for Xcelium.

Binary files contain contiguous retained image ranks, with channels in ascending
order and multi-byte integers little-endian. Metadata uses the same rank order.
The first binary row corresponds to compact query 5, independently of the
base address the consumer programs for the full prompt.
"""
import argparse
import hashlib
import json
import time
from pathlib import Path

import numpy as np
import torch

from prepare_tri_oracle_calibrated_raw32_lane_vectors import recode
from prepare_tri_oracle_qkv_cache_path_fixture import FRAME, HIDDEN, RECEIPT_SHA, ROOT, SOURCE, TOKENS, closed
from verify_tri_oracle_published_attention_rows import rounded


def metadata(epoch, rank, position, row):
    unit = row["selected_unit"]
    word = (epoch << 107 | 19 << 102 | position << 92 | rank << 82 |
            (position - 5) << 72 | (unit & 255) << 64 | row["epsilon_q16"])
    return word.to_bytes(16, "little")


def prepare(output, native):
    start = time.monotonic()
    inputs = {}

    def read(path, digest):
        data, info = closed(path, digest)
        inputs[str(path.relative_to(ROOT))] = info["sha256"]
        return data

    capture = json.loads(read(SOURCE / "receipt.json", RECEIPT_SHA))
    coefficients = json.loads(read(FRAME / "context_output_projection_fixture_v1/receipt.json",
                                   "17bc89ab270fcf7fb208aeb5c95325330bd2e17f9bca01a9143b7daef098289f"))
    prior = json.loads(read(ROOT / ".cache/causal_all_rows_v1/downstream_host_full.json",
                            "d7434c3828c1e9a5fa4062284081b3b0a458ee94eb0694db2f3d41fbd01c5842"))
    first_dir = ROOT / ".cache/attention_post_output_v1/image_raw_boundary_v2"
    first = json.loads(read(first_dir / "boundary.json",
                            "5646ad9b97a77acac236e88830f3e236f7d1ec8ccbb3dda869af5aa88794d105"))

    def trained(name, dtype, shape):
        key = f"data/{name}.bin"
        return np.frombuffer(read(SOURCE / key, capture["files"][key]["sha256"]), dtype).reshape(shape)

    activations = trained("output_input", "i1", (TOKENS, HIDDEN))
    # Native writes only check the reference input. Expected results come from the trained capture.
    native_bytes = read(native, capture["files"]["data/output_input.bin"]["sha256"])
    np.testing.assert_array_equal(activations.ravel(), np.frombuffer(native_bytes, "i1"))
    weights = trained("output_weights", "i1", (HIDDEN, HIDDEN))
    weight_units = coefficients["weight_exponents"]
    output_units = coefficients["output_exponents"]
    if output_units != capture["output_exponents"] or capture["residual_scale_power"] != 6:
        raise ValueError("Output calibration or captured residual scale differs")
    shifts = np.asarray(output_units) - np.asarray(weight_units) - np.asarray(capture["output_input_exponents"])[:, None]
    if shifts.min() < 1 or shifts.max() > 48:
        raise ValueError("Unsupported projection shift")
    padded = np.pad(activations, ((0, -TOKENS % 8), (0, 0)))
    dots = torch._int_mm(torch.from_numpy(padded).cuda(), torch.from_numpy(weights.copy()).cuda().T)
    dots = dots[:TOKENS].cpu().numpy().astype("<i4")
    codes = rounded(dots.astype(np.int64).reshape(TOKENS, 32, 64), shifts[:, :, None], 8)
    codes = codes.astype("i1").reshape(TOKENS, HIDDEN)
    np.testing.assert_array_equal(codes, trained("output_codes", "i1", codes.shape))
    # Every archived interval was independently tested against exact CPU matrix multiplication.
    positions = []
    for interval in prior["intervals"]:
        begin, end = interval["first"], interval["stop"]
        if begin != len(positions) or end - begin != len(interval["original_positions"]):
            raise ValueError("Discontinuous frame reference")
        if hashlib.sha256(dots[begin:end].tobytes()).hexdigest() != interval["gpu_dot_sha256"]:
            raise ValueError(f"Projection dots differ at interval {begin}:{end}")
        positions.extend(interval["original_positions"])
    image = [(query, pos) for query, pos in enumerate(positions) if 5 <= pos < 581]
    if (len(positions) != TOKENS or positions != sorted(set(positions)) or
            [query for query, _ in image] != list(range(5, 246))):
        raise ValueError("Expected 241 image tokens between the text prefix and suffix")
    residual = trained("residual_q32", "<i8", (TOKENS, HIDDEN))
    bypass = trained("residual_q26", "<i4", residual.shape)
    normalization = trained("normalization_q13", "<i2", residual.shape)
    unit_q32 = capture["residual_scale_power"] - 32
    groups = np.repeat(output_units, 64).tolist()
    records, blobs = [], {}
    inexact_source_lanes = 0
    for rank, (query, pos) in enumerate(image):
        original = residual[query].tolist()
        source = recode(original, unit_q32)
        unit = source["selected_unit"]
        common = min(unit, min(output_units))
        sums = [(raw << (unit - common)) + (code << (group_unit - common))
                for raw, code, group_unit in zip(source["codes"], codes[query].tolist(), groups)]
        target = recode(sums, common)
        # Convert the serialized signed32 row back to the trained capture's
        # physical unit, requiring exact divisibility on this particular frame.
        target_codes = np.array(target["codes"], dtype="<i4")
        shift = target["selected_unit"] - unit_q32
        encoded = target_codes.astype(np.int64)
        decoded = encoded << shift if shift >= 0 else encoded >> -shift
        if shift < 0:
            np.testing.assert_array_equal(decoded << -shift, encoded)
        exact_sum = residual[query] + (codes[query].astype(np.int64) << (np.asarray(groups) - unit_q32))
        np.testing.assert_array_equal(decoded, exact_sum)
        np.testing.assert_array_equal(rounded(decoded, 6, 29), bypass[query])
        np.testing.assert_array_equal(rounded(decoded, 19, 16), normalization[query])
        lowest = min(unit, unit_q32)
        inexact_source_lanes += sum((raw << (unit - lowest)) != (old << (unit_q32 - lowest))
                                    for raw, old in zip(source["codes"], original))
        fields = {
            "source_RAW": np.asarray(source["codes"], "<i4").tobytes(),
            "source_metadata": metadata(first["source_epoch_programmed"], rank, pos, source),
            "expected_O_raw": dots[query].tobytes(),
            "expected_O_codes": codes[query].tobytes(),
            "expected_POST_raw": target_codes.tobytes(),
            "expected_POST_metadata": metadata(first["target_epoch_programmed"], rank, pos, target),
        }
        for name, data in fields.items():
            if rank == 0:
                filename = name + ".hex"
                hex_words = read(first_dir / filename, first["artifacts"][filename]["sha256"]).splitlines()
                words = b"".join(bytes.fromhex(word.decode())[::-1] for word in hex_words)
                if words != data:
                    raise ValueError(f"First image row disagrees with the validated fixture in {name}")
            blobs.setdefault(name, bytearray()).extend(data)
        records.append(dict(rank=rank, query=query, position=pos, root=pos-5,
                            context_unit=capture["output_input_exponents"][query],
                            source_unit=unit, target_unit=target["selected_unit"]))
    output.mkdir(parents=True, exist_ok=False)
    artifacts = {}
    for name, data in blobs.items():
        filename = name + ".bin"
        (output / filename).write_bytes(data)
        artifacts[filename] = closed(output / filename, hashlib.sha256(data).hexdigest())[1]["sha256"]
    result = dict(layer=19, question_id=capture["questionId"], image_id=capture["imageId"],
                  source_epoch=first["source_epoch_programmed"], target_epoch=first["target_epoch_programmed"],
                  rows=records, checked_projection_dots=dots.size, checked_projection_codes=codes.size,
                  image_residual_lanes=len(image)*HIDDEN, inexact_source_lanes=inexact_source_lanes,
                  exact_post_lanes=len(image)*HIDDEN, matched_bypass_and_normalization_lanes=len(image)*HIDDEN,
                  q32_physical_unit=unit_q32, gpu=torch.cuda.get_device_name(),
                  gpu_peak_bytes=torch.cuda.max_memory_allocated(), inputs=inputs, sha256=artifacts,
                  wall_seconds=time.monotonic()-start, hardware_residual_verified=False)
    (output / "reference.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({k: v for k, v in result.items() if k not in ("rows", "inputs", "sha256")}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--native-codes", type=Path, required=True)
    args = parser.parse_args()
    if not args.output.resolve().is_relative_to(ROOT / ".cache") or args.output.exists():
        parser.error("Select a fresh output directory inside the project cache")
    prepare(args.output.resolve(), args.native_codes.resolve(strict=True))
