extends Node

## L8 : une planète générée par la voie tuilée (passe grossière + tuiles de
## détail 1 km²) doit conserver les invariants globaux de la voie monolithique
## sur la même planète :
##   - part des cellules sous le niveau de la mer égale à celle de la passe
##     macro (et au ratio demandé, comme la monolithique) ;
##   - drainage sans puits : chaque cellule de terre mène à l'eau ou à un
##     exutoire polaire, sans cycle ;
##   - nombre de grands bassins versants comparable à la monolithique ;
##   - résultat indépendant de la taille des tuiles.
##
## Variables d'environnement (banc d'essai) : PG_TILED_RADIUS (km, défaut 300),
## PG_TILED_FACTOR (défaut 2), PG_TILED_SKIP_MONOLITHIC=1,
## PG_TILED_SKIP_SEAM=1, PG_TILED_BENCH_ONLY=1 (génération et rapport seuls).

const C := preload("res://tests/plausibility/plausibility_common.gd")
const ROOT_A := "user://tiled_invariants_a"
const ROOT_B := "user://tiled_invariants_b"
const OCEAN_TOLERANCE_POINTS := 1.0
const MACRO_TOLERANCE_POINTS := 0.05
## Un grand bassin draine au moins cette surface (km²).
const LARGE_BASIN_KM2 := 200.0
const BASIN_RATIO_RANGE := Vector2(0.75, 1.33)
const D8_DX: Array[int] = [-1, 0, 1, -1, 1, -1, 0, 1]
const D8_DY: Array[int] = [-1, -1, -1, 0, 0, 1, 1, 1]


func _ready() -> void:
	call_deferred("_run")


func _env_float(name: String, fallback: float) -> float:
	var value := OS.get_environment(name)
	return float(value) if not value.is_empty() else fallback


