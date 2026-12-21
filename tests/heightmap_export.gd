extends Node

## Lot L13 : export de la hauteur de surface en PNG gris 16 bits (+ JSON de
## décodage) et en EXR float32.
## Critères : heightmap_16.png relue sans perte au mètre près (écart max avec
## geo.r ≤ 0,5 m), heightmap.exr relue à ≤ 1e-3 m, fichiers retenus par les
## presets Complete/Development/Custom seulement, jamais pour une géante
## gazeuse, et exposés par PlanetGenerationResult.

const RESOLUTION := Vector2i(256, 128)
const SEED := 3001918132
const PNG16_TOLERANCE_M := 0.5
const EXR_TOLERANCE_M := 1e-3

var _failures: Array[String] = []


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	_check_catalog_policy()
	_check_stage_plan()
	_check_wide_range_quantization()
	_check_generated_planet()
	if _failures.is_empty():
		print("[HeightmapExport] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[HeightmapExport] " + failure)
		print("[HeightmapExport] FAIL")
		get_tree().quit(1)


func _expect(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _check_catalog_policy() -> void:
	for key in PGExportCatalog.HEIGHTMAP_KEYS:
		for preset in [PGExportCatalog.PRESET_MINIMAL, PGExportCatalog.PRESET_STANDARD]:
			_expect(not PGExportCatalog.should_keep(key, {"export_preset": preset}),
				"%s must not be kept by preset %s" % [key, preset])
		for preset in [PGExportCatalog.PRESET_COMPLETE, PGExportCatalog.PRESET_DEVELOPMENT]:
			_expect(PGExportCatalog.should_keep(key, {"export_preset": preset}),
				"%s must be kept by preset %s" % [key, preset])
		_expect(PGExportCatalog.category_for(key, "x/" + key) == PGExportCatalog.HEIGHTMAP_DIR,
			"%s must be catalogued under heightmaps/" % key)
	var custom := {
		"export_preset": PGExportCatalog.PRESET_CUSTOM,
		"export_enabled_keys": [PGExportCatalog.HEIGHTMAP_16_KEY],
	}
	_expect(PGExportCatalog.should_keep(PGExportCatalog.HEIGHTMAP_16_METADATA_KEY, custom),
		"custom heightmap_16 must keep its JSON companion")
	_expect(not PGExportCatalog.should_keep(PGExportCatalog.HEIGHTMAP_EXR_KEY, custom),
		"custom without heightmap_exr must not keep the EXR")


func _check_stage_plan() -> void:
	var exporter := PGPlanetExporter.new()
	var directory := ProjectSettings.globalize_path("user://heightmap_plan_probe")
	exporter.params = {"planet_type": PGPlanetData.TYPE_TERRAN, "export_preset": PGExportCatalog.PRESET_COMPLETE}
	_expect(bool(exporter._build_export_stage_plan(directory).get("heightmap", false)),
		"complete terran export must plan the heightmap stage")
	exporter.params = {"planet_type": PGPlanetData.TYPE_TERRAN, "export_preset": PGExportCatalog.PRESET_STANDARD}
	_expect(not bool(exporter._build_export_stage_plan(directory).get("heightmap", true)),
		"standard export must skip the heightmap stage")
	exporter.params = {"planet_type": PGPlanetData.TYPE_GAZEUZE, "export_preset": PGExportCatalog.PRESET_DEVELOPMENT}
	_expect(not bool(exporter._build_export_stage_plan(directory).get("heightmap", true)),
		"a gas giant has no relief: no heightmap stage")


## Plage > 65 535 m : pas > 1 m, signalé, erreur bornée par pas / 2.
func _check_wide_range_quantization() -> void:
	var width := 64
	var height := 32
	var heights := PackedFloat32Array()
	heights.resize(width * height)
	for i in range(heights.size()):
		heights[i] = -12000.0 + float(i) * (90000.0 / float(heights.size() - 1)) + sin(float(i)) * 3.0
	var encoded := PGHeightmapCodec.encode_png16(heights, 1, width, height)
	var metadata: Dictionary = encoded.get("metadata", {})
	_expect(bool(metadata.get("step_exceeds_1m", false)), "wide range must flag step_exceeds_1m")
	var step := float(metadata.get("step_m", 0.0))
	_expect(step > 1.0, "wide range must use a step above 1 m (got %f)" % step)
	var decoded := PGHeightmapCodec.decode_png16(encoded.get("png", PackedByteArray()))
	if not bool(decoded.get("ok", false)):
		_failures.append("wide-range PNG decode failed: " + str(decoded.get("reason", "")))
		return
	var image := PGHeightmapCodec.codes_to_image(decoded["values"], width, height, metadata)
	var max_error := 0.0
	for i in range(heights.size()):
		max_error = maxf(max_error, absf(image.get_pixel(i % width, i / width).r - heights[i]))
	print("[HeightmapExport] wide range step=", step, " max_error=", max_error)
	# float32 de l'Image décodée : ~0,004 m d'arrondi à 78 000 m.
	_expect(max_error <= step * 0.5 + 0.01, "wide-range error %f exceeds step/2" % max_error)


func _check_generated_planet() -> void:
	var params := PGParameterSchema.defaults()
	params["seed"] = SEED
	params["resolution"] = RESOLUTION
	params["global_dimensions"] = RESOLUTION
	params["planet_type"] = PGPlanetData.TYPE_TERRAN
	params["avg_precipitation"] = params["global_humidity"]
	params["saltwater_min_size"] = float(params["freshwater_max_size"]) + 1.0
	params["region_iterations"] = RESOLUTION.x * 2
	params["ocean_iterations"] = RESOLUTION.x * 2
	params["large_monolithic_lifecycle"] = false
	# Custom : seulement les sorties de hauteur, pour ne pas payer les ~120 PNG
	# du preset Complete (dont la politique est vérifiée ci-dessus).
	params["export_preset"] = PGExportCatalog.PRESET_CUSTOM
	params["export_enabled_keys"] = [PGExportCatalog.HEIGHTMAP_16_KEY, PGExportCatalog.HEIGHTMAP_EXR_KEY]
	var gpu := PGGPUContext.new(RESOLUTION)
	if gpu == null or gpu.rd == null:
		_failures.append("could not create a RenderingDevice")
		return
	var orchestrator := PGGPUOrchestrator.new(gpu, RESOLUTION, params)
	orchestrator.run_simulation()
	var export_dir := ProjectSettings.globalize_path("user://heightmap_export_test")
	_remove_tree(export_dir)
	var exporter := PGPlanetExporter.new()
	var exported := exporter.export_maps(gpu, export_dir, params)
	var geo := gpu.readback_texture_raw("geo").to_float32_array()
	_expect(geo.size() == RESOLUTION.x * RESOLUTION.y * 4, "geo readback size")

	var png_path := str(exported.get(PGExportCatalog.HEIGHTMAP_16_KEY, ""))
	var json_path := str(exported.get(PGExportCatalog.HEIGHTMAP_16_METADATA_KEY, ""))
	var exr_path := str(exported.get(PGExportCatalog.HEIGHTMAP_EXR_KEY, ""))
	_expect(png_path.ends_with("heightmaps/heightmap_16.png") and FileAccess.file_exists(png_path),
		"heightmap_16.png missing: " + png_path)
	_expect(json_path.ends_with("heightmaps/heightmap_16.json") and FileAccess.file_exists(json_path),
		"heightmap_16.json missing: " + json_path)
	_expect(exr_path.ends_with("heightmaps/heightmap.exr") and FileAccess.file_exists(exr_path),
		"heightmap.exr missing: " + exr_path)
	_expect(not exported.has("final_map") and not exported.has("topographie_map"),
		"custom heightmap-only export must not produce presentation maps")
	if _failures.is_empty() and geo.size() == RESOLUTION.x * RESOLUTION.y * 4:
		_check_png16_file(png_path, json_path, geo)
		_check_exr_file(exr_path, geo)
		_check_catalog_file(export_dir)
		_check_public_api(export_dir, geo)
		_check_stale_removal(gpu, export_dir, params, [png_path, json_path, exr_path])
	orchestrator.cleanup()
	PGGPUContext.shutdown_shared_device()
	_remove_tree(export_dir)


func _check_png16_file(png_path: String, json_path: String, geo: PackedFloat32Array) -> void:
	var bytes := FileAccess.get_file_as_bytes(png_path)
	# En-tête PNG + IHDR lus indépendamment du décodeur.
	_expect(bytes.slice(0, 8) == PackedByteArray([137, 80, 78, 71, 13, 10, 26, 10]), "PNG signature")
	_expect(bytes.slice(12, 16).get_string_from_ascii() == "IHDR", "first chunk must be IHDR")
	_expect(_u32_be(bytes, 16) == RESOLUTION.x and _u32_be(bytes, 20) == RESOLUTION.y, "IHDR dimensions")
	_expect(bytes[24] == 16 and bytes[25] == 0, "IHDR must declare 16-bit greyscale (depth %d, colour %d)" % [bytes[24], bytes[25]])
	_expect(_chunk_crcs_valid(bytes), "every PNG chunk CRC-32 must match (table-driven check)")
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(json_path))
	if not parsed is Dictionary:
		_failures.append("heightmap_16.json is not a JSON object")
		return
	var metadata: Dictionary = parsed
	print("[HeightmapExport] metadata=", metadata)
	_expect(is_equal_approx(float(metadata.get("step_m", 0.0)), 1.0), "a terran planet fits in 65 535 m: step must be 1 m")
	_expect(not bool(metadata.get("step_exceeds_1m", true)), "step_exceeds_1m must be false")
	var decoded := PGHeightmapCodec.decode_png16(bytes)
	if not bool(decoded.get("ok", false)):
		_failures.append("heightmap_16.png decode failed: " + str(decoded.get("reason", "")))
		return
	var values: PackedInt32Array = decoded["values"]
	var h_min := float(metadata["h_min_m"])
	var step := float(metadata["step_m"])
	var max_error := 0.0
	var min_h := INF
	var max_h := -INF
	for i in range(RESOLUTION.x * RESOLUTION.y):
		var expected := geo[i * 4]
		min_h = minf(min_h, expected)
		max_h = maxf(max_h, expected)
		max_error = maxf(max_error, absf(h_min + float(values[i]) * step - expected))
	print("[HeightmapExport] png16 range=[", min_h, ", ", max_h, "] max_error_m=", max_error)
	_expect(max_h - min_h > 100.0, "generated relief is suspiciously flat")
	_expect(max_error <= PNG16_TOLERANCE_M, "heightmap_16 error %f m > %f m" % [max_error, PNG16_TOLERANCE_M])


