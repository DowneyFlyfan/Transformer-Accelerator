"""Physical inputs and independent byte checks for the mixed layer-19 frame.

prepare() writes immutable source data and a separate host-only expected area.
verify() compares dense snapshots taken from acknowledged target addresses.
Neither function runs a chip tool.
"""
import argparse
import json
import math
from pathlib import Path
import struct

from check_tri_oracle_layer19_pre_attention_binding import (
    CACHE, FRAME, IMAGE, INTEGER, ROOT, checked_module, read, require, sha,
)
from run_tri_oracle_text_residual_publisher import COEFF_SHA, REF_SHA, expected_lines
from tri_oracle_retained_image_rows import REFERENCE_SHA


TEXT = CACHE / "retained_text_output_reference_v2/text"
EPOCH = 0x42F1
TARGET_TAG_BASE = 0x504F0000
TEXT_SLOTS = tuple(range(5)) + tuple(range(246,281))
IMAGE_ROWS, TOKENS, LANES = 241, 281, 2048
POST_GAIN_EXPONENT = -23
REQUIRED = {
    "image_raw.bin": (IMAGE_ROWS, 8192), "image_metadata.bin": (IMAGE_ROWS, 16),
    "text_replay.bin": (40, 8192), "post_codes.bin": (IMAGE_ROWS, LANES),
    "post_features.bin": (IMAGE_ROWS, 768), "post_descriptors.bin": (IMAGE_ROWS, 8),
    "projection_codes.bin": (TOKENS, LANES),
    "projection_raw.bin": (TOKENS,8192), "context_codes.bin": (TOKENS,LANES),
}


def packed_signed(values, width):
    require(all(-(1 << (width-1)) <= v < (1 << (width-1)) for v in values), "Signed field overflow")
    return sum((v & ((1 << width)-1)) << (i*width) for i,v in enumerate(values))


def native_gain(sources):
    gain_archive = read(FRAME/"all22_float_residual_profile_v1/profile/norm_gains_f32_le.bin",
        "51447d85358bb8e7f1b5ebec2d964e571655eee220651673ec7c2c48ee1e6b8a",sources)
    # Trained language_model.model.layers.19.post_attention_layernorm.weight,
    # frozen corpus role 39. Its gain differs from the PRE gain at role 38.
    gain_float=gain_archive[319488:319488+LANES*4]
    require(sha(gain_float)=="9d63abf78089afad0430bed0e2671ef69f5c600507396852bf69533c9107e75d","Wrong POST gain")
    gain=[]
    for value, in struct.iter_unpack("<f",gain_float):
        magnitude=math.floor(math.ldexp(abs(value),-POST_GAIN_EXPONENT)+0.5)
        gain.append(-magnitude if value<0 else magnitude)
    physical=b"".join(v.to_bytes(3,"little",signed=True) for v in gain)
    require(sha(physical)=="859779e3e92ff8219f6c69e242f02602cd7f17d11f1355921564b07c16dff336",
            "Physical POST gain differs from independent trained checkpoint encoding")
    return gain,physical


def read_metadata(data, rank, row, unit_name, epoch):
    packet=int.from_bytes(data[16*rank:16*(rank+1)],"little")
    unit=row[unit_name]
    require(-32<=unit<=0,"Image physical exponent outside supported domain")
    epsilon=((1 << (16-2*unit))+50000)//100000
    identity=(epoch<<107 | 19<<102 | row["position"]<<92 | rank<<82 |
              row["root"]<<72 | (unit&255)<<64 | epsilon)
    require(packet==identity,f"Archived {unit_name} metadata mismatch at image rank {rank}")
    return epsilon,packet


