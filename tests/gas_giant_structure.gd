extends Node

## Lot L13 — structure physique des géantes gazeuses (audit R8).
##
## Vérifie sur la carte finale d'une géante gazeuse :
## - la symétrie nord/sud du profil zonal de luminance (bandes calées sur des
##   jets symétriques par rapport à l'équateur, légère asymétrie tolérée) ;
## - un contraste de bandes plus faible au-delà de 65° qu'entre 0 et 45°
##   (régime polaire distinct) ;
## - davantage d'alternances zone/ceinture pour une rotation rapide (5 h) que
##   lente (40 h) : échelle de Rhines L_β = π·sqrt(U/β), β = 2Ω·cos(lat)/R ;
## - le sens de rotation des grands vortex (anticyclones : horaires au Nord,
##   antihoraires au Sud) et leur persistance visible après l'advection ;
## - le déterminisme (même graine = même image).
##
## Mode aperçu (images avant/après du lot) :
##   ... res://tests/gas_giant_structure.tscn -- --gas-preview=<dossier/> --gas-tag=<nom>
## produit des PNG 1024×512 pour 2 graines × 2 températures et affiche les
## mêmes métriques pour chacune.

const CHECK_RESOLUTION := Vector2i(512, 256)
const PREVIEW_RESOLUTION := Vector2i(1024, 512)
const SEEDS: Array[int] = [6700417, 2718281]
## Température chaude (Jupiter, nuages d'ammoniac) et froide (Uranus/Neptune).
const WARM_TEMPERATURE := -110.0
const COLD_TEMPERATURE := -195.0
## Rotation de référence des aperçus : Jupiter ≈ 10 h, Uranus/Neptune ≈ 16-17 h.
const WARM_ROTATION_H := 10.0
const COLD_ROTATION_H := 16.0

const SYMMETRY_MIN_CORRELATION := 0.70
const BAND_LATITUDE_LIMIT_DEG := 60.0
const HIGHPASS_HALF_WINDOW_DEG := 8.0

var _extra_cases: Array[String] = []


func _ready() -> void:
	var preview_dir := ""
	var preview_tag := "after"
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--gas-preview="):
			preview_dir = arg.trim_prefix("--gas-preview=")
		elif arg.begins_with("--gas-tag="):
			preview_tag = arg.trim_prefix("--gas-tag=")
		elif arg.begins_with("--gas-temps="):
			# Températures supplémentaires (°C, séparées par des virgules) ;
			# rotation optionnelle « T:P » en heures.
			for item in arg.trim_prefix("--gas-temps=").split(","):
				_extra_cases.append(item)
	if not preview_dir.is_empty():
		call_deferred("_run_preview", preview_dir, preview_tag)
	else:
		call_deferred("_run")


# ============================================================================
# GÉNÉRATION
# ============================================================================

func _params(seed_value: int, temperature: float, rotation_h: float, resolution: Vector2i) -> Dictionary:
	return {
		"seed": seed_value,
		"resolution": resolution,
		"planet_type": PGPlanetData.TYPE_GAZEUZE,
		"planet_radius": 150.0,
		"avg_temperature": temperature,
		"rotation_period_hours": rotation_h,
		"gas_giant_num_bands": 12.0,
		"gas_giant_jet_strength": 4.0,
		"gas_giant_eddy_strength": 2.5,
		"gas_giant_advection_dt": 1.4,
		"gas_giant_advection_iterations": 40.0,
		"gas_giant_target_sharpen": 1.18,
	}


## Retourne {"final": RGBA8, "velocity": RGBA32F} ou {} en cas d'échec.
func _render(params: Dictionary, resolution: Vector2i) -> Dictionary:
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		push_error("Gas giant structure test could not create a RenderingDevice")
		return {}
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, params)
	if orchestrator == null or orchestrator.rd == null:
		push_error("Gas giant structure test could not create the orchestrator")
		gpu.cleanup()
		return {}
	# Phase gazeuse seule : run_simulation() libère gas_velocity avant l'export
	# (prepare_for_export), or le test en lit le sens de rotation des vortex.
	orchestrator.run_gas_giant_phase(params, resolution.x, resolution.y)
	gpu.sync_for_cpu("gas_giant_structure_test")
	var result := {
		"final": gpu.readback_texture_raw("final_map"),
		"velocity": gpu.readback_texture_raw("gas_velocity"),
	}
	orchestrator.cleanup()
	return result


# ============================================================================
# MÉTRIQUES
# ============================================================================

