extends RefCounted
## Phase « BIOMES » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Génère la carte des biomes basée sur température, humidité et élévation.
##
## Cette phase utilise le diagramme de Whittaker avec tables différentes par
## type de planète (Terran, Toxic, Volcanic, NoAtmo, Dead, Sterile).
## 
## Données d'entrée:
## - geo_texture : élévation, water_height
## - climate_texture : température, humidité
## - water_mask : type d'eau (0=terre, 1=salée, 2=douce)
## - river_flux : intensité du flux (pour boost humidité zones humides)
##
## Exclut explicitement : rivières, calottes glaciaires
##
## @param params: Dictionnaire contenant seed, planet_type, sea_level, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🌿 Phase 4.1 : Classification des Biomes")
	
	# Vérifier que les shaders sont disponibles
	if not ctx.gpu.shaders.has("biome_classify") or not ctx.gpu.shaders["biome_classify"].is_valid():
		push_warning("[Orchestrator] ⚠️ biome_classify shader not ready, skipping biome phase")
		return
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	
	var seed_val = int(params.get("seed", 12345))
	var sea_level = float(params.get("sea_level", 0.0))
	var atmosphere_type = int(params.get("planet_type", 0))
	var cylinder_radius = float(w) / (2.0 * PI)
	# Le biome décrit le climat de fond. Le réseau fluvial possède sa propre
	# couche river_biome_id et ne doit jamais reclassifier le sol sous son tracé.
	var flux_humidity_boost = 0.0
	var river_affluent_threshold = float(params.get("river_affluent_threshold", 1.0e20))
	
	print("  Seed: ", seed_val, " | Type planète: ", atmosphere_type)
	print("  Sea level: ", sea_level, " | Cylinder radius: ", cylinder_radius)
	
	# Initialiser les textures de biome
	ctx.gpu.initialize_biome_textures()
	
	# Construire le SSBO des biomes depuis enum.gd (filtrés par type de planète)
	var biomes_buffer_data = PGPlanetData.build_biomes_gpu_buffer(atmosphere_type)
	var biomes_ssbo = ctx.rd.storage_buffer_create(biomes_buffer_data.size(), biomes_buffer_data)
	
	if not biomes_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create biomes SSBO")
		return
	
	print("  ✅ SSBO biomes créé: ", PGPlanetData.get_biome_gpu_count(atmosphere_type), " biomes (type=", atmosphere_type, ")")
	
	# === PASSE 1 : CLASSIFICATION INITIALE ===
	print("  • Classification des biomes...")
	_dispatch_biome_classify(
		w, h, groups_x, groups_y, seed_val, atmosphere_type, sea_level,
		cylinder_radius, flux_humidity_boost, river_affluent_threshold, biomes_ssbo,
		float(params.get("planet_radius", float(w) / 5.0133)),
		minf(float(params.get("river_riviere_threshold", 1.0e20)), 1.0e20),
		minf(float(params.get("river_fleuve_threshold", 1.0e20)), 1.0e20)
	)
	
	# === PASSES 2-3 : LISSAGE (2 passes ping-pong) ===
	if ctx.gpu.shaders.has("biome_smooth") and ctx.gpu.shaders["biome_smooth"].is_valid():
		print("  • Lissage des biomes (2 passes)...")
		var border_noise = 0.3  # Force du bruit aux frontières
		
		for pass_idx in range(2):
			_dispatch_biome_smooth(w, h, groups_x, groups_y, seed_val, pass_idx, border_noise, biomes_ssbo,
				float(params.get("global_cell_area_km2", 1.0)))
	else:
		push_warning("[Orchestrator] ⚠️ biome_smooth shader not ready, skipping smoothing")
	
	# Nettoyer le SSBO
	ctx.gpu.release_rid(biomes_ssbo)
	
	print("[Orchestrator] ✅ Phase 4.1 terminée")


