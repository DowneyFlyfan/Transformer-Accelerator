"""Prepare scoreboard-only layer-20 units, tags and sign/outlier lanes for retained images."""
from collections import Counter
import json
from pathlib import Path
import struct
import time

from check_tri_oracle_layer19_pre_attention_binding import CACHE, FRAME, ROOT, checked_module, read, require, sha


FIXTURE = CACHE / "layer19_ff_reference_v1/fixture"
OUTPUT = FIXTURE.parent / "next_identity"
SIM = CACHE / "layer19_trained_mixed_post_v1/simulation"
HIDDEN, ROWS = 2048, 241


def byte_mask(flags):
    return sum(int(flag) << bit for bit, flag in enumerate(flags))


def verify_lanes(raw, gains, epsilon, gain_unit, result, gold_codes):
    """Check scale minimality, rounding bounds and all feature bits using integer comparisons."""
    length = len(raw)
    denominator = (sum(x*x for x in raw) << 16) + length*epsilon
    factor = length << 16
    products = [x*y for x, y in zip(raw, gains)]
    largest = max(map(abs, products))
    shift = result["unit_shift"]
    require(result["activation_exponent"] == (gain_unit+shift if largest else 0), "Invalid next unit")
    limit = 127**2 * denominator
    require(largest**2*factor <= limit << (2*shift) and
            (shift == 0 or largest**2*factor > limit << (2*shift-2)), "Nonminimal next unit")
    rounding_denominator = denominator << (2*shift)
    for i,(x,p,code) in enumerate(zip(raw,products,gold_codes)):
        magnitude = abs(code)
        numerator = 4*p*p*factor
        require(result["codes"][i] == code and (code == 0 or (code < 0) == (p < 0)) and
                (magnitude == 0 or (2*magnitude-1)**2*rounding_denominator <= numerator) and
                numerator < (2*magnitude+1)**2*rounding_denominator, "Incorrect normalized code")
        outlier = x*x*factor > 9*denominator
        require((result["outliers"][i], result["normalized_negative"][i], result["outlier_negative"][i]) ==
                (outlier, p < 0, outlier and x < 0), "Incorrect feature lane")


def generate():
    started = time.monotonic()
    require(Path.cwd() == ROOT and not OUTPUT.exists(), "Use the project with a fresh next_identity directory")
    sources = {}
    fixture = json.loads(read(FIXTURE/"manifest.json",
        "39b6e849c032871c0372211b5313f8983a0d91300591a2f29cfa2a264817d065", sources))
    native = json.loads(read(SIM/"verification.json",
        fixture["source_pins"][str((SIM/"verification.json").relative_to(ROOT))], sources))
    require(native["passed"] and native["mixed_post"]["receipt"]["image_rows"] == ROWS, "Wrong native image frame")
    def artifact(name):
        return read(FIXTURE/name, fixture["files"][name], sources)

    # Bind the exact physical producer input stream used to form this immutable feed-forward reference.
    for name in ("post_codes.bin","post_descriptors.bin","post_features.bin","image_raw.bin","image_metadata.bin"):
        path = SIM/"mixed_actual"/name
        digest = fixture["source_pins"][str(path.relative_to(ROOT))]
        require(digest == native["mixed"][name]["sha256"], "Producer/fixture digest disagreement")
        data = read(path,digest,sources)
        if name == "post_descriptors.bin":
            descriptors = list(struct.iter_unpack("<Q",data))
    target = artifact("expected/target_raw.bin")
    metadata = artifact("expected/target_metadata.bin")
    codes = artifact("expected/next_codes.bin")
    config = json.loads(artifact("settings.json"))
    gain_bytes = artifact("target_gamma_i24_le.bin")
    gains = [int.from_bytes(gain_bytes[i:i+3],"little",signed=True) for i in range(0,len(gain_bytes),3)]
    require(len(descriptors)==ROWS and len(gains)==HIDDEN and
            (len(target),len(metadata),len(codes)) == (ROWS*HIDDEN*4,ROWS*16,ROWS*HIDDEN),
            "Unexpected producer/target dimensions")
    require((config["target_layer"],config["target_epoch"],config["target_gamma_exponent"],
             config["target_tag_base"]) == (20,0x42f2,-22,0x50520000), "Wrong target frame")
    scalar_path = FRAME/"wide24_input_normalizer_checkpoint576_v1/reviewer_math_v1.py"
    scalar = checked_module(scalar_path,fixture["source_pins"][str(scalar_path.relative_to(ROOT))],sources)
    units, tags, features = bytearray(), bytearray(), bytearray()
    histogram = Counter()
    for rank,(desc,) in enumerate(descriptors):
        root = (desc >> 32) & 1023
        require(desc >> 61 == 2 and (desc >> 42)&1023 == rank, "Wrong producer rank or mode")
        packet = int.from_bytes(metadata[rank*16:(rank+1)*16],"little")
        require(packet >> 72 == (config["target_epoch"]<<35 | config["target_layer"]<<30 |
                (root+5)<<20 | rank<<10 | root), "Wrong target epoch, layer, rank, root or original position")
        epsilon = packet & ((1<<64)-1)
        raw = list(struct.unpack_from("<2048i",target,rank*HIDDEN*4))
        gold_codes = struct.unpack_from("<2048b",codes,rank*HIDDEN)
        result = scalar.normalize24(raw,gains,epsilon,config["target_gamma_exponent"])
        verify_lanes(raw,gains,epsilon,config["target_gamma_exponent"],result,gold_codes)
        unit = result["activation_exponent"]
        histogram[unit] += 1
        units.extend(struct.pack("<h",unit))
        tags.extend(struct.pack("<I",config["target_tag_base"]+rank))
        for lane in range(0,HIDDEN,8):
            for key in ("outliers","normalized_negative","outlier_negative"):
                features.append(byte_mask(result[key][lane:lane+8]))
    files = {"next_units_i16le.bin":(units,2), "next_tags_u32le.bin":(tags,4),
             "next_features.bin":(features,HIDDEN//8*3)}
    result = dict(layer=20, source_layer=19, rows=ROWS, first_batch_rows=16,
                  lanes_checked=ROWS*HIDDEN, feature_plane_order=["outlier","normalized_negative","outlier_negative"],
                  scope="Expected outputs of the next normalizer for the retired image rows.",
                  units_histogram=dict(sorted(histogram.items())), source_pins=sources, files={})
    OUTPUT.mkdir()
    (OUTPUT/"first16").mkdir()
    for name,(data,stride) in files.items():
        require(len(data)==ROWS*stride,"Incomplete payload")
        for rel,count in ((name,ROWS),("first16/"+name,16)):
            payload = data[:count*stride]
            (OUTPUT/rel).write_bytes(payload)
            require((OUTPUT/rel).read_bytes()==payload,"Sidecar readback mismatch")
            result["files"][rel] = sha(payload)
    result["wall_seconds"] = time.monotonic()-started
    (OUTPUT/"manifest.json").write_text(json.dumps(result,indent=2)+"\n")
    print(json.dumps({k:v for k,v in result.items() if k not in ("files","source_pins")}))


if __name__ == "__main__":
    generate()
