extends Node

## Banc de performance de bout en bout (lot L14).
##
## Génère une planète terrestre à plusieurs résolutions (cellule de 1 km²) et
## publie un rapport JSON : temps de simulation, temps GPU par phase (horodatages
## RenderingDevice), nombre de compute lists, de synchronisations et de lectures.
##
## Variables d'environnement :
##   PG_PERF_SIZES   tailles « LxH » séparées par des virgules
##                   (défaut 752x376,2048x1024,4096x2048)
##   PG_PERF_RUNS    nombre de générations mesurées par taille (défaut 1)
##   PG_PERF_OUTPUT  fichier JSON de sortie (défaut user://perf_report.json)
##   PG_PERF_HASHES  non vide : ajoute le SHA-256 de chaque couche (parité)
##
## Une génération à vide (128×64) précède la mesure pour exclure la
## construction des shaders et des pipelines du premier passage ; elle est
## publiée à part (`warmup_ms`).

const DEFAULT_SIZES := "752x376,2048x1024,4096x2048"
const SEED := 2577655122
## Largeur d'une planète de rayon R à cellules de 1 km² : sqrt(8*pi) * R.
const WIDTH_PER_KM := 5.013256


func _ready() -> void:
	call_deferred("_run")


func _parameters(resolution: Vector2i) -> Dictionary:
	var p := PGParameterSchema.defaults()
	p["seed"] = SEED
	p["resolution"] = resolution
	p["global_dimensions"] = resolution
	p["planet_radius"] = float(resolution.x) / WIDTH_PER_KM
	p["planet_type"] = PGPlanetData.TYPE_TERRAN
	p["avg_temperature"] = 15.0
	p["ocean_ratio"] = 71.0
	p["large_monolithic_lifecycle"] = false
	p["global_cell_area_km2"] = PGPlanetGridContract.effective_cell_area_km2(float(p["planet_radius"]), resolution)
	p["admin_country_enclave_cleanup"] = true
	p["admin_country_enclave_max_fraction"] = 0.30
	p["admin_country_enclave_dominance"] = 0.60
	p["admin_country_enclave_proximity_factor"] = 0.35
	p["saltwater_min_size"] = float(p["freshwater_max_size"]) + 1.0
	p["region_iterations"] = maxi(resolution.x, resolution.y) * 2
	p["ocean_iterations"] = maxi(resolution.x, resolution.y) * 2
	return p


func _generate(resolution: Vector2i, with_hashes: bool) -> Dictionary:
	var p := _parameters(resolution)
	var started := Time.get_ticks_usec()
	var gpu := PGGPUContext.new(resolution)
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	var init_ms := float(Time.get_ticks_usec() - started) / 1000.0
	var sim_started := Time.get_ticks_usec()
	orchestrator.run_simulation()
	var sim_ms := float(Time.get_ticks_usec() - sim_started) / 1000.0
	var report: Dictionary = orchestrator.last_performance_report
	var result := {
		"resolution": [resolution.x, resolution.y],
		"init_ms": init_ms,
		"simulation_ms": sim_ms,
		"gpu_total_ms": float(report.get("gpu_timing", {}).get("total_ms", 0.0)),
		"gpu_phase_ms": report.get("gpu_phase_ms", {}).duplicate(true),
		"partial_phases": report.get("gpu_timing", {}).get("partial_phases", []),
		"cpu_phase_ms": orchestrator.last_phase_timings_ms.duplicate(true),
		"queued_compute_lists": int(report.get("queued_compute_lists", 0)),
		"submit_count": int(report.get("submit_count", 0)),
		"sync_count": int(report.get("sync_count", 0)),
		"sync_time_ms": float(report.get("sync_time_ms", 0.0)),
		"readback_count": int(report.get("readback_count", 0)),
		"readback_time_ms": float(report.get("readback_time_ms", 0.0)),
		"batched_dispatches": int(report.get("batched_dispatches", 0)),
		"peak_vram_mib": float(report.get("peak_vram_bytes", 0)) / 1048576.0,
	}
	if with_hashes:
		var hashes := {}
		var names: Array = gpu.textures.keys()
		names.sort()
		for texture_name in names:
			if gpu.textures[texture_name].is_valid():
				var raw := gpu.readback_texture_raw(str(texture_name))
				var ctx := HashingContext.new()
				ctx.start(HashingContext.HASH_SHA256)
				ctx.update(raw)
				hashes[str(texture_name)] = ctx.finish().hex_encode()
		result["layer_sha256"] = hashes
	orchestrator.cleanup()
	gpu.cleanup()
	return result


func _run() -> void:
	var sizes_text := OS.get_environment("PG_PERF_SIZES")
	if sizes_text.is_empty():
		sizes_text = DEFAULT_SIZES
	var runs := maxi(int(OS.get_environment("PG_PERF_RUNS")), 1) if OS.get_environment("PG_PERF_RUNS") != "" else 1
	var with_hashes := OS.get_environment("PG_PERF_HASHES") != ""
	var output_path := OS.get_environment("PG_PERF_OUTPUT")
	if output_path.is_empty():
		output_path = "user://perf_report.json"

	var started := Time.get_ticks_usec()
	var warmup := _generate(Vector2i(128, 64), false)
	var report := {
		"schema": 1,
		"godot": Engine.get_version_info().get("string", ""),
		"adapter": RenderingServer.get_video_adapter_name(),
		"warmup_ms": float(Time.get_ticks_usec() - started) / 1000.0,
		"sizes": {},
	}
	for token in sizes_text.split(",", false):
		var dims := token.strip_edges().split("x")
		if dims.size() != 2:
			push_error("[PERF] taille invalide : %s" % token)
			get_tree().quit(1)
			return
		var resolution := Vector2i(int(dims[0]), int(dims[1]))
		var measured: Array = []
		for run_index in range(runs):
			var one := _generate(resolution, with_hashes and run_index == 0)
			measured.append(one)
			print("[PERF] %s run %d : simulation %.0f ms, GPU %.0f ms, %d compute lists, %d syncs" % [
				token, run_index, one["simulation_ms"], one["gpu_total_ms"],
				one["queued_compute_lists"], one["sync_count"]])
		# Médiane sur la durée de simulation.
		measured.sort_custom(func(a, b): return float(a["simulation_ms"]) < float(b["simulation_ms"]))
		var chosen: Dictionary = measured[measured.size() / 2]
		chosen["runs"] = runs
		report["sizes"]["%dx%d" % [resolution.x, resolution.y]] = chosen

	var file := FileAccess.open(output_path, FileAccess.WRITE)
	if file == null:
		push_error("[PERF] écriture impossible : %s" % output_path)
		get_tree().quit(1)
		return
	file.store_string(JSON.stringify(report, "  ", true))
	file.close()
	print("[PERF] rapport écrit : %s" % ProjectSettings.globalize_path(output_path))
	get_tree().quit(0)
