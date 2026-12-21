class_name PGCloudEnvironment
extends RefCounted
## Copie CPU, à faible résolution, des champs climatiques qui pilotent la
## simulation de nuages (lot L17) : vent de surface, eau précipitable,
## température annuelle, amplitude saisonnière et masque océanique.
##
## Elle sert uniquement au modèle de cyclones (naissance, trajectoire,
## intensité), qui tourne sur le CPU : quelques dizaines de milliers de cellules
## suffisent, et le modèle reste ainsi indépendant de l'état du GPU.
##
## Grille de la même projection de Lambert que le reste du générateur :
## colonne = longitude (colonne 0 = -180°), ligne = sin(latitude) (ligne 0 =
## pôle Nord).

const DEFAULT_SIZE := Vector2i(256, 128)

var size: Vector2i = DEFAULT_SIZE
## Vent de surface (m/s), 2 valeurs par cellule : est puis nord.
var wind := PackedFloat32Array()
## Eau précipitable (mm).
var water := PackedFloat32Array()
## Température annuelle (°C).
var temperature := PackedFloat32Array()
## Demi-amplitude saisonnière (°C).
var amplitude := PackedFloat32Array()
## Océan : 0 (terre) à 1 (océan).
var ocean := PackedFloat32Array()


func configure(new_size: Vector2i) -> void:
	size = new_size
	var count := size.x * size.y
	wind.resize(count * 2)
	water.resize(count)
	temperature.resize(count)
	amplitude.resize(count)
	ocean.resize(count)


## Construit l'environnement à partir des deux textures d'environnement de la
## simulation lues sur le GPU (RGBA32F : env0 = vent est, vent nord, eau
## précipitable, ascendance ; env1 = température, amplitude, océan, nuages).
static func from_env_images(env0: Image, env1: Image, target_size: Vector2i = DEFAULT_SIZE) -> PGCloudEnvironment:
	var result := PGCloudEnvironment.new()
	var a := env0.duplicate() as Image
	var b := env1.duplicate() as Image
	if a.get_size() != target_size:
		a.resize(target_size.x, target_size.y, Image.INTERPOLATE_BILINEAR)
	if b.get_size() != target_size:
		b.resize(target_size.x, target_size.y, Image.INTERPOLATE_BILINEAR)
	result.configure(target_size)
	var da := a.get_data().to_float32_array()
	var db := b.get_data().to_float32_array()
	var count := target_size.x * target_size.y
	for i in range(count):
		result.wind[i * 2] = da[i * 4]
		result.wind[i * 2 + 1] = da[i * 4 + 1]
		result.water[i] = da[i * 4 + 2]
		result.temperature[i] = db[i * 4]
		result.amplitude[i] = db[i * 4 + 1]
		result.ocean[i] = db[i * 4 + 2]
	return result


## Environnement zonal synthétique (tests, démos sans génération) : alizés,
## vents d'ouest et vents polaires à trois cellules, température qui décroît
## avec la latitude, océan partout.
static func synthetic(target_size: Vector2i = DEFAULT_SIZE, mean_equator_c: float = 28.0,
		mean_pole_c: float = -25.0) -> PGCloudEnvironment:
	var result := PGCloudEnvironment.new()
	result.configure(target_size)
	for y in range(target_size.y):
		var s := 1.0 - 2.0 * (float(y) + 0.5) / float(target_size.y)
		var lat_deg := rad_to_deg(asin(clampf(s, -1.0, 1.0)))
		var u := zonal_wind_profile(lat_deg)
		var t := lerpf(mean_pole_c, mean_equator_c, 1.0 - s * s)
		for x in range(target_size.x):
			var i := y * target_size.x + x
			result.wind[i * 2] = u
			result.wind[i * 2 + 1] = 0.0
			result.water[i] = 6.0 + 44.0 * exp(0.0693 * (t - 15.0)) / 3.0
			result.temperature[i] = t
			result.amplitude[i] = 12.0 * absf(s)
			result.ocean[i] = 1.0
	return result


## Vent zonal moyen (m/s, positif vers l'est) d'un modèle à trois cellules.
static func zonal_wind_profile(lat_deg: float) -> float:
	var a := absf(lat_deg)
	if a < 30.0:
		return -6.0 * sin(PI * a / 30.0)
	if a < 60.0:
		return 8.0 * sin(PI * (a - 30.0) / 30.0)
	return -4.0 * sin(PI * (a - 60.0) / 30.0)


func _index(lat: float, lon: float) -> int:
	var x := int(floor((lon + PI) / TAU * float(size.x)))
	var y := int(floor((1.0 - sin(lat)) * 0.5 * float(size.y)))
	return clampi(y, 0, size.y - 1) * size.x + posmod(x, size.x)


func _bilinear(array: PackedFloat32Array, stride: int, channel: int, lat: float, lon: float) -> float:
	var fx := (lon + PI) / TAU * float(size.x) - 0.5
	var fy := (1.0 - sin(lat)) * 0.5 * float(size.y) - 0.5
	var x0 := int(floor(fx))
	var y0 := int(floor(fy))
	var tx := fx - float(x0)
	var ty := fy - float(y0)
	var xa := posmod(x0, size.x)
	var xb := posmod(x0 + 1, size.x)
	var ya := clampi(y0, 0, size.y - 1)
	var yb := clampi(y0 + 1, 0, size.y - 1)
	var a := array[(ya * size.x + xa) * stride + channel]
	var b := array[(ya * size.x + xb) * stride + channel]
	var c := array[(yb * size.x + xa) * stride + channel]
	var d := array[(yb * size.x + xb) * stride + channel]
	return lerpf(lerpf(a, b, tx), lerpf(c, d, tx), ty)


## Saison : sin(2 pi t / année), +1 à l'été boréal.
func temperature_at(lat: float, lon: float, season: float = 0.0) -> float:
	var annual := _bilinear(temperature, 1, 0, lat, lon)
	var half := _bilinear(amplitude, 1, 0, lat, lon)
	return annual + half * season * tanh(4.0 * sin(lat))


func ocean_at(lat: float, lon: float) -> float:
	return ocean[_index(lat, lon)]


func water_at(lat: float, lon: float) -> float:
	return _bilinear(water, 1, 0, lat, lon)


## Vent de surface (est, nord) en m/s.
func wind_at(lat: float, lon: float) -> Vector2:
	return Vector2(_bilinear(wind, 2, 0, lat, lon), _bilinear(wind, 2, 1, lat, lon))
