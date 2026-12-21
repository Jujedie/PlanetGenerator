extends Node

## A2 : géométrie sphérique unifiée (lot L6).
##
## 1. Le include GLSL `planet_geometry.glslinc` donne, cellule par cellule,
##    la même latitude, longitude et position 3D que PGPlanetGridContract.
## 2. Chaque cellule couvre 1 km² à 0,1 % près, avec ses dimensions réelles
##    (plus étroite en est-ouest et plus haute en nord-sud près des pôles).
## 3. Le relief n'est plus étiré près des pôles : à distance physique égale,
##    les écarts d'altitude est-ouest et nord-sud sont comparables à 10° et à
##    60° de latitude, et l'écart est-ouest est comparable entre ces latitudes.
## 4. La couture 0°/360° reste invisible sur l'altitude et la température.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const PROBE_SHADER := "res://tests/plausibility/cell_geometry_probe.glsl"
const PROBE_STRIDE := 10
const AREA_TOLERANCE := 0.001
const VECTOR_TOLERANCE := 1e-5
## asin(), cos() et sin() GLSL n'ont qu'une précision relative de l'ordre de
## 1e-4 sur certains pilotes (llvmpipe) : la latitude et la longitude
## explicites, utilisées seulement par les modèles climatiques, ont une
## tolérance plus large que le vecteur unitaire, qui sert aux distances.
const ANGLE_TOLERANCE := 1e-3
const SIZE_TOLERANCE := 2e-4
## Distances physiques des écarts d'altitude mesurés (km).
const LAGS_KM := [8.0, 16.0, 32.0]
const BAND_HALF_WIDTH_DEG := 2.5
const RATIO_MIN := 1.0 / 1.5
const RATIO_MAX := 1.5
const SEAM_RATIO_MAX := 1.5
## Graines supplémentaires pour les statistiques de relief : une bande de 5°
## d'une seule planète dépend trop de sa géographie (part d'océan, chaînes).
const RELIEF_EXTRA_SEEDS := [11, 4242, 987654321]


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var resolution := C.DEFAULT_RESOLUTION
	var p := C.params(resolution, {"ocean_ratio": 71.0, "avg_temperature": 15.0})
	var radius_km := float(p["planet_radius"])
	if not _check_geometry(resolution, radius_km):
		C.finish(get_tree(), false)
		return
	var fields := C.run_until_climate(p)
	if not fields.has("geo") or not fields.has("climate"):
		C.finish(get_tree(), false)
		return
	var height := C.channel_r_rgba32f(fields["geo"])
	var temperature := C.channel_r_rgba32f(fields["climate"])
	var heights: Array[PackedFloat32Array] = [height]
	for extra_seed in RELIEF_EXTRA_SEEDS:
		var q := C.params(resolution, {"seed": extra_seed, "ocean_ratio": 71.0})
		var extra := C.run_until_climate(q)
		if extra.has("geo"):
			heights.append(C.channel_r_rgba32f(extra["geo"]))
	_check_relief(heights, resolution, radius_km)
	_check_seam("height", height, resolution)
	_check_seam("temperature", temperature, resolution)
	C.finish(get_tree(), true)


