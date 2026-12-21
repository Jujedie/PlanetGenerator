class_name PGTiledGlobalSimulationPipeline
extends RefCounted

signal phase_started(name: String)
signal tile_progress(phase: String, tile: Vector2i, completed: int, total: int)

## Production path for planets whose 1 km² grid exceeds the monolithic GPU
## envelope (radius above ~1630 km). Choice validated on 2026-12-21:
##
## 1. Coarse authoritative pass: the unchanged monolithic pipeline runs on a
##    grid k times coarser in each direction (each macro cell covers k x k
##    cells of 1 km²). Plates, ocean ratio, climate, hydrology (sink-free
##    drainage tree), biomes, regions and resources come from the same code as
##    every smaller planet.
## 2. Ocean ratio: a global GPU histogram of the detail heights gives the shift
##    that keeps exactly the macro fraction of cells below sea level.
## 3. Detail tiles: each 2048² tile of 1 km² cells is derived from the macro
##    textures (still resident) by tiled_detail_*.glsl and stored on disk.
##    Active VRAM = macro working set + one tile.
##
## A cell's result depends only on its absolute coordinates, the seed and the
## macro simulation, so the dataset is independent of the tile size.

const DETAIL_PHASE := "detail"

var params: Dictionary
var layout: Dictionary
var dimensions: Vector2i
var macro_dimensions: Vector2i
var factor := 1
var tile_size: int
var output_root: String
var generator: PGTiledGlobalGenerator
var store: PGPlanetTileStore
var gpu_runner: PGTiledPhaseGpuRunner
var cancel_token: PGGenerationCancelToken
var last_report: Dictionary = {}
var phase_reports: Dictionary = {}
var dataset_fingerprint := ""
var _macro_gpu: PGGPUContext
var _macro_orchestrator: PGGPUOrchestrator
var _cleaned_up := false
var _tile_bytes := 0
## Coarse preview maps exported by the macro pass ({map_name: path}).
var last_preview_files: Dictionary = {}

func _init(generation_params: Dictionary, root_dir: String) -> void:
	params = generation_params.duplicate(true)
	var radius := float(params.get("planet_radius", 150.0))
	tile_size = int(params.get("tile_size", PGPlanetGridContract.DEFAULT_TILE_SIZE))
	var requested_factor := int(params.get("tiled_coarse_factor", 0))
	if requested_factor <= 0:
		requested_factor = PGTiledGlobalGenerator.coarse_factor_for_radius(
			radius, mini(
				int(params.get("vram_budget_bytes", PGTiledGlobalGenerator.PREFERRED_VRAM_BUDGET_BYTES)),
				PGTiledGlobalGenerator.PREFERRED_VRAM_BUDGET_BYTES
			)
		)
	layout = PGPlanetGridContract.coarse_detail_layout(radius, requested_factor)
	dimensions = layout["fine_dimensions"]
	macro_dimensions = layout["macro_dimensions"]
	factor = int(layout["factor"])
	params["global_dimensions"] = dimensions
	params["resolution"] = dimensions
	params["global_cell_area_km2"] = float(layout["fine_cell_area_km2"])
	output_root = root_dir
	generator = PGTiledGlobalGenerator.new(dimensions, tile_size)
	generator.hard_vram_budget_bytes = int(params.get("vram_budget_bytes", PGTiledGlobalGenerator.HARD_VRAM_BUDGET_BYTES))
	generator.preferred_vram_budget_bytes = mini(generator.hard_vram_budget_bytes, PGTiledGlobalGenerator.PREFERRED_VRAM_BUDGET_BYTES)
	cancel_token = generator.cancel_token
	store = PGPlanetTileStore.new(output_root)
	dataset_fingerprint = PGTiledDatasetManifest.generation_fingerprint(params, dimensions, tile_size)
	generator.tile_completed.connect(_forward_tile_progress)

## Parameters of the coarse authoritative pass. Every parameter expressed as a
## number of cells (at 1 km² per cell) is converted to macro cells so that the
## coarse pass describes the same planet.
static func macro_parameters(generation_params: Dictionary, coarse_layout: Dictionary) -> Dictionary:
	var macro := generation_params.duplicate(true)
	var macro_dims: Vector2i = coarse_layout["macro_dimensions"]
	var k := int(coarse_layout["factor"])
	var area_ratio := float(k * k)
	macro["resolution"] = macro_dims
	macro["global_dimensions"] = macro_dims
	macro["global_cell_area_km2"] = float(coarse_layout["macro_cell_area_km2"])
	macro["tiled_global_generation"] = false
	macro["large_monolithic_lifecycle"] = PGTiledGlobalGenerator.exceeds_preferred_monolithic_budget(macro_dims)
	# Les tailles minimales d'eau (saltwater/freshwater_min_size) sont en km² et
	# converties par l'hydrologie via global_cell_area_km2 (lot L11).
	for key in ["nb_cases_regions", "nb_cases_ocean_regions", "land_department_target_cells",
			"ocean_department_target_cells"]:
		if macro.has(key):
			macro[key] = maxf(float(macro[key]) / area_ratio, 1.0)
	var max_dim := maxi(macro_dims.x, macro_dims.y)
	for key in ["region_iterations", "ocean_iterations"]:
		if macro.has(key):
			macro[key] = clampi(int(macro[key]), max_dim, max_dim * 2)
	return macro

