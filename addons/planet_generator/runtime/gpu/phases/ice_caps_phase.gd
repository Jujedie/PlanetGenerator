extends RefCounted
## Phase « BANQUISE » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Phase banquise - exécutée APRÈS l'eau afin de rester strictement maritime
func run(params: Dictionary, w: int, h: int) -> void:
	var atmosphere_type = int(params.get("planet_type", 0))

	# Ces types ne génèrent aucune surface liquide. Leur éventuel givre
	# terrestre est rendu directement dans la carte finale.
	if atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]:
		print("[Orchestrator] ⏭️ Phase 3.5 : pas de banquise sans surface liquide")
		return

	print("[Orchestrator] 🧊 Phase 3.5 : Banquise")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	var seed_val = int(params.get("seed", 12345))
	var ice_probability = float(params.get("ice_probability", 0.9))
	var sea_level = float(params.get("sea_level", 0.0))
	# Le shader travaille en kilomètres : il lui faut le rayon réel.
	var planet_radius_km = maxf(float(params.get("planet_radius", 150.0)), 1.0)
	
	_dispatch_ice_caps(w, h, groups_x, groups_y, seed_val, ice_probability, atmosphere_type, sea_level, planet_radius_km)
	
	print("[Orchestrator] ✅ Phase 3.5 : Banquise terminée")


## Dispatch le shader de banquise
func _dispatch_ice_caps(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, ice_probability: float, atmosphere_type: int, sea_level: float, planet_radius_km: float) -> void:
	if not ctx.gpu.shaders.has("ice_caps") or not ctx.gpu.shaders["ice_caps"].is_valid():
		push_warning("[Orchestrator] ⚠️ ice_caps shader non disponible")
		return
	
	# Création lazy de l'uniform set (water_colored doit exister)
	if not ctx.gpu.uniform_sets.has("ice_caps_textures") or not ctx.gpu.uniform_sets["ice_caps_textures"].is_valid():
		if not ctx.gpu.textures.has("water_colored") or not ctx.gpu.textures["water_colored"].is_valid():
			push_error("[Orchestrator] ❌ water_colored texture indisponible pour ice_caps")
			return
		print("  • Création lazy uniform set: ice_caps")
		var uniforms_ice = [
			ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]),
			ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["climate"]),
			ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["ice_caps"]),
			ctx.gpu.create_texture_uniform(3, ctx.gpu.textures["water_colored"]),
		]
		ctx.gpu.uniform_sets["ice_caps_textures"] = ctx.rd.uniform_set_create(uniforms_ice, ctx.gpu.shaders["ice_caps"], 0)
		if not ctx.gpu.uniform_sets["ice_caps_textures"].is_valid():
			push_error("[Orchestrator] ❌ Failed to create ice_caps textures uniform set")
			return
		print("    ✅ ice_caps textures uniform set créé")
	
	print("  • Banquise (probabilité: ", ice_probability, ")")
	
	# Structure UBO (std140, 32 bytes):
	# uint seed, width, height (12 bytes)
	# float ice_probability (4 bytes)
	# uint atmosphere_type (4 bytes)
	# float sea_level (4 bytes)
	# float planet_radius_km (4 bytes)
	# padding (4 bytes)
	
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, ice_probability)
	buffer_bytes.encode_u32(16, atmosphere_type)
	buffer_bytes.encode_float(20, sea_level)
	buffer_bytes.encode_float(24, planet_radius_km)
	buffer_bytes.encode_u32(28, 0)  # padding
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create ice_caps param buffer")
		return
	
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["ice_caps"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create ice_caps param set")
		ctx.gpu.release_rid(param_buffer)
		return
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["ice_caps"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["ice_caps_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
