extends RefCounted
class_name PGGPUContext

# Conserver un seul device Vulkan local pour toute l'application. Certains
# pilotes imposent une limite pratique au nombre de créations/destructions
# successives, même quand tous les RIDs ont été correctement libérés.
static var _shared_rd: RenderingDevice = null
static var _shared_rd_validated: bool = false

# Cache persistant des shaders compilés et de leurs pipelines, indexé par
# chemin GLSL. Il vit aussi longtemps que le device partagé : la deuxième
# génération d'un batch (ou d'un projet hôte de l'add-on) ne recompile plus
# aucun shader. Les RIDs sont libérés explicitement par
# release_persistent_resources() ou shutdown_shared_device().
static var pipeline_cache_enabled: bool = true
static var _pipeline_cache: Dictionary = {}
static var _pipeline_cache_rid_ids: Dictionary = {}
static var _pipeline_cache_stats: Dictionary = {"hits": 0, "misses": 0, "invalidations": 0}
# Identifiant unique de contexte, utilisé pour préfixer les horodatages GPU :
# un horodatage resté dans la trame d'un contexte précédent (device partagé)
# ne doit pas être attribué au contexte courant.
static var _context_serial: int = 0

const LOG_TAG := "PGGPUContext"
# Marge laissée sous debug/settings/profiler/max_timestamp_query_elements.
const _TIMESTAMP_RESERVE := 4

# === CONSTANTES DE CONFIGURATION ===
const FORMAT_STATE = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
const FORMAT_RGBA8 = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
const FORMAT_RGBA8UI = RenderingDevice.DATA_FORMAT_R8G8B8A8_UINT
const FORMAT_R32F = RenderingDevice.DATA_FORMAT_R32_SFLOAT
const FORMAT_R32UI = RenderingDevice.DATA_FORMAT_R32_UINT
const FORMAT_RGBA16F = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
const FORMAT_RG32I = RenderingDevice.DATA_FORMAT_R32G32_SINT

# Milestone 3 lifecycle contract. Textures are grouped by their last kind of
# consumer so temporary simulation state can be discarded before CPU export.
const TEXTURE_LIFECYCLE := {
	"permanent": ["geo"],
	"next_phase": [
		"climate", "climate_physics", "plates", "river_flux", "water_mask", "region_map",
		"ocean_region_map", "biome_id", "river_biome_id", "ocean_reachable",
	],
	"temporary": [
		"crust_age", "crust_age_temp", "geo_temp", "flux_temp",
		"flow_direction",
		"region_map_temp", "region_cost",
		"region_cost_temp", "ocean_region_map_temp", "ocean_region_cost",
		"ocean_region_cost_temp", "administrative_edge_cost", "biome_id_temp", "biome_habitat",
		"gas_velocity", "gas_dye_a", "gas_dye_b",
		"climate_coarse_geo", "climate_coarse_wind", "climate_coarse_state_a", "climate_coarse_state_b",
	],
	"export_only": [
		"temperature_colored", "precipitation_colored", "clouds", "ice_caps",
		"petrole", "resources", "resources_multi", "region_colored", "ocean_region_colored",
		"biome_colored", "final_map", "water_colored",
	],
	"debug_only": [],
}

const TERRESTRIAL_EXPORT_TEXTURES := [
	# `climate` must survive prepare_for_export(): the addon runtime-data writer
	# persists its authoritative R=temperature and G=precipitation channels after
	# the presentation maps have been exported. Dropping it here caused addon.6
	# to omit temperature_c/precipitation from runtime_data_manifest.json.
	"geo", "climate", "climate_physics", "plates", "river_flux", "flow_direction", "water_mask", "region_map",
	# Milestone 6 reads the authoritative biome IDs to render palette-driven
	# cartography after prepare_for_export(). Keeping only biome_colored made the
	# cartographic exporter silently skip every terrestrial planet.
	"biome_id", "ocean_region_map", "river_biome_id", "ocean_reachable",
	"temperature_colored", "precipitation_colored", "clouds", "ice_caps",
	"petrole", "resources", "resources_multi", "region_colored", "ocean_region_colored",
	"biome_colored", "final_map", "water_colored",
]
const GAS_EXPORT_TEXTURES := ["final_map"]

# IDs des textures GPU utilisées dans la pipeline
# geo : GeoTexture (RGBA32F) - R=height, G=bedrock, B=sediment, A=water_height
# climate : ClimateTexture (RGBA32F) - R=température annuelle (°C), G=indice
#   d'humidité P/(P+1000 mm), B/A=vent de surface (m/s, repère image +x est, +y sud)
# climate_physics : (RGBA32F, lot L10) - R=précipitation (mm/an), G=demi-amplitude
#   saisonnière (°C), B=eau précipitable (mm), A=ascendance de grande échelle (cm/s)
# plates : PlateTexture (RGBA32F) - R=plate_id, G=velocity_x, B=velocity_y, A=convergence_type
# crust_age : CrustAgeTexture (RGBA32F) - R=distance_km, G=age_ma, B=subsidence, A=valid
# crust_age_temp : Buffer ping-pong du Jump Flooding. Une seconde texture est
# obligatoire : lire et écrire la même image pendant une passe JFA rend le
# résultat dépendant de l'ordre d'exécution des workgroups GPU.
static var TextureID : Array[String] = ["geo", "climate", "plates", "crust_age", "crust_age_temp"]

# Textures Étape 2 - Érosion Hydraulique
# geo_temp : Buffer ping-pong pour GeoTexture pendant l'érosion (RGBA32F)
# river_flux : Carte de flux pour détection des rivières (R32F)
# flux_temp : Buffer ping-pong pour flux_accumulation (R32F)
static var TextureID_Erosion : Array[String] = ["geo_temp", "river_flux", "flux_temp"]

# Textures Étape 3 - Atmosphère & Climat
# temperature_colored : (RGBA8) - couleur température pour export direct
# precipitation_colored : (RGBA8) - couleur précipitation pour export direct
# clouds : (RGBA8) - nuages en alpha droit (RGB=blanc, A=opacité, ciel transparent)
# ice_caps : (RGBA8) - banquise maritime uniquement (alpha=concentration)
static var TextureID_Climat : Array[String] = ["temperature_colored", "precipitation_colored", "clouds", "ice_caps"]

# Textures Étape 5 - Ressources & Pétrole
# petrole : (RGBA8) - carte de pétrole (noir/transparent)
# resources : (RGBA8UI) - R=resource_id, G=intensity, B=cluster_id, A=presence
# resources_multi : (RGBA16UI) - jusqu'à 4 ressources par cellule triées par
#   teneur, chaque canal = (resource_id << 8) | teneur, 0 = vide
static var TextureID_Resources : Array[String] = ["petrole", "resources", "resources_multi"]

# Textures Étape 2.5 - Classification des Eaux & Rivières
# water_mask : (R8) - Type d'eau : 0=terre, 1=eau salée, 2=eau douce
# river_flux : (R32F) - Intensité du flux des rivières
# flow_direction : (R8UI) - Direction d'écoulement D8 (0-7, 255=puits)
# ocean_reachable : (R8UI) - Connectivité à l'océan (0=non, 1=oui)
static var TextureID_Water : Array[String] = ["water_mask", "river_flux", "river_biome_id", "flow_direction", "ocean_reachable"]

# Textures Étape 4 - Régions administratives
# region_map : (R32UI) - ID de région par pixel (0xFFFFFFFF = non assigné)
# region_cost : (R32F) - Coût accumulé depuis le seed (pour Dijkstra)
# region_cost_temp : (R32F) - Buffer ping-pong pour propagation
# region_colored : (RGBA8) - Couleur finale des régions pour export
static var TextureID_Region : Array[String] = ["region_map", "region_cost", "region_cost_temp", "region_colored"]

# Textures Étape 4.1 - Biomes
# biome_id : (R32UI) - ID du biome par pixel
# biome_id_temp : (R32UI) - Buffer ping-pong de la concurrence entre biomes
# biome_colored : (RGBA8) - Couleur finale du biome pour export/final_map
# biome_habitat : (RGBA16F) - Habitat de la cellule (°C, indice d'humidité, milieux)
static var TextureID_Biome : Array[String] = ["biome_id", "biome_id_temp", "biome_colored", "biome_habitat"]

# Textures Étape 6 - Final Map & Water Colored
# final_map : (RGBA8) - Carte finale combinée (biome + rivières + relief + cryosphère)
# water_colored : (RGBA8) - Carte colorée des eaux (eau salée/douce)
static var TextureID_Final : Array[String] = ["final_map", "water_colored"]

