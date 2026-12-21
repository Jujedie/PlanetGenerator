extends Node

## Lot L4 (fast export): every GPU export conversion must reproduce its CPU
## reference within a small tolerance (cartographic map, topology overlay,
## plates and plate borders), the row-based grid overlay must equal the
## per-pixel grid rule exactly, and the sampled integrity mode must agree with
## the exhaustive one on a valid planet.
## Tolerance: GDScript works in double precision and the shader in float, so a
## contour or a rounding step may move on a few pixels.

const MAX_CHANNEL_DELTA := 2
const MAX_DIFFERENT_PIXEL_RATIO := 0.002

var _failures: Array[String] = []


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	_check_grid_overlay(Vector2i(256, 128), PGCartographicRenderer.VIEW_PLANET)
	_check_grid_overlay(Vector2i(300, 150), PGCartographicRenderer.VIEW_REGIONAL)
	_check_gpu_matches_cpu(PGPlanetData.TYPE_TERRAN, 3001918132)
	_check_gpu_matches_cpu(PGPlanetData.TYPE_NO_ATMOS, 616988363)
	if _failures.is_empty():
		print("[ExportCartographyGPU] PASS")
		get_tree().quit(0)
	else:
		for failure in _failures:
			push_error("[ExportCartographyGPU] " + failure)
		get_tree().quit(1)


func _check_grid_overlay(dimensions: Vector2i, view: String) -> void:
	var palette := PGCartographicPalette.load_palette()
	var rendered := PGCartographicRenderer.render_grid_overlay(dimensions, palette, {
		"view": view, "alpha": 166,
	})
	var image: Image = rendered["image"]
	var mismatches := 0
	var grid_pixels := 0
	for y in range(dimensions.y):
		for x in range(dimensions.x):
			var expected := PGCartographicRenderer._is_coordinate_grid(x, y, dimensions, view)
			var actual := image.get_pixel(x, y).a8 != 0
			if expected:
				grid_pixels += 1
			if expected != actual:
				mismatches += 1
	print("[ExportCartographyGPU] grid ", view, " ", dimensions, " grid_pixels=", grid_pixels,
		" mismatches=", mismatches)
	if mismatches != 0 or grid_pixels == 0:
		_failures.append("grid overlay %s differs from the per-pixel rule (%d pixels)" % [view, mismatches])


