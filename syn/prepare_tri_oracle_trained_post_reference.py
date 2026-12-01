"""Derive the layer-19 image POST outputs from the trained residual and POST gain."""
import argparse
import json
import struct
import time
from pathlib import Path

import numpy as np

from check_tri_oracle_layer19_pre_attention_binding import (
    CACHE, FRAME, HIDDEN, IMAGE, LAYER, ROOT, START, checked_module, read, require, sha,
)

NATIVE = CACHE / "retained_two_row_cache_alias_v1/simulation"


def post_gain(sources):
    profile = FRAME / "all22_float_residual_profile_v1/profile"
    norms = json.loads(read(profile/"norms_v1.json",
        "48a24e002dc337718a3aa0e7f299b7daaa626efca141cb512c4b2ce239604d6f", sources))
    gain, = [r for r in norms["norms"] if r["layer"] == LAYER and r["role"] == "post_attention_layernorm"]
    archive = read(profile/"norm_gains_f32_le.bin",
        "51447d85358bb8e7f1b5ebec2d964e571655eee220651673ec7c2c48ee1e6b8a", sources)
    value = archive[gain["gain_offset"]:gain["gain_offset"]+gain["gain_bytes"]]
    require(sha(value) == gain["gain_sha256"] and gain["gain_shape"] == [HIDDEN] and gain["epsilon"] == 1e-5,
            "Wrong checkpoint normalization gain or epsilon")
    scalar = checked_module(FRAME/"raw_layer0_image_fixture_v1/reviewer_math_v1.py",
        "a184f8da44db92654a59662f3cfa191778d52094781a8ffc09dc4a96bed8669d", sources)
    encoded = scalar.encode(scalar.decode_f32(value, HIDDEN), 24)
    return encoded["codes"], encoded["exponent"]


def check_row(raw, gains, gain_unit, epsilon, row):
    """Check the exact integer result against an independent double-precision RMS calculation."""
    values = np.asarray(raw, dtype=np.float64)
    rms = np.sqrt(np.mean(values*values) + epsilon / 65536.)
    products = values * np.asarray(gains, dtype=np.float64) / rms
    peak = np.max(np.abs(products))
    shift = max(0, int(np.ceil(np.log2(peak / 127.)))) if peak else 0
    scaled = np.ldexp(products, -shift)
    # Near ties require the exact oracle. Refuse to count a close value as independent proof.
    require(np.min(np.abs(np.abs(scaled) % 1. - .5)) > 1e-10, "Ambiguous floating-point rounding at half")
    magnitudes = np.floor(np.abs(scaled) + .5)
    codes = np.copysign(magnitudes, scaled).clip(-128, 127).astype(np.int8)
    outliers = np.abs(values) > 3. * rms
    require(np.array_equal(codes, row["codes"]) and (gain_unit+shift if peak else 0) == row["activation_exponent"],
            "Independent activation codes or exponent differ")
    flags = [outliers, products < 0, outliers & (values < 0)]
    require(all(np.array_equal(flag, row[key]) for flag, key in zip(
        flags, ("outliers", "normalized_negative", "outlier_negative"))), "Independent feature flags differ")
    return codes.tobytes(), np.stack([np.packbits(f, bitorder="little") for f in flags], axis=1).tobytes()


def prepare(out):
    t0 = time.monotonic()
    require(out.is_relative_to(CACHE) and not out.exists(), "Choose a fresh project cache directory")
    sources = {}
    ref = json.loads(read(IMAGE/"reference.json",
        "89fa8db667e7a84c95a396e742ce878eea810c120f9e5a7cb57eda060ce16a4c", sources))
    raw = read(IMAGE/"expected_POST_raw.bin", ref["sha256"]["expected_POST_raw.bin"], sources)
    meta = read(IMAGE/"expected_POST_metadata.bin", ref["sha256"]["expected_POST_metadata.bin"], sources)
    for name, data, size, digest in [
        ("actual_POST_raw.bin", raw, 2*8192, "dd731df4f1dedd14b69755b7f0534b4864e8489a06b0ba5d2ad7f4f1845418cf"),
        ("actual_POST_metadata.bin", meta, 32, "740ff8e43c6b029fa9d87c5c483d1bfa1c07c650ee7dd9b9f8b128a47dd4e86f")]:
        require(data[:size] == read(NATIVE/name, digest, sources), "Live two-row hardware prefix disagrees")
    math = checked_module(FRAME/"wide24_input_normalizer_checkpoint576_v1/reviewer_math_v1.py",
        "2dd9296b8f4657f6556c5498cbeaf8939fc35377e2d9fb81295f645eedac9feb", sources)
    gains, gain_unit = post_gain(sources)
    rows = ref["rows"]
    require(len(rows)==241 and len(raw)==len(rows)*HIDDEN*4 and len(meta)==len(rows)*16, "Bad input extent")
    codes, features, units = bytearray(), bytearray(), bytearray()
    for rank, r in enumerate(rows):
        unit = r["target_unit"]
        require(r["rank"]==rank and r["query"]==START+rank and r["position"]==START+r["root"]
                and -32<=unit<=0, "Wrong image row identity or scale")
        epsilon = ((1 << (16-2*unit)) + 50000) // 100000
        tag = (ref["target_epoch"]<<107 | LAYER<<102 | r["position"]<<92 |
               rank<<82 | r["root"]<<72 | (unit&255)<<64 | epsilon)
        require(int.from_bytes(meta[16*rank:16*rank+16],"little")==tag, "Residual metadata mismatch")
        values = struct.unpack_from("<2048i", raw, rank*HIDDEN*4)
        normalized = math.normalize24(values,gains,epsilon,gain_unit)
        code, flags = check_row(values,gains,gain_unit,epsilon,normalized)
        codes.extend(code)
        features.extend(flags)
        units.extend(struct.pack("<h", normalized["activation_exponent"]))
    blobs = {"post_gain24.bin": b"".join(g.to_bytes(3,"little",signed=True) for g in gains),
             "post_codes_i8.bin":codes,"post_units_i16.bin":units,"post_features.bin":features}
    out.mkdir(parents=True)
    for name, data in blobs.items():
        (out/name).write_bytes(data)
    result = dict(layer=LAYER, question=ref["question_id"], image=ref["image_id"], rows=len(rows),
        matched_codes=len(codes), matched_exponents=len(units)//2, matched_feature_bits=len(features)*8,
        post_gain_exponent=gain_unit, observed_hardware_input_prefix_rows=2, hardware_post_verified=False,
        scope="Integer post-attention image normalization from the exact output-projection residual reference.",
        sources=sources, sha256={k:sha(v) for k,v in blobs.items()}, wall_seconds=time.monotonic()-t0)
    (out/"reference.json").write_text(json.dumps(result,indent=2)+"\n")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output",type=Path,required=True)
    result = prepare(parser.parse_args().output.resolve())
    print(json.dumps({k:v for k,v in result.items() if k not in ("sources","sha256")}))
