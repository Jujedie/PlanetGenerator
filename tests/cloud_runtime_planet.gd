extends Node
## Lot L17 : simulation de nuages sur une planète Earth-like générée.
##
## - la couverture nuageuse moyenne reste stable à ±5 % sur 1000 pas ;
## - aucune couture visible au méridien 180° ;
## - les nuages mêlent voiles translucides et cœurs opaques ;
## - get_cloud_cover_at() relit la texture rendue ;
## - sur une année simulée, au moins un cyclone naît puis se dissipe, au bon
##   hémisphère ; le nombre de naissances est de l'ordre de la cadence demandée ;
## - le coût d'un pas à 1024x512 est mesuré et publié (lavapipe : CPU, donc
##   très au-dessus d'un GPU réel).

const C := preload("res://tests/cloud_test_common.gd")
const PLANET_RADIUS_KM := 75.0
const SEED := 2577655122


func _ready() -> void:
	call_deferred("_run")


func _generate() -> Dictionary:
	var resolution: Vector2i = PGPlanetGridContract.logical_dimensions(PLANET_RADIUS_KM)
	var p: Dictionary = PGParameterSchema.defaults()
	p["seed"] = SEED
	p["planet_type"] = PGPlanetData.TYPE_TERRAN
	p["avg_temperature"] = 15.0
	p["ocean_ratio"] = 71.0
	p["resolution"] = resolution
	p["global_dimensions"] = resolution
	p["planet_radius"] = PLANET_RADIUS_KM
	p["large_monolithic_lifecycle"] = false
	p["avg_precipitation"] = p.get("global_humidity", 0.5)
	p["global_cell_area_km2"] = PGPlanetGridContract.effective_cell_area_km2(PLANET_RADIUS_KM, resolution)
	p["saltwater_min_size"] = float(p["freshwater_max_size"]) + 1.0
	p["region_iterations"] = maxi(resolution.x, resolution.y) * 2
	p["ocean_iterations"] = maxi(resolution.x, resolution.y) * 2
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		return {}
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	orchestrator.run_simulation()
	var layers := {}
	for texture_name in ["climate", "climate_physics", "water_mask", "clouds"]:
		if gpu.textures.has(texture_name) and gpu.textures[texture_name].is_valid():
			layers[texture_name] = gpu.readback_texture_raw(texture_name)
	orchestrator.cleanup()
	gpu.cleanup()
	return {"layers": layers, "dims": resolution, "params": p}


func _seam_ratio(image: Image) -> float:
	var w := image.get_width()
	var h := image.get_height()
	var seam := 0.0
	var interior := 0.0
	var interior_count := 0
	for y in range(h):
		seam += absf(image.get_pixel(w - 1, y).a - image.get_pixel(0, y).a)
		for x in range(0, w - 1, 7):
			interior += absf(image.get_pixel(x, y).a - image.get_pixel(x + 1, y).a)
			interior_count += 1
	return (seam / float(h)) / maxf(interior / float(interior_count), 1e-6)


## Parts des pixels nuageux qui sont translucides (0,1 à 0,75) et opaques (> 0,85).
func _opacity_shares(image: Image) -> Vector2:
	var visible := 0
	var thin := 0
	var solid := 0
	for y in range(image.get_height()):
		for x in range(image.get_width()):
			var a := image.get_pixel(x, y).a
			if a <= 0.02:
				continue
			visible += 1
			if a > 0.85:
				solid += 1
			elif a > 0.1 and a < 0.75:
				thin += 1
	return Vector2(thin, solid) / maxf(float(visible), 1.0)


