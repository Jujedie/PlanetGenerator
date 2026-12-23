extends RefCounted
## Phase « RÉGIONS OCÉANIQUES » du pipeline GPU, extraite de PGGPUOrchestrator.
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


## Exécute la phase de génération des régions océaniques (step 4.5)
## @param params: Dictionnaire contenant seed, nb_cases_ocean_regions, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🌊 Phase 4.5 : Régions Océaniques")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	
	var seed_val = int(params.get("seed", 12345))
	var sea_level = float(params.get("sea_level", 0.0))
	
	# Paramètres de coûts pour océans
	var cost_flat = float(params.get("ocean_cost_flat", 1.0))
	var cost_deeper = float(params.get("ocean_cost_deeper", 2.0))
	var noise_strength = clampf(float(params.get("ocean_noise_strength", 0.5)), 0.0, 2.0)
	
	# Même contrat que les départements terrestres : nb_cases_ocean_regions est
	# la TAILLE MOYENNE CIBLE d'un département maritime en pixels, et non un
	# nombre global de régions transformé ensuite selon la surface de la planète.
	var water_mask_data := ctx._water_mask_for_administration(w, h)
	# normalize() treats every non-zero mask value as active, so the classified
	# hydrology bytes (1=salt, 2=fresh) are already the exact maritime mask. This
	# removes another full-map allocation and conversion pass.
	var water_department_mask: PackedByteArray = water_mask_data
	var actual_water_cells := ctx._administrative_water_cells
	if actual_water_cells < 0:
		actual_water_cells = 0
		for water_value in water_mask_data:
			if water_value > 0:
				actual_water_cells += 1
		ctx._administrative_water_cells = actual_water_cells
	if actual_water_cells <= 0:
		print("  • Aucune cellule d'eau : phase maritime ignorée")
		ctx._clear_administrative_water_mask_cache()
		return

	var physical_targets := PGHierarchyBuilder.compute_physical_targets(
		params, true, actual_water_cells
	)
	var target_department_cells := clampf(
		float(params.get("ocean_department_target_cells",
			params.get("nb_cases_ocean_regions", 100.0))),
		1.0, float(maxi(actual_water_cells, 1))
	)
	var target_departments := clampi(int(round(
		float(actual_water_cells) / target_department_cells
	)), 1, maxi(actual_water_cells, 1))
	var target_ocean_regions := clampi(
		int(physical_targets["regions"]), 1, target_departments
	)
	var desired_seed_density := clampf(
		float(target_departments) / float(maxi(actual_water_cells, 1)),
		0.000001, 0.105
	)
	# Même conversion locale que pour la terre, afin d'éviter une densité de
	# seeds dépendante de la surface totale de la planète.
	var seed_probability := 1.0 - pow(
		maxf(1.0 - 9.0 * desired_seed_density, 0.000001), 1.0 / 9.0
	)
	var mean_department_spacing_px := sqrt(target_department_cells)
	var minimum_department_ratio := clampf(
		float(params.get("ocean_department_min_ratio", 0.45)), 0.10, 0.90
	)
	var maximum_department_ratio := maxf(
		float(params.get("ocean_department_max_ratio", 1.85)),
		minimum_department_ratio + 0.10
	)
	var max_dim = max(w, h)
	var requested_iterations = int(params.get("ocean_iterations", max_dim * 2))
	var ocean_iterations = clampi(requested_iterations, max_dim, max_dim * 2)
	
	print("  Seed: ", seed_val, " | Cellules d'eau mesurées: ", actual_water_cells)
	print("  Surface maritime: ", snappedf(float(physical_targets["surface_km2"]), 1.0),
		" km² | taille département cible: ", snappedf(target_department_cells, 0.1),
		" cases | départements cibles: ", target_departments,
		" | régions maritimes cibles: ", target_ocean_regions)
	print("  Densité cible: ", snappedf(desired_seed_density, 0.0001),
		" | espacement moyen: ", snappedf(mean_department_spacing_px, 0.1), " px")
	print("  Plage de taille admise: ",
		snappedf(minimum_department_ratio * 100.0, 0.1), "–",
		snappedf(maximum_department_ratio * 100.0, 0.1), " % de la cible")
	print("  Coûts - Plat: ", cost_flat, " | Profondeur: ", cost_deeper,
		" | Bruit frontières: ", noise_strength)
	
	# Initialiser les textures océaniques
	ctx.gpu.initialize_ocean_region_textures()
	
	# === PASSE 1 : PLACEMENT DES SEEDS ===
	print("  • Placement des seeds de départements maritimes...")
	_dispatch_ocean_region_seed_placement(w, h, groups_x, groups_y, seed_val,
		target_departments, sea_level, seed_probability)
	print("  • Pré-calcul des coûts statiques maritimes...")
	_dispatch_ocean_region_edge_cost(
		w, h, groups_x, groups_y, seed_val, sea_level, cost_flat, cost_deeper,
		noise_strength, mean_department_spacing_px
	)
	
	# === PASSE 2 : CROISSANCE ITÉRATIVE ===
	var growth_batch_size := clampi(
		int(params.get("administrative_growth_batch_size", PGGPUOrchestrator.ADMIN_GROWTH_BATCH_SIZE)),
		2, 64
	)
	if growth_batch_size % 2 == 1:
		growth_batch_size += 1
	print("  • Croissance des départements maritimes (max ", ocean_iterations,
		" passes, batch=", growth_batch_size, ")...")
	var ocean_growth_sets: Array[RID] = [
		_create_ocean_region_growth_texture_set(false),
		_create_ocean_region_growth_texture_set(true),
	]
	var convergence := _common._create_growth_convergence_resources(
		"ocean_region_growth", groups_x, groups_y
	)
	if convergence.is_empty():
		return
	var convergence_set: RID = convergence["set"]
	var convergence_buffer: RID = convergence["buffer"]
	var growth_executed := 0
	var growth_converged := false
	var growth_unassigned := actual_water_cells
	while growth_executed < ocean_iterations:
		var batch_end := mini(growth_executed + growth_batch_size, ocean_iterations)
		_dispatch_ocean_region_growth_batch(
			w, h, groups_x, groups_y, growth_executed, batch_end,
			seed_val, sea_level, cost_flat, cost_deeper, noise_strength,
			mean_department_spacing_px, ocean_growth_sets, convergence_set
		)
		growth_executed = batch_end
		var growth_status := _common._read_growth_batch_status(
			convergence_buffer, int(convergence["group_count"]),
			"ocean_region_growth_convergence"
		)
		growth_unassigned = int(growth_status["unassigned"])
		if not bool(growth_status["changed"]):
			growth_converged = true
			break
	_common._release_growth_convergence_resources(convergence)
	print("    Croissance: ", growth_executed, "/", ocean_iterations,
		" passes exécutées | convergence=", growth_converged,
		" | non assignées=", growth_unassigned)
	
	if growth_executed % 2 == 1:
		_copy_ocean_region_textures(w, h)
	
	# === PASSE 2.5 : NETTOYAGE FINAL ===
	var cleanup_passes := 0 if (
		growth_converged and growth_unassigned == 0
	) else maxi(4, ceili(mean_department_spacing_px))
	var cleanup_unassigned := growth_unassigned
	if cleanup_passes > 0:
		print("  • Nettoyage final (couverture complète, ", cleanup_passes, " passes)...")
		var ocean_cleanup_sets: Array[RID] = [
			_create_ocean_region_cleanup_texture_set(false),
			_create_ocean_region_cleanup_texture_set(true),
		]
		var cleanup_convergence := _common._create_growth_convergence_resources(
			"ocean_region_cleanup", groups_x, groups_y
		)
		var cleanup_convergence_set: RID = cleanup_convergence.get("set", RID())
		_dispatch_ocean_region_cleanup_batch(
			w, h, groups_x, groups_y, seed_val,
			growth_executed, cleanup_passes, ocean_cleanup_sets,
			cleanup_convergence_set
		)
		if not cleanup_convergence.is_empty():
			var cleanup_status := _common._read_growth_batch_status(
				cleanup_convergence["buffer"], int(cleanup_convergence["group_count"]),
				"ocean_region_cleanup_convergence"
			)
			cleanup_unassigned = int(cleanup_status["unassigned"])
		_common._release_growth_convergence_resources(cleanup_convergence)
		print("    Couverture après nettoyage : non assignées=", cleanup_unassigned)
	else:
		print("  • Nettoyage final ignoré : croissance déjà convergée")

	if cleanup_passes > 0 and (growth_executed + cleanup_passes) % 2 == 1:
		_copy_ocean_region_textures(w, h)

	# Appliquer le même contrôle de taille qu'aux départements terrestres.
	# Important : on ne supprime plus les petites composantes isolées. Toutes les
	# cellules d'eau doivent conserver une administration maritime.
	var ocean_readback_start_usec := Time.get_ticks_usec()
	var ocean_region_data := ctx.gpu.readback_texture_raw("ocean_region_map")
	var ocean_readback_ms := float(Time.get_ticks_usec() - ocean_readback_start_usec) / 1000.0
	var normalization_start_usec := Time.get_ticks_usec()
	var normalization := PGDepartmentNormalizer.normalize(
		ocean_region_data, water_department_mask, w, h, target_department_cells,
		minimum_department_ratio, maximum_department_ratio, false, true,
		cleanup_unassigned == 0
	)
	var normalization_ms := float(Time.get_ticks_usec() - normalization_start_usec) / 1000.0
	var normalized_data: PackedByteArray = ocean_region_data
	if not normalization.is_empty():
		normalized_data = PackedByteArray(normalization["data"])

	# IMPORTANT : ne jamais regrouper à distance plusieurs composantes d'eau
	# isolées sous un même ID. Le précédent correctif de couverture faisait cela
	# pour atteindre artificiellement la taille cible, ce qui produisait une même
	# couleur sur des dizaines de petits points sans continuité géographique.
	#
	# Une composante aquatique physiquement plus petite que la taille minimale ne
	# peut pas être agrandie sans traverser la terre. Elle reste donc un département
	# maritime autonome : couverture complète + un ID/une couleur par composante.
	# Sa petite taille est une exception topologique mesurée, pas une fusion fictive.
	ctx.rd.texture_update(ctx.gpu.textures["ocean_region_map"], 0, normalized_data)

	var missing_water := int(normalization.get("unassigned_active_cells", 0))
	print(
		"  • Normalisation maritime : ", int(normalization.get("merged_components", 0)),
		" fusion(s) connexes, ", int(normalization.get("split_fragments", 0)),
		" ID(s) disjoint(s) séparé(s), exceptions isolées sous le minimum=",
		int(normalization.get("isolated_undersized", 0)),
		", couverture manquante=", missing_water
	)
	print(
		"    [Administration CPU] fill=", snappedf(float(normalization.get("timing_fill_ms", 0.0)), 0.01), " ms",
		" | components=", snappedf(float(normalization.get("timing_components_ms", 0.0)), 0.01), " ms",
		" | adjacency=", snappedf(float(normalization.get("timing_adjacency_ms", 0.0)), 0.01), " ms",
		" | merge=", snappedf(float(normalization.get("timing_merge_ms", 0.0)), 0.01), " ms",
		" | finalize=", snappedf(float(normalization.get("timing_finalize_ms", 0.0)), 0.01), " ms"
	)

	# Vérification quantitative : toute l'eau doit être couverte et un même ID
	# ne doit jamais représenter plusieurs composantes disjointes. Les seules zones
	# autorisées sous le minimum sont les composantes aquatiques isolées qui sont
	# elles-mêmes physiquement plus petites que ce minimum.
	# Region IDs are already available in normalized_data; avoid another
	# ocean_region_map download solely for statistics. Final coloration remains
	# queued exactly as before and is synchronized by the next real dependency.
	var department_stats: Dictionary = _common._measure_normalized_partition_stats(
		normalization, normalized_data, target_department_cells
	)
	department_stats["region_readback_ms"] = ocean_readback_ms
	department_stats["normalization_ms"] = normalization_ms
	department_stats["growth_requested_passes"] = ocean_iterations
	department_stats["growth_executed_passes"] = growth_executed
	department_stats["growth_converged"] = growth_converged
	department_stats["growth_unassigned_cells"] = growth_unassigned
	department_stats["growth_batch_size"] = growth_batch_size
	department_stats["cleanup_executed_passes"] = cleanup_passes
	department_stats["cleanup_unassigned_cells"] = cleanup_unassigned
	department_stats["water_mask_cache_hits"] = ctx._administrative_water_mask_cache_hits
	print(
		"    [Administration timing] readback=", snappedf(ocean_readback_ms, 0.01),
		" ms | normalization=", snappedf(normalization_ms, 0.01), " ms"
	)
	for key in normalization.keys():
		if key != "data" and key != "partition_sizes":
			department_stats["normalization_" + str(key)] = normalization[key]
	department_stats["unassigned_water_cells"] = missing_water
	ctx.last_administrative_stats["ocean_departments"] = department_stats
	_common._print_partition_stats("Départements maritimes", department_stats)
	if department_stats.has("count") and int(department_stats.get("count", 0)) > 0:
		var min_allowed := int(normalization.get("minimum_cells", 1))
		if missing_water > 0:
			push_error("[Orchestrator] Couverture maritime incomplète après normalisation: "
				+ str(missing_water) + " pixel(s) d'eau sans département")
		if int(department_stats.get("minimum", 0)) < min_allowed and int(
			normalization.get("isolated_undersized", 0)
		) == 0:
			push_warning("[Orchestrator] Département maritime sous la taille minimale sans exception topologique: "
				+ str(department_stats.get("minimum", 0)) + " < " + str(min_allowed))
	
	# === PASSE 3 : FINALISATION ET COLORATION ===
	print("  • Finalisation et coloration...")
	_dispatch_ocean_region_finalize(w, h, groups_x, groups_y, seed_val)
	ctx._clear_administrative_water_mask_cache()
	
	print("[Orchestrator] ✅ Phase 4.5 : Régions océaniques terminées")


