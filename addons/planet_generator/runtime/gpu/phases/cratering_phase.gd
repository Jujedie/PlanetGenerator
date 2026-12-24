extends RefCounted
## Phase « CRATÈRES D'IMPACT » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

const _DryRelief := preload("res://addons/planet_generator/runtime/gpu/phases/dry_relief.gd")

## Cratères par km² à densité 1. Un monde mort a une atmosphère et des pluies
## qui en effacent la plupart. Sans air, les hautes terres sont saturées : la
## Lune compte environ 5 200 cratères de plus de 20 km de diamètre, soit
## 0,0014 par km² à une échelle dix fois plus petite.
const CRATERS_PER_KM2 := 0.00035
const CRATERS_PER_KM2_NO_ATMOS := 0.0036
const CRATERS_PER_KM2_STERILE := 0.0018
const MAX_CRATERS := 3000
const MAX_CRATERS_DRY := 16000
const SIZE_EXPONENT := 2.8
## Hauteur d'une bande de tri (lignes), égale à celle d'un groupe du shader.
const BAND_ROWS := 16
## Portée des traînées d'éjectas (rayons) et âge sous lequel elles existent,
## comme RAY_EXTENT et RAY_FRESH_AGE dans cratering.glsl.
const RAY_EXTENT := 6.0
const RAY_FRESH_AGE := 0.10

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Applique des cratères d'impact sur les planètes sans atmosphère.
##
## Cette phase génère procéduralement des cratères avec :
## - Distribution en loi de puissance (petits fréquents, gros rares)
## - Profil réaliste (bowl + rim + ejecta)
## - Variation azimutale pour éviter les cercles parfaits
##
## N'est exécutée que pour les types 3, 4 et 5. Les mondes sans vie (3 et 5)
## reçoivent d'abord un relief sans tectonique des plaques (dry_relief.gd).
##
## @param params: Dictionnaire contenant seed, planet_type, crater_density, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	if not ctx.gpu.shaders.has("cratering") or not ctx.gpu.shaders["cratering"].is_valid():
		push_warning("[Orchestrator] ⚠️ cratering shader non disponible, phase ignorée")
		return

	# Types avec cratères : Sans Atmosphère (3), Mort (4), Stérile (5).
	var atmosphere_type = int(params.get("planet_type", 0))
	if atmosphere_type not in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_DEAD, PGPlanetData.TYPE_STERILE]:
		print("[Orchestrator] ⏭️ Phase 0.6 : Cratères ignorés (planète avec atmosphère épaisse)")
		return

	print("[Orchestrator] ☄️ Phase 0.6 : Génération des cratères d'impact (type=", atmosphere_type, ")")

	var dry: bool = atmosphere_type != PGPlanetData.TYPE_DEAD
	var dry_relief: _DryRelief = null
	if dry:
		dry_relief = _DryRelief.new(ctx)
		if not dry_relief.run(params, w, h):
			dry_relief = null

	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	var seed_val = int(params.get("seed", 12345)) & 0xFFFFFFFF
	var crater_density = clampf(float(params.get("crater_density", 0.5)), 0.0, 1.0)
	var planet_radius_km = maxf(float(params.get("planet_radius", 1737.0)), 1.0)
	var planet_density = maxf(float(params.get("planet_density", 5.51)), 0.01)

	# Physical cell scale of the Lambert equal-area grid (PGPlanetGridContract).
	# Crater radii are expressed in kilometres, so changing texture resolution
	# only changes how many cells represent a crater, never its real size. The
	# shader derives the planet radius from meters_per_pixel_x (equatorial cell
	# width); meters_per_pixel_y is the equatorial north-south cell height.
	var meters_per_pixel_x = (2.0 * PI * planet_radius_km * 1000.0) / float(maxi(w, 1))
	var meters_per_pixel_y = (2.0 * planet_radius_km * 1000.0) / float(maxi(h, 1))

	# The UI values are physical radii in km. Limit a crater to 25% of the body
	# radius so invalid project settings cannot create a globe-sized depression.
	var physical_radius_cap_km = maxf(1.0, planet_radius_km * 0.25)
	var requested_min_radius_km = maxf(float(params.get("crater_min_radius", 3.0)), 0.25)
	var requested_max_radius_km = maxf(float(params.get("crater_max_radius", 24.0)), requested_min_radius_km)
	var max_radius_km = minf(requested_max_radius_km, physical_radius_cap_km)
	var min_radius_km = minf(requested_min_radius_km, max_radius_km)

	# Count craters per physical surface area rather than per texture pixel.
	# The reference density keeps the historical default close to ~50 visible
	# craters on a 150 km-radius body, while larger bodies naturally have more
	# impacts without making individual craters larger.
	var surface_area_km2 = 4.0 * PI * planet_radius_km * planet_radius_km
	var craters_per_km2_at_density_one := CRATERS_PER_KM2
	if dry:
		craters_per_km2_at_density_one = (CRATERS_PER_KM2_NO_ATMOS
			if atmosphere_type == PGPlanetData.TYPE_NO_ATMOS else CRATERS_PER_KM2_STERILE)
	var wanted_craters := roundi(surface_area_km2 * craters_per_km2_at_density_one * crater_density)
	var num_craters := clampi(wanted_craters, 8, MAX_CRATERS_DRY if dry else MAX_CRATERS)
	if dry and wanted_craters > num_craters:
		# Grande planète : garder tous les grands cratères et renoncer aux plus
		# petits, plutôt que d'éclaircir toutes les tailles.
		min_radius_km = minf(max_radius_km * 0.5,
			min_radius_km * pow(float(wanted_craters) / float(num_craters), 1.0 / (SIZE_EXPONENT - 1.0)))

	# Simple-to-complex crater transition scales approximately as 1/g. This is
	# ~18 km diameter on the Moon, ~8 km on Mars and ~3 km on Earth. Small low-g
	# bodies therefore keep simple bowl craters to much larger diameters.
	var gravity = ctx.compute_gravity(planet_radius_km, planet_density)
	var complex_transition_diameter_km = clampf(29.16 / maxf(gravity, 0.05), 3.0, 250.0)

	var depth_ratio = clampf(float(params.get("crater_depth_ratio", 0.25)), 0.01, 1.0)
	var rim_height_ratio = clampf(float(params.get("crater_rim_ratio", 0.15)), 0.02, 0.5)
	var ejecta_extent = clampf(float(params.get("crater_ejecta_extent", 2.5)), 1.05, 4.0)
	var ejecta_decay = maxf(float(params.get("crater_ejecta_decay", 3.0)), 0.1)
	var azimuth_variation = clampf(float(params.get("crater_azimuth_var", 0.3)), 0.0, 1.0)

	var crater_data = _build_crater_descriptor_bytes(
		seed_val,
		w,
		h,
		num_craters,
		min_radius_km,
		max_radius_km,
		dry_relief
	)
	num_craters = crater_data.size() / 48
	var crater_buffer = ctx.rd.storage_buffer_create(crater_data.size(), crater_data)
	if not crater_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create crater descriptor buffer")
		return

	print("  Nombre de cratères: ", num_craters, " (densité surfacique)")
	print("  Rayon physique: ", min_radius_km, " - ", max_radius_km, " km")
	print("  Échelle: ", snappedf(meters_per_pixel_x, 0.01), " × ", snappedf(meters_per_pixel_y, 0.01), " m/px")
	print("  Transition simple/complexe: ", snappedf(complex_transition_diameter_km, 0.1), " km de diamètre")
	print("  Éjectas: ", ejecta_extent, "× rayon")

	# Bloc push_constant, 64 octets : 4 uints + 8 floats, puis mondes sans vie. Les centres et tailles
	# des cratères vivent dans un SSBO std430 compact (set 1), généré une seule
	# fois côté CPU plutôt que re-haché pour chaque couple pixel/cratère.
	var push := PGGPUContext.pack_push_constants([
		seed_val, w, h, num_craters,
		depth_ratio, rim_height_ratio, ejecta_extent, ejecta_decay,
		azimuth_variation, meters_per_pixel_x, meters_per_pixel_y,
		complex_transition_diameter_km,
		1 if dry else 0, _max_sun_tilt(params) if dry else -1.0, 0.0, 0.0,
	])
	var band_data := _build_row_bands(crater_data, h, planet_radius_km, ejecta_extent, dry)
	var band_buffer := ctx.rd.storage_buffer_create(band_data.size(), band_data)
	var crater_set := ctx.rd.uniform_set_create([
		PGGPUContext.storage_buffer_uniform(0, crater_buffer),
		PGGPUContext.storage_buffer_uniform(1, band_buffer),
	], ctx.gpu.shaders["cratering"], 1)
	if not crater_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create cratering crater set")
		ctx.gpu.release_rid(crater_buffer)
		ctx.gpu.release_rid(band_buffer)
		return

	ctx.gpu.dispatch("cratering", [ctx.gpu.uniform_sets["cratering_textures"], crater_set],
		push, Vector3i(groups_x, groups_y, 1))

	ctx.gpu.release_rid(crater_set)
	ctx.gpu.release_rid(crater_buffer)
	ctx.gpu.release_rid(band_buffer)

	print("[Orchestrator] ✅ Phase 0.6 : Cratères générés")


