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


## Génère les cartes climatiques : température, précipitation et nuages.
##
## Cette phase exécute :
## 1. Température : basée sur latitude, altitude, bruit fBm
## 2. Précipitation : basée sur 3 types de bruit + influence latitude
## 3. Nuages : simulation fluide (init, advection x N, render)
## La neige terrestre est rendue depuis ces champs ; la banquise est calculée
## après l'hydrologie afin de rester limitée aux surfaces liquides.
##
## Écrit dans ClimateTexture (RGBA32F) :
## - R = temperature (°C)
## - G = humidity/precipitation (0-1)
## - B = wind_x
## - A = wind_y
##
## Écrit aussi dans les textures colorées (RGBA8) pour export direct.
##
## @param params: Dictionnaire contenant seed, avg_temperature, avg_precipitation, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🌡️ Phase 3 : Atmosphère & Climat")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	
	var seed_val = int(params.get("seed", 12345))
	var avg_temperature = float(params.get("avg_temperature", 15.0))
	var avg_precipitation = float(params.get("global_humidity", 0.5))
	var sea_level = float(params.get("sea_level", 0.0))
	var atmosphere_type = int(params.get("planet_type", 0))
	var cylinder_radius = float(w) / (2.0 * PI)
	
	# === PASSE 1 : TEMPÉRATURE ===
	_dispatch_temperature(w, h, groups_x, groups_y, seed_val, avg_temperature, sea_level, cylinder_radius, atmosphere_type)
	
	# === PASSE 2 : PRÉCIPITATION ===
	_dispatch_precipitation(w, h, groups_x, groups_y, seed_val, avg_precipitation, cylinder_radius, atmosphere_type, sea_level)
	
	# Pas de nuages sur les planètes sans atmosphère. Leur givre terrestre reste
	# calculable dans la carte finale à partir de la température et du relief.
	if atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]:
		print("  ⏭️ Nuages ignorés (type=", atmosphere_type, ")")
		print("[Orchestrator] ✅ Phase 3 : Atmosphère & Climat terminée")
		return
	
	# === PASSE 3 : NUAGES ===
	var cloud_coverage = float(params.get("cloud_coverage", 0.5))
	var cloud_density = float(params.get("cloud_density", 0.8))
	_dispatch_clouds(w, h, groups_x, groups_y, seed_val, cloud_coverage, cloud_density, cylinder_radius, atmosphere_type)

	# NOTE: la banquise (ice_caps) est calculée après la phase eau. La neige et
	# le givre terrestres sont ajoutés séparément dans final_map.glsl.
	
	print("[Orchestrator] ✅ Phase 3 : Atmosphère & Climat terminée")


## Dispatch le shader de température
func _dispatch_temperature(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, avg_temperature: float, sea_level: float, cylinder_radius: float, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("temperature") or not ctx.gpu.shaders["temperature"].is_valid():
		push_warning("[Orchestrator] ⚠️ temperature shader non disponible")
		return
	if not ctx.gpu.uniform_sets.has("temperature_textures") or not ctx.gpu.uniform_sets["temperature_textures"].is_valid():
		push_warning("[Orchestrator] ⚠️ temperature uniform set non disponible")
		return
	
	print("  • Température (avg: ", avg_temperature, "°C)")
	
	# Structure UBO (std140, 32 bytes):
	# uint seed, width, height (12 bytes)
	# float avg_temperature, sea_level, cylinder_radius (12 bytes)
	# uint atmosphere_type (4 bytes)
	# padding (4 bytes)
	
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, avg_temperature)
	buffer_bytes.encode_float(16, sea_level)
	buffer_bytes.encode_float(20, cylinder_radius)
	buffer_bytes.encode_u32(24, atmosphere_type)
	buffer_bytes.encode_u32(28, 0)  # padding
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create temperature param buffer")
		return
	
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["temperature"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create temperature param set")
		ctx.gpu.release_rid(param_buffer)
		return
	
	# === SET 2 : PALETTE DE COULEURS DYNAMIQUE (SSBO) ===
	var palette_data: PackedByteArray = PGPlanetData.build_temperature_palette(atmosphere_type)
	var palette_ssbo: RID = ctx.rd.storage_buffer_create(palette_data.size(), palette_data)
	if not palette_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create temperature palette SSBO")
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(param_buffer)
		return
	
	var palette_uniform := RDUniform.new()
	palette_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	palette_uniform.binding = 0
	palette_uniform.add_id(palette_ssbo)
	
	var palette_set: RID = ctx.rd.uniform_set_create([palette_uniform], ctx.gpu.shaders["temperature"], 2)
	if not palette_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create temperature palette uniform set")
		ctx.gpu.release_rid(palette_ssbo)
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(param_buffer)
		return
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["temperature"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["temperature_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, palette_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(palette_set)
	ctx.gpu.release_rid(palette_ssbo)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)


## Dispatch le shader de précipitation
func _dispatch_precipitation(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, avg_precipitation: float, cylinder_radius: float, atmosphere_type: int, sea_level: float = 0.0) -> void:
	if not ctx.gpu.shaders.has("precipitation") or not ctx.gpu.shaders["precipitation"].is_valid():
		push_warning("[Orchestrator] ⚠️ precipitation shader non disponible")
		return
	if not ctx.gpu.uniform_sets.has("precipitation_textures") or not ctx.gpu.uniform_sets["precipitation_textures"].is_valid():
		push_warning("[Orchestrator] ⚠️ precipitation uniform set non disponible")
		return
	
	print("  • Précipitation (avg: ", avg_precipitation, ")")
	
	# Structure UBO (std140, 32 bytes):
	# uint seed, width, height (12 bytes)
	# float avg_precipitation, cylinder_radius (8 bytes)
	# uint atmosphere_type (4 bytes)
	# float sea_level (4 bytes)
	# padding (4 bytes)
	
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, avg_precipitation)
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_u32(20, atmosphere_type)
	buffer_bytes.encode_float(24, sea_level)  # sea_level pour effet orographique
	buffer_bytes.encode_u32(28, 0)  # padding
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create precipitation param buffer")
		return
	
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["precipitation"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create precipitation param set")
		ctx.gpu.release_rid(param_buffer)
		return
	
	# === SET 2 : PALETTE DE COULEURS DYNAMIQUE (SSBO) ===
	var palette_data: PackedByteArray = PGPlanetData.build_precipitation_palette(atmosphere_type)
	var palette_ssbo: RID = ctx.rd.storage_buffer_create(palette_data.size(), palette_data)
	if not palette_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create precipitation palette SSBO")
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(param_buffer)
		return
	
	var palette_uniform := RDUniform.new()
	palette_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	palette_uniform.binding = 0
	palette_uniform.add_id(palette_ssbo)
	
	var palette_set: RID = ctx.rd.uniform_set_create([palette_uniform], ctx.gpu.shaders["precipitation"], 2)
	if not palette_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create precipitation palette uniform set")
		ctx.gpu.release_rid(palette_ssbo)
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(param_buffer)
		return
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["precipitation"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["precipitation_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, palette_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(palette_set)
	ctx.gpu.release_rid(palette_ssbo)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)


## Dispatch le shader de nuages
func _dispatch_clouds(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cloud_coverage: float, cloud_density: float, cylinder_radius: float, atmosphere_type: int) -> void:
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
	# padding (4 bytes)
	
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, cloud_coverage)
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_u32(20, atmosphere_type)
	buffer_bytes.encode_float(24, cloud_density)
	buffer_bytes.encode_u32(28, 0)  # padding
	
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
