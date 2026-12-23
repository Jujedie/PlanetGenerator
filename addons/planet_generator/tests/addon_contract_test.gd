extends Node

var _failures: Array[String] = []

func _ready() -> void:
    _test_lazy_autoload()
    _check(PlanetGeneratorService.get_api_version() == 2, "API version must be 2")
    _check(PlanetGeneratorService.is_runtime_available(), "PlanetGeneratorServiceRuntime autoload must be available")
    _check(PlanetGeneratorService.get_runtime() != null, "public PlanetGeneratorService facade must resolve its runtime")
    _check(not PlanetGeneratorService.get_version().is_empty(), "addon version must be present")
    _check(PGAddonInfo.UPSTREAM_VERSION == PGAddonInfo.VERSION, "add-on and standalone core must report the same version")

    if RenderingServer.get_rendering_device() == null:
        print("[Planet Generator Addon] WARNING: no global RenderingDevice. Contract tests can pass, but GPU generation requires Forward+ or Mobile rather than Compatibility.")

    var capabilities := PlanetGeneratorService.get_capabilities()
    _check(bool(capabilities.get("planet_generation", false)), "planet generation capability")
    _check(bool(capabilities.get("serializable_templates", false)), "template capability")
    _check(bool(capabilities.get("standalone_preset_import", false)), "standalone preset import capability")
    _check(bool(capabilities.get("exact_output_directory", false)), "exact output directory capability")
    _check(bool(capabilities.get("typed_cell_queries", false)), "typed cell-query capability")
    _check(bool(capabilities.get("runtime_query_data", false)), "runtime query-data capability")
    _check(bool(capabilities.get("direct_path_cell_query", false)), "direct path cell-query capability")
    _check(not bool(capabilities.get("network_service", true)), "network service must remain disabled")

    # Regression test for addon.6: prepare_for_export() used to release the
    # authoritative RGBA32F climate texture before PGRuntimeDataWriter could
    # persist temperature_c and precipitation.
    _check(PGGPUContext.TERRESTRIAL_EXPORT_TEXTURES.has("climate"),
        "climate texture must survive prepare_for_export for runtime query-data export")

    var template := PlanetGeneratorService.create_template("Earth-like")
    _check(template != null, "Earth-like template must be available")
    template.planet_name = "Contract Test"
    template.seed = 42
    var validation := template.validation_report()
    _check(bool(validation.get("ok", false)), "default preset must validate")

    var json_path := "user://planet_generator_addon_contract_template.json"
    _check(template.save_json(json_path) == OK, "template JSON save")
    var loaded := PlanetGenerationTemplate.load_json(json_path)
    _check(loaded != null, "template JSON load")
    if loaded != null:
        _check(loaded.seed == 42, "template seed JSON round-trip")
        _check(loaded.planet_name == "Contract Test", "template name JSON round-trip")
    DirAccess.remove_absolute(json_path)

    # Standalone 3.x compatibility: the standalone stores canonical values at
    # the JSON root and keeps export policy in _ui.
    var standalone_path := "user://planet_generator_addon_contract.planetGeneratorParam"
    var standalone_payload := template.to_dictionary()
    standalone_payload["seed"] = 1337
    standalone_payload["planet_name"] = "Standalone Import"
    standalone_payload["_meta"] = {"version": 2, "name": "Standalone Contract"}
    standalone_payload["_ui"] = {"export_preset": "complete"}
    var standalone_file := FileAccess.open(standalone_path, FileAccess.WRITE)
    _check(standalone_file != null, "standalone preset fixture creation")
    if standalone_file != null:
        standalone_file.store_string(JSON.stringify(standalone_payload, "\t"))
        standalone_file.close()
    var imported_spec := PlanetGeneratorService.load_preset(standalone_path)
    _check(imported_spec != null, "standalone .planetGeneratorParam import")
    if imported_spec != null:
        _check(imported_spec.template != null, "standalone import template")
        _check(imported_spec.template.seed == 1337, "standalone import seed")
        _check(imported_spec.template.planet_name == "Standalone Import", "standalone import planet name")
        _check(imported_spec.export_preset == "complete", "standalone export preset preservation")
        imported_spec.output_root = "user://planet_generator_contract/exact"
        imported_spec.output_mode = PlanetGenerationSpec.OUTPUT_EXACT_DIRECTORY
        var imported_compiled := imported_spec.compile()
        _check(bool(imported_compiled.get("ok", false)), "imported standalone spec must compile")
    DirAccess.remove_absolute(standalone_path)

    # Validate the exact real preset bundled with this development package.
    _test_real_standalone_preset_contract()

    var spec := PlanetGenerationSpec.from_template(template)
    spec.runtime_profile = PlanetGenerationSpec.PROFILE_RUNTIME
    var compiled := spec.compile()
    _check(bool(compiled.get("ok", false)), "spec must compile")
    if bool(compiled.get("ok", false)):
        var params: Dictionary = compiled["params"]
        _check(params.get("resolution", Vector2i.ZERO) is Vector2i, "compiled resolution type")
        _check(str(params.get("projection", "")) == PGPlanetGridContract.PROJECTION_ID, "grid projection contract")
        _check(str(params.get("cartography_palette_path", "")).begins_with("res://addons/planet_generator/"), "addon-local palette path")
        _check(bool(params.get("export_runtime_query_data", false)), "runtime query data enabled by default")

    _test_runtime_query_contract()
    _test_runtime_channel_extraction()
    _test_cloud_source_reduction()

    var shader_paths := [
        "res://addons/planet_generator/runtime/shaders/compute/topographie/base_elevation.glsl",
        "res://addons/planet_generator/runtime/shaders/compute/final_map.glsl",
        "res://addons/planet_generator/runtime/shaders/compute/export/export_final_map.glsl",
        "res://addons/planet_generator/runtime/shaders/compute/water/disabled_hydrology_clear.glsl",
    ]
    for shader_path in shader_paths:
        _check(FileAccess.file_exists(shader_path), "shader exists: %s" % shader_path)

    if _failures.is_empty():
        print("[Planet Generator Addon] contract smoke test: PASS")
        get_tree().quit(0)
    else:
        for failure in _failures:
            push_error("[Planet Generator Addon] " + failure)
        get_tree().quit(1)



