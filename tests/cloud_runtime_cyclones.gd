extends Node
## Lot L17 : sens de rotation des cyclones dans la simulation de nuages (GPU).
##
## Sans vent ni relief, deux cyclones identiques sont posés, un par hémisphère,
## avec un nuage traceur à l'est de chacun. Au bout de 12 h simulées, le
## traceur doit avoir tourné dans le sens de la force de Coriolis : vers le nord
## (antihoraire) dans l'hémisphère nord, vers le sud (horaire) dans l'hémisphère
## sud, donc dans le sens du vent tangentiel (rotation dans le même sens que les
## cyclones réels). L'émission des signaux de naissance est vérifiée au passage.

const C := preload("res://tests/cloud_test_common.gd")
const STEPS := 48

var _born := 0


func _ready() -> void:
	call_deferred("_run")


func _no_wind(_lat: float) -> Vector2:
	return Vector2.ZERO


## Position angulaire moyenne (rad, 0 = est, positif = vers le nord) des
## opacités dans la couronne [r_min, r_max] (degrés) autour du cyclone.
func _tracer_angle(image: Image, lat_deg: float, lon_deg: float, r_min: float, r_max: float) -> Dictionary:
	var centre := PGCloudCycloneModel.unit_vector(deg_to_rad(lat_deg), deg_to_rad(lon_deg))
	var east := PGCloudCycloneModel.east_at(centre)
	var north := PGCloudCycloneModel.north_at(centre)
	var sum_x := 0.0
	var sum_y := 0.0
	var mass := 0.0
	for y in range(image.get_height()):
		var lat := C.latitude_of_row(y, image.get_height())
		if absf(lat - lat_deg) > r_max + 1.0:
			continue
		for x in range(image.get_width()):
			var a := image.get_pixel(x, y).a
			if a <= 0.0:
				continue
			var p := PGCloudCycloneModel.unit_vector(deg_to_rad(lat),
				deg_to_rad(C.longitude_of_column(x, image.get_width())))
			var r := rad_to_deg(centre.angle_to(p))
			if r < r_min or r > r_max:
				continue
			var v := p - centre * p.dot(centre)
			var length := v.length()
			if length < 1e-9:
				continue
			sum_x += a * v.dot(east) / length
			sum_y += a * v.dot(north) / length
			mass += a
	return {"theta": atan2(sum_y, sum_x), "mass": mass}


func _run() -> void:
	var failures: Array[String] = []
	var tracer_offset_deg := 8.0
	var cases := [
		{"name": "nord", "lat": 15.0, "lon": 0.0, "sign": 1.0},
		{"name": "sud", "lat": -15.0, "lon": 120.0, "sign": -1.0},
	]
	var blobs: Array = []
	for case in cases:
		var tracer_lon: float = case["lon"] + tracer_offset_deg / cos(deg_to_rad(case["lat"]))
		blobs.append({"lat": case["lat"], "lon": tracer_lon, "radius_deg": 3.5, "alpha": 0.95})
	var sim := PGCloudSimulator.new()
	var options := C.isolation_options({"sim_size": Vector2i(512, 256), "cyclone_cloud_gain": 0.0})
	if not sim.setup_from_sheets(C.synthetic_sheets(blobs, _no_wind, 20.0, 28.0), options):
		push_error("cloud_runtime_cyclones : simulateur non initialisé")
		get_tree().quit(1)
		return
	sim.cyclone_born.connect(func(_info: Dictionary) -> void: _born += 1)
	for case in cases:
		var id := sim.spawn_cyclone(case["lat"], case["lon"], 0.8)
		if id < 0:
			failures.append("cyclone %s : naissance refusée" % case["name"])
	if _born != 2:
		failures.append("signal cyclone_born : %d émissions au lieu de 2" % _born)
	var before := sim.get_cloud_image()
	var angles_before: Array = []
	for case in cases:
		angles_before.append(_tracer_angle(before, case["lat"], case["lon"], 4.5, 12.0))
	sim.advance_substeps(STEPS)
	var after := sim.get_cloud_image()
	if OS.get_environment("PGTEST_OUT") != "":
		before.save_png(OS.get_environment("PGTEST_OUT") + "/cy_before.png")
		after.save_png(OS.get_environment("PGTEST_OUT") + "/cy_after.png")
	var active := sim.get_cyclones()
	if active.size() != 2:
		failures.append("%d cyclones actifs au lieu de 2" % active.size())
	for i in range(cases.size()):
		var case: Dictionary = cases[i]
		var cyclone: Dictionary = {}
		for entry in active:
			if signf(float(entry["lat_deg"])) == float(case["sign"]):
				cyclone = entry
		if cyclone.is_empty():
			continue
		var b: Dictionary = angles_before[i]
		var a := _tracer_angle(after, cyclone["lat_deg"], cyclone["lon_deg"], 4.5, 12.0)
		if b["mass"] < 1.0 or a["mass"] < 1.0:
			failures.append("%s : traceur perdu (masse %.1f -> %.1f)" % [case["name"], b["mass"], a["mass"]])
			continue
		var turn := angle_difference(b["theta"], a["theta"])
		print("  • hémisphère %s : traceur tourné de %.1f° (attendu du signe %+d)" % [
			case["name"], rad_to_deg(turn), int(case["sign"])])
		if signf(turn) != float(case["sign"]) or absf(turn) < deg_to_rad(8.0):
			failures.append("%s : rotation %.1f° dans le mauvais sens ou trop faible" % [
				case["name"], rad_to_deg(turn)])
		if int(signf(float(cyclone["hemisphere"]))) != int(case["sign"]):
			failures.append("%s : hémisphère du cyclone incohérent" % case["name"])
	sim.cleanup()
	PGGPUContext.shutdown_shared_device()
	C.finish(get_tree(), "cloud_runtime_cyclones", failures)
