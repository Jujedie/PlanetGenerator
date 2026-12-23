class_name PGParameterSchema
extends RefCounted

## Single source of truth for Planet Generator public parameters.
## Both frontends and code-facing templates use these definitions for defaults and validation.

const CATEGORY_ORDER := ["GENERAL", "CLIMAT", "EROSION", "CRATER", "EAU", "NUAGE", "REGION", "OCEAN", "GAS", "RESSOURCES"]

const CATEGORY_LABELS := {
	"GENERAL": "GENERAL_PROPRIETE_CATEGORIE",
	"CLIMAT": "CLIMAT_CATEGORIE",
	"EROSION": "EROSION_TECTONIQUE_CATEGORIE",
	"CRATER": "CRATER_CATEGORIE",
	"EAU": "EAU_CATEGORIE",
	"NUAGE": "NUAGE_CATEGORIE",
	"REGION": "REGION_CATEGORIE",
	"OCEAN": "REGION_OCEAN_CATEGORIE",
	"GAS": "GAS_GIANT_CATEGORIE",
	"RESSOURCES": "RESSOURCES_CATEGORIE",
}

## Seed range accepted everywhere (UI, templates, legacy presets): the GPU
## pipeline hashes the seed as an unsigned 32-bit integer.
const SEED_MAX := 4294967295

## Keys removed because they had no effect on any exported map: the
## hydraulic erosion loop they drove ran with erosion_rate forced to 0, and
## rivers come from the Priority-Flood solver. Older .planetGeneratorParam files
## and templates may still contain them; they are ignored with a warning.
const RETIRED_KEYS: Array[String] = [
	"erosion_iterations", "erosion_rate", "rain_rate", "evap_rate", "flow_rate",
	"deposition_rate", "capacity_multiplier", "flux_iterations", "base_flux",
	"propagation_rate",
]