def get_data(target_tag_base):
    require(0<=target_tag_base<=(1<<32)-576,"Target tag base does not fit the whole image allocation")
    sources={}
    image=json.loads(read(IMAGE/"reference.json",REFERENCE_SHA,sources))
    text=json.loads(read(TEXT/"reference.json",REF_SHA,sources))
    capture=json.loads(read(INTEGER/"receipt.json",
        "bc296dad3c27873e1a9f7c8fd642b55c906a09e7876412793e65ffc84c597293",sources))
    coeff=json.loads(read(FRAME/"context_output_projection_fixture_v1/receipt.json",COEFF_SHA,sources))
    require(all((r["layer"],r["question_id"],r["image_id"])==(19,"201030233","n54424") for r in [image,text])
            and (capture["layer"],capture["questionId"],capture["imageId"],capture["retained_tokens"])==
                (19,"201030233","n54424",281),"Trained frame identity mismatch")
    require(image["inexact_source_lanes"]==0 and image["exact_post_lanes"]==241*LANES and
            text["exact_lanes"]==40*LANES and text["residual_physical_unit"]==-26,"Incomplete row references")
    def img(name):
        return read(IMAGE/name,image["sha256"][name],sources)
    def txt(name):
        return read(TEXT/name,text["sha256"][name],sources)
    def cap(name):
        key="data/"+name
        return read(INTEGER/key,capture["files"][key]["sha256"],sources)

    raw=img("expected_POST_raw.bin")
    src=img("source_RAW.bin")
    smeta=img("source_metadata.bin")
    tmeta=img("expected_POST_metadata.bin")
    signed_text=txt("source_residual_s35.bin")
    require(len(src)==len(raw)==241*8192 and len(tmeta)==len(smeta)==241*16 and
            len(signed_text)==40*16384,"Physical source extents mismatch")
    require(all(-(1<<34)<=v<(1<<34) for v, in struct.iter_unpack("<q",signed_text)),"Invalid text source sign extension")
    qkv_outputs=cap("output_codes.bin")
    context=cap("output_input.bin")
    require(len(qkv_outputs)==len(context)==TOKENS*LANES and
            sha(context)==image["inputs"][str((CACHE/"owned_frame_gate_replay_v2/simulation/actual_codes.bin").relative_to(ROOT))],
            "Replayed context provenance differs")
    weights=cap("output_weights.bin")
    weight_units=coeff["weight_exponents"]; out_units=coeff["output_exponents"]
    require(len(weights)==LANES*LANES and len(weight_units)==len(out_units)==32 and out_units==capture["output_exponents"],
            "Output projection layout mismatch")
    require(text["projection_shifts"]==[u-text["residual_physical_unit"]-6 for u in out_units],
            "Text residual units do not bind to the trained O outputs")
    native_cfg=read(CACHE/"broker_context_integration/late_v1/cfg.hex",
        "4816db542dbde2766bd07c4bc3629ddc9c5842bfa487342b7c3c7d4e81736006",sources).splitlines()
    head_shifts=[entry["score_shift"] for entry in capture["head_classifiers"]]
    value_units=capture["projection_output_exponents"][36:40]
    require(len(head_shifts)==32 and len(value_units)==4 and
            packed_signed(head_shifts,7)==int(native_cfg[1],16) and packed_signed(value_units,9)==int(native_cfg[2],16),
            "Physical attention score shifts/value units differ from trained configuration")
    gain,physical_gain=native_gain(sources)
    reference=checked_module(FRAME/"wide24_input_normalizer_checkpoint576_v1/reviewer_math_v1.py",
        "2dd9296b8f4657f6556c5498cbeaf8939fc35377e2d9fb81295f645eedac9feb",sources)
    image_codes=img("expected_O_codes.bin"); text_codes=txt("expected_O_codes.bin")
    image_dots=img("expected_O_raw.bin"); text_dots=txt("expected_O_raw.bin")
    bypass=txt("expected_bypass.bin"); norm=txt("expected_normalization.bin")
    require([len(d) for d in (image_codes,text_codes,image_dots,text_dots,bypass,norm)]==
            [241*LANES,40*LANES,241*8192,40*8192,40*8192,40*4096],"Truncated reference operands")
    require([r["query"] for r in text["rows"]]==list(TEXT_SLOTS) and
            [r["position"] for r in text["rows"]]==list(range(5))+list(range(581,616)),"Text slot or position mismatch")

    projections=bytearray(TOKENS*8192); replay=bytearray()
    for i,q in enumerate(TEXT_SLOTS):
        require(text_codes[i*LANES:(i+1)*LANES]==qkv_outputs[q*LANES:(q+1)*LANES],"Text O reference mismatch")
        projections[q*8192:(q+1)*8192]=text_dots[i*8192:(i+1)*8192]
        replay.extend(expected_lines(bypass[i*8192:(i+1)*8192],norm[i*4096:(i+1)*4096]))
    rebound=bytearray(); codes=bytearray(); features=bytearray(); descriptors=bytearray()
    roots=[]; units=[]
    require(len(image["rows"])==IMAGE_ROWS and (image["source_epoch"],image["target_epoch"])==(EPOCH,0x42F2),
            "Unexpected archive epochs or image length")
    for rank,row in enumerate(image["rows"]):
        q=rank+5; root=row["root"]
        require((row["rank"],row["query"],row["position"])==(rank,q,root+5) and 0<=root<576 and
                (not roots or root>roots[-1]),"Image rank, position, or original root mismatch")
        roots.append(root)
        read_metadata(smeta,rank,row,"source_unit",EPOCH)
        epsilon,packet=read_metadata(tmeta,rank,row,"target_unit",image["target_epoch"])
        # The architecture binds PRE and POST to one epoch. Only the target
        # epoch field changes; raw bytes, unit, root and all other fields stay bound.
        rebound.extend(((packet & ((1<<107)-1)) | EPOCH<<107).to_bytes(16,"little"))
        require(image_codes[rank*LANES:(rank+1)*LANES]==qkv_outputs[q*LANES:(q+1)*LANES],"Image O reference mismatch")
        projections[q*8192:(q+1)*8192]=image_dots[rank*8192:(rank+1)*8192]
        values=struct.unpack_from("<2048i",raw,rank*8192)
        normalized=reference.normalize24(values,gain,epsilon,POST_GAIN_EXPONENT)
        unit=normalized["activation_exponent"]; units.append(unit)
        codes.extend(v & 255 for v in normalized["codes"])
        for i in range(0,LANES,8):
            for plane in ("outliers","normalized_negative","outlier_negative"):
                bits=normalized[plane][i:i+8]
                features.append(sum(int(bit)<<lane for lane,bit in enumerate(bits)))
        word=2<<61 | (unit&511)<<52 | rank<<42 | root<<32 | (target_tag_base+rank)
        descriptors.extend(struct.pack("<Q",word))
    inputs={"source_image_raw.bin":src,"source_image_metadata.bin":smeta,"source_text_s35.bin":signed_text,
            "post_gain24.bin":physical_gain,"source_o_weights.bin":weights,
            "weight_units.hex":f"{packed_signed(weight_units,9):072x}\n".encode(),
            "output_units.hex":f"{packed_signed(out_units,9):072x}\n".encode(),
            "score_shifts.hex":f"{packed_signed(head_shifts,7):056x}\n".encode(),
            "value_exponents.hex":f"{packed_signed(value_units,9):09x}\n".encode()}
    expected={"image_raw.bin":raw,"image_metadata.bin":bytes(rebound),"text_replay.bin":bytes(replay),
              "post_codes.bin":bytes(codes),"post_features.bin":bytes(features),"post_descriptors.bin":bytes(descriptors),
              "projection_codes.bin":qkv_outputs,"projection_raw.bin":bytes(projections),"context_codes.bin":context}
    for name,(rows,width) in REQUIRED.items():
        require(len(expected[name])==rows*width,f"Expected {name} extent mismatch")
    manifest=dict(schema=1,layer=19,epoch=EPOCH,tag_base=target_tag_base,question_id="201030233",image_id="n54424",
                  image_roots=roots,post_units=units,text_slots=list(TEXT_SLOTS),post_gain_unit=POST_GAIN_EXPONENT,
                  text_source_unit=-26,source_pins=sources,inputs={k:sha(v) for k,v in inputs.items()},
                  expected={k:sha(v) for k,v in expected.items()})
    return inputs,expected,manifest


