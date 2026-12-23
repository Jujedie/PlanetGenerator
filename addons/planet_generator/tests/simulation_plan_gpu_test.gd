extends Node

## Génération réelle (GPU, lavapipe en CI) : une carte demandée seule est
## identique, octet pour octet, à la même carte d'une génération complète, et la
## simulation saute bien les phases dont elle ne dépend pas.

const OUTPUT_ROOT := "user://planet_generator/test_simulation_plan"
const SEED := 424242

## Groupes de cartes demandées seules : [clés d'export, phases sautées attendues].
## Les phases exécutées sont le complément ; le détail des dépendances est testé
## sans GPU par simulation_plan_logic_test.
const GROUPS := {
	"plaques": [["plaques_map"], ["crust_age", "cratering", "erosion", "final_climate", "water", "ice_caps", "biomes", "land_regions", "ocean_regions", "resources", "final_map"]],
	"relief": [["topographie_map", "topographie_map_grey", "topology_map"], ["final_climate", "water", "ice_caps", "biomes", "land_regions", "ocean_regions", "resources", "final_map"]],
	"climat": [["temperature_colored", "precipitation_colored", "clouds"], ["water", "ice_caps", "biomes", "land_regions", "ocean_regions", "resources", "final_map"]],
	"eaux": [["eaux_map", "river_map", "river_type_map", "ice_caps"], ["biomes", "land_regions", "ocean_regions", "resources", "final_map"]],
	"biomes": [["biome_colored", "cartographic"], ["ice_caps", "land_regions", "ocean_regions", "resources", "final_map"]],
	"administration": [["region_colored", "ocean_region_colored", "Régions terrestres", "Pays", "Continents", "Régions maritimes", "Bassins", "Océans"], ["ice_caps", "biomes", "resources", "final_map"]],
	"final_map": [["final_map"], ["land_regions", "ocean_regions", "resources"]],
	"ressources": [["fer_map", "petrole_map"], ["ice_caps", "biomes", "land_regions", "ocean_regions", "final_map"]],
	"hauteur": [["heightmap_16"], ["final_climate", "water", "ice_caps", "biomes", "land_regions", "ocean_regions", "resources", "final_map"]],
}

var _failures: Array[String] = []


func _ready() -> void:
	await _run()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[PLAN-GPU] FAIL: " + message)


func _spec(preset: String, keys: Array[String]) -> PlanetGenerationSpec:
	var template := PlanetGenerationTemplate.from_preset(preset)
	template.seed = SEED
	template.planet_radius = 150.0
	var spec := PlanetGenerationSpec.from_template(template)
	spec.runtime_profile = PlanetGenerationSpec.PROFILE_RUNTIME
	spec.output_mode = PlanetGenerationSpec.OUTPUT_EXACT_DIRECTORY
	if keys.is_empty():
		# Référence : tout est exporté, toutes les phases sont simulées.
		spec.export_preset = "development"
		spec.export_runtime_query_data = true
		spec.simulate_all_phases = true
	else:
		spec.only_maps(keys)
	return spec


func _generate(spec: PlanetGenerationSpec, directory: String) -> PlanetGenerationResult:
	spec.output_root = directory
	var job := PlanetGeneratorService.generate_planet(spec)
	if job == null:
		return null
	var result := await job.wait_for_result()
	if not job.succeeded():
		_check(false, "génération réussie (%s)" % str(job.error))
		return null
	return result


func _hashes(result: PlanetGenerationResult) -> Dictionary:
	var hashes := {}
	for key in result.exported_files:
		var path := str(result.exported_files[key])
		if path.get_extension().to_lower() in ["png", "exr", "json"] and FileAccess.file_exists(path):
			hashes[str(key)] = FileAccess.get_sha256(path)
	return hashes


func _skipped(result: PlanetGenerationResult) -> Array:
	var report: Dictionary = result.performance_report.get("simulation_phases", {})
	return report.get("skipped", [])


