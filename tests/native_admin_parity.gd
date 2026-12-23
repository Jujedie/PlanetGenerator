extends Node

## Parité de l'extension native (native/) avec le GDScript qu'elle remplace.
##
## Chaque fonction portée est exécutée deux fois, chemin natif puis chemin
## GDScript, et les résultats sont comparés octet par octet via var_to_bytes
## (qui encode aussi l'ordre des clés des dictionnaires). Les durées timing_*
## sont seules exclues. Une génération complète est ensuite comparée fichier
## par fichier.
##
## Sans bibliothèque native, le test est ignoré, sauf si PG_REQUIRE_NATIVE=1
## (CI), où il échoue.

const INVALID_ID := 0xFFFFFFFF

var _failures: Array[String] = []
var _checks := 0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	PGNative.set_enabled(true)
	if not PGNative.is_available():
		if OS.get_environment("PG_REQUIRE_NATIVE") == "1":
			print("NATIVE_PARITY FAIL: extension native absente alors que PG_REQUIRE_NATIVE=1")
			get_tree().quit(1)
			return
		print("NATIVE_PARITY SKIP: extension native absente (chemin GDScript seul)")
		get_tree().quit(0)
		return

	for case in [
		{"w": 96, "h": 48, "seed": 11, "land": 0.45, "holes": 0.0},
		{"w": 160, "h": 80, "seed": 23, "land": 0.55, "holes": 0.03},
		{"w": 301, "h": 151, "seed": 37, "land": 0.35, "holes": 0.08},
		{"w": 512, "h": 256, "seed": 2577655122, "land": 0.30, "holes": 0.01},
	]:
		_check_synthetic(case)

	if OS.get_environment("PG_PARITY_SKIP_GENERATION") != "1":
		_check_generation(Vector2i(512, 256), 2577655122, 0)
		_check_generation(Vector2i(384, 192), 12345, 0)

	PGNative.set_enabled(true)
	for failure in _failures:
		print("NATIVE_PARITY MISMATCH: ", failure)
	var passed := _failures.is_empty()
	print("NATIVE_PARITY %s: %d comparaisons, %d écart(s)" % [
		"PASS" if passed else "FAIL", _checks, _failures.size()
	])
	get_tree().quit(0 if passed else 1)


# ---------------------------------------------------------------------------
# Cartes synthétiques
# ---------------------------------------------------------------------------

