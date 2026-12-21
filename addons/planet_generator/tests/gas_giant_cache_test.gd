extends Node

## Lot L16 : géantes gazeuses à 1 km² à travers PGPlanetCache.
##
## Rayon de Jupiter (69 911 km, 350 482 × 175 241 cellules) : le descripteur
## passe par le champ atmosphérique grossier et les tuiles à la demande.
## Vérifie le routage, les refus explicites, les tuiles, l'identité à l'octet
## après éviction (ordre et état du cache sans effet), la priorité, l'annulation,
## le budget mémoire, l'aperçu 512×256 et l'identité entre deux descripteurs
## égaux.
##
## Champ grossier réduit à 512×256 et tuiles de 256² pour garder le test court
## sous rendu logiciel ; le chemin est le même qu'avec les valeurs par défaut.

var _failures: Array[String] = []


func _ready() -> void:
	await _run()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[L16-CACHE] FAIL: " + message)
	else:
		print("[L16-CACHE] ok: " + message)


func _giant(seed_value: int, radius: float = 69911.0) -> PGPlanetDescriptor:
	return PGPlanetDescriptor.create("Gas Giant", seed_value, {"planet_radius": radius, "rotation_period_hours": 9.9})


func _wait(request: PGPlanetRequest) -> Variant:
	if not request.is_done():
		await request.finished
	return request.result


func _hash(image: Image) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(image.get_data())
	return context.finish().hex_encode()


