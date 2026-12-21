class_name PGCloudCycloneModel
extends RefCounted
## Cyclones tropicaux de la simulation de nuages (lot L17), sur le CPU.
##
## Naissance : sur un océan à 26 °C ou plus, entre 5° et 20° de latitude, avec
## assez d'eau précipitable, à une cadence moyenne `birth_rate_per_year` répartie
## selon la fraction de candidats réellement favorables. Trajectoire : vent de
## surface L10 (alizés, puis vents d'ouest) renforcé, plus une dérive vers
## l'ouest et vers le pôle (effet bêta) qui recourbe la trace. Intensité : croît
## sur eau chaude, retombe sur terre, sur eau froide, près de l'équateur (pas de
## Coriolis) et aux latitudes élevées. Le sens de rotation suit l'hémisphère :
## antihoraire au nord, horaire au sud.
##
## Tout est déterministe : la graine et le temps simulé fixent chaque tirage
## (aucune dépendance au découpage en pas, tant que les pas sont de durée fixe).
## Le shader `cloud_step.glsl` lit les cyclones actifs via get_gpu_bytes().

const MAX_CYCLONES := 8
const BIRTH_INTERVAL_S := 6.0 * 3600.0
const SST_THRESHOLD_C := 26.0
const MIN_BIRTH_LAT_DEG := 5.0
const MAX_BIRTH_LAT_DEG := 20.0
const MIN_WATER_MM := 18.0
const MIN_SEPARATION_RAD := 0.25
const END_INTENSITY := 0.04
const BIRTH_INTENSITY := 0.12
const STEERING_WIND_MULT := 1.2

var environment: PGCloudEnvironment
var seed_value: int = 0
var year_s: float = 365.25 * 86400.0
var reference_radius_m: float = 6371000.0
var birth_rate_per_year: float = 14.0
## Cyclones actifs : chaque entrée contient id, position (Vector3 unitaire),
## lat, lon (rad), hemisphere (+1/-1), intensity, max_intensity, age_s,
## radius (rad), vmax (m/s), limiter (dernier facteur limitant).
var active: Array[Dictionary] = []
var total_born: int = 0
var total_ended: int = 0

var _next_id := 1
var _favourable_fraction := 0.0
var _birth_probability := 0.0


func configure(env: PGCloudEnvironment, new_seed: int, year_seconds: float,
		reference_radius_metres: float, rate_per_year: float) -> void:
	environment = env
	seed_value = new_seed
	year_s = year_seconds
	reference_radius_m = reference_radius_metres
	birth_rate_per_year = rate_per_year
	active.clear()
	_next_id = 1
	total_born = 0
	total_ended = 0
	_favourable_fraction = _estimate_favourable_fraction()
	if _favourable_fraction > 0.0:
		_birth_probability = minf(1.0, birth_rate_per_year * BIRTH_INTERVAL_S
			/ (year_s * _favourable_fraction))
	else:
		_birth_probability = 0.0


## Fraction des candidats de naissance (position tirée comme en jeu) qui
## respectent les conditions physiques, moyennée sur l'année.
func favourable_fraction() -> float:
	return _favourable_fraction


func birth_probability() -> float:
	return _birth_probability


static func hash01(a: int, b: int, c: int) -> float:
	var x := ((a & 0xFFFFFFFF) * 0x9E3779B1 + (b & 0xFFFFFFFF) * 0x85EBCA6B
		+ (c & 0xFFFFFFFF) * 0xC2B2AE35) & 0xFFFFFFFF
	x = (x ^ (x >> 16)) & 0xFFFFFFFF
	x = (x * 0x7FEB352D) & 0xFFFFFFFF
	x = (x ^ (x >> 15)) & 0xFFFFFFFF
	x = (x * 0x846CA68B) & 0xFFFFFFFF
	x = (x ^ (x >> 16)) & 0xFFFFFFFF
	return float(x) / 4294967296.0


func season_at(time_s: float) -> float:
	return sin(TAU * fposmod(time_s, year_s) / year_s)


static func unit_vector(lat: float, lon: float) -> Vector3:
	var c := cos(lat)
	return Vector3(c * cos(lon), sin(lat), c * sin(lon))


static func east_at(n: Vector3) -> Vector3:
	var e := Vector3(-n.z, 0.0, n.x)
	var length := e.length()
	return e / length if length > 1e-6 else Vector3(0.0, 0.0, 1.0)


static func north_at(n: Vector3) -> Vector3:
	var e := east_at(n)
	var c := sqrt(maxf(1.0 - n.y * n.y, 0.0))
	return Vector3(-n.y * e.z, c, n.y * e.x)


