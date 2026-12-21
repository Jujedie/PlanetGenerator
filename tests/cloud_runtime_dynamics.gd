extends Node
## Lot L17 : dynamique de la simulation de nuages sur un climat synthétique.
##
## - le sens du transport suit le vent dominant de chaque bande de latitude
##   (alizés vers l'ouest, vents d'ouest vers l'est, vents polaires vers
##   l'ouest) avec la bonne distance angulaire ;
## - un nuage traverse le méridien 180° sans perte ni saut (pas de couture) ;
## - un nuage polaire reste fini et garde sa masse ;
## - même graine, mêmes champs, même nombre de pas : même image, octet pour
##   octet, quel que soit le découpage en appels.

const C := preload("res://tests/cloud_test_common.gd")
const STEPS := 48
const SUBSTEP_S := 900.0


func _ready() -> void:
	call_deferred("_run")


func _wind(lat: float) -> Vector2:
	return Vector2(PGCloudEnvironment.zonal_wind_profile(lat), 0.0)


func _make(blobs: Array, extra: Dictionary = {}) -> PGCloudSimulator:
	var sim := PGCloudSimulator.new()
	var ok := sim.setup_from_sheets(C.synthetic_sheets(blobs, _wind), C.isolation_options(extra))
	if not ok:
		return null
	return sim


