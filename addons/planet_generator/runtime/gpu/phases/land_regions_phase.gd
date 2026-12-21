extends RefCounted
## Phase « RÉGIONS ADMINISTRATIVES TERRESTRES » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.
const _AdministrativeCommonPhase := preload("res://addons/planet_generator/runtime/gpu/phases/administrative_common_phase.gd")

var ctx: PGGPUOrchestrator
var _common: _AdministrativeCommonPhase


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context
	_common = _AdministrativeCommonPhase.new(context)


## Génère les régions administratives sur la terre uniquement.
##
## Cette phase remplace conceptuellement RegionMapGenerator.gd (version CPU).
## Utilise un algorithme de croissance Dijkstra-like avec système de coûts :
## - Terrain plat : coût 1
## - Montée (altitude +) : coût 2  
## - Traversée rivière : coût +3
##
## Les régions ne sont générées que sur la terre (water_mask == 0).
##
## @param params: Dictionnaire contenant seed, nb_cases_regions, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🗺️ Phase 4 : Régions Administratives")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	
	var seed_val = int(params.get("seed", 12345))
	var sea_level = float(params.get("sea_level", 0.0))
	
	# Administrative partitions describe solid surface ownership/geometry, not
	# habitability. Airless worlds therefore use the same land partitioning as
	# every other solid planet type.
	# Paramètres de coûts
	var cost_flat = float(params.get("region_cost_flat", 1.0))
	var cost_uphill = float(params.get("region_cost_hill", params.get("region_cost_uphill", 2.0)))
	var cost_river = float(params.get("region_cost_river", 3.0))
	var river_threshold = float(params.get("region_river_threshold", 1.0))
	var budget_variation = float(params.get("region_budget_variation", 0.5))
	var noise_strength = clampf(float(params.get("region_noise_strength", 0.5)), 0.0, 2.0)
	
	# La croissance locale ne saute jamais par-dessus la mer. Le nombre de
	# passes ne définit pas la taille politique : il ne fait qu'assurer la
	# couverture topologique de la projection.
	var max_dim = max(w, h)
	var water_mask_data := ctx._water_mask_for_administration(w, h)
	# Un même prédicat de terre pilote le comptage, les shaders et la
	# normalisation : le masque hydrologique final fait foi. `geo` n'est plus lu
	# ici : build_land_mask ignorait déjà l'altitude, donc ce readback RGBA32F
	# (16 octets/pixel) était entièrement inutile.
	var land_mask_result: Dictionary = PGDepartmentNormalizer.build_surface_mask(
		water_mask_data, w, h, false
	)
	var land_mask: PackedByteArray = PackedByteArray(land_mask_result["mask"])
	var actual_land_cells := int(land_mask_result["active_cells"])
	if ctx._administrative_water_cells < 0:
		ctx._administrative_water_cells = maxi(w * h - actual_land_cells, 0)
	# "nb_cases_regions" contrôle la surface locale visible d'un département.
	# Il ne doit pas être réinterprété comme un nombre global de graines : avec
	# une valeur de 15, une zone doit couvrir environ 15 cases de terre, quelle
	# que soit la surface totale de la texture. Les niveaux région/pays/continent
	# restent, eux, construits plus tard selon l'échelle physique de la planète.
	var hierarchy_targets := PGHierarchyBuilder.compute_physical_targets(
		params, false, actual_land_cells
	)
	var target_department_cells := clampf(
		float(params.get("land_department_target_cells",
			params.get("nb_cases_regions", 50.0))),
		1.0,
		float(maxi(actual_land_cells, 1))
	)
	var target_departments := clampi(int(round(
		float(actual_land_cells) / target_department_cells
	)), 1, maxi(actual_land_cells, 1))
	var target_regions := clampi(
		int(hierarchy_targets["regions"]), 1, target_departments
	)
	var desired_seed_density := clampf(
		float(target_departments) / float(maxi(actual_land_cells, 1)),
		0.000001,
		0.105
	)
	# Valeur conservée dans l'UBO pour compatibilité. Le shader place désormais
	# les minima de hash dans un disque dont l'aire suit directement la cible.
	var seed_probability := 1.0 - pow(
		maxf(1.0 - 9.0 * desired_seed_density, 0.000001), 1.0 / 9.0
	)
	var mean_department_spacing_px := sqrt(target_department_cells)
	var seed_neighborhood_radius := clampi(int(round(
		mean_department_spacing_px / sqrt(PI)
	)), 0, 8)
	var minimum_department_ratio := clampf(
		float(params.get("land_department_min_ratio", 0.45)), 0.10, 0.90
	)
	var maximum_department_ratio := maxf(
		float(params.get("land_department_max_ratio", 1.85)),
		minimum_department_ratio + 0.10
	)
	var requested_iterations = int(params.get("region_iterations", max_dim * 2))
	var region_iterations = clampi(requested_iterations, max_dim, max_dim * 2)

	print("  Seed: ", seed_val, " | Cellules terrestres mesurées: ", actual_land_cells)
	print("  Surface terrestre: ", snappedf(float(hierarchy_targets["surface_km2"]), 1.0),
		" km² | taille département cible: ", snappedf(target_department_cells, 0.1),
		" cases | départements cibles: ", target_departments,
		" | régions cibles: ", target_regions)
	print("  Densité blue-noise cible: ", snappedf(desired_seed_density, 0.0001),
		" | rayon local: ", seed_neighborhood_radius,
		" px | espacement moyen: ", snappedf(mean_department_spacing_px, 0.1), " px")
	print("  Irrégularité organique: ", noise_strength,
		" | plage souple: ", snappedf(minimum_department_ratio * 100.0, 0.1),
		"–", snappedf(maximum_department_ratio * 100.0, 0.1),
		" % | passes topologiques: ", region_iterations)
	
	# Initialiser les textures de région
	ctx.gpu.initialize_region_textures()
	
	# === PASSE 1 : PLACEMENT DES SEEDS ===
	print("  • Placement des seeds de régions...")
	_dispatch_region_seed_placement(
		w, h, groups_x, groups_y, seed_val, seed_probability, sea_level,
		budget_variation, mean_department_spacing_px
	)
	print("  • Pré-calcul des coûts statiques de croissance...")
	_dispatch_region_edge_cost(
		w, h, groups_x, groups_y, seed_val, river_threshold, cost_flat,
		cost_uphill, cost_river, noise_strength, mean_department_spacing_px
	)
	
	# === PASSE 2 : CROISSANCE LOCALE MASQUÉE ===
	var growth_batch_size := clampi(
		int(params.get("administrative_growth_batch_size", PGGPUOrchestrator.ADMIN_GROWTH_BATCH_SIZE)),
		2, 64
	)
	if growth_batch_size % 2 == 1:
		growth_batch_size += 1
	print("  • Croissance organique connexe (max ", region_iterations,
		" passes, batch=", growth_batch_size, ")...")
	# Only two texture layouts exist (ping/pong). Reuse both uniform sets for all
	# passes instead of allocating one RenderingDevice set per iteration.
	var region_growth_sets: Array[RID] = [
		_create_region_growth_texture_set(false),
		_create_region_growth_texture_set(true),
	]
	var convergence := _common._create_growth_convergence_resources(
		"region_growth", groups_x, groups_y
	)
	if convergence.is_empty():
		for growth_uniform_set in region_growth_sets:
			ctx.gpu.release_rid(growth_uniform_set)
		return
	var convergence_set: RID = convergence["set"]
	var convergence_buffer: RID = convergence["buffer"]
	var growth_executed := 0
	var growth_converged := false
	var growth_unassigned := actual_land_cells
	while growth_executed < region_iterations:
		var batch_end := mini(growth_executed + growth_batch_size, region_iterations)
		_dispatch_region_growth_batch(
			w, h, groups_x, groups_y, growth_executed, batch_end, seed_val,
			sea_level, river_threshold, cost_flat, cost_uphill, cost_river,
			noise_strength, mean_department_spacing_px, region_growth_sets,
			convergence_set
		)
		growth_executed = batch_end
		var growth_status := _common._read_growth_batch_status(
			convergence_buffer, int(convergence["group_count"]),
			"land_region_growth_convergence"
		)
		growth_unassigned = int(growth_status["unassigned"])
		if not bool(growth_status["changed"]):
			growth_converged = true
			break
	for growth_uniform_set in region_growth_sets:
		ctx.gpu.release_rid(growth_uniform_set)
	_common._release_growth_convergence_resources(convergence)
	print("    Croissance: ", growth_executed, "/", region_iterations,
		" passes exécutées | convergence=", growth_converged,
		" | non assignées=", growth_unassigned)
	
	# Si nombre impair de passes, copier le résultat vers la texture principale
	if growth_executed % 2 == 1:
		_copy_region_textures(w, h)
	
	# === PASSE 2.5 : NETTOYAGE FINAL (sécurité pour îles isolées) ===
	# Cleanup can be skipped only when growth is both converged AND complete.
	# Seedless isolated components intentionally rely on cleanup's deterministic
	# local-minimum seeds, so any remaining unassigned cell preserves that path.
	# Propagation strictement 4-connexe : aucun saut au-dessus du masque.
	var cleanup_passes := 0 if (
		growth_converged and growth_unassigned == 0
	) else maxi(4, ceili(mean_department_spacing_px))
	var cleanup_unassigned := growth_unassigned
	if cleanup_passes > 0:
		print("  • Nettoyage final (sécurité, ", cleanup_passes, " passes)...")
		var region_cleanup_sets: Array[RID] = [
			_create_region_cleanup_texture_set(false),
			_create_region_cleanup_texture_set(true),
		]
		var cleanup_convergence := _common._create_growth_convergence_resources(
			"region_cleanup", groups_x, groups_y
		)
		var cleanup_convergence_set: RID = cleanup_convergence.get("set", RID())
		_dispatch_region_cleanup_batch(
			w, h, groups_x, groups_y, seed_val, sea_level,
			growth_executed, cleanup_passes, region_cleanup_sets,
			cleanup_convergence_set
		)
		if not cleanup_convergence.is_empty():
			var cleanup_status := _common._read_growth_batch_status(
				cleanup_convergence["buffer"], int(cleanup_convergence["group_count"]),
				"land_region_cleanup_convergence"
			)
			cleanup_unassigned = int(cleanup_status["unassigned"])
		_common._release_growth_convergence_resources(cleanup_convergence)
		for cleanup_uniform_set in region_cleanup_sets:
			ctx.gpu.release_rid(cleanup_uniform_set)
		print("    Couverture après nettoyage : non assignées=", cleanup_unassigned)
	else:
		print("  • Nettoyage final ignoré : croissance déjà convergée")
	
	# Si nombre impair de passes totales, copier le résultat
	if cleanup_passes > 0 and (growth_executed + cleanup_passes) % 2 == 1:
		_copy_region_textures(w, h)
	# Une normalisation topologique absorbe les résidus trop petits dans leur
	# meilleur voisin réel. Elle utilise la même couture X et ne fusionne jamais
	# deux masses terrestres séparées par l'eau.
	var region_readback_start_usec := Time.get_ticks_usec()
	var region_map_data := ctx.gpu.readback_texture_raw("region_map")
	var region_readback_ms := float(Time.get_ticks_usec() - region_readback_start_usec) / 1000.0
	var normalization_start_usec := Time.get_ticks_usec()
	var normalization := PGDepartmentNormalizer.normalize(
		region_map_data, land_mask, w, h, target_department_cells,
		minimum_department_ratio, maximum_department_ratio, false, false,
		cleanup_unassigned == 0
	)
	var normalization_ms := float(Time.get_ticks_usec() - normalization_start_usec) / 1000.0
	var normalized_data: PackedByteArray = region_map_data
	if not normalization.is_empty():
		normalized_data = PackedByteArray(normalization["data"])
		ctx.rd.texture_update(ctx.gpu.textures["region_map"], 0, normalized_data)
		print(
			"  • Normalisation départements : ", normalization["merged_components"],
			" fusion(s), ", normalization["split_fragments"],
			" fragment(s) séparé(s), ", normalization["removed_non_land"],
			" pixel(s) hors terre supprimé(s), ",
			normalization["isolated_undersized"],
			" petite(s) île(s) sans voisin"
		)
		print(
			"    [Administration CPU] fill=", snappedf(float(normalization.get("timing_fill_ms", 0.0)), 0.01), " ms",
			" | components=", snappedf(float(normalization.get("timing_components_ms", 0.0)), 0.01), " ms",
			" | adjacency=", snappedf(float(normalization.get("timing_adjacency_ms", 0.0)), 0.01), " ms",
			" | merge=", snappedf(float(normalization.get("timing_merge_ms", 0.0)), 0.01), " ms",
			" | finalize=", snappedf(float(normalization.get("timing_finalize_ms", 0.0)), 0.01), " ms"
		)
	
	# === PASSE 3 : FINALISATION ET COLORATION ===
	print("  • Finalisation et coloration...")
	_dispatch_region_finalize(w, h, groups_x, groups_y, seed_val, sea_level)
	# The next administrative dispatch uses the same RenderingDevice queue, so it
	# observes finalization in order. Avoid a standalone phase-boundary sync; the
	# next convergence readback remains the real CPU dependency.
	var department_stats: Dictionary = _common._measure_normalized_partition_stats(
		normalization, normalized_data, target_department_cells
	)
	department_stats["region_readback_ms"] = region_readback_ms
	department_stats["normalization_ms"] = normalization_ms
	department_stats["growth_requested_passes"] = region_iterations
	department_stats["growth_executed_passes"] = growth_executed
	department_stats["growth_converged"] = growth_converged
	department_stats["growth_unassigned_cells"] = growth_unassigned
	department_stats["growth_batch_size"] = growth_batch_size
	department_stats["cleanup_executed_passes"] = cleanup_passes
	department_stats["cleanup_unassigned_cells"] = cleanup_unassigned
	department_stats["water_mask_cache_hits"] = ctx._administrative_water_mask_cache_hits
	print(
		"    [Administration timing] readback=", snappedf(region_readback_ms, 0.01),
		" ms | normalization=", snappedf(normalization_ms, 0.01), " ms"
	)
	for key in normalization.keys():
		if key != "data" and key != "partition_sizes":
			department_stats["normalization_" + str(key)] = normalization[key]
	ctx.last_administrative_stats["land_departments"] = department_stats
	_common._print_partition_stats("Départements terrestres", ctx.last_administrative_stats["land_departments"])
	
	print("[Orchestrator] ✅ Phase 4 : Régions terminées")


