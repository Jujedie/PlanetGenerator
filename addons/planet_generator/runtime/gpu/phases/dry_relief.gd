extends RefCounted
## Relief des mondes sans vie (types 3 et 5), appliqué au début de la phase des
## cratères : tire les bassins d'impact, volcans et fossés en kilomètres, puis
## remplace le relief tectonique par dry_relief.glsl.
##
## Repères : la Lune a 17 % de mers de basalte, presque toutes sur une face ;
## Mercure 27 % de plaines lisses ; Mars un tiers de basses terres au nord, un
## bombement volcanique (Tharsis) et un grand fossé (Valles Marineris).

const SHADER_NAME := "dry_relief"
const SHADER_PATH := "res://addons/planet_generator/runtime/shaders/compute/topographie/dry_relief.glsl"

const KIND_BASIN := 0.0
const KIND_SHIELD := 1.0
const KIND_CANYON := 2.0

## Rayon des bassins, en fraction de celui de la planète (Orientale : 0,27 ;
## Imbrium : 0,33 ; Caloris : 0,31 ; Hellas : 0,34).
const BASIN_MIN_FRACTION := 0.075
const BASIN_MAX_FRACTION := 0.34
const BASIN_MAX_DEPTH_M := 4500.0
## Un bassin est d'autant moins profond, en proportion, qu'il est grand.
const BASIN_DEPTH_M_PER_KM := 90.0
## Cote de la lave répandue hors des bassins, sur la face mince.
const MARIA_LEVEL_M := -850.0
## Part du disque d'un bassin réellement noyée par la lave.
const FLOODED_DISC_SHARE := 0.80
const LAVA_FILL := 0.52

var ctx: PGGPUOrchestrator
## Terrains jeunes, où les cratères sont rares : [centre, demi-angle, part gardée].
var young_areas: Array = []

var _rng := RandomNumberGenerator.new()
var _near_side := Vector3.UP


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