## Optional definition fields:
## - "advanced": true : réglage de détail masqué tant que le « Mode avancé » de
##   l'interface est désactivé. La valeur reste celle par défaut (ou celle du
##   preset / modèle chargé) : seul l'affichage change.
## - "unit": suffix shown after the value in the UI.
## - "display_scale": factor applied to the stored value before display. The
##   value stays a 0-1 fraction in presets and generation parameters, while the
##   UI shows a real percentage (0.9 -> 90 %).
const DEFINITIONS := [
	{"key":"seed", "category":"GENERAL", "kind":"spinbox", "label":"GENERATION_SEED", "default":0.0, "min":0.0, "max":4294967295.0, "step":1.0, "randomize":false},
	{"key":"planet_name", "category":"GENERAL", "kind":"text", "label":"PLANET_NAME", "default":""},
	{"key":"planet_radius", "category":"GENERAL", "kind":"slider", "label":"PLANET_RADIUS", "unit":" km", "default":150.0, "min":150.0, "max":12742.0, "gas_giant_max":140000.0, "step":50.0},
	{"key":"planet_density", "advanced":true, "category":"GENERAL", "kind":"slider", "label":"PLANET_DENSITY", "unit":" g/cm³", "default":5.51, "min":0.5, "max":10.0, "step":0.01},
	{"key":"planet_type", "category":"GENERAL", "kind":"option", "label":"PLANET_TYPE", "default":0, "options":[["TYPE_DEFAUT",0],["TYPE_TOXIQUE",1],["TYPE_VOLCAN",2],["TYPE_NO_ATMOSPHERE",3],["TYPE_MORTE",4],["TYPE_STERILE",5],["TYPE_GAZEUSE",6]]},
	{"key":"avg_temperature", "category":"GENERAL", "kind":"slider", "label":"PLANET_TEMPERATURE_AVG", "unit":" °C", "default":21.0, "min":-273.0, "max":500.0, "step":1.0},
	{"key":"export_worker_count", "advanced":true, "category":"GENERAL", "kind":"slider", "label":"THREAD_NUMBER", "default":0.0, "min":0.0, "max":16.0, "step":1.0, "randomize":false},

	{"key":"terrain_scale", "category":"EROSION", "kind":"slider", "label":"TERRAIN_SCALE", "unit":" m", "default":150.0, "min":0.0, "max":10000.0, "step":50.0},
	{"key":"spreading_rate", "advanced":true, "category":"EROSION", "kind":"slider", "label":"SPREADING_RATE", "default":50.0, "min":1.0, "max":500.0, "step":1.0},
	{"key":"max_crust_age", "advanced":true, "category":"EROSION", "kind":"slider", "label":"MAX_CRUST_AGE", "unit":" Myr", "default":200.0, "min":1.0, "max":5000.0, "step":1.0},
	{"key":"subsidence_coeff", "advanced":true, "category":"EROSION", "kind":"slider", "label":"SUBSIDENCE_COEFFICIENT", "unit":" m", "default":2800.0, "min":20.0, "max":10000.0, "step":20.0},
	{"key":"fluvial_erodibility", "advanced":true, "category":"EROSION", "kind":"slider", "label":"FLUVIAL_ERODIBILITY", "unit":" ×10⁻⁶/an", "default":3.0, "min":0.0, "max":20.0, "step":0.1},
	{"key":"erosion_duration", "advanced":true, "category":"EROSION", "kind":"slider", "label":"EROSION_DURATION", "unit":" Myr", "default":1.0, "min":0.1, "max":10.0, "step":0.1},
	{"key":"hillslope_diffusion", "advanced":true, "category":"EROSION", "kind":"slider", "label":"HILLSLOPE_DIFFUSION", "unit":" m²/an", "default":0.2, "min":0.0, "max":20.0, "step":0.1},

	{"key":"crater_density", "category":"CRATER", "kind":"slider", "label":"CRATER_DENSITY", "default":0.5, "min":0.1, "max":1.0, "step":0.1},
	{"key":"crater_min_radius", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_MIN_RADIUS", "unit":" km", "default":3.0, "min":1.0, "max":100.0, "step":1.0},
	{"key":"crater_max_radius", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_MAX_RADIUS", "unit":" km", "default":24.0, "min":4.0, "max":250.0, "step":1.0},
	{"key":"crater_depth_ratio", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_DEPTH_RATIO", "default":0.25, "min":0.01, "max":1.0, "step":0.01},
	{"key":"crater_ejecta_extent", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_EJECTA_EXTENT", "default":2.5, "min":0.1, "max":2.5, "step":0.1},
	{"key":"crater_ejecta_decay", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_EJECTA_DECAY", "default":3.0, "min":0.5, "max":10.0, "step":0.5},
	{"key":"crater_azimuth_var", "advanced":true, "category":"CRATER", "kind":"slider", "label":"CRATER_AZIMUTH_VAR", "default":0.3, "min":0.1, "max":1.0, "step":0.1},

	{"key":"ocean_ratio", "category":"EAU", "kind":"slider", "label":"OCEAN_RATIO", "unit":"%", "default":55.0, "min":0.0, "max":100.0, "step":0.1},
	{"key":"ice_probability", "category":"EAU", "kind":"slider", "label":"ICE_PROBABILITY", "unit":"%", "display_scale":100.0, "default":0.9, "min":0.0, "max":1.0, "step":0.1},
	{"key":"global_humidity", "category":"EAU", "kind":"slider", "label":"GLOBAL_HUMIDITY", "unit":"%", "display_scale":100.0, "default":0.5, "min":0.0, "max":1.0, "step":0.1},
	{"key":"sea_level", "advanced":true, "category":"EAU", "kind":"slider", "label":"SEA_LEVEL", "unit":" m", "default":0.0, "min":-5000.0, "max":5000.0, "step":50.0},
	{"key":"freshwater_max_size", "advanced":true, "category":"EAU", "kind":"slider", "label":"FRESHWATER_MAX_SIZE", "unit":" km²", "default":1000.0, "min":0.0, "max":1000.0, "step":10.0},
	{"key":"lake_threshold", "advanced":true, "category":"EAU", "kind":"slider", "label":"LAKE_THRESHOLD", "default":20.0, "min":0.0, "max":100.0, "step":0.5},

	{"key":"cloud_coverage", "category":"NUAGE", "kind":"slider", "label":"CLOUD_COVERAGE", "unit":"%", "display_scale":100.0, "default":0.5, "min":0.1, "max":1.0, "step":0.1},
	{"key":"cloud_density", "advanced":true, "category":"NUAGE", "kind":"slider", "label":"CLOUD_DENSITY", "unit":"%", "display_scale":100.0, "default":0.8, "min":0.1, "max":1.0, "step":0.1},

	{"key":"nb_cases_regions", "category":"REGION", "kind":"slider", "label":"NB_CASES_REGIONS", "default":50.0, "min":15.0, "max":500.0, "step":5.0},
	{"key":"region_cost_flat", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_COST_FLAT", "default":1.0, "min":1.0, "max":10.0, "step":1.0},
	{"key":"region_cost_hill", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_COST_HILL", "default":2.0, "min":1.0, "max":10.0, "step":1.0},
	{"key":"region_cost_river", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_COST_RIVER", "default":3.0, "min":1.0, "max":10.0, "step":1.0},
	{"key":"region_river_threshold", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_RIVER_THRESHOLD", "default":1.0, "min":1.0, "max":10.0, "step":0.5},
	{"key":"region_budget_variation", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_BUDGET_VARIATION", "default":0.5, "min":0.1, "max":1.0, "step":0.1},
	{"key":"region_noise_strength", "advanced":true, "category":"REGION", "kind":"slider", "label":"REGION_NOISE_STRENGTH", "default":0.5, "min":0.1, "max":1.0, "step":0.1},

	{"key":"nb_cases_ocean_regions", "category":"OCEAN", "kind":"slider", "label":"NB_CASES_OCEAN_REGIONS", "default":100.0, "min":15.0, "max":500.0, "step":5.0},
	{"key":"ocean_cost_flat", "advanced":true, "category":"OCEAN", "kind":"slider", "label":"OCEAN_COST_FLAT", "default":1.0, "min":1.0, "max":10.0, "step":1.0},
	{"key":"ocean_cost_deeper", "advanced":true, "category":"OCEAN", "kind":"slider", "label":"OCEAN_COST_DEEPER", "default":2.0, "min":1.0, "max":10.0, "step":1.0},
	{"key":"ocean_noise_strength", "advanced":true, "category":"OCEAN", "kind":"slider", "label":"OCEAN_NOISE_STRENGTH", "default":0.5, "min":0.1, "max":1.0, "step":0.1},

	{"key":"gas_giant_num_bands", "category":"GAS", "kind":"slider", "label":"GAS_GIANT_NUM_BANDS", "default":12.0, "min":6.0, "max":24.0, "step":1.0},
	{"key":"gas_giant_jet_strength", "category":"GAS", "kind":"slider", "label":"GAS_GIANT_JET_STRENGTH", "default":4.0, "min":0.5, "max":10.0, "step":0.1},
	{"key":"gas_giant_eddy_strength", "advanced":true, "category":"GAS", "kind":"slider", "label":"GAS_GIANT_EDDY_STRENGTH", "default":2.5, "min":0.5, "max":8.0, "step":0.1},
	{"key":"gas_giant_advection_dt", "advanced":true, "category":"GAS", "kind":"slider", "label":"GAS_GIANT_ADVECTION_DT", "default":1.4, "min":0.4, "max":2.5, "step":0.05},
	{"key":"gas_giant_advection_iterations", "advanced":true, "category":"GAS", "kind":"slider", "label":"GAS_GIANT_ADVECTION_ITERATIONS", "default":40.0, "min":12.0, "max":120.0, "step":4.0},
	{"key":"gas_giant_target_sharpen", "advanced":true, "category":"GAS", "kind":"slider", "label":"GAS_GIANT_TARGET_SHARPEN", "default":1.18, "min":1.0, "max":1.5, "step":0.01},

	# Lot L10 : climat physique (PGClimateModel). `physical_mean_temperature`
	# vaut 0 (la moyenne suit avg_temperature) ou 1 (moyenne calculée depuis le
	# flux stellaire et l'effet de serre ; avg_temperature est alors ignoré).
	{"key":"physical_mean_temperature", "advanced":true, "category":"CLIMAT", "kind":"option", "label":"CLIMATE_MEAN_MODE", "default":0, "options":[["CLIMATE_MEAN_FIXED",0],["CLIMATE_MEAN_PHYSICAL",1]], "randomize":false},
	{"key":"obliquity_deg", "category":"CLIMAT", "kind":"slider", "label":"CLIMATE_OBLIQUITY", "unit":"°", "default":23.44, "min":0.0, "max":90.0, "step":0.01},
	{"key":"rotation_period_hours", "category":"CLIMAT", "kind":"slider", "label":"CLIMATE_ROTATION_PERIOD", "unit":" h", "default":24.0, "min":4.0, "max":240.0, "step":1.0},
	{"key":"stellar_flux", "advanced":true, "category":"CLIMAT", "kind":"slider", "label":"CLIMATE_STELLAR_FLUX", "unit":"%", "display_scale":100.0, "default":1.0, "min":0.5, "max":2.0, "step":0.01},
	{"key":"greenhouse_factor", "advanced":true, "category":"CLIMAT", "kind":"slider", "label":"CLIMATE_GREENHOUSE", "unit":"%", "display_scale":100.0, "default":1.0, "min":0.1, "max":10.0, "step":0.05},

	{"key":"petrole_probability", "advanced":true, "category":"RESSOURCES", "kind":"slider", "label":"PETROLE_PROBABILITY", "unit":"%", "display_scale":100.0, "default":0.025, "min":0.001, "max":1.0, "step":0.001},
	{"key":"petrole_deposit_size", "advanced":true, "category":"RESSOURCES", "kind":"slider", "label":"PETROLE_DEPOSIT_SIZE", "unit":" km²", "default":200.0, "min":1.0, "max":400.0, "step":1.0},
	{"key":"global_richness", "category":"RESSOURCES", "kind":"slider", "label":"GLOBAL_RICHNESS", "default":1.0, "min":0.5, "max":10.0, "step":0.5},
]


static func keys() -> Array[String]:
	var result: Array[String] = []
	for definition in DEFINITIONS:
		result.append(str(definition["key"]))
	return result


static func definition(key: String) -> Dictionary:
	for item in DEFINITIONS:
		if str(item["key"]) == key:
			return item
	return {}


## Plafond d'une valeur pour un type de planète : « max » pour toutes les
## planètes, relevé à « gas_giant_max » (s'il existe) pour les géantes gazeuses
## (rayon jusqu'à 140 000 km, lot L16).
static func max_for_type(key: String, planet_type: int) -> float:
	var item := definition(key)
	if planet_type == 6 and item.has("gas_giant_max"):
		return float(item["gas_giant_max"])
	return float(item.get("max", INF))


## Vrai si le paramètre n'est affiché qu'en « Mode avancé ».
static func is_advanced(key: String) -> bool:
	return bool(definition(key).get("advanced", false))


static func defaults() -> Dictionary:
	var result := {}
	for item in DEFINITIONS:
		result[str(item["key"])] = item.get("default")
	return result


## Returns the factor applied to a stored value before it is shown in the UI.
static func display_scale(key: String) -> float:
	return float(definition(key).get("display_scale", 1.0))


## Clamps a seed to the unsigned 32-bit range used by the shaders.
static func clamp_seed(value: Variant) -> int:
	return clampi(int(value), 0, SEED_MAX)


## Returns a copy of `values` without the retired keys listed in
## RETIRED_KEYS, after one warning naming the ignored keys and their source.
static func without_retired_keys(values: Dictionary, source: String = "") -> Dictionary:
	var result := values.duplicate()
	var ignored: Array[String] = []
	for key in RETIRED_KEYS:
		if result.has(key):
			result.erase(key)
			ignored.append(key)
	if not ignored.is_empty():
		push_warning("[PlanetGenerator] Paramètres retirés ignorés%s : %s (ils n'avaient aucun effet sur les cartes)." % [
			"" if source.is_empty() else " (" + source + ")", ", ".join(ignored)
		])
	return result
