extends RefCounted
## Phase « CLASSIFICATION DES EAUX & RIVIÈRES » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Génère les cartes d'eau et de rivières.
##
## Cette phase exécute :
## 1. Water Fill : Identifie les zones d'eau (sous niveau mer + lacs altitude)
## 2. Water JFA : Regroupe en composantes connexes via Jump Flood Algorithm
## 3. Water Size Classify : Classifie eau salée (>= min_size) / douce (< min_size)
## 4. River Sources : Détecte les points sources de rivières
## 5. River Propagation : Propage le flux des rivières vers l'aval
##
## @param params: Dictionnaire contenant seed, sea_level, saltwater_min_size, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 💧 Phase 2.5 : Hydrologie déterministe")
	ctx.last_hydrology_stats.clear()
	ctx._clear_administrative_water_mask_cache()

	var groups_x := ceili(float(w) / 16.0)
	var groups_y := ceili(float(h) / 16.0)
	var seed_val := int(params.get("seed", 12345))
	var sea_level := float(params.get("sea_level", 0.0))
	var atmosphere_type := int(params.get("planet_type", 0))

	# Keep wall-clock timings for every CPU/GPU dependency in this phase. The
	# compute dispatches themselves are asynchronous, so the following readback
	# bucket intentionally includes the wait for the preceding GPU fill.
	var texture_init_started := Time.get_ticks_usec()
	ctx.gpu.initialize_water_textures()
	ctx.gpu.initialize_final_map_textures()
	var texture_init_ms := float(Time.get_ticks_usec() - texture_init_started) / 1000.0

	# Les textures restent initialisées même lorsqu'un type de planète ne peut
	# pas avoir d'eau liquide, car les phases finales les référencent.
	# water_colored appartient au groupe final_map.
	if atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]:
		# RenderingDevice allocations contain undefined VRAM. Every downstream
		# phase still binds the hydrology layers, so explicitly establish the
		# no-liquid contract before biome/admin/final-map dispatches consume them.
		var cleared_on_gpu := _dispatch_disabled_hydrology_clear(
			w, h, groups_x, groups_y
		)
		if not cleared_on_gpu:
			_upload_disabled_hydrology_defaults(w, h)
		# These worlds still run land administration. Its authoritative mask is a
		# zero-filled water texture, so keep that result without a later readback.
		ctx._administrative_water_mask.resize(w * h)
		ctx._administrative_water_mask.fill(0)
		ctx._administrative_water_mask_size = Vector2i(w, h)
		ctx._administrative_water_cells = 0
		ctx.last_hydrology_stats = {
			"skipped_no_liquid_water": true,
			"texture_init_ms": texture_init_ms,
			"disabled_hydrology_gpu_clear": cleared_on_gpu,
		}
		print("  ⏭️ Planète sans eau liquide (type=", atmosphere_type, ")")
		return

	var lake_threshold := maxf(float(params.get("lake_threshold", 5.0)), 0.01)
	var river_precip_scale := maxf(float(params.get("river_precip_scale", 1.0)), 0.0)
	# Grandeurs physiques (lot L11, pour le pipeline tuilé de L8) : le flux
	# local vaut précipitation × aire de la cellule en km², et la bande polaire
	# ouverte couvre la même calotte quelle que soit la résolution.
	var radius_km := maxf(float(params.get("planet_radius", 150.0)), 1.0)
	var cell_area_km2 := PGHydrologySolver.cell_area_km2(params, w, h)
	# Tailles minimales des masses d'eau en km², converties en cellules.
	var saltwater_min_size := maxi(roundi(float(params.get("saltwater_min_size", 1000)) / cell_area_km2), 1)
	var freshwater_min_size := maxi(roundi(float(params.get("freshwater_min_size", 32)) / cell_area_km2), 1)
	var polar_rows := PGHydrologySolver.polar_outlet_rows(h, radius_km)

	print("  Seed: ", seed_val, " | Sea Level: ", sea_level)
	print("  Lake minimum: ", lake_threshold, "m depth / ", freshwater_min_size, " cells")
	print("  Saltwater minimum: ", saltwater_min_size, " connected cells")

	# 1. Le premier masque ne contient que l'océan thermiquement liquide.
	# Les lacs seront dérivés ensuite de la profondeur réelle des bassins.
	print("  • Initialisation du masque océanique...")
	var fill_and_input_started := Time.get_ticks_usec()
	_dispatch_water_fill(w, h, groups_x, groups_y, sea_level, 0.0, atmosphere_type)

	# One sync is paid by the first readback; the next two texture_get_data calls
	# reuse that completed GPU state. Keep the buffers named so their lifetime is
	# explicit and measurable instead of hiding three huge temporaries in a call.
	var geo_data := ctx.gpu.readback_texture_raw("geo")
	var climate_data := ctx.gpu.readback_texture_raw("climate")
	var initial_water_mask := ctx.gpu.readback_texture_raw("water_mask")
	var fill_and_input_ms := float(Time.get_ticks_usec() - fill_and_input_started) / 1000.0

	# 2. Priority-Flood exact : convergence par épuisement de la file de
	# priorité, sans nombre de passes arbitraire. Le solveur classe ensuite les
	# composantes d'eau exactes avec wrap horizontal.
	print("  • Priority-Flood convergent et classification des bassins...")
	var surface_started := Time.get_ticks_usec()
	var solver := PGHydrologySolver.new()
	var surface_result := solver.solve_surface_and_water(
		geo_data,
		climate_data,
		initial_water_mask,
		w,
		h,
		sea_level,
		lake_threshold,
		freshwater_min_size,
		saltwater_min_size,
		atmosphere_type,
		polar_rows,
	)
	var surface_wall_ms := float(Time.get_ticks_usec() - surface_started) / 1000.0
	# Geo/climate are no longer needed on CPU after the exact surface solve.
	geo_data = PackedByteArray()
	climate_data = PackedByteArray()
	initial_water_mask = PackedByteArray()
	if surface_result.is_empty():
		push_error("[Orchestrator] Hydrology surface solve failed")
		return

	var water_mask_data: PackedByteArray = surface_result["water_mask"]
	ctx._administrative_water_mask = water_mask_data
	ctx._administrative_water_mask_size = Vector2i(w, h)
	ctx._administrative_water_cells = int(
		Dictionary(surface_result["stats"]).get("total_water_cells", -1)
	)
	var routing_parent: PackedInt32Array = surface_result["routing_parent"]
	var routing_child_count: PackedByteArray = surface_result["routing_child_count"]
	var routing_order: PackedInt32Array = surface_result.get("routing_order", PackedInt32Array())
	var precomputed_flow_direction: PackedByteArray = surface_result["flow_direction"]
	var routing_seam_links := int(surface_result.get("routing_seam_links", 0))

	var mask_upload_started := Time.get_ticks_usec()
	ctx.rd.texture_update(ctx.gpu.textures["water_mask"], 0, water_mask_data)
	# Colorization is a trivial GPU pass over the final classified mask. Keeping
	# it on-device avoids a full GDScript RGBA construction plus texture upload.
	_dispatch_hydrology_water_color(w, h, groups_x, groups_y, atmosphere_type)
	var mask_upload_queue_ms := float(Time.get_ticks_usec() - mask_upload_started) / 1000.0
	ctx.last_hydrology_stats = Dictionary(surface_result["stats"]).duplicate()
	ctx.last_hydrology_stats["texture_init_ms"] = texture_init_ms
	ctx.last_hydrology_stats["initial_fill_and_input_readback_ms"] = fill_and_input_ms
	ctx.last_hydrology_stats["surface_solver_wall_ms"] = surface_wall_ms
	ctx.last_hydrology_stats["mask_upload_color_queue_ms"] = mask_upload_queue_ms

	print(
		"    [Hydrology timing] total-surface=", snappedf(float(ctx.last_hydrology_stats.get("surface_total_ms", 0.0)), 0.01), " ms",
		" | decode/keys=", snappedf(float(ctx.last_hydrology_stats.get("surface_decode_ms", 0.0)), 0.01), " ms",
		" | sort=", snappedf(float(ctx.last_hydrology_stats.get("priority_sort_ms", 0.0)), 0.01), " ms",
		" | flood=", snappedf(float(ctx.last_hydrology_stats.get("priority_flood_ms", 0.0)), 0.01), " ms",
		" | lake-filter=", snappedf(float(ctx.last_hydrology_stats.get("lake_candidate_ms", 0.0)), 0.01), " ms",
		" | lake-components=", snappedf(float(ctx.last_hydrology_stats.get("lake_components_ms", 0.0)), 0.01), " ms",
		" | water-components=", snappedf(float(ctx.last_hydrology_stats.get("water_components_ms", 0.0)), 0.01), " ms",
	)
	print(
		"    [Hydrology queue] outlet-frontier=", ctx.last_hydrology_stats.get("priority_flood_outlet_frontier_cells", 0),
		" | open-pops=", ctx.last_hydrology_stats.get("priority_flood_heap_pops", 0),
		" | pit-pops=", ctx.last_hydrology_stats.get("priority_flood_pit_pops", 0),
		" | sorted=", ctx.last_hydrology_stats.get("priority_sorted_cells", 0),
		" | sorted-scan=", ctx.last_hydrology_stats.get("priority_scanned_cells", 0),
		" | pre-sort=", snappedf(float(ctx.last_hydrology_stats.get("priority_sort_ms", 0.0)), 0.01), " ms",
	)

	print(
		"    Lacs conservés: ", ctx.last_hydrology_stats.get("lake_components_retained", 0),
		" | cellules lac supprimées: ", ctx.last_hydrology_stats.get("lake_cells_removed", 0),
		" | composantes eau: ", ctx.last_hydrology_stats.get("water_components", 0),
		" | runs lac/eau=", ctx.last_hydrology_stats.get("lake_component_runs", 0),
		"/", ctx.last_hydrology_stats.get("water_component_runs", 0),
	)

	# 3. Le parent enregistré lors du Priority-Flood forme directement une
	# forêt D8 sans cycle. Cela évite de reconstruire un graphe ambigu sur les
	# plateaux remplis.
	print("  • Directions D8 dérivées de la forêt Priority-Flood")

	# 4. Chaque cellule terrestre reçoit exactement une contribution locale.
	var source_and_readback_started := Time.get_ticks_usec()
	_dispatch_river_sources(
		w, h, groups_x, groups_y, sea_level, river_precip_scale * cell_area_km2, polar_rows
	)
	var local_flux_data := ctx.gpu.readback_texture_raw("river_flux")
	var source_and_readback_ms := float(Time.get_ticks_usec() - source_and_readback_started) / 1000.0

	# 5. Priority-Flood recorded parent-before-child discovery order. Reversing
	# it is already a topological order, so large maps avoid the old full-size
	# Kahn indegree copy and queue. Direct/legacy callers still retain the Kahn
	# fallback when no order is provided.
	print("  • Accumulation topologique conservatrice...")
	var accumulation_start_usec: int = Time.get_ticks_usec()
	var accumulation_result := solver.accumulate_flow(
		routing_parent,
		water_mask_data,
		local_flux_data,
		w,
		h,
		routing_child_count,
		precomputed_flow_direction,
		routing_seam_links,
		routing_order,
		polar_rows,
	)
	local_flux_data = PackedByteArray()
	routing_order = PackedInt32Array()
	routing_child_count = PackedByteArray()
	if accumulation_result.is_empty():
		push_error("[Orchestrator] Hydrology flow accumulation failed")
		return

	var accumulated_flux: PackedByteArray = accumulation_result["flux_data"]
	var flow_direction_data: PackedByteArray = accumulation_result["flow_direction"]
	var accumulation_ms: float = float(Time.get_ticks_usec() - accumulation_start_usec) / 1000.0
	ctx.last_hydrology_stats.merge(Dictionary(accumulation_result["stats"]), true)
	ctx.last_hydrology_stats["flow_accumulation_ms"] = accumulation_ms
	ctx.last_hydrology_stats["river_source_and_readback_ms"] = source_and_readback_ms
	print(
		"    [Hydrology timing] flow-accumulation=", snappedf(accumulation_ms, 0.01), " ms",
		" | mode=", ctx.last_hydrology_stats.get("accumulation_mode", "kahn"),
	)
	var max_flux := float(accumulation_result["max_land_flux"])
	ctx.last_hydrology_stats["max_land_flux"] = max_flux

	var unresolved := int(ctx.last_hydrology_stats.get("unresolved_land_cells", 0))
	var nonpolar_sinks := int(ctx.last_hydrology_stats.get("nonpolar_land_sinks", 0))
	var relative_mass_error := float(ctx.last_hydrology_stats.get("relative_mass_error", 1.0))
	if unresolved > 0:
		push_error("[Hydrology] Drainage graph contains %d unresolved cells" % unresolved)
	if nonpolar_sinks > 0:
		push_error("[Hydrology] Drainage graph contains %d invalid non-polar sinks" % nonpolar_sinks)
	if relative_mass_error > 0.0001:
		push_error("[Hydrology] Flux conservation error: %.8f" % relative_mass_error)

	print(
		"    Terrain traité: ", ctx.last_hydrology_stats.get("processed_land_cells", 0),
		"/", ctx.last_hydrology_stats.get("land_cells", 0),
		" | erreur de masse relative: ", snappedf(relative_mass_error, 0.00000001),
		" | liens de seam: ", ctx.last_hydrology_stats.get("seam_flow_links", 0),
	)

	# 6. Une hiérarchie basée sur le flux accumulé est monotone vers l'aval :
	# affluent -> rivière -> fleuve. L'ancienne promotion sur 500 passes est
	# supprimée, tout comme sa dépendance à une distance arbitraire.
	# Échelle de densité du réseau rapportée à la surface de la planète en km²
	# (cellules de la grille logique 1 km²), et non au nombre de pixels de la
	# grille de travail : une grille grossière garde les mêmes seuils.
	var logical := PGPlanetGridContract.logical_dimensions(radius_km)
	var map_area_km2 := float(logical.x) * float(logical.y)
	var reference_area_km2 := 2000.0 * 1000.0
	var density_scale := clampf(sqrt(reference_area_km2 / maxf(map_area_km2, 1.0)), 0.5, 4.0)
	var river_affluent_threshold := max_flux * 0.005 * density_scale
	var river_riviere_threshold := max_flux * 0.02 * density_scale
	var river_fleuve_threshold := max_flux * 0.08 * density_scale
	if max_flux <= 0.0:
		river_affluent_threshold = INF
		river_riviere_threshold = INF
		river_fleuve_threshold = INF

	params["river_affluent_threshold"] = river_affluent_threshold
	params["river_riviere_threshold"] = river_riviere_threshold
	params["river_fleuve_threshold"] = river_fleuve_threshold
	ctx.last_hydrology_stats["river_affluent_threshold"] = river_affluent_threshold
	ctx.last_hydrology_stats["river_riviere_threshold"] = river_riviere_threshold
	ctx.last_hydrology_stats["river_fleuve_threshold"] = river_fleuve_threshold

	print(
		"    Flux max: ", max_flux,
		" | seuils: ", river_affluent_threshold,
		" / ", river_riviere_threshold,
		" / ", river_fleuve_threshold,
	)

	var finalize_started := Time.get_ticks_usec()
	ctx.rd.texture_update(ctx.gpu.textures["river_flux"], 0, accumulated_flux)
	ctx.rd.texture_update(ctx.gpu.textures["flow_direction"], 0, flow_direction_data)
	_dispatch_river_type_assign(
		w,
		h,
		groups_x,
		groups_y,
		river_affluent_threshold,
		river_riviere_threshold,
		river_fleuve_threshold,
	)
	_dispatch_river_classify(w, h, groups_x, groups_y, atmosphere_type)
	var finalize_queue_ms := float(Time.get_ticks_usec() - finalize_started) / 1000.0
	ctx.last_hydrology_stats["final_upload_and_classify_queue_ms"] = finalize_queue_ms

	print(
		"    [Water Timing] texture-init=", snappedf(texture_init_ms, 0.01), " ms",
		" | fill+input-readback=", snappedf(fill_and_input_ms, 0.01), " ms",
		" | surface=", snappedf(surface_wall_ms, 0.01), " ms",
		" | source+readback=", snappedf(source_and_readback_ms, 0.01), " ms",
		" | accumulation=", snappedf(accumulation_ms, 0.01), " ms",
		" | finalize-queue=", snappedf(finalize_queue_ms, 0.01), " ms",
	)
	print("[Orchestrator] ✅ Phase 2.5 : Hydrologie terminée")