func _check_geometry(resolution: Vector2i, radius_km: float) -> bool:
	var probe := _run_probe(resolution, radius_km)
	if probe.is_empty():
		push_error("[Plausibility] sonde géométrique indisponible")
		return false
	var w := resolution.x
	var h := resolution.y
	var expected_area := PGPlanetGridContract.effective_cell_area_km2(radius_km, resolution)
	var max_vector_error := 0.0
	var max_angle_error := 0.0
	var max_size_error := 0.0
	var max_area_error_gd := 0.0
	var max_area_error_glsl := 0.0
	var max_shape_error := 0.0
	var max_offset_error := 0.0
	var min_aspect := INF
	var max_aspect := 0.0
	for y in range(h):
		for x in range(w):
			var cell := Vector2i(x, y)
			var base := (y * w + x) * PROBE_STRIDE
			var gd_vector := PGPlanetGridContract.global_cell_to_unit_vector(cell, resolution)
			var glsl_vector := Vector3(probe[base], probe[base + 1], probe[base + 2])
			max_vector_error = maxf(max_vector_error, gd_vector.distance_to(glsl_vector))
			var gd_world := PGPlanetGridContract.global_cell_to_world(cell, resolution)
			max_angle_error = maxf(max_angle_error, absf(gd_world.y - probe[base + 4]))
			max_angle_error = maxf(max_angle_error,
				absf(angle_difference(gd_world.x, probe[base + 3])))
			var gd_size := PGPlanetGridContract.cell_size_km(cell, resolution, radius_km)
			var glsl_size := Vector2(probe[base + 5], probe[base + 6])
			max_size_error = maxf(max_size_error, absf(glsl_size.x / gd_size.x - 1.0))
			max_size_error = maxf(max_size_error, absf(glsl_size.y / gd_size.y - 1.0))
			max_area_error_gd = maxf(max_area_error_gd, absf(gd_size.x * gd_size.y - 1.0))
			max_area_error_glsl = maxf(max_area_error_glsl, absf(glsl_size.x * glsl_size.y - 1.0))
			max_area_error_gd = maxf(max_area_error_gd, absf(expected_area - 1.0))
			max_shape_error = maxf(max_shape_error, absf(probe[base + 7] - 1.0))
			max_offset_error = maxf(max_offset_error,
				absf(probe[base + 8] / maxf(probe[base + 9], 1e-9) - 1.0))
			var aspect := gd_size.y / gd_size.x
			min_aspect = minf(min_aspect, aspect)
			max_aspect = maxf(max_aspect, aspect)

	C.report(
		"geometry.glsl_matches_contract",
		max_vector_error <= VECTOR_TOLERANCE and max_angle_error <= ANGLE_TOLERANCE
			and max_size_error <= SIZE_TOLERANCE,
		{
			"max_vector_error": max_vector_error,
			"max_angle_error_rad": max_angle_error,
			"max_size_relative_error": max_size_error,
		},
		"vecteur <= %s, angles <= %s rad, dimensions <= %s" % [
			VECTOR_TOLERANCE, ANGLE_TOLERANCE, SIZE_TOLERANCE
		],
		"planet_geometry.glslinc contre PGPlanetGridContract, %d cellules" % (w * h)
	)
	C.report(
		"geometry.cell_area_1km2",
		max_area_error_gd <= AREA_TOLERANCE and max_area_error_glsl <= AREA_TOLERANCE
			and max_shape_error <= AREA_TOLERANCE,
		{
			"max_area_error_gdscript": max_area_error_gd,
			"max_area_error_glsl": max_area_error_glsl,
			"max_shape_product_error": max_shape_error,
			"aspect_ns_over_ew": [snappedf(min_aspect, 0.001), snappedf(max_aspect, 0.1)],
		},
		"1 km² ± %.1f %% pour chaque cellule" % (AREA_TOLERANCE * 100.0),
		"largeur est-ouest x hauteur nord-sud réelles"
	)
	C.report(
		"geometry.isotropic_offset",
		max_offset_error <= 0.001,
		max_offset_error,
		"<= 0.001",
		"pg_isotropic_offset_f couvre la même distance vers l'est et vers le sud"
	)
	return true


func _run_probe(resolution: Vector2i, radius_km: float) -> PackedFloat32Array:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		return PackedFloat32Array()
	var shader_file: RDShaderFile = load(PROBE_SHADER)
	if shader_file == null:
		rd.free()
		return PackedFloat32Array()
	var spirv := shader_file.get_spirv()
	if spirv.compile_error_compute != "":
		push_error("[Plausibility] compilation de la sonde : " + spirv.compile_error_compute)
		rd.free()
		return PackedFloat32Array()
	var shader := rd.shader_create_from_spirv(spirv)
	var pipeline := rd.compute_pipeline_create(shader)
	var count := resolution.x * resolution.y * PROBE_STRIDE
	var zeros := PackedFloat32Array()
	zeros.resize(count)
	var buffer := rd.storage_buffer_create(count * 4, zeros.to_byte_array())
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = 0
	uniform.add_id(buffer)
	var uniform_set := rd.uniform_set_create([uniform], shader, 0)
	var push := PackedByteArray()
	push.resize(16)
	push.encode_u32(0, resolution.x)
	push.encode_u32(4, resolution.y)
	push.encode_float(8, radius_km)
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, pipeline)
	rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	rd.compute_list_set_push_constant(list, push, push.size())
	rd.compute_list_dispatch(list, ceili(resolution.x / 8.0), ceili(resolution.y / 8.0), 1)
	rd.compute_list_end()
	rd.submit()
	rd.sync()
	var result := rd.buffer_get_data(buffer).to_float32_array()
	rd.free_rid(uniform_set)
	rd.free_rid(pipeline)
	rd.free_rid(buffer)
	rd.free_rid(shader)
	rd.free()
	return result


