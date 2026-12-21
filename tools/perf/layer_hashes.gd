extends Node

## Outil de non-régression (lot L14) : génère chaque type de planète pour
## plusieurs graines et écrit le SHA-256 de chaque texture GPU conservée.
## Deux arbres de sources produisent le même fichier si et seulement si leurs
## sorties sont identiques à l'octet.
##
##   PG_HASH_OUTPUT  fichier JSON de sortie (défaut user://layer_hashes.json)
##   PG_HASH_SEEDS   graines séparées par des virgules (défaut 12345,2577655122)
##   PG_HASH_SIZE    « LxH » (défaut 256x128)

const DEFAULT_SEEDS := "12345,2577655122"
const TYPES := [0, 1, 2, 3, 4, 5, 6]


func _ready() -> void:
	call_deferred("_run")


func _parameters(resolution: Vector2i, seed_value: int, planet_type: int) -> Dictionary:
	var p := PGParameterSchema.defaults()
	p["seed"] = seed_value
	p["resolution"] = resolution
	p["global_dimensions"] = resolution
	p["planet_radius"] = float(resolution.x) / 5.013256
	p["planet_type"] = planet_type
	p["avg_temperature"] = 15.0
	p["ocean_ratio"] = 60.0
	p["large_monolithic_lifecycle"] = false
	p["global_cell_area_km2"] = PGPlanetGridContract.effective_cell_area_km2(float(p["planet_radius"]), resolution)
	p["saltwater_min_size"] = float(p["freshwater_max_size"]) + 1.0
	p["region_iterations"] = maxi(resolution.x, resolution.y) * 2
	p["ocean_iterations"] = maxi(resolution.x, resolution.y) * 2
	return p


func _run() -> void:
	var seeds_text := OS.get_environment("PG_HASH_SEEDS")
	if seeds_text.is_empty():
		seeds_text = DEFAULT_SEEDS
	var size_text := OS.get_environment("PG_HASH_SIZE")
	var resolution := Vector2i(256, 128)
	if not size_text.is_empty():
		var dims := size_text.split("x")
		resolution = Vector2i(int(dims[0]), int(dims[1]))
	var output_path := OS.get_environment("PG_HASH_OUTPUT")
	if output_path.is_empty():
		output_path = "user://layer_hashes.json"
	var result := {}
	for planet_type in TYPES:
		for seed_text in seeds_text.split(",", false):
			var gpu := PGGPUContext.new(resolution)
			var orchestrator := PGGPUOrchestrator.new(gpu, resolution, _parameters(resolution, int(seed_text), planet_type))
			orchestrator.run_simulation()
			var hashes := {}
			var names: Array = gpu.textures.keys()
			names.sort()
			for texture_name in names:
				if gpu.textures[texture_name].is_valid():
					var ctx := HashingContext.new()
					ctx.start(HashingContext.HASH_SHA256)
					ctx.update(gpu.readback_texture_raw(str(texture_name)))
					hashes[str(texture_name)] = ctx.finish().hex_encode()
			result["t%d_s%s" % [planet_type, seed_text]] = hashes
			orchestrator.cleanup()
			gpu.cleanup()
	var file := FileAccess.open(output_path, FileAccess.WRITE)
	file.store_string(JSON.stringify(result, "  ", true))
	file.close()
	print("[HASH] écrit : ", ProjectSettings.globalize_path(output_path))
	get_tree().quit(0)
