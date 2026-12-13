# Tri-Oracle accelerator reproduction

SystemVerilog reproduction of [Tri-Oracle](https://doi.org/10.1109/ISSCC49663.2026.11408987), adapting the design to Taiwan Semiconductor Manufacturing Company (TSMC) 28HPC+.

Verified with Cadence Xcelium:

- One continuous layer-19 run verified token merging, attention, output projection and residual writes for 241 image and 40 text tokens, plus image normalization. All nine output streams matched 6,439,320 reference bytes.
- Reusing the verified layer-19 residuals, the feed-forward test regenerated all 241 normalized image rows. The first 16 matched all 32,768 layer-20 codes, including rows with predicted skips and clipping corrections.
- A layer-2 row verified 1,512 predicted skips. Gate and up matrix reads were 8,437,760 bytes each; the calculated, unexecuted all-KEEP reference is 11,534,336 bytes each.
- Shared-normalizer handoff retained the 264-row frame and memory lease. Separate component tests passed 88 protocol controls.
- The [reset-retention variant](verilog/native_persistent_reset/primitive_retention_tb_v1.sv) preserved merge, sign and token-size state across compute resets in 20 arrays. [Compile separately](syn/tri_oracle_persistent_reset_sources.json).
- The [batch adapter](verilog/retained_frame_ff/row_unit_batch_adapter_component_tb_v1.sv) passed 20 component scenarios: 16-token batches, an 8-token tail, stalls and faults. Its memory endpoints are mocked. [Compile separately](syn/tri_oracle_FF_batch_adapter_sources.json).
- The [calibrated residual controller](verilog/retained_frame_ff/tri_oracle_raw32_residual_commit_frame_v4.sv) passed 20 [configuration tests](syn/run_tri_oracle_real_C_cfg_idle_component_v1.py): two first-row checks and 18 injected faults. Feed-forward data, memory and ownership use test models.

[Native testbench](verilog/tri_oracle_raw32_residual_commit_tb.sv) · [Protocol controls](verilog/tri_oracle_raw32_residual_protocol_tb.sv) · [Numerical checker](syn/check_tri_oracle_raw32_residual_native.py)

[Incremental synthesis](syn/tri_oracle_refine_retained_timing.tcl) improved the 20-core subsystem’s worst reported pre-layout setup slack from −6 to 0 ps at 580 MHz (0.9 V, 125 °C). Genus reported 2,600,375 cells, 7.4293 mm² of cell area and zero timing-loop breakers. The [netlist check](syn/verify_retained_mapped_structure.py) confirmed five four-core clusters and 623 compiled memories totaling 414,416 bytes. A [register check](syn/verify_retained_mapped_array_geometry.py) found 32 rows of eight product lanes per core, 5,120 lanes in total. Routed timing, energy per token and full-model accuracy remain open.

Data, memory libraries, build outputs, logs and verification records stay in `.cache/`. Memory models and trained weights must be supplied locally.
