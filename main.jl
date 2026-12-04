@use "./engine" running stop_worker! deps_installed find_js_runtime compile_sync compile_glb_sync export_file_sync
@use "./source_edit" starter_circuit slugify_name can_move_component rewrite_component_pcb_pos rewrite_component_sch_pos rewrite_component_rotation rewrite_param_default
@use "./circuit_view" CircuitView
@use "./view" CircuitExtFile CircuitFile is_circuit_file CircuitExportFormat CIRCUIT_EXPORT_FORMATS circuit_block_names bom_table_rows active_circuit_view has_active_circuit export_circuit_cmd! check_circuit_cmd! new_circuit_board! install_tscircuit_compiler! tscircuit_tick! register!

start(L::Module) = (register!(L); nothing)

export start, running, stop_worker!, deps_installed, find_js_runtime,
       compile_sync, compile_glb_sync, export_file_sync,
       starter_circuit, slugify_name, can_move_component,
       rewrite_component_pcb_pos, rewrite_component_sch_pos, rewrite_component_rotation, rewrite_param_default,
       CircuitView, CircuitExtFile, CircuitFile, is_circuit_file,
       CircuitExportFormat, CIRCUIT_EXPORT_FORMATS,
       circuit_block_names, bom_table_rows, active_circuit_view, has_active_circuit,
       export_circuit_cmd!, check_circuit_cmd!, new_circuit_board!, install_tscircuit_compiler!,
       tscircuit_tick!, register!