func _dispatch_disabled_hydrology_clear(_w: int, _h: int,
		groups_x: int, groups_y: int) -> bool:
	if (
		not ctx.gpu.shaders.has("disabled_hydrology_clear")
		or not ctx.gpu.pipelines.has("disabled_hydrology_clear")
		or not ctx.gpu.shaders["disabled_hydrology_clear"].is_valid()
		or not ctx.gpu.pipelines["disabled_hydrology_clear"].is_valid()
	):
		return false
	for texture_name in [
		"water_mask", "flow_direction", "ocean_reachable",
		"river_biome_id", "river_flux", "water_colored",
	]:
		if not ctx.gpu.textures.has(texture_name) or not ctx.gpu.textures[texture_name].is_valid():
			return false
	var uniforms: Array[RDUniform] = []
	var texture_names := [
		"water_mask", "flow_direction", "ocean_reachable",
		"river_biome_id", "river_flux", "water_colored",
	]
	for binding_index in range(texture_names.size()):
		uniforms.append(ctx.gpu.create_texture_uniform(
			binding_index, ctx.gpu.textures[texture_names[binding_index]]
		))
	var texture_set := ctx.rd.uniform_set_create(
		uniforms, ctx.gpu.shaders["disabled_hydrology_clear"], 0
	)
	if not texture_set.is_valid():
		return false
	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(
		compute_list, ctx.gpu.pipelines["disabled_hydrology_clear"]
	)
	ctx.rd.compute_list_bind_uniform_set(compute_list, texture_set, 0)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()
	ctx.gpu.release_rid(texture_set)
	return true