## The autoload must not load the generator before its first use, and must
## forward every public method and signal of the implementation.
func _test_lazy_autoload() -> void:
    var runtime := PlanetGeneratorService.get_runtime()
    _check(runtime != null, "runtime autoload")
    if runtime == null:
        return
    _check(not runtime.is_implementation_loaded(), "generator not loaded at startup")
    var received: Array = []
    var on_failed := func(job: PlanetGenerationJob, error: Dictionary) -> void: received.append([job.id, error])
    runtime.job_failed.connect(on_failed)
    _check(runtime.get_job("absent") == null, "first call reaches the implementation")
    _check(runtime.is_implementation_loaded(), "generator loaded by the first call")
    var implementation: Node = runtime.get_child(0)
    implementation.job_failed.emit(PlanetGenerationJob.new(), {"code": "test"})
    _check(received.size() == 1 and received[0][1] == {"code": "test"}, "implementation signals are forwarded")
    runtime.job_failed.disconnect(on_failed)

    var shell_methods := {}
    for method in (runtime.get_script() as Script).get_script_method_list():
        shell_methods[method["name"]] = method
    for method in (implementation.get_script() as Script).get_script_method_list():
        var method_name := str(method["name"])
        if method_name.begins_with("_") or method_name.begins_with("@"):
            continue
        _check(shell_methods.has(method_name), "autoload forwards %s()" % method_name)
        if shell_methods.has(method_name):
            _check((shell_methods[method_name]["args"] as Array).size() == (method["args"] as Array).size()
                and (shell_methods[method_name]["default_args"] as Array).size() == (method["default_args"] as Array).size(),
                "autoload %s() has the same arguments" % method_name)
    for signal_info in (implementation.get_script() as Script).get_script_signal_list():
        _check(runtime.has_signal(signal_info["name"]), "autoload forwards signal %s" % signal_info["name"])