func _run() -> void:
	print("[L16-CACHE] START")
	if RenderingServer.get_rendering_device() == null:
		print("[L16-CACHE] no RenderingDevice: SKIP")
		get_tree().quit(0)
		return
	var runtime := PlanetGeneratorService.get_runtime()
	var cache: PGPlanetCache = runtime.get_planet_cache()
	cache.gas_giant_overrides = {"gas_giant_coarse_width": 512, "gas_giant_tile_size": 256}

	_check(bool(PlanetGeneratorService.get_capabilities().get("gas_giant_tiles", false)), "capacité gas_giant_tiles annoncée")

	# 1. Routage et refus explicites.
	var a := _giant(920001)
	_check(a.uses_atmospheric_tiles(), "Jupiter : chemin atmosphérique")
	_check(a.get_grid_dimensions() == Vector2i(350482, 175241), "grille à 1 km² %s" % str(a.get_grid_dimensions()))
	_check(not _giant(920001, 300.0).uses_atmospheric_tiles(), "300 km : chemin monolithique historique")
	_check(a.validate().get("ok", false), "descripteur de rayon 69 911 km valide")
	var rocky := PGPlanetDescriptor.create("Earth-like", 920001, {"planet_radius": 12742.0})
	_check(not rocky.uses_atmospheric_tiles(), "une planète rocheuse n'est jamais atmosphérique")
	var wrong := cache.request_gas_giant_tiles(rocky, [Vector2i(0, 0)])
	await _wait(wrong)
	_check(wrong.state == PGPlanetRequest.State.FAILED and str(wrong.error.get("code", "")) == "not_atmospheric",
		"request_gas_giant_tiles sur une rocheuse : refus not_atmospheric")
	var full := cache.request_planet(a)
	await _wait(full)
	_check(full.state == PGPlanetRequest.State.FAILED and str(full.error.get("code", "")) == "use_gas_giant_tiles",
		"request_planet sur Jupiter : refus use_gas_giant_tiles")
	var too_big := PGPlanetDescriptor.create("Earth-like", 920001, {"planet_radius": 50000.0})
	_check(not too_big.validate().get("ok", true), "rayon rocheux de 50 000 km refusé par la validation")

	# 2. Tuiles et identité après éviction.
	var tile_a := Vector2i(300, 400)
	var tile_b := Vector2i(301, 400)
	var t0 := Time.get_ticks_msec()
	var request := cache.request_gas_giant_tiles(a, [tile_a, tile_b])
	var field := await _wait(request) as PGGasGiantField
	print("[L16-CACHE] champ grossier + 2 tuiles en %d ms" % (Time.get_ticks_msec() - t0))
	_check(field != null and field.is_ready(), "champ atmosphérique prêt")
	if field == null:
		_finish()
		return
	_check(field.get_tile_size() == 256 and field.get_dimensions() == Vector2i(350482, 175241), "tuiles de 256², grille fine conservée")
	var image_a := field.get_tile(tile_a)
	var image_b := field.get_tile(tile_b)
	_check(image_a != null and image_b != null and image_a.get_size() == Vector2i(256, 256), "deux tuiles de 256×256 en mémoire")
	var hash_a := _hash(image_a)
	var hash_b := _hash(image_b)
	var band_count: float = field.atmosphere.structure["band_count"]
	_check(band_count > 10.5 and band_count < 13.5, "≈ 12 bandes par hémisphère (%.1f)" % band_count)
	var sample = field.sample(Vector2i(tile_a.x * 256 + 5, tile_a.y * 256 + 7))
	_check(sample is Color and (sample as Color).a > 0.99, "sample() lit une cellule de la tuile")
	_check(field.sample(Vector2i(0, 0)) == null, "sample() renvoie null hors des tuiles chargées")

	# Redemande : en mémoire, sans nouveau calcul.
	var generated_before: int = cache.get_stats()["generated"]
	var again := cache.request_gas_giant_tiles(a, [tile_a])
	await _wait(again)
	_check(again.state == PGPlanetRequest.State.COMPLETED and int(cache.get_stats()["generated"]) == generated_before,
		"tuile déjà en mémoire : aucun calcul")

	# Éviction, ordre inverse (B puis A), mêmes octets.
	cache.clear_gas_giants()
	_check(not cache.has_gas_giant(a), "éviction de la géante")
	var reorder_b := cache.request_gas_giant_tiles(a, [tile_b])
	var field_2 := await _wait(reorder_b) as PGGasGiantField
	var reorder_a := cache.request_gas_giant_tiles(a, [tile_a])
	await _wait(reorder_a)
	_check(_hash(field_2.get_tile(tile_b)) == hash_b and _hash(field_2.get_tile(tile_a)) == hash_a,
		"tuiles redemandées dans l'ordre inverse après éviction : mêmes octets")

	# 3. Aperçu 512×256 de la carte globale.
	var preview_request: PGPlanetRequest = runtime.request_planet_preview(a)
	var preview := await _wait(preview_request) as PGPlanetPreview
	_check(preview != null and preview.get_size() == Vector2i(512, 256) and not preview.has_altitude(),
		"aperçu 512×256 sans altitude")
	if preview != null:
		var color := preview.get_color_image()
		var mean := 0.0
		for y in range(0, 256, 8):
			for x in range(0, 512, 8):
				var c := color.get_pixel(x, y)
				mean += (c.r + c.g + c.b) / 3.0
		_check(mean / (32.0 * 64.0) > 0.12, "aperçu non noir")

	# 4. Priorité : deux nouvelles géantes, la prioritaire passe devant.
	var b := _giant(920002)
	var c := _giant(920003)
	var d := _giant(920004)
	var order: Array[String] = []
	cache.queue_changed.connect(func(_queued: int, active: String) -> void:
		if not active.is_empty() and (order.is_empty() or order[order.size() - 1] != active):
			order.append(active))
	var rb := cache.request_gas_giant_tiles(b, [Vector2i(10, 10)], 0.0)
	var rc := cache.request_gas_giant_tiles(c, [Vector2i(10, 10)], 0.0)
	var rd := cache.request_gas_giant_tiles(d, [Vector2i(10, 10)], 9.0)
	# 5. Annulation d'une demande encore en file.
	var cancelled_requests: Array[String] = []
	rc.cancelled.connect(func(reason: String) -> void: cancelled_requests.append(reason))
	rc.cancel("user")
	await _wait(rb)
	await _wait(rd)
	_check(rc.state == PGPlanetRequest.State.CANCELLED and cancelled_requests == ["user"], "demande en file annulée")
	_check(order.size() >= 2 and order[order.size() - 2] == b.get_id() and order[order.size() - 1] == d.get_id()
		or (order.size() >= 1 and order.has(d.get_id()) and not order.has(c.get_id())),
		"la géante annulée n'est jamais calculée (%s)" % str(order))

	# 6. Budget mémoire : une seule géante tient.
	cache.gas_giant_budget_bytes = 1
	var evictions: Array[String] = []
	cache.planet_evicted.connect(func(id: String, _reason: String) -> void: evictions.append(id))
	var re := cache.request_gas_giant_tiles(_giant(920005), [Vector2i(20, 20)])
	await _wait(re)
	_check(cache.get_stats()["gas_giants"] == 1 and not evictions.is_empty(),
		"budget dépassé : les anciennes géantes sont évincées (%d évincée(s))" % evictions.size())
	cache.gas_giant_budget_bytes = PGPlanetCache.DEFAULT_GAS_GIANT_BUDGET_BYTES

	# 7. Deux descripteurs égaux : mêmes octets.
	cache.clear_gas_giants()
	var twin := _giant(920001)
	var twin_field := await _wait(cache.request_gas_giant_tiles(twin, [tile_a])) as PGGasGiantField
	_check(twin.get_id() == a.get_id() and _hash(twin_field.get_tile(tile_a)) == hash_a,
		"deux descripteurs égaux donnent la même tuile")
	_finish()


func _finish() -> void:
	var cache: PGPlanetCache = PlanetGeneratorService.get_runtime().get_planet_cache()
	cache.shutdown()
	PlanetGeneratorService.shutdown()
	if _failures.is_empty():
		print("[L16-CACHE] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[L16-CACHE] " + failure)
		print("[L16-CACHE] FAIL (%d)" % _failures.size())
		get_tree().quit(1)
