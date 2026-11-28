// Optional calibrated-spool extension of the existing trained predictor test.
// Select BOTH tri_oracle_trained_head_prediction_tb and
// tri_oracle_complete_memory_inventory as explicit Xcelium tops.
// Existing +FIXTURE predictor inputs and +CONTEXT_ROOT calibrated late inputs
// remain external. The hardware mask collector is the only mask producer.
`define TRI_ORACLE_CALIBRATED_PREDICTED_SPOOL
`include "verilog/live_predicted_attention_frame/bundle.sv"