## Dispatch le shader de classification des biomes
func _dispatch_biome_classify(w: int, h: int, groups_x: int, groups_y: int, 
		seed_val: int, atmosphere_type: int, sea_level: float, 
		cylinder_radius: float, flux_humidity_boost: float,
		river_affluent_threshold: float, biomes_ssbo: RID, radius_km: float = 150.0,
		river_riviere_threshold: float = 1.0e20, river_fleuve_threshold: float = 1.0e20) -> void:
	
	# Vérifier les textures nécessaires
	var required_textures = ["geo", "climate", "water_mask", "river_flux", "biome_id", "biome_colored"]
	for tex_id in required_textures:
		if not ctx.gpu.textures.has(tex_id) or not ctx.gpu.textures[tex_id].is_valid():
			push_error("[Orchestrator] ❌ Missing texture for biome_classify: ", tex_id)
			return
	
	# === SET 0 : TEXTURES ===
	var tex_uniforms: Array[RDUniform] = []
	
	# Binding 0: geo_texture (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]))
	# Binding 1: climate_texture (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["climate"]))
	# Binding 2: water_mask (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["water_mask"]))
	# Binding 3: river_flux (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(3, ctx.gpu.textures["river_flux"]))
	# Binding 4: biome_id (writeonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(4, ctx.gpu.textures["biome_id"]))
	# Binding 5: biome_colored (writeonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(5, ctx.gpu.textures["biome_colored"]))
	# Binding 6: climate_physics (lot L10 : P en mm/an, amplitude saisonnière).
	# Repli sur climate si la phase atmosphère n'a pas produit les champs
	# physiques (les contraintes saisonnières ne s'appliquent qu'aux planètes
	# terrestres, qui les ont toujours).
	var physics_tex: RID = ctx.gpu.textures.get("climate_physics", ctx.gpu.textures["climate"])
	tex_uniforms.append(ctx.gpu.create_texture_uniform(6, physics_tex))
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["biome_classify"], 0)
	
	# === SET 1 : PARAMÈTRES UBO (48 bytes aligné std140) ===
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(48)
	buffer_bytes.encode_float(32, radius_km)           # rayon physique (km)
	buffer_bytes.encode_float(36, river_riviere_threshold)
	buffer_bytes.encode_float(40, river_fleuve_threshold)
	buffer_bytes.encode_u32(0, w)                       # width
	buffer_bytes.encode_u32(4, h)                       # height
	buffer_bytes.encode_u32(8, atmosphere_type)        # atmosphere_type
	buffer_bytes.encode_u32(12, seed_val)              # seed
	buffer_bytes.encode_float(16, sea_level)           # sea_level
	buffer_bytes.encode_float(20, cylinder_radius)     # cylinder_radius
	buffer_bytes.encode_float(24, flux_humidity_boost) # flux_humidity_boost
	buffer_bytes.encode_float(28, river_affluent_threshold)
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["biome_classify"], 1)
	
	# === SET 2 : SSBO BIOMES ===
	var ssbo_uniform = RDUniform.new()
	ssbo_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	ssbo_uniform.binding = 0
	ssbo_uniform.add_id(biomes_ssbo)
	var ssbo_set = ctx.rd.uniform_set_create([ssbo_uniform], ctx.gpu.shaders["biome_classify"], 2)
	
	# === DISPATCH ===
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["biome_classify"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, ssbo_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	# Cleanup
	ctx.gpu.release_rid(ssbo_set)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


## Dispatch le shader de lissage des biomes (ping-pong)
func _dispatch_biome_smooth(w: int, h: int, groups_x: int, groups_y: int,
		seed_val: int, pass_index: int, border_noise: float, biomes_ssbo: RID,
		cell_area_km2: float = 1.0) -> void:
	
	# Déterminer les textures source/destination selon le pass
	var src_id_tex: String
	var src_color_tex: String
	var dst_id_tex: String
	var dst_color_tex: String
	
	if pass_index % 2 == 0:
		# Pass pair: biome_id -> biome_id_temp, biome_colored -> biome_colored_temp
		src_id_tex = "biome_id"
		src_color_tex = "biome_colored"
		dst_id_tex = "biome_id_temp"
		dst_color_tex = "biome_colored_temp"
	else:
		# Pass impair: biome_id_temp -> biome_id, biome_colored_temp -> biome_colored
		src_id_tex = "biome_id_temp"
		src_color_tex = "biome_colored_temp"
		dst_id_tex = "biome_id"
		dst_color_tex = "biome_colored"
	
	# Vérifier les textures
	for tex_id in [src_id_tex, src_color_tex, dst_id_tex, dst_color_tex, "water_mask"]:
		if not ctx.gpu.textures.has(tex_id) or not ctx.gpu.textures[tex_id].is_valid():
			push_error("[Orchestrator] ❌ Missing texture for biome_smooth: ", tex_id)
			return
	
	# === SET 0 : TEXTURES ===
	var tex_uniforms: Array[RDUniform] = []
	
	# Binding 0: biome_id_in (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures[src_id_tex]))
	# Binding 1: biome_colored_in (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(1, ctx.gpu.textures[src_color_tex]))
	# Binding 2: biome_id_out (writeonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures[dst_id_tex]))
	# Binding 3: biome_colored_out (writeonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(3, ctx.gpu.textures[dst_color_tex]))
	# Binding 4: water_mask (readonly)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(4, ctx.gpu.textures["water_mask"]))
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["biome_smooth"], 0)
	
	# === SET 1 : PARAMÈTRES UBO (32 bytes aligné std140) ===
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)                   # width
	buffer_bytes.encode_u32(4, h)                   # height
	buffer_bytes.encode_u32(8, pass_index)         # pass_index
	buffer_bytes.encode_u32(12, seed_val)          # seed
	buffer_bytes.encode_float(16, border_noise)    # border_noise
	buffer_bytes.encode_float(20, cell_area_km2)   # aire d'une cellule (km²)
	buffer_bytes.encode_float(24, 0.0)             # padding2
	buffer_bytes.encode_float(28, 0.0)             # padding3
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["biome_smooth"], 1)
	
	# === SET 2 : SSBO BIOMES ===
	var ssbo_uniform = RDUniform.new()
	ssbo_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	ssbo_uniform.binding = 0
	ssbo_uniform.add_id(biomes_ssbo)
	var ssbo_set = ctx.rd.uniform_set_create([ssbo_uniform], ctx.gpu.shaders["biome_smooth"], 2)
	
	# === DISPATCH ===
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["biome_smooth"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, ssbo_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	# Cleanup
	ctx.gpu.release_rid(ssbo_set)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)
