class_name PGSimulationPlan
extends RefCounted

## Plan de simulation : quelles phases du pipeline monolithique faut-il
## exécuter pour produire les sorties demandées ?
##
## Toute la planète est toujours simulée, mais seulement jusqu'aux phases dont
## dépendent les cartes exportées. Une carte des biomes, par exemple, n'a pas
## besoin des régions administratives, des ressources ni de la carte finale :
## ces phases (les régions océaniques seules coûtent 22 s sur 50 en 2048×1024
## sous GPU logiciel) sont sautées. Une phase exécutée produit exactement les
## mêmes octets qu'en génération complète : les phases ne partagent que des
## textures, et chaque phase retenue reçoit toutes celles qu'elle lit.
##
## Le plan est calculé à partir des mêmes règles que l'export (PGPlanetExporter
## décide déjà quelles cartes il écrit) : il ne peut donc pas diverger de ce que
## l'exporteur lira ensuite. Il reste complet quand `simulate_all_phases` est
## vrai, ou quand les couches de requête runtime sont demandées sans préciser
## lesquelles (`export_runtime_query_data` avec `runtime_query_layers` vide).

## Phases du pipeline monolithique terrestre, dans l'ordre d'exécution.
const PHASE_ORDER: Array[String] = [
	"base_elevation", "crust_age", "cratering", "erosion",
	"final_climate", "water", "ice_caps", "biomes",
	"land_regions", "ocean_regions", "resources", "final_map",
]

## Phases du relief : elles modifient toutes la hauteur (`geo`), toute carte qui
## la lit les exige donc ensemble. `plates` n'est écrite que par base_elevation.
const RELIEF: Array[String] = ["base_elevation", "crust_age", "cratering", "erosion"]

## Prérequis directs de chaque phase (lus dans les shaders : textures lues).
const REQUIRES := {
	"final_climate": ["erosion"],
	"water": ["final_climate"],
	"ice_caps": ["water"],
	"biomes": ["water"],
	"land_regions": ["water"],
	"ocean_regions": ["water"],
	"resources": ["water"],
	"final_map": ["ice_caps", "biomes"],
}

## Sortie d'export -> phase dont elle dépend (la fermeture transitive est
## ajoutée par `phases_for`). Les clés sont celles de PGExportCatalog.
const CLIMATE_OUTPUTS := [
	["temperature_colored", "temperature_map.png", "final_climate"],
	["precipitation_colored", "precipitation_map.png", "final_climate"],
	["clouds", "clouds_map.png", "final_climate"],
	["ice_caps", "ice_caps_map.png", "ice_caps"],
]

## Couche de requête runtime -> phase qui l'écrit.
const RUNTIME_LAYER_PHASES := {
	"surface_elevation_m": "erosion",
	"temperature_c": "final_climate",
	"precipitation": "final_climate",
	"wind_ms": "final_climate",
	"precipitation_mm": "final_climate",
	"seasonal_amplitude_c": "final_climate",
	"precipitable_water_mm": "final_climate",
	"vertical_motion_cm_s": "final_climate",
	"water_type": "water",
	"river_biome_id": "water",
	"biome_id": "biomes",
	"region_id": "land_regions",
	"ocean_region_id": "ocean_regions",
	"resources": "resources",
	"petroleum": "resources",
}


## Vrai si cette couche de requête runtime doit être écrite. Une liste
## `runtime_query_layers` vide les demande toutes.
static func wants_runtime_layer(params: Dictionary, layer_key: String) -> bool:
	if not bool(params.get("export_runtime_query_data", false)):
		return false
	var requested: Array = params.get("runtime_query_layers", [])
	return requested.is_empty() or requested.has(layer_key)


## Liste ordonnée des phases à exécuter pour ces paramètres de génération.
## Tableau vide = pas de restriction (toutes les phases).
static func phases_for(params: Dictionary) -> Array[String]:
	if bool(params.get("simulate_all_phases", false)):
		return []
	var planet_type := int(params.get("planet_type", PGPlanetData.TYPE_TERRAN))
	if planet_type == PGPlanetData.TYPE_GAZEUZE:
		return []
	var needed := {}  # nom de phase -> true
	if bool(params.get("export_runtime_query_data", false)):
		var runtime_layers: Array = params.get("runtime_query_layers", [])
		if runtime_layers.is_empty():
			return []
		for layer in runtime_layers:
			# Couche inconnue (ajoutée par un projet) : tout simuler.
			if not RUNTIME_LAYER_PHASES.has(layer):
				return []
			_add_with_requirements(needed, str(RUNTIME_LAYER_PHASES[layer]))

	var exporter := PGPlanetExporter.new()
	var stages := exporter.stage_plan_for(params)
	if bool(stages.get("plates", false)):
		needed["base_elevation"] = true
	if bool(stages.get("topography", false)) or bool(stages.get("heightmap", false)):
		_add_relief(needed)
	for output in CLIMATE_OUTPUTS:
		if exporter.is_output_requested(params, str(output[0]), str(output[1])):
			_add_with_requirements(needed, str(output[2]))
	if bool(stages.get("water", false)) or bool(stages.get("rivers", false)):
		_add_with_requirements(needed, "water")
	if bool(stages.get("administration", false)):
		_add_with_requirements(needed, "land_regions")
		_add_with_requirements(needed, "ocean_regions")
	# La carte cartographique lit le masque d'eau et, pour la modulation, les
	# biomes ; le calque de grille ne lit que les dimensions.
	if bool(stages.get("biome", false)) or bool(stages.get("cartography", false)):
		_add_with_requirements(needed, "biomes")
	if bool(stages.get("resources", false)):
		_add_with_requirements(needed, "resources")
	if bool(stages.get("final_map", false)):
		_add_with_requirements(needed, "final_map")

	var result: Array[String] = []
	for phase in PHASE_ORDER:
		if needed.has(phase):
			result.append(phase)
	# Une liste vide signifie « toutes les phases » : une demande qui ne lit
	# aucune couche (grille seule) garde au moins l'allocation du relief.
	if result.is_empty():
		result.append("base_elevation")
	return result


static func _add_relief(needed: Dictionary) -> void:
	for phase in RELIEF:
		needed[phase] = true


static func _add_with_requirements(needed: Dictionary, phase: String) -> void:
	if needed.has(phase):
		return
	needed[phase] = true
	if phase in RELIEF:
		_add_relief(needed)
		return
	for required in REQUIRES.get(phase, []):
		_add_with_requirements(needed, str(required))