func _check_exr_file(exr_path: String, geo: PackedFloat32Array) -> void:
	var image := Image.new()
	var error := image.load(exr_path)
	if error != OK:
		_failures.append("heightmap.exr cannot be read back (error %d)" % error)
		return
	_expect(image.get_format() == Image.FORMAT_RF, "heightmap.exr must load as FORMAT_RF (got %d)" % image.get_format())
	_expect(image.get_size() == RESOLUTION, "heightmap.exr dimensions")
	var max_error := _max_image_error(image, geo)
	print("[HeightmapExport] exr max_error_m=", max_error)
	_expect(max_error <= EXR_TOLERANCE_M, "heightmap.exr error %f m > %f m" % [max_error, EXR_TOLERANCE_M])


func _check_catalog_file(export_dir: String) -> void:
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(export_dir.path_join("export_catalog.json")))
	if not parsed is Dictionary:
		_failures.append("export_catalog.json missing")
		return
	var entries: Dictionary = (parsed as Dictionary).get("entries", {})
	for key in PGExportCatalog.HEIGHTMAP_KEYS:
		_expect(entries.has(key) and str(entries[key].get("path", "")).begins_with("heightmaps/"),
			"export_catalog.json must list %s under heightmaps/" % key)


func _check_public_api(export_dir: String, geo: PackedFloat32Array) -> void:
	var result := PlanetGenerationResult.load_existing(export_dir)
	if result == null:
		_failures.append("PlanetGenerationResult.load_existing failed")
		return
	var paths := result.get_heightmap_paths()
	_expect(result.has_heightmap() and paths.has("png16") and paths.has("metadata") and paths.has("exr"),
		"get_heightmap_paths must expose png16/metadata/exr: " + str(paths))
	_expect(is_equal_approx(float(result.get_heightmap_metadata().get("step_m", 0.0)), 1.0),
		"get_heightmap_metadata must expose step_m")
	for map_path in result.display_maps:
		_expect(not map_path.contains("heightmap"), "heightmap data must not be a display map")
	var exr_image := result.load_heightmap_image(true, false)
	var png_image := result.load_heightmap_image(false, false)
	if exr_image == null or png_image == null:
		_failures.append("load_heightmap_image returned null")
		return
	_expect(exr_image.get_format() == Image.FORMAT_RF and png_image.get_format() == Image.FORMAT_RF,
		"load_heightmap_image must return FORMAT_RF images")
	var exr_error := _max_image_error(exr_image, geo)
	var png_error := _max_image_error(png_image, geo)
	print("[HeightmapExport] api exr_error=", exr_error, " png16_error=", png_error)
	_expect(exr_error <= EXR_TOLERANCE_M, "API EXR image error %f" % exr_error)
	_expect(png_error <= PNG16_TOLERANCE_M, "API PNG16 image error %f" % png_error)