## Latitude (degrés) du centre de la ligne y (projection cylindrique
## équivalente : ligne linéaire en sin(latitude), ligne 0 = pôle Nord).
func _row_latitude_deg(y: int, height: int) -> float:
	return rad_to_deg(asin(clampf(1.0 - 2.0 * (float(y) + 0.5) / float(height), -1.0, 1.0)))


## Luminance moyenne de chaque ligne (moyenne zonale).
func _zonal_profile(data: PackedByteArray, resolution: Vector2i) -> PackedFloat32Array:
	var profile := PackedFloat32Array()
	profile.resize(resolution.y)
	for y in range(resolution.y):
		var total := 0.0
		for x in range(resolution.x):
			var offset := (y * resolution.x + x) * 4
			total += (0.2126 * data[offset] + 0.7152 * data[offset + 1] + 0.0722 * data[offset + 2]) / 255.0
		profile[y] = total / float(resolution.x)
	return profile


## Profil passe-haut : retire la moyenne glissante sur ±8° de latitude, ce qui
## isole les bandes de la tendance lente (assombrissement polaire, teinte).
func _highpass(profile: PackedFloat32Array, height: int) -> PackedFloat32Array:
	var result := PackedFloat32Array()
	result.resize(height)
	for y in range(height):
		var lat := _row_latitude_deg(y, height)
		var total := 0.0
		var count := 0
		for k in range(height):
			if absf(_row_latitude_deg(k, height) - lat) <= HIGHPASS_HALF_WINDOW_DEG:
				total += profile[k]
				count += 1
		result[y] = profile[y] - total / float(maxi(count, 1))
	return result


## Corrélation de Pearson entre l'hémisphère Nord et le miroir du Sud
## (lignes y et h-1-y : latitudes opposées exactes), |lat| <= 60°.
func _symmetry_correlation(highpass: PackedFloat32Array, height: int) -> float:
	var north: Array[float] = []
	var south: Array[float] = []
	for y in range(height / 2):
		if _row_latitude_deg(y, height) > BAND_LATITUDE_LIMIT_DEG:
			continue
		north.append(highpass[y])
		south.append(highpass[height - 1 - y])
	return _pearson(north, south)


func _pearson(a: Array[float], b: Array[float]) -> float:
	var n := a.size()
	if n < 3:
		return 0.0
	var mean_a := 0.0
	var mean_b := 0.0
	for i in range(n):
		mean_a += a[i]
		mean_b += b[i]
	mean_a /= n
	mean_b /= n
	var cov := 0.0
	var var_a := 0.0
	var var_b := 0.0
	for i in range(n):
		cov += (a[i] - mean_a) * (b[i] - mean_b)
		var_a += pow(a[i] - mean_a, 2.0)
		var_b += pow(b[i] - mean_b, 2.0)
	if var_a <= 1e-12 or var_b <= 1e-12:
		return 0.0
	return cov / sqrt(var_a * var_b)


## Écart-type du profil passe-haut sur une plage de |latitude|.
func _band_contrast(highpass: PackedFloat32Array, height: int, min_lat: float, max_lat: float) -> float:
	var values: Array[float] = []
	for y in range(height):
		var lat := absf(_row_latitude_deg(y, height))
		if lat >= min_lat and lat <= max_lat:
			values.append(highpass[y])
	if values.size() < 2:
		return 0.0
	var mean := 0.0
	for v in values:
		mean += v
	mean /= values.size()
	var variance := 0.0
	for v in values:
		variance += pow(v - mean, 2.0)
	return sqrt(variance / values.size())


## Nombre d'alternances zone/ceinture (changements de signe du profil
## passe-haut avec hystérésis) sur |lat| <= 60°, moyenne des deux hémisphères.
func _band_alternations(highpass: PackedFloat32Array, height: int) -> float:
	var threshold := 0.25 * _band_contrast(highpass, height, 0.0, BAND_LATITUDE_LIMIT_DEG)
	var total := 0
	for hemisphere in [0, 1]:
		var state := 0
		for i in range(height / 2):
			var y: int = (height / 2 - 1 - i) if hemisphere == 0 else (height / 2 + i)
			if absf(_row_latitude_deg(y, height)) > BAND_LATITUDE_LIMIT_DEG:
				break
			var v := highpass[y]
			var s := 0
			if v > threshold:
				s = 1
			elif v < -threshold:
				s = -1
			if s != 0 and s != state:
				if state != 0:
					total += 1
				state = s
	return float(total) * 0.5