func _run() -> void:
	print("[PLAN-GPU] START")
	if RenderingServer.get_rendering_device() == null:
		print("[PLAN-GPU] no RenderingDevice: SKIP")
		get_tree().quit(0)
		return
	PGPlanetCache._remove_tree(OUTPUT_ROOT)

	# PG_PLAN_ONLY=integrite : ne lance que le cas des contrôles d'intégrité.
	var presets: Array = [] if OS.get_environment("PG_PLAN_ONLY") == "integrite" else ["Earth-like", "Mars-like"]
	for preset in presets:
		var reference := await _generate(_spec(preset, []), OUTPUT_ROOT.path_join(preset.replace(" ", "_") + "_full"))
		if reference == null:
			_finish()
			return
		var reference_hashes := _hashes(reference)
		_check(_skipped(reference).is_empty(), "%s : génération complète sans phase sautée (%s)" % [preset, str(_skipped(reference))])
		print("[PLAN-GPU] %s : référence %d fichiers, %.1f s de simulation" % [
			preset, reference_hashes.size(),
			float(reference.performance_report.get("gpu_simulation_wall_ms", 0.0)) / 1000.0])
		var is_terran: bool = preset == "Earth-like"

		for group_name in GROUPS:
			var keys: Array[String] = []
			keys.assign(GROUPS[group_name][0])
			var result := await _generate(_spec(preset, keys), OUTPUT_ROOT.path_join("%s_%s" % [preset.replace(" ", "_"), group_name]))
			if result == null:
				continue
			var hashes := _hashes(result)
			var compared := 0
			for key in keys:
				if not reference_hashes.has(key):
					continue  # clé sans objet pour ce type de planète
				compared += 1
				_check(hashes.has(key) and hashes[key] == reference_hashes[key],
					"%s / %s : %s identique à la génération complète" % [preset, group_name, key])
			for key in hashes:
				if key in ["integrity_report", "manifest", "project", "catalog"]:
					continue
				_check(keys.has(key) or key == "heightmap_16_metadata", "%s / %s : fichier non demandé écrit : %s" % [preset, group_name, key])
			if is_terran:
				_check(compared > 0, "%s / %s : au moins une carte comparée" % [preset, group_name])
				var skipped: Array = _skipped(result)
				var wanted: Array = GROUPS[group_name][1]
				var missing := wanted.filter(func(phase): return not skipped.has(phase))
				_check(missing.is_empty(), "%s / %s : phases à sauter non sautées : %s (sautées : %s)" % [preset, group_name, str(missing), str(skipped)])
			print("[PLAN-GPU] %s / %s : %d cartes comparées, %.1f s, phases sautées : %s" % [
				preset, group_name, compared,
				float(result.performance_report.get("gpu_simulation_wall_ms", 0.0)) / 1000.0, str(_skipped(result))])
		if is_terran:
			await _check_runtime_layers(reference)
	# Contrôles d'intégrité laissés actifs (valeur par défaut de la spécification)
	# avec une simulation partielle : les couches absentes sont ignorées (SKIP),
	# jamais signalées comme défaillantes.
	var with_integrity := _spec("Earth-like", ["biome_colored"])
	with_integrity.run_integrity_checks = true
	var checked := await _generate(with_integrity, OUTPUT_ROOT.path_join("integrite"))
	if checked != null:
		var report_path := str(checked.exported_files.get("integrity_report", ""))
		_check(not report_path.is_empty() and FileAccess.file_exists(report_path), "rapport d'intégrité écrit")
		if not report_path.is_empty():
			var report: Variant = JSON.parse_string(FileAccess.get_file_as_string(report_path))
			var summary: Dictionary = (report as Dictionary).get("summary", {}) if report is Dictionary else {}
			var failed_checks: Array = []
			for check in (report as Dictionary).get("checks", []):
				if str(check.get("status", "")) == "FAIL":
					failed_checks.append(check)
			_check(int(summary.get("failed", -1)) == 0, "intégrité partielle sans échec : %s %s" % [str(summary), str(failed_checks)])
			print("[PLAN-GPU] intégrité partielle : %s" % str(summary))
	_finish()


## Seules les couches de requête demandées sont écrites, avec les mêmes octets
## que celles d'une génération complète.
func _check_runtime_layers(reference: PlanetGenerationResult) -> void:
	var spec := _spec("Earth-like", ["eaux_map"])
	spec.export_runtime_query_data = true
	spec.runtime_query_layers = ["surface_elevation_m", "wind_ms", "precipitation_mm", "water_type"]
	var result := await _generate(spec, OUTPUT_ROOT.path_join("couches_runtime"))
	if result == null:
		return
	var written := result.get_runtime_data_layers()
	written.sort()
	var expected := spec.runtime_query_layers.duplicate()
	expected.sort()
	_check(written == expected, "couches runtime écrites : %s" % str(written))
	var layers: Dictionary = result.get_runtime_data_manifest().get("layers", {})
	for key in layers:
		var path := str(layers[key]["path"])
		_check(FileAccess.get_sha256(result.output_root.path_join(path))
			== FileAccess.get_sha256(reference.output_root.path_join(path)), "couche runtime %s identique" % key)
	_check(_skipped(result) == ["ice_caps", "biomes", "land_regions", "ocean_regions", "resources", "final_map"],
		"phases sautées avec des couches runtime : %s" % str(_skipped(result)))


func _finish() -> void:
	PlanetGeneratorService.shutdown()
	PGPlanetCache._remove_tree(OUTPUT_ROOT)
	if _failures.is_empty():
		print("[PLAN-GPU] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[PLAN-GPU] " + failure)
		print("[PLAN-GPU] FAIL (%d)" % _failures.size())
		get_tree().quit(1)