func _dispatch_ocean_region_seed_placement(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, nb_cases_region: int, sea_level: float,
		seed_probability: float) -> void:
	if not ctx.gpu.shaders.has("ocean_region_seed_placement") or not ctx.gpu.shaders["ocean_region_seed_placement"].is_valid():
		push_warning("[Orchestrator] ⚠️ ocean_region_seed_placement shader non disponible")
		return
	var tex_set := ctx.gpu.get_image_set("ocean_region_seed_placement_textures",
		"ocean_region_seed_placement", {
			0: "geo", 1: "water_mask", 2: "ocean_region_map", 3: "ocean_region_cost",
		})
	# Bloc push_constant (32 octets) : width, height, seed, sea_level,
	# seed_probability, budget_variation (0,25), nb_cases_region, padding.
	ctx.gpu.dispatch("ocean_region_seed_placement", tex_set, PGGPUContext.pack_push_constants([
		w, h, seed_val, sea_level, seed_probability, 0.25, nb_cases_region, 0,
	]), Vector3i(groups_x, groups_y, 1))


func _dispatch_ocean_region_edge_cost(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, sea_level: float, cost_flat: float,
		cost_deeper: float, noise_strength: float, mean_spacing_px: float) -> void:
	if not ctx.gpu.shaders.has("ocean_region_edge_cost") or not ctx.gpu.shaders["ocean_region_edge_cost"].is_valid():
		push_warning("[Orchestrator] ⚠️ ocean_region_edge_cost shader non disponible")
		return
	var tex_set := ctx.gpu.get_image_set("ocean_region_edge_cost_textures",
		"ocean_region_edge_cost", {0: "geo", 1: "water_mask", 2: "administrative_edge_cost"})
	# Bloc push_constant (48 octets) : width, height, seed, sea_level,
	# cost_flat, cost_deeper, noise_strength, mean_spacing_px, 4 × padding.
	ctx.gpu.dispatch("ocean_region_edge_cost", tex_set, PGGPUContext.pack_push_constants([
		w, h, seed_val, sea_level, cost_flat, cost_deeper, noise_strength,
		mean_spacing_px, 0.0, 0.0, 0.0, 0.0,
	]), Vector3i(groups_x, groups_y, 1))


