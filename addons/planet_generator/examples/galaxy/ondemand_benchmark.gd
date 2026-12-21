extends Node

## Lot L18 : mesure le temps de génération à la demande d'une planète pour
## plusieurs rayons (planète complète aux couches de jeu par défaut, puis aperçu
## 512×256). Lance : godot --path . res://addons/planet_generator/examples/galaxy/ondemand_benchmark.tscn
## Variable d'environnement PG_BENCH_RADII (défaut « 300,500,1000 »).
## Les temps dépendent du GPU : le CI utilise lavapipe (GPU logiciel), un GPU
## réel est nettement plus rapide.


func _ready() -> void:
	await _run()


func _run() -> void:
	var radii_text := OS.get_environment("PG_BENCH_RADII")
	if radii_text.is_empty():
		radii_text = "300,500,1000"
	var cache: PGPlanetCache = PlanetGeneratorService.get_runtime().get_planet_cache()
	cache.auto_preview = false
	cache.memory_budget_bytes = 1024 * 1024 * 1024
	for radius_text in radii_text.split(","):
		var radius := float(radius_text)
		var descriptor := PGPlanetDescriptor.create("Earth-like", 777001, {"planet_radius": radius})
		var started := Time.get_ticks_msec()
		var entry := await cache.request_planet(descriptor, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0).wait_for_result() as PGPlanetCacheEntry
		var planet_ms := Time.get_ticks_msec() - started
		started = Time.get_ticks_msec()
		var preview := await cache.request_preview(descriptor, 0.0).wait_for_result() as PGPlanetPreview
		var preview_ms := Time.get_ticks_msec() - started
		var stats := cache.last_generation_stats
		print("L18_BENCH %s" % JSON.stringify({
			"radius_km": radius,
			"grid": [descriptor.get_grid_dimensions().x, descriptor.get_grid_dimensions().y],
			"planet_ms": planet_ms,
			"planet_generation_ms": int(stats[stats.size() - 2]["generation_ms"]) if stats.size() >= 2 else -1,
			"planet_load_ms": int(stats[stats.size() - 2]["load_ms"]) if stats.size() >= 2 else -1,
			"planet_memory_bytes": entry.memory_bytes() if entry != null else -1,
			"preview_ms": preview_ms,
			"preview_bytes": preview.memory_bytes() if preview != null else -1,
			"descriptor_bytes": descriptor.serialized_size(),
		}))
		cache.clear_planets()
	PlanetGeneratorService.shutdown()
	get_tree().quit(0)
