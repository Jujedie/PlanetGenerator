extends Node

## Plan de simulation (sans GPU) : pour chaque famille de cartes, les phases
## retenues sont exactement celles dont elle dépend, dans l'ordre du pipeline.

var _failures: Array[String] = []

const RELIEF := ["base_elevation", "crust_age", "cratering", "erosion"]


func _ready() -> void:
	_run()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[PLAN] FAIL: " + message)


func _params(keys: Array[String], overrides: Dictionary = {}) -> Dictionary:
	var spec := PlanetGenerationSpec.from_template(PlanetGenerationTemplate.from_preset("Earth-like"))
	spec.only_maps(keys)
	var params: Dictionary = spec.compile()["params"]
	params.merge(overrides, true)
	return params


func _expect(keys: Array[String], expected: Array, label: String, overrides: Dictionary = {}) -> void:
	var actual := PGSimulationPlan.phases_for(_params(keys, overrides))
	_check(str(actual) == str(expected),
		"%s : attendu %s, obtenu %s" % [label, str(expected), str(actual)])


func _expect_runtime(layers: Array[String], expected: Array, label: String) -> void:
	_expect([], expected, label, {"export_runtime_query_data": true, "runtime_query_layers": layers})


func _run() -> void:
	print("[PLAN] START")
	_expect(["plaques_map"], ["base_elevation"], "plaques")
	_expect(["topographie_map"], RELIEF, "topographie")
	_expect(["heightmap_16"], RELIEF, "hauteur brute")
	_expect(["temperature_colored"], RELIEF + ["final_climate"], "température")
	_expect(["clouds"], RELIEF + ["final_climate"], "nuages")
	_expect(["ice_caps"], RELIEF + ["final_climate", "water", "ice_caps"], "banquise")
	_expect(["eaux_map"], RELIEF + ["final_climate", "water"], "eaux")
	_expect(["river_map"], RELIEF + ["final_climate", "water"], "rivières")
	_expect(["biome_colored"], RELIEF + ["final_climate", "water", "biomes"], "biomes")
	_expect(["cartographic"], RELIEF + ["final_climate", "water", "biomes"], "cartographie")
	_expect(["region_colored"], RELIEF + ["final_climate", "water", "land_regions", "ocean_regions"], "administration")
	_expect(["final_map"], RELIEF + ["final_climate", "water", "ice_caps", "biomes", "final_map"], "carte finale")
	_expect(["fer_map"], RELIEF + ["final_climate", "water", "resources"], "ressource")
	_expect(["grid_overlay"], ["base_elevation"], "grille seule")
	_expect(["biome_colored", "plaques_map"], RELIEF + ["final_climate", "water", "biomes"],
		"plusieurs cartes : union, ordre du pipeline")

	# Retours à la simulation complète (liste vide).
	_expect(["biome_colored"], [], "couches runtime demandées", {"export_runtime_query_data": true})
	_expect(["biome_colored"], [], "simulate_all_phases", {"simulate_all_phases": true})
	_expect(["biome_colored"], [], "géante gazeuse", {"planet_type": PGPlanetData.TYPE_GAZEUZE})
	var standard := PlanetGenerationSpec.from_template(PlanetGenerationTemplate.from_preset("Earth-like"))
	standard.export_preset = "complete"
	standard.export_runtime_query_data = false
	var complete: Array[String] = PGSimulationPlan.phases_for(standard.compile()["params"])
	_check(complete == PGSimulationPlan.PHASE_ORDER, "preset complet : toutes les phases (%s)" % str(complete))

	# Couches de requête runtime choisies : leurs phases s'ajoutent à celles des cartes.
	_expect_runtime(["surface_elevation_m"], RELIEF, "altitude seule")
	_expect_runtime(["surface_elevation_m", "water_type", "biome_id"],
		RELIEF + ["final_climate", "water", "biomes"], "couches du cache de planètes")
	_expect_runtime(["region_id"], RELIEF + ["final_climate", "water", "land_regions"], "régions terrestres")
	_expect_runtime(["petroleum"], RELIEF + ["final_climate", "water", "resources"], "pétrole")
	_expect_runtime(["couche_inconnue"], [], "couche inconnue : simulation complète")
	var layered := PlanetGenerationSpec.from_template(PlanetGenerationTemplate.from_preset("Earth-like"))
	layered.runtime_query_layers = ["water_type", "couche_inconnue"]
	var layered_compiled := layered.compile()
	_check(str(layered_compiled["warnings"]).contains("couche_inconnue"), "couche inconnue signalée")
	_check(PGSimulationPlan.wants_runtime_layer(layered_compiled["params"], "water_type"), "couche demandée")
	_check(not PGSimulationPlan.wants_runtime_layer(layered_compiled["params"], "biome_id"), "couche non demandée")
	_check(layered.duplicate_spec().runtime_query_layers == layered.runtime_query_layers, "duplicate_spec copie runtime_query_layers")
	layered.runtime_query_layers = []
	_check(PGSimulationPlan.wants_runtime_layer(layered.compile()["params"], "biome_id"), "liste vide : toutes les couches")

	# Ordre et noms valides.
	for phase in PGSimulationPlan.REQUIRES:
		_check(PGSimulationPlan.PHASE_ORDER.has(phase), "phase connue : " + str(phase))
		for required in PGSimulationPlan.REQUIRES[phase]:
			_check(PGSimulationPlan.PHASE_ORDER.find(required) < PGSimulationPlan.PHASE_ORDER.find(phase),
				"%s dépend de %s qui la précède" % [phase, required])
	var spec := PlanetGenerationSpec.new().only_maps(["biome_colored"])
	_check(spec.export_preset == "custom" and not spec.export_runtime_query_data and not spec.run_integrity_checks
		and not spec.export_cartographic_map and not spec.export_grid_overlay, "only_maps règle la spécification")
	_check(spec.duplicate_spec().simulate_all_phases == false, "duplicate_spec copie simulate_all_phases")
	_finish()


func _finish() -> void:
	if _failures.is_empty():
		print("[PLAN] PASS")
		get_tree().quit(0)
	else:
		print("[PLAN] FAIL (%d)" % _failures.size())
		get_tree().quit(1)
