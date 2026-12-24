extends Node

## Parité du module natif d'hydrologie et d'érosion (lot L11) avec le GDScript.
##
## PGHydrologySolver.solve_surface_and_water(), son accumulation ordonnée,
## PGDrainageBasins (comblement des creux, lacs sans exutoire) et
## PGFluvialErosion.erode()/erode_geo() sont exécutés en natif puis en
## GDScript sur des reliefs synthétiques (bruit, plateaux plats, dépressions,
## couture en X, cas sans terre) ; les résultats sont comparés octet par octet
## via var_to_bytes, durées *_ms exclues. La génération complète est couverte
## par tests/native_admin_parity, dont les deux chemins passent aussi par ces
## modules.
##
## Sans bibliothèque native, le test est ignoré, sauf si PG_REQUIRE_NATIVE=1.

var _failures: Array[String] = []
var _checks := 0
var _closed_lake_cells := 0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	PGNative.set_enabled(true)
	if PGNative.hydrology() == null:
		if OS.get_environment("PG_REQUIRE_NATIVE") == "1":
			print("NATIVE_HYDROLOGY_PARITY FAIL: extension native absente alors que PG_REQUIRE_NATIVE=1")
			get_tree().quit(1)
			return
		print("NATIVE_HYDROLOGY_PARITY SKIP: extension native absente")
		get_tree().quit(0)
		return

	for case in [
		{"w": 96, "h": 48, "seed": 11, "sea": 0.0, "flat": 0.0, "type": 0},
		{"w": 160, "h": 80, "seed": 23, "sea": 150.0, "flat": 0.35, "type": 0},
		{"w": 301, "h": 151, "seed": 37, "sea": -400.0, "flat": 0.1, "type": 2},
		{"w": 512, "h": 256, "seed": 2577655122, "sea": 0.0, "flat": 0.05, "type": 1},
		{"w": 64, "h": 32, "seed": 5, "sea": -9000.0, "flat": 0.0, "type": 0},
	]:
		_check_case(case)

	PGNative.set_enabled(true)
	if _closed_lake_cells == 0:
		_failures.append("aucun lac fermé dans les cas synthétiques, le bilan d'eau n'est pas couvert")
	for failure in _failures:
		print("NATIVE_HYDROLOGY_PARITY MISMATCH: ", failure)
	var passed := _failures.is_empty()
	print("NATIVE_HYDROLOGY_PARITY %s: %d comparaisons, %d écart(s)" % [
		"PASS" if passed else "FAIL", _checks, _failures.size()
	])
	get_tree().quit(0 if passed else 1)


