"""Read the trained image-row reference, verify its identities and pack simulator inputs."""
import hashlib
import json
import struct

from tri_oracle_attention_xcelium import ROOT, file_hash

REFERENCE = ROOT / ".cache/retained_image_output_reference_v2/fixture"
REFERENCE_SHA = "89fa8db667e7a84c95a396e742ce878eea810c120f9e5a7cb57eda060ce16a4c"
# (bytes per value, values per image row)
FIELDS = {
    "source_RAW": (4, 2048),
    "source_metadata": (16, 1),
    "expected_O_raw": (4, 2048),
    "expected_O_codes": (1, 2048),
    "expected_POST_raw": (4, 2048),
    "expected_POST_metadata": (16, 1),
}


def read_image_rows(first, count, attention_reference):
    if not 0 <= first < first+count <= 241:
        raise ValueError("Image interval must contain at least one row and fit ranks 0 through 240")
    if file_hash(REFERENCE / "reference.json") != REFERENCE_SHA:
        raise ValueError("Image reference manifest changed")
    record = json.loads((REFERENCE / "reference.json").read_bytes())
    if (record["source_epoch"], record["target_epoch"], record["layer"]) != (0x42f1, 0x42f2, 19):
        raise ValueError("Image reference layer or epoch differs")
    rows = record["rows"][first:first+count]
    payloads = {}
    for name,(width,lanes) in FIELDS.items():
        blob = (REFERENCE / (name + ".bin")).read_bytes()
        if len(blob) != 241*width*lanes or hashlib.sha256(blob).hexdigest() != record["sha256"][name + ".bin"]:
            raise ValueError("Image reference changed: " + name)
        payloads[name] = blob[first*width*lanes:(first+count)*width*lanes]
    for local,row in enumerate(rows):
        rank = first + local
        attention = attention_reference["rows_detail"][5+rank]
        if (row["rank"],row["query"],row["position"],row["root"],row["context_unit"]) != (
                rank,5+rank,attention["original_position"],attention["original_position"]-5,attention["common_unit"]):
            raise ValueError(f"Inconsistent image/attention identity at rank {rank}")
        for name,unit,epoch in [("source_metadata","source_unit",0x42f1),("expected_POST_metadata","target_unit",0x42f2)]:
            value = int.from_bytes(payloads[name][local*16:(local+1)*16],"little")
            identity = (epoch << 107 | 19 << 102 | row["position"] << 92 | rank << 82 |
                        row["root"] << 72 | (row[unit] & 255) << 64)
            if value >> 64 != identity >> 64:
                raise ValueError(f"Incorrect {name} identity at rank {rank}")
    return rows, payloads


def write_image_hex(directory, payloads):
    directory.mkdir()
    for name,(width,_) in FIELDS.items():
        data=payloads[name]
        with (directory / (name + ".hex")).open("x") as out:
            if width == 16:
                for i in range(0,len(data),width):
                    out.write(data[i:i+width][::-1].hex()+"\n")
            else:
                fmt = "<I" if width==4 else "B"
                out.writelines(f"{v:0{2*width}x}\n" for v, in struct.iter_unpack(fmt,data))


def write_attention_row(directory, rank, config, heads, codes, units, sizes):
    directory.mkdir()
    base=rank*32
    (directory/"trained32_gold.hex").write_text("\n".join(heads[base:base+32])+"\n")
    packed=b"".join(bytes.fromhex(x)[::-1] for x in codes[base:base+32])
    (directory/"codes.hex").write_text("".join(f"{value:02x}\n" for value in packed))
    (directory/"cfg.hex").write_text("\n".join(config[:5]+[units[rank]])+"\n")
    offset = rank*(rank+1)//2
    selected=sizes[offset:offset+rank+1]
    if len(selected)!=rank+1 or any(not 0 < int(x,16) <= 1023 for x in selected):
        raise ValueError("Missing causal sizes")
    (directory/"sizes.hex").write_text("\n".join(selected)+"\n")