func _run() -> void:
	var radius := _env_float("PG_TILED_RADIUS", 300.0)
	var factor := int(_env_float("PG_TILED_FACTOR", 2.0))
	var canonical := PGPlanetGridContract.logical_dimensions(radius)
	var p := C.params(canonical, {"planet_radius": radius})
	p["tiled_coarse_factor"] = factor
	p["tiled_export_preview"] = false

	var started := Time.get_ticks_msec()
	var first := _generate(p, ROOT_A, 256 if radius <= 600.0 else PGPlanetGridContract.DEFAULT_TILE_SIZE)
	var report_a: Dictionary = first["report"]
	print("[TiledInvariants] report=", JSON.stringify(report_a.get("runtime", {})),
		" layout=", JSON.stringify(report_a.get("layout", {})),
		" ocean=", JSON.stringify((report_a.get("phase_reports", {}) as Dictionary).get("ocean_ratio", {})),
		" elapsed_ms=", Time.get_ticks_msec() - started)
	if not bool(report_a.get("ok", false)):
		push_error("[TiledInvariants] génération tuilée impossible : %s" % report_a.get("reason", "?"))
		C.finish(get_tree(), false)
		return
	if OS.get_environment("PG_TILED_BENCH_ONLY") == "1":
		var bench_report := report_a.duplicate(true)
		(bench_report["phase_reports"] as Dictionary).erase("detail")
		print("[TiledInvariants] bench=", JSON.stringify(bench_report))
		PGPlanetTileStore._remove_tree(ROOT_A)
		C.finish(get_tree(), true)
		return
	var dims := Vector2i(report_a["dimensions"][0], report_a["dimensions"][1])
	var reader := PGTileWindowReader.new(PGPlanetTileStore.new(ROOT_A), dims, int(report_a["tile_size"]))
	var height := reader.read_window("height", 0, Vector2i.ZERO, dims, 4).to_float32_array()
	var water := reader.read_window("water_mask", 0, Vector2i.ZERO, dims, 1)
	var flow := reader.read_window("flow_direction", 0, Vector2i.ZERO, dims, 1)
	var dump_dir := OS.get_environment("PG_TILED_DUMP_DIR")
	if not dump_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(dump_dir)
		var color := reader.read_window("final_map", 0, Vector2i.ZERO, dims, 4)
		Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RGBA8, color).save_png(dump_dir.path_join("tiled_final_map.png"))
		var hfile := FileAccess.open(dump_dir.path_join("tiled_height.f32"), FileAccess.WRITE)
		hfile.store_buffer(height.to_byte_array()); hfile.close()
		var ffile := FileAccess.open(dump_dir.path_join("tiled_flux.f32"), FileAccess.WRITE)
		ffile.store_buffer(reader.read_window("river_flux", 0, Vector2i.ZERO, dims, 4)); ffile.close()

	# 1. Ratio océan.
	var ocean_phase: Dictionary = (report_a["phase_reports"] as Dictionary)["ocean_ratio"]
	var macro_fraction := float(ocean_phase["macro_fraction_below_sea"]) * 100.0
	var below := 0
	for value in height:
		if value < float(p["sea_level"]):
			below += 1
	var fine_fraction := 100.0 * float(below) / float(height.size())
	C.report("tiled.ocean_ratio_macro", absf(fine_fraction - macro_fraction) <= MACRO_TOLERANCE_POINTS,
		snappedf(fine_fraction, 0.001), "%.3f ± %.2f %%" % [macro_fraction, MACRO_TOLERANCE_POINTS],
		"part des cellules 1 km² sous le niveau de la mer vs passe grossière")
	C.report("tiled.ocean_ratio_requested",
		absf(fine_fraction - float(p["ocean_ratio"])) <= OCEAN_TOLERANCE_POINTS,
		snappedf(fine_fraction, 0.01), "%.1f ± %.1f %%" % [float(p["ocean_ratio"]), OCEAN_TOLERANCE_POINTS],
		"même tolérance que la voie monolithique (ocean_ratio)")

	# 2. Drainage sans puits.
	var macro_h := int((report_a["layout"] as Dictionary)["macro_dimensions"][1])
	var polar_rows := PGHydrologySolver.polar_outlet_rows(macro_h, radius) * factor
	var drainage := _analyse_drainage(water, flow, dims, polar_rows)
	C.report("tiled.drainage_no_sink", int(drainage["sinks"]) == 0 and int(drainage["cycles"]) == 0,
		{"sinks": drainage["sinks"], "cycles": drainage["cycles"]}, {"sinks": 0, "cycles": 0},
		"cellules de terre sans exutoire ou en boucle")

	# 3. Bassins versants comparés à la monolithique.
	if OS.get_environment("PG_TILED_SKIP_MONOLITHIC") != "1":
		var mono_started := Time.get_ticks_msec()
		var layers := C.run_full(p)
		print("[TiledInvariants] monolithic_ms=", Time.get_ticks_msec() - mono_started)
		if not dump_dir.is_empty() and layers.has("final_map"):
			Image.create_from_data(canonical.x, canonical.y, false, Image.FORMAT_RGBA8, layers["final_map"]).save_png(dump_dir.path_join("monolithic_final_map.png"))
		if layers.has("flow_direction") and layers.has("water_mask"):
			var mono := _analyse_drainage(layers["water_mask"], layers["flow_direction"], canonical, PGHydrologySolver.polar_outlet_rows(canonical.y, radius))
			var tiled_basins := int(drainage["large_basins"])
			var mono_basins := int(mono["large_basins"])
			var ratio := float(tiled_basins) / float(maxi(mono_basins, 1))
			C.report("tiled.large_basins_vs_monolithic",
				ratio >= BASIN_RATIO_RANGE.x and ratio <= BASIN_RATIO_RANGE.y,
				{"tiled": tiled_basins, "monolithic": mono_basins, "ratio": snappedf(ratio, 0.01)},
				"ratio dans [%.2f, %.2f]" % [BASIN_RATIO_RANGE.x, BASIN_RATIO_RANGE.y],
				"bassins de plus de %d km²" % int(LARGE_BASIN_KM2))
			var mono_heights := C.channel_r_rgba32f(layers["geo"])
			var mono_below := 0
			for value in mono_heights:
				if value < float(p["sea_level"]):
					mono_below += 1
			var mono_fraction := 100.0 * float(mono_below) / float(maxi(mono_heights.size(), 1))
			C.report("tiled.ocean_ratio_vs_monolithic", absf(fine_fraction - mono_fraction) <= OCEAN_TOLERANCE_POINTS,
				snappedf(fine_fraction, 0.01), "%.2f ± %.1f %%" % [mono_fraction, OCEAN_TOLERANCE_POINTS],
				"voie tuilée forcée vs monolithique, même planète")
			print("[TiledInvariants] monolithic_drainage=", JSON.stringify(mono), " tiled_drainage=", JSON.stringify(drainage))

	# 4. Indépendance vis-à-vis du découpage.
	if OS.get_environment("PG_TILED_SKIP_SEAM") != "1":
		var second := _generate(p, ROOT_B, 512)
		var report_b: Dictionary = second["report"]
		var identical := bool(report_b.get("ok", false))
		if identical:
			var reader_b := PGTileWindowReader.new(PGPlanetTileStore.new(ROOT_B), dims, 512)
			for layer in PGTiledPhaseGpuRunner.LAYERS.keys():
				var bpp := int(PGTiledPhaseGpuRunner.LAYERS[layer])
				var a := reader.read_window(str(layer), 0, Vector2i.ZERO, dims, bpp)
				var b := reader_b.read_window(str(layer), 0, Vector2i.ZERO, dims, bpp)
				if a.is_empty() or a != b:
					identical = false
					print("[TiledInvariants] couche différente selon la taille de tuile : ", layer)
		C.report("tiled.tile_size_independent", identical, identical, true,
			"tuiles de 256 et 512 cellules : couches identiques à l'octet")
		PGPlanetTileStore._remove_tree(ROOT_B)

	PGPlanetTileStore._remove_tree(ROOT_A)
	C.finish(get_tree(), true)


