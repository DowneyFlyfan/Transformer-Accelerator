"""Exercise retained-output admission and publication faults on real trained prefixes."""

import argparse
import hashlib
import json
from pathlib import Path
import re

import run_tri_oracle_retained_output_query5 as trained


ALIAS = "verilog/attention_post/retained_frame_output_alias_checks.svh"
FAILURE = "verilog/attention_post/retained_frame_output_metadata_fault.svh"


def with_cache_alias(bench):
    replace = trained.replace_one
    bench = replace(bench, f'`include "{trained.POST_INCLUDE}"',
                    f'`include "{trained.POST_INCLUDE}"\n    `include "{ALIAS}"')
    instance = "#(.PREDICT_HEADS(PREDICT_HEADS)) dut ("
    bench = replace(bench, instance, instance + """
        .row_post_job(probed_row_job),.cfg_cache_base(alias_probe ? CACHE+64'h08000000 : cfg_cache_base),""")
    bench = replace(bench, "if(row_valid && row_ready)begin", "if(row_valid && row_ready && !alias_probe)begin")
    return replace(bench, "            rows_checked++;", """            rows_checked++;
            if(rows_checked==1)probe_cache_alias();""")


def with_metadata_fault(bench, work):
    replace = trained.replace_one
    monitor = (trained.ROOT / trained.POST_INCLUDE).read_text()
    ack = "if(post_owned && wr_rsp_valid && wr_rsp_ready)begin"
    # On an errored response the peer releases the write slot without committing
    # either metadata word to the acknowledged-output capture.
    monitor = replace(monitor, ack, """if(post_owned && wr_rsp_valid && wr_rsp_ready && wr_error)begin
        check(post_reply && ack_delay==0 && post_wbase==POST_META+image_meta_offset &&
              residual_writes==128 && metadata_writes==0,"reject final metadata; no metadata commit");
        post_reply<=0;
    end else """ + ack)
    peer = work / "retained_frame_metadata_error_peer.svh"
    peer.write_text(monitor)
    bench = replace(bench, f'`include "{trained.POST_INCLUDE}"',
                    f'`include "{peer.relative_to(trained.ROOT)}"\n    `include "{FAILURE}"')
    bench = replace(bench, "assign wr_error=0;", "assign wr_error=metadata_write_error;")
    bench = replace(bench, '&& !reset_required,"bounded healthy production owner/cache/row"',
                    '&& (!reset_required || failed_metadata_responses==1),"bounded run; reset only after injected failure"')
    return replace(bench, "            finish_post_row();", "            finish_metadata_fault();"), peer


def verify_metadata_failure(work, code, plans):
    log = (work / "console.log").read_text()
    errors = []
    marker = "RETAINED_METADATA_FAULT_PASS query=5 rank=0 root=0 raw_acks=128 errors=1 metadata_ack=0 recovered=1"
    warnings = sorted(set(re.findall(r"\*W,(\w+)", log)))
    if (code or log.splitlines().count(marker) != 1 or "RETAINED_POST_PASS" in log or
            re.search(r"^\w+: \*[EF],", log, re.M) or set(warnings) - {"NODNTW"}):
        errors.append("Xcelium or metadata-fault terminal")
    reference = json.loads((trained.COMPARE / "reference.json").read_bytes())
    _, payloads = trained.read_image_rows(0, 1, reference)
    attention = (trained.COMPARE / "codes.hex").read_text().splitlines()[5*32:6*32]
    expected = {
        "actual_codes.bin": b"".join(bytes.fromhex(word)[::-1] for word in attention),
        "actual_O_dots.bin": payloads["expected_O_raw"],
        "actual_O_codes.bin": payloads["expected_O_codes"],
        "actual_POST_raw.bin": payloads["expected_POST_raw"],
        "actual_POST_metadata.bin": b"",
    }
    hashes = {}
    for name, wanted in expected.items():
        path = work / name
        if not path.is_file():
            errors.append(name)
            continue
        actual = path.read_bytes()
        hashes[name] = {"bytes": len(actual), "sha256": hashlib.sha256(actual).hexdigest()}
        if actual != wanted:
            errors.append(name)
    headers = work / "accepted_headers.bin"
    if headers.is_file():
        with headers.open("rb") as stream:
            for plan in plans:
                traffic = plan["traffic"]
                size = 9 * traffic["counts"]["total"]["headers"]
                records = stream.read(size)
                if len(records) != size or hashlib.sha256(records).hexdigest() != traffic["ordered_header_sha256"]:
                    errors.append(f"Operand traffic for batch {plan['first']}")
            if stream.read(1):
                errors.append("Trailing operand traffic")
    else:
        errors.append("Missing operand traffic")
    return {"passed": not errors, "errors": errors, "native_exit": code, "warning_codes": warnings,
            "outputs": hashes, "paper_matching": False, "physical_advancement_allowed": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", choices=("cache-alias", "metadata-error"))
    parser.add_argument("--work", required=True, type=Path)
    args = parser.parse_args()
    work = args.work.resolve()
    trained.admit_work(work)
    count = 2 if args.control == "cache-alias" else 1
    bundle, sim_args, sources, plans = trained.prepare(work, False, 0, count)
    bench = work / (trained.TOP + ".sv")
    if args.control == "cache-alias":
        bench.write_text(with_cache_alias(bench.read_text()))
        changed = [bench, trained.ROOT / ALIAS]
    else:
        source, peer = with_metadata_fault(bench.read_text(), work)
        bench.write_text(source)
        changed = [bench, peer, trained.ROOT / FAILURE]
    for path in [*changed, Path(__file__).resolve()]:
        sources[str(path.relative_to(trained.ROOT))] = trained.file_hash(path)
    code, wall = trained.execute(work, bundle, sim_args, sources, plans)
    if args.control == "cache-alias":
        result = trained.verify(work, code, plans, False, 0, count)
        lines = (work / "console.log").read_text().splitlines()
        marks = [line.split()[0:2] for line in lines if line.startswith(("RETAINED_POST_PASS ", "RETAINED_CACHE_ALIAS_REJECT "))]
        if marks != [["RETAINED_POST_PASS", "query=5"], ["RETAINED_CACHE_ALIAS_REJECT", "query=5"],
                     ["RETAINED_POST_PASS", "query=6"]]:
            result["errors"].append("Missing ordered successful-row, rejected alias, recovered-row sequence")
            result["passed"] = False
    else:
        result = verify_metadata_failure(work, code, plans)
    result.update(control=args.control, wall_seconds=wall)
    (work / "verification.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result), flush=True)
    return int(not result["passed"])


if __name__ == "__main__":
    raise SystemExit(main())