func run(params: Dictionary, w: int, h: int) -> bool:
	if not ctx.gpu.load_compute_shader(SHADER_PATH, SHADER_NAME):
		push_error("[Orchestrator] ❌ dry_relief indisponible : relief tectonique conservé")
		return false
	var radius_km := maxf(float(params.get("planet_radius", 1737.0)), 1.0)
	var seed_value := int(params.get("seed", 12345)) & 0xFFFFFFFF
	_rng.seed = seed_value
	var martian := int(params.get("planet_type", 0)) == PGPlanetData.TYPE_STERILE
	var density := clampf(float(params.get("crater_density", 0.5)), 0.0, 1.0)
	var values := PackedFloat32Array()
	var lowland := Vector4(0.0, 1.0, 0.0, 0.0)
	var rise := Vector4(0.0, 1.0, 0.0, 0.0)
	var thin_side := Vector4(0.0, 1.0, 0.0, 0.0)
	var datum := 0.0
	if martian:
		var axis := _direction_near(Vector3.UP if _rng.randf() < 0.5 else Vector3.DOWN, 0.5)
		lowland = Vector4(axis.x, axis.y, axis.z, _rng.randf_range(3200.0, 4400.0))
		# Le bombement se dresse à la limite des deux hémisphères.
		var center := _direction_at(axis, deg_to_rad(_rng.randf_range(68.0, 88.0)))
		rise = Vector4(center.x, center.y, center.z, _rng.randf_range(2200.0, 3400.0))
		young_areas.append([axis, acos(0.33), 0.30])
		young_areas.append([center, 0.45, 0.35])
		_add_basins(values, roundi(lerpf(5.0, 11.0, density)), radius_km, 0.0)
		_add_volcanoes_and_canyons(values, center, axis, radius_km)
		datum = 0.045 * rise.w
	else:
		_add_basins(values, roundi(lerpf(18.0, 36.0, density)), radius_km, _rng.randf_range(0.10, 0.17))
		datum = -200.0
		thin_side = Vector4(_near_side.x, _near_side.y, _near_side.z, 1.0)

	var bytes := values.to_byte_array()
	var buffer := ctx.rd.storage_buffer_create(bytes.size(), bytes)
	var shader: RID = ctx.gpu.shaders[SHADER_NAME]
	var geo_set := ctx.rd.uniform_set_create(
		[ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"])], shader, 0)
	var feature_set := ctx.rd.uniform_set_create(
		[PGGPUContext.storage_buffer_uniform(0, buffer)], shader, 1)
	var valid := geo_set.is_valid() and feature_set.is_valid()
	if valid:
		var feature_count := values.size() / 12
		var roughness := 0.8 + clampf(float(params.get("terrain_scale", 150.0)), 0.0, 2000.0) / 500.0
		ctx.gpu.dispatch(SHADER_NAME, [geo_set, feature_set], PGGPUContext.pack_push_constants([
			seed_value, w, h, feature_count, lowland, rise, radius_km, roughness, datum, MARIA_LEVEL_M, thin_side,
		]), PGGPUContext.groups_for(Vector2i(w, h)))
		print("  Relief sans tectonique : ", feature_count, " grandes formes")
	else:
		push_error("[Orchestrator] ❌ Failed to create dry_relief sets")
	for rid in [feature_set, geo_set, buffer]:
		if rid.is_valid():
			ctx.gpu.release_rid(rid)
	return valid


## Part de cratères gardée à cet endroit : une plaine de lave ou une basse terre
## s'est formée après le grand bombardement.
func crater_survival(direction: Vector3) -> float:
	var survival := 1.0
	for area in young_areas:
		if direction.angle_to(area[0]) < float(area[1]):
			survival = minf(survival, float(area[2]))
	return survival


## Bassins d'impact, du plus grand au plus petit. `lava_share` : part visée de
## la surface couverte de lave. Les bassins d'une même face sont noyés d'abord,
## là où la croûte est mince.
func _add_basins(values: PackedFloat32Array, count: int, radius_km: float, lava_share: float) -> void:
	_near_side = _random_direction()
	var basins: Array = []
	for i in count:
		# Nombre cumulé en r^-2 ; le premier bassin est toujours grand.
		var u := _rng.randf() if i > 1 else _rng.randf_range(0.0, 0.03)
		var fraction := 1.0 / sqrt(lerpf(1.0 / (BASIN_MAX_FRACTION * BASIN_MAX_FRACTION),
			1.0 / (BASIN_MIN_FRACTION * BASIN_MIN_FRACTION), u))
		var direction := _random_direction()
		basins.append({"dir": direction, "fraction": fraction, "fill": 0.0, "phase": _rng.randf() * TAU,
			"rank": direction.angle_to(_near_side) + _rng.randf_range(0.0, 0.7) - 1.6 * fraction})
	var by_rank := basins.duplicate()
	by_rank.sort_custom(func(a, b): return a.rank < b.rank)
	var flooded := 0.0
	for basin in by_rank:
		if flooded >= lava_share:
			break
		flooded += 0.5 * (1.0 - cos(basin.fraction)) * FLOODED_DISC_SHARE
		basin.fill = LAVA_FILL
		young_areas.append([basin.dir, basin.fraction * 0.80, 0.15])
	basins.sort_custom(func(a, b): return a.fraction > b.fraction)
	for basin in basins:
		var basin_km: float = basin.fraction * radius_km
		var depth := minf(BASIN_MAX_DEPTH_M, BASIN_DEPTH_M_PER_KM * basin_km)
		_append(values, basin.dir, basin_km, Vector3.ZERO, depth, KIND_BASIN, basin.fill, basin.phase)


func _add_volcanoes_and_canyons(values: PackedFloat32Array, rise: Vector3, lowland: Vector3, radius_km: float) -> void:
	for i in _rng.randi_range(3, 5):
		var shield_km := radius_km * _rng.randf_range(0.055, 0.10)
		var center := _direction_at(rise, _rng.randf_range(0.05, 0.42))
		_append(values, center, shield_km, Vector3.ZERO, minf(16000.0, 150.0 * shield_km), KIND_SHIELD, 0.0, 0.0)
	# Fossé principal et branches parallèles, du bombement vers les terres hautes.
	var away := (rise.cross(lowland)).normalized() * (1.0 if _rng.randf() < 0.5 else -1.0)
	var start := (rise + away * 0.30 - lowland * 0.12).normalized()
	var stop := (rise + away * _rng.randf_range(1.2, 1.7) - lowland * 0.25).normalized()
	var side := start.cross(stop).normalized()
	for i in 3:
		var half_width := radius_km * (0.032 if i == 0 else _rng.randf_range(0.014, 0.021))
		var shift := side * (0.0 if i == 0 else (0.065 if i == 1 else -0.06))
		var from := 0.0 if i == 0 else _rng.randf_range(0.05, 0.30)
		var to := 1.0 if i == 0 else _rng.randf_range(0.55, 0.85)
		_append(values, (start.lerp(stop, from) + shift).normalized(), half_width,
			(start.lerp(stop, to) + shift).normalized(), minf(7000.0, 340.0 * half_width), KIND_CANYON, 0.0, 0.0)


func _append(values: PackedFloat32Array, a: Vector3, size_km: float, b: Vector3, height_m: float,
		kind: float, fill: float, phase: float) -> void:
	values.append_array(PackedFloat32Array([
		a.x, a.y, a.z, size_km, b.x, b.y, b.z, height_m, kind, fill, phase, 0.0]))


func _random_direction() -> Vector3:
	var y := _rng.randf_range(-1.0, 1.0)
	var longitude := _rng.randf() * TAU
	var ring := sqrt(maxf(1.0 - y * y, 0.0))
	return Vector3(ring * cos(longitude), y, ring * sin(longitude))


func _direction_near(axis: Vector3, spread: float) -> Vector3:
	return (axis + _random_direction() * spread).normalized()


## Direction à `angle` radians de l'axe, dans un azimut tiré au hasard.
func _direction_at(axis: Vector3, angle: float) -> Vector3:
	var side := axis.cross(Vector3.RIGHT if absf(axis.x) < 0.8 else Vector3.UP).normalized()
	return axis.rotated(side, angle).rotated(axis, _rng.randf() * TAU).normalized()