func generate() -> Dictionary:
	var started := Time.get_ticks_msec()
	if not _prepare_resume_state():
		return {"ok": false, "reason": "dataset_state"}
	if int(params.get("planet_type", 0)) == 6:
		return {"ok": false, "reason": "gas_giant_uses_atmospheric_path"}

	# 1. Coarse authoritative simulation.
	emit_signal("phase_started", "macro_simulation")
	var macro_started := Time.get_ticks_msec()
	var macro_params := macro_parameters(params, layout)
	_macro_gpu = PGGPUContext.new(macro_dimensions)
	if _macro_gpu == null or _macro_gpu.rd == null:
		return {"ok": false, "reason": "rendering_device_unavailable"}
	_macro_orchestrator = PGGPUOrchestrator.new(_macro_gpu, macro_dimensions, macro_params)
	_macro_orchestrator.cancellation_probe = func() -> Dictionary:
		return {"cancelled": cancel_token.is_cancelled(), "reason": cancel_token.reason}
	_macro_orchestrator.run_simulation()
	if cancel_token.is_cancelled() or _macro_orchestrator.was_cancelled:
		return _finish_failure(started)
	var macro_vram := int(_macro_gpu.get_metrics_snapshot().get("peak_vram_bytes", 0))
	phase_reports["macro_simulation"] = {
		"ok": true,
		"macro_dimensions": [macro_dimensions.x, macro_dimensions.y],
		"factor": factor,
		"macro_cell_area_km2": layout["macro_cell_area_km2"],
		"elapsed_ms": Time.get_ticks_msec() - macro_started,
		"peak_vram_bytes": macro_vram,
		"phase_timings_ms": _macro_orchestrator.last_phase_timings_ms.duplicate(true),
	}

	gpu_runner = PGTiledPhaseGpuRunner.new(params, _macro_gpu, layout, tile_size)
	if not gpu_runner.is_ready():
		last_report = {"ok": false, "reason": "detail_runner_unavailable"}
		return _finish_failure(started)
	_tile_bytes = gpu_runner.tile_working_bytes()

	# 2. Exact ocean ratio: fraction of macro cells below sea level, then the
	# global histogram of detail heights.
	emit_signal("phase_started", "ocean_ratio")
	var ocean_started := Time.get_ticks_msec()
	var macro_fraction := gpu_runner.macro_below_sea_fraction()
	gpu_runner.reset_histogram()
	var plan := generator.build_tile_plan(0)
	for descriptor in plan:
		if cancel_token.is_cancelled():
			return _finish_failure(started)
		gpu_runner.accumulate_histogram(descriptor, cancel_token)
	var shift := gpu_runner.solve_height_shift(macro_fraction, dimensions.x * dimensions.y)
	shift["macro_fraction_below_sea"] = macro_fraction
	shift["fine_fraction_below_sea"] = float(shift["cells_below_after_shift"]) / float(dimensions.x * dimensions.y)
	shift["elapsed_ms"] = Time.get_ticks_msec() - ocean_started
	phase_reports["ocean_ratio"] = shift

	# 3. Detail tiles on disk.
	emit_signal("phase_started", DETAIL_PHASE)
	var bytes_per_cell := 0
	for value in PGTiledPhaseGpuRunner.LAYERS.values():
		bytes_per_cell += int(value)
	var detail_report := generator.run_phase(
		DETAIL_PHASE, output_root, PGTiledPhaseGpuRunner.HALO, bytes_per_cell,
		_detail_tile, 0, PGTiledPhaseGpuRunner.LAYERS.keys()
	)
	phase_reports[DETAIL_PHASE] = detail_report
	if not bool(detail_report.get("ok", false)):
		return _finish_failure(started)

	# 4. Coarse preview maps (same exporter as small planets).
	if bool(params.get("tiled_export_preview", true)):
		emit_signal("phase_started", "preview_export")
		var preview_dir := output_root.path_join("preview")
		DirAccess.make_dir_recursive_absolute(preview_dir)
		gpu_runner.cleanup()
		var preview := _macro_orchestrator.export_all_maps(preview_dir)
		phase_reports["preview_export"] = {"ok": not preview.is_empty(), "files": preview.size()}
		last_preview_files = preview.duplicate(true)

	var runtime := _runtime_report(started, macro_vram)
	var manifest_path := PGTiledDatasetManifest.save(
		output_root, params, dimensions, tile_size, phase_reports, _layout_report(), runtime
	)
	last_report = {
		"ok": not manifest_path.is_empty(), "cancelled": false,
		"manifest": manifest_path, "output_root": output_root,
		"dimensions": [dimensions.x, dimensions.y], "tile_size": tile_size,
		"layout": _layout_report(), "phase_reports": phase_reports,
		"physics": PGPlanetPhysics.report(params), "runtime": runtime,
	}
	_release_gpu()
	_write_resume_state("complete" if bool(last_report.get("ok", false)) else "in_progress")
	return last_report