# === MEMBRES ===
var rd: RenderingDevice
var textures: Dictionary = {}
var shaders: Dictionary = {}
var pipelines: Dictionary = {}
var uniform_sets: Dictionary = {}
var resolution: Vector2i
var _cleaned_up: bool = false
var _gpu_commands_pending: bool = false
var _gpu_work_in_flight: bool = false
var _deferred_free_rids: Array[RID] = []
var _texture_byte_size_cache: Dictionary = {}
var metrics: Dictionary = {}
## Signature (RID des ressources) des uniform sets créés par get_image_set().
var _set_signatures: Dictionary = {}

# --- Horodatages GPU par phase (RenderingDevice.capture_timestamp) ---
## Désactivable pour un contexte (par exemple pour un micro-benchmark).
var gpu_timestamps_enabled: bool = true
var _ts_prefix: String = ""
var _ts_seq: int = 0
var _ts_last_seq: int = 0
var _ts_phase_of_seq: Dictionary = {}
var _ts_current_phase: String = ""
var _ts_frame_captures: int = 0
var _ts_frame_limit: int = 0
var _ts_has_nonzero_delta: bool = false
var _ts_harvested_markers: int = 0
var _gpu_phase_ns: Dictionary = {}
var _gpu_phase_partial: Dictionary = {}
var _gpu_phase_order: Array[String] = []

func _init(resolution_param: Vector2i) -> void:
	self.resolution = resolution_param
	_context_serial += 1
	_ts_prefix = "pg%d:" % _context_serial
	_ts_frame_limit = maxi(
		int(ProjectSettings.get_setting(
			"debug/settings/profiler/max_timestamp_query_elements", 256
		)) - _TIMESTAMP_RESERVE,
		0
	)
	reset_metrics()

	if _shared_rd:
		rd = _shared_rd
	else:
		rd = RenderingServer.create_local_rendering_device()
		if rd:
			_shared_rd = rd
	
	if not rd:
		push_error("❌ FATAL: Impossible de créer le RenderingDevice local")
		push_error("  Causes possibles:")
		push_error("    - GPU ne supporte pas Vulkan/Metal")

		push_error("    - Drivers graphiques obsolètes")
		push_error("    - Godot lancé en mode headless sans GPU")
		return
	
	# Validate the shared local device only once. Creating a throw-away texture
	# for every PGPlanetGeneratorBackend was measurable overhead in 50-run release tests
	# and did not add safety after the device had already passed validation.
	if not _shared_rd_validated:
		var test_format = RDTextureFormat.new()
		test_format.width = 16
		test_format.height = 16
		test_format.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
		test_format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT

		var test_data = PackedByteArray()
		test_data.resize(16 * 16 * 16)
		test_data.fill(0)

		var test_texture = rd.texture_create(test_format, RDTextureView.new(), [test_data])
		if not test_texture.is_valid():
			push_error("❌ FATAL: RenderingDevice créé mais incapable de créer des textures")
			if _shared_rd == rd:
				_shared_rd = null
			rd.free()
			rd = null
			return
		rd.free_rid(test_texture)
		_shared_rd_validated = true
		PGLog.info("RenderingDevice validé et fonctionnel", LOG_TAG)
	else:
		PGLog.debug("RenderingDevice partagé réutilisé", LOG_TAG)

	# Créer les textures de travail
	_initialize_textures()
	_sample_memory_peaks()

func reset_metrics() -> void:
	metrics = {
		"queued_compute_lists": 0,
		"submit_count": 0,
		"sync_count": 0,
		"sync_time_ms": 0.0,
		"readback_count": 0,
		"readback_time_ms": 0.0,
		"readback_bytes": 0,
		"peak_vram_bytes": 0,
		"peak_system_ram_bytes": 0,
		"released_texture_bytes": 0,
		"texture_size_cache_hits": 0,
		"texture_size_cache_misses": 0,
		"pipeline_cache_hits": 0,
		"pipeline_cache_misses": 0,
	}

func submit_gpu_work() -> void:
	if not rd:
		return
	# compute_list_end() has queued the command list on the local device. Keep
	# collecting lists until a CPU dependency requires one real submit+sync.
	_gpu_commands_pending = true
	metrics["queued_compute_lists"] = int(metrics.get("queued_compute_lists", 0)) + 1

func release_rid(rid: RID) -> void:
	if not rd or not rid.is_valid():
		return
	_forget_rid_metrics(rid)
	if _gpu_commands_pending or _gpu_work_in_flight:
		_deferred_free_rids.append(rid)
	else:
		rd.free_rid(rid)


## Removes textures whose final consumer has completed. On the large
## monolithic path, synchronizing here is intentional: it bounds peak VRAM
## before the next group of full-resolution textures is allocated. Small maps
## continue to batch command lists exactly as before.
func retire_textures(texture_names: Array[String], sync_now: bool = false,
		reason: String = "phase_lifecycle") -> int:
	if not rd or texture_names.is_empty():
		return 0
	var retired_bytes := 0
	for texture_name in texture_names:
		if not textures.has(texture_name):
			continue
		var texture_rid: RID = textures[texture_name]
		if texture_rid.is_valid():
			retired_bytes += _texture_size_bytes(texture_rid)
		textures.erase(texture_name)
		release_rid(texture_rid)
	if sync_now and retired_bytes > 0:
		sync_for_cpu(reason)
	metrics["released_texture_bytes"] = (
		int(metrics.get("released_texture_bytes", 0)) + retired_bytes
	)
	return retired_bytes

func _flush_deferred_frees() -> void:
	var freed_ids: Dictionary = {}
	for rid in _deferred_free_rids:
		var rid_id: int = rid.get_id()
		if rid.is_valid() and not freed_ids.has(rid_id):
			rd.free_rid(rid)
			freed_ids[rid_id] = true
	_deferred_free_rids.clear()

func _free_unique_rids(rids: Array) -> void:
	var freed_ids: Dictionary = {}
	for rid in rids:
		if not rid or not rid.is_valid():
			continue
		var rid_id: int = rid.get_id()
		if freed_ids.has(rid_id):
			continue
		_forget_rid_metrics(rid)
		rd.free_rid(rid)
		freed_ids[rid_id] = true

## Libère les shaders/pipelines propres au contexte, jamais ceux du cache.
func _free_owned_compute_rids(rids: Array) -> void:
	var owned: Array = []
	for rid in rids:
		if rid is RID and not _is_cached_compute_rid(rid):
			owned.append(rid)
	_free_unique_rids(owned)

func _free_valid_uniform_sets() -> void:
	var freed_ids: Dictionary = {}
	for rid in uniform_sets.values():
		if not rid or not rid.is_valid() or not rd.uniform_set_is_valid(rid):
			continue
		var rid_id: int = rid.get_id()
		if freed_ids.has(rid_id):
			continue
		rd.free_rid(rid)
		freed_ids[rid_id] = true

## Waits only at a real CPU dependency (readback, CPU solver, export, cleanup).
func sync_for_cpu(reason: String = "cpu_dependency") -> void:
	if not rd or (not _gpu_commands_pending and not _gpu_work_in_flight):
		return
	if _gpu_commands_pending:
		# Ferme l'intervalle GPU en cours avant la fin de trame.
		_capture_timestamp()
		rd.submit()
		_gpu_commands_pending = false
		_gpu_work_in_flight = true
		metrics["submit_count"] = int(metrics.get("submit_count", 0)) + 1
	var started_usec := Time.get_ticks_usec()
	rd.sync()
	var elapsed_ms := float(Time.get_ticks_usec() - started_usec) / 1000.0
	_gpu_work_in_flight = false
	metrics["sync_count"] = int(metrics.get("sync_count", 0)) + 1
	metrics["sync_time_ms"] = float(metrics.get("sync_time_ms", 0.0)) + elapsed_ms
	metrics["last_sync_reason"] = reason
	_after_frame_boundary()
	_flush_deferred_frees()
	_sample_memory_peaks()

func get_vram_usage_bytes() -> int:
	var total_bytes := 0
	for texture_rid in textures.values():
		if not texture_rid or not texture_rid.is_valid():
			continue
		total_bytes += _texture_size_bytes(texture_rid)
	return total_bytes

func _texture_size_bytes(texture_rid: RID) -> int:
	var rid_id := texture_rid.get_id()
	if _texture_byte_size_cache.has(rid_id):
		metrics["texture_size_cache_hits"] = int(metrics.get("texture_size_cache_hits", 0)) + 1
		return int(_texture_byte_size_cache[rid_id])
	metrics["texture_size_cache_misses"] = int(metrics.get("texture_size_cache_misses", 0)) + 1
	var texture_format := rd.texture_get_format(texture_rid)
	var byte_size := texture_format.width * texture_format.height * _bytes_per_pixel(texture_format.format)
	_texture_byte_size_cache[rid_id] = byte_size
	return byte_size