func _generate(p: Dictionary, root: String, tile_size: int) -> Dictionary:
	PGPlanetTileStore._remove_tree(root)
	var params := p.duplicate(true)
	params["tile_size"] = tile_size
	var pipeline := PGTiledGlobalSimulationPipeline.new(params, root)
	var report := pipeline.generate()
	pipeline.cleanup()
	return {"report": report}


## Suit le drainage de chaque cellule de terre. Renvoie le nombre de puits
## (terre sans direction hors bande polaire), de cycles et de grands bassins.
func _analyse_drainage(water: PackedByteArray, flow: PackedByteArray, dims: Vector2i,
		polar_rows: int) -> Dictionary:
	var count := dims.x * dims.y
	# outlet[i] : indice de la cellule terminale (eau ou exutoire), -1 inconnu,
	# -2 en cours de visite.
	var outlet := PackedInt32Array()
	outlet.resize(count)
	outlet.fill(-1)
	var sinks := 0
	var cycles := 0
	var basin_area: Dictionary = {}
	var path := PackedInt32Array()
	for start in range(count):
		if water[start] != 0 or outlet[start] >= 0:
			continue
		path.clear()
		var index := start
		var terminal := -1
		while true:
			if water[index] != 0:
				terminal = index
				break
			if outlet[index] >= 0:
				terminal = outlet[index]
				break
			if outlet[index] == -2:
				cycles += 1
				terminal = index
				break
			var direction := flow[index]
			var y := index / dims.x
			if direction > 7:
				if y >= polar_rows and y < dims.y - polar_rows:
					sinks += 1
				terminal = index
				outlet[index] = index
				break
			outlet[index] = -2
			path.append(index)
			var x := index % dims.x
			var ny := y + D8_DY[direction]
			if ny < 0 or ny >= dims.y:
				sinks += 1
				terminal = index
				break
			var nx := posmod(x + D8_DX[direction], dims.x)
			index = ny * dims.x + nx
		for visited in path:
			outlet[visited] = terminal
		if outlet[start] < 0:
			outlet[start] = terminal
	# Bassin = ensemble des cellules de terre de même exutoire. Les cellules
	# d'eau contiguës d'un même océan ne sont pas fusionnées : deux rivières
	# qui se jettent dans la mer à des endroits différents sont deux bassins,
	# comme dans la monolithique.
	for i in range(count):
		if water[i] == 0:
			var key := outlet[i]
			basin_area[key] = int(basin_area.get(key, 0)) + 1
	var large := 0
	for key in basin_area:
		if float(basin_area[key]) >= LARGE_BASIN_KM2:
			large += 1
	return {"sinks": sinks, "cycles": cycles, "basins": basin_area.size(), "large_basins": large}
