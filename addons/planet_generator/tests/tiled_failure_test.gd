extends Node

## Une génération tuilée qui échoue doit terminer son job (audit PG-1 : aucun
## signal ne partait, le job restait « en cours » et bloquait le cache et les
## boutons du standalone). L'échec est provoqué comme par un disque refusant
## l'écriture : un fichier occupe la place du dossier `tiled_dataset`.

const ROOT := "user://tiled_failure_test"
const TIMEOUT_MS := 20000

var _failures: Array[String] = []


func _ready() -> void:
	# 1. L'échec est signalé avec sa cause.
	var job := _start_blocked_job("failure")
	await _wait(job)
	_check(job.state == PlanetGenerationJob.State.FAILED, "le job échoué finit en FAILED (état %d)" % job.state)
	_check(str(job.error.get("code", "")) == "dataset_state", "la cause est transmise (%s)" % str(job.error))

	# 2. Un job annulé pendant qu'il échoue finit aussi.
	var cancelled := _start_blocked_job("cancel")
	cancelled.cancel("user")
	await _wait(cancelled)
	_check(cancelled.state == PlanetGenerationJob.State.CANCELLED, "le job annulé finit en CANCELLED (état %d)" % cancelled.state)

	if _failures.is_empty():
		print("Tiled failure: PASS")
	get_tree().quit(0 if _failures.is_empty() else 1)


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
		print("[TiledFailure] FAIL: " + message)


func _start_blocked_job(folder: String) -> PlanetGenerationJob:
	var root := ROOT.path_join(folder)
	DirAccess.make_dir_recursive_absolute(root)
	# Marqueur d'une sortie Planet Generator, pour que le dossier soit accepté.
	for file_name in ["export_catalog.json", "tiled_dataset"]:
		var file := FileAccess.open(root.path_join(file_name), FileAccess.WRITE)
		file.store_string("{}")
		file.close()
	var template := PlanetGenerationTemplate.defaults()
	template.apply_dictionary({"seed": 920001, "planet_radius": 150.0}, false)
	var spec := PlanetGenerationSpec.from_template(template)
	spec.experimental_tiled_generation = true
	spec.output_mode = PlanetGenerationSpec.OUTPUT_EXACT_DIRECTORY
	spec.output_root = root
	return PlanetGeneratorService.generate_planet(spec)


func _wait(job: PlanetGenerationJob) -> void:
	var deadline := Time.get_ticks_msec() + TIMEOUT_MS
	while not job.is_done() and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
