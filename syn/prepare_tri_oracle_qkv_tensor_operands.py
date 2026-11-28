"""Prepare a 64-bit input memory for the real two-slot QKV projection in layer 19."""
import argparse
import hashlib
import json
import struct
import tempfile
from itertools import groupby
from pathlib import Path

from prepare_tri_oracle_qkv_cache_path_fixture import ROOT, SOURCE, closed

FIXTURE = ROOT / ".cache/attention_post_qkv_cache_fixture_v1/fixture.json"
FIXTURE_SHA256 = "b8fb175b276b7dc1b6dad448b4da90a856c66657689f1ba105b3dbc0ade87ff1"
ACTIVATION_BASE = 0x10000000
WEIGHT_BASE = 0x20000000
TOKENS = 2
CHANNELS = 2560
FEATURE_WORDS = 256
ROW_BYTES = FEATURE_WORDS * 8
JOBS = 20
ROWS_PER_JOB = CHANNELS // JOBS
PARTS = 4
PART_WORDS = FEATURE_WORDS // PARTS
TILE_WORDS = 32
MAX_BURST = 16


def encode_and_verify(path, data):
    """Pack each consecutive eight input bytes into one little-endian bus word."""
    with path.open("x", encoding="ascii", newline="\n") as out:
        for (word,) in struct.iter_unpack("<Q", data):
            out.write(f"{word:016x}\n")
    # Reconstruct with a different byte-oriented decoder, including line widths.
    with path.open("rb") as out:
        for start in range(0, len(data), 8):
            line = out.readline()
            if len(line) != 17 or line[-1:] != b"\n" or bytes.fromhex(line[:16].decode())[::-1] != data[start:start+8]:
                raise ValueError(f"Bus readback differs at {path.name} byte {start}")
        if out.read(1):
            raise ValueError(f"Trailing data in {path.name}")
    with path.open("rb") as encoded:
        digest = hashlib.file_digest(encoded, "sha256").hexdigest()
    return dict(bytes=path.stat().st_size, sha256=digest,
                operand_bytes=len(data), words=len(data)//8, source_bytes_sha256=hashlib.sha256(data).hexdigest())


def traffic(activation, first_slot=0):
    """Predict logical headers independently from the ordinary controller's iteration axes."""
    tokens, tail = divmod(len(activation), ROW_BYTES)
    if tail or not 1 <= tokens <= 16 or not 0 <= first_slot <= 1024 - tokens:
        raise ValueError("Expected 1..16 aligned activation rows within the 1,024-slot cache")
    rows = [list(struct.unpack_from("<256Q", activation, token*ROW_BYTES)) for token in range(tokens)]
    union = [any(words) for words in zip(*rows)]
    chunks = {}
    tiles = []
    for part in range(PARTS):
        for tile in range(0, PART_WORDS, TILE_WORDS):
            first = part*PART_WORDS + tile
            mask = union[first:first + TILE_WORDS]
            runs = []
            bursts = []
            for active, group in groupby(enumerate(mask), key=lambda pair: pair[1]):
                positions = [index for index, _ in group]
                if active:
                    start, length = positions[0], len(positions)
                    runs.append([start, length])
                    bursts.extend((start+i, min(MAX_BURST, length-i)) for i in range(0, length, MAX_BURST))
            chunks[part, tile] = bursts
            tiles.append(dict(part=part, first_feature_word=first,
                              active_mask=f"{sum(int(on)<<i for i,on in enumerate(mask)):08x}",
                              runs_start_length=runs))

    # Sequence is tile, activation tokens/parts, then the weight core's cluster,
    # input part and output row. The fifth cluster has no rows in a 128-row job.
    sequence_hash = hashlib.sha256()
    counts = {name: dict(headers=0, beats=0, payload_bytes=0) for name in ("activation", "weights")}
    def header(kind, address, beats):
        sequence_hash.update(struct.pack(">QB", address, beats))
        count = counts[kind]
        count["headers"] += 1
        count["beats"] += beats
        count["payload_bytes"] += beats*8

    for job in range(JOBS):
        for tile in range(0, PART_WORDS, TILE_WORDS):
            for token in range(tokens):
                for part in range(PARTS):
                    for word in range(0, TILE_WORDS, MAX_BURST):
                        index = (first_slot+token)*FEATURE_WORDS + part*PART_WORDS + tile + word
                        header("activation", ACTIVATION_BASE+8*index, MAX_BURST)
            for cluster_start in range(0, ROWS_PER_JOB, 32):
                for part in range(PARTS):
                    for row in range(32):
                        channel = job*ROWS_PER_JOB + cluster_start + row
                        for word, beats in chunks[part, tile]:
                            index = channel*FEATURE_WORDS + part*PART_WORDS + tile + word
                            header("weights", WEIGHT_BASE+8*index, beats)

    expected_weight_headers = CHANNELS * sum(len(bursts) for bursts in chunks.values())
    if (counts["weights"]["beats"] != CHANNELS*sum(union)
            or counts["weights"]["headers"] != expected_weight_headers
            or counts["activation"]["beats"] != JOBS*tokens*FEATURE_WORDS
            or counts["activation"]["headers"] != JOBS*tokens*FEATURE_WORDS//MAX_BURST):
        raise ValueError("Header enumeration and per-channel closed-form counts differ")
    counts["total"] = {key: counts["activation"][key]+counts["weights"][key] for key in counts["activation"]}
    return dict(counts=counts, active_feature_words=sum(union), tiles=tiles, jobs=JOBS,
                ordered_header_sha256=sequence_hash.hexdigest(),
                ordered_header_encoding="For each accepted header, eight big-endian address bytes followed by one unsigned beat-count byte.")


def prepare(output):
    output = output.resolve()
    cache = ROOT / ".cache"
    if output == cache or not output.is_relative_to(cache) or output.exists():
        raise ValueError("Select a new directory under the project cache")
    fixture_bytes, _ = closed(FIXTURE, FIXTURE_SHA256)
    manifest = json.loads(fixture_bytes)
    source_records = {Path(path).name: row for path,row in manifest["input_records"].items()}
    if manifest["layer"] != 19 or manifest["cache_slots"] != [0,1]:
        raise ValueError("Captured layer or compact slots changed")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        stage = Path(temporary)
        artifacts = {}
        source_hashes = {}
        for name, source_length, extent in (("activation",281*ROW_BYTES,TOKENS*ROW_BYTES),
                                             ("weights",CHANNELS*ROW_BYTES,CHANNELS*ROW_BYTES)):
            source_name = name + ".bin"
            source, record = closed(SOURCE/"data"/source_name, source_records[source_name]["sha256"])
            if len(source) != source_length or source_records[source_name]["bytes"] != source_length:
                raise ValueError(f"Invalid dimensions for {source_name}")
            source_hashes[source_name] = record["sha256"]
            operand = source[:extent]
            artifacts[name+".hex"] = encode_and_verify(stage/(name+".hex"),operand)
            if name == "activation":
                expected = traffic(operand)
        report = dict(schema="trained_two_slot_qkv_tensor_operands_v1", layer=19, cache_slots=[0,1],
                      source_fixture_sha256=FIXTURE_SHA256, input_sha256=source_hashes,
                      artifact_records=artifacts, traffic=expected,
                      activation_base=ACTIVATION_BASE, weight_base=WEIGHT_BASE,
                      cache_base=0x30000000, cache_bytes=2621440, source_row_stride=ROW_BYTES,
                      word_layout="Eight little-endian signed byte values per 64-bit hexadecimal line. Weight row = 64*head+lane.",
                      native_execution_performed=False)
        (stage/"operands.json").write_text(json.dumps(report,indent=2)+"\n")
        stage.rename(output)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    report = prepare(parser.parse_args().out)
    print(json.dumps(report["traffic"]["counts"]))