func _check_synthetic(case: Dictionary) -> void:
	var w: int = case["w"]
	var h: int = case["h"]
	var label := "%dx%d#%d" % [w, h, case["seed"]]
	var maps := _synthetic_maps(w, h, int(case["seed"]), float(case["land"]), float(case["holes"]))
	var water: PackedByteArray = maps["water"]
	var land_mask: PackedByteArray = maps["land_mask"]
	var land_raw: PackedByteArray = maps["land_raw"]
	var sea_raw: PackedByteArray = maps["sea_raw"]
	var sea_mask: PackedByteArray = maps["sea_mask"]

	for select_water in [false, true]:
		_compare(label + " build_surface_mask(%s)" % select_water, func():
			return PGDepartmentNormalizer.build_surface_mask(water, w, h, select_water)
		)

	# Toutes les combinaisons de drapeaux, plusieurs tailles cibles.
	for target in [6.0, 17.5, 60.0]:
		for flags in range(16):
			var discard := (flags & 1) != 0
			var enforce := (flags & 2) != 0
			var assume := (flags & 4) != 0
			var ratios := [0.45, 1.85] if (flags & 8) == 0 else [0.8, 1.2]
			_compare(label + " normalize(t=%s,f=%d)" % [target, flags], func():
				return _strip_timings(PGDepartmentNormalizer.normalize(
					land_raw, land_mask, w, h, target, ratios[0], ratios[1],
					discard, enforce, assume
				))
			)
	_compare(label + " normalize(mer)", func():
		return _strip_timings(PGDepartmentNormalizer.normalize(
			sea_raw, sea_mask, w, h, 40.0, 0.45, 1.85, true, false, false
		))
	)

	# Entrées de la hiérarchie : la sortie normalisée (chemin GDScript), comme
	# dans le pipeline réel.
	PGNative.set_enabled(false)
	var land_ids: PackedByteArray = PGDepartmentNormalizer.normalize(
		land_raw, land_mask, w, h, 12.0, 0.45, 1.85, false, false, false
	)["data"]
	var sea_ids: PackedByteArray = PGDepartmentNormalizer.normalize(
		sea_raw, sea_mask, w, h, 20.0, 0.45, 1.85, false, false, false
	)["data"]
	PGNative.set_enabled(true)

	# Contrôle d'intégrité : cartes brutes (identifiants réutilisés, trous) et
	# normalisées, parcours complet puis limité à quelques lignes.
	for rows in [PackedInt32Array(), PGPlanetIntegrityChecker.sample_rows(h), PackedInt32Array([h / 3])]:
		for layer in [["terre brute", land_raw, false], ["mer brute", sea_raw, true],
				["terre", land_ids, false], ["mer", sea_ids, true]]:
			_compare(label + " topologie(%s, %d lignes)" % [layer[0], rows.size()], func():
				return PGPlanetIntegrityChecker._scan_department_topology(
					layer[1], water, w, h, layer[2], rows, 9)
			)

	_compare(label + " _scan(terre)", func():
		return PGHierarchyBuilder._scan(land_ids, w, h, {})
	)
	_compare(label + " _scan(mer)", func():
		return PGHierarchyBuilder._scan(sea_ids, w, h, {})
	)

	var settings_variants := [
		{"planet_radius": 150.0, "ocean_ratio": 55.0, "nb_cases_ocean_regions": 24},
		{"planet_radius": 400.0, "ocean_ratio": 30.0, "nb_cases_ocean_regions": 60,
			"admin_departments_per_region": 4.0, "admin_regions_per_country": 6.0},
		{"planet_radius": 90.0, "ocean_ratio": 71.0, "admin_country_enclave_cleanup": false,
			"admin_min_world_continents": 1},
	]
	for index in range(settings_variants.size()):
		var settings: Dictionary = settings_variants[index]
		var tag := "%s s%d" % [label, index]
		var land_hierarchy: Array = []
		_compare(tag + " build_land", func():
			return PGHierarchyBuilder.build_land(land_ids, w, h, {}, settings)
		)
		PGNative.set_enabled(false)
		land_hierarchy = PGHierarchyBuilder.build_land(land_ids, w, h, {}, settings)
		var land_info := PGHierarchyBuilder._scan(land_ids, w, h, {})
		var sea_info := PGHierarchyBuilder._scan(sea_ids, w, h, {})
		PGNative.set_enabled(true)
		_compare(tag + " build_land_from_graph", func():
			return PGHierarchyBuilder.build_land_from_graph(land_info, w, h, settings)
		)
		_compare(tag + " build_sea", func():
			return PGHierarchyBuilder.build_sea(
				sea_ids, w, h, {}, settings, land_ids, {}, land_hierarchy, water
			)
		)
		# Chemin GPU : contacts et unités salées extraits sous forme de dictionnaires.
		var graph_inputs := _sea_graph_inputs(sea_ids, land_ids, water, w, h)
		_compare(tag + " build_sea_from_graph", func():
			return PGHierarchyBuilder.build_sea_from_graph(
				sea_info, w, h, settings, land_hierarchy,
				graph_inputs["contacts"], graph_inputs["saltwater"]
			)
		)