## Inclinaison maximale du soleil (rad), pour les ombres permanentes des pôles.
## Négative si l'utilisateur ne veut pas de glace.
func _max_sun_tilt(params: Dictionary) -> float:
	if float(params.get("ice_probability", 0.9)) <= 0.0:
		return -1.0
	return deg_to_rad(clampf(float(params.get("obliquity_deg", 23.44)), 0.0, 90.0))


## Indices des cratères à portée de chaque bande de lignes, dans l'ordre de la
## liste : d'abord le début de chaque bande, puis les indices.
func _build_row_bands(crater_data: PackedByteArray, h: int, planet_radius_km: float,
		ejecta_extent: float, dry: bool) -> PackedByteArray:
	var craters := crater_data.to_float32_array()
	var band_count := ceili(float(h) / float(BAND_ROWS))
	var bands: Array[PackedInt32Array] = []
	bands.resize(band_count)
	for crater_idx in craters.size() / 12:
		var base := crater_idx * 12
		var extent := ejecta_extent
		if dry and craters[base + 3] <= RAY_FRESH_AGE:
			extent = maxf(extent, RAY_EXTENT)
		# Distance mesurée dans le plan tangent (sinus de l'angle), avec marge.
		var reach := asin(minf(craters[base + 2] * extent / planet_radius_km, 1.0)) + 0.002
		var latitude := asin(clampf(craters[base + 10], -1.0, 1.0))
		var north := sin(minf(latitude + reach, PI * 0.5))
		var south := sin(maxf(latitude - reach, -PI * 0.5))
		var first := clampi(floori(((1.0 - north) * 0.5 * float(h) - 1.0) / float(BAND_ROWS)), 0, band_count - 1)
		var last := clampi(floori(((1.0 - south) * 0.5 * float(h) + 1.0) / float(BAND_ROWS)), 0, band_count - 1)
		for band in range(first, last + 1):
			bands[band].append(crater_idx)
	var header := PackedInt32Array()
	var indices := PackedInt32Array()
	for band in bands:
		header.append(band_count + 1 + indices.size())
		indices.append_array(band)
	header.append(band_count + 1 + indices.size())
	header.append_array(indices)
	return header.to_byte_array()


