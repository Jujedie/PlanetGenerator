extends Node

func _ready() -> void:
	call_deferred("_run")

func _run() -> void:
	var venus := PGPlanetGridContract.logical_dimensions(6051.8)
	var generator := PGTiledGlobalGenerator.new(venus)
	var plan := generator.build_tile_plan(16)
	var grid := PGPlanetGridContract.tile_grid_dimensions(venus)
	var plan_ok := plan.size() == grid.x * grid.y and plan.size() == 120
	var budget := generator.validate_budget(64, 192)
	var budget_ok := bool(budget["within_hard_budget"]) and bool(budget["within_preferred_budget"])

	# Absolute sampling must agree in the overlapping halo of adjacent tiles.
	# PGTiledGlobalGenerator clamps tile_size to a minimum of 64. Use a 128x64
	# fixture so the plan contains two adjacent 64px tiles and their 4px halos.
	var test_generator := PGTiledGlobalGenerator.new(Vector2i(128, 64), 64)
	var test_plan := test_generator.build_tile_plan(4)
	if test_plan.size() < 2:
		push_error("Milestone 5 seam fixture requires at least two adjacent tiles; got %d" % test_plan.size())
		get_tree().quit(1)
		return
	var left: Dictionary = test_plan[0]
	var right: Dictionary = test_plan[1]
	var seam_ok := true
	for global_y in range(4, 60):
		for global_x in range(60, 68):
			var left_origin: Vector2i = left["sample_origin"]
			var right_origin: Vector2i = right["sample_origin"]
			var left_local := Vector2i(global_x - left_origin.x, global_y - left_origin.y)
			var right_local := Vector2i(global_x - right_origin.x, global_y - right_origin.y)
			var left_cell := PGTiledGlobalGenerator.absolute_cell_from_sample(left, left_local)
			var right_cell := PGTiledGlobalGenerator.absolute_cell_from_sample(right, right_local)
			seam_ok = seam_ok and left_cell == right_cell
			seam_ok = seam_ok and is_equal_approx(
				PGAbsoluteFieldSampler.unit_noise(left_cell, 12345, 2),
				PGAbsoluteFieldSampler.unit_noise(right_cell, 12345, 2)
			)

	# Coarse + detail layout: the macro grid of the smallest factor that fits
	# the 4 GiB preferred budget, and a fine grid that stays at 1 km².
	var factors := {
		1500.0: PGTiledGlobalGenerator.coarse_factor_for_radius(1500.0),
		3390.0: PGTiledGlobalGenerator.coarse_factor_for_radius(3390.0),
		6371.0: PGTiledGlobalGenerator.coarse_factor_for_radius(6371.0),
	}
	var layout_ok := int(factors[1500.0]) == 2 and int(factors[3390.0]) == 3 and int(factors[6371.0]) == 6
	for radius in factors.keys():
		var layout := PGPlanetGridContract.coarse_detail_layout(float(radius), int(factors[radius]))
		var fine: Vector2i = layout["fine_dimensions"]
		var macro: Vector2i = layout["macro_dimensions"]
		layout_ok = layout_ok and fine == macro * int(factors[radius])
		layout_ok = layout_ok and absf(float(layout["fine_cell_area_km2"]) - 1.0) < 0.002
		layout_ok = layout_ok and PGTiledGlobalGenerator.fits_monolithic_envelope(
			macro, PGTiledGlobalGenerator.MACRO_WORKING_BYTES_PER_CELL,
			PGTiledGlobalGenerator.PREFERRED_VRAM_BUDGET_BYTES - PGTiledGlobalGenerator.DETAIL_TILE_RESERVE_BYTES
		)
	var earth := PGPlanetGridContract.logical_dimensions(6371.0)
	layout_ok = layout_ok and earth == Vector2i(31939, 15970)

	var passed = plan_ok and budget_ok and seam_ok and layout_ok
	print("[Milestone5] tiles=", plan.size(), " budget=", budget,
		" absolute_halo_seam=", seam_ok, " coarse_factors=", factors, " layout=", layout_ok)
	get_tree().quit(0 if passed else 1)
