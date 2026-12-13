"""Verify the registered product lanes and row outputs of the refined mapped compute subsystem."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import time

from verify_retained_mapped_structure import (
    CORE, PAPER_RELATIVE, PAPER_SHA256, PROJECTION, TOP, hierarchy, require, walk,
)


# Project only the module headers and complete instances for the two pipeline
# boundaries. Netlist storage stays on the synthesis host.
ARRAY_PROJECTION = r"""
/^module[[:space:]]+tri_oracle_pe_array(_[0-9]+)?\(/ { array = 1; print; next }
array && /^endmodule/ { array = 0; next }
array && (/^  (input|output) \[/ || /\\product\[[0-9]+\]\.value_reg\[/ ||
          /\\reduction\[2\]\.row\[[0-9]+\]\.sum\[0\]\.value_reg\[/) {
    text = $0
    while (text !~ /;[[:space:]]*$/ && getline > 0) text = text " " $0
    print text
}
"""
PRODUCT = re.compile(r'\\product\[(\d+)\]\.value_reg\[(\d+)\]')
ROW = re.compile(r'\\reduction\[2\]\.row\[(\d+)\]\.sum\[0\]\.value_reg\[(\d+)\]')
PORTS = {'input [2047:0] operand_a, operand_b;', 'input [255:0] lane_enable;',
         'output [607:0] out_sums;'}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify(receipt_path, structure_path, host):
    start = time.monotonic()
    raw = receipt_path.read_bytes()
    receipt = json.loads(raw)
    summary = structure_path.read_bytes()
    inventory = json.loads(summary)['result']
    source_hash = receipt['artifacts']['mapped.v']
    require(receipt['native_exit'] == 0 and receipt['refinement_verified'] is True and
            receipt['run_id'] == inventory['synthesis_run'] and
            inventory['netlist_sha256'] == source_hash and inventory['clusters'] == 5 and
            inventory['cores_per_cluster'] == 4, 'Candidate differs from qualified synthesis')
    require(sha(Path(PAPER_RELATIVE).read_bytes()) == PAPER_SHA256, 'Paper edition changed')

    def remote(args):
        cmd = 'cd ' + shlex.quote(receipt['output_location']) + ' && LC_ALL=C ' + shlex.join(args)
        return subprocess.check_output(['ssh', '-o', 'BatchMode=yes', '--', host, cmd])

    def pin():
        require(remote(['sha256sum', 'mapped.v']).split()[0].decode() == source_hash, 'Netlist changed')

    pin()
    modules = hierarchy(remote(PROJECTION).decode())
    per_core = {}
    for path, master in walk(modules, TOP):
        if re.fullmatch(r'tri_oracle_pe_array(?:_\d+)?', master):
            core = CORE.match(path)
            require(core and path[core.end():] == '/compute/compute', f'Unexpected array at {path}')
            require(core.groups() not in per_core, f'Duplicate array at {path}')
            per_core[core.groups()] = master
    require(set(per_core) == {(str(c), str(k)) for c in range(5) for k in range(4)},
            'Missing cluster or core')
    projected = remote(['awk', ARRAY_PROJECTION, 'mapped.v'])
    observed = {}
    for raw_line in projected.decode().splitlines():
        line = ' '.join(raw_line.split())
        if line.startswith('module '):
            master = line.split()[1].split('(')[0]
            require(master not in observed, f'Duplicate definition of {master}')
            ports, products, row_bits, data = set(), set(), set(), defaultdict(set)
            observed[master] = ports, products, row_bits, data
        elif line.startswith(('input ', 'output ')):
            ports.add(line)
        else:
            role = PRODUCT.search(line)
            is_product = role is not None
            if role is None:
                role = ROW.search(line)
            require(role and re.match(r'^DF\w+BWP12T40P140 ', line), f'Unrecognized register: {line[:110]}')
            idx, bit = map(int, role.groups())
            pins = {key: value.strip() for key, value in re.findall(r'\.(\w+)\s*\(([^()]*)\)', line)}
            target = f'\\product[{idx}].value [{bit}]' if is_product else f'out_sums[{idx * 19 + bit}]'
            require(pins.get('CP') == 'clk' and pins.get('Q') == target,
                    f'{master} register does not drive {target}')
            # Both simple D flops and native flops with integrated hold muxes are legal.
            paths = [pins[p] for p in ('D', 'DA', 'DB') if p in pins and pins[p] != target]
            require(len(paths) == 1 and re.fullmatch(r'\w+', paths[0]), f'{master} invalid data at {target}')
            bits = products if is_product else row_bits
            require((idx, bit) not in bits, f'{master} duplicates {target}')
            bits.add((idx, bit))
            data['product' if is_product else 'row'].add(paths[0])
    require(set(observed) == set(per_core.values()), 'Unaccounted array module')
    expected_products = {(p, b) for p in range(32 * 8) for b in range(16)}
    expected_outputs = {(r, b) for r in range(32) for b in range(19)}
    for master, (ports, products, rows, data) in observed.items():
        require(ports == PORTS and products == expected_products and rows == expected_outputs,
                f'{master} has incorrect ports, product registers or row outputs')
        require(len(data['product']) == len(products) and len(data['row']) == len(rows),
                f'{master} contains shared data inputs at a pipeline boundary')
    pin()
    return dict(synthesis_run=receipt['run_id'], physical_cores=len(per_core),
                reachable_array_masters=len(observed), rows_per_core=32, products_per_row=8,
                mapped_product_width=16, mapped_row_width=19,
                registered_product_lanes=len(per_core) * 32 * 8,
                product_register_bits=len(per_core) * len(expected_products),
                row_output_register_bits=len(per_core) * len(expected_outputs),
                scope='Mapped pipeline register and port geometry against Figure 31.6.2. Multiplication truth tables, operating throughput, and routed behavior are outside this check.',
                evidence_sha256={str(receipt_path):sha(raw), str(structure_path):sha(summary),
                                 PAPER_RELATIVE:PAPER_SHA256, 'mapped.v':source_hash,
                                 'array_projection':sha(projected)}, wall_seconds=time.monotonic()-start)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('synthesis_receipt', type=Path)
    parser.add_argument('structure_receipt', type=Path)
    parser.add_argument('--host', default='pxie1')
    args = parser.parse_args()
    print(json.dumps(verify(args.synthesis_receipt, args.structure_receipt, args.host), indent=2))