func _forget_rid_metrics(rid: RID) -> void:
	if rid.is_valid():
		_texture_byte_size_cache.erase(rid.get_id())

func get_vram_usage() -> String:
	return "VRAM: %.2f MB" % (get_vram_usage_bytes() / 1024.0 / 1024.0)

func get_metrics_snapshot() -> Dictionary:
	_sample_memory_peaks()
	var snapshot := metrics.duplicate(true)
	snapshot["current_vram_bytes"] = get_vram_usage_bytes() if rd else 0
	snapshot["texture_count"] = textures.size()
	return snapshot

func get_texture_lifecycle() -> Dictionary:
	return TEXTURE_LIFECYCLE.duplicate(true)

func _sample_memory_peaks() -> void:
	if not metrics:
		return
	var current_vram := get_vram_usage_bytes() if rd else 0
	metrics["peak_vram_bytes"] = maxi(
		int(metrics.get("peak_vram_bytes", 0)), current_vram
	)
	var current_ram := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	metrics["peak_system_ram_bytes"] = maxi(
		int(metrics.get("peak_system_ram_bytes", 0)), current_ram
	)

func _bytes_per_pixel(data_format: int) -> int:
	match data_format:
		FORMAT_STATE:
			return 16
		FORMAT_RG32I, FORMAT_RGBA16F, RenderingDevice.DATA_FORMAT_R16G16B16A16_UINT:
			return 8
		FORMAT_RGBA8, FORMAT_RGBA8UI, FORMAT_R32F, FORMAT_R32UI:
			return 4
		RenderingDevice.DATA_FORMAT_R8_UINT:
			return 1
		_:
			push_warning("Unknown texture format in VRAM accounting: " + str(data_format))
			return 16

## Drops every texture that has reached its final GPU consumer. Exporters keep
## only their required source layers, preventing stale next-phase state from
## occupying VRAM during PNG conversion.
func prepare_for_export(gas_giant: bool = false) -> Dictionary:
	sync_for_cpu("prepare_for_export")
	var released_compute_resources := (
		uniform_sets.size() + pipelines.size() + shaders.size()
	)
	# Export is CPU-only. Descriptor sets must be released before any texture
	# they reference; pipelines must be released before their shaders.
	_free_valid_uniform_sets()
	uniform_sets.clear()
	_set_signatures.clear()
	_free_owned_compute_rids(pipelines.values())
	pipelines.clear()
	_free_owned_compute_rids(shaders.values())
	shaders.clear()
	var keep: Array = GAS_EXPORT_TEXTURES if gas_giant else TERRESTRIAL_EXPORT_TEXTURES
	var released_names: Array[String] = []
	var before_bytes := get_vram_usage_bytes()
	for texture_name in textures.keys().duplicate():
		if texture_name in keep:
			continue
		var texture_rid: RID = textures[texture_name]
		if texture_rid.is_valid():
			_forget_rid_metrics(texture_rid)
			rd.free_rid(texture_rid)
		textures.erase(texture_name)
		released_names.append(str(texture_name))
	var released_bytes := maxi(before_bytes - get_vram_usage_bytes(), 0)
	metrics["released_texture_bytes"] = (
		int(metrics.get("released_texture_bytes", 0)) + released_bytes
	)
	return {
		"released_names": released_names,
		"released_bytes": released_bytes,
		"released_compute_resources": released_compute_resources,
		"remaining_bytes": get_vram_usage_bytes(),
	}

# === CRÉATION DES TEXTURES ===
func _initialize_textures() -> void:
	# Format RGBA32F pour textures d'état
	var format := RDTextureFormat.new()
	format.width = resolution.x
	format.height = resolution.y
	format.format = FORMAT_STATE
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer les textures d'état (RGBA32F)
	for tex_id in TextureID:
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 16)  # 16 bytes per pixel (RGBA32F)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture ID:", tex_id)
			continue
			
		textures[tex_id] = rid
	
	PGLog.debug("Textures GPU d'état créées (%d x %d KB)" % [TextureID.size(), int(resolution.x * resolution.y * 16.0 / 1024.0)], LOG_TAG)

# === CRÉATION DES TEXTURES ÉROSION (Étape 2) ===
func initialize_erosion_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 2 (Érosion Hydraulique).
	Appelé par l'orchestrateur avant la phase d'érosion.
	"""
	
	# Format RGBA32F pour geo_temp (ping-pong de GeoTexture)
	var format_rgba32f := RDTextureFormat.new()
	format_rgba32f.width = resolution.x
	format_rgba32f.height = resolution.y
	format_rgba32f.format = FORMAT_STATE  # RGBA32F
	format_rgba32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format R32F pour textures de flux
	var format_r32f := RDTextureFormat.new()
	format_r32f.width = resolution.x
	format_r32f.height = resolution.y
	format_r32f.format = FORMAT_R32F
	format_r32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer geo_temp (RGBA32F - 16 bytes par pixel)
	if not textures.has("geo_temp"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 16)  # 16 bytes per pixel (RGBA32F)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba32f, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture geo_temp")
		else:
			textures["geo_temp"] = rid
	
	# Créer les textures de flux (R32F - 4 bytes par pixel)
	for tex_id in ["river_flux", "flux_temp"]:
		if textures.has(tex_id):
			continue  # Déjà créée
		
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)  # 4 bytes per pixel (R32F)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_r32f, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture flux:", tex_id)
			continue
			
		textures[tex_id] = rid
	
	PGLog.debug("Textures érosion créées (1x RGBA32F + 2x R32F)", LOG_TAG)

# === CRÉATION DES TEXTURES CLIMAT (Étape 3) ===
func initialize_climate_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 3 (Atmosphère & Climat).
	Appelé par l'orchestrateur avant la phase atmosphérique.
	"""
	
	# Format RGBA8 pour textures colorées (export direct)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer les textures colorées (RGBA8 - 4 bytes par pixel)
	for tex_id in ["temperature_colored", "precipitation_colored", "clouds", "ice_caps"]:
		if textures.has(tex_id):
			continue  # Déjà créée
		
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)  # 4 bytes per pixel (RGBA8)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba8, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture colorée:", tex_id)
			continue
			
		textures[tex_id] = rid
	
	PGLog.debug("Textures climat créées (4x RGBA8)", LOG_TAG)

