"""Build layer-19 feed-forward operands and independent targets from the retired image rows.

Run on the host. Files under expected/ and expected_*.bin are scoreboard-only.
The short simulation consumes the same weights and physical post-attention data.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import time

import numpy as np
import torch

from check_tri_oracle_layer19_pre_attention_binding import CACHE, FRAME, ROOT, checked_module, read, require
from prepare_tri_oracle_calibrated_raw32_lane_vectors import epsilon_for, recode
from tri_oracle_code_input_reference_v1 import _dot_codes
from tri_oracle_integer_reference import _requantize
from tri_oracle_model_reference import silu_code


SIM = CACHE / "layer19_trained_mixed_post_v1/simulation"
GOLD = CACHE / "layer19_mixed_post_reference_v1/fixture"
WEIGHTS = FRAME / "row_weight_images_v1/layer_19"
ROW_FIXTURE = FRAME / "fixed_scale_row_frame_v1/fixture"
GAMMAS = (FRAME / "post_normalized_phase_connection_v1/distributed_prediction_v1/full_trained_ff_v1"
          / "exact_gpu_normalizer_v1/gamma_binding_v1")
TARGET_EPOCH = 0x42f2
H, K, ROWS = 2048, 5632, 241


def digest(data):
    return hashlib.sha256(data).hexdigest()


def signed(value, bits):
    return (value ^ (1 << (bits-1))) - (1 << (bits-1))


def decode_offsets(raw, lanes_per_word, bit_width, word_bytes, count):
    """Decode low-first channel fields and reject nonzero final group or word padding."""
    values = []
    for start in range(0, len(raw), word_bytes):
        word = int.from_bytes(raw[start:start+word_bytes], "little")
        for _ in range(min(lanes_per_word, count-len(values))):
            values.append(word & ((1 << bit_width)-1))
            word >>= bit_width
        require(word == 0, "Nonzero scale padding")
    require(len(values) == count, "Incomplete scale table")
    return np.asarray(values, dtype=np.int64)


def get_parameters(out, sources):
    old = json.loads(read(ROW_FIXTURE/"receipt.json",
        "2a437616a94a86b5bd8b258e213c2f4533f9eb8c377eed7e1901f4fe866d572b", sources))
    pins = {Path(k).relative_to(ROOT):v for k,v in old["input_sha256"].items()
            if Path(k).is_absolute() and Path(k).is_relative_to(ROOT)}
    def weight_file(path):
        return read(path, pins[path.relative_to(ROOT)], sources)

    matrices = {}
    for name in ("gate","up","down"):
        path = (FRAME/"row_frame_integration_v1/trained_fixture_v2/down_rowmajor.bin"
                if name=="down" else WEIGHTS/(name+"_row.bin"))
        data = weight_file(path)
        shape = (H,K) if name=="down" else (K,H)
        matrix = np.frombuffer(data, dtype=np.int8).reshape(shape)
        matrices[name] = matrix
        (out/"weights"/(name+"_full_i8.bin")).write_bytes(data)
        if name != "down":
            sign_bytes = weight_file(WEIGHTS/(name+"_row_signs.bin"))
            groups = (matrix < 0).reshape(K//32,32,H).transpose(0,2,1)
            require(sign_bytes == np.packbits(groups,axis=2,bitorder="little").tobytes(), "Weight sign mismatch")
            (out/"weights"/(name+"_signs_group_major.bin")).write_bytes(sign_bytes)
    row_units = weight_file(WEIGHTS/"row_units64.bin")
    down_units = read(FRAME/"fixed_scale_same_frame_v1/fixture/scales.bin",
        "586440052f70b583d9655056785b1c15c49af4353615b0542bc8e50598fb4667", sources)
    (out/"row_fixture/row_units.bin").write_bytes(row_units)
    (out/"row_fixture/down_scale_deltas.bin").write_bytes(down_units)
    row = decode_offsets(row_units, 80, 6, 64, K)
    down = decode_offsets(down_units, 16, 3, 8, H)
    book = CACHE/"model_reference/gqa_testdev/down_code_calibration_export/codes/down_19.pt"
    weight_file(book)
    calibration = torch.load(book, weights_only=True, map_location="cpu")
    require(np.array_equal(calibration["codes"].numpy(), matrices["down"]) and
            np.array_equal(-7-down, calibration["scale"].numpy().reshape(H)), "Calibrated Down scale/code mismatch")
    require(row.max() > 0 and down.max() > 0, "Expected calibrated per-channel scales")
    gains = read(GAMMAS/"gamma_i24_le.bin", "64ec1fc533a4d380442be026e9bef8b140ba5b60e8021aee41d9eebe76f80afd", sources)
    target_gain = gains[40*6144:41*6144]
    require(digest(target_gain)=="83d998a1de2a98006f7af5b5694c3279453a23130ff7e86d53937bd73446d33a", "Layer-20 input gain")
    (out/"target_gamma_i24_le.bin").write_bytes(target_gain)
    gain_codes = [int.from_bytes(target_gain[i:i+3],"little",signed=True) for i in range(0,6144,3)]
    return matrices, row & 7, row >> 3, down.tolist(), gain_codes


def products(left, weights):
    """Compare graphics-processor signed8 products to host binary64 sums on every lane.

    Every product and partial sum is integral and at most 5632*128*128 in
    absolute value, below the exact-integer range of binary64.
    """
    actual = _dot_codes(torch.from_numpy(left.copy()).cuda(), torch.from_numpy(weights.copy()).cuda())
    exact = left.astype(np.float64) @ weights.astype(np.float64).T
    np.testing.assert_array_equal(actual.cpu().numpy(), exact)
    return actual


def generate(out):
    started = time.monotonic()
    require(out.is_relative_to(CACHE) and not out.exists() and Path.cwd()==ROOT, "Use a fresh project cache path")
    available = int(next(x.split()[1] for x in Path("/proc/meminfo").read_text().splitlines() if x.startswith("MemAvailable:")))
    require(available >= 2*1024**2 and torch.cuda.mem_get_info()[0] >= 1<<30, "Insufficient available host or GPU memory")
    torch.cuda.set_per_process_memory_fraction(0.10)
    out.mkdir(parents=True)
    for sub in ("weights","row_fixture","expected"):
        (out/sub).mkdir()
    sources = {}
    verified = json.loads(read(SIM/"verification.json","45d57c4afac6c7900a2b60ed459d28bbee72fadf9f28dcd97dcad175bbcbdc1e",sources))
    manifest = json.loads(read(GOLD/"manifest.json","59d9dee60c7d97f0f961dfc653b6ed65a8063f34b91ac613d3312d17c9897f17",sources))
    require(verified["passed"] and verified["mixed_post"]["receipt"]["layer"]==19 and
            (manifest["question_id"],manifest["image_id"])==("201030233","n54424"), "Wrong live frame")
    def observed(name):
        data = read(SIM/"mixed_actual"/name,verified["mixed"][name]["sha256"],sources)
        require(digest(data)==manifest["expected"][name], "Divergent native stream "+name)
        return data
    a = np.frombuffer(observed("post_codes.bin"),np.int8).reshape(ROWS,H)
    desc = list(struct.iter_unpack("<Q",observed("post_descriptors.bin")))
    features = np.frombuffer(observed("post_features.bin"),np.uint8).reshape(ROWS,H//8,3)
    raw = np.frombuffer(observed("image_raw.bin"),"<i4").reshape(ROWS,H)
    metadata = observed("image_metadata.bin")
    exps = []
    for rank,(word,) in enumerate(desc):
        exponent = signed((word >> 52)&511,9)
        require((word >> 61,(word>>42)&1023,(word>>32)&1023,word & 0xffffffff)==
                (2,rank,manifest["image_roots"][rank],manifest["tag_base"]+rank), "Physical row descriptor mismatch")
        exps.append(exponent)
    require(exps==manifest["post_units"],"Incorrect activation exponents")
    mask = np.unpackbits(features[:,:,0],axis=1,bitorder="little")
    negative = np.unpackbits(features[:,:,2],axis=1,bitorder="little")
    require(np.all(negative<=mask),"Invalid signed outlier")
    signs = mask.astype(np.int8)-2*negative.astype(np.int8)

    matrices, gate_offset, up_offset, down_offsets, gain_codes = get_parameters(out,sources)
    policy = json.loads(read(CACHE/"model_reference/format335/layer_policy.json",
        "f0fc80f6dd133a9a1e03aaffe509356bd53dbd5989df76bf85bf54fe997f876b",sources))["layers"][19]
    policies = {b["activation_exponent"]:b for b in policy["buckets"]}
    settings = [policies.get(e,policy["fallback"]) for e in exps]
    # Both scalar gate/up exponents are -8 and the calibrated Down base is -7.
    gain = np.minimum(-np.array(exps),[p["maximum_up_gain_bits"] for p in settings])
    down_shift = np.maximum(0,gain+[p["down_shift_offset"] for p in settings])
    base_down = -7+down_shift-8-gain
    cpu_math = checked_module(FRAME/"current_fixed_scale_feedforward_v1/cpu_arithmetic.py",
        "06d143faadfabbc57d1ae4636c9671a6c888549d2c261d54a6fbb30cf945d3f1", sources)
    scalar = checked_module(FRAME/"row_frame_integration_v1/check_literal_trace_v1.py",
        "325315bf31da9c6f12bb4d5d2b57d7e542b4010a22a3f13d5015ad60bf3743a3", sources)
    fields, cpu_fields = [], []
    groups = []
    for index,name in enumerate(("gate","up")):
        w = matrices[name]
        groups.append(products(signs,np.where(w<0,-1,1).astype(np.int8)))
        shifts = -np.array(exps) - (gain if index else 0)
        offsets = up_offset if index else gate_offset
        qshift = torch.from_numpy(shifts[:,None]+offsets[None,:]).cuda()
        dot = products(a,w)
        fields.append(_requantize(dot,qshift,16))
        cpu_fields.append(cpu_math.nearest(dot.cpu().numpy(),shifts[:,None]+offsets[None,:],16))
        np.testing.assert_array_equal(fields[-1].cpu().numpy(),cpu_fields[-1])
    keep = (torch.from_numpy(mask.any(1)).cuda()[:,None] & (groups[0]<=0) & (groups[1]==0)).logical_not()
    lut = torch.tensor([silu_code(i) for i in range(-32768,32768)],device="cuda")
    gated = _requantize(lut[fields[0]+32768]*fields[1],torch.tensor(8,device="cuda"),16)
    wide = _requantize(gated,torch.from_numpy(down_shift[:,None]).cuda(),16)
    coarse = wide.clamp(-128,127)
    delta = (wide-coarse).clamp(-128,127).masked_fill(~keep,0).to(torch.int8).cpu().numpy()
    coarse = coarse.masked_fill(~keep,0).to(torch.int8).cpu().numpy()
    cpu_lut = np.array([scalar.silu(i) for i in range(-32768,32768)],np.int64)
    cpu_gated = cpu_math.nearest(cpu_lut[cpu_fields[0]+32768]*cpu_fields[1],8,16)
    cpu_wide = cpu_math.nearest(cpu_gated,down_shift[:,None],16)
    cpu_keep = ~(mask.any(1)[:,None] & (groups[0].cpu().numpy()<=0) & (groups[1].cpu().numpy()==0))
    low = np.clip(cpu_wide,-128,127)
    np.testing.assert_array_equal(keep.cpu().numpy(),cpu_keep)
    np.testing.assert_array_equal(coarse,np.where(cpu_keep,low,0))
    np.testing.assert_array_equal(delta,np.where(cpu_keep,np.clip(cpu_wide-low,-128,127),0))
    primary = products(coarse,matrices["down"]).cpu().numpy()
    secondary = products(delta,matrices["down"]).cpu().numpy()
    total = primary.astype(np.int64)+secondary
    require(np.max(np.abs(total))<=2*K*128**2,"Corrected sum outside physical bound")
    keep = keep.cpu().numpy()
    checks = {"keep":keep.astype(np.uint8),"intermediate":coarse,"correction":delta,
              "down_primary":primary.astype("<i4"),"down_correction":secondary.astype("<i4"),"down":total.astype("<i4")}
    math_ref = checked_module(FRAME/"wide24_input_normalizer_checkpoint576_v1/reviewer_math_v1.py",
        "2dd9296b8f4657f6556c5498cbeaf8939fc35377e2d9fb81295f645eedac9feb",sources)
    target_raw = np.empty_like(raw)
    target_meta = bytearray()
    next_codes = np.empty_like(a)
    for rank,root in enumerate(manifest["image_roots"]):
        packet = int.from_bytes(metadata[16*rank:16*(rank+1)],"little")
        raw_unit = signed((packet>>64)&255,8)
        require(packet==(0x42f1<<107 | 19<<102 | (5+root)<<92 | rank<<82 | root<<72 |
                          (raw_unit&255)<<64 | epsilon_for(raw_unit)),"Wrong image residual metadata")
        base = int(base_down[rank])
        common = min(raw_unit,base-max(down_offsets))
        sums = [(int(r) << (raw_unit-common))+(int(d) << (base-offset-common))
                for r,d,offset in zip(raw[rank],total[rank],down_offsets)]
        row = recode(sums,common)
        target_raw[rank] = row["codes"]
        new_packet = (TARGET_EPOCH<<107 | 20<<102 | (root+5)<<92 | rank<<82 | root<<72 |
                      (row["selected_unit"]&255)<<64 | row["epsilon_q16"])
        target_meta.extend(new_packet.to_bytes(16,"little"))
        next_codes[rank] = math_ref.normalize24(row["codes"],gain_codes,row["epsilon_q16"],-22)["codes"]
    checks.update(target_raw=target_raw,target_metadata=np.frombuffer(target_meta,np.uint8).reshape(ROWS,16),next_codes=next_codes)
    for name,table in checks.items():
        (out/"expected"/(name+".bin")).write_bytes(table.tobytes())
        (out/("expected_"+name+".bin")).write_bytes(table[:16].tobytes())
    config = dict(gate_weight_unit=-8,up_weight_unit=-8,down_weight_unit=-7,target_gamma_exponent=-22,
                  target_epoch=TARGET_EPOCH,target_layer=20,target_tag_base=0x50520000,correction_enable=True)
    (out/"settings.json").write_text(json.dumps(config,indent=2)+"\n")
    summary = dict(layer=19,image_rows=ROWS,scope="Host model for the image feed-forward consumer of one layer-19 frame.",
                   skipped_channels=int((~keep).sum()),nonzero_corrections=int(np.count_nonzero(delta)),
                   batch16_skips=int((~keep[:16]).sum()),batch16_corrections=int(np.count_nonzero(delta[:16])),
                   independently_checked_dot_values=ROWS*(4*K+2*H),gpu_peak_bytes=torch.cuda.max_memory_allocated(),
                   source_pins=sources,files={str(p.relative_to(out)):digest(p.read_bytes()) for p in sorted(out.rglob("*")) if p.is_file()},
                   wall_seconds=time.monotonic()-started)
    (out/"manifest.json").write_text(json.dumps(summary,indent=2)+"\n")
    return summary


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",type=Path,required=True)
    args=parser.parse_args()
    with torch.inference_mode():
        facts=generate(args.work.resolve())
    print(json.dumps({k:v for k,v in facts.items() if k not in ("source_pins","files")}))
