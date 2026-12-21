extends RefCounted
## Phase « ATMOSPHÈRE & CLIMAT » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


const _ClimateModel := preload("res://addons/planet_generator/runtime/core/climate_model.gd")

const SHADER_DIR := "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/"
const COARSE_TEXTURES: Array[String] = [
	"climate_coarse_geo", "climate_coarse_wind",
	"climate_coarse_state_a", "climate_coarse_state_b",
]
## Largeur maximale de la grille atmosphérique grossière (cellules).
const COARSE_MAX_WIDTH := 256
## Vent maximal attendu (m/s), pour le pas de temps semi-lagrangien.
const MAX_WIND_MS := 12.0
## Durée simulée pour atteindre l'état stationnaire de l'humidité (s).
const MOISTURE_SPINUP_S := 24.0 * 86400.0
const MOISTURE_ACCUMULATION_STEPS := 24
## Amplitude des anomalies régionales de température (°C) et de pluie (relative).
const TEMPERATURE_ANOMALY_C := 1.5
const PRECIPITATION_VARIATION := 0.18
## Détail sous-maille de la pluie (log) : bruit de méso-échelle jusqu'à la
## cellule fine et gain de l'exposition maritime vue avec la côte fine.
const PRECIPITATION_MESOSCALE := 0.22
const PRECIPITATION_COAST_GAIN := 0.9

## Dernier profil zonal calculé (diagnostic, tests).
var last_solution: Dictionary = {}
## Minutage détaillé (synchronise le GPU après chaque étape) : PG_CLIMATE_PROFILE=1.
var _profile := OS.get_environment("PG_CLIMATE_PROFILE") == "1"
var _profile_t := 0


func _mark(label: String) -> void:
	if not _profile:
		return
	ctx.gpu.sync_for_cpu("climate_profile")
	var now := Time.get_ticks_msec()
	print("  [climat] %s : %d ms" % [label, now - _profile_t])
	_profile_t = now


