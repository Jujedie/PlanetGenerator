extends RefCounted
## Outils partagés par les tests de la simulation de nuages au runtime (lot L17).
##
## Les tests « synthétiques » construisent un climat minimal à la main (vent
## zonal à trois cellules, humidité uniforme, aucun relief) pour isoler un
## comportement du simulateur : sens du transport, raccords, rotation des
## cyclones. Les tests sur planète réelle utilisent la génération complète.

const SOURCE_SIZE := Vector2i(128, 64)


## Latitude (degrés) du centre de la ligne `y` d'une grille de Lambert de hauteur `h`.
static func latitude_of_row(y: int, h: int) -> float:
	return rad_to_deg(asin(clampf(1.0 - 2.0 * (float(y) + 0.5) / float(h), -1.0, 1.0)))


static func longitude_of_column(x: int, w: int) -> float:
	return (float(x) + 0.5) / float(w) * 360.0 - 180.0


## Construit les feuilles d'environnement synthétiques. `blobs` : liste de
## {lat, lon, radius_deg, alpha} (nuages initiaux). `wind_fn` : Callable(lat_deg)
## -> Vector2(est, nord) en m/s. Humidité, ascendance et océan uniformes.
static func synthetic_sheets(blobs: Array, wind_fn: Callable, water_mm: float = 20.0,
		temperature_c: float = 20.0) -> Array:
	var size := SOURCE_SIZE
	var env0 := Image.create(size.x, size.y, false, Image.FORMAT_RGBAF)
	var env1 := Image.create(size.x, size.y, false, Image.FORMAT_RGBAF)
	for y in range(size.y):
		var lat := latitude_of_row(y, size.y)
		var wind: Vector2 = wind_fn.call(lat)
		for x in range(size.x):
			var lon := longitude_of_column(x, size.x)
			env0.set_pixel(x, y, Color(wind.x, wind.y, water_mm, 0.0))
			var alpha := 0.0
			for blob in blobs:
				var d := angular_distance_deg(lat, lon, blob["lat"], blob["lon"])
				if d < float(blob["radius_deg"]):
					alpha = maxf(alpha, float(blob["alpha"]))
			env1.set_pixel(x, y, Color(temperature_c, 0.0, 1.0, alpha))
	return [
		{"image": env0, "passes": [{"target": 0, "map": [0, 1, 2, 3], "scale": [1.0, 1.0, 1.0, 1.0]}]},
		{"image": env1, "passes": [{"target": 1, "map": [0, 1, 2, 3], "scale": [1.0, 1.0, 1.0, 1.0]}]},
	]


static func angular_distance_deg(lat_a: float, lon_a: float, lat_b: float, lon_b: float) -> float:
	var a := PGCloudCycloneModel.unit_vector(deg_to_rad(lat_a), deg_to_rad(lon_a))
	var b := PGCloudCycloneModel.unit_vector(deg_to_rad(lat_b), deg_to_rad(lon_b))
	return rad_to_deg(a.angle_to(b))


## Options qui isolent l'advection : ni fronts, ni turbulence, ni cyclones, ni
## détail de rendu, saturation réglée sur l'état initial.
static func isolation_options(extra: Dictionary = {}) -> Dictionary:
	var options := {
		"sim_size": Vector2i(256, 128),
		"front_strength": 0.0,
		"turbulence": 0.0,
		"cyclones_enabled": false,
		"detail_gain": 0.0,
		"humidity_gain": 1.22,
		"spin_up_days": 0.0,
		"wind_multiplier": 2.0,
		"seed": 12345,
	}
	options.merge(extra, true)
	return options


## Centroïde (lat, lon en degrés) des opacités d'une image dans un disque
## angulaire autour de (lat, lon) ; la longitude est une moyenne circulaire.
## Renvoie aussi la masse (somme des opacités).
static func centroid(image: Image, lat_deg: float, lon_deg: float, radius_deg: float) -> Dictionary:
	var w := image.get_width()
	var h := image.get_height()
	var mass := 0.0
	var sum_sin := 0.0
	var sum_cos := 0.0
	var sum_lat := 0.0
	for y in range(h):
		var lat := latitude_of_row(y, h)
		if absf(lat - lat_deg) > radius_deg + 1.0:
			continue
		for x in range(w):
			var lon := longitude_of_column(x, w)
			if angular_distance_deg(lat, lon, lat_deg, lon_deg) > radius_deg:
				continue
			var a := image.get_pixel(x, y).a
			if a <= 0.0:
				continue
			mass += a
			sum_sin += a * sin(deg_to_rad(lon))
			sum_cos += a * cos(deg_to_rad(lon))
			sum_lat += a * lat
	if mass <= 0.0:
		return {"mass": 0.0, "lat": lat_deg, "lon": lon_deg}
	return {
		"mass": mass,
		"lat": sum_lat / mass,
		"lon": rad_to_deg(atan2(sum_sin, sum_cos)),
	}


static func wrap_deg(value: float) -> float:
	return fposmod(value + 180.0, 360.0) - 180.0


## Résultat d'un test : affiche et quitte avec le bon code.
static func finish(tree: SceneTree, name: String, failures: Array[String]) -> void:
	if failures.is_empty():
		print("✅ %s : conforme" % name)
		tree.quit(0)
	else:
		for message in failures:
			push_error("❌ %s : %s" % [name, message])
		tree.quit(1)
