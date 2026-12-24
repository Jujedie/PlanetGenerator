extends Node

## Lot L18 : logique de PGPlanetDescriptor et de PGPlanetCache sans GPU.
## Le générateur est remplacé par une fabrique de fausses générations qui
## écrivent des sorties synthétiques déterministes au même format que le vrai
## pipeline (maps/final_map.png + runtime_data/).

class FakeJob:
	extends RefCounted
	signal progress(phase: String, completed: int, total: int, ratio: float)
	signal completed(result: Variant)
	signal failed(error: Dictionary)
	signal cancelled(reason: String)
	var cancel_requested := false
	var cancel_reason := ""
	var work_fn: Callable
	func cancel(reason: String = "user") -> void:
		cancel_requested = true
		cancel_reason = reason

var _failures: Array[String] = []
var _started: Array[String] = []          # identifiants dans l'ordre de démarrage
var _overrides_seen: Dictionary = {}
var _delay := 0.03
var _fake_dims_override := Vector2i.ZERO


func _ready() -> void:
	await _run()


func _run() -> void:
	print("[L18] planet cache logic test: START")
	var only := OS.get_environment("L18_ONLY")
	if only.is_empty() or only == "descriptor":
		_test_descriptor()
	if only.is_empty() or only == "priority":
		await _test_priority_and_dedup()
	if only.is_empty() or only == "lru":
		await _test_lru_budget_and_pin()
	if only.is_empty() or only == "cancel":
		await _test_cancellation()
	if only.is_empty() or only == "version":
		await _test_version_signal()
	if only.is_empty() or only == "preview":
		await _test_preview()
	if only.is_empty() or only == "disk":
		await _test_disk_cache()
	if only.is_empty() or only == "hundred":
		await _test_hundred_planets()
	if _failures.is_empty():
		print("[L18] planet cache logic test: PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[L18] " + failure)
		print("[L18] planet cache logic test: FAIL (%d)" % _failures.size())
		get_tree().quit(1)


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[L18] FAIL: " + message)


# ---------------------------------------------------------------------------

func _descriptor(seed_value: int, radius: float = 150.0, preset: String = "Earth-like") -> PGPlanetDescriptor:
	return PGPlanetDescriptor.create(preset, seed_value, {"planet_radius": radius})


func _test_descriptor() -> void:
	var a := _descriptor(1001)
	var b := _descriptor(1001)
	_check(a != null and b != null, "descriptor creation")
	_check(a.get_id() == b.get_id(), "same seed and parameters give the same id")
	_check(a.get_id() != _descriptor(1002).get_id(), "another seed gives another id")
	_check(a.get_id() != _descriptor(1001, 200.0).get_id(), "another radius gives another id")
	var renamed := _descriptor(1001)
	renamed.planet_name = "Autre nom"
	renamed.values["planet_name"] = "Autre nom"
	_check(renamed.get_id() == a.get_id(), "the planet name does not change the id")
	var restored := PGPlanetDescriptor.from_json(a.to_json())
	_check(restored != null and restored.get_id() == a.get_id(), "JSON round trip keeps the id")
	_check(restored != null and restored.seed == a.seed, "JSON round trip keeps the seed")
	var spec_params := a.to_spec().compile()
	_check(bool(spec_params.get("ok", false)) and int((spec_params["params"] as Dictionary)["seed"]) == 1001,
		"descriptor compiles to a spec with its own seed")
	var hundred := 0
	for index in range(100):
		hundred += _descriptor(5000 + index, 150.0 + float(index) * 20.0).serialized_size()
	_check(hundred < 1024 * 1024, "100 descriptors weigh less than 1 MiB (%d bytes)" % hundred)
	print("[L18] descriptor: %d bytes each, 100 descriptors = %d bytes" % [a.serialized_size(), hundred])
	_check(a.check_version()["status"] == PGPlanetDescriptor.STATUS_CURRENT, "fresh descriptor is current")
	var old := _descriptor(1001)
	old.output_revision = 0
	_check(old.check_version()["status"] == PGPlanetDescriptor.STATUS_OUTPUTS_CHANGED and not old.check_version()["compatible"],
		"older output revision is reported as changed")
	# La révision 5 ne change que les mondes sans air et stériles.
	for planet_type in [0, 1, 2, 3, 4, 5, 6]:
		var previous := _descriptor(1001)
		previous.values["planet_type"] = planet_type
		previous.output_revision = 4
		_check(previous.check_version()["compatible"] == not planet_type in [3, 5],
			"revision 4 compatibility follows the planet type (%d)" % planet_type)
	var other_version := _descriptor(1001)
	other_version.generator_version = "0.0.1"
	_check(other_version.check_version()["status"] == PGPlanetDescriptor.STATUS_COMPATIBLE and other_version.check_version()["compatible"],
		"same revision with another add-on version stays compatible")
	var future := _descriptor(1001)
	future.output_revision = 99
	_check(future.check_version()["status"] == PGPlanetDescriptor.STATUS_NEWER, "newer revision is flagged")
	_check(not _descriptor(1, 700.0).uses_tiled_pipeline() and _descriptor(1, 2000.0).uses_tiled_pipeline(),
		"tiled pipeline is selected beyond the monolithic envelope")


