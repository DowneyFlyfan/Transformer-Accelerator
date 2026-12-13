"""Check the reachable organization of a remotely stored, Genus-mapped Tri-Oracle chip.

Run in the local project. Only report text and module/instance headers cross SSH.
The inputs are a synthesis terminal receipt, its public manifest and compiler views.
"""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import shlex
import socket
import subprocess
import time

from audit_tri_oracle_memory355_accounting import capacity_bytes
from check_tri_oracle_paper300_gate import PAPER_RELATIVE, PAPER_SHA256


TOP = 'tri_oracle_retained_compute_top'
FAMILIES = {
    'tri_oracle_sram_memory_compute': 'compute',
    'tri_oracle_pe_array': 'array',
    'tri_oracle_core_head450': 'head_predictor',
    'tri_oracle_core_strip448': 'strip_predictor',
}
# Paper figure 31.6.2 labels the four per-core memory roles and shows the
# cluster/core geometry. Figure 31.6.7 prints the chip-wide label "405KB".
CORE_BYTES = {'inputs': 8192, 'weights': 8192, 'outputs': 2048, 'masks': 1024}
BANK = re.compile(r'fabric/clusters\[([0-4])\]\.unit/selected_bank\1\.block_instance/source_cluster/implementation')
CORE = re.compile(BANK.pattern + r'/cores\[([0-3])\]')
MEMORY = re.compile(r'TS\dN\d+\w+')
DEFINITION = re.compile(r'^module\s+(\w+)\s*\(')
MASTER = re.compile(r'^  ((?:tri_oracle_|TS\dN)\w+)\b')
INSTANCE = re.compile(r'\s*(\\\S+?|\w+)\s*\(')
PROJECTION = ['grep', '-E', '--no-group-separator', '-A1', '^module( |$)|^  (tri_oracle_|TS[0-9]N)', 'mapped.v']


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def hierarchy(text):
    modules = {}
    lines = text.splitlines()
    for index, line in enumerate(lines):
        if line == 'module' or line.startswith('module '):
            match = DEFINITION.match(line + ' ' + lines[index+1])
            require(match is not None, f'Unsupported module header at {line}')
            parent = match[1]
            require(parent not in modules, f'Duplicate module {parent}')
            modules[parent] = {}
        elif master := MASTER.match(line):
            child = INSTANCE.match(line[master.end():] + ' ' + lines[index+1])
            require(child is not None, f'Unsupported instance in {parent}: {line}')
            instance = child[1].removeprefix('\\')
            require(instance not in modules[parent], f'Duplicate {parent}/{instance}')
            modules[parent][instance] = master[1]
    return modules


def walk(modules, parent, prefix='', ancestors=()):
    require(parent not in ancestors, f'Recursive module {parent}')
    for name, master in modules[parent].items():
        path = f'{prefix}/{name}' if prefix else name
        yield path, master
        if not MEMORY.fullmatch(master):
            yield from walk(modules, master, path, (*ancestors, parent))


def compiler_geometry(manifest, expected_masters):
    sizes, pins = {}, {}
    for row in manifest.splitlines():
        expected_hash, name = row.split(maxsplit=1)
        library = Path(name)
        if library.parent.name != 'NLDM' or library.suffix != '.lib':
            continue
        lib = library.read_bytes()
        require(digest(lib) == expected_hash, f'Changed timing library {library}')
        master, = re.findall(rb'(?m)^\s*cell\s*\(\s*"?(\w+)"?\s*\)', lib)
        master = master.decode()
        require(master in expected_masters and master not in sizes, f'Unexpected library {master}')
        model = library.parent.parent / 'VERILOG' / library.with_suffix('.v').name
        data = model.read_bytes()
        size = capacity_bytes(data.decode(), master)
        block, = re.findall(rb'\bmemory\s*\(\s*\)\s*\{([^{}]*)\}', lib)
        word, = map(int, re.findall(rb'\bword_width\s*:\s*(\d+)\s*;', block))
        address, = map(int, re.findall(rb'\baddress_width\s*:\s*(\d+)\s*;', block))
        depth, remainder = divmod(8 * size, word)
        require(not remainder and (depth-1).bit_length() == address, f'Conflicting compiler views {master}')
        sizes[master] = {'words': depth, 'bits_per_word': word, 'bytes': size}
        pins[str(model)], pins[str(library)] = digest(data), expected_hash
    require(set(sizes) == set(expected_masters), 'Missing compiler views')
    return sizes, pins