func _run() -> void:
	var failures: Array[String] = []
	var data := _generate()
	if data.is_empty():
		push_error("cloud_runtime_planet : pas de RenderingDevice")
		get_tree().quit(1)
		return
	var sim := PGCloudSimulator.new()
	var ok := sim.setup_from_layers(data["layers"], data["dims"], data["params"],
		{"sim_size": Vector2i(256, 128), "seed": SEED})
	if not ok:
		push_error("cloud_runtime_planet : simulateur non initialisé")
		get_tree().quit(1)
		return

	# --- Stabilité de la couverture sur 1000 pas -----------------------------
	var covers: Array[float] = [sim.get_mean_cloud_cover()]
	for block in range(10):
		sim.advance_substeps(100)
		covers.append(sim.get_mean_cloud_cover())
	var mean_cover := 0.0
	for value in covers:
		mean_cover += value
	mean_cover /= float(covers.size())
	var worst := 0.0
	for value in covers:
		worst = maxf(worst, absf(value - mean_cover) / mean_cover)
	print("  • couverture moyenne %.3f, écart maximal %.1f %% sur 1000 pas : %s" % [
		mean_cover, worst * 100.0, covers.map(func(v: float) -> String: return "%.3f" % v)])
	if worst > 0.05:
		failures.append("couverture instable : écart maximal %.1f %% (> 5 %%)" % (worst * 100.0))
	if mean_cover < 0.15 or mean_cover > 0.85:
		failures.append("couverture moyenne %.2f hors de [0.15, 0.85]" % mean_cover)

	# --- Couture ----------------------------------------------------------------
	var image := sim.get_cloud_image()
	var seam := _seam_ratio(image)
	print("  • rapport couture / voisinage : %.2f" % seam)
	if seam > 1.6:
		failures.append("couture visible au méridien 180° (rapport %.2f)" % seam)

	# --- Aspect : voiles translucides et cœurs opaques, pas des aplats ------------
	var shares := _opacity_shares(image)
	print("  • part translucide %.2f, part opaque %.2f des pixels nuageux" % [shares.x, shares.y])
	if shares.x < 0.25:
		failures.append("nuages en aplats : %.0f %% de pixels translucides (>= 25 %% attendus)" % (shares.x * 100.0))
	if shares.y < 0.15:
		failures.append("nuages délavés : %.0f %% de pixels opaques (>= 15 %% attendus)" % (shares.y * 100.0))

	# --- get_cloud_cover_at --------------------------------------------------------
	for probe in [Vector2i(10, 20), Vector2i(130, 60), Vector2i(250, 100), Vector2i(0, 64)]:
		var lat := C.latitude_of_row(probe.y, image.get_height())
		var lon := C.longitude_of_column(probe.x, image.get_width())
		var queried := sim.get_cloud_cover_at(lat, lon)
		var expected := image.get_pixel(probe.x, probe.y).a
		if absf(queried - expected) > 0.01:
			failures.append("get_cloud_cover_at(%.1f, %.1f) = %.3f, image %.3f" % [lat, lon, queried, expected])

	# --- Cyclones sur une année ----------------------------------------------------
	var year_s := 365.25 * 86400.0
	var model := PGCloudCycloneModel.new()
	model.configure(sim.environment, SEED, year_s, 6371000.0, 14.0)
	var born: Array[Dictionary] = []
	var ended: Array[Dictionary] = []
	var t := 0.0
	var peak := 0
	while t < year_s:
		var events: Dictionary = model.advance(t, 3600.0)
		born.append_array(events["born"])
		ended.append_array(events["ended"])
		peak = maxi(peak, model.active.size())
		t += 3600.0
	var north := 0
	var south := 0
	var lifetimes := 0.0
	for event in born:
		if float(event["lat_deg"]) * float(event["hemisphere"]) <= 0.0:
			failures.append("cyclone né dans le mauvais hémisphère : %s" % [event])
		if float(event["hemisphere"]) > 0.0:
			north += 1
		else:
			south += 1
	for event in ended:
		lifetimes += float(event["age_days"])
	print("  • année simulée : %d naissances (nord %d, sud %d), %d dissipations, durée de vie moyenne %.1f j, maximum simultané %d, fraction favorable %.2f" % [
		born.size(), north, south, ended.size(), lifetimes / maxf(float(ended.size()), 1.0), peak,
		model.favourable_fraction()])
	if born.is_empty() or ended.is_empty():
		failures.append("aucun cyclone n'a vécu un cycle complet sur une année")
	if born.size() < 5 or born.size() > 40:
		failures.append("%d naissances sur un an, hors de [5, 40]" % born.size())
	if north == 0 or south == 0:
		failures.append("cyclones dans un seul hémisphère (nord %d, sud %d)" % [north, south])
	# Rejoué à l'identique : même graine, mêmes événements.
	var replay := PGCloudCycloneModel.new()
	replay.configure(sim.environment, SEED, year_s, 6371000.0, 14.0)
	var replay_born := 0
	t = 0.0
	while t < year_s:
		replay_born += (replay.advance(t, 3600.0)["born"] as Array).size()
		t += 3600.0
	if replay_born != born.size():
		failures.append("cyclones non déterministes : %d puis %d naissances" % [born.size(), replay_born])
	sim.cleanup()

	# --- Coût d'un pas à 1024x512 -------------------------------------------------
	var big := PGCloudSimulator.new()
	if big.setup_from_layers(data["layers"], data["dims"], data["params"],
			{"sim_size": Vector2i(1024, 512), "seed": SEED, "spin_up_days": 0.0}):
		big.spawn_cyclone(15.0, -150.0, 0.7)
		big.advance_substeps(2)
		var started := Time.get_ticks_usec()
		big.advance_substeps(10)
		var per_step_ms := float(Time.get_ticks_usec() - started) / 1000.0 / 10.0
		print("  • pas de simulation 1024x512 : %.1f ms (lavapipe, processeur ; cible < 2 ms sur GPU réel)" % per_step_ms)
		if per_step_ms > 2000.0:
			failures.append("pas de simulation anormalement lent : %.0f ms" % per_step_ms)
		big.cleanup()
	else:
		failures.append("simulation 1024x512 non initialisée")
	PGGPUContext.shutdown_shared_device()
	C.finish(get_tree(), "cloud_runtime_planet", failures)
