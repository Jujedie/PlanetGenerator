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
	
	# Set 0 : textures. Binding 8 : climat continu (température et humidité),
	# utilisé pour éviter les aplats séparés par biome.
	var tex_set := ctx.gpu.get_image_set("final_map_textures", "final_map", {
		0: "geo", 1: "biome_colored", 2: "river_flux", 3: "ice_caps",
		4: "water_colored", 5: "final_map", 6: "biome_id", 7: "river_biome_id",
		8: "climate",
	})
	
	# Set 2 : SSBO des biomes avec couleurs de végétation. Les paramètres
	# (48 octets, bloc push_constant) n'ont plus de set 1.
	var biomes_veg_data = PGPlanetData.build_biomes_gpu_buffer(atmosphere_type, true)  # is_vegetation = true
	var biomes_veg_ssbo = ctx.rd.storage_buffer_create(biomes_veg_data.size(), biomes_veg_data)
	if not biomes_veg_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create vegetation biomes SSBO")
		return
	var ssbo_set := ctx.gpu.get_storage_set("final_map_biomes", "final_map", biomes_veg_ssbo, 2)
	
	ctx.gpu.dispatch("final_map", [tex_set, RID(), ssbo_set], buffer_bytes,
		Vector3i(groups_x, groups_y, 1))
	
	ctx.gpu.release_rid(biomes_veg_ssbo)
	
	print("  [Orchestrator] ✅ Carte finale générée")