func _dispatch_region_seed_placement(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, seed_probability: float,
		sea_level: float, budget_variation: float,
		mean_spacing_px: float) -> void:
	if not ctx.gpu.shaders.has("region_seed_placement") or not ctx.gpu.shaders["region_seed_placement"].is_valid():
		push_warning("[Orchestrator] ⚠️ region_seed_placement shader non disponible")
		return
	
	# Créer les uniforms de texture (set 0)
	var tex_uniforms: Array[RDUniform] = []
	
	# water_mask (R8UI) — seul arbitre terre/eau pour l'administration
	var mask_uniform = RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 1
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	
	# region_map (R32UI)
	var map_uniform = RDUniform.new()
	map_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_uniform.binding = 2
	map_uniform.add_id(ctx.gpu.textures["region_map"])
	tex_uniforms.append(map_uniform)
	
	# region_cost (R32F)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(3, ctx.gpu.textures["region_cost"]))
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["region_seed_placement"], 0)
	
	# UBO paramètres (32 bytes, std140)
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(8, seed_val)
	buffer_bytes.encode_float(12, seed_probability)
	buffer_bytes.encode_float(16, sea_level)
	buffer_bytes.encode_float(20, budget_variation)
	buffer_bytes.encode_float(24, mean_spacing_px)
	buffer_bytes.encode_float(28, 0.0)  # padding
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["region_seed_placement"], 1)
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["region_seed_placement"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_region_edge_cost(w: int, h: int, groups_x: int, groups_y: int,
		seed_val: int, river_threshold: float, cost_flat: float,
		cost_uphill: float, cost_river: float, noise_strength: float,
		mean_spacing_px: float) -> void:
	if not ctx.gpu.shaders.has("region_edge_cost") or not ctx.gpu.shaders["region_edge_cost"].is_valid():
		push_warning("[Orchestrator] ⚠️ region_edge_cost shader non disponible")
		return
	var tex_uniforms: Array[RDUniform] = []
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]))
	var mask_uniform := RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 1
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["river_flux"]))
	tex_uniforms.append(ctx.gpu.create_texture_uniform(3, ctx.gpu.textures["administrative_edge_cost"]))
	var tex_set := ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["region_edge_cost"], 0)

	var push := PackedByteArray()
	push.resize(48)
	push.encode_u32(0, w)
	push.encode_u32(4, h)
	push.encode_u32(8, seed_val)
	push.encode_float(12, river_threshold)
	push.encode_float(16, cost_flat)
	push.encode_float(20, cost_uphill)
	push.encode_float(24, cost_river)
	push.encode_float(28, noise_strength)
	push.encode_float(32, mean_spacing_px)

	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["region_edge_cost"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_set_push_constant(compute_list, push, push.size())
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()
	ctx.gpu.release_rid(tex_set)


## Dispatch le shader de croissance des régions (Dijkstra-like)
func _create_region_growth_texture_set(use_swap: bool) -> RID:
	if not ctx.gpu.shaders.has("region_growth") or not ctx.gpu.shaders["region_growth"].is_valid():
		return RID()
	# Textures ping-pong (comme pour les régions océaniques)
	var map_in: RID = ctx.gpu.textures["region_map"] if not use_swap else ctx.gpu.textures["region_map_temp"]
	var map_out: RID = ctx.gpu.textures["region_map_temp"] if not use_swap else ctx.gpu.textures["region_map"]
	var cost_in: RID = ctx.gpu.textures["region_cost"] if not use_swap else ctx.gpu.textures["region_cost_temp"]
	var cost_out: RID = ctx.gpu.textures["region_cost_temp"] if not use_swap else ctx.gpu.textures["region_cost"]
	
	# Static cardinal traversal costs were computed once before growth.
	var tex_uniforms: Array[RDUniform] = []
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["administrative_edge_cost"]))
	
	# region_map_in (binding 3) - lecture
	var map_in_uniform = RDUniform.new()
	map_in_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_in_uniform.binding = 3
	map_in_uniform.add_id(map_in)
	tex_uniforms.append(map_in_uniform)
	
	# region_cost_in (binding 4) - lecture
	tex_uniforms.append(ctx.gpu.create_texture_uniform(4, cost_in))
	
	# region_map_out (binding 5) - écriture
	var map_out_uniform = RDUniform.new()
	map_out_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_out_uniform.binding = 5
	map_out_uniform.add_id(map_out)  # Ping-pong correct pour éviter les race conditions
	tex_uniforms.append(map_out_uniform)
	
	# region_cost_out (binding 6) - écriture
	tex_uniforms.append(ctx.gpu.create_texture_uniform(6, cost_out))
	
	return ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["region_growth"], 0)