## Écart quadratique moyen des différences d'altitude à LAGS_KM, en est-ouest et
## en nord-sud, sur une bande de latitude centrée sur `latitude_deg` (deux
## hémisphères).
func _band_rms(fields: Array[PackedFloat32Array], resolution: Vector2i, radius_km: float,
		latitude_deg: float) -> Dictionary:
	var w := resolution.x
	var h := resolution.y
	var ew_sum := 0.0
	var ew_count := 0
	var ns_sum := 0.0
	var ns_count := 0
	for y in range(h):
		var lat := absf(C.contract_latitude_deg(y, resolution))
		if absf(lat - latitude_deg) > BAND_HALF_WIDTH_DEG:
			continue
		var size := PGPlanetGridContract.cell_size_km(Vector2i(0, y), resolution, radius_km)
		for lag_km in LAGS_KM:
			var lag_x := maxi(1, int(round(float(lag_km) / size.x)))
			var lag_y := maxi(1, int(round(float(lag_km) / size.y)))
			# Vers l'équateur, pour rester dans la grille aux deux hémisphères.
			var y2 := y + lag_y if y < h / 2 else y - lag_y
			var has_ns := y2 >= 0 and y2 < h
			for values in fields:
				for x in range(w):
					var v := values[y * w + x]
					var d_ew := values[y * w + (x + lag_x) % w] - v
					ew_sum += d_ew * d_ew
					ew_count += 1
					if has_ns:
						var d_ns := values[y2 * w + x] - v
						ns_sum += d_ns * d_ns
						ns_count += 1
	return {
		"ew": sqrt(ew_sum / float(maxi(ew_count, 1))),
		"ns": sqrt(ns_sum / float(maxi(ns_count, 1))),
	}


func _check_relief(heights: Array[PackedFloat32Array], resolution: Vector2i,
		radius_km: float) -> void:
	var low := _band_rms(heights, resolution, radius_km, 10.0)
	var high := _band_rms(heights, resolution, radius_km, 60.0)
	var anisotropy_low := float(low["ew"]) / maxf(float(low["ns"]), 1e-6)
	var anisotropy_high := float(high["ew"]) / maxf(float(high["ns"]), 1e-6)
	var zonal_ratio := float(high["ew"]) / maxf(float(low["ew"]), 1e-6)
	C.report(
		"relief.isotropic_10deg",
		anisotropy_low >= RATIO_MIN and anisotropy_low <= RATIO_MAX,
		snappedf(anisotropy_low, 0.001),
		[snappedf(RATIO_MIN, 0.01), RATIO_MAX],
		"écart d'altitude est-ouest / nord-sud à %s km, 10° de latitude" % str(LAGS_KM)
	)
	C.report(
		"relief.isotropic_60deg",
		anisotropy_high >= RATIO_MIN and anisotropy_high <= RATIO_MAX,
		snappedf(anisotropy_high, 0.001),
		[snappedf(RATIO_MIN, 0.01), RATIO_MAX],
		"écart d'altitude est-ouest / nord-sud à %s km, 60° de latitude" % str(LAGS_KM)
	)
	var polar_stretch := anisotropy_high / maxf(anisotropy_low, 1e-6)
	C.report(
		"relief.no_polar_stretch",
		polar_stretch >= RATIO_MIN and polar_stretch <= RATIO_MAX,
		snappedf(polar_stretch, 0.001),
		[snappedf(RATIO_MIN, 0.01), RATIO_MAX],
		"anisotropie est-ouest / nord-sud à 60° rapportée à celle de 10°"
	)
	C.report(
		"relief.zonal_spread_60_vs_10",
		zonal_ratio >= RATIO_MIN and zonal_ratio <= RATIO_MAX,
		snappedf(zonal_ratio, 0.001),
		[snappedf(RATIO_MIN, 0.01), RATIO_MAX],
		"écart d'altitude est-ouest à %s km : 60° / 10° (%.1f m / %.1f m, %d planètes)" % [
			str(LAGS_KM), float(high["ew"]), float(low["ew"]), heights.size()
		]
	)


## Différence entre la dernière et la première colonne comparée aux
## différences entre colonnes voisines ailleurs sur la carte.
func _check_seam(layer: String, values: PackedFloat32Array, resolution: Vector2i) -> void:
	var w := resolution.x
	var h := resolution.y
	var seam_sum := 0.0
	var inner_sum := 0.0
	var inner_count := 0
	for y in range(h):
		var d := values[y * w] - values[y * w + w - 1]
		seam_sum += d * d
		for x in range(0, w - 1, 7):
			var e := values[y * w + x + 1] - values[y * w + x]
			inner_sum += e * e
			inner_count += 1
	var seam_rms := sqrt(seam_sum / float(h))
	var inner_rms := sqrt(inner_sum / float(maxi(inner_count, 1)))
	var ratio := seam_rms / maxf(inner_rms, 1e-6)
	C.report(
		"seam.%s_invisible" % layer,
		ratio <= SEAM_RATIO_MAX,
		snappedf(ratio, 0.001),
		"<= %.1f" % SEAM_RATIO_MAX,
		"écart quadratique à la couture 0°/360° / écart entre colonnes voisines"
	)