func _check_gpu_matches_cpu(planet_type: int, seed_value: int) -> void:
	var radius := 150.0
	var dimensions := PGPlanetGridContract.logical_dimensions(radius)
	var params := PGParameterSchema.defaults()
	params["seed"] = seed_value
	params["resolution"] = dimensions
	params["global_dimensions"] = dimensions
	params["planet_radius"] = radius
	params["planet_type"] = planet_type
	params["avg_precipitation"] = params["global_humidity"]
	params["saltwater_min_size"] = float(params["freshwater_max_size"]) + 1.0
	params["region_iterations"] = dimensions.x * 2
	params["ocean_iterations"] = dimensions.x * 2
	params["large_monolithic_lifecycle"] = false
	var gpu := PGGPUContext.new(dimensions)
	var orchestrator := PGGPUOrchestrator.new(gpu, dimensions, params)
	orchestrator.run_simulation()
	gpu.sync_for_cpu("cartography_test")
	var shaders := {
		PGCartographicRenderer.GPU_SHADER_NAME: PGCartographicRenderer.GPU_SHADER_PATH,
		"export_topology": "res://addons/planet_generator/runtime/shaders/compute/export/export_topology.glsl",
		"export_plates": "res://addons/planet_generator/runtime/shaders/compute/export/export_plates.glsl",
	}
	for shader_name in shaders:
		if not gpu.load_compute_shader(shaders[shader_name], shader_name):
			_failures.append("%s failed to compile" % shader_name)
			orchestrator.cleanup()
			gpu.cleanup()
			return
	_check_exporter_conversions(gpu, params, dimensions, planet_type)
	_check_integrity_modes(gpu, params, planet_type)
	var palette := PGCartographicPalette.load_palette()
	var waterless := planet_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]
	var options := {
		"view": PGCartographicRenderer.VIEW_PLANET,
		"waterless_surface": waterless,
		"markers": [{"label": "A", "longitude_deg": 12.0, "latitude_deg": 34.0}],
	}
	var sea_level := float(params.get("sea_level", 0.0))
	var gpu_result := PGCartographicRenderer.render_full_map_gpu(gpu, radius, sea_level, palette, options)
	var geo := gpu.readback_texture_raw("geo")
	var water := gpu.readback_texture_raw("water_mask")
	var biome := gpu.readback_texture_raw("biome_id")
	var cpu_result := PGCartographicRenderer.render_full_map(
		geo, water, biome, dimensions, radius, sea_level, palette, options
	)
	orchestrator.cleanup()
	gpu.cleanup()
	if gpu_result.is_empty() or cpu_result.is_empty():
		_failures.append("type %d: a renderer returned nothing (gpu=%s cpu=%s)" % [
			planet_type, not gpu_result.is_empty(), not cpu_result.is_empty()])
		return
	var gpu_bytes: PackedByteArray = (gpu_result["image"] as Image).get_data()
	var cpu_bytes: PackedByteArray = (cpu_result["image"] as Image).get_data()
	if gpu_bytes.size() != cpu_bytes.size():
		_failures.append("type %d: image sizes differ" % planet_type)
		return
	var different := 0
	var max_delta := 0
	for pixel in range(gpu_bytes.size() / 4):
		var pixel_delta := 0
		for channel in range(4):
			var offset := pixel * 4 + channel
			pixel_delta = maxi(pixel_delta, absi(int(gpu_bytes[offset]) - int(cpu_bytes[offset])))
		if pixel_delta > MAX_CHANNEL_DELTA:
			different += 1
		max_delta = maxi(max_delta, pixel_delta)
	var ratio := float(different) / float(gpu_bytes.size() / 4)
	print("[ExportCartographyGPU] type=", planet_type, " ", dimensions,
		" pixels_beyond_tolerance=", different, " ratio=", ratio, " max_delta=", max_delta,
		" labels=", gpu_result["labels"].size())
	if ratio > MAX_DIFFERENT_PIXEL_RATIO:
		_failures.append("type %d: %.4f%% pixels differ by more than %d" % [
			planet_type, ratio * 100.0, MAX_CHANNEL_DELTA])
	if gpu_result["labels"] != cpu_result["labels"]:
		_failures.append("type %d: marker labels differ" % planet_type)


func _check_exporter_conversions(gpu: PGGPUContext, params: Dictionary,
		dimensions: Vector2i, planet_type: int) -> void:
	var exporter := PGPlanetExporter.new()
	exporter.params = params.duplicate(true)
	exporter.params["export_preset"] = PGExportCatalog.PRESET_DEVELOPMENT
	var width := dimensions.x
	var height := dimensions.y
	# Topology overlay and relative elevation range.
	var gpu_topology := exporter._render_topology_gpu(gpu, width, height)
	var geo_values := gpu.readback_texture_raw("geo").to_float32_array()
	var sea_level := float(params.get("sea_level", 0.0))
	var relative := PackedFloat32Array()
	relative.resize(width * height)
	var minimum := INF
	var maximum := -INF
	for i in range(width * height):
		relative[i] = geo_values[i * 4] - sea_level
		minimum = minf(minimum, relative[i])
		maximum = maxf(maximum, relative[i])
	if gpu_topology.is_empty():
		_failures.append("type %d: GPU topology returned nothing" % planet_type)
	else:
		var cpu_overlay := exporter._build_topology_overlay(relative, width, height)
		_compare_images("topology type %d" % planet_type, gpu_topology["overlay"], cpu_overlay)
		var gpu_range: Vector2 = gpu_topology["range"]
		if not is_equal_approx(gpu_range.x, minimum) or not is_equal_approx(gpu_range.y, maximum):
			_failures.append("type %d: elevation range %s differs from %s" % [
				planet_type, gpu_range, Vector2(minimum, maximum)])
	# Plates and plate borders.
	var out_gpu := "user://l4_plates_gpu"
	var out_cpu := "user://l4_plates_cpu"
	DirAccess.make_dir_recursive_absolute(out_gpu)
	DirAccess.make_dir_recursive_absolute(out_cpu)
	var gpu_plates := exporter._export_plates_map_gpu(gpu, out_gpu, width, height)
	var cpu_plates := exporter._export_plates_map(gpu.readback_texture_raw("plates"), out_cpu, width, height)
	exporter._flush_png_jobs()
	if not bool(gpu_plates.get("ok", false)):
		_failures.append("type %d: GPU plates export failed" % planet_type)
		return
	var gpu_files: Dictionary = gpu_plates["files"]
	for key in ["plaques_map", "plaques_bordures_map"]:
		if not gpu_files.has(key) or not cpu_plates.has(key):
			_failures.append("type %d: %s missing" % [planet_type, key])
			continue
		_compare_images("%s type %d" % [key, planet_type],
			Image.load_from_file(gpu_files[key]), Image.load_from_file(cpu_plates[key]))