## Each raw layer holds the exact bytes of its source channel.
func _test_runtime_channel_extraction() -> void:
    var root := "user://planet_generator_addon_channel_contract"
    PGRuntimeDataWriter.remove_existing(root)
    DirAccess.make_dir_recursive_absolute(root)
    var values := PackedFloat32Array([0.0, -0.0, 1.0e-30, -273.15, 12345.678, 1.0e-42, 0.1, -7.25])
    var dimensions := Vector2i(7, 3)
    var cells := dimensions.x * dimensions.y
    var climate := PackedFloat32Array()
    var physics := PackedFloat32Array()
    var petroleum := PackedByteArray()
    for index in range(cells * 4):
        climate.append(values[(index * 5) % values.size()] * float(1 + index % 3))
        physics.append(values[(index * 3 + 1) % values.size()] * float(1 + index % 5))
        petroleum.append((index * 37) % 256)
    var writer := PGRuntimeDataWriter.new()
    _check(writer.begin(root, dimensions, {"runtime_query_layers": [
        "wind_ms", "precipitation_mm", "seasonal_amplitude_c", "precipitable_water_mm",
        "vertical_motion_cm_s", "temperature_c", "petroleum",
    ]}), "channel writer begin")
    _check(writer.write_climate_from_rgba32f(climate.to_byte_array()), "climate channels")
    _check(writer.write_climate_physics_from_rgba32f(climate.to_byte_array(), physics.to_byte_array()), "physics channels")
    _check(writer.write_petroleum_from_rgba8(petroleum), "petroleum channel")
    var manifest: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(writer.finish()))
    var layers: Dictionary = manifest["layers"]
    _check(not layers.has("precipitation"), "a layer that was not requested is not written")
    var wind := PackedFloat32Array()
    var alpha := PackedByteArray()
    for index in range(cells):
        wind.append(climate[index * 4 + 2])
        wind.append(-climate[index * 4 + 3])
        alpha.append(petroleum[index * 4 + 3])
    var expected := {"wind_ms": wind.to_byte_array(), "petroleum": alpha,
        "temperature_c": _channel(climate, 0)}
    var physics_keys := ["precipitation_mm", "seasonal_amplitude_c", "precipitable_water_mm", "vertical_motion_cm_s"]
    for channel in range(4):
        expected[physics_keys[channel]] = _channel(physics, channel)
    for key in expected:
        _check(layers.has(key) and FileAccess.get_file_as_bytes(root.path_join(str(layers[key]["path"]))) == expected[key],
            "exact bytes of layer %s" % key)
    PGRuntimeDataWriter.remove_existing(root)


func _channel(values: PackedFloat32Array, channel: int) -> PackedByteArray:
    var result := PackedFloat32Array()
    for index in range(channel, values.size(), 4):
        result.append(values[index])
    return result.to_byte_array()


func _test_cloud_source_reduction() -> void:
    var water := Image.create_empty(64, 32, false, Image.FORMAT_L8)
    for y in range(32):
        for x in range(64):
            water.set_pixel(x, y, Color8([0, 2][(x + y) % 2], 0, 0))
    var reduced := PGCloudSimulator._reduce(water, Vector2i(20, 10), true)
    _check(reduced.get_size() == Vector2i(20, 10), "water type reduced to the requested size")
    _check(not reduced.get_data().has(1), "land and fresh water never average to sea")
    var field := Image.create_empty(64, 32, false, Image.FORMAT_RF)
    field.fill(Color(12.5, 0.0, 0.0))
    var small := PGCloudSimulator._reduce(field, Vector2i(20, 10))
    _check(small.get_size() == Vector2i(20, 10) and is_equal_approx(small.get_pixel(3, 3).r, 12.5), "continuous field reduced")
    _check(PGCloudSimulator._reduce(small, Vector2i(1024, 512)) == small, "a small field is kept as is")


func _test_real_standalone_preset_contract() -> void:
    var real_preset_path := "res://addons/planet_generator/tests/fixtures/test.planetGeneratorParam"
    _check(FileAccess.file_exists(real_preset_path), "real uploaded standalone preset fixture exists")
    var spec := PlanetGeneratorService.load_preset(real_preset_path)
    _check(spec != null, "real uploaded .planetGeneratorParam import")
    if spec == null:
        return
    _check(spec.template != null, "real uploaded preset template")
    if spec.template == null:
        return
    _check(is_equal_approx(spec.template.avg_temperature, 21.0), "real preset avg_temperature")
    _check(is_equal_approx(spec.template.planet_radius, 150.0), "real preset radius")
    _check(spec.template.planet_type == 0, "real preset Terran planet type")
    _check(is_equal_approx(spec.template.ocean_ratio, 55.0), "real preset ocean ratio")
    _check(spec.template.seed == 0, "real preset preserves seed=0 random-seed request")
    # The fixture predates lot L3: its erosion keys are ignored, not imported.
    var real_values := spec.template.to_dictionary()
    for retired_key in PGParameterSchema.RETIRED_KEYS:
        _check(not real_values.has(retired_key), "retired key %s ignored on import" % retired_key)
    var oversized_seed := PlanetGenerationTemplate.new()
    oversized_seed.apply_dictionary({"seed": 1000000000000}, false)
    _check(oversized_seed.seed == PGParameterSchema.SEED_MAX, "seed bounded to 2^32-1 on raw import")
    _check(spec.export_preset == "standard", "real preset preserves standalone export policy")
    var compiled := spec.compile()
    _check(bool(compiled.get("ok", false)), "real uploaded preset compiles")
    if bool(compiled.get("ok", false)):
        var params: Dictionary = compiled.get("params", {}) as Dictionary
        _check(params.get("resolution", Vector2i.ZERO) == Vector2i(752, 376), "real preset canonical 752x376 dimensions")
        _check(int(params.get("seed", 0)) != 0, "real preset resolves seed=0 to a concrete generation seed")
        _check(str(params.get("export_preset", "")) == "standard", "real preset compiled export policy")


