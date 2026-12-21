extends RefCounted

## Orchestrateur de Simulation Géophysique sur GPU.
##
## Cette classe agit comme le chef d'orchestre de la pipeline de génération.
## Elle est responsable de :
## 1. L'allocation des ressources mémoire (VRAM) pour les cartes d'état (GeoMap, AtmoMap).
## 2. La compilation et la liaison des Compute Shaders (Tectonique, Érosion, Atmosphère).
## 3. L'exécution séquentielle des simulations physiques avec synchronisation (Barriers).
## 4. La gestion des données globales (Uniform Buffers) partagées entre les shaders.
class_name PGGPUOrchestrator

signal phase_started(name: String, index: int, total: int)
signal phase_finished(name: String, index: int, total: int, elapsed_ms: float)

var gpu: PGGPUContext
var rd: RenderingDevice

var resolution: Vector2i
var generation_params: Dictionary
var _cleaned_up: bool = false
var last_phase_timings_ms: Dictionary = {}
var last_hydrology_stats: Dictionary = {}
var last_administrative_stats: Dictionary = {}
var last_performance_report: Dictionary = {}
var was_cancelled: bool = false
var _cancel_reason: String = ""
var cancellation_probe: Callable = Callable()
var _phase_counter: int = 0
var _phase_total: int = 0

# The exact hydrology solver already materializes the authoritative R8 water
# mask on the CPU before uploading it. Land and maritime administration run
# later in the same generation and only need that immutable mask, so retain the
# packed bytes until both phases have consumed them instead of downloading the
# same texture twice from VRAM.
var _administrative_water_mask: PackedByteArray = PackedByteArray()
var _administrative_water_mask_size: Vector2i = Vector2i.ZERO
var _administrative_water_cells: int = -1
var _administrative_water_mask_cache_hits: int = 0

# Administrative Bellman-Ford relaxation is exact but usually converges far
# before max(width, height). Submit a small even batch at a time, then inspect a
# compact per-workgroup change map. Even batches keep the authoritative result
# in the primary ping-pong texture in the common case.
const ADMIN_GROWTH_BATCH_SIZE := 16

## Une phase par fichier ; l'orchestrateur ne garde que l'enchaînement,
## le minutage, l'annulation et l'état GPU partagé.
const _BaseElevationPhase := preload("res://addons/planet_generator/runtime/gpu/phases/base_elevation_phase.gd")
const _CrustAgePhase := preload("res://addons/planet_generator/runtime/gpu/phases/crust_age_phase.gd")
const _CrateringPhase := preload("res://addons/planet_generator/runtime/gpu/phases/cratering_phase.gd")
const _PreErosionClimatePhase := preload("res://addons/planet_generator/runtime/gpu/phases/pre_erosion_climate_phase.gd")
const _ErosionPhase := preload("res://addons/planet_generator/runtime/gpu/phases/erosion_phase.gd")
const _AtmospherePhase := preload("res://addons/planet_generator/runtime/gpu/phases/atmosphere_phase.gd")
const _WaterPhase := preload("res://addons/planet_generator/runtime/gpu/phases/water_phase.gd")
const _IceCapsPhase := preload("res://addons/planet_generator/runtime/gpu/phases/ice_caps_phase.gd")
const _BiomesPhase := preload("res://addons/planet_generator/runtime/gpu/phases/biomes_phase.gd")
const _LandRegionsPhase := preload("res://addons/planet_generator/runtime/gpu/phases/land_regions_phase.gd")
const _OceanRegionsPhase := preload("res://addons/planet_generator/runtime/gpu/phases/ocean_regions_phase.gd")
const _AdministrativeCommonPhase := preload("res://addons/planet_generator/runtime/gpu/phases/administrative_common_phase.gd")
const _ResourcesPhase := preload("res://addons/planet_generator/runtime/gpu/phases/resources_phase.gd")
const _GasGiantPhase := preload("res://addons/planet_generator/runtime/gpu/phases/gas_giant_phase.gd")
const _FinalMapPhase := preload("res://addons/planet_generator/runtime/gpu/phases/final_map_phase.gd")

# SSBO pour comptage de pixels par composante (water classification)
var water_counter_buffer: RID = RID()

# ============================================================================
# INITIALISATION
# ============================================================================

## Constructeur de l'orchestrateur.
##
## Initialise le contexte, valide les paramètres de génération et lance la séquence de préparation :
## compilation des shaders, allocation des textures et création des sets d'uniformes.
##
## @param gpu_context: Référence vers le gestionnaire de bas niveau [PGGPUContext].
## @param res: Résolution de la simulation (ex: 2048x1024).
## @param gen_params: Dictionnaire contenant les constantes physiques (gravité, niveau de la mer, seed...).
func _init(gpu_context: PGGPUContext, res: Vector2i = Vector2i(128, 64), gen_params: Dictionary = {}) -> void:
	gpu = gpu_context
	resolution = res
	generation_params = gen_params
	
	print("[Orchestrator] 🚀 Initialisation...")
	
	# ✅ VALIDATION 1: PGGPUContext existe
	if not gpu:
		push_error("[Orchestrator] ❌ FATAL: PGGPUContext is null")
		return
	
	# ✅ VALIDATION 2: RenderingDevice est valide
	rd = gpu.rd
	if not rd:
		push_error("[Orchestrator] ❌ FATAL: RenderingDevice is null")
		push_error("  Le PGGPUContext n'a pas pu initialiser le GPU")
		return
	
	print("[Orchestrator] ✅ RenderingDevice valide")
	
	# ✅ VALIDATION 3: Tester la résolution
	if resolution.x <= 0 or resolution.y <= 0:
		push_error("[Orchestrator] ❌ FATAL: Résolution invalide: ", resolution)
		return
	
	if resolution.x > 8192 or resolution.y > 8192:
		push_warning("[Orchestrator] ⚠️ Résolution très élevée: ", resolution, " (risque VRAM)")
	
	print("[Orchestrator] ✅ Résolution: ", resolution)
	
	# 1. Créer les textures
	_init_textures()
	
	# ✅ VALIDATION 4: Vérifier que les textures sont créées
	for textures in gpu.textures.values():
		if not textures.is_valid():
			push_error("[Orchestrator] ❌ FATAL: Impossible de créer les textures GPU")
			return
	
	print("[Orchestrator] ✅ Textures créées")
	
	# 2. Compiler et créer les pipelines
	var shaders_ok = _compile_all_shaders()
	if not shaders_ok:
		push_error("[Orchestrator] ❌ FATAL: Impossible de compiler les shaders critiques")
		return
	
	print("[Orchestrator] ✅ Shaders compilés")
	
	# 3. Créer les uniform sets
	
	_init_uniform_sets()
	
	print("[Orchestrator] ✅ Orchestrator initialisé avec succès")
	print("  - Résolution: ", resolution)
	print("  - Pipelines actifs:")
	for pipeline in gpu.shaders.keys():
		if gpu.shaders[pipeline].is_valid():
			print("    • ", pipeline)