## Vorticité relative ζ = ∂v/∂x - ∂u/∂y (unités de cellule équatoriale) à
## partir de la texture de vitesse (R = vx, G = vy en cellules, lignes vers
## le Sud). Retourne {"agree": n, "total": n} pour les cœurs de vortex
## marqués dans le canal A (+1 anticyclone, -1 cyclone).
func _vortex_rotation_sense(velocity: PackedByteArray, resolution: Vector2i) -> Dictionary:
	var w := resolution.x
	var h := resolution.y
	if velocity.size() != w * h * 16:
		return {"agree": 0, "total": 0}
	var agree := 0
	var total := 0
	for y in range(2, h - 2):
		var lat := deg_to_rad(_row_latitude_deg(y, h))
		var cos_lat := maxf(cos(lat), 1e-3)
		var cell_y := float(w) / (PI * float(h) * cos_lat)
		for x in range(w):
			var marker := velocity.decode_float((y * w + x) * 16 + 12)
			if absf(marker) < 0.6:
				continue
			var xe := (x + 1) % w
			var xw := (x - 1 + w) % w
			var v_east := -velocity.decode_float((y * w + xe) * 16 + 4) * cell_y
			var v_west := -velocity.decode_float((y * w + xw) * 16 + 4) * cell_y
			var lat_n := deg_to_rad(_row_latitude_deg(y - 1, h))
			var lat_s := deg_to_rad(_row_latitude_deg(y + 1, h))
			var u_north := velocity.decode_float(((y - 1) * w + x) * 16) * cos(lat_n)
			var u_south := velocity.decode_float(((y + 1) * w + x) * 16) * cos(lat_s)
			var dy_phys := float(w) / PI * (sin(lat_n) - sin(lat_s)) * 0.5 / cos_lat
			var zeta := (v_east - v_west) / (2.0 * cos_lat) - (u_north - u_south) / maxf(2.0 * dy_phys, 1e-4)
			# Anticyclone : ζ de signe opposé au paramètre de Coriolis f ∝ sin(lat).
			var anticyclonic := zeta * signf(lat) < 0.0
			total += 1
			if (marker > 0.0) == anticyclonic:
				agree += 1
	return {"agree": agree, "total": total}


## Écart de couleur moyen entre le cœur du plus grand vortex anticyclonique
## et l'anneau qui l'entoure, dans l'image FINALE (après advection).
func _vortex_persistence(final_data: PackedByteArray, velocity: PackedByteArray, resolution: Vector2i) -> float:
	var w := resolution.x
	var h := resolution.y
	if velocity.size() != w * h * 16:
		return 0.0
	var core := Vector3.ZERO
	var core_count := 0
	var ring := Vector3.ZERO
	var ring_count := 0
	for y in range(h):
		for x in range(w):
			var marker := velocity.decode_float((y * w + x) * 16 + 12)
			var offset := (y * w + x) * 4
			var color := Vector3(final_data[offset], final_data[offset + 1], final_data[offset + 2]) / 255.0
			if marker > 0.85:
				core += color
				core_count += 1
			elif marker > 0.02 and marker < 0.12:
				ring += color
				ring_count += 1
	if core_count == 0 or ring_count == 0:
		return 0.0
	return (core / core_count - ring / ring_count).length()


func _metrics(result: Dictionary, resolution: Vector2i) -> Dictionary:
	var profile := _zonal_profile(result["final"], resolution)
	var highpass := _highpass(profile, resolution.y)
	return {
		"symmetry": _symmetry_correlation(highpass, resolution.y),
		"contrast_low": _band_contrast(highpass, resolution.y, 0.0, 45.0),
		"contrast_polar": _band_contrast(highpass, resolution.y, 65.0, 90.0),
		"alternations": _band_alternations(highpass, resolution.y),
	}


# ============================================================================
# TEST
# ============================================================================