def verify(receipt_path, manifest_path, host, prior_receipt_path=None):
    started = time.monotonic()
    receipt_data = receipt_path.read_bytes()
    receipt = json.loads(receipt_data)
    manifest = manifest_path.read_bytes()
    require(digest(Path(PAPER_RELATIVE).read_bytes()) == PAPER_SHA256, 'Wrong paper edition')

    def remote(args, directory=receipt['output_location']):
        prefix = 'cd ' + shlex.quote(directory) + ' && LC_ALL=C '
        return subprocess.check_output(['ssh', '-o', 'BatchMode=yes', '--', host, prefix + shlex.join(args)])

    source = receipt
    provenance = {}
    if 'prior_receipt_sha256' in receipt or 'refinement_verified' in receipt:
        require(prior_receipt_path is not None, 'Refinement requires --prior-receipt')
        data = prior_receipt_path.read_bytes()
        source = json.loads(data)
        require(digest(data) == receipt['prior_receipt_sha256'] and source['run_id'] == receipt['source_run'],
                'Refinement parent receipt mismatch')
        require(receipt['outcome'] == 'passed' and receipt['native_exit'] == 0 and receipt['refinement_verified'] is True
                and source['outcome'] == 'passed' and source['verified_mapped_output'] is True,
                'Unqualified synthesis or refinement')
        require(receipt['source_manifest_sha256'] == source['public_manifest_sha256'], 'Refinement manifest mismatch')
        checkpoint = receipt['source_checkpoint_sha256']
        require(checkpoint == source['artifacts']['optimized.db'] == source['available_stage_checkpoints']['optimized'],
                'Refinement parent checkpoint mismatch')
        require(remote(['sha256sum', 'optimized.db'], source['output_location']).split()[0].decode() == checkpoint,
                'Stored parent checkpoint differs from the refinement input')
        provenance = {str(prior_receipt_path): digest(data), 'parent/optimized.db': checkpoint}
    else:
        require(prior_receipt_path is None, 'Original synthesis does not take --prior-receipt')
    require(source['native_exit'] == 0 and source['mapped_design']['top'] == TOP, 'Wrong synthesis input')
    require(digest(manifest) == source['public_manifest_sha256'], 'Wrong library manifest')

    def pin_netlist():
        actual = remote(['sha256sum', 'mapped.v']).split()[0].decode()
        require(actual == receipt['artifacts']['mapped.v'], 'Mapped netlist digest differs from receipt')
        return actual

    netlist_hash = pin_netlist()
    report = remote(['cat', 'mapped_hierarchy.rpt'])
    require(digest(report) == receipt['artifacts']['mapped_hierarchy.rpt'], 'Wrong mapped hierarchy report')
    declared = {name: int(count) for name, count in re.findall(r'^memory (\w+) (\d+)$', report.decode(), re.M)}
    geometry, views = compiler_geometry(manifest.decode(), declared)
    projection = remote(PROJECTION)
    modules = hierarchy(projection.decode())
    pins = {str(receipt_path): digest(receipt_data), str(manifest_path): digest(manifest), PAPER_RELATIVE: PAPER_SHA256,
            'mapped.v': netlist_hash, 'mapped_hierarchy.rpt': digest(report), 'hierarchy_projection': digest(projection)}
    counts, cluster_owners, merges = Counter(), set(), set()
    cores, core_memory, aggregator = defaultdict(Counter), defaultdict(Counter), Counter()
    for path, master in walk(modules, TOP):
        bank = BANK.match(path)
        core = CORE.match(path)
        if master.startswith('tri_oracle_sram_compute_cluster'):
            require(BANK.fullmatch(path) is not None, f'Unexpected cluster at {path}')
            cluster_owners.add(bank[1])
        if master.startswith('tri_oracle_aggregator_token_merge_unit'):
            require(bank and path[bank.end():] == '/local_merge.token_merge', f'Unexpected merger at {path}')
            merges.add(bank[1])
        for family, role in FAMILIES.items():
            if master == family or master.startswith(family + '_'):
                require(core and path[core.end():].startswith('/'), f'Misplaced {role} at {path}')
                cores[core.groups()][role] += 1
        if MEMORY.fullmatch(master):
            counts[master] += 1
            size = geometry[master]['bytes']
            if core:
                role = re.fullmatch(r'/compute/(\w+)\[\d+\]', path[core.end():])
                require(role and role[1] in CORE_BYTES, f'Unaccounted per-core memory at {path}')
                core_memory[core.groups()][role[1]] += size
            elif bank and re.fullmatch(r'/aggregate_memory\[\d+\]', path[bank.end():]):
                aggregator[bank[1]] += size
    require(counts == declared, 'Netlist and mapped database memory counts differ')
    banks = set('01234')
    slots = {(bank, core) for bank in banks for core in '0123'}
    require(cluster_owners == merges == banks and set(cores) == set(core_memory) == slots, 'Incomplete core/cluster inventory')
    require(all(row == dict.fromkeys(FAMILIES.values(), 1) for row in cores.values()), 'Per-core block count differs')
    require(all(row == CORE_BYTES for row in core_memory.values()), 'Per-core memory differs')
    require(aggregator == dict.fromkeys(banks, 2048), 'Aggregator memory differs')
    pin_netlist()
    by_master = {m: {**geometry[m], 'instances': n} for m, n in sorted(counts.items())}
    total = sum(geometry[m]['bytes'] * n for m, n in counts.items())
    return {'synthesis_run': receipt['run_id'], 'node': socket.gethostname(), 'netlist_sha256': netlist_hash,
            'clusters': len(banks), 'cores_per_cluster': 4, 'blocks_per_core': dict.fromkeys(FAMILIES.values(), 1),
            'token_mergers_per_cluster': 1, 'bytes_per_core_by_role': CORE_BYTES, 'aggregator_bytes_per_cluster': 2048,
            'memory_instances': sum(counts.values()), 'by_master': by_master, 'compiled_bytes': total,
            'compiled_KiB': total / 1024, 'bytes_above_405_KiB': total - 405 * 1024, 'bytes_above_405_kB': total - 405000,
            'scope': 'Reachable synthesized blocks and compiled memory. Does not measure algorithms, accuracy, timing closure or physical implementation.',
            'evidence_sha256': {**pins, **views, **provenance}, 'elapsed_seconds': time.monotonic() - started}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('receipt', type=Path)
    parser.add_argument('--prior-receipt', type=Path, help='Original synthesis receipt for an incremental refinement')
    parser.add_argument('--manifest', type=Path, default=Path('syn/tri_oracle_retained_compute_inputs.sha256'))
    parser.add_argument('--host', default='pxie1')
    args = parser.parse_args()
    print(json.dumps(verify(args.receipt, args.manifest, args.host, args.prior_receipt), indent=2, sort_keys=True))