func _dispatch_region_growth_batch(w: int, h: int, groups_x: int, groups_y: int,
		pass_begin: int, pass_end: int, seed_val: int, sea_level: float,
		river_threshold: float, cost_flat: float, cost_uphill: float,
		cost_river: float, noise_strength: float, mean_spacing_px: float,
		texture_sets: Array[RID], convergence_set: RID) -> void:
	if not ctx.gpu.shaders.has("region_growth") or not ctx.gpu.shaders["region_growth"].is_valid():
		push_warning("[Orchestrator] ⚠️ region_growth shader non disponible")
		return

	if texture_sets.size() < 2 or not convergence_set.is_valid():
		return

	# One command list for the entire batch removes per-pass driver/list overhead.
	# Explicit barriers retain the exact ping-pong dependency between passes.
	var buffer_bytes := PackedByteArray()
	buffer_bytes.resize(48)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(12, seed_val)  # seed pour le bruit
	buffer_bytes.encode_float(16, sea_level)
	buffer_bytes.encode_float(20, river_threshold)
	buffer_bytes.encode_float(24, cost_flat)
	buffer_bytes.encode_float(28, cost_uphill)
	buffer_bytes.encode_float(32, cost_river)
	buffer_bytes.encode_float(36, noise_strength)  # Force du bruit
	buffer_bytes.encode_float(40, mean_spacing_px)
	buffer_bytes.encode_float(44, 0.0)  # padding
	
	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["region_growth"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, convergence_set, 1)
	for pass_idx in range(pass_begin, pass_end):
		buffer_bytes.encode_u32(8, pass_idx)
		ctx.rd.compute_list_bind_uniform_set(compute_list, texture_sets[pass_idx % 2], 0)
		ctx.rd.compute_list_set_push_constant(compute_list, buffer_bytes, buffer_bytes.size())
		ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
		if pass_idx + 1 < pass_end:
			ctx.rd.compute_list_add_barrier(compute_list)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()


