extends Node

## Lot L5 — infrastructure GPU.
##
## 1. Pipelines persistants : sur un batch de trois générations identiques à
##    752×376, après libération explicite du cache, les suivantes réutilisent
##    tous les shaders et pipelines, leur construction coûte au plus la moitié
##    de celle de la 1re, et le gain total atteint 0,7 s à pilote froid
##    (critère du plan). Les sorties restent identiques.
## 2. Horodatages GPU : le rapport de performance publie un temps GPU pour
##    chaque phase exécutée.
## 3. API de dispatch : deux dispatchs, une barrière et des push constants dans
##    une seule compute list donnent le résultat attendu.
## 4. Journal à niveaux : filtrage et conversion des niveaux.
## 5. Libération explicite : le cache se vide sans laisser de RID valide.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const TEST_SHADER := "res://tests/gpu_infrastructure/dispatch_api_test.glsl"
const BATCH_SIZE := 3
const REQUIRED_GAIN_MS := 700.0
# Phases qui lisent encore un buffer par rd.buffer_get_data() direct : la trame
# terminée hors de PGGPUContext fait perdre des horodatages, la phase est donc
# signalée « partielle » (comportement attendu). À retirer quand la phase passe
# par gpu.read_buffer() (lot propriétaire, puis L14).
const KNOWN_PARTIAL_PHASES := ["base_elevation"]

var _failures: Array[String] = []


func _ready() -> void:
	call_deferred("_run")


func _check(name: String, ok: bool, detail: String = "") -> void:
	print("[L5] %s %s %s" % ["PASS" if ok else "FAIL", name, detail])
	if not ok:
		_failures.append(name)


func _run() -> void:
	_test_logger()
	_test_push_constant_packing()
	_test_batch_reuse_and_gpu_timestamps()
	_test_dispatch_api()
	_test_explicit_release()
	PGGPUContext.shutdown_shared_device()
	print("[L5] failures=", _failures)
	get_tree().quit(0 if _failures.is_empty() else 1)


func _test_logger() -> void:
	var saved := PGLog.get_level()
	_check("log.parse", PGLog.parse_level("debug") == PGLog.Level.DEBUG
		and PGLog.parse_level("WARN") == PGLog.Level.WARNING
		and PGLog.parse_level(0) == PGLog.Level.ERROR
		and PGLog.parse_level("bavard") == -1)
	PGLog.set_level("warning")
	_check("log.filter_warning", PGLog.is_enabled(PGLog.Level.WARNING)
		and not PGLog.is_enabled(PGLog.Level.INFO))
	PGLog.set_level(PGLog.Level.DEBUG)
	_check("log.filter_debug", PGLog.is_enabled(PGLog.Level.DEBUG))
	PGLog.reset_level()
	# Standalone : project.godot règle « info » (sauf surcharge PG_LOG_LEVEL).
	var expected := PGLog.Level.INFO
	if not OS.get_environment(PGLog.ENV_VARIABLE).is_empty():
		expected = PGLog.parse_level(OS.get_environment(PGLog.ENV_VARIABLE))
	_check("log.standalone_default", PGLog.get_level() == expected,
		"niveau=%s" % PGLog.get_level_name())
	PGLog.set_level(saved)


func _test_push_constant_packing() -> void:
	var bytes := PGGPUContext.pack_push_constants([1.5, -2, 4000000000, true, Vector2i(3, 4)])
	_check("push_constants.layout",
		bytes.size() == 32
		and is_equal_approx(bytes.decode_float(0), 1.5)
		and bytes.decode_s32(4) == -2
		and bytes.decode_u32(8) == 4000000000
		and bytes.decode_u32(12) == 1
		and bytes.decode_s32(16) == 3 and bytes.decode_s32(20) == 4
		and bytes.decode_u32(24) == 0 and bytes.decode_u32(28) == 0,
		"taille=%d" % bytes.size())