func _run() -> void:
	var valid := true
	var resolution := CHECK_RESOLUTION

	# 1. Symétrie, régime polaire, sens des vortex : 2 graines × 2 températures.
	for seed_value in SEEDS:
		for temperature in [WARM_TEMPERATURE, COLD_TEMPERATURE]:
			var rotation_h := WARM_ROTATION_H if temperature == WARM_TEMPERATURE else COLD_ROTATION_H
			var result := _render(_params(seed_value, temperature, rotation_h, resolution), resolution)
			if result.is_empty():
				_quit(1)
				return
			var m := _metrics(result, resolution)
			var sense := _vortex_rotation_sense(result["velocity"], resolution)
			var persistence := _vortex_persistence(result["final"], result["velocity"], resolution)
			var sense_ratio := float(sense["agree"]) / float(maxi(int(sense["total"]), 1))
			print("[GasGiantStructure] seed=%d T=%.0f P=%.0fh symmetry=%.3f contrast_0_45=%.4f contrast_65_90=%.4f alternations=%.1f vortex_sense=%d/%d persistence=%.3f" % [
				seed_value, temperature, rotation_h, m["symmetry"], m["contrast_low"],
				m["contrast_polar"], m["alternations"], sense["agree"], sense["total"], persistence,
			])
			if float(m["symmetry"]) < SYMMETRY_MIN_CORRELATION:
				push_error("Profil zonal non symétrique (corrélation %.3f)" % m["symmetry"])
				valid = false
			if float(m["contrast_polar"]) >= float(m["contrast_low"]):
				push_error("Contraste polaire (%.4f) non inférieur au contraste 0-45° (%.4f)" % [m["contrast_polar"], m["contrast_low"]])
				valid = false
			if int(sense["total"]) < 20 or sense_ratio < 0.85:
				push_error("Sens de rotation des vortex incorrect (%d/%d)" % [sense["agree"], sense["total"]])
				valid = false
			if persistence < 0.03:
				push_error("Grand anticyclone non visible après advection (écart %.3f)" % persistence)
				valid = false

	# 2. Rotation rapide = jets plus nombreux (échelle de Rhines).
	var fast := _render(_params(SEEDS[0], WARM_TEMPERATURE, 5.0, resolution), resolution)
	var slow := _render(_params(SEEDS[0], WARM_TEMPERATURE, 40.0, resolution), resolution)
	if fast.is_empty() or slow.is_empty():
		_quit(1)
		return
	var fast_alt := float(_metrics(fast, resolution)["alternations"])
	var slow_alt := float(_metrics(slow, resolution)["alternations"])
	print("[GasGiantStructure] alternations P=5h: %.1f  P=40h: %.1f" % [fast_alt, slow_alt])
	if fast_alt <= slow_alt:
		push_error("La rotation rapide ne donne pas plus de bandes (%.1f <= %.1f)" % [fast_alt, slow_alt])
		valid = false

	# 3. Déterminisme : même graine = même image.
	var again := _render(_params(SEEDS[0], WARM_TEMPERATURE, 5.0, resolution), resolution)
	if again.is_empty():
		_quit(1)
		return
	var deterministic: bool = (again["final"] as PackedByteArray) == (fast["final"] as PackedByteArray)
	print("[GasGiantStructure] deterministic=", deterministic)
	if not deterministic:
		push_error("Rendu non déterministe pour une même graine")
		valid = false

	print("Gas giant structure regression: ", "PASS" if valid else "FAIL")
	PGGPUContext.shutdown_shared_device()
	_quit(0 if valid else 1)


func _run_preview(directory: String, tag: String) -> void:
	var resolution := PREVIEW_RESOLUTION
	DirAccess.make_dir_recursive_absolute(directory)
	var ok := true
	for seed_value in SEEDS:
		for temperature in [WARM_TEMPERATURE, COLD_TEMPERATURE]:
			var rotation_h := WARM_ROTATION_H if temperature == WARM_TEMPERATURE else COLD_ROTATION_H
			var result := _render(_params(seed_value, temperature, rotation_h, resolution), resolution)
			if result.is_empty():
				ok = false
				continue
			var m := _metrics(result, resolution)
			var label := "warm" if temperature == WARM_TEMPERATURE else "cold"
			var path := directory.path_join("gas_giant_%s_seed%d_%s.png" % [tag, seed_value, label])
			var image := Image.create_from_data(resolution.x, resolution.y, false, Image.FORMAT_RGBA8, result["final"])
			ok = ok and image.save_png(path) == OK
			print("[GasGiantPreview] %s symmetry=%.3f contrast_0_45=%.4f contrast_65_90=%.4f alternations=%.1f" % [
				path, m["symmetry"], m["contrast_low"], m["contrast_polar"], m["alternations"],
			])
	for item in _extra_cases:
		var parts := item.split(":")
		var temperature := float(parts[0])
		var rotation_h := float(parts[1]) if parts.size() > 1 else WARM_ROTATION_H
		var result := _render(_params(SEEDS[0], temperature, rotation_h, resolution), resolution)
		if result.is_empty():
			ok = false
			continue
		var path := directory.path_join("gas_giant_%s_T%s_P%s.png" % [tag, parts[0], str(rotation_h)])
		var image := Image.create_from_data(resolution.x, resolution.y, false, Image.FORMAT_RGBA8, result["final"])
		ok = ok and image.save_png(path) == OK
		print("[GasGiantPreview] ", path)
	PGGPUContext.shutdown_shared_device()
	_quit(0 if ok else 1)


func _quit(code: int) -> void:
	get_tree().quit(code)