# ============================================================================
# FIX A : CHARGEMENT ROBUSTE DES SHADERS
# ============================================================================

## Compile tous les shaders de calcul nécessaires à la simulation.
##
## Charge les fichiers `.glsl` depuis le disque (res://shaders/) et les compile en bytecode SPIR-V via le [PGGPUContext].
## Initialise les variables membres `tectonic_shader`, `erosion_shader`, `atmosphere_shader`, etc.
## En cas d'erreur de compilation, arrête l'initialisation et log l'erreur.
func _compile_all_shaders() -> bool:
	"""
	Charge les shaders et crée les pipelines correspondants.
	"""
	if not rd: return false
	print("[Orchestrator] 📦 Compilation des shaders et création des pipelines...")
	
	var shaders_to_load = [
		# Shader de génération topographique de base (Étape 0)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/topographie/base_elevation.glsl", "name": "base_elevation", "critical": true},
		# Shaders d'âge de croûte (JFA + Finalisation)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/topographie/crust_age_jfa.glsl", "name": "crust_age_jfa", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/topographie/crust_age_finalize.glsl", "name": "crust_age_finalize", "critical": false},
		# Shader de cratères (planètes sans atmosphère)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/topographie/cratering.glsl", "name": "cratering", "critical": false},
		# Shaders Érosion Hydraulique (Étape 2)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/erosion/erosion_rainfall.glsl", "name": "erosion_rainfall", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/erosion/erosion_flow.glsl", "name": "erosion_flow", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/erosion/erosion_sediment.glsl", "name": "erosion_sediment", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/erosion/erosion_flux_accumulation.glsl", "name": "erosion_flux_accumulation", "critical": false},
		# Shaders Atmosphère & Climat (Étape 3)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/temperature.glsl", "name": "temperature", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/precipitation.glsl", "name": "precipitation", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/clouds.glsl", "name": "clouds", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/ice_caps.glsl", "name": "ice_caps", "critical": false},
		# Shaders Ressources & Pétrole (Étape 5)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ressources/petrole.glsl", "name": "petrole", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ressources/resources.glsl", "name": "resources", "critical": false},
		# Shaders Classification des Eaux & Rivières (Étape 2.5)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/water_fill.glsl", "name": "water_fill", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/river_sources.glsl", "name": "river_sources", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/river_classify.glsl", "name": "river_classify", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/river_type_assign.glsl", "name": "river_type_assign", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/hydrology_water_color.glsl", "name": "hydrology_water_color", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/water/disabled_hydrology_clear.glsl", "name": "disabled_hydrology_clear", "critical": false},
		# Shaders Régions Administratives (Étape 4)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/region/region_seed_placement.glsl", "name": "region_seed_placement", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/region/region_edge_cost.glsl", "name": "region_edge_cost", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/region/region_growth.glsl", "name": "region_growth", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/region/region_cleanup.glsl", "name": "region_cleanup", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/region/region_finalize.glsl", "name": "region_finalize", "critical": false},
		# Shaders Régions Océaniques (Étape 4.5)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ocean_region/ocean_region_seed_placement.glsl", "name": "ocean_region_seed_placement", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ocean_region/ocean_region_edge_cost.glsl", "name": "ocean_region_edge_cost", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ocean_region/ocean_region_growth.glsl", "name": "ocean_region_growth", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ocean_region/ocean_region_cleanup.glsl", "name": "ocean_region_cleanup", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/ocean_region/ocean_region_finalize.glsl", "name": "ocean_region_finalize", "critical": false},
		# Shaders Biomes (Étape 4.1)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/biome/biome_classify.glsl", "name": "biome_classify", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/biome/biome_smooth.glsl", "name": "biome_smooth", "critical": false},
		# Shaders Final Map (Étape 6)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/final_map.glsl", "name": "final_map", "critical": false},
		# Shader Gas Giant Final Map (Type 6 - Gazeuse)
		{"path": "res://addons/planet_generator/runtime/shaders/compute/gas_giant_final.glsl", "name": "gas_giant_final", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/gas_giant/gas_giant_velocity_init.glsl", "name": "gas_giant_velocity_init", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/gas_giant/gas_giant_dye_init.glsl", "name": "gas_giant_dye_init", "critical": false},
		{"path": "res://addons/planet_generator/runtime/shaders/compute/gas_giant/gas_giant_advect.glsl", "name": "gas_giant_advect", "critical": false},
	]
	
	var all_critical_loaded = true
	
	for s in shaders_to_load:
		var success = gpu.load_compute_shader(s["path"], s["name"])
		if not success or not gpu.shaders.has(s["name"]) or not gpu.shaders[s["name"]].is_valid():
			print("  ❌ Échec chargement shader: ", s["name"])
			if s["critical"]: all_critical_loaded = false
			continue
		
		var shader_rid = gpu.shaders[s["name"]]
		var pipeline_rid = gpu.pipelines[s["name"]]
		print("    ✅ ", s["name"], " : Shader=", shader_rid, " | Pipeline=", pipeline_rid)
	
	return all_critical_loaded

# ============================================================================
# INITIALISATION DES TEXTURES
# ============================================================================

## Alloue les textures d'état (State Maps) en mémoire vidéo.
##
## Crée les textures RGBA32F (128 bits par pixel) qui stockeront les données physiques
func _init_textures():
	"""Valide les textures d'état créées par PGGPUContext et recrée les absentes."""
	
	if not rd:
		push_error("[Orchestrator] ❌ RD is null, cannot create textures")
		return
	
	var fmt = RDTextureFormat.new()
	fmt.width = resolution.x
	fmt.height = resolution.y
	fmt.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
	fmt.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer données vides
	var size = resolution.x * resolution.y * 4 * 4  # RGBA32F = 16 bytes
	var zero_data = PackedByteArray()
	zero_data.resize(size)
	zero_data.fill(0)
	
	# PGGPUContext initialise déjà ces textures. L'ancienne version les recréait
	# ici puis remplaçait leurs RIDs dans le dictionnaire sans libérer les RIDs
	# d'origine (six textures perdues à chaque génération).
	var created_count := 0
	var reused_count := 0
	for tex_name in gpu.textures.keys():
		var existing_rid: RID = gpu.textures[tex_name]
		if existing_rid.is_valid():
			reused_count += 1
			continue

		var rid = rd.texture_create(fmt, RDTextureView.new(), [zero_data])
		if not rid.is_valid():
			push_error("[Orchestrator] ❌ Échec création texture: ", tex_name)
			continue
		gpu.textures[tex_name] = rid
		created_count += 1
	
	print("[Orchestrator] ✅ Textures d'état: ", reused_count, " réutilisées, ", created_count, " recréées")