# --- fausse génération ------------------------------------------------------

func _new_cache() -> PGPlanetCache:
	var cache := PGPlanetCache.new()
	add_child(cache)
	cache.generation_backend = _fake_backend
	cache.auto_preview = false
	return cache


func _fake_backend(descriptor: PGPlanetDescriptor, kind: int, layers: PackedStringArray,
		overrides: Dictionary, output_dir: String) -> Object:
	_started.append(descriptor.get_id())
	_overrides_seen[descriptor.get_id()] = overrides.duplicate()
	var job := FakeJob.new()
	var dims := descriptor.get_grid_dimensions()
	if overrides.has("resolution"):
		dims = overrides["resolution"]
	var timer := get_tree().create_timer(_delay)
	timer.timeout.connect(func() -> void:
		if job.cancel_requested:
			job.cancelled.emit(job.cancel_reason)
			return
		_write_fake_output(descriptor, layers, dims, output_dir)
		job.progress.emit("export", 13, 14, 0.9)
		job.completed.emit(null))
	return job


static func _write_fake_output(descriptor: PGPlanetDescriptor, layers: PackedStringArray,
		dims: Vector2i, output_dir: String) -> void:
	var hash_value := int(descriptor.get_id().left(7).hex_to_int())
	DirAccess.make_dir_recursive_absolute(output_dir.path_join("maps"))
	DirAccess.make_dir_recursive_absolute(output_dir.path_join("runtime_data"))
	if layers.has("color"):
		var color := Image.create(dims.x, dims.y, false, Image.FORMAT_RGBA8)
		color.fill(Color8(hash_value % 256, (hash_value >> 8) % 256, (hash_value >> 16) % 256, 255))
		color.fill_rect(Rect2i(0, 0, dims.x / 2, dims.y / 2), Color8((hash_value >> 4) % 256, 40, 200, 255))
		color.save_png(output_dir.path_join("maps").path_join("final_map.png"))
	var altitude := Image.create(dims.x, dims.y, false, Image.FORMAT_RF)
	altitude.fill(Color(float(hash_value % 3000), 0, 0, 0))
	altitude.fill_rect(Rect2i(0, 0, dims.x / 3, dims.y), Color(-500.0, 0, 0, 0))
	var water := Image.create(dims.x, dims.y, false, Image.FORMAT_R8)
	water.fill(Color8(hash_value % 3, 0, 0, 0))
	var biome := Image.create(dims.x, dims.y, false, Image.FORMAT_RGBA8)
	biome.fill(Color8(hash_value % 100, 0, 0, 0))
	var files := {
		"surface_elevation_m": ["surface_elevation.r32f", altitude.get_data(), 4],
		"water_type": ["water_type.r8ui", water.get_data(), 1],
		"biome_id": ["biome_id.r32ui", biome.get_data(), 4],
		"temperature_c": ["temperature.r32f", altitude.get_data(), 4],
	}
	var manifest_layers := {}
	for key in files:
		var info: Array = files[key]
		var file := FileAccess.open(output_dir.path_join("runtime_data").path_join(info[0]), FileAccess.WRITE)
		file.store_buffer(info[1])
		file.close()
		manifest_layers[key] = {"path": "runtime_data/" + info[0], "bytes_per_cell": info[2]}
	var manifest := {"runtime_data_version": 1, "dimensions": [dims.x, dims.y], "sea_level_m": 0.0,
			"layers": manifest_layers}
	var manifest_file := FileAccess.open(output_dir.path_join("runtime_data").path_join("runtime_data_manifest.json"), FileAccess.WRITE)
	manifest_file.store_string(JSON.stringify(manifest))
	manifest_file.close()


