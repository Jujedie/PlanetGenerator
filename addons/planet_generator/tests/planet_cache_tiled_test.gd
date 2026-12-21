extends Node

## Lot L18 : planète tuilée à la demande. Le cache génère par le pipeline tuilé
## (passe grossière + tuiles de détail sur disque), ne charge que les tuiles
## demandées, et rend les mêmes valeurs quelle que soit la taille des tuiles.
## Le rayon de 150 km est tuilé de force (`force_tiled_generation`) pour que le
## test reste abordable sous lavapipe ; au-delà de ~1630 km le descripteur
## passe seul par ce pipeline.

var _failures: Array[String] = []


func _ready() -> void:
	await _run()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[L18-TILED] FAIL: " + message)


func _wait(request: PGPlanetRequest) -> Variant:
	if not request.is_done():
		await request.finished
	return request.result


func _run() -> void:
	print("[L18-TILED] START")
	if RenderingServer.get_rendering_device() == null:
		print("[L18-TILED] no RenderingDevice: SKIP")
		get_tree().quit(0)
		return
	var cache: PGPlanetCache = PlanetGeneratorService.get_runtime().get_planet_cache()
	cache.force_tiled_generation = true
	cache.auto_preview = false
	var descriptor := PGPlanetDescriptor.create("Earth-like", 920001, {"planet_radius": 150.0})

	cache.tile_size = 256
	var started := Time.get_ticks_msec()
	var request := cache.request_planet(descriptor, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0,
			{"tiles": [Vector2i(0, 0), Vector2i(2, 1)]})
	var entry := await _wait(request) as PGPlanetCacheEntry
	print("[L18-TILED] tiled generation in %d ms" % (Time.get_ticks_msec() - started))
	_check(entry != null and entry.tiled, "the planet is tiled")
	if entry == null:
		_finish(cache)
		return
	_check(entry.dimensions == Vector2i(752, 376) and entry.tile_size == 256, "grid and tile size (%s, %d)" % [str(entry.dimensions), entry.tile_size])
	_check(entry.layers.is_empty(), "no full layer is loaded for a tiled planet")
	var tile_a := entry.get_tile("altitude", Vector2i(0, 0))
	var tile_b := entry.get_tile("color", Vector2i(2, 1))
	_check(tile_a != null and tile_a.get_size() == Vector2i(256, 256) and tile_a.get_format() == Image.FORMAT_RF, "altitude tile 256x256 float")
	_check(tile_b != null and tile_b.get_size() == Vector2i(240, 120), "edge colour tile is clipped to 240x120")
	_check(entry.get_tile("altitude", Vector2i(1, 0)) == null, "a tile that was not requested is not loaded")
	var full_size := PGPlanetCacheEntry.estimate_bytes(entry.dimensions, PGPlanetCacheEntry.DEFAULT_LAYERS)
	_check(entry.memory_bytes() < full_size / 2, "only the requested tiles are in memory (%d of %d bytes)" % [entry.memory_bytes(), full_size])
	_check(entry.sample("altitude", Vector2i(10, 10)) is float, "altitude sample inside a loaded tile")
	_check(entry.sample("altitude", Vector2i(300, 10)) == null, "sample outside loaded tiles is null")

	# Autre tuile demandée plus tard : lecture disque seule, pas de génération.
	var generated: int = cache.get_stats()["generated"]
	var more := cache.request_planet(descriptor, ["altitude", "color"], 0.0, {"tiles": [Vector2i(1, 0)]})
	await _wait(more)
	_check(cache.get_stats()["generated"] == generated and more.succeeded(), "an extra tile does not regenerate the planet")
	_check(entry.get_tile("altitude", Vector2i(1, 0)) != null, "the extra tile is now loaded")

	var probe_cells: Array[Vector2i] = [Vector2i(10, 10), Vector2i(100, 200), Vector2i(255, 255), Vector2i(260, 100), Vector2i(500, 50)]
	var reference := {}
	for cell in probe_cells:
		var tile := cell / 256
		if entry.get_tile("altitude", tile) == null:
			entry.load_tile_blocking("altitude", tile)
			entry.load_tile_blocking("color", tile)
		reference[cell] = [entry.sample("altitude", cell), entry.sample("color", cell)]

	# Évincée puis régénérée avec d'autres tuiles : mêmes valeurs.
	var tile_root := entry.get_tile_root()
	cache.clear_planets()
	_check(not DirAccess.dir_exists_absolute(tile_root), "evicting a tiled planet removes its dataset")
	cache.tile_size = 128
	var second := cache.request_planet(descriptor, ["altitude", "color"], 0.0, {"tiles": [Vector2i(0, 0), Vector2i(1, 0), Vector2i(2, 0), Vector2i(3, 1), Vector2i(4, 0)]})
	var entry2 := await _wait(second) as PGPlanetCacheEntry
	_check(entry2 != null and entry2.tile_size == 128, "regenerated with 128-cell tiles")
	if entry2 != null:
		for cell in probe_cells:
			var tile := cell / 128
			entry2.load_tile_blocking("altitude", tile)
			entry2.load_tile_blocking("color", tile)
			var values: Array = [entry2.sample("altitude", cell), entry2.sample("color", cell)]
			_check(values == reference[cell], "cell %s identical with other tile sizes (%s vs %s)" % [str(cell), str(values), str(reference[cell])])
	_finish(cache)


func _finish(cache: PGPlanetCache) -> void:
	cache.shutdown()
	PlanetGeneratorService.shutdown()
	if _failures.is_empty():
		print("[L18-TILED] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[L18-TILED] " + failure)
		print("[L18-TILED] FAIL (%d)" % _failures.size())
		get_tree().quit(1)