func _synthetic_maps(w: int, h: int, seed_value: int, land_ratio: float, holes: float) -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value
	var noise := FastNoiseLite.new()
	noise.seed = seed_value % 100000
	noise.frequency = 0.035
	var pixel_count := w * h
	var water := PackedByteArray()
	water.resize(pixel_count)
	var land_mask := PackedByteArray()
	land_mask.resize(pixel_count)
	var sea_mask := PackedByteArray()
	sea_mask.resize(pixel_count)
	var land_raw := PackedByteArray()
	land_raw.resize(pixel_count * 4)
	var sea_raw := PackedByteArray()
	sea_raw.resize(pixel_count * 4)

	# Seuil de bruit au quantile voulu pour obtenir le ratio de terre demandé.
	var values: Array[float] = []
	for y in range(h):
		for x in range(w):
			values.append(_wrapped_noise(noise, x, y, w))
	var sorted_values := values.duplicate()
	sorted_values.sort()
	var threshold: float = sorted_values[int(clampf(1.0 - land_ratio, 0.0, 0.999) * (pixel_count - 1))]

	# Germes de Voronoï : les IDs restent sous pixel_count comme les cartes GPU,
	# avec quelques IDs réutilisés pour créer des fragments disjoints.
	var seed_count := maxi(pixel_count / 25, 8)
	var seeds: Array[Vector2i] = []
	var seed_ids: Array[int] = []
	for i in range(seed_count):
		seeds.append(Vector2i(rng.randi_range(0, w - 1), rng.randi_range(0, h - 1)))
		seed_ids.append(i * 3 + 1 if rng.randf() > 0.04 else (i % 7) * 3 + 1)
	var cell := 12
	var grid_w := ceili(float(w) / cell)
	var grid_h := ceili(float(h) / cell)
	var buckets: Array = []
	buckets.resize(grid_w * grid_h)
	for i in range(buckets.size()):
		buckets[i] = []
	for i in range(seeds.size()):
		(buckets[(seeds[i].y / cell) * grid_w + seeds[i].x / cell] as Array).append(i)

	for y in range(h):
		for x in range(w):
			var index := y * w + x
			var is_land := values[index] >= threshold
			var salt := rng.randf() > 0.08
			water[index] = 0 if is_land else (1 if salt else 2)
			land_mask[index] = 1 if is_land else 0
			sea_mask[index] = 0 if is_land else 1
			var nearest := _nearest_seed(seeds, buckets, grid_w, grid_h, cell, x, y, w)
			var id: int = seed_ids[nearest]
			var land_id: int = id if is_land else INVALID_ID
			var sea_id: int = id + 1 if not is_land else INVALID_ID
			if rng.randf() < holes:
				land_id = INVALID_ID
				sea_id = INVALID_ID
			if rng.randf() < 0.002:
				# ID présent hors masque : doit être retiré par la normalisation.
				land_id = id
			land_raw.encode_u32(index * 4, land_id)
			sea_raw.encode_u32(index * 4, sea_id)
	return {
		"water": water, "land_mask": land_mask, "sea_mask": sea_mask,
		"land_raw": land_raw, "sea_raw": sea_raw,
	}


func _wrapped_noise(noise: FastNoiseLite, x: int, y: int, w: int) -> float:
	var angle := TAU * float(x) / float(w)
	var radius := float(w) / TAU
	return noise.get_noise_3d(cos(angle) * radius, sin(angle) * radius, float(y))


func _nearest_seed(seeds: Array[Vector2i], buckets: Array, grid_w: int, grid_h: int,
		cell: int, x: int, y: int, w: int) -> int:
	var best := 0
	var best_distance := 1 << 60
	var gx := x / cell
	var gy := y / cell
	for radius in range(0, maxi(grid_w, grid_h)):
		for by in range(gy - radius, gy + radius + 1):
			if by < 0 or by >= grid_h:
				continue
			for bx_raw in range(gx - radius, gx + radius + 1):
				if absi(by - gy) != radius and absi(bx_raw - gx) != radius:
					continue
				var bx := posmod(bx_raw, grid_w)
				for i in buckets[by * grid_w + bx]:
					var dx := absi(seeds[i].x - x)
					dx = mini(dx, w - dx)
					var dy := seeds[i].y - y
					var distance := dx * dx + dy * dy
					if distance < best_distance or (distance == best_distance and i < best):
						best_distance = distance
						best = i
		if best_distance <= (radius * cell) * (radius * cell):
			break
	return best


func _sea_graph_inputs(sea_ids: PackedByteArray, land_ids: PackedByteArray,
		water: PackedByteArray, w: int, h: int) -> Dictionary:
	var contacts: Dictionary = {}
	var saltwater: Dictionary = {}
	for y in range(h):
		for x in range(w):
			var index := y * w + x
			var sea_id := int(sea_ids.decode_u32(index * 4))
			if sea_id == INVALID_ID:
				continue
			if water[index] == 1:
				saltwater[sea_id] = true
			for offset in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				var ny: int = y + offset.y
				if ny < 0 or ny >= h:
					continue
				var nx := posmod(x + offset.x, w)
				var land_id := int(land_ids.decode_u32((ny * w + nx) * 4))
				if land_id == INVALID_ID:
					continue
				if not contacts.has(sea_id):
					contacts[sea_id] = {}
				(contacts[sea_id] as Dictionary)[land_id] = true
	return {"contacts": contacts, "saltwater": saltwater}


# ---------------------------------------------------------------------------
# Génération complète
# ---------------------------------------------------------------------------

