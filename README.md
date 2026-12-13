# Tri-Oracle accelerator reproduction

SystemVerilog implementation of [Tri-Oracle](https://doi.org/10.1109/ISSCC49663.2026.11408987) using Taiwan Semiconductor Manufacturing Company (TSMC) 28HPC+.

## Synthesis

At 580 megahertz, 0.9 V and 125 °C, [incremental Genus synthesis](syn/tri_oracle_refine_retained_timing.tcl) improved worst reported setup slack from −6 to 0 picoseconds. The 20-core subsystem maps to 2,600,375 cells and 7.4293 mm² of cell area. [Netlist checks](syn/verify_retained_mapped_structure.py) found five four-core clusters and 623 compiled memories totaling 414,416 bytes. The [array check](syn/verify_retained_mapped_array_geometry.py) found 5,120 product lanes. Routed timing, energy per token and full-model accuracy remain open.

## Functional checks

- Xcelium matched 6,439,320 reference bytes across nine layer-19 output streams. A separate feed-forward test matched all 32,768 layer-20 codes for the first 16 image rows. [Testbench](verilog/tri_oracle_raw32_residual_commit_tb.sv) · [Numerical checker](syn/check_tri_oracle_raw32_residual_native.py)
- A layer-2 test verified 1,512 predicted skips. Each gate and up projection read 8,437,760 weight bytes against a calculated all-keep baseline of 11,534,336 bytes.
- In Verilator, the default fault tables corrupted all 30 reads of address zero across five single-port memories. Setting `numStuckAt=0` for fault-free simulation gave 144 correct reads across all six models, including 24 on the unchanged dual-port memory. [Directed memory test](syn/verify_tri_oracle_fault_free_sram.py)
- Verilator accepted the repaired [500-pin residual interface](syn/check_tri_oracle_residual_verilator_wrapper.py). A [partition check](syn/verify_tri_oracle_mapped_partition_interfaces.py) verified 1,840 pins across 50 additional generated blocks and rejected four deliberately incorrect interfaces. Whole-chip gate simulation remains open.

To generate the simulation views from licensed models, set `PDK_ROOT` to their directory and run

```sh
python3 syn/prepare_tri_oracle_verilator_memory_views.py --model-root "$PDK_ROOT" --output .cache/memory-views
python3 syn/prepare_tri_oracle_verilator_dual_read.py --views .cache/memory-views --output .cache/dual-read
```

Run [fault-free view generation](syn/qualify_tri_oracle_fault_free_views.py) with the mapped netlist (`--candidate`), testbench and design inputs (`--consumer`), five single-port views and the dual-port view from `.cache/dual-read` (`--memory-view`), and a new `--output` directory under `.cache/`. Compile those six views with the standard-cell library and `--timing +define+UNIT_DELAY`.