func _run() -> void:
	var failures: Array[String] = []
	if not _probe_gpu():
		push_error("cloud_runtime_dynamics : pas de RenderingDevice")
		get_tree().quit(1)
		return

	# --- 1. Sens et distance du transport par bande de latitude -------------
	var bands := [
		{"lat": 15.0, "lon": 0.0, "name": "alizés"},
		{"lat": 45.0, "lon": 0.0, "name": "vents d'ouest"},
		{"lat": 70.0, "lon": 0.0, "name": "vents polaires"},
	]
	var blobs: Array = []
	for band in bands:
		blobs.append({"lat": band["lat"], "lon": band["lon"], "radius_deg": 5.0, "alpha": 0.9})
	var sim := _make(blobs)
	if sim == null:
		push_error("cloud_runtime_dynamics : simulateur non initialisé")
		get_tree().quit(1)
		return
	var before := sim.get_cloud_image()
	sim.advance_substeps(STEPS)
	var after := sim.get_cloud_image()
	for band in bands:
		var lat: float = band["lat"]
		var wind_ms := PGCloudEnvironment.zonal_wind_profile(lat) * 2.0
		var distance_rad := wind_ms * STEPS * SUBSTEP_S / 6371000.0
		var expected_shift := rad_to_deg(distance_rad / cos(deg_to_rad(lat)))
		var c0 := C.centroid(before, lat, band["lon"], 12.0)
		var c1 := C.centroid(after, lat, band["lon"] + expected_shift, 20.0)
		if c0["mass"] < 5.0 or c1["mass"] < 0.3 * c0["mass"]:
			failures.append("%s : nuage perdu (masse %.1f -> %.1f)" % [band["name"], c0["mass"], c1["mass"]])
			continue
		var shift := C.wrap_deg(c1["lon"] - c0["lon"])
		if signf(shift) != signf(expected_shift):
			failures.append("%s : déplacement de %.2f° au lieu de %.2f° (mauvais sens)" % [
				band["name"], shift, expected_shift])
		elif absf(shift - expected_shift) > 0.35 * absf(expected_shift):
			failures.append("%s : déplacement de %.2f°, attendu %.2f° à 35 %% près" % [
				band["name"], shift, expected_shift])
		print("  • %s (%.0f°) : %.2f° vers %s, attendu %.2f°" % [
			band["name"], lat, shift, "l'est" if shift > 0.0 else "l'ouest", expected_shift])
	sim.cleanup()

	# --- 2. Traversée du méridien 180° ---------------------------------------
	var crossing := _make([{"lat": 45.0, "lon": 176.0, "radius_deg": 5.0, "alpha": 0.9}])
	var seam_before := crossing.get_cloud_image()
	var mass_before: float = C.centroid(seam_before, 45.0, 176.0, 15.0)["mass"]
	crossing.advance_substeps(STEPS)
	var seam_after := crossing.get_cloud_image()
	var expected_lon := C.wrap_deg(176.0 + rad_to_deg(
		PGCloudEnvironment.zonal_wind_profile(45.0) * 2.0 * STEPS * SUBSTEP_S / 6371000.0 / cos(deg_to_rad(45.0))))
	var seam_c := C.centroid(seam_after, 45.0, expected_lon, 22.0)
	if absf(C.wrap_deg(seam_c["lon"] - expected_lon)) > 4.0:
		failures.append("couture 180° : centroïde à %.1f°, attendu %.1f°" % [seam_c["lon"], expected_lon])
	if seam_c["mass"] < 0.75 * mass_before or seam_c["mass"] > 1.3 * mass_before:
		failures.append("couture 180° : masse %.1f -> %.1f (conservation attendue à ~25 %%)" % [
			mass_before, seam_c["mass"]])
	crossing.cleanup()

	# --- 3. Nuage polaire ----------------------------------------------------
	var polar := _make([{"lat": 81.0, "lon": 30.0, "radius_deg": 9.0, "alpha": 0.9}])
	var polar_before := polar.get_cloud_image()
	polar.advance_substeps(STEPS)
	var polar_after := polar.get_cloud_image()
	var polar_mass_0 := _total_alpha(polar_before)
	var polar_mass_1 := _total_alpha(polar_after)
	if polar_mass_0 < 3.0 or polar_mass_1 < 0.5 * polar_mass_0 or polar_mass_1 > 1.6 * polar_mass_0:
		failures.append("pôle : masse %.1f -> %.1f hors de [0.5, 1.6]" % [polar_mass_0, polar_mass_1])
	polar.cleanup()

	# --- 4. Déterminisme ------------------------------------------------------
	var a := _make(blobs, {"front_strength": 1.0, "turbulence": 0.9})
	var b := _make(blobs, {"front_strength": 1.0, "turbulence": 0.9})
	a.advance_substeps(40)
	b.advance_substeps(15)
	b.advance_substeps(25)
	var bytes_a := a.get_cloud_image().get_data()
	var bytes_b := b.get_cloud_image().get_data()
	if bytes_a != bytes_b:
		failures.append("déterminisme : deux découpages de 40 pas donnent des images différentes")
	# step() et advance_substeps() donnent le même état pour le même nombre de pas.
	var c := _make(blobs, {"front_strength": 1.0, "turbulence": 0.9, "time_scale": 900.0})
	c.start()
	var executed := 0
	for i in range(40):
		executed += c.step(1.0)
	if executed != 40 or c.get_cloud_image().get_data() != bytes_a:
		failures.append("déterminisme : step() (%d pas) diffère de advance_substeps()" % executed)
	if absf(a.get_simulation_time_days() - 40.0 * SUBSTEP_S / 86400.0) > 1e-6:
		failures.append("temps simulé incohérent : %f j" % a.get_simulation_time_days())
	# Un état différent pour une graine différente.
	var d := _make(blobs, {"front_strength": 1.0, "turbulence": 0.9, "seed": 999})
	d.advance_substeps(40)
	if d.get_cloud_image().get_data() == bytes_a:
		failures.append("la graine n'influence pas la simulation")
	for sim_instance in [a, b, c, d]:
		sim_instance.cleanup()

	PGGPUContext.shutdown_shared_device()
	C.finish(get_tree(), "cloud_runtime_dynamics", failures)


func _total_alpha(image: Image) -> float:
	var total := 0.0
	for y in range(image.get_height()):
		for x in range(image.get_width()):
			total += image.get_pixel(x, y).a
	return total


func _probe_gpu() -> bool:
	var gpu := PGGPUContext.new(Vector2i(8, 4))
	var ok := gpu != null and gpu.rd != null
	if gpu != null:
		gpu.cleanup()
	return ok