func _upload_disabled_hydrology_defaults(w: int, h: int) -> void:
	# Correctness fallback for a platform that cannot compile the clear shader.
	# Reuse one buffer so peak host memory remains four bytes per pixel.
	var pixel_count := w * h
	var payload := PackedByteArray()
	payload.resize(pixel_count)
	payload.fill(0)
	ctx.rd.texture_update(ctx.gpu.textures["water_mask"], 0, payload)
	payload.fill(255)
	ctx.rd.texture_update(ctx.gpu.textures["flow_direction"], 0, payload)
	ctx.rd.texture_update(ctx.gpu.textures["ocean_reachable"], 0, payload)
	payload.resize(pixel_count * 4)
	payload.fill(0)
	ctx.rd.texture_update(ctx.gpu.textures["river_flux"], 0, payload)
	ctx.rd.texture_update(ctx.gpu.textures["water_colored"], 0, payload)
	payload.fill(255)
	ctx.rd.texture_update(ctx.gpu.textures["river_biome_id"], 0, payload)


## Dispatch le shader d'identification des zones d'eau
func _dispatch_water_fill(w: int, h: int, groups_x: int, groups_y: int,
		sea_level: float, lake_threshold: float, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("water_fill") or not ctx.gpu.shaders["water_fill"].is_valid():
		push_warning("[Orchestrator] ⚠️ water_fill shader non disponible")
		return
	
	# Créer les uniforms de texture
	var tex_uniforms: Array[RDUniform] = []
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]))
	
	# water_mask (R8UI)
	var mask_uniform = RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 1
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	
	# climate_texture (RGBA32F) - pour vérification température eau liquide.
	# Binding 2 used to be a dead RG32I JFA label texture; the exact CPU
	# hydrology solver has owned component classification for several milestones.
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["climate"]))
	
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["water_fill"], 0)
	
	# UBO paramètres (32 bytes, std140)
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_float(8, sea_level)
	buffer_bytes.encode_float(12, lake_threshold)
	buffer_bytes.encode_u32(16, atmosphere_type)
	buffer_bytes.encode_float(20, 0.0)
	buffer_bytes.encode_float(24, 0.0)
	buffer_bytes.encode_float(28, 0.0)
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["water_fill"], 1)
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["water_fill"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_hydrology_water_color(w: int, h: int, groups_x: int,
		groups_y: int, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("hydrology_water_color") or not ctx.gpu.shaders["hydrology_water_color"].is_valid():
		push_warning("[Orchestrator] ⚠️ hydrology_water_color shader non disponible")
		return
	var tex_uniforms: Array[RDUniform] = []
	var mask_uniform := RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 0
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)
	var color_uniform := RDUniform.new()
	color_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	color_uniform.binding = 1
	color_uniform.add_id(ctx.gpu.textures["water_colored"])
	tex_uniforms.append(color_uniform)
	var tex_set := ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["hydrology_water_color"], 0)
	var push := PackedByteArray()
	push.resize(16)
	push.encode_u32(0, w)
	push.encode_u32(4, h)
	push.encode_u32(8, atmosphere_type)
	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["hydrology_water_color"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_set_push_constant(compute_list, push, push.size())
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()
	ctx.gpu.release_rid(tex_set)


func _dispatch_river_sources(w: int, h: int, groups_x: int, groups_y: int, sea_level: float,
		precip_scale: float, polar_rows: int) -> void:
	if not ctx.gpu.shaders.has("river_sources") or not ctx.gpu.shaders["river_sources"].is_valid():
		return

	var tex_uniforms: Array[RDUniform] = []
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]))
	tex_uniforms.append(ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["climate"]))

	# water_mask
	var mask_uniform = RDUniform.new()
	mask_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mask_uniform.binding = 2
	mask_uniform.add_id(ctx.gpu.textures["water_mask"])
	tex_uniforms.append(mask_uniform)

	# river_flux (R32F) - output
	var flux_uniform = RDUniform.new()
	flux_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	flux_uniform.binding = 3
	flux_uniform.add_id(ctx.gpu.textures["river_flux"])
	tex_uniforms.append(flux_uniform)

	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["river_sources"], 0)

	# UBO (32 octets, std140)
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_float(8, sea_level)
	buffer_bytes.encode_float(12, precip_scale)
	buffer_bytes.encode_u32(16, polar_rows)

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["river_sources"], 1)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["river_sources"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_river_type_assign(w: int, h: int, groups_x: int, groups_y: int, affluent_threshold: float, riviere_threshold: float, fleuve_threshold: float) -> void:
	if not ctx.gpu.shaders.has("river_type_assign") or not ctx.gpu.shaders["river_type_assign"].is_valid():
		push_warning("[Orchestrator] ⚠️ river_type_assign shader not ready, skipping")
		return

	# === SET 0 : TEXTURES ===
	var tex_uniforms: Array[RDUniform] = []

	# Binding 0: river_flux (R32F) - accumulated flux
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["river_flux"]))

	# Binding 1: water_mask (R8UI)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["water_mask"]))

	# Binding 2: river_type_out (R8UI) - output → ocean_reachable (repurposed)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["ocean_reachable"]))

	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["river_type_assign"], 0)

	# === SET 1 : UBO PARAMETERS (32 bytes) ===
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_float(8, affluent_threshold)
	buffer_bytes.encode_float(12, riviere_threshold)
	buffer_bytes.encode_float(16, fleuve_threshold)
	buffer_bytes.encode_float(20, 0.0)  # padding1
	buffer_bytes.encode_float(24, 0.0)  # padding2
	buffer_bytes.encode_float(28, 0.0)  # padding3

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["river_type_assign"], 1)

	# === DISPATCH ===
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["river_type_assign"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_river_classify(w: int, h: int, groups_x: int, groups_y: int, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("river_classify") or not ctx.gpu.shaders["river_classify"].is_valid():
		push_warning("[Orchestrator] ⚠️ river_classify shader not ready, skipping")
		return

	# === SET 0 : TEXTURES ===
	var tex_uniforms: Array[RDUniform] = []

	# Binding 0: river_type (R8UI) - promoted type from ocean_reachable
	tex_uniforms.append(ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["ocean_reachable"]))

	# Binding 1: climate_texture (RGBA32F)
	tex_uniforms.append(ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["climate"]))

	# Binding 2: river_biome_id (R32UI) - output
	tex_uniforms.append(ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["river_biome_id"]))

	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["river_classify"], 0)

	# === SET 1 : UBO PARAMETERS (16 bytes) ===
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(16)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(8, 0)   # padding1
	buffer_bytes.encode_u32(12, 0)  # padding2

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["river_classify"], 1)

	# === SET 2 : RIVER BIOMES SSBO ===
	var planet_type = atmosphere_type
	var river_biomes_data = PGPlanetData.build_river_biomes_gpu_buffer(planet_type, true)  # is_vegetation = true
	var river_ssbo = ctx.rd.storage_buffer_create(river_biomes_data.size(), river_biomes_data)

	if not river_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create river biomes SSBO")
		ctx.gpu.release_rid(param_set)
		ctx.gpu.release_rid(tex_set)
		ctx.gpu.release_rid(param_buffer)
		return

	var ssbo_uniform = RDUniform.new()
	ssbo_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	ssbo_uniform.binding = 0
	ssbo_uniform.add_id(river_ssbo)
	var ssbo_set = ctx.rd.uniform_set_create([ssbo_uniform], ctx.gpu.shaders["river_classify"], 2)

	# === DISPATCH ===
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["river_classify"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, ssbo_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(ssbo_set)
	ctx.gpu.release_rid(river_ssbo)
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)

	print("  [Orchestrator] ✅ Rivières classifiées en biomes")