func _build_crater_descriptor_bytes(
	seed_val: int,
	w: int,
	h: int,
	num_craters: int,
	min_radius_km: float,
	max_radius_km: float,
	dry_relief: _DryRelief = null
) -> PackedByteArray:
	# Three vec4 values per crater (48 bytes):
	#   A = center_x_px, center_y_px, physical_radius_km, degradation_age
	#   B = minor/major axis ratio, rotation, rim phase, morphology random
	#   C = cos(latitude) metric scale, unit vector of the centre (x, y, z)
	var values = PackedFloat32Array()
	values.resize(num_craters * 12)

	# Differential size-frequency distribution dN/dr ~ r^-2.8. The old shader
	# was actually log-uniform despite its "power-law" comment and produced far
	# too many giant craters. This exponent yields many small impacts and only a
	# few large basins, which is much closer to observed crater populations.
	var size_exponent = SIZE_EXPONENT
	var inverse_exponent = 1.0 - size_exponent
	var min_power = pow(min_radius_km, inverse_exponent)
	var max_power = pow(max_radius_km, inverse_exponent)

	for crater_idx in range(num_craters):
		var h0 = _crater_hash32(crater_idx + seed_val)
		var h1 = _crater_hash32(h0)
		var h2 = _crater_hash32(h1)
		var h3 = _crater_hash32(h2)
		var h4 = _crater_hash32(h3)
		var h5 = _crater_hash32(h4)
		var h6 = _crater_hash32(h5)
		var h7 = _crater_hash32(h6)

		# Uniform distribution on a sphere. On the equal-area grid contract a
		# uniform sin(latitude) is a uniform row position (north pole = row 0).
		var center_x = _crater_rand01(h0) * float(w)
		var sin_latitude = clampf(_crater_rand01(h1) * 2.0 - 1.0, -0.999999, 0.999999)
		var latitude = asin(sin_latitude)
		var center_y = (1.0 - sin_latitude) * 0.5 * float(h)

		var size_u = _crater_rand01(h2)
		var radius_km = pow(lerpf(min_power, max_power, size_u), 1.0 / inverse_exponent)

		# 0=fresh, 1=old/degraded. Bias mildly toward mature craters so the final
		# terrain does not look like every impact happened at the same instant.
		var degradation_age = pow(_crater_rand01(h3), 0.65)

		# Almost all impact craters are near-circular. Only the rarest grazing
		# impacts receive noticeable ellipticity.
		var grazing = pow(_crater_rand01(h4), 7.0)
		var axis_ratio = 1.0 - 0.22 * grazing
		var rotation = _crater_rand01(h5) * TAU
		var rim_phase = _crater_rand01(h6) * TAU
		var morphology_random = _crater_rand01(h7)
		var longitude_scale = maxf(absf(cos(latitude)), 0.08)

		var base = crater_idx * 12
		values[base + 0] = center_x
		values[base + 1] = center_y
		values[base + 2] = radius_km
		values[base + 3] = degradation_age
		values[base + 4] = axis_ratio
		values[base + 5] = rotation
		values[base + 6] = rim_phase
		values[base + 7] = morphology_random
		values[base + 8] = longitude_scale
		# Same convention as PGPlanetGridContract.global_cell_to_unit_vector().
		var longitude = center_x / float(w) * TAU - PI
		var cos_latitude = cos(latitude)
		values[base + 9] = cos_latitude * cos(longitude)
		values[base + 10] = sin_latitude
		values[base + 11] = cos_latitude * sin(longitude)

	if dry_relief == null:
		return values.to_byte_array()
	# Mondes sans vie : moins de cratères sur les terrains jeunes, et liste
	# rangée du plus ancien au plus récent (le dernier efface les autres).
	var order: Array = []
	for crater_idx in range(num_craters):
		var base = crater_idx * 12
		var direction := Vector3(values[base + 9], values[base + 10], values[base + 11])
		var draw := _crater_rand01(_crater_hash32(crater_idx * 7 + seed_val + 991))
		if draw < dry_relief.crater_survival(direction):
			order.append([values[base + 3], crater_idx])
	order.sort_custom(func(a, b): return a[0] > b[0] if a[0] != b[0] else a[1] < b[1])
	var sorted := PackedFloat32Array()
	for entry in order:
		sorted.append_array(values.slice(entry[1] * 12, entry[1] * 12 + 12))
	return sorted.to_byte_array()


func _crater_hash32(value: int) -> int:
	var x = value & 0xFFFFFFFF
	x = (x ^ (x >> 16)) & 0xFFFFFFFF
	x = (x * 0x85EBCA6B) & 0xFFFFFFFF
	x = (x ^ (x >> 13)) & 0xFFFFFFFF
	x = (x * 0xC2B2AE35) & 0xFFFFFFFF
	x = (x ^ (x >> 16)) & 0xFFFFFFFF
	return x


func _crater_rand01(hash_value: int) -> float:
	return float(hash_value & 0xFFFFFFFF) / 4294967295.0