func _test_runtime_query_contract() -> void:
    var root := "user://planet_generator_addon_runtime_contract"
    PGRuntimeDataWriter.remove_existing(root)
    DirAccess.make_dir_recursive_absolute(root)

    var dimensions := Vector2i(2, 1)
    var writer := PGRuntimeDataWriter.new()
    _check(writer.begin(root, dimensions, {
        "sea_level": 20.0,
        "planet_type": 0,
        "projection": PGPlanetGridContract.PROJECTION_ID,
    }), "runtime writer begin")

    var geo := PackedByteArray()
    geo.resize(2 * 16)
    geo.encode_float(0, 120.0)
    geo.encode_float(16, -30.0)
    _check(writer.write_height_from_geo(geo), "runtime height write")

    var climate := PackedByteArray()
    climate.resize(2 * 16)
    climate.encode_float(0, 12.5)
    climate.encode_float(4, 0.7)
    climate.encode_float(16, -2.0)
    climate.encode_float(20, 0.2)
    _check(writer.write_climate_from_rgba32f(climate), "runtime climate write")

    var biome := PackedByteArray()
    biome.resize(8)
    biome.encode_u32(0, 0)
    biome.encode_u32(4, 1)
    _check(writer.write_u32_layer("biome_id", "biome_id.r32ui", biome, "contract"), "runtime biome write")

    var river := PackedByteArray()
    river.resize(8)
    river.encode_u32(0, 0xFFFFFFFF)
    river.encode_u32(4, 0xFFFFFFFF)
    _check(writer.write_u32_layer("river_biome_id", "river_biome_id.r32ui", river, "contract"), "runtime river biome write")

    var water := PackedByteArray()
    water.resize(2)
    water[0] = 0
    water[1] = 1
    _check(writer.write_u8_layer("water_type", "water_type.r8ui", water, "contract"), "runtime water write")

    var region := PackedByteArray()
    region.resize(8)
    region.encode_u32(0, 7)
    region.encode_u32(4, 0xFFFFFFFF)
    _check(writer.write_u32_layer("region_id", "region_id.r32ui", region, "contract"), "runtime region write")

    var ocean_region := PackedByteArray()
    ocean_region.resize(8)
    ocean_region.encode_u32(0, 0xFFFFFFFF)
    ocean_region.encode_u32(4, 3)
    _check(writer.write_u32_layer("ocean_region_id", "ocean_region_id.r32ui", ocean_region, "contract"), "runtime ocean region write")

    # Lot L12 : plusieurs gisements par cellule (Cuivre 19 et Or 45 en 0,0).
    var resources := PackedByteArray()
    resources.resize(16)
    resources.encode_u16(0, (19 << 8) | 200)
    resources.encode_u16(2, (45 << 8) | 100)
    _check(writer.write_raw_layer("resources", "resources.rgba16ui", resources, 8, "contract"), "runtime resources write")
    writer.set_extra("resources", PGRuntimeDataWriter.build_resource_table())
    var petroleum := PackedByteArray([0, 128])
    _check(writer.write_u8_layer("petroleum", "petroleum.r8ui", petroleum, "contract"), "runtime petroleum write")

    var runtime_manifest := writer.finish()
    _check(not runtime_manifest.is_empty(), "runtime manifest write")

    # Minimal reloadable project fixture, so the path-based public API is also
    # covered without invoking the GPU generator.
    var project_path := root.path_join("planet_project.json")
    var project_file := FileAccess.open(project_path, FileAccess.WRITE)
    _check(project_file != null, "runtime project fixture creation")
    if project_file != null:
        project_file.store_string(JSON.stringify({
            "planet_project_version": PGPlanetProject.PROJECT_VERSION,
            "generator_version": PGAddonInfo.VERSION,
            "planet_name": "Runtime Contract",
            "seed": 1,
            "planet_type": 0,
            "root": ".",
            "parameters": {"sea_level": 20.0, "planet_type": 0},
            "layers": {
                "runtime_data_manifest": {
                    "path": "runtime_data/runtime_data_manifest.json",
                    "sha256": "",
                    "kind": "metadata",
                },
            },
        }, "  "))
        project_file.close()

    var result := PlanetGenerationResult.new()
    result.output_root = root
    result.parameters = {"sea_level": 20.0, "planet_type": 0}
    result.layers["runtime_data_manifest"] = runtime_manifest
    _check(result.has_runtime_data(), "runtime result data detection")
    _check(is_equal_approx(result.get_surface_elevation_at(Vector2i(0, 0)), 120.0), "surface elevation getter")
    _check(is_equal_approx(result.get_height_at(Vector2i(0, 0)), 100.0), "sea-relative height getter")
    _check(is_equal_approx(result.get_temperature_at(Vector2i(0, 0)), 12.5), "temperature getter")
    _check(is_equal_approx(result.get_precipitation_at(Vector2i(0, 0)), 0.7), "precipitation getter")
    _check(result.get_water_type_at(Vector2i(1, 0)) == PlanetGenerationResult.WATER_SALTWATER, "water getter")
    _check(result.get_region_id_at(Vector2i(0, 0)) == 7, "region getter")
    _check(result.get_region_id_at(Vector2i(1, 0)) == -1, "region no-data conversion")
    _check(result.get_ocean_region_id_at(Vector2i(1, 0)) == 3, "ocean region getter")
    _check(not result.get_biome_at(Vector2i(0, 0)).is_empty(), "biome getter")
    _check(not result.get_biome_name_at(Vector2i(0, 0)).is_empty(), "biome name getter")
    _check(not result.get_biome_display_name_at(Vector2i(0, 0)).is_empty(), "biome display-name getter")
    var cell_resources := result.get_resources_at(Vector2i(0, 0))
    _check(cell_resources.size() == 2, "resources getter returns every deposit of the cell")
    _check(cell_resources.size() == 2 and str(cell_resources[0].get("name", "")) == "Cuivre", "resources getter dominant name")
    _check(cell_resources.size() == 2 and is_equal_approx(float(cell_resources[1].get("grade", 0.0)), 100.0 / 255.0), "resources getter grade")
    _check(result.has_resource_at(Vector2i(0, 0), "Or"), "has_resource_at")
    _check(result.get_resources_at(Vector2i(1, 0)).is_empty(), "resources getter empty cell")
    _check(result.get_main_resource_at(Vector2i(0, 0)) == "Cuivre", "main resource getter")
    _check(is_equal_approx(result.get_petroleum_at(Vector2i(1, 0)), 128.0 / 255.0), "petroleum getter")
    var cell := result.get_cell_data(Vector2i(0, 0))
    _check((cell.get("resources", []) as Array).size() == 2, "cell aggregate resources")
    _check(bool(cell.get("runtime_data_available", false)), "cell aggregate runtime flag")
    _check(is_equal_approx(float(cell.get("height_m", NAN)), 100.0), "cell aggregate height")
    _check(not str(cell.get("biome_name", "")).is_empty(), "cell aggregate biome name")

    var by_path := PlanetGeneratorService.query_planet_cell(root, Vector2i(0, 0))
    _check(bool(by_path.get("runtime_data_available", false)), "direct path cell query")
    _check(is_equal_approx(float(by_path.get("height_m", NAN)), 100.0), "direct path cell-query height")

    result.clear_caches()
    PGRuntimeDataWriter.remove_existing(root)
    if FileAccess.file_exists(project_path):
        DirAccess.remove_absolute(project_path)
    if DirAccess.dir_exists_absolute(root):
        DirAccess.remove_absolute(root)

func _check(condition: bool, message: String) -> void:
    if not condition:
        _failures.append(message)