func _test_batch_reuse_and_gpu_timestamps() -> void:
	# Départ à froid, même si un test précédent du même processus a rempli le cache.
	PGGPUContext.release_persistent_resources()
	var resolution := C.DEFAULT_RESOLUTION
	var elapsed: Array[float] = []
	var setup: Array[float] = []
	var reports: Array[Dictionary] = []
	var hashes: Array[int] = []
	# Même graine pour toutes les générations : seule la présence du cache
	# change d'une génération à l'autre, pas le travail de simulation.
	for index in range(BATCH_SIZE):
		var p := C.params(resolution, {"seed": C.DEFAULT_SEED})
		var started := Time.get_ticks_usec()
		var gpu := PGGPUContext.new(resolution)
		var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
		# Construction = chargement des shaders et création des pipelines.
		setup.append(float(Time.get_ticks_usec() - started) / 1000.0)
		if orchestrator.rd == null:
			_check("batch.setup", false, "RenderingDevice indisponible")
			return
		orchestrator.run_simulation()
		hashes.append(hash(gpu.readback_texture_raw("final_map")))
		orchestrator.cleanup()
		elapsed.append(float(Time.get_ticks_usec() - started) / 1000.0)
		reports.append(orchestrator.last_performance_report.duplicate(true))
	print("[L5] batch elapsed_ms=", elapsed, " setup_ms=", setup)

	var first: Dictionary = reports[0]
	var second: Dictionary = reports[1]
	var shader_count := int(first.get("pipeline_cache_misses", 0))
	_check("pipelines.first_compiles", shader_count > 0 and int(first.get("pipeline_cache_hits", -1)) == 0,
		"compilés=%d" % shader_count)
	_check("pipelines.second_reuses_all",
		int(second.get("pipeline_cache_misses", -1)) == 0
		and int(second.get("pipeline_cache_hits", 0)) == shader_count,
		"hits=%d misses=%d" % [int(second.get("pipeline_cache_hits", 0)), int(second.get("pipeline_cache_misses", 0))])
	# Critères robustes au bruit du chronomètre :
	# 1. Construction (chargement des shaders + création des pipelines) : la
	#    meilleure des générations suivantes coûte au plus la moitié de la 1re.
	#    C'est exactement le travail supprimé par le cache ; il ne dépend pas de
	#    la simulation et l'écart mesuré est d'un ordre de grandeur.
	var best_setup := minf(setup[1], setup[2])
	_check("pipelines.setup_reused", best_setup <= setup[0] * 0.5,
		"construction 1re=%.0f ms, suivantes min=%.0f ms" % [setup[0], best_setup])
	# 2. Génération complète : critère du plan (gain >= 0,7 s) quand le pilote
	#    part à froid (MESA_SHADER_CACHE_DISABLE=true, environ 3,5 s de gain
	#    mesuré). Avec le cache disque de Mesa déjà rempli par les scènes
	#    précédentes (CI), le gain total n'est plus que de quelques centaines
	#    de ms, du même ordre que le bruit : on exige seulement que la meilleure
	#    génération suivante ne soit pas plus lente que la 1re.
	var best_elapsed := minf(elapsed[1], elapsed[2])
	var gain := elapsed[0] - best_elapsed
	var driver_cache_disabled := OS.get_environment("MESA_SHADER_CACHE_DISABLE").to_lower() in ["true", "1", "yes"]
	var required := REQUIRED_GAIN_MS if driver_cache_disabled else 0.0
	_check("pipelines.second_generation_gain", gain >= required,
		"gain=%.0f ms (exigé >= %.0f, cache Mesa %s)" % [
			gain, required, "désactivé" if driver_cache_disabled else "actif"
		])

	# Le cache ne doit rien changer aux résultats : même graine, même carte.
	_check("pipelines.deterministic_with_cache", hashes[1] == hashes[0] and hashes[2] == hashes[0])

	for index in range(reports.size()):
		var timing: Dictionary = reports[index].get("gpu_timing", {})
		var phases: Dictionary = timing.get("phases_ms", {})
		# Chaque phase exécutée (liste de l'orchestrateur) doit avoir un temps GPU.
		var executed: Dictionary = reports[index].get("phase_enqueue_and_cpu_ms", {})
		var missing: Array[String] = []
		for phase_name in executed:
			if phase_name != "total_simulation" and not phases.has(phase_name):
				missing.append(phase_name)
		var total := float(timing.get("total_ms", 0.0))
		var wall := float(reports[index].get("gpu_simulation_wall_ms", 0.0))
		_check("timestamps.run%d.all_phases" % index,
			bool(timing.get("supported", false)) and executed.size() > 5 and missing.is_empty(),
			"phases=%d manquantes=%s" % [executed.size() - 1, missing])
		# Le temps GPU est réel : positif et borné par le temps mur.
		_check("timestamps.run%d.plausible_total" % index, total > 0.0 and total <= wall * 1.05,
			"gpu=%.1f ms mur=%.1f ms" % [total, wall])
		var unexpected_partial: Array = []
		for phase_name in timing.get("partial_phases", []):
			if not KNOWN_PARTIAL_PHASES.has(phase_name):
				unexpected_partial.append(phase_name)
		_check("timestamps.run%d.no_unexpected_partial_phase" % index,
			unexpected_partial.is_empty(),
			"partielles=%s" % [timing.get("partial_phases", [])])
		_check("timestamps.run%d.report_alias" % index,
			reports[index].get("gpu_phase_ms", {}) == phases
			and reports[index].has("phase_enqueue_and_cpu_ms"))
	print("[L5] gpu_phase_ms(run1)=", JSON.stringify(reports[1].get("gpu_phase_ms", {})))


