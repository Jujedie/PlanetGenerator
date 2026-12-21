extends RefCounted
## Phase « FINAL MAP (COMBINAISON) » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🎨 Phase 6 : Génération Final Map")
	
	# Initialiser les textures de final map
	ctx.gpu.initialize_final_map_textures()
	
	# === ÉTAPE 6.1 : WATER TO COLOR ===
	_run_water_to_color_phase(params, w, h)
	
	# === ÉTAPE 6.2 : FINAL MAP ===
	_run_final_map_shader(params, w, h)
	
	print("[Orchestrator] ✅ Phase 6 terminée")


## Exécute le shader de coloration des eaux
func _run_water_to_color_phase(_params: Dictionary, _w: int, _h: int) -> void:
	# PGHydrologySolver is now the only authoritative component classifier and
	# _dispatch_hydrology_water_color() already materializes water_colored during
	# run_water_phase(). The legacy JFA/counting recolor path was unreachable in
	# successful generations and required a 8-byte-per-pixel water_component
	# texture. Keep this hook for tests/final-map sequencing, but never reclassify.
	if ctx.last_hydrology_stats.is_empty():
		push_warning("[Orchestrator] ⚠️ No authoritative hydrology classification available")
		return
	print("  [Orchestrator] 💧 Classification des eaux conservée (hydrologie exacte)")