## Copie les textures de région du buffer temp vers le buffer principal
func _copy_region_textures(w: int, h: int) -> void:
	# Copier region_map_temp -> region_map
	ctx._copy_texture(ctx.gpu.textures["region_map_temp"], ctx.gpu.textures["region_map"], w, h)
	# Copier region_cost_temp -> region_cost
	ctx._copy_texture(ctx.gpu.textures["region_cost_temp"], ctx.gpu.textures["region_cost"], w, h)


## Dispatch le shader de nettoyage final des régions (assigne toute terre restante)
func _create_region_cleanup_texture_set(use_swap: bool) -> RID:
	if not ctx.gpu.shaders.has("region_cleanup") or not ctx.gpu.shaders["region_cleanup"].is_valid():
		return RID()
	# Choisir les textures source/destination selon le ping-pong
	var src_map: RID = ctx.gpu.textures["region_map"] if not use_swap else ctx.gpu.textures["region_map_temp"]
	var dst_map: RID = ctx.gpu.textures["region_map_temp"] if not use_swap else ctx.gpu.textures["region_map"]
	var dst_cost: RID = ctx.gpu.textures["region_cost_temp"] if not use_swap else ctx.gpu.textures["region_cost"]
	
	# Créer les uniforms de texture (set 0)
	var tex_uniforms: Array[RDUniform] = []
	
	# water_mask (R8UI)
	var mask_uniform = RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 0
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	
	# region_map_in (R32UI)
	var map_in_uniform = RDUniform.new()
	map_in_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_in_uniform.binding = 1
	map_in_uniform.add_id(src_map)
	tex_uniforms.append(map_in_uniform)
	
	# region_map_out (R32UI)
	var map_out_uniform = RDUniform.new()
	map_out_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_out_uniform.binding = 2
	map_out_uniform.add_id(dst_map)
	tex_uniforms.append(map_out_uniform)
	
	# region_cost_out (R32F)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(3, dst_cost))
	
	return ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["region_cleanup"], 0)