func _wait_all(requests: Array) -> void:
	for request in requests:
		if not (request as PGPlanetRequest).is_done():
			await (request as PGPlanetRequest).finished


# --- priorités et fusion -----------------------------------------------------

func _test_priority_and_dedup() -> void:
	var cache := _new_cache()
	_started.clear()
	var d := []
	for index in range(5):
		d.append(_descriptor(2000 + index))
	var r0 := cache.request_planet(d[0], PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)   # démarre tout de suite
	var r1 := cache.request_planet(d[1], PGPlanetCacheEntry.DEFAULT_LAYERS, 1.0)
	var r2 := cache.request_planet(d[2], PGPlanetCacheEntry.DEFAULT_LAYERS, 5.0)
	var r3 := cache.request_planet(d[3], PGPlanetCacheEntry.DEFAULT_LAYERS, 3.0)
	var r4 := cache.request_planet(d[4], PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	r4.set_priority(10.0)   # le joueur s'approche de la dernière
	await _wait_all([r0, r1, r2, r3, r4])
	var expected := [d[0].get_id(), d[4].get_id(), d[2].get_id(), d[3].get_id(), d[1].get_id()]
	_check(_started == expected, "queue starts the highest priority first: %s" % str(_started))
	for request in [r0, r1, r2, r3, r4]:
		_check((request as PGPlanetRequest).succeeded(), "request succeeded")

	# Fusion : même descripteur, couches différentes, une seule génération.
	cache.clear_planets()
	_started.clear()
	var target := _descriptor(2100)
	var blocker := cache.request_planet(_descriptor(2101), PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var ra := cache.request_planet(target, ["color"], 0.0)
	var rb := cache.request_planet(target, ["altitude", "water"], 1.0)
	await _wait_all([blocker, ra, rb])
	_check(_started.count(target.get_id()) == 1, "two requests on one descriptor share one generation")
	var entry := ra.result as PGPlanetCacheEntry
	_check(entry != null and entry.layers.has("color") and entry.layers.has("altitude") and entry.layers.has("water"),
		"merged generation keeps the union of the requested layers")
	_check(rb.result == entry, "both requests receive the same entry")

	# Succès mémoire : sous-ensemble sans nouvelle génération ; sur-ensemble régénère.
	_started.clear()
	var hit := cache.request_planet(target, ["color"], 0.0)
	await _wait_all([hit])
	_check(_started.is_empty() and hit.succeeded(), "a request covered by the cache does not generate")
	var hash_before := entry.layer_hash("color")
	var wider := cache.request_planet(target, ["color", "biomes"], 0.0)
	await _wait_all([wider])
	_check(_started.count(target.get_id()) == 1, "a wider layer request regenerates once")
	var wider_entry := wider.result as PGPlanetCacheEntry
	_check(wider_entry != null and wider_entry.layers.has("biomes") and wider_entry.layers.has("color")
			and wider_entry.layers.has("altitude"), "regeneration keeps previous layers and adds the new one")
	_check(wider_entry.layer_hash("color") == hash_before, "same descriptor gives the same bytes after regeneration")
	cache.queue_free()
	await get_tree().process_frame


# --- budget mémoire, LRU, épinglage -----------------------------------------

func _test_lru_budget_and_pin() -> void:
	var cache := _new_cache()
	var one := PGPlanetCacheEntry.estimate_bytes(Vector2i(752, 376), PGPlanetCacheEntry.DEFAULT_LAYERS)
	cache.memory_budget_bytes = int(one * 2.5)
	var hashes := {}
	var peak := 0
	var descriptors: Array[PGPlanetDescriptor] = []
	for index in range(8):
		descriptors.append(_descriptor(3000 + index))
	var pinned: PGPlanetCacheEntry = null
	for index in range(descriptors.size()):
		var request := cache.request_planet(descriptors[index], PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
		await _wait_all([request])
		var entry := request.result as PGPlanetCacheEntry
		hashes[descriptors[index].get_id()] = entry.layer_hash("color")
		peak = maxi(peak, cache.memory_used_bytes())
		if index == 0:
			pinned = entry
			cache.pin(entry)
		_check(cache.memory_used_bytes() <= cache.memory_budget_bytes,
			"memory stays under the budget after planet %d (%d <= %d)" % [index, cache.memory_used_bytes(), cache.memory_budget_bytes])
	_check(cache.planet_count() <= 3, "at most 3 planets in memory (%d)" % cache.planet_count())
	_check(cache.has_planet(descriptors[0]), "the pinned planet is never evicted")
	_check(cache.has_planet(descriptors[7]), "the latest planet is in memory")
	_check(not cache.has_planet(descriptors[1]), "an old unpinned planet was evicted")
	cache.unpin(pinned)
	# Régénération après éviction : mêmes octets.
	var again := cache.request_planet(descriptors[1], PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	await _wait_all([again])
	_check((again.result as PGPlanetCacheEntry).layer_hash("color") == hashes[descriptors[1].get_id()],
		"an evicted planet regenerates to the same bytes")
	print("[L18] LRU: peak %d bytes for a budget of %d" % [peak, cache.memory_budget_bytes])
	cache.queue_free()
	await get_tree().process_frame


# --- annulation -------------------------------------------------------------

func _test_cancellation() -> void:
	var cache := _new_cache()
	_started.clear()
	var running := cache.request_planet(_descriptor(4000), PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var queued := cache.request_planet(_descriptor(4001), PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	var survivor := cache.request_planet(_descriptor(4002), PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	queued.cancel("test")
	_check(queued.state == PGPlanetRequest.State.CANCELLED, "queued request is cancelled at once")
	running.cancel("test")
	await _wait_all([running, survivor])
	_check(running.state == PGPlanetRequest.State.CANCELLED, "running request ends cancelled")
	_check(not _started.has(_descriptor(4001).get_id()), "a cancelled queued request never starts")
	_check(survivor.succeeded(), "the request after a cancelled one still completes")
	_check(not cache.has_planet(_descriptor(4000)), "a cancelled generation caches nothing")
	_check(cache.active_descriptor_id() == "" and cache.queued_count() == 0, "queue is empty afterwards")

	# Deux demandes sur la même génération : annuler l'une ne l'interrompt pas.
	var shared := _descriptor(4100)
	var s1 := cache.request_planet(shared, ["color"], 0.0)
	var s2 := cache.request_planet(shared, ["color"], 0.0)
	s1.cancel("test")
	await _wait_all([s2])
	_check(s2.succeeded() and s1.state == PGPlanetRequest.State.CANCELLED, "cancelling one of two shared requests keeps the other")

	# Aucun fichier temporaire ne reste.
	await get_tree().create_timer(0.2).timeout
	var leftovers := _count_dirs(cache._temp_root)
	var kept := cache.planet_count()
	_check(leftovers == 0, "no output directory is left after loading (%d)" % leftovers)
	_check(kept >= 1, "completed planets stay in memory")
	cache.queue_free()
	await get_tree().process_frame


func _count_dirs(path: String) -> int:
	var dir := DirAccess.open(path)
	if dir == null:
		return 0
	return dir.get_directories().size()


# --- contrôle de version ----------------------------------------------------

func _test_version_signal() -> void:
	var cache := _new_cache()
	var seen: Array = []
	cache.version_mismatch.connect(func(descriptor: PGPlanetDescriptor, info: Dictionary) -> void:
		seen.append(info["status"]))
	var old := _descriptor(5000)
	old.output_revision = 0
	var tolerant := cache.request_planet(old, ["color"], 0.0)
	var strict := cache.request_planet(old, ["color"], 0.0, {"reject_outdated": true})
	await _wait_all([tolerant, strict])
	_check(seen.size() == 2 and seen[0] == PGPlanetDescriptor.STATUS_OUTPUTS_CHANGED, "version mismatch signal is emitted")
	_check(tolerant.succeeded() and tolerant.version_info["status"] == PGPlanetDescriptor.STATUS_OUTPUTS_CHANGED,
		"an outdated descriptor still generates and carries the version info")
	_check(strict.state == PGPlanetRequest.State.FAILED and strict.error["code"] == "descriptor_outdated",
		"reject_outdated refuses an outdated descriptor")
	var invalid := PGPlanetDescriptor.create("Earth-like", 5001)
	invalid.values["planet_radius"] = 1.0
	var bad := cache.request_planet(invalid, ["color"], 0.0)
	await _wait_all([bad])
	_check(bad.state == PGPlanetRequest.State.FAILED and bad.error["code"] == "invalid_descriptor",
		"an invalid descriptor fails cleanly")
	cache.queue_free()
	await get_tree().process_frame


# --- aperçus ----------------------------------------------------------------

func _test_preview() -> void:
	var cache := _new_cache()
	_started.clear()
	# Grande planète : passe grossière, grille réduite envoyée au générateur.
	var big := _descriptor(6000, 1000.0)
	var grid := PGPlanetCache.preview_grid(big)
	var request := cache.request_preview(big, 0.0)
	await _wait_all([request])
	var preview := request.result as PGPlanetPreview
	_check(preview != null and preview.get_size() == Vector2i(512, 256), "preview is 512x256")
	_check(int(grid["factor"]) == 10, "preview grid factor at 1000 km is 10 (%d)" % int(grid["factor"]))
	var overrides: Dictionary = _overrides_seen[big.get_id()]
	_check(overrides.get("resolution", Vector2i.ZERO) == grid["dimensions"],
		"the coarse pass runs on the preview grid %s (got %s)" % [str(grid["dimensions"]), str(overrides.get("resolution"))])
	_check(cache.has_preview(big) and not cache.has_planet(big), "a preview does not load the planet")
	_check(preview.get_color_image().get_size() == Vector2i(512, 256), "preview colour image size")
	_check(preview.get_altitude_image() != null and preview.get_water_image() != null, "preview altitude and water")
	var restored := PGPlanetPreview.from_bytes(preview.to_bytes())
	_check(restored != null and restored.get_color_image().get_data() == preview.get_color_image().get_data(),
		"preview survives serialization")
	var again := cache.request_preview(big, 0.0)
	_started.clear()
	await _wait_all([again])
	_check(_started.is_empty() and again.result == preview, "a known preview is returned without generating")

	# Petite planète : la grille d'aperçu est la grille canonique.
	var small := _descriptor(6001, 150.0)
	_check(int(PGPlanetCache.preview_grid(small)["factor"]) == 1, "small planet preview uses the canonical grid")
	var small_preview := cache.request_preview(small, 0.0)
	await _wait_all([small_preview])
	_check(small_preview.succeeded(), "small planet preview")
	# Aperçu issu de la planète complète = aperçu de la requête isolée (octet à octet).
	var other_cache := _new_cache()
	var full := other_cache.request_planet(small, PGPlanetCacheEntry.DEFAULT_LAYERS, 0.0)
	await _wait_all([full])
	var derived := other_cache.get_preview(small)
	_check(derived != null and derived.get_color_image().get_data() == small_preview.result.get_color_image().get_data(),
		"preview from the full planet equals the standalone preview")
	_check(preview.memory_bytes() < 600 * 1024, "preview is under 600 KiB (%d)" % preview.memory_bytes())

	# Aperçu automatique après une grande planète tuilée-ou-non : lancé en arrière-plan.
	other_cache.auto_preview = true
	var medium := _descriptor(6002, 400.0)
	var planet := other_cache.request_planet(medium, ["color"], 0.0)
	await _wait_all([planet])
	await get_tree().create_timer(_delay * 6.0).timeout
	_check(other_cache.has_preview(medium), "an automatic background preview follows a full planet")
	cache.queue_free()
	other_cache.queue_free()
	await get_tree().process_frame


# --- cache disque -----------------------------------------------------------

func _test_disk_cache() -> void:
	var cache := _new_cache()
	var root := "user://planet_generator/test_l18_disk"
	PGPlanetCache._remove_tree(root)
	cache.configure_disk_cache(root, 1024 * 1024 * 1024)
	_started.clear()
	var descriptor := _descriptor(7000)
	var first := cache.request_planet(descriptor, ["color", "altitude"], 0.0)
	await _wait_all([first])
	var hash_first := (first.result as PGPlanetCacheEntry).layer_hash("color")
	await get_tree().create_timer(0.1).timeout
	_check(DirAccess.dir_exists_absolute(root.path_join(descriptor.get_id())), "the disk cache keeps the output")
	_check(not FileAccess.file_exists(root.path_join(descriptor.get_id()).path_join("runtime_data").path_join("water_type.r8ui")),
		"unrequested runtime layers are pruned from the disk cache")
	cache.clear_planets()
	_started.clear()
	var second := cache.request_planet(descriptor, ["color"], 0.0)
	await _wait_all([second])
	_check(_started.is_empty(), "a disk hit does not generate")
	_check(cache.get_stats()["disk_hits"] == 1, "disk hit is counted")
	_check((second.result as PGPlanetCacheEntry).layer_hash("color") == hash_first, "disk copy gives the same bytes")
	# Couche absente du disque : régénération.
	cache.clear_planets()
	var third := cache.request_planet(descriptor, ["water"], 0.0)
	await _wait_all([third])
	_check(_started.size() == 1, "a layer missing on disk triggers a generation")

	# Éviction disque : budget minuscule, les plus anciens disparaissent.
	cache.disk_budget_bytes = 1
	for index in range(3):
		var request := cache.request_planet(_descriptor(7100 + index), ["color"], 0.0)
		await _wait_all([request])
		await get_tree().create_timer(0.1).timeout
	var remaining := _count_dirs(root)
	_check(remaining <= 2, "disk budget evicts old outputs (%d directories left)" % remaining)
	cache.queue_free()
	await get_tree().process_frame
	PGPlanetCache._remove_tree(root)


# --- cent planètes : catalogue de la démo, budget mémoire, aperçus -----------

func _test_hundred_planets() -> void:
	var catalog := PGGalaxyDemoCatalog.build(20261221, 100)
	_check(catalog.size() == 100, "the galaxy demo catalogue holds 100 planets")
	var ids := {}
	var total := 0
	for descriptor in catalog:
		ids[descriptor.get_id()] = true
		total += descriptor.serialized_size()
	_check(ids.size() == 100, "the 100 descriptors are all different")
	var save_text := PGGalaxyDemoCatalog.to_json(catalog)
	_check(save_text.length() < 1024 * 1024, "the whole save is under 1 MiB (%d bytes)" % save_text.length())
	var outdated: Array = []
	var restored := PGGalaxyDemoCatalog.from_json(save_text, outdated)
	_check(restored.size() == 100 and outdated.is_empty() and restored[57].get_id() == catalog[57].get_id(),
		"the save restores the same planets")
	print("[L18] 100 descriptors: %d bytes in a save" % save_text.length())

	# Parcours des 100 planètes avec un budget de quelques planètes : un seul
	# calcul à la fois, mémoire toujours sous le budget, aperçus conservés.
	var cache := _new_cache()
	_delay = 0.005
	cache.auto_preview = true
	var layers := PGPlanetCacheEntry.DEFAULT_LAYERS
	var biggest := 0
	var grid_sizes := {}
	for descriptor in catalog:
		var dims := descriptor.get_grid_dimensions()
		grid_sizes[descriptor.get_id()] = dims
		biggest = maxi(biggest, PGPlanetCacheEntry.estimate_bytes(dims, layers))
	cache.memory_budget_bytes = int(biggest * 1.6)
	var peak := 0
	var previews_before := cache.preview_count()
	for index in range(100):
		# Fausse génération : on borne les rayons pour garder des images raisonnables.
		var descriptor := catalog[index]
		if descriptor.get_planet_radius_km() > 400.0:
			continue
		var request := cache.request_planet(descriptor, layers, 0.0)
		await _wait_all([request])
		peak = maxi(peak, cache.memory_used_bytes())
		_check(cache.memory_used_bytes() <= cache.memory_budget_bytes,
			"memory under budget at planet %d (%d <= %d)" % [index, cache.memory_used_bytes(), cache.memory_budget_bytes])
	print("[L18] traversal peak %d bytes, budget %d" % [peak, cache.memory_budget_bytes])
	var preview_requests: Array = []
	for index in range(100):
		if catalog[index].get_planet_radius_km() <= 400.0:
			preview_requests.append(cache.request_preview(catalog[index], -1.0))
	await _wait_all(preview_requests)
	_check(cache.preview_count() > previews_before, "previews are kept for the known planets")
	_check(cache.preview_memory_bytes() < 60 * 1024 * 1024, "previews stay under 60 MiB")
	cache.queue_free()
	_delay = 0.03
	await get_tree().process_frame
