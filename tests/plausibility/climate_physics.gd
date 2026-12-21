extends Node

## R3 / R4 (lot L10) : climat issu de l'insolation et de la circulation.
##
## Planète terrestre, 71 % d'océan, 15 °C de moyenne, 752×376 :
##  - pôles (bande 75-90°) entre -30 et -18 °C, équateur (0-15°) entre 24 et
##    30 °C ;
##  - précipitation moyenne entre 700 et 1200 mm/an ;
##  - bande de terres la plus sèche entre 15 et 35° de latitude (déserts
##    subtropicaux sous la branche descendante de Hadley) ;
##  - l'obliquité modifie l'extension des glaces : moins de cellules dont le
##    mois le plus chaud reste sous 0 °C à 45° d'obliquité qu'à 5° ;
##  - en mode physique, un flux stellaire plus fort réchauffe la planète.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const BAND_DEG := 5.0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var resolution := C.DEFAULT_RESOLUTION
	var base := _climate(resolution, {})
	if base.is_empty():
		C.finish(get_tree(), false)
		return
	var lat := PackedFloat32Array()
	lat.resize(resolution.y)
	for y in range(resolution.y):
		lat[y] = absf(C.contract_latitude_deg(y, resolution))

	var temperature: PackedFloat32Array = base["temperature"]
	var precipitation: PackedFloat32Array = base["precipitation_mm"]
	var land: PackedByteArray = base["land"]
	var equator := _band_mean(temperature, lat, resolution, 0.0, 15.0)
	var pole := _band_mean(temperature, lat, resolution, 75.0, 90.0)
	C.report("climate.equator_temperature", equator >= 24.0 and equator <= 30.0,
		snappedf(equator, 0.01), "24 à 30 °C (bande 0-15°)")
	C.report("climate.polar_temperature", pole >= -30.0 and pole <= -18.0,
		snappedf(pole, 0.01), "-30 à -18 °C (bande 75-90°)")

	var mean_p := 0.0
	for p in precipitation:
		mean_p += p
	mean_p /= float(maxi(precipitation.size(), 1))
	C.report("climate.global_precipitation", mean_p >= 700.0 and mean_p <= 1200.0,
		snappedf(mean_p, 1.0), "700 à 1200 mm/an")

	# Bande de 5° la plus sèche sur les terres, entre 0 et 50°. Au-delà, la
	# sécheresse vient du froid (déserts polaires), régime différent des
	# déserts subtropicaux de subsidence visés ici.
	var profile := []
	var driest_lat := -1.0
	var driest := INF
	var band := 0.0
	while band < 50.0:
		var sum := 0.0
		var count := 0
		for y in range(resolution.y):
			if lat[y] < band or lat[y] >= band + BAND_DEG:
				continue
			for x in range(resolution.x):
				var i := y * resolution.x + x
				if land[i] == 1:
					sum += precipitation[i]
					count += 1
		if count > 0:
			profile.append(roundi(sum / float(count)))
		if count > 200 and sum / float(count) < driest:
			driest = sum / float(count)
			driest_lat = band + BAND_DEG * 0.5
		band += BAND_DEG
	C.report("climate.subtropical_deserts", driest_lat >= 15.0 and driest_lat <= 35.0,
		driest_lat, "bande de terres la plus sèche entre 15 et 35°",
		"%.0f mm/an ; profil par bande de 5° : %s" % [driest, str(profile)])

	var low_tilt := _climate(resolution, {"obliquity_deg": 5.0})
	var high_tilt := _climate(resolution, {"obliquity_deg": 45.0})
	var ice_low := _frozen_fraction(low_tilt)
	var ice_high := _frozen_fraction(high_tilt)
	C.report("climate.obliquity_changes_ice", ice_high < ice_low * 0.7,
		[snappedf(ice_low, 0.0001), snappedf(ice_high, 0.0001)],
		"part de cellules à mois le plus chaud < 0 °C : 45° < 0,7 × 5°")

	var cool := _climate(resolution, {"physical_mean_temperature": 1, "stellar_flux": 1.0})
	var warm := _climate(resolution, {"physical_mean_temperature": 1, "stellar_flux": 1.05})
	var cool_mean := _mean(cool["temperature"])
	var warm_mean := _mean(warm["temperature"])
	C.report("climate.physical_mode_flux", warm_mean > cool_mean + 2.0,
		[snappedf(cool_mean, 0.01), snappedf(warm_mean, 0.01)],
		"flux stellaire +5 % : plus de 2 °C de réchauffement")
	C.finish(get_tree(), true)


func _climate(resolution: Vector2i, overrides: Dictionary) -> Dictionary:
	var all := {"ocean_ratio": 71.0, "avg_temperature": 15.0}
	all.merge(overrides, true)
	var p := C.params(resolution, all)
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		push_error("[Plausibility] RenderingDevice indisponible")
		return {}
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	orchestrator.run_base_elevation_phase(p, resolution.x, resolution.y)
	orchestrator.run_crust_age_phase(p, resolution.x, resolution.y)
	orchestrator.run_cratering_phase(p, resolution.x, resolution.y)
	orchestrator.run_atmosphere_phase(p, resolution.x, resolution.y)
	gpu.sync_for_cpu("plausibility_climate_physics")
	var geo := gpu.readback_texture_raw("geo").to_float32_array()
	var climate := gpu.readback_texture_raw("climate").to_float32_array()
	var physics := gpu.readback_texture_raw("climate_physics").to_float32_array()
	orchestrator.cleanup()
	gpu.cleanup()
	var count := resolution.x * resolution.y
	if physics.size() != count * 4 or climate.size() != count * 4:
		push_error("[Plausibility] climate_physics absent")
		return {}
	var sea_level := float(p.get("sea_level", 0.0))
	var out := {
		"temperature": PackedFloat32Array(), "precipitation_mm": PackedFloat32Array(),
		"amplitude": PackedFloat32Array(), "land": PackedByteArray(),
	}
	for key in out.keys():
		out[key].resize(count)
	for i in range(count):
		out["temperature"][i] = climate[i * 4]
		out["precipitation_mm"][i] = physics[i * 4]
		out["amplitude"][i] = physics[i * 4 + 1]
		out["land"][i] = 1 if geo[i * 4] >= sea_level else 0
	return out


func _band_mean(values: PackedFloat32Array, lat: PackedFloat32Array, resolution: Vector2i,
		from_deg: float, to_deg: float) -> float:
	var sum := 0.0
	var count := 0
	for y in range(resolution.y):
		if lat[y] < from_deg or lat[y] >= to_deg:
			continue
		for x in range(resolution.x):
			sum += values[y * resolution.x + x]
			count += 1
	return sum / float(maxi(count, 1))


func _mean(values: PackedFloat32Array) -> float:
	var sum := 0.0
	for v in values:
		sum += v
	return sum / float(maxi(values.size(), 1))


## Part des cellules dont le mois le plus chaud reste sous 0 °C (glace pérenne).
func _frozen_fraction(fields: Dictionary) -> float:
	if fields.is_empty():
		return -1.0
	var temperature: PackedFloat32Array = fields["temperature"]
	var amplitude: PackedFloat32Array = fields["amplitude"]
	var frozen := 0
	for i in range(temperature.size()):
		if temperature[i] + amplitude[i] < 0.0:
			frozen += 1
	return float(frozen) / float(maxi(temperature.size(), 1))
