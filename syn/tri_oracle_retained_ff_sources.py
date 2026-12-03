"""Append the retained POST-to-feed-forward candidate to an existing retained parent bundle."""


def with_retained_ff(lines):
    """Preserve the caller's fabric/SRAM bindings and add only the feed-forward dependencies."""
    result = list(lines)
    add = (
        "tri_oracle_row_metadata_reader", "tri_oracle_clipping_write_pair",
        "tri_oracle_correction_frame_control", "tri_oracle_external_row_tensor",
        "tri_oracle_row_nonlinear_borrowed", "tri_oracle_external_row_shared",
        "tri_oracle_external_row_frame", "tri_oracle_post_feature_reader_v1",
        "retained_frame_ff/tri_oracle_FF_frame_types_v2",
        "retained_frame_ff/tri_oracle_FF_registered_poison_v1",
        "retained_frame_ff/tri_oracle_FF_owned_bus_v1",
        "retained_frame_ff/calibrated_raw32_recode_math_v1", "tri_oracle_calibrated_raw32_lane_v1",
        "retained_frame_ff/tri_oracle_raw32_residual_commit_frame_v4",
        "retained_frame_ff/tri_oracle_row_unit_batch_adapter_v2",
        "retained_frame_ff/tri_oracle_post_feature_prediction_batch_v1",
        "retained_frame_ff/tri_oracle_retained_POST_FF_frame_v4",
        "retained_frame_ff/tri_oracle_pre_post_normalizer_frame_next_c_fenced_v1",
        "retained_frame_ff/tri_oracle_retained_ff_handoff_v1",
    )
    required = (
        "retained_frame_ff/raw32_residual_packages_v1","tri_oracle_next_c_types_v1",
        "tri_oracle_fabric_owner_mux","attention_post/tri_oracle_retained_image_post_normalizer_v1",
    )
    for name in required:
        if result.count(f'`include "verilog/{name}.sv"') != 1:
            raise ValueError("Expected one retained parent source " + name)
    # The parent has a typed frame programming port even when the FF hardware
    # is removed at elaboration. Compile the type and all clients before it.
    parent = '`include "verilog/attention_post/tri_oracle_retained_image_post_normalizer_v1.sv"'
    position = result.index(parent)
    for name in add:
        entry = f'`include "verilog/{name}.sv"'
        if entry not in result:
            result.insert(position, entry)
            position += 1
    return result