# === CRÉATION DES TEXTURES RESSOURCES (Étape 5) ===
func initialize_resources_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 5 (Ressources & Pétrole).
	Appelé par l'orchestrateur avant la phase de génération des ressources.
	"""
	
	# Format RGBA8 pour texture de pétrole (export direct)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format RGBA8UI : resource_id, intensité, cluster et présence tiennent
	# chacun dans un octet. L'ancien RGBA32F consommait 4x plus de VRAM.
	var format_rgba8ui := RDTextureFormat.new()
	format_rgba8ui.width = resolution.x
	format_rgba8ui.height = resolution.y
	format_rgba8ui.format = FORMAT_RGBA8UI
	format_rgba8ui.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer texture petrole (RGBA8 - 4 bytes par pixel)
	if not textures.has("petrole"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)  # 4 bytes per pixel (RGBA8)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba8, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture petrole")
		else:
			textures["petrole"] = rid
	
	# Créer texture resources (RGBA8UI - 4 bytes par pixel)
	if not textures.has("resources"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		data.fill(0)
		
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba8ui, view, [data])
		
		if not rid.is_valid():
			push_error("❌ Échec création texture resources")
		else:
			textures["resources"] = rid
	
	# Créer texture resources_multi (RGBA16UI - 8 bytes par pixel)
	if not textures.has("resources_multi"):
		var format_rgba16ui := RDTextureFormat.new()
		format_rgba16ui.width = resolution.x
		format_rgba16ui.height = resolution.y
		format_rgba16ui.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_UINT
		format_rgba16ui.usage_bits = format_rgba8ui.usage_bits
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 8)
		data.fill(0)
		var rid := rd.texture_create(format_rgba16ui, RDTextureView.new(), [data])
		if not rid.is_valid():
			push_error("❌ Échec création texture resources_multi")
		else:
			textures["resources_multi"] = rid
	
	PGLog.debug("Textures ressources créées (RGBA8 + RGBA8UI + RGBA16UI)", LOG_TAG)

# === CRÉATION DES TEXTURES EAUX (Étape 2.5) ===
func initialize_water_textures() -> void:
	"""
	Ensure the authoritative hydrology textures exist. No texture is cleared here:
	every one is fully overwritten before its first read in run_water_phase().
	Avoiding five full-resolution CPU initialization buffers and uploads matters a
	lot at 4K/8K (roughly 297 MiB of transient host writes at 7520x3760).
	"""
	var format_r8 := RDTextureFormat.new()
	format_r8.width = resolution.x
	format_r8.height = resolution.y
	format_r8.format = RenderingDevice.DATA_FORMAT_R8_UINT
	format_r8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	var format_r32ui := RDTextureFormat.new()
	format_r32ui.width = resolution.x
	format_r32ui.height = resolution.y
	format_r32ui.format = FORMAT_R32UI
	format_r32ui.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	var format_r32f := RDTextureFormat.new()
	format_r32f.width = resolution.x
	format_r32f.height = resolution.y
	format_r32f.format = FORMAT_R32F
	format_r32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	for tex_id in ["water_mask", "flow_direction", "ocean_reachable"]:
		if textures.has(tex_id) and textures[tex_id].is_valid():
			continue
		var rid := rd.texture_create(format_r8, RDTextureView.new())
		if rid.is_valid():
			textures[tex_id] = rid
		else:
			push_error("❌ Échec création texture " + tex_id)

	if not textures.has("river_biome_id") or not textures["river_biome_id"].is_valid():
		var river_biome_rid := rd.texture_create(format_r32ui, RDTextureView.new())
		if river_biome_rid.is_valid():
			textures["river_biome_id"] = river_biome_rid
		else:
			push_error("❌ Échec création texture river_biome_id")

	if not textures.has("river_flux") or not textures["river_flux"].is_valid():
		var river_flux_rid := rd.texture_create(format_r32f, RDTextureView.new())
		if river_flux_rid.is_valid():
			textures["river_flux"] = river_flux_rid
		else:
			push_error("❌ Échec création texture river_flux")

	PGLog.debug("Textures eaux prêtes (3x R8 + 1x R32UI + 1x R32F, sans clear CPU)", LOG_TAG)

func _ensure_administrative_edge_cost_texture() -> void:
	# One transient RGBA32F texture stores the four static cardinal traversal
	# costs used by both land and ocean administration. It is overwritten before
	# each phase, so one allocation is enough for both systems.
	if textures.has("administrative_edge_cost") and textures["administrative_edge_cost"].is_valid():
		return
	var format := RDTextureFormat.new()
	format.width = resolution.x
	format.height = resolution.y
	format.format = FORMAT_STATE
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	)
	var view := RDTextureView.new()
	var rid := rd.texture_create(format, view)
	if rid.is_valid():
		textures["administrative_edge_cost"] = rid
	else:
		push_error("❌ Échec création texture administrative_edge_cost")

# === CRÉATION DES TEXTURES RÉGIONS (Étape 4) ===
func initialize_region_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 4 (Régions administratives).
	Appelé par l'orchestrateur avant la phase de génération des régions.
	
	Textures créées:
	- region_map (R32UI) : ID de région par pixel
	- region_cost / region_cost_temp (R32F) : Coûts accumulés (ping-pong Dijkstra)
	- region_colored (RGBA8) : Couleur finale pour export
	"""
	_ensure_administrative_edge_cost_texture()
	
	# Format R32UI pour IDs de région (4 bytes par pixel)
	var format_r32ui := RDTextureFormat.new()
	format_r32ui.width = resolution.x
	format_r32ui.height = resolution.y
	format_r32ui.format = FORMAT_R32UI
	format_r32ui.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format R32F pour coûts (4 bytes par pixel)
	var format_r32f := RDTextureFormat.new()
	format_r32f.width = resolution.x
	format_r32f.height = resolution.y
	format_r32f.format = FORMAT_R32F
	format_r32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format RGBA8 pour couleur finale (4 bytes par pixel)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer region_map (R32UI - 4 bytes par pixel, initialisé à 0xFFFFFFFF = non assigné)
	if not textures.has("region_map"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		# Initialiser à 0xFFFFFFFF (invalide/non assigné)
		for i in range(0, data.size(), 4):
			data.encode_u32(i, 0xFFFFFFFF)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_r32ui, view, [data])
		if rid.is_valid():
			textures["region_map"] = rid
		else:
			push_error("❌ Échec création texture region_map")
	
	# Créer region_map_temp (R32UI - pour ping-pong dans cleanup)
	if not textures.has("region_map_temp"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		# Initialiser à 0xFFFFFFFF (invalide/non assigné)
		for i in range(0, data.size(), 4):
			data.encode_u32(i, 0xFFFFFFFF)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_r32ui, view, [data])
		if rid.is_valid():
			textures["region_map_temp"] = rid
		else:
			push_error("❌ Échec création texture region_map_temp")
	
	# Créer region_cost et region_cost_temp (R32F - 4 bytes par pixel)
	for tex_id in ["region_cost", "region_cost_temp"]:
		if not textures.has(tex_id):
			var data = PackedByteArray()
			data.resize(resolution.x * resolution.y * 4)
			# Initialiser à une grande valeur (coût infini)
			for i in range(0, data.size(), 4):
				data.encode_float(i, 1e30)
			var view := RDTextureView.new()
			var rid := rd.texture_create(format_r32f, view, [data])
			if rid.is_valid():
				textures[tex_id] = rid
			else:
				push_error("❌ Échec création texture " + tex_id)
	
	# Créer region_colored (RGBA8 - 4 bytes par pixel)
	if not textures.has("region_colored"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		data.fill(0)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba8, view, [data])
		if rid.is_valid():
			textures["region_colored"] = rid
		else:
			push_error("❌ Échec création texture region_colored")
	
	PGLog.debug("Textures régions créées (2x R32UI + 2x R32F + 1x RGBA8)", LOG_TAG)

func initialize_ocean_region_textures() -> void:
	"""
	Initialise les textures spécifiques aux régions océaniques (étape 4.5).
	Appelé par l'orchestrateur avant la phase de génération des régions océaniques.
	
	Textures créées:
	- ocean_region_map (R32UI) : ID de région océanique par pixel
	- ocean_region_map_temp (R32UI) : Buffer ping-pong pour cleanup
	- ocean_region_cost / ocean_region_cost_temp (R32F) : Coûts accumulés
	- ocean_region_colored (RGBA8) : Couleur finale pour export
	"""
	_ensure_administrative_edge_cost_texture()
	
	# Format R32UI pour IDs de région (4 bytes par pixel)
	var format_r32ui := RDTextureFormat.new()
	format_r32ui.width = resolution.x
	format_r32ui.height = resolution.y
	format_r32ui.format = FORMAT_R32UI
	format_r32ui.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format R32F pour coûts (4 bytes par pixel)
	var format_r32f := RDTextureFormat.new()
	format_r32f.width = resolution.x
	format_r32f.height = resolution.y
	format_r32f.format = FORMAT_R32F
	format_r32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format RGBA8 pour couleur finale (4 bytes par pixel)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer ocean_region_map (R32UI)
	if not textures.has("ocean_region_map"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		for i in range(0, data.size(), 4):
			data.encode_u32(i, 0xFFFFFFFF)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_r32ui, view, [data])
		if rid.is_valid():
			textures["ocean_region_map"] = rid
		else:
			push_error("❌ Échec création texture ocean_region_map")
	
	# Créer ocean_region_map_temp (R32UI)
	if not textures.has("ocean_region_map_temp"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		for i in range(0, data.size(), 4):
			data.encode_u32(i, 0xFFFFFFFF)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_r32ui, view, [data])
		if rid.is_valid():
			textures["ocean_region_map_temp"] = rid
		else:
			push_error("❌ Échec création texture ocean_region_map_temp")
	
	# Créer ocean_region_cost et ocean_region_cost_temp (R32F)
	for tex_id in ["ocean_region_cost", "ocean_region_cost_temp"]:
		if not textures.has(tex_id):
			var data = PackedByteArray()
			data.resize(resolution.x * resolution.y * 4)
			for i in range(0, data.size(), 4):
				data.encode_float(i, 1e30)
			var view := RDTextureView.new()
			var rid := rd.texture_create(format_r32f, view, [data])
			if rid.is_valid():
				textures[tex_id] = rid
			else:
				push_error("❌ Échec création texture " + tex_id)
	
	# Créer ocean_region_colored (RGBA8)
	if not textures.has("ocean_region_colored"):
		var data = PackedByteArray()
		data.resize(resolution.x * resolution.y * 4)
		data.fill(0)
		var view := RDTextureView.new()
		var rid := rd.texture_create(format_rgba8, view, [data])
		if rid.is_valid():
			textures["ocean_region_colored"] = rid
		else:
			push_error("❌ Échec création texture ocean_region_colored")
	
	PGLog.debug("Textures régions océaniques créées (2x R32UI + 2x R32F + 1x RGBA8)", LOG_TAG)