func _check_generation(res: Vector2i, seed_value: int, planet_type: int) -> void:
	var root := OS.get_user_data_dir().path_join("native_parity")
	var hashes: Array[Dictionary] = []
	for native in [true, false]:
		PGNative.set_enabled(native)
		var dir := root.path_join("%dx%d_s%d_%s" % [res.x, res.y, seed_value, "native" if native else "gdscript"])
		_remove_dir(dir)
		DirAccess.make_dir_recursive_absolute(dir)
		var params: Dictionary = PGParameterSchema.defaults()
		params["seed"] = seed_value
		params["resolution"] = res
		params["global_dimensions"] = res
		params["planet_type"] = planet_type
		params["avg_precipitation"] = params["global_humidity"]
		params["saltwater_min_size"] = float(params["freshwater_max_size"]) + 1.0
		params["region_iterations"] = 512
		params["ocean_iterations"] = 512
		params["large_monolithic_lifecycle"] = false
		params["export_preset"] = "complete"
		var gpu := PGGPUContext.new(res)
		var orchestrator := PGGPUOrchestrator.new(gpu, res, params)
		orchestrator.run_simulation()
		orchestrator.export_all_maps(dir)
		orchestrator.cleanup()
		hashes.append(_hash_dir(dir, ""))
	PGNative.set_enabled(true)
	var label := "génération %dx%d graine %d" % [res.x, res.y, seed_value]
	var native_hashes: Dictionary = hashes[0]
	var script_hashes: Dictionary = hashes[1]
	var compared := 0
	for file in script_hashes.keys():
		if String(file).ends_with(".json"):
			continue  # horodatages et durées
		compared += 1
		_checks += 1
		if native_hashes.get(file, "") != script_hashes[file]:
			_failures.append("%s : %s diffère" % [label, file])
	for file in native_hashes.keys():
		if not script_hashes.has(file):
			_checks += 1
			_failures.append("%s : %s absent du chemin GDScript" % [label, file])
	if compared == 0:
		_failures.append("%s : aucun fichier exporté" % label)
	print("NATIVE_PARITY %s : %d fichiers comparés" % [label, compared])


func _hash_dir(path: String, rel: String) -> Dictionary:
	var out := {}
	var dir := DirAccess.open(path)
	if dir == null:
		return out
	for file in dir.get_files():
		out[rel + file] = FileAccess.get_sha256(path.path_join(file))
	for sub in dir.get_directories():
		out.merge(_hash_dir(path.path_join(sub), rel + sub + "/"))
	return out


func _remove_dir(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	for file in dir.get_files():
		dir.remove(file)
	for sub in dir.get_directories():
		_remove_dir(path.path_join(sub))
	DirAccess.remove_absolute(path)


# ---------------------------------------------------------------------------
# Comparaison
# ---------------------------------------------------------------------------

func _compare(label: String, producer: Callable) -> void:
	_checks += 1
	PGNative.set_enabled(true)
	var native_result = producer.call()
	PGNative.set_enabled(false)
	var script_result = producer.call()
	PGNative.set_enabled(true)
	var native_bytes := var_to_bytes(native_result)
	var script_bytes := var_to_bytes(script_result)
	if native_bytes != script_bytes:
		_failures.append("%s (%d octets natif, %d GDScript)%s" % [
			label, native_bytes.size(), script_bytes.size(), _first_difference(native_result, script_result)
		])


func _first_difference(a, b) -> String:
	if typeof(a) != typeof(b):
		return " : types %s / %s" % [type_string(typeof(a)), type_string(typeof(b))]
	if a is Dictionary:
		var ka: Array = a.keys()
		var kb: Array = b.keys()
		if ka != kb:
			return " : clés %s / %s" % [str(ka.slice(0, 12)), str(kb.slice(0, 12))]
		for key in ka:
			if var_to_bytes(a[key]) != var_to_bytes(b[key]):
				return " : clé %s%s" % [str(key), _first_difference(a[key], b[key])]
	elif a is Array:
		if a.size() != b.size():
			return " : tailles %d / %d" % [a.size(), b.size()]
		for i in range(a.size()):
			if var_to_bytes(a[i]) != var_to_bytes(b[i]):
				return " : indice %d%s" % [i, _first_difference(a[i], b[i])]
	elif a is PackedByteArray:
		if a.size() != b.size():
			return " : tailles %d / %d" % [a.size(), b.size()]
		for i in range(a.size()):
			if a[i] != b[i]:
				return " : octet %d (%d / %d)" % [i, a[i], b[i]]
	else:
		return " : %s / %s" % [str(a), str(b)]
	return ""


func _strip_timings(result: Dictionary) -> Dictionary:
	var out := {}
	for key in result.keys():
		if not String(key).begins_with("timing_"):
			out[key] = result[key]
	return out
