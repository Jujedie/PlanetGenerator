extends Node

## Internal runtime registered as an autoload by plugin.gd.
## Public game code should use the class_name PlanetGeneratorService facade.
##
## Autoload léger : il ne charge le générateur (pipeline GPU, exporteurs, cache)
## qu'au premier appel, dans planet_generator_service_impl.gd, puis lui transmet
## tout. Aucune signature ne nomme donc une classe de l'add-on : le script
## correspondant serait chargé au démarrage du projet hôte. Les vrais types sont
## indiqués en commentaire.

const IMPL_PATH := "res://addons/planet_generator/runtime/service/planet_generator_service_impl.gd"
const _GPU_WORKER_PATH := "res://addons/planet_generator/runtime/gpu/gpu_generation_worker.gd"

signal job_started(job: RefCounted)  # PlanetGenerationJob
signal job_completed(job: RefCounted, result: RefCounted)  # PlanetGenerationJob, PlanetGenerationResult
signal job_failed(job: RefCounted, error: Dictionary)  # PlanetGenerationJob
signal job_cancelled(job: RefCounted, reason: String)  # PlanetGenerationJob

var _implementation: Node = null


## Vrai si le générateur a déjà été chargé par un premier appel.
func is_implementation_loaded() -> bool:
	return _implementation != null


func _impl() -> Node:
	if _implementation == null:
		_implementation = (load(IMPL_PATH) as GDScript).new()
		_implementation.name = "Implementation"
		_implementation.connect("job_started", job_started.emit)
		_implementation.connect("job_completed", job_completed.emit)
		_implementation.connect("job_failed", job_failed.emit)
		_implementation.connect("job_cancelled", job_cancelled.emit)
		add_child(_implementation)
	return _implementation


func set_log_level(level: Variant) -> void:
	_impl().set_log_level(level)


func get_log_level() -> String:
	return _impl().get_log_level()


func release_gpu_cache() -> bool:
	return _impl().release_gpu_cache()


func get_api_version() -> int:
	return _impl().get_api_version()


func get_version() -> String:
	return _impl().get_version()


func get_capabilities() -> Dictionary:
	return _impl().get_capabilities()


func supports_detailed_local_zones() -> bool:
	return _impl().supports_detailed_local_zones()


func get_template_names() -> Array[String]:
	return _impl().get_template_names()


## Renvoie : PlanetGenerationTemplate.
func create_template(preset_name: String = "Earth-like") -> Resource:
	return _impl().create_template(preset_name)


## Renvoie : PlanetGenerationSpec.
func create_spec(preset_name: String = "Earth-like") -> Resource:
	return _impl().create_spec(preset_name)


## Renvoie : PlanetGenerationJob.
func generate_planet(request: Variant, output_root: String = "", exact_output: bool = false,
		param_overrides: Dictionary = {}) -> RefCounted:
	return _impl().generate_planet(request, output_root, exact_output, param_overrides)


## Renvoie : PlanetGenerationJob.
func get_job(job_id: String) -> RefCounted:
	return _impl().get_job(job_id)


func cancel_job(job_id: String, reason: String = "user") -> bool:
	return _impl().cancel_job(job_id, reason)


func cancel_all(reason: String = "service_shutdown") -> void:
	if _implementation != null:
		_implementation.cancel_all(reason)


## Renvoie : PlanetGenerationSpec.
func load_preset(path: String) -> Resource:
	return _impl().load_preset(path)


## Renvoie : PlanetGenerationResult.
func load_planet(path_or_directory: String) -> RefCounted:
	return _impl().load_planet(path_or_directory)


func query_planet_cell(path_or_directory: String, global_cell: Vector2i,
		include_river_biome: bool = true) -> Dictionary:
	return _impl().query_planet_cell(path_or_directory, global_cell, include_river_biome)


## Renvoie : PGPlanetCache.
func get_planet_cache() -> Node:
	return _impl().get_planet_cache()


## Renvoie : PGPlanetRequest.
## `layers` à null : couches par défaut du cache.
func request_planet(descriptor: RefCounted, layers: Variant = null,
		priority: float = 0.0, options: Dictionary = {}) -> RefCounted:
	return _impl().request_planet(descriptor, layers, priority, options)


## Renvoie : PGPlanetRequest.
func request_planet_preview(descriptor: RefCounted, priority: float = 0.0,
		options: Dictionary = {}) -> RefCounted:
	return _impl().request_planet_preview(descriptor, priority, options)


## Renvoie : PGPlanetRequest.
func request_gas_giant_tiles(descriptor: RefCounted, tiles: Array = [],
		priority: float = 0.0, options: Dictionary = {}) -> RefCounted:
	return _impl().request_gas_giant_tiles(descriptor, tiles, priority, options)


func shutdown() -> void:
	if _implementation != null:
		_implementation.shutdown()
	elif ResourceLoader.has_cached(_GPU_WORKER_PATH):
		# L'application autonome lance le pipeline sans passer par ce service :
		# son worker GPU doit quand même s'arrêter avec le jeu.
		load(_GPU_WORKER_PATH).shutdown()


func _exit_tree() -> void:
	shutdown()