func _dispatch_region_cleanup_batch(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, sea_level: float,
		growth_passes: int, cleanup_passes: int,
		texture_sets: Array[RID], convergence_set: RID) -> void:
	if not ctx.gpu.shaders.has("region_cleanup") or not ctx.gpu.shaders["region_cleanup"].is_valid():
		push_warning("[Orchestrator] ⚠️ region_cleanup shader non disponible")
		return

	if texture_sets.size() < 2 or cleanup_passes <= 0 or not convergence_set.is_valid():
		return

	# Push constants (16 bytes): avoid per-pass parameter RIDs.
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(16)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(8, seed_val)
	buffer_bytes.encode_float(12, sea_level)
	
	# Dispatch all cleanup passes in one list; barriers preserve the exact
	# pass-by-pass ping-pong visibility of the former implementation.
	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["region_cleanup"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, convergence_set, 1)
	for cleanup_pass in range(cleanup_passes):
		var use_swap := ((growth_passes + cleanup_pass) % 2 == 1)
		ctx.rd.compute_list_bind_uniform_set(
			compute_list, texture_sets[1 if use_swap else 0], 0
		)
		ctx.rd.compute_list_set_push_constant(compute_list, buffer_bytes, buffer_bytes.size())
		ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
		if cleanup_pass + 1 < cleanup_passes:
			ctx.rd.compute_list_add_barrier(compute_list)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()