func _check_case(case: Dictionary) -> void:
	var w: int = case["w"]
	var h: int = case["h"]
	var sea: float = case["sea"]
	var label := "%dx%d#%d" % [w, h, case["seed"]]
	var maps := _synthetic(w, h, int(case["seed"]), sea, float(case["flat"]))
	var geo: PackedByteArray = maps["geo"]
	var climate: PackedByteArray = maps["climate"]
	var mask: PackedByteArray = maps["mask"]
	var flux: PackedByteArray = maps["flux"]
	var atmosphere_type: int = case["type"]

	var solver := PGHydrologySolver.new()
	for lake in [[5.0, 32, 1000, 2], [0.0, 1, 1, 1], [40.0, 4, 50, 3]]:
		var sub := "%s lacs %s" % [label, str(lake)]
		_compare(sub + " solve_surface_and_water", func():
			return solver.solve_surface_and_water(
				geo, climate, mask, w, h, sea, lake[0], lake[1], lake[2], atmosphere_type, lake[3]
			)
		)
		# L'accumulation est comparée sur la même entrée (sortie GDScript).
		PGNative.set_enabled(false)
		var surface := solver.solve_surface_and_water(
			geo, climate, mask, w, h, sea, lake[0], lake[1], lake[2], atmosphere_type, lake[3]
		)
		PGNative.set_enabled(true)
		_compare(sub + " accumulate_flow", func():
			return solver.accumulate_flow(
				surface["routing_parent"], surface["water_mask"], flux, w, h,
				surface["routing_child_count"], surface["flow_direction"],
				int(surface["routing_seam_links"]), surface["routing_order"], lake[3]
			)
		)
		_check_basins(sub, solver, maps, w, h, sea, lake, atmosphere_type)

	var heights := PackedFloat32Array()
	var bedrock := PackedFloat32Array()
	heights.resize(w * h)
	bedrock.resize(w * h)
	var texels := geo.to_float32_array()
	for i in range(w * h):
		heights[i] = texels[i * 4]
		bedrock[i] = texels[i * 4 + 1]
	var geometry := _row_geometry(w, h, 150.0)
	var uplift := PackedFloat32Array()
	uplift.resize(w * h)
	for i in range(w * h):
		uplift[i] = 0.0005 * float(i % 7)
	for config in [
		{"sea_level": sea, "cell_area_m2": 1.0e6, "erodibility": 2.0e-6, "area_exponent": 0.45,
			"duration_yr": 1.0e6, "time_steps": 12, "hillslope_diffusivity": 0.5, "bedrock_contrast": 0.5},
		{"sea_level": sea, "cell_area_m2": 2.5e6, "erodibility": 1.0e-5, "area_exponent": 0.5,
			"duration_yr": 3.0e6, "time_steps": 5, "hillslope_diffusivity": 0.0, "bedrock_contrast": 0.0, "polar_rows": 1},
		{"sea_level": sea, "cell_area_m2": 1.0e6, "erodibility": 0.0, "area_exponent": 0.45,
			"duration_yr": 1.0e6, "time_steps": 4, "hillslope_diffusivity": 20.0, "bedrock_contrast": 0.5, "polar_rows": 4},
		{"sea_level": sea, "cell_area_m2": 1.0e6, "erodibility": 3.0e-6, "area_exponent": 0.4,
			"duration_yr": 5.0e5, "time_steps": 3, "hillslope_diffusivity": 1.0, "bedrock_contrast": 0.9,
			"uplift_m_per_yr": uplift},
		{"sea_level": sea, "erodibility": 2.0e-6, "duration_yr": 0.0, "time_steps": 12},
	]:
		var sub := "%s érosion K=%s kappa=%s" % [label, str(config.get("erodibility")), str(config.get("hillslope_diffusivity"))]
		_compare(sub + " erode", func():
			return PGFluvialErosion.erode(heights, bedrock, w, h, geometry[0], geometry[1], config)
		)
		_compare(sub + " erode_geo", func():
			return PGFluvialErosion.erode_geo(geo, w, h, geometry[0], geometry[1], config)
		)
		_check_threads(sub, heights, bedrock, w, h, geometry, config)


## L'érosion native répartit le travail sur plusieurs fils : leur nombre ne doit
## rien changer au relief.
func _check_threads(sub: String, heights: PackedFloat32Array, bedrock: PackedFloat32Array,
		w: int, h: int, geometry: Array, config: Dictionary) -> void:
	var expected: PackedFloat32Array
	for threads in [1, 2, 5]:
		var threaded := config.duplicate()
		threaded["threads"] = threads
		var eroded: Dictionary = PGNative.hydrology().erode(
			heights, bedrock, w, h, geometry[0], geometry[1], threaded
		)
		if threads == 1:
			expected = eroded["heights"]
			continue
		_checks += 1
		if eroded["heights"].to_byte_array() != expected.to_byte_array():
			_failures.append("%s : relief différent avec %d fils" % [sub, threads])


## Bassins fermés : comblement (avec et sans sédiments), bilan d'eau des lacs,
## puis routage avec ces lacs.
func _check_basins(sub: String, solver: PGHydrologySolver, maps: Dictionary, w: int, h: int,
		sea: float, lake: Array, atmosphere_type: int) -> void:
	var geo: PackedByteArray = maps["geo"]
	var climate: PackedByteArray = maps["climate"]
	for source in [PackedByteArray(), maps["source_geo"]]:
		_compare("%s condition_relief sédiments=%s" % [sub, not source.is_empty()], func():
			return PGDrainageBasins.condition_relief(
				geo, source, w, h, sea, lake[0], lake[1], lake[3], 0.2
			)
		)
	var relief: PackedByteArray = PGDrainageBasins.condition_relief(
		geo, maps["source_geo"], w, h, sea, lake[0], lake[1], lake[3], 0.2
	)["geo_data"]
	var heights := relief.to_float32_array()
	var ocean := PackedByteArray()
	ocean.resize(w * h)
	for i in range(w * h):
		ocean[i] = 1 if heights[i * 4] < sea else 0
	_compare(sub + " find_closed_lakes", func():
		return PGDrainageBasins.find_closed_lakes(
			relief, climate, ocean, w, h, lake[0], lake[1], lake[3]
		)
	)
	var closed: PackedByteArray = PGDrainageBasins.find_closed_lakes(
		relief, climate, ocean, w, h, lake[0], lake[1], lake[3]
	)["closed_lakes"]
	_closed_lake_cells += closed.count(1)
	_compare(sub + " solve_surface_and_water avec lacs fermés", func():
		return solver.solve_surface_and_water(
			relief, climate, ocean, w, h, sea, lake[0], lake[1], lake[2],
			atmosphere_type, lake[3], closed
		)
	)


