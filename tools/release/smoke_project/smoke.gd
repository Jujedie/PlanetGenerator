extends Node

## Vérification d'installation (lot L15) : l'add-on est copié dans un projet
## vierge, sans tests ni documentation du dépôt. On génère une petite planète
## par l'API publique et on contrôle la sortie. PG_EXPECT_NATIVE=1 exige en
## plus que la bibliothèque native soit chargée.

var _failures: Array[String] = []


func _ready() -> void:
	await _run()


func _run() -> void:
	print("INSTALL_CHECK start, add-on version %s" % PlanetGeneratorService.get_version())
	_check(PlanetGeneratorService.is_runtime_available(), "l'autoload PlanetGeneratorServiceRuntime doit exister")
	_check(PlanetGeneratorService.get_api_version() == 2, "version d'API 2")
	_check(RenderingServer.get_rendering_device() != null, "un RenderingDevice local est nécessaire (Forward+ ou Mobile)")
	var native_loaded := ClassDB.class_exists(&"PGNativeAdmin") and ClassDB.class_exists(&"PGNativeHydrology")
	print("INSTALL_CHECK native=%s" % native_loaded)
	if OS.get_environment("PG_EXPECT_NATIVE") == "1":
		_check(native_loaded, "la bibliothèque native doit être chargée")

	if _failures.is_empty():
		var template := PlanetGeneratorService.create_template("Earth-like")
		template.seed = 20261221
		template.planet_radius = 150.0
		var spec := PlanetGenerationSpec.from_template(template)
		spec.runtime_profile = PlanetGenerationSpec.PROFILE_RUNTIME
		var job := PlanetGeneratorService.generate_planet(spec)
		_check(job != null, "generate_planet() doit renvoyer un job")
		if job != null:
			var result := await job.wait_for_result()
			_check(job.succeeded() and result != null, "la génération doit réussir : %s" % str(job.error))
			if result != null:
				_check(result.get_grid_dimensions() == Vector2i(752, 376), "grille 752×376 pour 150 km")
				_check(result.has_runtime_data(), "données de requête runtime présentes")
				var cell := Vector2i(376, 188)
				_check(not is_nan(result.get_height_at(cell)), "hauteur lisible")
				_check(not is_nan(result.get_temperature_at(cell)), "température lisible")
				_check(not result.get_biome_name_at(cell).is_empty(), "biome lisible")
				_check(result.load_layer_image("final_map") != null, "carte finale chargeable")
				print("INSTALL_CHECK cell height=%.1f m, temperature=%.1f C, biome=%s" % [
					result.get_height_at(cell), result.get_temperature_at(cell), result.get_biome_name_at(cell)])

	if _failures.is_empty():
		print("INSTALL_CHECK PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			printerr("INSTALL_CHECK FAIL: %s" % failure)
		get_tree().quit(1)


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
