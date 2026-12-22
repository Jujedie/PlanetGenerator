extends Node

## Lot L18 : génération réelle à la demande (GPU, lavapipe en CI) à travers
## PGPlanetCache : priorités, identité à l'octet quel que soit l'ordre et l'état
## du cache, annulation avec libération des ressources GPU, aperçu 512×256 et
## cache disque.

const DISK_ROOT := "user://planet_generator/test_l18_gpu_disk"

var _failures: Array[String] = []


func _ready() -> void:
	await _run()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[L18-GPU] FAIL: " + message)


func _descriptor(seed_value: int, radius: float = 150.0) -> PGPlanetDescriptor:
	return PGPlanetDescriptor.create("Earth-like", seed_value, {"planet_radius": radius})


func _wait(request: PGPlanetRequest) -> Variant:
	if not request.is_done():
		await request.finished
	return request.result


func _rd_bytes() -> int:
	var rd: RenderingDevice = PGGPUContext._shared_rd
	if rd == null:
		return -1
	return rd.get_memory_usage(RenderingDevice.MEMORY_TOTAL)


func _run() -> void:
	print("[L18-GPU] START")
	if RenderingServer.get_rendering_device() == null:
		print("[L18-GPU] no RenderingDevice: SKIP")
		get_tree().quit(0)
		return
	var runtime := PlanetGeneratorService.get_runtime()
	var cache: PGPlanetCache = runtime.get_planet_cache()
	cache.set_meta("test", true)
	cache.memory_budget_bytes = 64 * 1024 * 1024
	PGPlanetCache._remove_tree(DISK_ROOT)

	var a := _descriptor(910001)
	var b := _descriptor(910002)
	var c := _descriptor(910003)
	var order: Array[String] = []
	cache.queue_changed.connect(func(_queued: int, active: String) -> void:
		if not active.is_empty() and (order.is_empty() or order[order.size() - 1] != active):
			order.append(active))

	# 1. Priorité : A démarre, puis C (priorité 9) passe devant B.
	var t0 := Time.get_ticks_msec()
	var ra := cache.request_planet(a, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var rb := cache.request_planet(b, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var rc := cache.request_planet(c, PGPlanetCacheEntry.DEFAULT_LAYERS, 9.0)
	var entry_a := await _wait(ra) as PGPlanetCacheEntry
	var entry_c := await _wait(rc) as PGPlanetCacheEntry
	var entry_b := await _wait(rb) as PGPlanetCacheEntry
	print("[L18-GPU] 3 planets of 150 km in %d ms" % (Time.get_ticks_msec() - t0))
	_check(entry_a != null and entry_b != null and entry_c != null, "the three planets are generated")
	_check(order.size() >= 3 and order[0] == a.get_id() and order[1] == c.get_id() and order[2] == b.get_id(),
		"priority order A, C, B: %s" % str(order))
	if entry_a == null or entry_b == null or entry_c == null:
		_finish()
		return

	# 2. Couches de jeu : formats, plausibilité.
	var dims := Vector2i(752, 376)
	_check(entry_a.dimensions == dims, "grid is 752x376 (%s)" % str(entry_a.dimensions))
	_check(entry_a.get_layer_names() == PackedStringArray(["altitude", "biomes", "color", "water"]),
		"default layers are colour, altitude, water, biomes: %s" % str(entry_a.get_layer_names()))
	_check(entry_a.get_layer_image("color").get_format() == Image.FORMAT_RGBA8, "colour layer is RGBA8")
	_check(entry_a.get_layer_image("altitude").get_format() == Image.FORMAT_RF, "altitude layer is float")
	var water := entry_a.get_layer_image("water")
	var wet := 0
	for y in range(0, dims.y, 4):
		for x in range(0, dims.x, 4):
			if water.get_pixel(x, y).r > 0.0:
				wet += 1
	var wet_ratio := float(wet) / float((dims.y / 4) * (dims.x / 4))
	var expected_ocean := float(a.values.get("ocean_ratio", 71.0)) / 100.0
	_check(absf(wet_ratio - expected_ocean) < 0.08, "water ratio close to the preset ocean ratio %.2f (%.2f)" % [expected_ocean, wet_ratio])
	var lowest := INF
	var highest := -INF
	for y in range(0, dims.y, 8):
		for x in range(0, dims.x, 8):
			var altitude := float(entry_a.sample("altitude", Vector2i(x, y)))
			lowest = minf(lowest, altitude)
			highest = maxf(highest, altitude)
	_check(highest - lowest > 500.0, "relief spans more than 500 m (%.0f..%.0f)" % [lowest, highest])
	_check(entry_a.sample("color", Vector2i(10, 10)) is Color, "colour sample is a Color")
	_check(entry_a.memory_bytes() == PGPlanetCacheEntry.estimate_bytes(dims, PGPlanetCacheEntry.DEFAULT_LAYERS),
		"memory accounting matches the estimate")
	var hashes := {}
	for layer in ["color", "altitude", "water", "biomes"]:
		hashes[layer] = entry_a.layer_hash(layer)

	# 3. Identité à l'octet : planète évincée, redemandée avec d'autres couches,
	# après d'autres générations (ordre différent, état du cache différent).
	cache.clear_planets()
	var again := cache.request_planet(a, ["color", "altitude", "water", "biomes", "temperature"], 0.0)
	var entry_a2 := await _wait(again) as PGPlanetCacheEntry
	_check(entry_a2 != null, "regeneration with extra layers")
	if entry_a2 != null:
		for layer in hashes:
			_check(entry_a2.layer_hash(layer) == hashes[layer], "layer %s identical after regeneration with other layers" % layer)
		_check(entry_a2.layers.has("temperature"), "extra layer temperature is loaded")
	var other_b := entry_b.layer_hash("color")
	cache.clear_planets()
	# Couches par défaut : une génération limitée à `color` saute les phases
	# régions/ressources (PGSimulationPlan), dont les pipelines ne seraient alors
	# pas en cache quand l'étape 4 mesure la mémoire du périphérique.
	var b_again := await _wait(cache.request_planet(b, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)) as PGPlanetCacheEntry
	_check(b_again != null and b_again.layer_hash("color") == other_b, "another planet is also identical after eviction")

	# 4. Annulation d'une génération en cours : ressources GPU libérées.
	var rd_before := _rd_bytes()
	var d := _descriptor(910004)
	var rd_request := cache.request_planet(d, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var cancelled_flag := [false]
	rd_request.progress.connect(func(phase: String, _ratio: float) -> void:
		if not cancelled_flag[0] and phase != "queued" and phase != "gpu_initialization":
			cancelled_flag[0] = true
			rd_request.cancel("test"))
	await _wait(rd_request)
	_check(rd_request.state == PGPlanetRequest.State.CANCELLED, "running request is cancelled")
	await get_tree().create_timer(1.0).timeout
	var rd_after := _rd_bytes()
	print("[L18-GPU] RenderingDevice memory before/after a cancelled generation: %d / %d" % [rd_before, rd_after])
	_check(rd_before >= 0 and rd_after <= rd_before + 2 * 1024 * 1024, "a cancelled request releases its GPU resources")
	_check(not cache.has_planet(d), "a cancelled generation is not cached")
	_check(cache.active_descriptor_id().is_empty(), "GPU worker is free after the cancellation")

	# 5. Aperçu 512×256 par passe grossière.
	var big := _descriptor(910005, 300.0)
	var preview_started := Time.get_ticks_msec()
	var preview := await _wait(cache.request_preview(big, 0.0)) as PGPlanetPreview
	print("[L18-GPU] 300 km preview in %d ms" % (Time.get_ticks_msec() - preview_started))
	_check(preview != null, "preview generated")
	if preview != null:
		_check(preview.get_size() == Vector2i(512, 256) and preview.get_color_image().get_size() == Vector2i(512, 256),
			"preview is 512x256")
		_check(preview.has_altitude() and preview.has_water(), "preview has altitude and water")
		_check(preview.memory_bytes() < 600 * 1024, "preview weighs less than 600 KiB (%d)" % preview.memory_bytes())
		_check(not cache.has_planet(big), "a preview does not load the planet")
		var preview_bytes := preview.get_color_image().get_data()
		cache.clear_planets()
		var again_preview := await _wait(cache.request_preview(_descriptor(910005, 300.0), 0.0)) as PGPlanetPreview
		_check(again_preview == preview, "a known preview is reused")
		# Même aperçu, calculé par un second cache vierge : identique à l'octet.
		var second_cache := PGPlanetCache.new()
		add_child(second_cache)
		second_cache.attach_runtime(runtime)
		var second_preview := await _wait(second_cache.request_preview(big, 0.0)) as PGPlanetPreview
		_check(second_preview != null and second_preview.get_color_image().get_data() == preview_bytes,
			"preview is identical when regenerated")
		second_cache.shutdown()
		second_cache.queue_free()

	# 6. Cache disque : sortie conservée, réduite aux couches demandées.
	cache.configure_disk_cache(DISK_ROOT, 1024 * 1024 * 1024)
	var e := _descriptor(910006)
	var disk_first := await _wait(cache.request_planet(e, ["color", "altitude"], 0.0)) as PGPlanetCacheEntry
	_check(disk_first != null, "generation with the disk cache enabled")
	await get_tree().create_timer(0.5).timeout
	if disk_first != null:
		var first_hash := disk_first.layer_hash("altitude")
		cache.clear_planets()
		var generated_before: int = cache.get_stats()["generated"]
		var disk_second := await _wait(cache.request_planet(e, ["altitude"], 0.0)) as PGPlanetCacheEntry
		_check(cache.get_stats()["generated"] == generated_before and cache.get_stats()["disk_hits"] >= 1,
			"the second request is served by the disk cache")
		_check(disk_second != null and disk_second.layer_hash("altitude") == first_hash, "disk copy is identical to the generated one")
		var disk_bytes := cache.disk_cache_bytes()
		print("[L18-GPU] disk cache holds %d bytes for colour+altitude" % disk_bytes)
		_check(disk_bytes > 0 and disk_bytes < 6 * 1024 * 1024, "disk cache keeps only the requested layers (%d bytes)" % disk_bytes)
	cache.disable_disk_cache()
	PGPlanetCache._remove_tree(DISK_ROOT)

	print("[L18-GPU] generation stats: %s" % str(cache.last_generation_stats))
	_finish()


func _finish() -> void:
	var cache: PGPlanetCache = PlanetGeneratorService.get_runtime().get_planet_cache()
	cache.shutdown()
	PlanetGeneratorService.shutdown()
	if _failures.is_empty():
		print("[L18-GPU] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[L18-GPU] " + failure)
		print("[L18-GPU] FAIL (%d)" % _failures.size())
		get_tree().quit(1)