func _detail_tile(descriptor: Dictionary, token: PGGenerationCancelToken) -> Dictionary:
	return gpu_runner.generate_tile(descriptor, token)

func _layout_report() -> Dictionary:
	var canonical: Vector2i = layout["canonical_dimensions"]
	return {
		"factor": factor,
		"canonical_dimensions": [canonical.x, canonical.y],
		"fine_dimensions": [dimensions.x, dimensions.y],
		"macro_dimensions": [macro_dimensions.x, macro_dimensions.y],
		"fine_cell_area_km2": layout["fine_cell_area_km2"],
		"macro_cell_area_km2": layout["macro_cell_area_km2"],
	}

func _prepare_resume_state() -> bool:
	DirAccess.make_dir_recursive_absolute(output_root)
	var state_path := output_root.path_join(".generation_state.json")
	if FileAccess.file_exists(state_path):
		var file := FileAccess.open(state_path, FileAccess.READ)
		if file != null:
			var parsed = JSON.parse_string(file.get_as_text())
			file.close()
			if parsed is Dictionary and str(parsed.get("fingerprint", "")) != dataset_fingerprint:
				# Never resume tiles from a different seed/parameter/version contract.
				PGPlanetTileStore._remove_tree(output_root)
				DirAccess.make_dir_recursive_absolute(output_root)
	return _write_resume_state("in_progress")

func _write_resume_state(status: String) -> bool:
	var final_path := output_root.path_join(".generation_state.json")
	var temp_path := final_path + ".tmp"
	var file := FileAccess.open(temp_path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify({
		"fingerprint": dataset_fingerprint,
		"status": status,
		"dimensions": [dimensions.x, dimensions.y],
		"tile_size": tile_size,
	}, "  ", true))
	file.close()
	if FileAccess.file_exists(final_path):
		DirAccess.remove_absolute(final_path)
	return DirAccess.rename_absolute(temp_path, final_path) == OK

func cancel(reason: String = "user") -> void:
	if generator != null:
		generator.cancel(reason)

func export_dataset(destination: String) -> bool:
	if not bool(last_report.get("ok", false)):
		return false
	return PGPlanetTileStore.copy_tree(output_root, destination)

func cleanup() -> void:
	if _cleaned_up:
		return
	_cleaned_up = true
	cancel("cleanup")
	_release_gpu()
	store = null
	generator = null

func _release_gpu() -> void:
	if gpu_runner != null:
		gpu_runner.cleanup()
		gpu_runner = null
	if _macro_orchestrator != null:
		_macro_orchestrator.cleanup()
		_macro_orchestrator = null
	if _macro_gpu != null:
		_macro_gpu.cleanup()
		_macro_gpu = null

func _finish_failure(started: int) -> Dictionary:
	var cancelled := cancel_token.is_cancelled()
	var reason := cancel_token.reason if cancelled else str(last_report.get("reason", "phase_failed"))
	last_report = {
		"ok": false, "cancelled": cancelled, "reason": reason,
		"phase_reports": phase_reports, "runtime": _runtime_report(started, 0),
	}
	_release_gpu()
	return last_report

func _runtime_report(started: int, macro_vram: int) -> Dictionary:
	var tile_bytes := _tile_bytes
	var peak := macro_vram + tile_bytes
	return {
		"elapsed_ms": Time.get_ticks_msec() - started,
		"macro_peak_vram_bytes": macro_vram,
		"tile_working_vram_bytes": tile_bytes,
		"estimated_peak_active_vram_bytes": peak,
		"preferred_vram_budget_bytes": generator.preferred_vram_budget_bytes if generator != null else 0,
		"within_preferred_budget": generator != null and peak <= generator.preferred_vram_budget_bytes,
		"hard_vram_budget_bytes": generator.hard_vram_budget_bytes if generator != null else 0,
		"within_hard_budget": generator != null and peak <= generator.hard_vram_budget_bytes,
		"full_resolution_texture_allocated": false,
	}

func _forward_tile_progress(phase: String, tile: Vector2i, completed: int, total: int) -> void:
	emit_signal("tile_progress", phase, tile, completed, total)
