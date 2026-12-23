extends Node

## Garde-fou du lot L14 : aucune phase de simulation ne crée d'UBO ni de
## compute list « à la main ». Les paramètres passent par des push constants,
## les uniform sets de textures par le cache du contexte
## (PGGPUContext.get_image_set / get_storage_set / get_cached_set) et les
## dispatchs par PGGPUContext.dispatch() ou begin_compute().
##
## Le test lit les sources : il n'a pas besoin de GPU. Les géantes gazeuses
## (phase gas_giant, lot L16) et les exports (exporter, cartographic_renderer)
## ne sont pas encore migrés et restent hors du périmètre.

const PHASE_DIR := "res://addons/planet_generator/runtime/gpu/phases"
const SHADER_DIR := "res://addons/planet_generator/runtime/shaders/compute"
const EXTRA_FILES := [
	"res://addons/planet_generator/runtime/io/tiled_phase_gpu_runner.gd",
	"res://addons/planet_generator/runtime/gpu/orchestrator.gd",
]
const EXEMPT_FILES := ["gas_giant_phase.gd"]
const FORBIDDEN_IN_PHASES := [
	"uniform_buffer_create",
	"UNIFORM_TYPE_UNIFORM_BUFFER",
	"uniform_buffer_uniform",
	"compute_list_begin",
	"compute_list_dispatch",
]
## Shaders des phases migrées : leurs paramètres sont des push constants.
const PUSH_CONSTANT_SHADERS := [
	"atmosphere_climat/ice_caps.glsl", "atmosphere_climat/clouds.glsl",
	"biome/biome_classify.glsl", "biome/biome_compete.glsl",
	"ocean_region/ocean_region_finalize.glsl", "ocean_region/ocean_region_seed_placement.glsl",
	"region/region_finalize.glsl", "region/region_seed_placement.glsl",
	"final_map.glsl", "topographie/base_elevation.glsl", "topographie/cratering.glsl",
	"topographie/crust_age_finalize.glsl", "topographie/crust_age_jfa.glsl",
	"water/water_fill.glsl", "water/river_classify.glsl", "water/river_sources.glsl",
	"water/river_type_assign.glsl",
	"tiled_global/tiled_detail_field.glsl", "tiled_global/tiled_detail_flow.glsl",
	"tiled_global/tiled_detail_categorical.glsl",
]


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var failures: Array[String] = []
	var files: Array[String] = []
	var dir := DirAccess.open(PHASE_DIR)
	if dir == null:
		push_error("[GpuDispatchHygiene] dossier introuvable : %s" % PHASE_DIR)
		get_tree().quit(1)
		return
	for file_name in dir.get_files():
		if file_name.ends_with(".gd") and not EXEMPT_FILES.has(file_name):
			files.append(PHASE_DIR.path_join(file_name))
	for extra in EXTRA_FILES:
		files.append(extra)
	for path in files:
		var source := FileAccess.get_file_as_string(path)
		if source.is_empty():
			failures.append("%s : fichier illisible" % path)
			continue
		var lines := source.split("\n")
		for index in range(lines.size()):
			var line := lines[index].strip_edges()
			if line.begins_with("#"):
				continue
			for token in FORBIDDEN_IN_PHASES:
				if line.contains(token):
					failures.append("%s:%d : « %s » interdit (utiliser l'API de dispatch du contexte)" % [
						path.get_file(), index + 1, token])
	for relative in PUSH_CONSTANT_SHADERS:
		var shader := FileAccess.get_file_as_string(SHADER_DIR.path_join(relative))
		if shader.is_empty():
			failures.append("%s : shader illisible" % relative)
		elif not shader.contains("layout(push_constant, std430) uniform"):
			failures.append("%s : le bloc de paramètres n'est pas un push constant" % relative)
		elif shader.contains("std140) uniform"):
			failures.append("%s : UBO std140 résiduel" % relative)
	for failure in failures:
		push_error("[GpuDispatchHygiene] %s" % failure)
	print("[GpuDispatchHygiene] %d fichiers de phases, %d shaders vérifiés, %d écart(s)" % [
		files.size(), PUSH_CONSTANT_SHADERS.size(), failures.size()])
	get_tree().quit(1 if not failures.is_empty() else 0)