## Candidat de naissance du créneau `slot` : (lat, lon) en radians et tirage de
## probabilité. Les tirages dépendent uniquement de la graine et du créneau.
func _candidate(slot: int) -> Dictionary:
	var lat_abs := deg_to_rad(lerpf(MIN_BIRTH_LAT_DEG, MAX_BIRTH_LAT_DEG,
		hash01(seed_value, slot, 2)))
	var hemisphere := 1.0 if hash01(seed_value, slot, 3) < 0.5 else -1.0
	return {
		"lat": lat_abs * hemisphere,
		"lon": (hash01(seed_value, slot, 1) * 2.0 - 1.0) * PI,
		"roll": hash01(seed_value, slot, 4),
	}


func _site_is_favourable(lat: float, lon: float, time_s: float) -> bool:
	if environment == null:
		return false
	var step := deg_to_rad(3.0)
	for offset: Vector2 in [Vector2(0, 0), Vector2(step, 0), Vector2(-step, 0), Vector2(0, step), Vector2(0, -step)]:
		var la := clampf(lat + offset.x, -PI * 0.5, PI * 0.5)
		var lo := lon + offset.y / maxf(cos(lat), 0.2)
		if environment.ocean_at(la, lo) < 0.5:
			return false
	if environment.temperature_at(lat, lon, season_at(time_s)) < SST_THRESHOLD_C:
		return false
	return environment.water_at(lat, lon) >= MIN_WATER_MM


func _estimate_favourable_fraction() -> float:
	if environment == null:
		return 0.0
	var samples := 1200
	var good := 0
	for k in range(samples):
		var candidate := _candidate(1000003 + k)
		# Réparti sur toute l'année (saisons).
		var t := float(k) / float(samples) * year_s
		if _site_is_favourable(candidate["lat"], candidate["lon"], t):
			good += 1
	return float(good) / float(samples)


## Fait naître un cyclone à la main (démo, tests). Renvoie son entrée ou {}.
func spawn(lat: float, lon: float, intensity: float = BIRTH_INTENSITY) -> Dictionary:
	if active.size() >= MAX_CYCLONES:
		return {}
	var cyclone := {
		"id": _next_id,
		"position": unit_vector(lat, lon),
		"lat": lat,
		"lon": lon,
		"hemisphere": 1.0 if lat >= 0.0 else -1.0,
		"intensity": intensity,
		"max_intensity": intensity,
		"age_s": 0.0,
		"radius": 0.0,
		"vmax": 0.0,
		"limiter": "none",
		"distance_rad": 0.0,
	}
	_next_id += 1
	_update_shape(cyclone)
	active.append(cyclone)
	total_born += 1
	return cyclone


func _update_shape(cyclone: Dictionary) -> void:
	var intensity: float = cyclone["intensity"]
	cyclone["radius"] = 0.020 + 0.012 * intensity
	cyclone["vmax"] = 14.0 + 46.0 * intensity


func _event(cyclone: Dictionary, time_s: float) -> Dictionary:
	return {
		"id": cyclone["id"],
		"lat_deg": rad_to_deg(cyclone["lat"]),
		"lon_deg": rad_to_deg(cyclone["lon"]),
		"hemisphere": cyclone["hemisphere"],
		"intensity": cyclone["intensity"],
		"max_intensity": cyclone["max_intensity"],
		"age_days": float(cyclone["age_s"]) / 86400.0,
		"time_days": time_s / 86400.0,
		"limiter": cyclone["limiter"],
	}


## Avance les cyclones de `dt_s` à partir de l'instant `time_s`. Renvoie
## {"born": [...], "ended": [...]} (événements décrits par _event()).
func advance(time_s: float, dt_s: float) -> Dictionary:
	var born: Array[Dictionary] = []
	var ended: Array[Dictionary] = []
	if environment == null:
		return {"born": born, "ended": ended}

	# Naissances : un créneau de tirage toutes les BIRTH_INTERVAL_S.
	var first_slot := int(floor(time_s / BIRTH_INTERVAL_S))
	var last_slot := int(floor((time_s + dt_s) / BIRTH_INTERVAL_S))
	for slot in range(first_slot + 1, last_slot + 1):
		var slot_time := float(slot) * BIRTH_INTERVAL_S
		var candidate := _candidate(slot)
		if float(candidate["roll"]) >= _birth_probability:
			continue
		if active.size() >= MAX_CYCLONES:
			continue
		var lat: float = candidate["lat"]
		var lon: float = candidate["lon"]
		if not _site_is_favourable(lat, lon, slot_time):
			continue
		var position := unit_vector(lat, lon)
		var too_close := false
		for other in active:
			if (other["position"] as Vector3).angle_to(position) < MIN_SEPARATION_RAD:
				too_close = true
				break
		if too_close:
			continue
		var cyclone := spawn(lat, lon)
		if not cyclone.is_empty():
			born.append(_event(cyclone, slot_time))

	# Évolution des cyclones actifs.
	var season := season_at(time_s)
	var survivors: Array[Dictionary] = []
	for cyclone in active:
		_advance_one(cyclone, time_s, dt_s, season)
		if float(cyclone["intensity"]) < END_INTENSITY:
			ended.append(_event(cyclone, time_s + dt_s))
			total_ended += 1
		else:
			survivors.append(cyclone)
	active = survivors
	return {"born": born, "ended": ended}