## Relief : bruit continental + plateaux exactement plats + dépressions.
func _synthetic(w: int, h: int, seed_value: int, sea: float, flat_ratio: float) -> Dictionary:
	var noise := FastNoiseLite.new()
	noise.seed = seed_value % 100000
	noise.frequency = 0.03
	noise.fractal_octaves = 5
	var pixel_count := w * h
	var geo := PackedFloat32Array()
	geo.resize(pixel_count * 4)
	var source_geo := PackedFloat32Array()
	source_geo.resize(pixel_count * 4)
	var climate := PackedFloat32Array()
	climate.resize(pixel_count * 4)
	var mask := PackedByteArray()
	mask.resize(pixel_count)
	var flux := PackedFloat32Array()
	flux.resize(pixel_count)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value
	for y in range(h):
		for x in range(w):
			var i := y * w + x
			var angle := TAU * float(x) / float(w)
			var n := noise.get_noise_3d(cos(angle) * w / TAU, sin(angle) * w / TAU, float(y))
			var elevation := n * 3000.0 + 200.0
			if flat_ratio > 0.0 and absf(n - 0.25) < flat_ratio * 0.2:
				elevation = 900.0  # plateau parfaitement plat
			if rng.randf() < 0.002:
				elevation -= 300.0  # cuvette ponctuelle
			geo[i * 4] = elevation
			geo[i * 4 + 1] = clampf(0.5 + n, 0.0, 1.0)
			source_geo[i * 4] = elevation + maxf(n, 0.0) * 400.0  # relief avant érosion
			# Indice de pluie P / (P + 1000 mm), de l'aride au très humide.
			climate[i * 4 + 1] = clampf(0.35 - n * 0.8, 0.0, 0.9)
			climate[i * 4] = 40.0 - 80.0 * absf(float(y) / float(h) - 0.5) * 2.0 + n * 400.0
			mask[i] = 1 if elevation < sea else 0
			flux[i] = rng.randf_range(-0.1, 2.0)
	return {"geo": geo.to_byte_array(), "source_geo": source_geo.to_byte_array(), "climate": climate.to_byte_array(), "mask": mask, "flux": flux.to_byte_array()}


func _row_geometry(w: int, h: int, radius_km: float) -> Array:
	var geometry: Dictionary = load("res://addons/planet_generator/runtime/gpu/phases/erosion_phase.gd").row_geometry(
		{"planet_radius": radius_km}, w, h
	)
	return [geometry["row_dx_m"], geometry["row_dy_m"]]


func _compare(label: String, producer: Callable) -> void:
	_checks += 1
	var started := Time.get_ticks_msec()
	PGNative.set_enabled(true)
	var native_result = _strip_timings(producer.call())
	PGNative.set_enabled(false)
	var script_result = _strip_timings(producer.call())
	PGNative.set_enabled(true)
	if var_to_bytes(native_result) != var_to_bytes(script_result):
		_failures.append("%s%s" % [label, _first_difference(native_result, script_result)])
	print("NATIVE_HYDROLOGY_PARITY ", label, " : ", Time.get_ticks_msec() - started, " ms")


func _strip_timings(value: Variant) -> Variant:
	if value is Dictionary:
		var out := {}
		for key in value.keys():
			if str(key).ends_with("_ms"):
				continue
			out[key] = _strip_timings(value[key])
		return out
	return value


func _first_difference(a, b) -> String:
	if typeof(a) != typeof(b):
		return " : types %s / %s" % [type_string(typeof(a)), type_string(typeof(b))]
	if a is Dictionary:
		if a.keys() != b.keys():
			return " : clés %s / %s" % [str(a.keys()), str(b.keys())]
		for key in a.keys():
			if var_to_bytes(a[key]) != var_to_bytes(b[key]):
				return " : clé %s%s" % [str(key), _first_difference(a[key], b[key])]
	elif a is PackedFloat32Array or a is PackedByteArray or a is PackedInt32Array:
		if a.size() != b.size():
			return " : tailles %d / %d" % [a.size(), b.size()]
		for i in range(a.size()):
			if a[i] != b[i]:
				return " : indice %d (%s / %s)" % [i, str(a[i]), str(b[i])]
	return " : %s / %s" % [str(a).left(80), str(b).left(80)]