def prepare(directory,target_tag_base=TARGET_TAG_BASE):
    directory=Path(directory).resolve()
    require(directory.is_relative_to(CACHE.resolve()) and not directory.exists(),"Use a fresh project-cache fixture directory")
    inputs,expected,manifest=get_data(target_tag_base)
    directory.mkdir(parents=True)
    golden=directory/"expected"; golden.mkdir()
    for name,data in inputs.items():
        (directory/name).write_bytes(data)
    for name,data in expected.items():
        (golden/name).write_bytes(data)
    (directory/"manifest.json").write_text(json.dumps(manifest,indent=2)+"\n")
    return manifest


def verify(directory,actual_dir):
    directory=Path(directory).resolve(); actual_dir=Path(actual_dir).resolve(strict=True)
    require(directory!=actual_dir and not actual_dir.is_relative_to(directory),"Native evidence must be outside the fixture")
    manifest=json.loads((directory/"manifest.json").read_text())
    _,expected,recomputed=get_data(manifest["tag_base"])
    require(manifest==recomputed,"Input or expectation manifest changed")
    for name,h in manifest["inputs"].items():
        require(sha((directory/name).read_bytes())==h,f"Prepared source changed: {name}")
    compared={}
    for name,(rows,width) in REQUIRED.items():
        path=actual_dir/name
        require(path.is_file() and not path.is_symlink(),f"Missing regular native readback: {name}")
        require(not path.samefile(directory/"expected"/name),f"Readback aliases reference: {name}")
        data=path.read_bytes()
        require(len(data)==rows*width,f"Native {name} contains {len(data)} bytes, expected {rows*width}")
        if expected[name]!=data:
            offset=next(i for i,(a,b) in enumerate(zip(data,expected[name])) if a!=b)
            row,byte=divmod(offset,width)
            raise ValueError(f"{name} row {row} byte {byte}: native {data[offset]:02x}, expected {expected[name][offset]:02x}")
        compared[name]={"rows":rows,"bytes":len(data),"sha256":sha(data)}
    return compared