## Dispatch le shader de finalisation des régions (coloration)
func _dispatch_region_finalize(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, sea_level: float) -> void:
	if not ctx.gpu.shaders.has("region_finalize") or not ctx.gpu.shaders["region_finalize"].is_valid():
		push_warning("[Orchestrator] ⚠️ region_finalize shader non disponible")
		return
	
	# Créer les uniforms de texture (set 0)
	var tex_uniforms: Array[RDUniform] = []
	
	# region_map (binding 0)
	var map_uniform = RDUniform.new()
	map_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	map_uniform.binding = 0
	map_uniform.add_id(ctx.gpu.textures["region_map"])
	tex_uniforms.append(map_uniform)
	
	# water_mask (binding 1)
	var mask_uniform = RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 1
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	
	# region_colored (binding 2)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["region_colored"]))
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["region_finalize"], 0)
	
	# UBO paramètres (32 bytes, std140)
	# Couleur eau legacy : 0x161a1f = RGB(22, 26, 31)
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(8, seed_val)
	buffer_bytes.encode_u32(12, 22)   # water_color_r
	buffer_bytes.encode_u32(16, 26)   # water_color_g
	buffer_bytes.encode_u32(20, 31)   # water_color_b
	buffer_bytes.encode_float(24, sea_level)
	buffer_bytes.encode_float(28, 0.0)  # padding
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["region_finalize"], 1)
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["region_finalize"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)