func _create_ocean_region_growth_texture_set(use_swap: bool) -> RID:
	if not ctx.gpu.shaders.has("ocean_region_growth") or not ctx.gpu.shaders["ocean_region_growth"].is_valid():
		return RID()
	var src_map: String = "ocean_region_map" if not use_swap else "ocean_region_map_temp"
	var src_cost: String = "ocean_region_cost" if not use_swap else "ocean_region_cost_temp"
	var dst_map: String = "ocean_region_map_temp" if not use_swap else "ocean_region_map"
	var dst_cost: String = "ocean_region_cost_temp" if not use_swap else "ocean_region_cost"
	return ctx.gpu.get_image_set("ocean_region_growth_textures_%d" % int(use_swap),
		"ocean_region_growth", {
			0: "administrative_edge_cost", 2: src_map, 3: src_cost, 4: dst_map, 5: dst_cost,
		})


func _dispatch_ocean_region_growth_batch(w: int, h: int, groups_x: int,
		groups_y: int, pass_begin: int, pass_end: int, seed_val: int,
		sea_level: float, cost_flat: float, cost_deeper: float,
		noise_strength: float, mean_spacing_px: float,
		texture_sets: Array[RID], convergence_set: RID) -> void:
	if not ctx.gpu.shaders.has("ocean_region_growth") or not ctx.gpu.shaders["ocean_region_growth"].is_valid():
		push_warning("[Orchestrator] ⚠️ ocean_region_growth shader non disponible")
		return

	if texture_sets.size() < 2 or not convergence_set.is_valid():
		return

	# Les push constants sont communs à tout le lot ; seul pass_index change.
	var buffer_bytes := PackedByteArray()
	buffer_bytes.resize(48)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(12, seed_val)
	buffer_bytes.encode_float(16, sea_level)
	buffer_bytes.encode_float(20, cost_flat)
	buffer_bytes.encode_float(24, cost_deeper)
	buffer_bytes.encode_float(28, noise_strength)
	buffer_bytes.encode_float(32, mean_spacing_px)
	buffer_bytes.encode_float(36, 0.0)
	buffer_bytes.encode_float(40, 0.0)
	buffer_bytes.encode_float(44, 0.0)
	
	var batch := ctx.gpu.begin_compute()
	for pass_idx in range(pass_begin, pass_end):
		buffer_bytes.encode_u32(8, pass_idx)
		batch.dispatch("ocean_region_growth", [texture_sets[pass_idx % 2], convergence_set],
			buffer_bytes, Vector3i(groups_x, groups_y, 1))
		if pass_idx + 1 < pass_end:
			batch.barrier()
	batch.end()