def verify_rows(directory,journal):
    """Validate ordered accepted hardware completions, independently of data readback."""
    info=json.loads((Path(directory)/"manifest.json").read_text())
    require(info["epoch"]==EPOCH and len(info["image_roots"])==IMAGE_ROWS,"Wrong frame manifest")
    sequence=tuple(range(5,246))+TEXT_SLOTS
    count=0
    with Path(journal).open() as stream:
        for line_no,line in enumerate(stream,1):
            words=line.split()
            if not words or words[0]!="ROW":
                continue
            require(len(words)==7 and count<len(sequence),f"Malformed or unexpected row event at line {line_no}")
            q=sequence[count]
            position=(5+info["image_roots"][q-5] if 5<=q<246 else q if q<5 else q+335)
            tag=info["tag_base"]+(q-5 if 5<=q<246 else q+241 if q<5 else q)
            expected=(q,position,tag,EPOCH,128,int(5<=q<246))
            actual=(int(words[1]),int(words[2]),int(words[3],16),int(words[4],16),int(words[5]),int(words[6]))
            require(actual==expected,f"Wrong row event {count}: observed {actual}, expected {expected}")
            count+=1
    require(count==len(sequence),f"Only {count} of 281 expected physical row completions")
    return {"image_completions":IMAGE_ROWS,"text_completions":len(TEXT_SLOTS),
            "data_line_acknowledgements":128*count,"image_metadata_acknowledgements":IMAGE_ROWS,
            "journal_sha256":sha(Path(journal).read_bytes())}


def verify_receipt(log,*,tag=0x19000000,generation=0x19000001,target_base=0x59000000):
    """Require exactly one successful mixed completion sampled on valid and ready."""
    packets=[]
    with Path(log).open() as stream:
        for line in stream:
            words=line.split()
            if words and words[0]=="MIXED_RECEIPT":
                require(len(words)==10,"Malformed public MIXED_RECEIPT record")
                packets.append(tuple(int(value,radix) for value,radix in
                                    zip(words[1:],(16,16,10,16,10,10,16,10,10))))
    wanted=(tag,generation,19,EPOCH,IMAGE_ROWS,len(TEXT_SLOTS),target_base,0,0)
    require(packets==[wanted],f"Public mixed receipt: observed {packets}, expected one {wanted}")
    return dict(zip(("tag","generation","layer","epoch","image_rows","text_rows","text_target_base","error","error_code"),
                    packets[0]))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    sub=cli.add_subparsers(dest="command",required=True)
    build=sub.add_parser("prepare");build.add_argument("directory",type=Path)
    build.add_argument("--target-tag-base",type=lambda v:int(v,0),default=TARGET_TAG_BASE)
    compare=sub.add_parser("verify");compare.add_argument("directory",type=Path);compare.add_argument("actual_dir",type=Path)
    compare.add_argument("--row-journal",type=Path,required=True);compare.add_argument("--receipt-log",type=Path,required=True)
    args=cli.parse_args()
    if args.command=="prepare":
        result=prepare(args.directory,args.target_tag_base)
        print(json.dumps({"epoch":result["epoch"],"rows":len(result["image_roots"]),"text_slots":len(result["text_slots"])}))
    else:
        print(json.dumps({"readbacks":verify(args.directory,args.actual_dir),
                          "rows":verify_rows(args.directory,args.row_journal),
                          "receipt":verify_receipt(args.receipt_log)},indent=2))
