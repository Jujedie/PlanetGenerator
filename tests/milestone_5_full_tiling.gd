extends Node

func _ready() -> void:
	call_deferred("_run")

func _run() -> void:
	var venus := PGPlanetGridContract.logical_dimensions(6051.8)
	var selection_ok := PGTiledGlobalGenerator.should_use_tiled(venus)
	# 7520×3760 is below both the 8192 texture edge and the 5 GiB hard
	# working-set envelope. Production must therefore use the exact monolithic
	# pipeline rather than the experimental tiled approximation.
	var production_size := Vector2i(7520, 3760)
	var production_monolithic_ok := (
		PGTiledGlobalGenerator.fits_monolithic_envelope(production_size)
		and not PGTiledGlobalGenerator.should_use_tiled(production_size)
	)
	var production_limit := PGTiledGlobalGenerator.last_monolithic_dimensions_for_aspect(
		production_size
	)
	production_monolithic_ok = (
		production_monolithic_ok and production_limit == Vector2i(8192, 4096)
	)
	var max_plan := PGTiledGlobalGenerator.new(venus).build_tile_plan(128)
	var max_plan_ok := max_plan.size() == 120
	var budget := PGTiledGlobalGenerator.new(venus).validate_budget(128, 33)
	var budget_ok := bool(budget["within_hard_budget"]) and int(budget["sample_edge"]) <= PGTiledGlobalGenerator.MAX_TILE_SAMPLE_EDGE

	# Small end-to-end coarse + detail generation run twice with different tile
	# sizes. Identical layers prove that the detail pass depends only on
	# absolute coordinates and on the macro simulation, not on tile borders.
	var params := PGParameterSchema.defaults()
	params["seed"] = 424242
	params["planet_type"] = 0
	params["planet_radius"] = 100.0
	params["avg_temperature"] = 15.0
	params["tiled_coarse_factor"] = 2
	params["tiled_export_preview"] = false
	params["large_monolithic_lifecycle"] = false
	params["vram_budget_bytes"] = 512 * 1024 * 1024
	var first_params := params.duplicate(true); first_params["tile_size"] = 64
	var second_params := params.duplicate(true); second_params["tile_size"] = 128
	var root_a := "user://m5_full_test_a"
	var root_b := "user://m5_full_test_b"
	PGPlanetTileStore._remove_tree(root_a)
	PGPlanetTileStore._remove_tree(root_b)
	var first := PGTiledGlobalSimulationPipeline.new(first_params, root_a)
	var report_a := first.generate()
	first.cleanup()
	first = null
	var second := PGTiledGlobalSimulationPipeline.new(second_params, root_b)
	var report_b := second.generate()
	second.cleanup()
	second = null
	var generated_ok := bool(report_a.get("ok", false)) and bool(report_b.get("ok", false))
	var seam_ok := generated_ok
	if generated_ok:
		var dims := Vector2i(report_a["dimensions"][0], report_a["dimensions"][1])
		for layer in PGTiledPhaseGpuRunner.LAYERS.keys():
			var bpp := int(PGTiledPhaseGpuRunner.LAYERS[layer])
			var reader_a := PGTileWindowReader.new(PGPlanetTileStore.new(root_a), dims, 64)
			var reader_b := PGTileWindowReader.new(PGPlanetTileStore.new(root_b), dims, 128)
			var data_a := reader_a.read_window(str(layer),0,Vector2i.ZERO,dims,bpp)
			var data_b := reader_b.read_window(str(layer),0,Vector2i.ZERO,dims,bpp)
			seam_ok = seam_ok and data_a == data_b and not data_a.is_empty()

	var cancel_pipeline := PGTiledGlobalSimulationPipeline.new(first_params, "user://m5_cancel_test")
	cancel_pipeline.cancel("acceptance_test")
	var cancelled := cancel_pipeline.generate()
	var cancellation_ok := bool(cancelled.get("cancelled", false)) or str(cancelled.get("reason", "")) == "acceptance_test"
	cancel_pipeline.cleanup()
	cancel_pipeline = null
	PGGPUContext.shutdown_shared_device()

	var passed := (
		selection_ok
		and production_monolithic_ok
		and max_plan_ok
		and budget_ok
		and generated_ok
		and seam_ok
		and cancellation_ok
	)
	print("[Milestone5-Full] max_tiles=",max_plan.size()," budget=",budget,
		" production_7520_monolithic=",production_monolithic_ok,
		" generated=",generated_ok," tile_boundary_invariant=",seam_ok," cancellation=",cancellation_ok)
	get_tree().quit(0 if passed else 1)
