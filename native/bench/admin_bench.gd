extends SceneTree

## Mesure du lot L7 : génération + export Standard à 2507×1254 (rayon 500 km,
## graine 2577655122, océan 71 %), avec ou sans l'extension native.
##   PG_DISABLE_NATIVE=1 godot --path . -s res://native/bench/admin_bench.gd
## Les durées de normalisation sont lues dans le journal (« normalization= »).

func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	var radius := float(OS.get_environment("BENCH_RADIUS")) if OS.get_environment("BENCH_RADIUS") != "" else 500.0
	var res := PGPlanetGridContract.logical_dimensions(radius)
	var p: Dictionary = PGParameterSchema.defaults()
	p["seed"] = 2577655122
	p["resolution"] = res
	p["global_dimensions"] = res
	p["planet_radius"] = radius
	p["planet_type"] = 0
	p["avg_precipitation"] = p["global_humidity"]
	p["saltwater_min_size"] = float(p["freshwater_max_size"]) + 1.0
	p["region_iterations"] = maxi(res.x, res.y) * 2
	p["ocean_iterations"] = maxi(res.x, res.y) * 2
	p["avg_temperature"] = 15.0
	p["ocean_ratio"] = 71.0
	p["large_monolithic_lifecycle"] = false
	p["export_preset"] = "standard"
	print("[BENCH] native=", PGNative.is_available(), " res=", res)
	var gpu := PGGPUContext.new(res)
	var orch := PGGPUOrchestrator.new(gpu, res, p)
	var t0 := Time.get_ticks_msec()
	orch.run_simulation()
	var t1 := Time.get_ticks_msec()
	var out_dir := OS.get_user_data_dir().path_join("admin_bench_%s" % ("native" if PGNative.is_available() else "gdscript"))
	DirAccess.make_dir_recursive_absolute(out_dir)
	orch.export_all_maps(out_dir)
	var t2 := Time.get_ticks_msec()
	print("[BENCH] sim_ms=", t1 - t0, " export_ms=", t2 - t1)
	var export_report: Dictionary = orch.last_performance_report.get("export", {})
	for key in export_report.keys():
		if String(key).contains("admin"):
			print("[BENCH] export.", key, "=", export_report[key])
	orch.cleanup()
	quit(0)