func _test_dispatch_api() -> void:
	var size := Vector2i(40, 24)
	var gpu := PGGPUContext.new(size)
	if gpu.rd == null:
		_check("dispatch.setup", false)
		return
	var ok := gpu.load_compute_shader(TEST_SHADER, "l5_dispatch_test")
	_check("dispatch.shader_loaded", ok)
	if not ok:
		gpu.cleanup()
		return
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	)
	gpu.textures["l5_values"] = gpu.rd.texture_create(format, RDTextureView.new())
	var uniforms: Array[RDUniform] = [PGGPUContext.image_uniform(0, gpu.textures["l5_values"])]
	var set_a := gpu.get_or_create_uniform_set("l5_values", "l5_dispatch_test", uniforms)
	var set_b := gpu.get_or_create_uniform_set("l5_values", "l5_dispatch_test", uniforms)
	_check("dispatch.uniform_set_reused", set_a.is_valid() and set_a == set_b)

	var groups := PGGPUContext.groups_for(size)
	_check("dispatch.groups", groups == Vector3i(3, 2, 1), str(groups))
	var lists_before := int(gpu.metrics.get("queued_compute_lists", 0))
	var batch := gpu.begin_compute()
	batch.dispatch("l5_dispatch_test", [set_a], PGGPUContext.pack_push_constants([2.0, 1.0, 0, size.x]), groups)
	batch.barrier()
	batch.dispatch("l5_dispatch_test", set_a, PGGPUContext.pack_push_constants([3.0, -0.5, 1, size.x]), groups)
	var ended := batch.end()
	_check("dispatch.single_list", ended
		and batch.dispatch_count == 2 and batch.barrier_count == 1
		and int(gpu.metrics.get("queued_compute_lists", 0)) == lists_before + 1)

	var data := gpu.readback_texture_raw("l5_values")
	var values := data.to_float32_array()
	var correct := values.size() == size.x * size.y
	for y in range(size.y):
		for x in range(size.x):
			var expected := (2.0 * float(x) + 1.0) * 3.0 - 0.5
			if not correct or not is_equal_approx(values[y * size.x + x], expected):
				correct = false
				break
	_check("dispatch.results", correct)

	# Dispatch isolé + lecture de buffer via l'API (horodatages préservés).
	gpu.dispatch("l5_dispatch_test", [set_a], PGGPUContext.pack_push_constants([0.0, 7.0, 0, size.x]), groups)
	var buffer := gpu.rd.storage_buffer_create(16, PackedFloat32Array([1, 2, 3, 4]).to_byte_array())
	var read := gpu.read_buffer(buffer, 0, 16).to_float32_array()
	gpu.release_rid(buffer)
	var single := gpu.readback_texture_raw("l5_values").to_float32_array()
	_check("dispatch.single_and_read_buffer",
		read.size() == 4 and read[3] == 4.0 and single.size() > 0 and is_equal_approx(single[5], 7.0))
	gpu.cleanup()


func _test_explicit_release() -> void:
	var stats := PGGPUContext.get_pipeline_cache_stats()
	_check("release.cache_filled", int(stats.get("entries", 0)) > 0, str(stats))
	var cached_rids: Array[RID] = []
	for entry in PGGPUContext._pipeline_cache.values():
		cached_rids.append(entry["pipeline"])
	PGGPUContext.release_persistent_resources()
	var rd := PGGPUContext._shared_rd
	var all_freed := rd != null
	for rid in cached_rids:
		all_freed = all_freed and not rd.compute_pipeline_is_valid(rid)
	_check("release.cache_emptied",
		int(PGGPUContext.get_pipeline_cache_stats().get("entries", -1)) == 0 and all_freed)