## Exécute le shader de génération de la carte finale
func _run_final_map_shader(params: Dictionary, w: int, h: int) -> void:
	if not ctx.rd or not ctx.gpu.pipelines.has("final_map") or not ctx.gpu.pipelines["final_map"].is_valid():
		push_warning("[Orchestrator] ⚠️ final_map pipeline not ready, skipping")
		return
	
	print("  [Orchestrator] 🗺️ Génération carte finale...")
	
	var groups_x = int(ceil(float(w) / 16.0))
	var groups_y = int(ceil(float(h) / 16.0))
	
	var atmosphere_type = int(params.get("planet_type", 0))
	var sea_level = float(params.get("sea_level", 0.0))
	
	# Ne dessiner sur la carte finale que les rivières établies, pas chaque
	# micro-affluent. Les seuils ont déjà été adaptés à la surface de la planète
	# par la phase hydrologique.
	var river_threshold = float(params.get(
		"river_riviere_threshold",
		params.get("river_affluent_threshold", 5.0)
	))
	var major_river_threshold = float(params.get(
		"river_fleuve_threshold",
		river_threshold
	))
	# À l'échelle d'une planète, la totalité du réseau « rivière » ressemble à
	# un champ de petites vagues. Garder les rivières établies les plus fortes
	# et les fleuves conserve l'ancien bleu-vert sans surcharger les continents.
	river_threshold = lerpf(river_threshold, major_river_threshold, 0.35)
	# La carte finale est un rendu physique, pas une carte topographique.
	# Conserver seulement un modelé lumineux discret ; les isolignes vivent dans
	# topology_map.png et topographie_map.png.
	var relief_strength = 0.10
	var water_relief_factor = 0.25
	
	# Calculer min/max élévation pour normalisation (approximatif)
	var min_elevation = -10000.0
	var max_elevation = 10000.0
	
	# Créer le buffer de paramètres (40 bytes pour inclure water_relief_factor + padding)
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(48)  # Alignement std140
	
	buffer_bytes.encode_u32(0, w)                      # width
	buffer_bytes.encode_u32(4, h)                      # height
	buffer_bytes.encode_u32(8, atmosphere_type)       # atmosphere_type
	buffer_bytes.encode_float(12, river_threshold)    # river_threshold
	buffer_bytes.encode_float(16, relief_strength)    # relief_strength
	buffer_bytes.encode_float(20, sea_level)          # sea_level
	buffer_bytes.encode_float(24, min_elevation)      # min_elevation
	buffer_bytes.encode_float(28, max_elevation)      # max_elevation
	buffer_bytes.encode_float(32, water_relief_factor) # water_relief_factor
	# Rayon réel : les pentes du rendu sont calculées en m/m avec la taille
	# physique des cellules (0 = déduit de la grille dans le shader).
	buffer_bytes.encode_float(36, float(params.get("planet_radius", 0.0))) # planet_radius_km
	# Graine du rendu : le bruit fractal des écotones et des sols (final_map)
	# est propre à chaque planète mais reproductible.
	buffer_bytes.encode_u32(40, int(params.get("seed", 0)) & 0xFFFFFFFF) # render_seed
	buffer_bytes.encode_float(44, 0.0)                # padding3
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create final_map param buffer")
		return
	
	# Créer les uniformes pour set 0 (textures)
	var tex_uniforms: Array[RDUniform] = []
	
	# Binding 0: geo_texture (RGBA32F)
	var u_geo = RDUniform.new()
	u_geo.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_geo.binding = 0
	u_geo.add_id(ctx.gpu.textures["geo"])
	tex_uniforms.append(u_geo)
	
	# Binding 1: biome_colored (RGBA8)
	var u_biome = RDUniform.new()
	u_biome.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_biome.binding = 1
	u_biome.add_id(ctx.gpu.textures["biome_colored"])
	tex_uniforms.append(u_biome)
	
	# Binding 2: river_flux (R32F)
	var u_river = RDUniform.new()
	u_river.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_river.binding = 2
	u_river.add_id(ctx.gpu.textures["river_flux"])
	tex_uniforms.append(u_river)
	
	# Binding 3: ice_caps (RGBA8)
	var u_ice = RDUniform.new()
	u_ice.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_ice.binding = 3
	u_ice.add_id(ctx.gpu.textures["ice_caps"])
	tex_uniforms.append(u_ice)
	
	# Binding 4: water_colored (RGBA8) - couleurs des eaux (salée/douce)
	var u_water = RDUniform.new()
	u_water.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_water.binding = 4
	u_water.add_id(ctx.gpu.textures["water_colored"])
	tex_uniforms.append(u_water)
	
	# Binding 5: final_map (RGBA8) output
	var u_final = RDUniform.new()
	u_final.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_final.binding = 5
	u_final.add_id(ctx.gpu.textures["final_map"])
	tex_uniforms.append(u_final)
	
	# Binding 6: biome_id (R32UI) - IDs des biomes pour lookup SSBO végétation
	var u_biome_id = RDUniform.new()
	u_biome_id.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_biome_id.binding = 6
	u_biome_id.add_id(ctx.gpu.textures["biome_id"])
	tex_uniforms.append(u_biome_id)
	
	# Binding 7: river_biome_id (R32UI) - présence/classification des rivières
	var u_river_biome_id = RDUniform.new()
	u_river_biome_id.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_river_biome_id.binding = 7
	u_river_biome_id.add_id(ctx.gpu.textures["river_biome_id"])
	tex_uniforms.append(u_river_biome_id)

	# Binding 8: climate (RGBA32F) - température et humidité continues. La
	# final map les utilise afin d'éviter les aplats séparés par biome.
	var u_climate = RDUniform.new()
	u_climate.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u_climate.binding = 8
	u_climate.add_id(ctx.gpu.textures["climate"])
	tex_uniforms.append(u_climate)
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["final_map"], 0)
	
	# Créer les uniformes pour set 1 (paramètres)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["final_map"], 1)
	
	# Créer le SSBO des biomes avec couleurs végétation pour set 2
	var biomes_veg_data = PGPlanetData.build_biomes_gpu_buffer(atmosphere_type, true)  # is_vegetation = true
	var biomes_veg_ssbo = ctx.rd.storage_buffer_create(biomes_veg_data.size(), biomes_veg_data)
	
	if not biomes_veg_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create vegetation biomes SSBO")
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(tex_set)
		ctx.gpu.release_rid(param_buffer)
		return
	
	var ssbo_uniform = RDUniform.new()
	ssbo_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	ssbo_uniform.binding = 0
	ssbo_uniform.add_id(biomes_veg_ssbo)
	
	var ssbo_set = ctx.rd.uniform_set_create([ssbo_uniform], ctx.gpu.shaders["final_map"], 2)
	
	# Dispatcher
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["final_map"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, ssbo_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()
	
	# Nettoyer
	ctx.gpu.release_rid(ssbo_set)
	ctx.gpu.release_rid(biomes_veg_ssbo)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(tex_set)
	ctx.gpu.release_rid(param_buffer)
	
	print("  [Orchestrator] ✅ Carte finale générée")