## Copie les textures océaniques du buffer temp vers le buffer principal
func _copy_ocean_region_textures(w: int, h: int) -> void:
	ctx._copy_texture(ctx.gpu.textures["ocean_region_map_temp"], ctx.gpu.textures["ocean_region_map"], w, h)
	ctx._copy_texture(ctx.gpu.textures["ocean_region_cost_temp"], ctx.gpu.textures["ocean_region_cost"], w, h)


func _create_ocean_region_cleanup_texture_set(use_swap: bool) -> RID:
	if not ctx.gpu.shaders.has("ocean_region_cleanup") or not ctx.gpu.shaders["ocean_region_cleanup"].is_valid():
		return RID()
	var src_map: String = "ocean_region_map" if not use_swap else "ocean_region_map_temp"
	var dst_map: String = "ocean_region_map_temp" if not use_swap else "ocean_region_map"
	var dst_cost: String = "ocean_region_cost_temp" if not use_swap else "ocean_region_cost"
	return ctx.gpu.get_image_set("ocean_region_cleanup_textures_%d" % int(use_swap),
		"ocean_region_cleanup", {0: "water_mask", 1: src_map, 2: dst_map, 3: dst_cost})


func _dispatch_ocean_region_cleanup_batch(w: int, h: int, groups_x: int,
		groups_y: int, seed_val: int, growth_passes: int,
		cleanup_passes: int, texture_sets: Array[RID], convergence_set: RID) -> void:
	if not ctx.gpu.shaders.has("ocean_region_cleanup") or not ctx.gpu.shaders["ocean_region_cleanup"].is_valid():
		push_warning("[Orchestrator] ⚠️ ocean_region_cleanup shader non disponible")
		return

	if texture_sets.size() < 2 or cleanup_passes <= 0 or not convergence_set.is_valid():
		return

	# Push constants (16 octets) : aucun RID de paramètres par passe.
	# Le dernier champ est le numéro de passe (voir common/active_tiles.glslinc).
	var push := PGGPUContext.pack_push_constants([w, h, seed_val, 0])
	
	var batch := ctx.gpu.begin_compute()
	for cleanup_pass in range(cleanup_passes):
		var use_swap := ((growth_passes + cleanup_pass) % 2 == 1)
		push.encode_u32(12, cleanup_pass)
		batch.dispatch("ocean_region_cleanup", [texture_sets[1 if use_swap else 0], convergence_set],
			push, Vector3i(groups_x, groups_y, 1))
		if cleanup_pass + 1 < cleanup_passes:
			batch.barrier()
	batch.end()


func _dispatch_ocean_region_finalize(w: int, h: int, groups_x: int, groups_y: int, seed_val: int) -> void:
	if not ctx.gpu.shaders.has("ocean_region_finalize") or not ctx.gpu.shaders["ocean_region_finalize"].is_valid():
		push_warning("[Orchestrator] ⚠️ ocean_region_finalize shader non disponible")
		return
	var tex_set := ctx.gpu.get_image_set("ocean_region_finalize_textures",
		"ocean_region_finalize", {
			0: "ocean_region_map", 1: "water_mask", 2: "ocean_region_colored",
		})
	# Bloc push_constant (32 octets) : width, height, seed, couleur de la
	# terre (gris 42, 42, 42), 2 × padding.
	ctx.gpu.dispatch("ocean_region_finalize", tex_set, PGGPUContext.pack_push_constants([
		w, h, seed_val, 42, 42, 42, 0.0, 0.0,
	]), Vector3i(groups_x, groups_y, 1))