## Génère les cartes climatiques (lot L10, climat physique).
##
## 1. Grille atmosphérique grossière (altitude moyenne, fraction d'eau).
## 2. Bilan d'énergie zonal sur CPU (PGClimateModel) : insolation selon
##    l'obliquité, transport méridien selon la rotation et l'effet de serre,
##    rétroaction glace-albédo, moyenne imposée (avg_temperature) ou calculée
##    (mode physique `physical_mean_temperature`).
## 3. Vents de surface à trois cellules (largeur liée à la rotation), freinés
##    par les terres et déviés par le relief.
## 4. Transport semi-lagrangien de l'humidité jusqu'à l'état stationnaire :
##    évaporation, pluie de convergence, orographie, ombre pluviométrique.
## 5. Température et cycle saisonnier par cellule, puis précipitations fines.
##
## ClimateTexture (RGBA32F) : R = température annuelle (°C), G = indice
## d'humidité P / (P + 1000 mm), B/A = vent de surface (m/s, repère image).
## climate_physics (RGBA32F) : R = précipitation (mm/an), G = demi-amplitude
## saisonnière (°C), B = eau précipitable (mm), A = ascendance (cm/s).
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🌡️ Phase 3 : Atmosphère & Climat")
	var groups := PGGPUContext.groups_for(Vector2i(w, h))
	var seed_val := int(params.get("seed", 12345))
	var avg_temperature := float(params.get("avg_temperature", 15.0))
	var humidity := clampf(float(params.get("global_humidity", 0.5)), 0.0, 1.0)
	var sea_level := float(params.get("sea_level", 0.0))
	var atmosphere_type := int(params.get("planet_type", 0))
	var radius_km := float(params.get("planet_radius", float(w) / 5.0133))
	var airless := atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]

	_profile_t = Time.get_ticks_msec()
	var coarse := Vector2i(mini(w, COARSE_MAX_WIDTH), 0)
	coarse.y = maxi(2, roundi(float(h) * float(coarse.x) / float(w)))
	if not _prepare(coarse, Vector2i(w, h)):
		push_warning("[Orchestrator] ⚠️ Climat : shaders ou textures indisponibles, phase ignorée")
		return

	# === 1. GRILLE GROSSIÈRE ===
	var coarse_groups := PGGPUContext.groups_for(coarse)
	var init_set := ctx.gpu.get_or_create_uniform_set("climate_coarse_init", "climate_coarse_init", [
		PGGPUContext.image_uniform(0, ctx.gpu.textures["geo"]),
		PGGPUContext.image_uniform(1, ctx.gpu.textures["climate_coarse_geo"]),
	])
	ctx.gpu.dispatch("climate_coarse_init", init_set, PGGPUContext.pack_push_constants([
		w, h, coarse.x, coarse.y, sea_level, 0.0, 0.0, 0.0
	]), coarse_groups)
	var coarse_geo := ctx.gpu.readback_texture_raw("climate_coarse_geo").to_float32_array()
	var mean_altitude := 0.0
	var water_fraction := 0.0
	var cells := maxi(coarse.x * coarse.y, 1)
	for i in range(0, mini(coarse_geo.size(), cells * 4), 4):
		mean_altitude += coarse_geo[i]
		water_fraction += coarse_geo[i + 1]
	mean_altitude /= float(cells)
	water_fraction /= float(cells)
	# Refroidissement moyen dû au relief : la moyenne de surface inclut les
	# montagnes, le profil zonal est donc résolu au niveau de la mer.
	var lapse_offset := -0.0065 * mean_altitude

	# === 2. BILAN D'ÉNERGIE ZONAL ===
	var model_params := params.duplicate()
	if airless:
		# Sans air, presque aucun transport de chaleur vers les pôles.
		model_params["greenhouse_factor"] = 0.02
	var solution: Dictionary = _ClimateModel.solve(model_params, avg_temperature - lapse_offset,
		_ClimateModel.DEFAULT_BANDS, lapse_offset)
	last_solution = solution
	var surface_mean := float(solution["mean_c"]) + lapse_offset
	last_solution["surface_mean_c"] = surface_mean
	print("  • Bilan d'énergie : moyenne %.1f °C (eau %.0f %%, relief moyen %.0f m), Hadley %.0f°, D = %.2f W/m²/K" % [
		surface_mean, water_fraction * 100.0, mean_altitude, solution["hadley_edge_deg"], solution["diffusion"]
	])
	_mark("grille grossière + bilan d'énergie")
	var zonal_bytes := _ClimateModel.to_gpu_buffer(solution)
	var zonal_ssbo := ctx.rd.storage_buffer_create(zonal_bytes.size(), zonal_bytes)

	# === 3. VENTS ===
	var wind_set := ctx.gpu.get_or_create_uniform_set("climate_wind", "climate_wind", [
		PGGPUContext.image_uniform(0, ctx.gpu.textures["climate_coarse_geo"]),
		PGGPUContext.image_uniform(1, ctx.gpu.textures["climate_coarse_wind"]),
	])
	ctx.gpu.dispatch("climate_wind", wind_set, PGGPUContext.pack_push_constants([
		coarse.x, coarse.y, float(solution["hadley_edge_deg"]), float(solution["ferrel_edge_deg"]),
		radius_km, 0.0 if airless else 1.0, clampf(float(params.get("obliquity_deg", 23.44)), 0.0, 90.0), 0.0
	]), coarse_groups)

	# Les anomalies des courants marins (canal A des vents) ne sont pas de
	# moyenne nulle : on retire leur moyenne surfacique (grille à aire égale)
	# pour que la moyenne globale reste celle demandée, relief compris.
	var coarse_wind := ctx.gpu.readback_texture_raw("climate_coarse_wind").to_float32_array()
	var current_mean := 0.0
	for i in range(3, mini(coarse_wind.size(), cells * 4), 4):
		current_mean += coarse_wind[i]
	current_mean /= float(cells)
	var temperature_offset := -current_mean
	last_solution["current_anomaly_mean_c"] = current_mean

	# === 4. HUMIDITÉ (état stationnaire) ===
	var cell_m := TAU * _ClimateModel_reference_radius_m() / float(coarse.x)
	var dt := 0.9 * cell_m / MAX_WIND_MS
	var iterations := clampi(ceili(MOISTURE_SPINUP_S / dt), 64, 400)
	var accumulate_from := iterations - MOISTURE_ACCUMULATION_STEPS
	var target_humidity := 0.0 if airless else lerpf(0.55, 0.92, humidity)
	var evaporation_scale := 0.0 if airless else pow(2.0, (humidity - 0.5) * 2.0)
	var zonal_uniform: Array[RDUniform] = [PGGPUContext.storage_buffer_uniform(0, zonal_ssbo)]
	var moisture_zonal := ctx.rd.uniform_set_create(zonal_uniform, ctx.gpu.shaders["climate_moisture"], 1)
	var sets_ab := ctx.rd.uniform_set_create(_moisture_uniforms("climate_coarse_state_a", "climate_coarse_state_b"), ctx.gpu.shaders["climate_moisture"], 0)
	var sets_ba := ctx.rd.uniform_set_create(_moisture_uniforms("climate_coarse_state_b", "climate_coarse_state_a"), ctx.gpu.shaders["climate_moisture"], 0)
	var batch := ctx.gpu.begin_compute()
	for it in range(iterations):
		batch.dispatch("climate_moisture", [sets_ab if it % 2 == 0 else sets_ba, moisture_zonal],
			PGGPUContext.pack_push_constants([
				coarse.x, coarse.y, it, accumulate_from, dt, target_humidity, evaporation_scale, temperature_offset
			]), coarse_groups)
		batch.barrier()
	batch.end()
	_mark("vents + humidité (%d itérations)" % iterations)
	var final_state := "climate_coarse_state_b" if iterations % 2 == 1 else "climate_coarse_state_a"

	# === 5. TEMPÉRATURE FINE ===
	var temp_zonal := ctx.rd.uniform_set_create(zonal_uniform, ctx.gpu.shaders["temperature"], 1)
	var temp_palette_data: PackedByteArray = PGPlanetData.build_temperature_palette(atmosphere_type)
	var temp_palette := ctx.rd.storage_buffer_create(temp_palette_data.size(), temp_palette_data)
	var temp_palette_set := ctx.rd.uniform_set_create([PGGPUContext.storage_buffer_uniform(0, temp_palette)], ctx.gpu.shaders["temperature"], 2)
	var temp_extra := ctx.rd.uniform_set_create([
		PGGPUContext.image_uniform(0, ctx.gpu.textures[final_state]),
		PGGPUContext.image_uniform(1, ctx.gpu.textures["climate_physics"]),
		PGGPUContext.image_uniform(2, ctx.gpu.textures["climate_coarse_wind"]),
	], ctx.gpu.shaders["temperature"], 3)
	ctx.gpu.dispatch("temperature", [ctx.gpu.uniform_sets["temperature_textures"], temp_zonal, temp_palette_set, temp_extra],
		PGGPUContext.pack_push_constants([
			seed_val, w, h, coarse.x, coarse.y, atmosphere_type, sea_level, radius_km,
			temperature_offset, _ClimateModel.HEAT_CAPACITY_LAND, _ClimateModel.HEAT_CAPACITY_OCEAN, TEMPERATURE_ANOMALY_C,
		]), groups)

	_mark("température fine")
	# === 6. PRÉCIPITATIONS FINES ===
	var precip_palette_data: PackedByteArray = PGPlanetData.build_precipitation_palette(atmosphere_type)
	var precip_palette := ctx.rd.storage_buffer_create(precip_palette_data.size(), precip_palette_data)
	var precip_palette_set := ctx.rd.uniform_set_create([PGGPUContext.storage_buffer_uniform(0, precip_palette)], ctx.gpu.shaders["precipitation"], 2)
	var precip_extra := ctx.rd.uniform_set_create([
		PGGPUContext.image_uniform(0, ctx.gpu.textures[final_state]),
		PGGPUContext.image_uniform(1, ctx.gpu.textures["climate_coarse_wind"]),
		PGGPUContext.image_uniform(2, ctx.gpu.textures["climate_coarse_geo"]),
		PGGPUContext.image_uniform(3, ctx.gpu.textures["climate_physics"]),
	], ctx.gpu.shaders["precipitation"], 3)
	ctx.gpu.dispatch("precipitation", [ctx.gpu.uniform_sets["precipitation_textures"], RID(), precip_palette_set, precip_extra],
		PGGPUContext.pack_push_constants([
			seed_val, w, h, coarse.x, coarse.y, atmosphere_type, sea_level, radius_km,
			float(MOISTURE_ACCUMULATION_STEPS), PRECIPITATION_VARIATION, PRECIPITATION_MESOSCALE, PRECIPITATION_COAST_GAIN,
		]), groups)

	_mark("précipitations fines")
	for rid in [precip_extra, precip_palette_set, precip_palette, temp_extra, temp_palette_set,
			temp_palette, temp_zonal, sets_ab, sets_ba, moisture_zonal, zonal_ssbo]:
		ctx.gpu.release_rid(rid)
	ctx.gpu.retire_textures(COARSE_TEXTURES)

	# Pas de nuages sur les planètes sans atmosphère. Leur givre terrestre reste
	# calculable dans la carte finale à partir de la température et du relief.
	if airless:
		print("  ⏭️ Nuages ignorés (type=", atmosphere_type, ")")
		print("[Orchestrator] ✅ Phase 3 : Atmosphère & Climat terminée")
		return

	var cloud_coverage = float(params.get("cloud_coverage", 0.5))
	var cloud_density = float(params.get("cloud_density", 0.8))
	var cylinder_radius = float(w) / (2.0 * PI)
	# Échelle des nuages fixée par la taille physique (largeur logique au rayon
	# donné), pas par la grille de calcul : la grille grossière du pipeline
	# tuilé (L8) garde ainsi les mêmes structures que la grille 1 km².
	var logical_width := float(PGPlanetGridContract.logical_dimensions(radius_km).x)
	_dispatch_clouds(w, h, groups.x, groups.y, seed_val, cloud_coverage, cloud_density, cylinder_radius, atmosphere_type, logical_width)
	_mark("nuages")

	# NOTE: la banquise (ice_caps) est calculée après la phase eau. La neige et
	# le givre terrestres sont ajoutés séparément dans final_map.glsl.
	print("[Orchestrator] ✅ Phase 3 : Atmosphère & Climat terminée")


