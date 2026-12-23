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


## Générations de concurrence entre biomes voisins (nombre pair : la dernière
## écrit dans `biome_id`). Au-delà de huit, les territoires ne bougent presque
## plus.
const COMPETITION_PASSES := 4


## Répartit les biomes comme une sélection naturelle, en deux temps :
##
## 1. `biome_classify` calcule l'habitat de chaque cellule (climat corrigé par
##    le relief, l'exposition, le rivage et les berges) et y place le biome le
##    plus apte (niches du diagramme de Whittaker, contraintes de Köppen) ;
## 2. `biome_compete` laisse les biomes voisins se disputer chaque cellule.
##
## Entrées : geo, climate, climate_physics, water_mask, river_flux.
## Sorties : biome_id, biome_colored. Rivières et calottes glaciaires restent
## des couches séparées.
##
## @param params: Dictionnaire contenant seed, planet_type, sea_level, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🌿 Phase 4.1 : Répartition des Biomes")
	
	for shader_name in ["biome_classify", "biome_compete"]:
		if not ctx.gpu.shaders.has(shader_name) or not ctx.gpu.shaders[shader_name].is_valid():
			push_warning("[Orchestrator] ⚠️ %s shader not ready, skipping biome phase" % shader_name)
			return
	
	var atmosphere_type := int(params.get("planet_type", 0))
	var radius_km := float(params.get("planet_radius", float(w) / 5.0133))
	var fleuve_threshold := minf(float(params.get("river_fleuve_threshold", 1.0e20)), 1.0e20)
	var groups := Vector3i(ceili(float(w) / 16.0), ceili(float(h) / 16.0), 1)
	
	# Initialiser les textures de biome
	ctx.gpu.initialize_biome_textures()
	for tex_id in ["geo", "climate", "water_mask", "river_flux", "biome_id", "biome_id_temp",
			"biome_colored", "biome_habitat"]:
		if not ctx.gpu.textures.has(tex_id) or not ctx.gpu.textures[tex_id].is_valid():
			push_error("[Orchestrator] ❌ Missing texture for biomes: ", tex_id)
			return
	
	# Construire le SSBO des biomes (filtrés par type de planète)
	var biomes_buffer_data := PGPlanetData.build_biomes_gpu_buffer(atmosphere_type)
	var biomes_ssbo: RID = ctx.rd.storage_buffer_create(biomes_buffer_data.size(), biomes_buffer_data)
	if not biomes_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create biomes SSBO")
		return
	
	# Repli sur climate si la phase atmosphère n'a pas produit les champs
	# physiques (les contraintes saisonnières ne s'appliquent qu'aux planètes
	# terrestres, qui les ont toujours).
	var physics_tex: RID = ctx.gpu.textures.get("climate_physics", ctx.gpu.textures["climate"])
	
	# Toutes les passes dans une seule compute list : une barrière les sépare,
	# chacune lit le résultat de la précédente.
	var batch := ctx.gpu.begin_compute()
	var habitat_set := ctx.gpu.get_image_set("biome_classify_textures", "biome_classify", {
		0: "geo", 1: "climate", 2: "water_mask", 3: "river_flux",
		4: "biome_id", 5: "biome_habitat", 6: physics_tex,
	})
	batch.dispatch("biome_classify",
		[habitat_set, RID(), ctx.gpu.get_storage_set("biome_classify_biomes", "biome_classify", biomes_ssbo, 2)],
		PGGPUContext.pack_push_constants([
			w, h, atmosphere_type, int(params.get("seed", 12345)),
			float(params.get("sea_level", 0.0)), radius_km, fleuve_threshold, 0.0,
		]), groups)
	
	var compete_biomes := ctx.gpu.get_storage_set("biome_compete_biomes", "biome_compete", biomes_ssbo, 2)
	for pass_index in range(COMPETITION_PASSES):
		var forward := pass_index % 2 == 0
		batch.barrier()
		batch.dispatch("biome_compete", [
			ctx.gpu.get_image_set("biome_compete_textures_%d" % (pass_index % 2), "biome_compete", {
				0: "biome_id" if forward else "biome_id_temp",
				1: "biome_id_temp" if forward else "biome_id",
				2: "biome_habitat", 3: "biome_colored", 4: "water_mask", 5: "geo", 6: physics_tex,
			}), RID(), compete_biomes],
			PGGPUContext.pack_push_constants([
				w, h, atmosphere_type, 1 if pass_index == COMPETITION_PASSES - 1 else 0,
				radius_km, 0.0, 0.0, 0.0,
			]), groups)
	batch.end()
	
	# Nettoyer le SSBO
	ctx.gpu.release_rid(biomes_ssbo)
	print("[Orchestrator] ✅ Phase 4.1 terminée (%d biomes possibles)" % PGPlanetData.get_biome_gpu_count(atmosphere_type))
