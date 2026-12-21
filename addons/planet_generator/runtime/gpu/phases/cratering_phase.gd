extends RefCounted
## Phase « CRATÈRES D'IMPACT » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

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
## N'est exécutée QUE si atmosphere_type == 3 (sans atmosphère).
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
	var craters_per_km2_at_density_one = 0.00035
	var num_craters = clampi(
		roundi(surface_area_km2 * craters_per_km2_at_density_one * crater_density),
		8,
		3000
	)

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
		max_radius_km
	)
	var crater_buffer = ctx.rd.storage_buffer_create(crater_data.size(), crater_data)
	if not crater_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create crater descriptor buffer")
		return

	print("  Nombre de cratères: ", num_craters, " (densité surfacique)")
	print("  Rayon physique: ", min_radius_km, " - ", max_radius_km, " km")
	print("  Échelle: ", snappedf(meters_per_pixel_x, 0.01), " × ", snappedf(meters_per_pixel_y, 0.01), " m/px")
	print("  Transition simple/complexe: ", snappedf(complex_transition_diameter_km, 0.1), " km de diamètre")
	print("  Éjectas: ", ejecta_extent, "× rayon")

	# std140, 48 bytes:
	# 4 uints + 8 floats. The crater centres/sizes themselves live in a compact
	# std430 SSBO and are generated once on CPU instead of being re-hashed for
	# every pixel/crater pair in the shader.
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(48)
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_u32(12, num_craters)
	buffer_bytes.encode_float(16, depth_ratio)
	buffer_bytes.encode_float(20, rim_height_ratio)
	buffer_bytes.encode_float(24, ejecta_extent)
	buffer_bytes.encode_float(28, ejecta_decay)
	buffer_bytes.encode_float(32, azimuth_variation)
	buffer_bytes.encode_float(36, meters_per_pixel_x)
	buffer_bytes.encode_float(40, meters_per_pixel_y)
	buffer_bytes.encode_float(44, complex_transition_diameter_km)

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create cratering param buffer")
		ctx.gpu.release_rid(crater_buffer)
		return

	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)

	var crater_uniform = RDUniform.new()
	crater_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	crater_uniform.binding = 1
	crater_uniform.add_id(crater_buffer)

	var param_set = ctx.rd.uniform_set_create([param_uniform, crater_uniform], ctx.gpu.shaders["cratering"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create cratering param set")
		ctx.gpu.release_rid(param_buffer)
		ctx.gpu.release_rid(crater_buffer)
		return

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["cratering"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["cratering_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(crater_buffer)

	print("[Orchestrator] ✅ Phase 0.6 : Cratères générés")


func _build_crater_descriptor_bytes(
	seed_val: int,
	w: int,
	h: int,
	num_craters: int,
	min_radius_km: float,
	max_radius_km: float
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
	var size_exponent = 2.8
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

	return values.to_byte_array()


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