static func _ClimateModel_reference_radius_m() -> float:
	# Même rayon de référence que PGC_ATMOSPHERE_REFERENCE_RADIUS_KM.
	return 6371.0e3


func _moisture_uniforms(state_in: String, state_out: String) -> Array[RDUniform]:
	return [
		PGGPUContext.image_uniform(0, ctx.gpu.textures["climate_coarse_geo"]),
		PGGPUContext.image_uniform(1, ctx.gpu.textures["climate_coarse_wind"]),
		PGGPUContext.image_uniform(2, ctx.gpu.textures[state_in]),
		PGGPUContext.image_uniform(3, ctx.gpu.textures[state_out]),
	]


## Charge les shaders propres à la phase et crée ses textures.
func _prepare(coarse: Vector2i, fine: Vector2i) -> bool:
	for shader_name in ["climate_coarse_init", "climate_wind", "climate_moisture"]:
		if not ctx.gpu.load_compute_shader(SHADER_DIR + shader_name + ".glsl", shader_name):
			return false
	for shader_name in ["temperature", "precipitation"]:
		if not ctx.gpu.shaders.has(shader_name) or not ctx.gpu.shaders[shader_name].is_valid():
			return false
	for set_name in ["temperature_textures", "precipitation_textures"]:
		if not ctx.gpu.uniform_sets.has(set_name) or not ctx.gpu.uniform_sets[set_name].is_valid():
			return false
	for tex_name in COARSE_TEXTURES:
		_ensure_rgba32f(tex_name, coarse)
	_ensure_rgba32f("climate_physics", fine)
	return ctx.gpu.textures.has("climate_physics")