func _check_integrity_modes(gpu: PGGPUContext, params: Dictionary, planet_type: int) -> void:
	var results := {}
	for mode in [PGExportCatalog.INTEGRITY_EXHAUSTIVE, PGExportCatalog.INTEGRITY_SAMPLED]:
		var mode_params := params.duplicate(true)
		mode_params["integrity_mode"] = mode
		var report := PGPlanetIntegrityChecker.run(gpu, mode_params, {})
		results[mode] = report
		print("[ExportCartographyGPU] integrity type=", planet_type, " mode=", mode,
			" result=", report["result"], " runtime_ms=", snappedf(float(report["runtime_ms"]), 0.1))
	var exhaustive: Dictionary = results[PGExportCatalog.INTEGRITY_EXHAUSTIVE]
	var sampled: Dictionary = results[PGExportCatalog.INTEGRITY_SAMPLED]
	# No file was exported here, so the two export checks fail in both modes; every
	# check must reach the same status in both modes.
	var exhaustive_status := {}
	for check in exhaustive["checks"]:
		exhaustive_status[check["id"]] = check["status"]
	for check in sampled["checks"]:
		if exhaustive_status.get(check["id"], "") != check["status"]:
			_failures.append("type %d: %s is %s sampled but %s exhaustive" % [
				planet_type, check["id"], check["status"], exhaustive_status.get(check["id"], "absent")])
		elif check["status"] == "FAIL" and not check["id"] in ["exports.files", "hydrology.river_export_consistency"]:
			_failures.append("type %d: %s fails on a valid planet" % [planet_type, check["id"]])
	if str(sampled["metrics"].get("mode", "")) != PGExportCatalog.INTEGRITY_SAMPLED:
		_failures.append("type %d: sampled mode not reported" % planet_type)
	var again := PGPlanetIntegrityChecker.run(gpu, _with_mode(params, PGExportCatalog.INTEGRITY_SAMPLED), {})
	if JSON.stringify(again["checks"]) != JSON.stringify(sampled["checks"]):
		_failures.append("type %d: sampled integrity is not deterministic" % planet_type)


func _with_mode(params: Dictionary, mode: String) -> Dictionary:
	var copy := params.duplicate(true)
	copy["integrity_mode"] = mode
	return copy


func _compare_images(label: String, gpu_image: Image, cpu_image: Image) -> void:
	if gpu_image == null or cpu_image == null or gpu_image.get_size() != cpu_image.get_size():
		_failures.append("%s: images missing or of different sizes" % label)
		return
	if gpu_image.get_format() != Image.FORMAT_RGBA8:
		gpu_image.convert(Image.FORMAT_RGBA8)
	if cpu_image.get_format() != Image.FORMAT_RGBA8:
		cpu_image.convert(Image.FORMAT_RGBA8)
	var a := gpu_image.get_data()
	var b := cpu_image.get_data()
	var different := 0
	for pixel in range(a.size() / 4):
		for channel in range(4):
			if absi(int(a[pixel * 4 + channel]) - int(b[pixel * 4 + channel])) > MAX_CHANNEL_DELTA:
				different += 1
				break
	var ratio := float(different) / float(a.size() / 4)
	print("[ExportCartographyGPU] ", label, " pixels_beyond_tolerance=", different, " ratio=", ratio)
	if ratio > MAX_DIFFERENT_PIXEL_RATIO:
		_failures.append("%s: %.4f%% pixels differ" % [label, ratio * 100.0])
