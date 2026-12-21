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
	# Classification puis lissage dans une seule compute list : une barrière
	# sépare chaque passe, qui lit le résultat de la précédente.
	var batch := ctx.gpu.begin_compute()
	_queue_biome_classify(
		batch, w, h, groups_x, groups_y, seed_val, atmosphere_type, sea_level,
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
			batch.barrier()
			_queue_biome_smooth(batch, w, h, groups_x, groups_y, seed_val, pass_idx, border_noise, biomes_ssbo,
				float(params.get("global_cell_area_km2", 1.0)))
	else:
		push_warning("[Orchestrator] ⚠️ biome_smooth shader not ready, skipping smoothing")
	batch.end()
	
	# Nettoyer le SSBO
	ctx.gpu.release_rid(biomes_ssbo)
	
	print("[Orchestrator] ✅ Phase 4.1 terminée")


## Ajoute la classification des biomes à `batch`.
## Bloc push_constant de biome_classify (48 octets) : width, height,
## atmosphere_type, seed, sea_level, cylinder_radius, flux_humidity_boost,
## river_affluent_threshold, radius_km, river_riviere_threshold,
## river_fleuve_threshold, padding.
func _queue_biome_classify(batch: PGGPUContext.PGComputeBatch, w: int, h: int, groups_x: int, groups_y: int,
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
	
	# Binding 6 : climate_physics (lot L10 : P en mm/an, amplitude saisonnière).
	# Repli sur climate si la phase atmosphère n'a pas produit les champs
	# physiques (les contraintes saisonnières ne s'appliquent qu'aux planètes
	# terrestres, qui les ont toujours).
	var physics_tex: RID = ctx.gpu.textures.get("climate_physics", ctx.gpu.textures["climate"])
	var tex_set := ctx.gpu.get_image_set("biome_classify_textures", "biome_classify", {
		0: "geo", 1: "climate", 2: "water_mask", 3: "river_flux",
		4: "biome_id", 5: "biome_colored", 6: physics_tex,
	})
	var ssbo_set := ctx.gpu.get_storage_set("biome_classify_biomes", "biome_classify", biomes_ssbo, 2)
	
	batch.dispatch("biome_classify", [tex_set, RID(), ssbo_set],
		PGGPUContext.pack_push_constants([
			w, h, atmosphere_type, seed_val, sea_level, cylinder_radius,
			flux_humidity_boost, river_affluent_threshold, radius_km,
			river_riviere_threshold, river_fleuve_threshold, 0.0,
		]), Vector3i(groups_x, groups_y, 1))


## Ajoute une passe de lissage des biomes (ping-pong) à `batch`.
## Bloc push_constant de biome_smooth (32 octets) : width, height, pass_index,
## seed, border_noise, cell_area_km2, 2 × padding.
func _queue_biome_smooth(batch: PGGPUContext.PGComputeBatch, w: int, h: int, groups_x: int, groups_y: int,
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
	
	# Un set par sens du ping-pong : bindings 0/1 = entrées, 2/3 = sorties,
	# 4 = water_mask.
	var tex_set := ctx.gpu.get_image_set("biome_smooth_textures_%d" % (pass_index % 2),
		"biome_smooth", {
			0: src_id_tex, 1: src_color_tex, 2: dst_id_tex, 3: dst_color_tex,
			4: "water_mask",
		})
	var ssbo_set := ctx.gpu.get_storage_set("biome_smooth_biomes", "biome_smooth", biomes_ssbo, 2)
	
	batch.dispatch("biome_smooth", [tex_set, RID(), ssbo_set],
		PGGPUContext.pack_push_constants([
			w, h, pass_index, seed_val, border_noise, cell_area_km2, 0.0, 0.0,
		]), Vector3i(groups_x, groups_y, 1))