## Une réexportation sans ces clés dans le même dossier retire les fichiers
## de hauteur périmés.
func _check_stale_removal(gpu: PGGPUContext, export_dir: String, params: Dictionary,
		paths: Array) -> void:
	var standard_params := params.duplicate(true)
	standard_params["export_enabled_keys"] = []
	standard_params["run_integrity_checks"] = false
	var exporter := PGPlanetExporter.new()
	var exported := exporter.export_maps(gpu, export_dir, standard_params)
	for key in PGExportCatalog.HEIGHTMAP_KEYS:
		_expect(not exported.has(key), "re-export without heightmap keys must not report " + key)
	for path in paths:
		_expect(not FileAccess.file_exists(str(path)), "stale heightmap file not removed: " + str(path))


func _max_image_error(image: Image, geo: PackedFloat32Array) -> float:
	var decoded := image.get_data().to_float32_array()
	if decoded.size() != RESOLUTION.x * RESOLUTION.y:
		return INF
	var max_error := 0.0
	for i in range(decoded.size()):
		max_error = maxf(max_error, absf(decoded[i] - geo[i * 4]))
	return max_error


func _chunk_crcs_valid(bytes: PackedByteArray) -> bool:
	var offset := 8
	while offset + 12 <= bytes.size():
		var length := _u32_be(bytes, offset)
		var crc := _u32_be(bytes, offset + 8 + length)
		if _crc32(bytes.slice(offset + 4, offset + 8 + length)) != crc:
			return false
		offset += 12 + length
	return offset == bytes.size()


func _crc32(data: PackedByteArray) -> int:
	var crc := 0xFFFFFFFF
	for value in data:
		crc ^= value
		for _bit in range(8):
			crc = (crc >> 1) ^ (0xEDB88320 if (crc & 1) != 0 else 0)
	return crc ^ 0xFFFFFFFF


func _u32_be(bytes: PackedByteArray, offset: int) -> int:
	return (bytes[offset] << 24) | (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3]


func _remove_tree(path: String) -> void:
	var directory := DirAccess.open(path)
	if directory == null:
		return
	directory.list_dir_begin()
	var entry := directory.get_next()
	while not entry.is_empty():
		var child := path.path_join(entry)
		if directory.current_is_dir():
			_remove_tree(child)
		else:
			DirAccess.remove_absolute(child)
		entry = directory.get_next()
	directory.list_dir_end()
	DirAccess.remove_absolute(path)
