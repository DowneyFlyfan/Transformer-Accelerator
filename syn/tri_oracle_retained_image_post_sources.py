"""Build the Xcelium source list for the composed retained-image POST normalizer."""
from run_tri_oracle_retained_frame_attention import source_lines
from tri_oracle_retained_ff_sources import with_retained_ff


def image_post_sources():
    lines = source_lines(online=True, predict=True)
    # The frame helper ends with its standalone testbench. The caller selects
    # the composed hierarchy or supplies a testbench for that hierarchy.
    if not lines.pop().endswith('/retained_frame_attention_e2e_tb.sv"'):
        raise ValueError("Unexpected retained-frame source list")
    files = (
        "attention_post/tri_oracle_spool_output_projection_v1.sv",
        "retained_frame_ff/raw32_residual_packages_v1.sv",
        "tri_oracle_attention_residual_precision.sv",
        "tri_oracle_attention_residual_store.sv",
        "tri_oracle_residual_replay_row.sv",
        "tri_oracle_residual_external_writer.sv",
        "attention_post/tri_oracle_text_residual_publisher_v1.sv",
        "attention_post/tri_oracle_attention_raw_row_publisher_v1.sv",
        "attention_post/tri_oracle_attention_output_row_v1.sv",
        "attention_post/tri_oracle_retained_frame_output.sv",
        "tri_oracle_next_c_types_v1.sv",
        "tri_oracle_normalized_row_stage.sv",
        "tri_oracle_shared_metadata_store.sv",
        "tri_oracle_external_write_mux.sv",
        "tri_oracle_normalized_image_compactor.sv",
        "tri_oracle_fused_input_normalizer_wide_v1.sv",
        "tri_oracle_fused_input_sign_normalizer_wide_v1.sv",
        "tri_oracle_raw32_gamma24_reader_v1.sv",
        "tri_oracle_memory_input_normalizer_wide_v1.sv",
        "tri_oracle_raw32_frame_source_v1.sv",
        "tri_oracle_raw32_frame_parent_client_v2.sv",
        "tri_oracle_post_normalized_row_writer_v1.sv",
        "tri_oracle_post_feature_store_v1.sv",
        "attention_post/tri_oracle_pre_qkv_shift_bias_v1.sv",
        "attention_post/tri_oracle_retained_image_post_normalizer_v1.sv",
    )
    lines.extend(f'`include "verilog/{name}"' for name in files)
    return with_retained_ff(lines)
