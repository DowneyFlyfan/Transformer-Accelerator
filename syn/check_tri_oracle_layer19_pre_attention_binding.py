"""Check the physical image PRE inputs against the trained 281-token QKV fixture.

Run on the host after registering this experiment. Exit 2 preserves evidence of
an exact mismatch. The generated inputs support an isolated hardware test with
the layer-18 merger context restored; no hardware result is inferred.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import time
import types


ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".cache"
FRAME = CACHE / "late_clipping_20261121/frame_integration"
INTEGER = FRAME / "current_integer_attention_fixed_scales_v2"
MERGER = FRAME / "current_merger_sign_capture_v2"
IMAGE = CACHE / "retained_image_output_reference_v2/fixture"
QKV = CACHE / "full281_native_v1/fixture"
HIDDEN = 2048
LAYERS = 22
LAYER = 19
GRID = 576
START = 5


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read(path, digest, sources):
    data = path.read_bytes()
    require(sha(data) == digest, f"Input digest mismatch: {path}")
    sources[str(path.relative_to(ROOT))] = digest
    return data


def checked_module(path, digest, sources):
    module = types.ModuleType(path.stem)
    exec(compile(read(path, digest, sources), str(path), "exec"), module.__dict__)
    return module


def roots(origins):
    return [i for i, root in enumerate(origins) if root == i]


def gain_words(sources):
    gain_archive = read(FRAME / "all22_float_residual_profile_v1/profile/norm_gains_f32_le.bin",
                        "51447d85358bb8e7f1b5ebec2d964e571655eee220651673ec7c2c48ee1e6b8a", sources)
    offset = 311296  # language_model.model.layers.19.input_layernorm.weight
    gain_float = gain_archive[offset:offset + HIDDEN * 4]
    require(sha(gain_float) == "86b822cb687984ebd66d35777a28c35fe07050ffcde3ddfea5a2d32643ab401f",
            "Wrong layer-19 PRE gain")
    # Binary32 -> binary64 is exact. Scaling by a power of two preserves its
    # 24-bit significand. Adding one half and truncating implements ties away.
    unit = -22
    gain = []
    for value, in struct.iter_unpack("<f", gain_float):
        magnitude = math.floor(math.ldexp(abs(value), -unit) + 0.5)
        gain.append(-magnitude if value < 0 else magnitude)
    physical = b"".join(x.to_bytes(3, "little", signed=True) for x in gain)
    require(sha(physical) == "03082219eb42ed3edc39fc6debe871b2283c69a89b914088eba4dbf47bdac61a",
            "Encoded gain differs from independently recorded checkpoint bytes")
    return gain, unit, physical


def same_dyadic(left, left_unit, right, right_unit):
    common = min(left_unit, right_unit)
    return left << (left_unit-common) == right << (right_unit-common)


def difference(counter, name, details):
    item = counter.setdefault(name, {"count": 0, "first": details})
    item["count"] += 1


def check(output, epoch):
    start = time.monotonic()
    require(0 <= epoch <= 65535, "Epoch must fit 16 bits")
    output = output.resolve()
    require(output.is_relative_to(CACHE.resolve()) and not output.exists(),
            "Choose a fresh run output under the project .cache directory")
    sources = {}
    native = json.loads(read(QKV / "fixture.json",
        "1283c9e7566a897c9325fedb1e7dcacd1f30121b4e011f23d85dd2519cb4a7e4", sources))
    image = json.loads(read(IMAGE / "reference.json",
        "89fa8db667e7a84c95a396e742ce878eea810c120f9e5a7cb57eda060ce16a4c", sources))
    receipt = json.loads(read(INTEGER / "receipt.json", native["receipt_sha256"], sources))
    recorded = json.loads(read(MERGER / "receipt.json",
        "d2ea0dff0fdb462534cf61a9283135f272eeb902cbd49ff39144750f03fbe1dd", sources))
    trace_ops = checked_module(MERGER / "merger_trace.py",
        "47759207bcc30573c8fd1974e4de188fb6782633671ecb4b460704a69c073380", sources)
    trace = trace_ops.trace_from_json(json.loads(read(
        MERGER / "merger_trace.json", recorded["merger_trace_sha256"], sources)))
    trace_ops.validate_trace(trace, layers=LAYERS)
    previous = trace[LAYER-1]["origins"]
    captured_map = trace[LAYER]["origins"]
    input_roots = roots(previous)
    rows = image["rows"]
    require(input_roots == roots(captured_map) == [r["root"] for r in rows] and len(rows) == 241,
            "An image removed at layer 19 cannot be reconstructed from its post-selection capture")
    require(all(r["rank"] == i and r["query"] == START+i and r["position"] == START+r["root"]
                for i, r in enumerate(rows)), "Reference rank, original root or slot mismatch")
    require(recorded["questionId"] == receipt["questionId"] and
            str(image["question_id"]) == str(receipt["questionId"]) and
            image["image_id"] == recorded["imageId"] == receipt["imageId"] and
            image["layer"] == receipt["layer"] == native["layer"] == LAYER and
            receipt["retained_tokens"] == 281, "Frame identity mismatch")
    raw = read(IMAGE / "source_RAW.bin", image["sha256"]["source_RAW.bin"], sources)
    meta = read(IMAGE / "source_metadata.bin", image["sha256"]["source_metadata.bin"], sources)
    q32 = read(INTEGER / "data/residual_q32.bin", receipt["files"]["data/residual_q32.bin"]["sha256"], sources)
    qkv = read(INTEGER / "data/activation.bin", receipt["files"]["data/activation.bin"]["sha256"], sources)
    words = read(QKV / "activation.hex", native["files"]["activation.hex"], sources)
    require(b"".join(bytes.fromhex(word.decode())[::-1] for word in words.splitlines()) == qkv,
            "QKV reference does not match native memory contents")
    require((len(raw), len(meta), len(q32), len(qkv), len(receipt["activation_exponents"])) ==
            (241*HIDDEN*4, 241*16, 281*HIDDEN*8, 281*HIDDEN, 281), "Frame dimensions mismatch")
    common_unit = max(receipt["activation_exponents"])
    packed_bias = read(QKV / "bias.hex", native["files"]["bias.hex"], sources)
    biases = [int(line, 16) for line in packed_bias.splitlines()]
    require(biases == receipt["projection_biases"] == [common_unit-e for e in receipt["activation_exponents"]]
            and all(0 <= b < 64 for b in biases), "Native QKV shift bias disagrees with the frame units")
    q32_unit = receipt["residual_scale_power"] - 32
    require(q32_unit == image["q32_physical_unit"], "Residual physical unit mismatch")
    math_ref = checked_module(FRAME / "wide24_input_normalizer_checkpoint576_v1/reviewer_math_v1.py",
        "2dd9296b8f4657f6556c5498cbeaf8939fc35377e2d9fb81295f645eedac9feb", sources)
    gain, gain_unit, physical_gain = gain_words(sources)
    new_meta = bytearray()
    all_codes = bytearray()
    all_units = []
    integer_signs = {}
    diffs = {}
    for r in rows:
        rank, slot, root, unit = (r[k] for k in ("rank", "query", "root", "source_unit"))
        packet = int.from_bytes(meta[rank*16:(rank+1)*16], "little")
        identity = image["source_epoch"] << 107 | LAYER << 102 | r["position"] << 92 | rank << 82 | root << 72
        require(-32 <= unit <= 0, "Unsupported archived RAW unit")
        epsilon = ((1 << (16-2*unit)) + 50000) // 100000
        require(packet == identity | ((unit & 255) << 64) | epsilon, f"Bad source metadata at rank {rank}")
        new_meta.extend(((packet & ((1 << 107)-1)) | (epoch << 107)).to_bytes(16, "little"))
        values = struct.unpack_from("<2048i", raw, rank*HIDDEN*4)
        original = struct.unpack_from("<2048q", q32, slot*HIDDEN*8)
        require(all(same_dyadic(a, unit, b, q32_unit) for a, b in zip(values, original)),
                f"Image RAW archive differs from original signed35 residual at rank {rank}")
        normalized = math_ref.normalize24(values, gain, epsilon, gain_unit)
        codes = bytes(v & 255 for v in normalized["codes"])
        all_codes.extend(codes)
        all_units.append(normalized["activation_exponent"])
        if all_units[-1] != receipt["activation_exponents"][slot]:
            difference(diffs, "activation_exponents", [rank, root, all_units[-1], receipt["activation_exponents"][slot]])
        expected = qkv[slot*HIDDEN:(slot+1)*HIDDEN]
        for lane, (actual, wanted) in enumerate(zip(codes, expected)):
            if actual != wanted:
                difference(diffs, "activation_lanes", [rank, root, lane, normalized["codes"][lane],
                                                        int.from_bytes(expected[lane:lane+1], "little", signed=True)])
        signs = sum(1 << i for i, bit in enumerate(normalized["normalized_negative"]) if bit)
        integer_signs[root] = signs
        changed = signs ^ trace[LAYER]["signs"][root]
        if changed:
            low_lane = (changed & -changed).bit_length()-1
            difference(diffs, "sign_rows", [rank, root, low_lane])
            diffs["sign_rows"]["changed_lanes"] = diffs["sign_rows"].get("changed_lanes", 0) + changed.bit_count()

    # Reconstruct each original patch in raster order. Old aliases inherit
    # their newly assigned representative. Above has priority over left.
    derived = []
    for i, old in enumerate(previous):
        if i != old:
            derived.append(derived[old])
            continue
        candidates = ([derived[i-24]] if i >= 24 else []) + ([derived[i-1]] if i % 24 else [])
        derived.append(next((k for k in candidates if (integer_signs[i] ^ integer_signs[k]).bit_count() <= 512), i))
    for i, (observed, wanted) in enumerate(zip(derived, captured_map)):
        if observed != wanted:
            difference(diffs, "origin_map_entries", [i, observed, wanted])

    artifacts = {
        "pre_image_raw32.bin": raw, "pre_metadata.bin": bytes(new_meta), "pre_gain24.bin": physical_gain,
        "prior_origin_map_u16.bin": struct.pack("<576H", *previous),
        "expected_pre_origin_map_u16.bin": struct.pack("<576H", *derived),
        "expected_pre_input_order_codes_i8.bin": bytes(all_codes),
        "expected_pre_input_order_units_i16.bin": struct.pack(f"<{len(all_units)}h", *all_units),
    }
    compatible = not any(k in diffs for k in ("activation_lanes", "activation_exponents", "origin_map_entries"))
    report = dict(layer=LAYER, question=receipt["questionId"], image=receipt["imageId"], epoch=epoch,
                  prior_roots=len(input_roots), computed_retained_images=len(roots(derived)),
                  fixture_retained_images=len(rows), checked_image_lanes=len(all_codes),
                  data_differences=diffs, compatible_image_qkv_and_map=compatible, all_signs_match="sign_rows" not in diffs,
                  hardware_verified=False, prior_map_source="Captured layer-18 software history",
                  raw_image_offset_bytes=START*HIDDEN*4, gamma_exponent=gain_unit, image_start=START,
                  qkv_frame_common_activation_unit=common_unit,
                  original_scope="Layer-19 image normalization only; 40 text tokens outside comparison",
                  sources=sources, artifacts={k:sha(v) for k,v in artifacts.items()},
                  wall_seconds=time.monotonic()-start)
    output.mkdir(parents=True)
    for name, data in artifacts.items():
        (output / name).write_bytes(data)
    (output / "result.json").write_text(json.dumps(report, indent=2)+"\n")
    print(json.dumps({k:report[k] for k in ("computed_retained_images", "checked_image_lanes",
                    "data_differences", "compatible_image_qkv_and_map", "all_signs_match", "wall_seconds")}))
    return 0 if compatible and not diffs else 2


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--epoch", type=lambda x:int(x, 0), default=0x42F1)
    args = parser.parse_args()
    raise SystemExit(check(args.out, args.epoch))