func _ensure_rgba32f(tex_name: String, size: Vector2i) -> void:
	if ctx.gpu.textures.has(tex_name) and ctx.gpu.textures[tex_name].is_valid():
		var existing: RDTextureFormat = ctx.rd.texture_get_format(ctx.gpu.textures[tex_name])
		if existing.width == size.x and existing.height == size.y:
			return
		ctx.gpu.retire_textures([tex_name] as Array[String])
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	var data := PackedByteArray()
	data.resize(size.x * size.y * 16)
	var rid := ctx.rd.texture_create(format, RDTextureView.new(), [data])
	if rid.is_valid():
		ctx.gpu.textures[tex_name] = rid


## Dispatch le shader de nuages
func _dispatch_clouds(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cloud_coverage: float, cloud_density: float, cylinder_radius: float, atmosphere_type: int, logical_width: float = 0.0) -> void:
	if not ctx.gpu.shaders.has("clouds") or not ctx.gpu.shaders["clouds"].is_valid():
		push_warning("[Orchestrator] ⚠️ clouds shader non disponible")
		return
	if not ctx.gpu.uniform_sets.has("clouds_textures") or not ctx.gpu.uniform_sets["clouds_textures"].is_valid():
		push_warning("[Orchestrator] ⚠️ clouds uniform set non disponible")
		return
	
	print("  • Nuages (coverage: ", cloud_coverage, ", density: ", cloud_density, ")")
	
	# Structure UBO (std140, 32 bytes):
	# uint seed, width, height (12 bytes)
	# float cloud_coverage, cylinder_radius (8 bytes)
	# uint atmosphere_type (4 bytes)
	# float cloud_density (4 bytes)
	# float logical_width (4 bytes) : largeur logique 1 km² au rayon réel
	
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, cloud_coverage)
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_u32(20, atmosphere_type)
	buffer_bytes.encode_float(24, cloud_density)
	buffer_bytes.encode_float(28, logical_width)
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create clouds param buffer")
		return
	
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["clouds"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create clouds param set")
		ctx.gpu.release_rid(param_buffer)
		return
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["clouds"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["clouds_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