func _advance_one(cyclone: Dictionary, _time_s: float, dt_s: float, season: float) -> void:
	var lat: float = cyclone["lat"]
	var lon: float = cyclone["lon"]
	var hemisphere: float = cyclone["hemisphere"]
	var lat_deg := absf(rad_to_deg(lat))
	var intensity: float = cyclone["intensity"]

	# --- Trajectoire ---------------------------------------------------------
	# Écoulement directeur : composante zonale du vent de surface (la composante
	# méridienne des alizés est une convergence de basse couche, pas un
	# déplacement du cyclone) plus la dérive bêta vers l'ouest et le pôle.
	var steering := Vector2(environment.wind_at(lat, lon).x * STEERING_WIND_MULT, 0.0)
	var poleward := 1.0 + 3.0 * clampf(lat_deg / 35.0, 0.0, 1.0)
	steering += Vector2(-1.5, hemisphere * poleward)
	var speed := steering.length()
	if speed > 1e-3:
		var position: Vector3 = cyclone["position"]
		var direction := (east_at(position) * steering.x + north_at(position) * steering.y) / speed
		var angle := speed * dt_s / reference_radius_m
		position = (position * cos(angle) + direction * sin(angle)).normalized()
		cyclone["position"] = position
		cyclone["lat"] = asin(clampf(position.y, -1.0, 1.0))
		cyclone["lon"] = atan2(position.z, position.x)
		cyclone["distance_rad"] = float(cyclone["distance_rad"]) + angle
		lat = cyclone["lat"]
		lon = cyclone["lon"]
		lat_deg = absf(rad_to_deg(lat))

	# --- Intensité -----------------------------------------------------------
	var temperature := environment.temperature_at(lat, lon, season)
	var ocean := environment.ocean_at(lat, lon)
	var target := 0.0
	var tau := 2.5 * 86400.0
	var limiter := "none"
	if ocean < 0.5:
		tau = 0.9 * 86400.0
		limiter = "land"
	elif temperature < SST_THRESHOLD_C:
		tau = 2.2 * 86400.0
		limiter = "cold_water"
	else:
		target = clampf(0.45 + 0.1 * (temperature - SST_THRESHOLD_C), 0.45, 1.0)
		if lat_deg > 28.0:
			target *= maxf(0.15, 1.0 - (lat_deg - 28.0) / 22.0)
			limiter = "extratropical"
		if intensity > target:
			tau = 2.0 * 86400.0
	if lat_deg < 4.0:
		target = 0.0
		tau = 0.5 * 86400.0
		limiter = "equator"
	intensity += (target - intensity) * (1.0 - exp(-dt_s / tau))
	cyclone["intensity"] = intensity
	cyclone["max_intensity"] = maxf(float(cyclone["max_intensity"]), intensity)
	cyclone["age_s"] = float(cyclone["age_s"]) + dt_s
	cyclone["limiter"] = limiter
	cyclone["hemisphere"] = 1.0 if lat >= 0.0 else -1.0
	_update_shape(cyclone)


## Données du tampon GPU : MAX_CYCLONES x 2 vec4 (centre + intensité, puis rayon,
## vent max, hémisphère, âge en jours).
func get_gpu_bytes() -> PackedByteArray:
	var floats := PackedFloat32Array()
	floats.resize(MAX_CYCLONES * 8)
	floats.fill(0.0)
	for i in range(mini(active.size(), MAX_CYCLONES)):
		var cyclone := active[i]
		var p: Vector3 = cyclone["position"]
		var o := i * 8
		floats[o] = p.x
		floats[o + 1] = p.y
		floats[o + 2] = p.z
		floats[o + 3] = cyclone["intensity"]
		floats[o + 4] = cyclone["radius"]
		floats[o + 5] = cyclone["vmax"]
		floats[o + 6] = cyclone["hemisphere"]
		floats[o + 7] = float(cyclone["age_s"]) / 86400.0
	return floats.to_byte_array()


## Copie publique des cyclones actifs (degrés, sans vecteurs internes).
func describe_active() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for cyclone in active:
		result.append({
			"id": cyclone["id"],
			"lat_deg": rad_to_deg(cyclone["lat"]),
			"lon_deg": rad_to_deg(cyclone["lon"]),
			"hemisphere": cyclone["hemisphere"],
			"intensity": cyclone["intensity"],
			"max_intensity": cyclone["max_intensity"],
			"age_days": float(cyclone["age_s"]) / 86400.0,
			"max_wind_ms": cyclone["vmax"],
			"radius_deg": rad_to_deg(cyclone["radius"]),
			"limiter": cyclone["limiter"],
		})
	return result