# === CRÉATION DES TEXTURES BIOMES (Étape 4.1) ===
func initialize_biome_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 4.1 (Classification des Biomes).
	Appelé par l'orchestrateur avant la phase de classification des biomes.
	
	Textures créées:
	- biome_id (R32UI) : ID du biome par pixel
	- biome_id_temp (R32UI) : Buffer ping-pong de la concurrence entre biomes
	- biome_colored (RGBA8) : Couleur finale du biome pour export
	- biome_habitat (RGBA16F) : Habitat (température, humidité, milieux)
	"""
	
	# Format R32UI pour IDs de biome (4 bytes par pixel)
	var format_r32ui := RDTextureFormat.new()
	format_r32ui.width = resolution.x
	format_r32ui.height = resolution.y
	format_r32ui.format = FORMAT_R32UI
	format_r32ui.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Format RGBA8 pour couleur biome (4 bytes par pixel)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Créer biome_id et biome_id_temp (R32UI - 4 bytes par pixel)
	for tex_id in ["biome_id", "biome_id_temp"]:
		if not textures.has(tex_id):
			var data = PackedByteArray()
			data.resize(resolution.x * resolution.y * 4)
			data.fill(0)
			var view := RDTextureView.new()
			var rid := rd.texture_create(format_r32ui, view, [data])
			if rid.is_valid():
				textures[tex_id] = rid
			else:
				push_error("❌ Échec création texture " + tex_id)
	
	# Format RGBA16F pour l'habitat (8 bytes par pixel)
	var format_rgba16f := RDTextureFormat.new()
	format_rgba16f.width = resolution.x
	format_rgba16f.height = resolution.y
	format_rgba16f.format = FORMAT_RGBA16F
	format_rgba16f.usage_bits = format_rgba8.usage_bits
	
	var color_formats := {"biome_colored": format_rgba8, "biome_habitat": format_rgba16f}
	for tex_id: String in color_formats:
		if not textures.has(tex_id):
			var data = PackedByteArray()
			data.resize(resolution.x * resolution.y * (4 if tex_id == "biome_colored" else 8))
			data.fill(0)
			var view := RDTextureView.new()
			var rid := rd.texture_create(color_formats[tex_id], view, [data])
			if rid.is_valid():
				textures[tex_id] = rid
			else:
				push_error("❌ Échec création texture " + tex_id)
	
	PGLog.debug("Textures biomes créées (2x R32UI + RGBA8 + RGBA16F)", LOG_TAG)

# === CRÉATION DES TEXTURES FINAL MAP (Étape 6) ===
func initialize_final_map_textures() -> void:
	"""
	Initialise les textures spécifiques à l'étape 6 (Final Map).
	Appelé par l'orchestrateur avant la phase de génération de la carte finale.
	
	Textures créées:
	- final_map (RGBA8) : Carte finale combinée (biome + rivières + relief + cryosphère)
	- water_colored (RGBA8) : Carte colorée des eaux (eau salée/douce)
	"""
	
	# Format RGBA8 pour cartes colorées (4 bytes par pixel)
	var format_rgba8 := RDTextureFormat.new()
	format_rgba8.width = resolution.x
	format_rgba8.height = resolution.y
	format_rgba8.format = FORMAT_RGBA8
	format_rgba8.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	
	# Both outputs are completely overwritten before their first read:
	# hydrology_water_color writes water_colored and final_map.glsl writes
	# final_map. Creating uninitialized storage avoids two full-resolution CPU
	# zero buffers and uploads (about 216 MiB combined at 7520x3760).
	for tex_id in ["final_map", "water_colored"]:
		if textures.has(tex_id) and textures[tex_id].is_valid():
			continue
		var rid := rd.texture_create(format_rgba8, RDTextureView.new())
		if rid.is_valid():
			textures[tex_id] = rid
		else:
			push_error("❌ Échec création texture " + tex_id)
	
	PGLog.debug("Textures final map prêtes (2x RGBA8, sans clear CPU)", LOG_TAG)

# === CHARGEMENT DES SHADERS (SÉCURISÉ, AVEC CACHE PERSISTANT) ===
## Compile un compute shader et son pipeline, ou les reprend du cache
## persistant du device partagé. Les noms (`shader_name`) restent propres au
## contexte : `shaders` et `pipelines` pointent vers les RIDs du cache, qui ne
## sont jamais libérés par cleanup() ni prepare_for_export().
func load_compute_shader(glsl_path: String, shader_name: String) -> bool:
	if not rd:
		PGLog.error("load_compute_shader sans RenderingDevice : " + shader_name, LOG_TAG)
		return false
	var stamp := _shader_source_stamp(glsl_path)
	if pipeline_cache_enabled and _pipeline_cache.has(glsl_path):
		var entry: Dictionary = _pipeline_cache[glsl_path]
		var cached_shader: RID = entry["shader"]
		var cached_pipeline: RID = entry["pipeline"]
		if (
			int(entry["stamp"]) == stamp
			and cached_shader.is_valid()
			and cached_pipeline.is_valid()
			and rd.compute_pipeline_is_valid(cached_pipeline)
		):
			shaders[shader_name] = cached_shader
			pipelines[shader_name] = cached_pipeline
			_pipeline_cache_stats["hits"] = int(_pipeline_cache_stats["hits"]) + 1
			metrics["pipeline_cache_hits"] = int(metrics.get("pipeline_cache_hits", 0)) + 1
			PGLog.debug("Pipeline réutilisé depuis le cache : " + shader_name, LOG_TAG)
			return true
		# Source modifiée (itération dans l'éditeur) ou RID invalidé : on
		# recompile et on libère l'ancienne entrée.
		_pipeline_cache_stats["invalidations"] = int(_pipeline_cache_stats["invalidations"]) + 1
		_evict_pipeline_cache_entry(glsl_path)

	# Les shaders GLSL sont fréquemment réimportés pendant les itérations de
	# génération. `load()` réutilise l'instance RDShaderFile en cache et peut
	# donc conserver un ancien SPIR-V dans un processus Godot déjà lancé.
	# Remplacer l'entrée du cache garantit que le pipeline recréé lit bien la
	# ressource importée la plus récente.
	var shader_file = ResourceLoader.load(
		glsl_path,
		"",
		ResourceLoader.CACHE_MODE_REPLACE
	)
	if not shader_file:
		PGLog.error("Échec chargement fichier : " + glsl_path, LOG_TAG)
		return false

	var shader_spirv: RDShaderSPIRV = shader_file.get_spirv()
	if not shader_spirv:
		PGLog.error("Pas de SPIR-V disponible : " + shader_name, LOG_TAG)
		return false

	# Surface the source-level compiler error before asking RenderingDevice to
	# create a shader from invalid bytecode. This avoids the generic
	# "errored bytecode" message hiding the actual GLSL line.
	var compile_error := shader_spirv.get_stage_compile_error(
		RenderingDevice.SHADER_STAGE_COMPUTE
	)
	if not compile_error.is_empty():
		PGLog.error("GLSL compute compilation failed [%s]:\n%s" % [
			shader_name, compile_error
		], LOG_TAG)
		return false

	var shader_rid: RID = rd.shader_create_from_spirv(shader_spirv, shader_name)
	if not shader_rid.is_valid():
		PGLog.error("Échec compilation SPIR-V : " + shader_name, LOG_TAG)
		return false
	var pipeline_rid: RID = rd.compute_pipeline_create(shader_rid)
	if not pipeline_rid.is_valid():
		PGLog.error("Échec création du pipeline : " + shader_name, LOG_TAG)
		rd.free_rid(shader_rid)
		return false

	shaders[shader_name] = shader_rid
	pipelines[shader_name] = pipeline_rid
	_pipeline_cache_stats["misses"] = int(_pipeline_cache_stats["misses"]) + 1
	metrics["pipeline_cache_misses"] = int(metrics.get("pipeline_cache_misses", 0)) + 1
	if pipeline_cache_enabled and rd == _shared_rd:
		_pipeline_cache[glsl_path] = {
			"shader": shader_rid,
			"pipeline": pipeline_rid,
			"stamp": stamp,
		}
		_pipeline_cache_rid_ids[shader_rid.get_id()] = true
		_pipeline_cache_rid_ids[pipeline_rid.get_id()] = true

	PGLog.debug("Shader compilé : " + shader_name, LOG_TAG)
	return true


## Date de modification de la source GLSL ; 0 dans un export sans sources,
## où le cache ne peut de toute façon pas devenir obsolète.
static func _shader_source_stamp(glsl_path: String) -> int:
	if FileAccess.file_exists(glsl_path):
		return int(FileAccess.get_modified_time(glsl_path))
	return 0


static func _is_cached_compute_rid(rid: RID) -> bool:
	return rid.is_valid() and _pipeline_cache_rid_ids.has(rid.get_id())


static func _evict_pipeline_cache_entry(glsl_path: String) -> void:
	if not _pipeline_cache.has(glsl_path):
		return
	var entry: Dictionary = _pipeline_cache[glsl_path]
	_pipeline_cache.erase(glsl_path)
	for key in ["pipeline", "shader"]:
		var rid: RID = entry[key]
		if not rid.is_valid():
			continue
		_pipeline_cache_rid_ids.erase(rid.get_id())
		if _shared_rd:
			# Libérer le shader libère aussi les uniform sets qui en dépendent.
			_shared_rd.free_rid(rid)


## Statistiques cumulées du cache de pipelines (tous contextes confondus).
static func get_pipeline_cache_stats() -> Dictionary:
	var stats := _pipeline_cache_stats.duplicate()
	stats["entries"] = _pipeline_cache.size()
	return stats


## Libère explicitement les ressources persistantes (shaders et pipelines en
## cache). À appeler sur le thread propriétaire du device, sans génération en
## cours. Le device partagé reste vivant.
static func release_persistent_resources() -> void:
	if _shared_rd:
		for glsl_path in _pipeline_cache.keys().duplicate():
			_evict_pipeline_cache_entry(str(glsl_path))
	_pipeline_cache.clear()
	_pipeline_cache_rid_ids.clear()


# === HELPER: CRÉER UN UNIFORM TEXTURE ===
func create_texture_uniform(binding: int, texture_rid: RID) -> RDUniform:
	var uniform = RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture_rid)
	return uniform

# === DISPATCH COMPUTE ===
func dispatch_compute(shader_name: String, groups_x: int, groups_y: int = 1, groups_z: int = 1) -> void:
	if not pipelines.has(shader_name):
		push_error("❌ Pipeline introuvable: " + shader_name)
		return
	
	var compute_list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(compute_list, pipelines[shader_name])
	
	if uniform_sets.has(shader_name):
		rd.compute_list_bind_uniform_set(compute_list, uniform_sets[shader_name], 0)
	
	rd.compute_list_dispatch(compute_list, groups_x, groups_y, groups_z)
	rd.compute_list_end()
	submit_gpu_work()

# === READBACK TEXTURE ===
func readback_texture(tex_id: String) -> Image:
	if not textures.has(tex_id):
		push_error("❌ Texture introuvable: ", tex_id)
		return null
	
	var data := readback_texture_raw(tex_id)
	
	# Déterminer le format de l'image selon le type de texture
	var img_format = Image.FORMAT_RGBAF
	
	# Textures RGBA8 (colorées)
	if tex_id in ["temperature_colored", "precipitation_colored", "clouds", "ice_caps", "petrole", "region_colored"]:
		img_format = Image.FORMAT_RGBA8
	# Textures R32F (vapeur, flux)
	elif tex_id in ["vapor", "vapor_temp", "river_flux", "flux_temp", "water_paths", "water_paths_temp", "region_cost", "region_cost_temp"]:
		img_format = Image.FORMAT_RF
	# Textures R32UI et RG32I ne peuvent pas être converties directement en Image
	# Utiliser readback_texture_raw() pour ces formats
	# Textures RGBA32F (par défaut: geo, climate, plates, crust_age)
	
	var img := Image.create_from_data(
		resolution.x,
		resolution.y,
		false,
		img_format,
		data
	)
	return img

# === CRÉATION DES TEXTURES GAZ GÉANTE MULTI-PASSES ===
func initialize_gas_giant_textures() -> void:
	"""
	Initialise les textures du pipeline gazeux multi-passes :
	- gas_velocity (RGBA32F) : champ de vélocité statique (R=vx, G=vy, B=vorticité)
	- gas_dye_a / gas_dye_b (RGBA32F) : colorant advecté en ping-pong
	"""
	var format_rgba32f := RDTextureFormat.new()
	format_rgba32f.width = resolution.x
	format_rgba32f.height = resolution.y
	format_rgba32f.format = FORMAT_STATE
	format_rgba32f.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT |
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |
		RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)

	for tex_id in ["gas_velocity", "gas_dye_a", "gas_dye_b"]:
		if not textures.has(tex_id):
			var data = PackedByteArray()
			data.resize(resolution.x * resolution.y * 16)
			data.fill(0)
			var view := RDTextureView.new()
			var rid := rd.texture_create(format_rgba32f, view, [data])
			if rid.is_valid():
				textures[tex_id] = rid
			else:
				push_error("❌ Échec création texture " + tex_id)

	PGLog.debug("Textures gaz géante (multi-passes) créées (3x RGBA32F)", LOG_TAG)

# === READBACK TEXTURE RAW ===
func readback_texture_raw(tex_id: String) -> PackedByteArray:
	"""
	Lit les données brutes d'une texture GPU.
	Utile pour les formats non-image (R32UI, RG32I).
	"""
	if not textures.has(tex_id):
		push_error("❌ Texture introuvable: ", tex_id)
		return PackedByteArray()
	
	sync_for_cpu("readback:" + tex_id)
	var started_usec := Time.get_ticks_usec()
	var data := rd.texture_get_data(textures[tex_id], 0)
	# texture_get_data() termine et rouvre une trame du device local.
	_after_frame_boundary()
	var elapsed_ms := float(Time.get_ticks_usec() - started_usec) / 1000.0
	metrics["readback_count"] = int(metrics.get("readback_count", 0)) + 1
	metrics["readback_time_ms"] = float(metrics.get("readback_time_ms", 0.0)) + elapsed_ms
	metrics["readback_bytes"] = int(metrics.get("readback_bytes", 0)) + data.size()
	_sample_memory_peaks()
	return data

# === NETTOYAGE ===
func cleanup() -> void:
	"""Libère les RIDs et la référence au RenderingDevice une seule fois."""
	if _cleaned_up:
		return
	_cleaned_up = true

	# Vérifier que le RenderingDevice est toujours valide
	if not rd:
		PGLog.debug("RenderingDevice déjà libéré, nettoyage ignoré", LOG_TAG)
		return

	sync_for_cpu("cleanup")
	_flush_deferred_frees()
	
	# Libérer les ressources dans l'ordre inverse de création
	# 1. Uniform sets (dépendent des shaders et textures)
	_free_valid_uniform_sets()
	uniform_sets.clear()
	_set_signatures.clear()
	
	# 2. Pipelines (dépendent des shaders) ; ceux du cache persistant restent
	# vivants pour la génération suivante.
	_free_owned_compute_rids(pipelines.values())
	pipelines.clear()
	
	# 3. Shaders (même règle)
	_free_owned_compute_rids(shaders.values())
	shaders.clear()
	
	# 4. Textures (indépendantes)
	_free_unique_rids(textures.values())
	textures.clear()
	_texture_byte_size_cache.clear()
	metrics["current_vram_bytes"] = 0

	# Le device partagé reste vivant pour la prochaine génération ; seule la
	# référence de ce contexte terminé est relâchée.
	rd = null
	
	PGLog.debug("Ressources GPU du contexte libérées", LOG_TAG)


## Alias conservé pour les anciens appels internes.
func _exit_tree() -> void:
	cleanup()


## À appeler uniquement après le nettoyage du dernier PGGPUContext actif.
static func shutdown_shared_device() -> void:
	if not _shared_rd:
		return

	# RenderingServer.create_local_rendering_device() returns an Object rather
	# than a RefCounted resource. Dropping the static reference alone therefore
	# leaves the device and its internal worker objects alive until process exit.
	release_persistent_resources()
	var device_to_free := _shared_rd
	_shared_rd = null
	_shared_rd_validated = false
	device_to_free.free()


# ============================================================================
# HORODATAGES GPU PAR PHASE
# ============================================================================
#
# Les temps mesurés côté CPU autour d'une phase ne mesurent que l'enfilement
# des commandes : le GPU exécute la file plus tard, au submit/sync suivant.
# Chaque frontière de phase pose donc un horodatage GPU
# (RenderingDevice.capture_timestamp), qui agit aussi comme une barrière
# d'ordre dans le graphe de commandes du device. Le device local n'a qu'une
# trame : ses résultats deviennent lisibles juste après sync() (ou après un
# texture_get_data(), qui termine la trame), et sont écrasés à la trame
# suivante. On les récolte donc à chaque frontière de trame connue.
#
# Le nom de chaque marqueur porte un numéro de séquence. Un intervalle entre
# deux marqueurs consécutifs de la même trame est attribué à la phase active
# après le premier. Si des marqueurs ont été perdus (trame terminée par un
# appel direct à rd.buffer_get_data() ou rd.texture_update() hors de ce
# contexte), la phase concernée est signalée « partielle » plutôt que de
# publier un temps faux.

## Ouvre la mesure GPU d'une phase. À appeler hors de toute compute list.
func begin_phase_timing(phase_name: String) -> void:
	if not _gpu_phase_order.has(phase_name):
		_gpu_phase_order.append(phase_name)
	_ts_current_phase = phase_name
	_capture_timestamp()


## Ferme la mesure GPU de la phase en cours.
func end_phase_timing() -> void:
	_ts_current_phase = ""
	_capture_timestamp()


## Temps GPU par phase, en millisecondes, dans l'ordre d'exécution.
## Ne contient que les phases réellement mesurées.
func get_gpu_phase_times_ms() -> Dictionary:
	var result := {}
	for phase_name in _gpu_phase_order:
		if _gpu_phase_ns.has(phase_name):
			result[phase_name] = float(_gpu_phase_ns[phase_name]) / 1000000.0
	return result


## Rapport complet des horodatages GPU, pour le rapport de performance.
func get_gpu_timing_report() -> Dictionary:
	var phases := get_gpu_phase_times_ms()
	var total_ms := 0.0
	for value in phases.values():
		total_ms += float(value)
	var partial: Array[String] = []
	for phase_name in _gpu_phase_order:
		if _gpu_phase_partial.has(phase_name):
			partial.append(phase_name)
	return {
		"enabled": gpu_timestamps_enabled,
		# Un pilote sans requêtes d'horodatage renvoie des zéros partout.
		"supported": _ts_has_nonzero_delta,
		"source": "RenderingDevice.capture_timestamp",
		"phases_ms": phases,
		"total_ms": total_ms,
		"between_phases_ms": float(_gpu_phase_ns.get("", 0.0)) / 1000000.0,
		"partial_phases": partial,
		"markers_captured": _ts_seq,
		"markers_harvested": _ts_harvested_markers,
	}


func _capture_timestamp() -> void:
	if not gpu_timestamps_enabled or not rd or _ts_frame_limit <= 0:
		return
	if _ts_frame_captures >= _ts_frame_limit:
		if not _ts_current_phase.is_empty():
			_gpu_phase_partial[_ts_current_phase] = true
		return
	_ts_seq += 1
	_ts_phase_of_seq[_ts_seq] = _ts_current_phase
	rd.capture_timestamp(_ts_prefix + str(_ts_seq))
	_ts_frame_captures += 1


## Appelé après chaque fin de trame connue (sync, readback) : récolte les
## horodatages de la trame terminée et rouvre un intervalle dans la nouvelle.
func _after_frame_boundary() -> void:
	if not gpu_timestamps_enabled or not rd:
		return
	_harvest_timestamps()
	_ts_frame_captures = 0
	_capture_timestamp()


func _harvest_timestamps() -> void:
	var count := int(rd.get_captured_timestamps_count())
	var previous_seq := -1
	var previous_time := 0
	for index in range(count):
		var marker_name := rd.get_captured_timestamp_name(index)
		if not marker_name.begins_with(_ts_prefix):
			# Marqueur d'un autre contexte sur le device partagé.
			previous_seq = -1
			continue
		var seq := marker_name.substr(_ts_prefix.length()).to_int()
		if seq <= _ts_last_seq:
			# Trame déjà récoltée (aucune nouvelle trame depuis).
			continue
		# Le pilote Vulkan de Godot renvoie des nanosecondes.
		var gpu_time := int(rd.get_captured_timestamp_gpu_time(index))
		_ts_harvested_markers += 1
		if previous_seq < 0 and seq != _ts_last_seq + 1:
			# Des marqueurs ont été perdus entre deux récoltes.
			_mark_lost_markers(_ts_last_seq, seq)
		if previous_seq >= 0:
			if seq == previous_seq + 1:
				var delta := gpu_time - previous_time
				if delta > 0:
					_ts_has_nonzero_delta = true
					var phase_name := str(_ts_phase_of_seq.get(previous_seq, ""))
					_gpu_phase_ns[phase_name] = int(_gpu_phase_ns.get(phase_name, 0)) + delta
			else:
				_mark_lost_markers(previous_seq, seq)
		previous_seq = seq
		previous_time = gpu_time
		_ts_last_seq = maxi(_ts_last_seq, seq)
		_ts_phase_of_seq.erase(seq - 1)


func _mark_lost_markers(from_seq: int, to_seq: int) -> void:
	for lost_seq in range(maxi(from_seq, 1), to_seq):
		var phase_name := str(_ts_phase_of_seq.get(lost_seq, ""))
		if not phase_name.is_empty():
			_gpu_phase_partial[phase_name] = true
		_ts_phase_of_seq.erase(lost_seq)


# ============================================================================
# API DE DISPATCH COMMUNE (base du lot P4)
# ============================================================================
#
# Objectif : enchaîner plusieurs dispatchs dans une seule compute list, avec
# des push constants au lieu d'un UBO recréé à chaque dispatch, et des
# uniform sets préalloués réutilisés d'un dispatch à l'autre.
#
#   var batch := gpu.begin_compute()
#   batch.dispatch("erosion_flow", [set_ab], pc, groups)
#   batch.barrier()
#   batch.dispatch("erosion_flow", [set_ba], pc, groups)
#   batch.end()
#
# Les phases existantes ne sont pas migrées ici : chaque lot propriétaire le
# fera pour ses phases (vague 2), puis le lot L14 pour le reste.

## Taille de groupe locale standard des shaders 2D du générateur.
const DEFAULT_LOCAL_SIZE := Vector2i(16, 16)


## Nombre de groupes pour couvrir `size` cellules avec des groupes `local_size`.
static func groups_for(size: Vector2i, local_size: Vector2i = DEFAULT_LOCAL_SIZE) -> Vector3i:
	return Vector3i(
		ceili(float(size.x) / float(maxi(local_size.x, 1))),
		ceili(float(size.y) / float(maxi(local_size.y, 1))),
		1
	)


## Encode des push constants (std430) : float -> f32, int -> i32 (u32 au-delà
## de 2^31-1, pour les graines), bool -> u32, Vector2/3/4 et Color -> f32,
## Vector2i/3i/4i -> i32, PackedByteArray -> copié tel quel. Le bloc est
## complété à un multiple de 16 octets, comme l'exige RenderingDevice.
## L'ordre et l'alignement doivent suivre le bloc `push_constant` du shader
## (un vec3/vec4 GLSL commence sur 16 octets : ajouter les champs de bourrage).
static func pack_push_constants(values: Array) -> PackedByteArray:
	var bytes := PackedByteArray()
	for value in values:
		match typeof(value):
			TYPE_FLOAT:
				_append_f32(bytes, float(value))
			TYPE_INT:
				var integer := int(value)
				if integer > 0x7FFFFFFF:
					_append_u32(bytes, integer)
				else:
					_append_i32(bytes, integer)
			TYPE_BOOL:
				_append_u32(bytes, 1 if bool(value) else 0)
			TYPE_VECTOR2:
				_append_f32(bytes, value.x); _append_f32(bytes, value.y)
			TYPE_VECTOR2I:
				_append_i32(bytes, value.x); _append_i32(bytes, value.y)
			TYPE_VECTOR3:
				_append_f32(bytes, value.x); _append_f32(bytes, value.y); _append_f32(bytes, value.z)
			TYPE_VECTOR3I:
				_append_i32(bytes, value.x); _append_i32(bytes, value.y); _append_i32(bytes, value.z)
			TYPE_VECTOR4:
				_append_f32(bytes, value.x); _append_f32(bytes, value.y)
				_append_f32(bytes, value.z); _append_f32(bytes, value.w)
			TYPE_VECTOR4I:
				_append_i32(bytes, value.x); _append_i32(bytes, value.y)
				_append_i32(bytes, value.z); _append_i32(bytes, value.w)
			TYPE_COLOR:
				_append_f32(bytes, value.r); _append_f32(bytes, value.g)
				_append_f32(bytes, value.b); _append_f32(bytes, value.a)
			TYPE_PACKED_BYTE_ARRAY:
				bytes.append_array(value)
			_:
				PGLog.error("Type de push constant non supporté : %s" % type_string(typeof(value)), LOG_TAG)
	var padding := (16 - bytes.size() % 16) % 16
	if padding > 0:
		var pad := PackedByteArray()
		pad.resize(padding)
		pad.fill(0)
		bytes.append_array(pad)
	return bytes


static func _append_f32(bytes: PackedByteArray, value: float) -> void:
	var offset := bytes.size()
	bytes.resize(offset + 4)
	bytes.encode_float(offset, value)


static func _append_i32(bytes: PackedByteArray, value: int) -> void:
	var offset := bytes.size()
	bytes.resize(offset + 4)
	bytes.encode_s32(offset, value)


static func _append_u32(bytes: PackedByteArray, value: int) -> void:
	var offset := bytes.size()
	bytes.resize(offset + 4)
	bytes.encode_u32(offset, value & 0xFFFFFFFF)


## Uniform image de stockage (image2D, uimage2D...).
static func image_uniform(binding: int, texture_rid: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture_rid)
	return uniform


## Uniform storage buffer (SSBO).
static func storage_buffer_uniform(binding: int, buffer_rid: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = binding
	uniform.add_id(buffer_rid)
	return uniform


## Uniform buffer (UBO).
static func uniform_buffer_uniform(binding: int, buffer_rid: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	uniform.binding = binding
	uniform.add_id(buffer_rid)
	return uniform


## Texture échantillonnée (sampler2D).
static func sampler_uniform(binding: int, sampler_rid: RID, texture_rid: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(sampler_rid)
	uniform.add_id(texture_rid)
	return uniform


## Renvoie l'uniform set `key`, créé une seule fois pour la durée du contexte.
## Un set devenu invalide (texture libérée entre-temps) est recréé. Les sets
## sont libérés par prepare_for_export() et cleanup().
func get_or_create_uniform_set(key: String, shader_name: String,
		uniforms: Array[RDUniform], set_index: int = 0) -> RID:
	if not rd:
		return RID()
	if uniform_sets.has(key):
		var existing: RID = uniform_sets[key]
		if existing.is_valid() and rd.uniform_set_is_valid(existing):
			return existing
		uniform_sets.erase(key)
	if not shaders.has(shader_name):
		PGLog.error("Uniform set '%s' : shader inconnu '%s'" % [key, shader_name], LOG_TAG)
		return RID()
	var created := rd.uniform_set_create(uniforms, shaders[shader_name], set_index)
	if not created.is_valid():
		PGLog.error("Échec de création de l'uniform set '%s'" % key, LOG_TAG)
		return RID()
	uniform_sets[key] = created
	return created


## Uniform set mis en cache pour la durée du contexte, recréé si l'une des
## ressources liées a changé de RID depuis la création (échange ping-pong,
## texture ou buffer recréé). Évite de recréer un set à chaque dispatch sans
## jamais réutiliser un set périmé.
func get_cached_set(key: String, shader_name: String, uniforms: Array[RDUniform],
		set_index: int = 0) -> RID:
	if not rd:
		return RID()
	var signature := PackedInt64Array()
	for uniform in uniforms:
		signature.append(uniform.binding)
		for bound_rid in uniform.get_ids():
			if not bound_rid.is_valid():
				PGLog.error("Uniform set '%s' : ressource invalide (binding %d)" % [key, uniform.binding], LOG_TAG)
				return RID()
			signature.append(bound_rid.get_id())
	if _set_signatures.get(key, PackedInt64Array()) != signature:
		_forget_cached_set(key)
	var created := get_or_create_uniform_set(key, shader_name, uniforms, set_index)
	if created.is_valid():
		_set_signatures[key] = signature
	return created


## Uniform set d'images mis en cache (voir get_cached_set()). `bindings`
## associe un numéro de binding à un nom de texture (clé de `textures`) ou à
## un RID.
func get_image_set(key: String, shader_name: String, bindings: Dictionary,
		set_index: int = 0) -> RID:
	var binding_ids: Array = bindings.keys()
	binding_ids.sort()
	var uniforms: Array[RDUniform] = []
	for binding_id in binding_ids:
		var entry: Variant = bindings[binding_id]
		var texture_rid: RID = textures.get(entry, RID()) if entry is String or entry is StringName else entry
		if not texture_rid.is_valid():
			PGLog.error("Uniform set '%s' : texture '%s' indisponible" % [key, str(entry)], LOG_TAG)
			return RID()
		uniforms.append(image_uniform(int(binding_id), texture_rid))
	return get_cached_set(key, shader_name, uniforms, set_index)


## Oublie (et libère) un uniform set mis en cache.
func _forget_cached_set(key: String) -> void:
	_set_signatures.erase(key)
	if uniform_sets.has(key):
		var existing: RID = uniform_sets[key]
		uniform_sets.erase(key)
		if existing.is_valid() and rd and rd.uniform_set_is_valid(existing):
			release_rid(existing)


## Uniform set à un seul storage buffer (palette, table de correspondance...).
## Le buffer appartient à l'appelant ; le set est mis en cache sous `key` et
## recréé si le buffer change.
func get_storage_set(key: String, shader_name: String, buffer_rid: RID,
		set_index: int = 0, binding: int = 0) -> RID:
	if not rd or not buffer_rid.is_valid():
		return RID()
	var uniforms: Array[RDUniform] = [storage_buffer_uniform(binding, buffer_rid)]
	return get_cached_set(key, shader_name, uniforms, set_index)


## Ouvre une compute list réutilisable pour plusieurs dispatchs.
func begin_compute() -> PGComputeBatch:
	return PGComputeBatch.new(self)


## Raccourci : un seul dispatch dans sa propre compute list.
func dispatch(shader_name: String, sets: Variant, push_constants: PackedByteArray,
		groups: Vector3i) -> bool:
	var batch := begin_compute()
	batch.dispatch(shader_name, sets, push_constants, groups)
	return batch.end()


## Lecture d'un buffer GPU qui conserve les horodatages : à préférer à un
## appel direct à rd.buffer_get_data() dans les phases.
func read_buffer(buffer_rid: RID, offset_bytes: int = 0, size_bytes: int = 0,
		reason: String = "buffer_readback") -> PackedByteArray:
	if not rd or not buffer_rid.is_valid():
		return PackedByteArray()
	sync_for_cpu(reason)
	var started_usec := Time.get_ticks_usec()
	var data := rd.buffer_get_data(buffer_rid, offset_bytes, size_bytes)
	_after_frame_boundary()
	metrics["readback_count"] = int(metrics.get("readback_count", 0)) + 1
	metrics["readback_time_ms"] = (
		float(metrics.get("readback_time_ms", 0.0))
		+ float(Time.get_ticks_usec() - started_usec) / 1000.0
	)
	metrics["readback_bytes"] = int(metrics.get("readback_bytes", 0)) + data.size()
	return data


## Compute list partagée par plusieurs dispatchs (voir begin_compute()).
class PGComputeBatch extends RefCounted:
	var _gpu: PGGPUContext
	var _list: int = -1
	var _bound_pipeline: RID = RID()
	var dispatch_count: int = 0
	var barrier_count: int = 0
	var failed: bool = false

	func _init(gpu_context: PGGPUContext) -> void:
		_gpu = gpu_context
		if gpu_context == null or gpu_context.rd == null:
			failed = true
			return
		_list = gpu_context.rd.compute_list_begin()

	## `sets` : un RID (set 0) ou un Array de RIDs (index = numéro de set ;
	## un RID invalide laisse ce set inchangé). `push_constants` : vide ou
	## produit par pack_push_constants().
	func dispatch(shader_name: String, sets: Variant, push_constants: PackedByteArray,
			groups: Vector3i) -> PGComputeBatch:
		if failed or _list < 0:
			return self
		if not _gpu.pipelines.has(shader_name):
			PGLog.error("Pipeline introuvable : " + shader_name, PGGPUContext.LOG_TAG)
			failed = true
			return self
		var rd := _gpu.rd
		var pipeline: RID = _gpu.pipelines[shader_name]
		if pipeline != _bound_pipeline:
			rd.compute_list_bind_compute_pipeline(_list, pipeline)
			_bound_pipeline = pipeline
		var set_list: Array = sets if sets is Array else [sets]
		for set_index in range(set_list.size()):
			var set_rid: RID = set_list[set_index]
			if set_rid.is_valid():
				rd.compute_list_bind_uniform_set(_list, set_rid, set_index)
		if not push_constants.is_empty():
			if push_constants.size() % 16 != 0:
				PGLog.error("Push constants de %d octets : multiple de 16 requis (%s)" % [
					push_constants.size(), shader_name
				], PGGPUContext.LOG_TAG)
				failed = true
				return self
			rd.compute_list_set_push_constant(_list, push_constants, push_constants.size())
		rd.compute_list_dispatch(_list, maxi(groups.x, 1), maxi(groups.y, 1), maxi(groups.z, 1))
		dispatch_count += 1
		return self

	## Barrière mémoire : les dispatchs suivants voient les écritures des précédents.
	func barrier() -> PGComputeBatch:
		if not failed and _list >= 0:
			_gpu.rd.compute_list_add_barrier(_list)
			barrier_count += 1
		return self

	## Ferme la compute list et la met en file (sans soumission immédiate).
	func end() -> bool:
		if _list < 0:
			return false
		_gpu.rd.compute_list_end()
		_list = -1
		_gpu.submit_gpu_work()
		_gpu.metrics["batched_dispatches"] = (
			int(_gpu.metrics.get("batched_dispatches", 0)) + dispatch_count
		)
		return not failed
