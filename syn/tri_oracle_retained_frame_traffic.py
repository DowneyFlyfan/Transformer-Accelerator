"""Decode the seven public memory interfaces during one trained layer-19 frame."""
import re


PHASES = ("pre_normalization", "qkv", "head_prediction", "attention", "output_projection",
          "post_normalization", "retirement")
PORTS = ("projection_operand_read", "cache_write", "cache_read", "scalar_read", "scalar_write",
         "vector_write", "feature_write")
LINE = re.compile(
    r"^RETAINED_TRAFFIC phase=(\d+) port=(\d+) cycles=(\d+) headers=(\d+) "
    r"requested_bytes=(\d+) transferred_bytes=(\d+) completions=(\d+)$", re.MULTILINE)


def read_traffic(log):
    """Reconcile headers, data bytes and completions across phase boundaries."""
    cycles = {}
    ports = {}
    for fields in LINE.findall(log):
        p, k, duration, headers, requested, transferred, completions = map(int, fields)
        if p >= len(PHASES) or k >= len(PORTS) or duration <= 0:
            raise ValueError("Unknown or unexercised mixed-frame traffic phase or port")
        phase, port = PHASES[p], PORTS[k]
        if cycles.setdefault(phase, duration) != duration:
            raise ValueError(f"Inconsistent cycle count for {phase}")
        traffic = ports.setdefault(port, {})
        if phase in traffic:
            raise ValueError(f"Repeated traffic record for {phase}, {port}")
        traffic[phase] = dict(headers=headers, requested_bytes=requested,
                              transferred_bytes=transferred, completions=completions)
    if set(ports) != set(PORTS) or any(set(entries) != set(PHASES) for entries in ports.values()):
        raise ValueError("Incomplete mixed-frame traffic report")
    totals = {}
    for port, entries in ports.items():
        totals[port] = t = {key:sum(record[key] for record in entries.values())
                            for key in ("headers", "requested_bytes", "transferred_bytes", "completions")}
        if t["headers"] != t["completions"] or t["requested_bytes"] != t["transferred_bytes"]:
            raise ValueError(f"Outstanding request or undelivered bytes on {port}")
    # Counts already established on this exact 281-slot mixed frame from the
    # independently decoded projection trace and the physical row geometry.
    if totals["projection_operand_read"]["headers"] != 827200 or totals["cache_write"]["headers"] != 11240:
        raise ValueError("Physical projection traffic disagrees with the ordered transcript")
    if totals["vector_write"]["transferred_bytes"] != 2*241*2048:
        raise ValueError("Incomplete PRE and POST activation writes")
    if totals["feature_write"]["transferred_bytes"] != 241*768:
        raise ValueError("Incomplete trained POST feature writes")
    return dict(frame_cycles=sum(cycles.values()), phase_cycles=cycles, port_totals=totals,
                by_port_and_phase=ports,
                scope="Physical interface traffic and simulated cycles for one layer-19 frame under the test memory response schedule.")