# ============================================================================
# INITIALISATION DES UNIFORM SETS
# ============================================================================

## Affiche les identifiants (RID) des shaders compilés dans la console.
##
## Méthode de débogage pour vérifier que tous les shaders ont été correctement chargés par le RenderingDevice
## et possèdent un RID valide.
func log_all_shader_rids():
	if not gpu or not gpu.shaders:
		print("[DEBUG] gpu.shaders non disponible")
		return
	print("[DEBUG] Liste des shader RIDs dans PGGPUContext :")
	for name in gpu.shaders.keys():
		var rid = gpu.shaders[name]
		print("  Shader '", name, "' : ", rid, " (valid:", rid.is_valid(), ")")

## Crée et lie les ensembles d'uniformes (Uniform Sets) pour chaque pipeline.
##
## Configure les descripteurs qui relient les textures allouées (`geo_state_texture`) aux bindings GLSL
## (ex: `layout(set = 0, binding = 1) uniform image2D`).
## Prépare également le Buffer Uniforme Global contenant les constantes physiques.
func _init_uniform_sets():
	"""
	Initialise les uniform sets avec validation stricte des pipelines et textures.
	"""
	
	log_all_shader_rids()
	
	if not rd:
		push_error("[Orchestrator] ❌ RD is null, cannot create uniform sets")
		return
	
	print("[Orchestrator] 🔧 Création des uniform sets...")
	
	# ✅ VALIDATION PRÉALABLE: Vérifier que les textures nécessaires à l'étape 0 sont valides
	# Note: À l'étape 0 (topographie de base), les textures "geo" et "plates" sont requises
	var required_textures = [
		{"name": "geo", "rid": gpu.textures.get("geo", RID())},
		{"name": "plates", "rid": gpu.textures.get("plates", RID())},
	]
	
	for tex_info in required_textures:
		if not tex_info["rid"].is_valid():
			push_error("[Orchestrator] ❌ Texture invalide: ", tex_info["name"])
			return
	
	print("  ✅ Toutes les textures sont valides")
	
	# === BASE ELEVATION SHADER (Topographie Step 0) ===
	if gpu.shaders.has("base_elevation") and gpu.shaders["base_elevation"].is_valid():
		print("  • Création uniform set: base_elevation")
		
		# Set 0 : Textures (geo_texture + plates_texture en écriture)
		var uniforms_set0 = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["plates"]),
		]
		
		gpu.uniform_sets["base_elevation_textures"] = rd.uniform_set_create(uniforms_set0, gpu.shaders["base_elevation"], 0)
		if not gpu.uniform_sets["base_elevation_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create base_elevation textures uniform set")
		else:
			print("    ✅ base_elevation textures uniform set créé (geo + plates)")
	else:
		push_warning("[Orchestrator] ⚠️ base_elevation shader invalide, uniform set ignoré")
	
	# === CRUST AGE JFA SHADER ===
	if gpu.shaders.has("crust_age_jfa") and gpu.shaders["crust_age_jfa"].is_valid():
		print("  • Création uniform set: crust_age_jfa")
		
		# Set 0 A->B : plates + geo en lecture, crust_age -> crust_age_temp
		var uniforms_jfa_ab = [
			gpu.create_texture_uniform(0, gpu.textures["plates"]),
			gpu.create_texture_uniform(1, gpu.textures["crust_age"]),
			gpu.create_texture_uniform(2, gpu.textures["crust_age_temp"]),
			gpu.create_texture_uniform(3, gpu.textures["geo"]),
		]
		
		gpu.uniform_sets["crust_age_jfa_textures"] = rd.uniform_set_create(uniforms_jfa_ab, gpu.shaders["crust_age_jfa"], 0)
		if not gpu.uniform_sets["crust_age_jfa_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create crust_age_jfa A->B uniform set")
		else:
			print("    ✅ crust_age_jfa A->B uniform set créé")

		# Set 0 B->A : crust_age_temp -> crust_age. La passe d'initialisation
		# utilise également ce set car elle ignore l'entrée et initialise A.
		var uniforms_jfa_ba = [
			gpu.create_texture_uniform(0, gpu.textures["plates"]),
			gpu.create_texture_uniform(1, gpu.textures["crust_age_temp"]),
			gpu.create_texture_uniform(2, gpu.textures["crust_age"]),
			gpu.create_texture_uniform(3, gpu.textures["geo"]),
		]

		gpu.uniform_sets["crust_age_jfa_textures_swap"] = rd.uniform_set_create(uniforms_jfa_ba, gpu.shaders["crust_age_jfa"], 0)
		if not gpu.uniform_sets["crust_age_jfa_textures_swap"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create crust_age_jfa B->A uniform set")
		else:
			print("    ✅ crust_age_jfa B->A uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ crust_age_jfa shader invalide, uniform set ignoré")
	
	# === CRUST AGE FINALIZE SHADER ===
	if gpu.shaders.has("crust_age_finalize") and gpu.shaders["crust_age_finalize"].is_valid():
		print("  • Création uniform set: crust_age_finalize")
		
		# Set 0 : Textures (plates, crust_age, geo)
		var uniforms_finalize = [
			gpu.create_texture_uniform(0, gpu.textures["plates"]),
			gpu.create_texture_uniform(1, gpu.textures["crust_age"]),
			gpu.create_texture_uniform(2, gpu.textures["geo"]),
		]
		
		gpu.uniform_sets["crust_age_finalize_textures"] = rd.uniform_set_create(uniforms_finalize, gpu.shaders["crust_age_finalize"], 0)
		if not gpu.uniform_sets["crust_age_finalize_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create crust_age_finalize textures uniform set")
		else:
			print("    ✅ crust_age_finalize textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ crust_age_finalize shader invalide, uniform set ignoré")
	
	# === CRATERING SHADER (planètes sans atmosphère) ===
	if gpu.shaders.has("cratering") and gpu.shaders["cratering"].is_valid():
		print("  • Création uniform set: cratering")
		
		# Set 0 : Textures (geo en lecture/écriture)
		var uniforms_cratering = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
		]
		
		gpu.uniform_sets["cratering_textures"] = rd.uniform_set_create(uniforms_cratering, gpu.shaders["cratering"], 0)
		if not gpu.uniform_sets["cratering_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create cratering textures uniform set")
		else:
			print("    ✅ cratering textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ cratering shader invalide, uniform set ignoré")
	
	# === ÉTAPE 2 : ÉROSION HYDRAULIQUE ===
	# Initialiser les textures érosion avant de créer les uniform sets
	gpu.initialize_erosion_textures()
	
	# === EROSION RAINFALL SHADER ===
	if gpu.shaders.has("erosion_rainfall") and gpu.shaders["erosion_rainfall"].is_valid():
		print("  • Création uniform set: erosion_rainfall")
		
		# Set 0 : Textures (geo en lecture/écriture, climate en lecture)
		var uniforms_rainfall = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["climate"]),
		]
		
		gpu.uniform_sets["erosion_rainfall_textures"] = rd.uniform_set_create(uniforms_rainfall, gpu.shaders["erosion_rainfall"], 0)
		if not gpu.uniform_sets["erosion_rainfall_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_rainfall textures uniform set")
		else:
			print("    ✅ erosion_rainfall textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ erosion_rainfall shader invalide, uniform set ignoré")
	
	# === EROSION FLOW SHADER (avec ping-pong) ===
	if gpu.shaders.has("erosion_flow") and gpu.shaders["erosion_flow"].is_valid():
		print("  • Création uniform set: erosion_flow")
		
		# Set 0 (A->B) : geo en lecture, geo_temp en écriture, river_flux en rw
		var uniforms_flow_ab = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["geo_temp"]),
			gpu.create_texture_uniform(2, gpu.textures["river_flux"]),
		]
		
		gpu.uniform_sets["erosion_flow_textures"] = rd.uniform_set_create(uniforms_flow_ab, gpu.shaders["erosion_flow"], 0)
		if not gpu.uniform_sets["erosion_flow_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_flow textures uniform set")
		else:
			print("    ✅ erosion_flow textures uniform set créé")
		
		# Set 0 (B->A) : geo_temp en lecture, geo en écriture, river_flux en rw
		var uniforms_flow_ba = [
			gpu.create_texture_uniform(0, gpu.textures["geo_temp"]),
			gpu.create_texture_uniform(1, gpu.textures["geo"]),
			gpu.create_texture_uniform(2, gpu.textures["river_flux"]),
		]
		
		gpu.uniform_sets["erosion_flow_textures_swap"] = rd.uniform_set_create(uniforms_flow_ba, gpu.shaders["erosion_flow"], 0)
		if not gpu.uniform_sets["erosion_flow_textures_swap"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_flow swap textures uniform set")
		else:
			print("    ✅ erosion_flow swap textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ erosion_flow shader invalide, uniform set ignoré")
	
	# === EROSION SEDIMENT SHADER (avec ping-pong) ===
	if gpu.shaders.has("erosion_sediment") and gpu.shaders["erosion_sediment"].is_valid():
		print("  • Création uniform set: erosion_sediment")
		
		# Set 0 (A->B) : geo en lecture, geo_temp en écriture, river_flux en lecture
		var uniforms_sed_ab = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["geo_temp"]),
			gpu.create_texture_uniform(2, gpu.textures["river_flux"]),
		]
		
		gpu.uniform_sets["erosion_sediment_textures"] = rd.uniform_set_create(uniforms_sed_ab, gpu.shaders["erosion_sediment"], 0)
		if not gpu.uniform_sets["erosion_sediment_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_sediment textures uniform set")
		else:
			print("    ✅ erosion_sediment textures uniform set créé")
		
		# Set 0 (B->A) : geo_temp en lecture, geo en écriture, river_flux en lecture
		var uniforms_sed_ba = [
			gpu.create_texture_uniform(0, gpu.textures["geo_temp"]),
			gpu.create_texture_uniform(1, gpu.textures["geo"]),
			gpu.create_texture_uniform(2, gpu.textures["river_flux"]),
		]
		
		gpu.uniform_sets["erosion_sediment_textures_swap"] = rd.uniform_set_create(uniforms_sed_ba, gpu.shaders["erosion_sediment"], 0)
		if not gpu.uniform_sets["erosion_sediment_textures_swap"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_sediment swap textures uniform set")
		else:
			print("    ✅ erosion_sediment swap textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ erosion_sediment shader invalide, uniform set ignoré")
	
	# === EROSION FLUX ACCUMULATION SHADER (avec ping-pong sur flux) ===
	if gpu.shaders.has("erosion_flux_accumulation") and gpu.shaders["erosion_flux_accumulation"].is_valid():
		print("  • Création uniform set: erosion_flux_accumulation")
		
		# Set 0 (A->B) : geo en lecture, river_flux en lecture, flux_temp en écriture
		var uniforms_acc_ab = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["river_flux"]),
			gpu.create_texture_uniform(2, gpu.textures["flux_temp"]),
		]
		
		gpu.uniform_sets["erosion_flux_accumulation_textures"] = rd.uniform_set_create(uniforms_acc_ab, gpu.shaders["erosion_flux_accumulation"], 0)
		if not gpu.uniform_sets["erosion_flux_accumulation_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_flux_accumulation textures uniform set")
		else:
			print("    ✅ erosion_flux_accumulation textures uniform set créé")
		
		# Set 0 (B->A) : geo en lecture, flux_temp en lecture, river_flux en écriture
		var uniforms_acc_ba = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["flux_temp"]),
			gpu.create_texture_uniform(2, gpu.textures["river_flux"]),
		]
		
		gpu.uniform_sets["erosion_flux_accumulation_textures_swap"] = rd.uniform_set_create(uniforms_acc_ba, gpu.shaders["erosion_flux_accumulation"], 0)
		if not gpu.uniform_sets["erosion_flux_accumulation_textures_swap"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create erosion_flux_accumulation swap textures uniform set")
		else:
			print("    ✅ erosion_flux_accumulation swap textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ erosion_flux_accumulation shader invalide, uniform set ignoré")
	
	# === ÉTAPE 3 : ATMOSPHÈRE & CLIMAT ===
	# Initialiser les textures climat avant de créer les uniform sets
	gpu.initialize_climate_textures()
	
	# === TEMPERATURE SHADER ===
	if gpu.shaders.has("temperature") and gpu.shaders["temperature"].is_valid():
		print("  • Création uniform set: temperature")
		
		# Set 0 : Textures (geo en lecture, climate en écriture, temperature_colored en écriture)
		var uniforms_temperature = [
			gpu.create_texture_uniform(0, gpu.textures["geo"]),
			gpu.create_texture_uniform(1, gpu.textures["climate"]),
			gpu.create_texture_uniform(2, gpu.textures["temperature_colored"]),
		]
		
		gpu.uniform_sets["temperature_textures"] = rd.uniform_set_create(uniforms_temperature, gpu.shaders["temperature"], 0)
		if not gpu.uniform_sets["temperature_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create temperature textures uniform set")
		else:
			print("    ✅ temperature textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ temperature shader invalide, uniform set ignoré")
	
	# === PRECIPITATION SHADER ===
	if gpu.shaders.has("precipitation") and gpu.shaders["precipitation"].is_valid():
		print("  • Création uniform set: precipitation")
		
		# Set 0 : Textures (climate en lecture/écriture, precipitation_colored en écriture, geo en lecture pour effet orographique)
		var uniforms_precipitation = [
			gpu.create_texture_uniform(0, gpu.textures["climate"]),
			gpu.create_texture_uniform(1, gpu.textures["precipitation_colored"]),
			gpu.create_texture_uniform(2, gpu.textures["geo"]),  # Ajouté pour effet orographique
		]
		
		gpu.uniform_sets["precipitation_textures"] = rd.uniform_set_create(uniforms_precipitation, gpu.shaders["precipitation"], 0)
		if not gpu.uniform_sets["precipitation_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create precipitation textures uniform set")
		else:
			print("    ✅ precipitation textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ precipitation shader invalide, uniform set ignoré")
	
	# === CLOUDS SHADER ===
	if gpu.shaders.has("clouds") and gpu.shaders["clouds"].is_valid():
		print("  • Création uniform set: clouds")
		
		# Set 0 : Texture clouds en écriture
		var uniforms_clouds = [
			gpu.create_texture_uniform(0, gpu.textures["clouds"]),
		]
		
		gpu.uniform_sets["clouds_textures"] = rd.uniform_set_create(uniforms_clouds, gpu.shaders["clouds"], 0)
		if not gpu.uniform_sets["clouds_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create clouds textures uniform set")
		else:
			print("    ✅ clouds textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ clouds shader invalide, uniform set ignoré")
	
	# === ICE CAPS SHADER ===
	# NOTE: L'uniform set ice_caps est créé de façon lazy dans _dispatch_ice_caps()
	# car il dépend de water_colored qui n'est initialisé que pendant run_water_phase().
	if gpu.shaders.has("ice_caps") and gpu.shaders["ice_caps"].is_valid():
		print("  • ice_caps: uniform set sera créé lors du dispatch (dépendant de water_colored)")
	else:
		push_warning("[Orchestrator] ⚠️ ice_caps shader invalide, uniform set ignoré")
	
	# === ÉTAPE 5 : RESSOURCES & PÉTROLE ===
	# Initialiser les textures ressources avant de créer les uniform sets
	gpu.initialize_resources_textures()
	
	# === PETROLE SHADER ===
	if gpu.shaders.has("petrole") and gpu.shaders["petrole"].is_valid():
		print("  • Création uniform set: petrole")
		
		# Set 0 : Textures (geo en lecture via sampler, petrole en écriture)
		# Binding 0: geo_texture (texture2D)
		# Binding 1: geo_sampler
		# Binding 2: petrole_texture (writeonly image2D)
		var geo_tex_uniform = RDUniform.new()
		geo_tex_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_TEXTURE
		geo_tex_uniform.binding = 0
		geo_tex_uniform.add_id(gpu.textures["geo"])
		
		var geo_sampler_uniform = RDUniform.new()
		geo_sampler_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER
		geo_sampler_uniform.binding = 1
		geo_sampler_uniform.add_id(_get_or_create_linear_sampler())
		
		var petrole_tex_uniform = gpu.create_texture_uniform(2, gpu.textures["petrole"])
		
		var uniforms_petrole = [geo_tex_uniform, geo_sampler_uniform, petrole_tex_uniform]
		
		gpu.uniform_sets["petrole_textures"] = rd.uniform_set_create(uniforms_petrole, gpu.shaders["petrole"], 0)
		if not gpu.uniform_sets["petrole_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create petrole textures uniform set")
		else:
			print("    ✅ petrole textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ petrole shader invalide, uniform set ignoré")
	
	# === RESOURCES SHADER ===
	if gpu.shaders.has("resources") and gpu.shaders["resources"].is_valid():
		print("  • Création uniform set: resources")
		
		# Set 0 : Textures (geo en lecture via sampler, resources en écriture)
		var geo_tex_uniform = RDUniform.new()
		geo_tex_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_TEXTURE
		geo_tex_uniform.binding = 0
		geo_tex_uniform.add_id(gpu.textures["geo"])
		
		var geo_sampler_uniform = RDUniform.new()
		geo_sampler_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER
		geo_sampler_uniform.binding = 1
		geo_sampler_uniform.add_id(_get_or_create_linear_sampler())
		
		var resources_tex_uniform = gpu.create_texture_uniform(2, gpu.textures["resources"])
		
		var uniforms_resources = [geo_tex_uniform, geo_sampler_uniform, resources_tex_uniform]
		
		gpu.uniform_sets["resources_textures"] = rd.uniform_set_create(uniforms_resources, gpu.shaders["resources"], 0)
		if not gpu.uniform_sets["resources_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create resources textures uniform set")
		else:
			print("    ✅ resources textures uniform set créé")
	else:
		push_warning("[Orchestrator] ⚠️ resources shader invalide, uniform set ignoré")
	
	# Note: Les uniform sets pour les shaders water (étape 2.5) ne sont PAS créés ici
	# car ils nécessitent un ping-pong dynamique qui est géré dans les dispatch functions
	
	print("[Orchestrator] ✅ Uniform Sets initialization complete")

# ============================================================================

## Lance la séquence complète de simulation planétaire.
##
## Exécute les étapes dans l'ordre chronologique géologique :
## 1. Initialisation du terrain (Tectonique/Bruit de base).
## 2. Orogenèse (Formation des montagnes).
## 3. Érosion hydraulique (Cycle de l'eau et transport de sédiments).
## 4. Simulation atmosphérique (optionnelle à ce stade).
## 5. Génération des régions politiques/Voronoi.
##
## Émet des signaux de progression pour mettre à jour l'UI.
func run_simulation() -> void:
	"""
	Exécute la simulation complète en respectant la résolution de l'instance.
	"""
	
	if not rd:
		push_error("[Orchestrator] ❌ RD is null, cannot run simulation")
		return
	
	print("\n" + "=".repeat(60))
	print("[Orchestrator] 🌍 DÉMARRAGE SIMULATION COMPLÈTE")
	print("=".repeat(60))
	print("  Seed: ", generation_params.get("seed", 0))
	print("  Température: ", generation_params.get("avg_temperature", 15.0), "°C")
	
	var w = resolution.x
	var h = resolution.y
	last_phase_timings_ms.clear()
	last_performance_report.clear()
	_clear_administrative_water_mask_cache()
	was_cancelled = false
	_cancel_reason = ""
	_phase_counter = 0
	_phase_total = 1 if int(generation_params.get("planet_type", 0)) == PGPlanetData.TYPE_GAZEUZE else 13
	var simulation_started_usec = Time.get_ticks_usec()
	
	print("  Résolution de la simulation : ", w, "x", h)
	
	var _rids_to_free: Array[RID] = []

	# === TYPE 6 (GAZEUSE) : Pipeline simplifié ===
	# Les planètes gazeuses n'ont pas de surface solide.
	# Leur météorologie visible est générée directement par le pipeline
	# gazeux : aucune carte de température/précipitation terrestre n'est créée.
	var atmosphere_type = int(generation_params.get("planet_type", 0))
	if atmosphere_type == PGPlanetData.TYPE_GAZEUZE:
		print("[Orchestrator] 🪐 Planète gazeuse détectée - pipeline simplifié")
		
		# Carte finale gazeuse (pipeline multi-passes, écoulement fluide par advection)
		if not _run_timed_phase("gas_giant", run_gas_giant_phase.bind(generation_params, w, h)):
			return
		gpu.sync_for_cpu("simulation_complete")
		_record_total_simulation_time(simulation_started_usec)
		var gas_release := gpu.prepare_for_export(true)
		_build_performance_report(simulation_started_usec, gas_release)
		_print_phase_timing_summary()
		
		print("=".repeat(60))
		print("[Orchestrator] ✅ SIMULATION GAZEUSE TERMINÉE")
		print("=".repeat(60) + "\n")
		return

	# === ÉTAPE 0 : GÉNÉRATION TOPOGRAPHIQUE DE BASE ===
	if not _run_timed_phase("base_elevation", run_base_elevation_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 0.5 : ÂGE DE CROÛTE OCÉANIQUE (JFA) ===
	if not _run_timed_phase("crust_age", run_crust_age_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 0.6 : CRATÈRES D'IMPACT (planètes sans atmosphère) ===
	if not _run_timed_phase("cratering", run_cratering_phase.bind(generation_params, w, h)):
		return
	_retire_large_monolithic_textures(
		["crust_age", "crust_age_temp"], "after_cratering"
	)

	# === ÉTAPE 1.5 : CLIMAT PRÉLIMINAIRE POUR L'ÉROSION ===
	# L'érosion lit climate.G pour la pluie et climate.R pour le gel/évaporation.
	# Ces canaux doivent être valides avant la première itération hydraulique.
	if not _run_timed_phase("pre_erosion_climate", run_pre_erosion_climate_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 2 : ÉROSION HYDRAULIQUE ===
	if not _run_timed_phase("erosion", run_erosion_phase.bind(generation_params, w, h)):
		return
	_retire_large_monolithic_textures(
		["geo_temp", "flux_temp"], "after_erosion"
	)
	
	# === ÉTAPE 3 : ATMOSPHÈRE & CLIMAT ===
	# IMPORTANT: Doit être exécuté AVANT la classification des eaux
	# car les rivières dépendent des précipitations (climate texture canal G)
	if not _run_timed_phase("final_climate", run_atmosphere_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 2.5 : CLASSIFICATION DES EAUX & RIVIÈRES ===
	if not _run_timed_phase("water", run_water_phase.bind(generation_params, w, h)):
		return
	# Legacy JFA/source textures are no longer allocated by the exact hydrology
	# path, so there is nothing temporary to retire here.
	
	# === ÉTAPE 3.5 : BANQUISE (après eau pour vérifier water_colored) ===
	if not _run_timed_phase("ice_caps", run_ice_caps_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 4.1 : BIOMES ===
	if not _run_timed_phase("biomes", run_biome_phase.bind(generation_params, w, h)):
		return
	_retire_large_monolithic_textures(
		["biome_id_temp", "biome_colored_temp"], "after_biomes"
	)
	
	# === ÉTAPE 4 : RÉGIONS ADMINISTRATIVES ===
	if not _run_timed_phase("land_regions", run_region_phase.bind(generation_params, w, h)):
		return
	_retire_large_monolithic_textures(
		["region_map_temp", "region_cost", "region_cost_temp"],
		"after_land_regions"
	)
	
	# === ÉTAPE 4.5 : RÉGIONS OCÉANIQUES ===
	if not _run_timed_phase("ocean_regions", run_ocean_region_phase.bind(generation_params, w, h)):
		return
	_retire_large_monolithic_textures(
		[
			"ocean_region_map_temp",
			"ocean_region_cost",
			"ocean_region_cost_temp",
			"administrative_edge_cost",
		],
		"after_ocean_regions"
	)
	
	# === ÉTAPE 5 : RESSOURCES & PÉTROLE ===
	if not _run_timed_phase("resources", run_resources_phase.bind(generation_params, w, h)):
		return
	
	# === ÉTAPE 6 : FINAL MAP (COMBINAISON) ===
	if not _run_timed_phase("final_map", run_final_map_phase.bind(generation_params, w, h)):
		return
	# All previous dispatches are ordered on one controlled local-device queue.
	# This is the final simulation dependency before CPU export.
	gpu.sync_for_cpu("simulation_complete")
	_record_total_simulation_time(simulation_started_usec)
	var lifecycle_release := gpu.prepare_for_export(false)
	_build_performance_report(simulation_started_usec, lifecycle_release)
	_print_phase_timing_summary()
	
	print("[Orchestrator] 🧹 Nettoyage de ", _rids_to_free.size(), " ressources temporaires...")
	if rd:
		for rid in _rids_to_free:
			if rid.is_valid():
				gpu.release_rid(rid)
	else:
		push_warning("[Orchestrator] RD is null, skipping temp cleanup")
	_rids_to_free.clear()
	
	print("=".repeat(60))
	print("[Orchestrator] ✅ SIMULATION TERMINÉE (Clean)")
	print("=".repeat(60) + "\n")

## Exécute une phase et conserve sa durée pour les benchmarks déterministes.
func _retire_large_monolithic_textures(texture_names: Array[String], reason: String) -> void:
	if not bool(generation_params.get("large_monolithic_lifecycle", false)):
		return
	var retired_bytes := gpu.retire_textures(
		texture_names, true, "large_monolithic:%s" % reason
	)
	if retired_bytes > 0:
		print(
			"[Orchestrator] VRAM lifecycle release ",
			reason,
			": ",
			"%.1f MiB" % (float(retired_bytes) / 1024.0 / 1024.0)
		)


func _run_timed_phase(phase_name: String, phase_callable: Callable) -> bool:
	_poll_external_cancel()
	if was_cancelled:
		return false
	_phase_counter += 1
	emit_signal("phase_started", phase_name, _phase_counter, _phase_total)
	var started_usec = Time.get_ticks_usec()
	gpu.begin_phase_timing(phase_name)
	phase_callable.call()
	gpu.end_phase_timing()
	_poll_external_cancel()
	var elapsed_ms = float(Time.get_ticks_usec() - started_usec) / 1000.0
	last_phase_timings_ms[phase_name] = elapsed_ms
	PGLog.debug("%s : %.2f ms CPU (enfilement + calculs CPU)" % [phase_name, elapsed_ms], "Timing")
	gpu._sample_memory_peaks()
	emit_signal("phase_finished", phase_name, _phase_counter, _phase_total, elapsed_ms)
	# M8 deterministic release-test checkpoint. Normal generations never set this
	# parameter. Cancellation is requested only after a phase has completed, so
	# no compute dispatch is interrupted while it is in flight.
	if str(generation_params.get("release_test_cancel_after_phase", "")) == phase_name:
		request_cancel("release_test_after:%s" % phase_name)
	return not was_cancelled

func request_cancel(reason: String = "user") -> void:
	# Monolithic compute dispatches cannot be interrupted halfway safely. The
	# request is honored at the next phase boundary, which keeps the shared RD
	# in a valid state.
	was_cancelled = true
	_cancel_reason = reason
	print("[Orchestrator] Cancellation requested: ", reason)

func _poll_external_cancel() -> void:
	if was_cancelled or not cancellation_probe.is_valid():
		return
	var request = cancellation_probe.call()
	if request is Dictionary and bool(request.get("cancelled", false)):
		request_cancel(str(request.get("reason", "user")))

func cancellation_reason() -> String:
	return _cancel_reason

func _record_total_simulation_time(started_usec: int) -> void:
	last_phase_timings_ms["total_simulation"] = float(Time.get_ticks_usec() - started_usec) / 1000.0

func _print_phase_timing_summary() -> void:
	if not PGLog.is_enabled(PGLog.Level.INFO):
		return
	var gpu_timing: Dictionary = last_performance_report.get("gpu_timing", {})
	var gpu_phases: Dictionary = gpu_timing.get("phases_ms", {})
	var partial: Array = gpu_timing.get("partial_phases", [])
	PGLog.info("--- Temps par phase : GPU (horodatages) | CPU (enfilement + calculs CPU) ---", "Timing")
	for phase_name in last_phase_timings_ms:
		if phase_name == "total_simulation":
			continue
		var gpu_text := "n/d"
		if gpu_phases.has(phase_name):
			gpu_text = "%.2f ms%s" % [float(gpu_phases[phase_name]), " (partiel)" if partial.has(phase_name) else ""]
		PGLog.info("%s : GPU %s | CPU %.2f ms" % [
			phase_name, gpu_text, float(last_phase_timings_ms[phase_name])
		], "Timing")
	if not last_performance_report.is_empty():
		PGLog.info("total : GPU %.2f ms | mur %.2f ms | sync/readback %.2f/%.2f ms" % [
			float(gpu_timing.get("total_ms", 0.0)),
			float(last_performance_report.get("gpu_simulation_wall_ms", 0.0)),
			float(last_performance_report.get("sync_time_ms", 0.0)),
			float(last_performance_report.get("readback_time_ms", 0.0)),
		], "Timing")

func _build_performance_report(started_usec: int, lifecycle_release: Dictionary) -> void:
	var gpu_metrics := gpu.get_metrics_snapshot()
	last_performance_report = gpu_metrics.duplicate(true)
	last_performance_report["gpu_simulation_wall_ms"] = (
		float(Time.get_ticks_usec() - started_usec) / 1000.0
	)
	# Temps GPU réels par phase (horodatages GPU). Les temps CPU ci-dessous ne
	# mesurent que l'enfilement des commandes et les calculs CPU des phases.
	var gpu_timing := gpu.get_gpu_timing_report()
	last_performance_report["gpu_timing"] = gpu_timing
	last_performance_report["gpu_phase_ms"] = gpu_timing.get("phases_ms", {}).duplicate(true)
	last_performance_report["phase_enqueue_and_cpu_ms"] = last_phase_timings_ms.duplicate(true)
	last_performance_report["pipeline_cache"] = PGGPUContext.get_pipeline_cache_stats()
	last_performance_report["texture_lifecycle"] = gpu.get_texture_lifecycle()
	last_performance_report["lifecycle_release"] = lifecycle_release.duplicate(true)
	last_performance_report["cancelled"] = was_cancelled
	last_performance_report["cancel_reason"] = _cancel_reason


# ============================================================================
# PHASES (une par fichier sous runtime/gpu/phases/)
# ============================================================================

func run_base_elevation_phase(params: Dictionary, w: int, h: int) -> void:
	_BaseElevationPhase.new(self).run(params, w, h)

func run_crust_age_phase(params: Dictionary, w: int, h: int) -> void:
	_CrustAgePhase.new(self).run(params, w, h)

func run_cratering_phase(params: Dictionary, w: int, h: int) -> void:
	_CrateringPhase.new(self).run(params, w, h)

func run_pre_erosion_climate_phase(params: Dictionary, w: int, h: int) -> void:
	_PreErosionClimatePhase.new(self).run(params, w, h)

func run_erosion_phase(params: Dictionary, w: int, h: int) -> void:
	_ErosionPhase.new(self).run(params, w, h)

func run_atmosphere_phase(params: Dictionary, w: int, h: int) -> void:
	_AtmospherePhase.new(self).run(params, w, h)

func run_water_phase(params: Dictionary, w: int, h: int) -> void:
	_WaterPhase.new(self).run(params, w, h)

func run_ice_caps_phase(params: Dictionary, w: int, h: int) -> void:
	_IceCapsPhase.new(self).run(params, w, h)

func run_biome_phase(params: Dictionary, w: int, h: int) -> void:
	_BiomesPhase.new(self).run(params, w, h)

func run_region_phase(params: Dictionary, w: int, h: int) -> void:
	_LandRegionsPhase.new(self).run(params, w, h)

func run_ocean_region_phase(params: Dictionary, w: int, h: int) -> void:
	_OceanRegionsPhase.new(self).run(params, w, h)

func run_resources_phase(params: Dictionary, w: int, h: int) -> void:
	_ResourcesPhase.new(self).run(params, w, h)

func run_gas_giant_phase(params: Dictionary, w: int, h: int) -> void:
	_GasGiantPhase.new(self).run(params, w, h)

func run_final_map_phase(params: Dictionary, w: int, h: int) -> void:
	_FinalMapPhase.new(self).run(params, w, h)

## Point d'entrée conservé pour les tests de régression existants.
func _run_water_to_color_phase(_params: Dictionary, _w: int, _h: int) -> void:
	_FinalMapPhase.new(self)._run_water_to_color_phase(_params, _w, _h)

## Point d'entrée conservé pour les tests de régression existants.
func _run_final_map_shader(params: Dictionary, w: int, h: int) -> void:
	_FinalMapPhase.new(self)._run_final_map_shader(params, w, h)

# ============================================================================
# SAMPLER HELPER
# ============================================================================

var _linear_sampler: RID = RID()

## Crée ou récupère un sampler linéaire pour lecture de textures
func _get_or_create_linear_sampler() -> RID:
	if _linear_sampler.is_valid():
		return _linear_sampler
	
	var sampler_state := RDSamplerState.new()
	sampler_state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler_state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler_state.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler_state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
	sampler_state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	sampler_state.repeat_w = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	
	_linear_sampler = rd.sampler_create(sampler_state)
	return _linear_sampler


# ============================================================================
# MASQUE D'EAU PARTAGÉ (régions terrestres et océaniques)
# ============================================================================

func _clear_administrative_water_mask_cache() -> void:
	_administrative_water_mask = PackedByteArray()
	_administrative_water_mask_size = Vector2i.ZERO
	_administrative_water_cells = -1
	_administrative_water_mask_cache_hits = 0


func _water_mask_for_administration(w: int, h: int) -> PackedByteArray:
	var expected_size := w * h
	if (
		_administrative_water_mask_size == Vector2i(w, h)
		and _administrative_water_mask.size() == expected_size
	):
		_administrative_water_mask_cache_hits += 1
		return _administrative_water_mask
	var water_mask_data := gpu.readback_texture_raw("water_mask")
	if water_mask_data.size() == expected_size:
		_administrative_water_mask = water_mask_data
		_administrative_water_mask_size = Vector2i(w, h)
		_administrative_water_cells = -1
	return water_mask_data


# ============================================================================
# EXPORT
# ============================================================================

## Exporte la carte d'élévation brute (GeoTexture) en Image
## Retourne les données float brutes pour traitement ultérieur
func export_geo_texture_to_image() -> Image:
	if not rd or not gpu.textures.has("geo") or not gpu.textures["geo"].is_valid():
		push_error("[Orchestrator] ❌ Cannot export geo texture - invalid RID")
		return null
	
	var byte_data = gpu.readback_texture_raw("geo")
	return Image.create_from_data(resolution.x, resolution.y, false, Image.FORMAT_RGBAF, byte_data)

## Exporte toutes les cartes générées via PGPlanetExporter
## 
## @param output_dir: Dossier de sortie pour les fichiers PNG
## @return Dictionary: Chemins des fichiers exportés
func export_all_maps(output_dir: String) -> Dictionary:
	print("[Orchestrator] 📤 Exporting all maps to: ", output_dir)
	
	var exporter = PGPlanetExporter.new()
	exporter.cancellation_probe = cancellation_probe
	var exported := exporter.export_maps(gpu, output_dir, generation_params)
	last_performance_report["export"] = exporter.last_metrics.duplicate(true)
	last_performance_report["total_generation_and_export_ms"] = (
		float(last_performance_report.get("gpu_simulation_wall_ms", 0.0))
		+ float(exporter.last_metrics.get("total_export_ms", 0.0))
	)
	return exported

## Example d'exportation de carte
func export_example_to_image() -> Image:
	var byte_data = gpu.readback_texture_raw("example")
	return Image.create_from_data(resolution.x, resolution.y, false, Image.FORMAT_RGBAF, byte_data)


# ============================================================================
# HELPERS METHODS
# ============================================================================

func _free_rid_array(rids: Array[RID]) -> void:
	for rid in rids:
		if rid.is_valid():
			gpu.release_rid(rid)

## Libère toutes les ressources GPU allouées par l'orchestrateur.
##
## Détruit manuellement les RIDs des textures, pipelines, shaders et uniform sets
## via [method RenderingDevice.free_rid] pour éviter les fuites de VRAM.
func cleanup() -> void:
	"""Nettoyage manuel - appeler avant de détruire l'orchestrateur"""
	if _cleaned_up:
		return
	_cleaned_up = true
	_clear_administrative_water_mask_cache()

	if not rd:
		gpu = null
		return
	
	print("[Orchestrator] 🧹 Nettoyage des ressources persistantes...")

	# S'assurer qu'aucune commande n'utilise encore les ressources que nous
	# allons libérer. C'est indispensable avant de remplacer un device local.
	gpu.sync_for_cpu("orchestrator_cleanup")

	if _linear_sampler.is_valid():
		gpu.release_rid(_linear_sampler)
		_linear_sampler = RID()

	if water_counter_buffer.is_valid():
		gpu.release_rid(water_counter_buffer)
		water_counter_buffer = RID()

	# Les orchestrator-owned resources are gone; the context can now release
	# descriptor sets, pipelines, shaders and remaining textures.
	if gpu:
		gpu.cleanup()

	# Relâcher les références propres à cet orchestrateur. PGGPUContext conserve
	# un device partagé pour éviter les create/destroy Vulkan successifs.
	gpu = null
	rd = null
	
	print("[Orchestrator] ✅ Ressources libérées")

## Copie une texture vers une autre (pour résoudre les problèmes de ping-pong)
func _copy_texture(src: RID, dst: RID, width: int, height: int) -> void:
	"""Copie src vers dst en utilisant texture_copy"""
	if not rd or not src.is_valid() or not dst.is_valid():
		push_error("[Orchestrator] ❌ Cannot copy texture: invalid RID or RD")
		return
	
	rd.texture_copy(src, dst, Vector3(0, 0, 0), Vector3(0, 0, 0), Vector3(width, height, 1), 0, 0, 0, 0)
	gpu.submit_gpu_work()

# ============================================================================
# PHYSICS HELPERS
# ============================================================================

## Calcule la gravité de surface basée sur les paramètres physiques.
##
## Utilise la formule : g ~ Densité * Rayon (approximation pour une planète sphérique homogène).
## Cette valeur est passée aux shaders pour influencer la vitesse d'écoulement de l'eau.
##
## @return float: La gravité en m/s² (ou unités sim).
func compute_gravity(radius: float, density: float) -> float:
	const G = 6.67430e-11 # constante gravitationnelle en m^3·kg^-1·s^-2
	# Les paramètres de l'interface sont en kilomètres et g/cm³. Convertir en
	# unités SI avant d'appliquer g = 4/3 * PI * G * rho * R.
	var radius_m = max(radius, 0.0) * 1000.0
	var density_kg_m3 = max(density, 0.0) * 1000.0
	return (4.0 / 3.0) * PI * G * density_kg_m3 * radius_m
