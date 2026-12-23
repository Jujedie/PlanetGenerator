extends RefCounted
## Phase « CLASSIFICATION DES EAUX & RIVIÈRES » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

## Bassin versant (km², au débit moyen de la planète) à partir duquel un cours
## d'eau apparaît sur la carte ; une rivière en draine 4 fois plus, un fleuve 16.
const RIVER_CATCHMENT_KM2 := 250.0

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

	var limits := PGHydrologySolver.lake_limits(params, w, h)
	var lake_threshold := float(limits["min_depth_m"])
	var river_precip_scale := maxf(float(params.get("river_precip_scale", 1.0)), 0.0)
	# Grandeurs physiques (lot L11, pour le pipeline tuilé de L8) : le flux
	# local vaut précipitation × aire de la cellule en km², et la bande polaire
	# ouverte couvre la même calotte quelle que soit la résolution.
	var radius_km := maxf(float(params.get("planet_radius", 150.0)), 1.0)
	var cell_area_km2 := PGHydrologySolver.cell_area_km2(params, w, h)
	# Tailles minimales des masses d'eau en km², converties en cellules.
	var saltwater_min_size := maxi(roundi(float(params.get("saltwater_min_size", 1000)) / cell_area_km2), 1)
	var freshwater_min_size := int(limits["min_cells"])
	var polar_rows := PGHydrologySolver.polar_outlet_rows(h, radius_km)

	print("  Seed: ", seed_val, " | Sea Level: ", sea_level)
	print("  Lake minimum: ", lake_threshold, "m depth / ", freshwater_min_size, " cells")
	print("  Saltwater minimum: ", saltwater_min_size, " connected cells")

	# 1. Le premier masque ne contient que l'océan thermiquement liquide.
	# Les lacs seront dérivés ensuite de la profondeur réelle des bassins.
	print("  • Initialisation du masque océanique...")
	var fill_and_input_started := Time.get_ticks_usec()
	_dispatch_water_fill(w, h, groups_x, groups_y, sea_level, 0.0, atmosphere_type)

	# The erosion phase leaves its final relief on the CPU: no readback of geo then.
	# One sync is paid by the first readback; the following texture_get_data calls
	# reuse that completed GPU state. Keep the buffers named so their lifetime is
	# explicit and measurable instead of hiding three huge temporaries in a call.
	var geo_data := ctx.take_conditioned_geo()
	if geo_data.is_empty():
		geo_data = ctx.gpu.readback_texture_raw("geo")
	var climate_data := ctx.gpu.readback_texture_raw("climate")
	var initial_water_mask := ctx.gpu.readback_texture_raw("water_mask")
	var fill_and_input_ms := float(Time.get_ticks_usec() - fill_and_input_started) / 1000.0

	# 2. Priority-Flood exact : convergence par épuisement de la file de
	# priorité, sans nombre de passes arbitraire. Le solveur classe ensuite les
	# composantes d'eau exactes avec wrap horizontal.
	print("  • Priority-Flood convergent et classification des bassins...")
	var surface_started := Time.get_ticks_usec()
	var solver := PGHydrologySolver.new()
	# Bilan d'eau des bassins fermés, là où le fluide est de l'eau de pluie :
	# un bassin aride ne se remplit pas jusqu'à son seuil.
	var closed_lakes := PackedByteArray()
	var basin_stats := {}
	if atmosphere_type in [PGPlanetData.TYPE_TERRAN, PGPlanetData.TYPE_DEAD]:
		var basins := PGDrainageBasins.find_closed_lakes(
			geo_data, climate_data, initial_water_mask, w, h, lake_threshold,
			freshwater_min_size, polar_rows
		)
		closed_lakes = basins.get("closed_lakes", PackedByteArray())
		basin_stats = basins.get("stats", {})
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
		closed_lakes,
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
	ctx.last_hydrology_stats.merge(basin_stats, true)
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
	# Un lac plein transmet son débit : un seul grand fleuve peut porter une
	# part énorme du total. Le seuil est donc aussi borné par le débit moyen
	# d'un bassin versant type, sinon ce fleuve effacerait tous les autres.
	var mean_flux_per_km2 := (
		float(ctx.last_hydrology_stats.get("local_precipitation", 0.0)) / maxf(map_area_km2, 1.0)
	)
	var river_affluent_threshold := minf(
		max_flux * 0.005 * density_scale, mean_flux_per_km2 * RIVER_CATCHMENT_KM2
	)
	var river_riviere_threshold := river_affluent_threshold * 4.0
	var river_fleuve_threshold := river_affluent_threshold * 16.0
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
	var texture_set := ctx.gpu.get_image_set("disabled_hydrology_clear_textures",
		"disabled_hydrology_clear", {
			0: "water_mask", 1: "flow_direction", 2: "ocean_reachable",
			3: "river_biome_id", 4: "river_flux", 5: "water_colored",
		})
	if not texture_set.is_valid():
		return false
	return ctx.gpu.dispatch("disabled_hydrology_clear", texture_set,
		PackedByteArray(), Vector3i(groups_x, groups_y, 1))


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


## Dispatch le shader d'identification des zones d'eau.
## Bloc push_constant (32 octets) : width, height, sea_level, lake_threshold,
## atmosphere_type, 3 × padding.
func _dispatch_water_fill(w: int, h: int, groups_x: int, groups_y: int,
		sea_level: float, lake_threshold: float, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("water_fill") or not ctx.gpu.shaders["water_fill"].is_valid():
		push_warning("[Orchestrator] ⚠️ water_fill shader non disponible")
		return
	# Binding 2 : climat (vérification de la température de l'eau liquide).
	var tex_set := ctx.gpu.get_image_set("water_fill_textures", "water_fill",
		{0: "geo", 1: "water_mask", 2: "climate"})
	ctx.gpu.dispatch("water_fill", tex_set, PGGPUContext.pack_push_constants([
		w, h, sea_level, lake_threshold, atmosphere_type, 0.0, 0.0, 0.0,
	]), Vector3i(groups_x, groups_y, 1))


func _dispatch_hydrology_water_color(w: int, h: int, groups_x: int,
		groups_y: int, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("hydrology_water_color") or not ctx.gpu.shaders["hydrology_water_color"].is_valid():
		push_warning("[Orchestrator] ⚠️ hydrology_water_color shader non disponible")
		return
	var tex_set := ctx.gpu.get_image_set("hydrology_water_color_textures",
		"hydrology_water_color", {0: "water_mask", 1: "water_colored"})
	ctx.gpu.dispatch("hydrology_water_color", tex_set, PGGPUContext.pack_push_constants([
		w, h, atmosphere_type,
	]), Vector3i(groups_x, groups_y, 1))


## Bloc push_constant (32 octets) : width, height, sea_level, precip_scale,
## polar_rows, 3 × padding.
func _dispatch_river_sources(w: int, h: int, groups_x: int, groups_y: int, sea_level: float,
		precip_scale: float, polar_rows: int) -> void:
	if not ctx.gpu.shaders.has("river_sources") or not ctx.gpu.shaders["river_sources"].is_valid():
		return
	var tex_set := ctx.gpu.get_image_set("river_sources_textures", "river_sources",
		{0: "geo", 1: "climate", 2: "water_mask", 3: "river_flux"})
	ctx.gpu.dispatch("river_sources", tex_set, PGGPUContext.pack_push_constants([
		w, h, sea_level, precip_scale, polar_rows, 0, 0, 0,
	]), Vector3i(groups_x, groups_y, 1))


## Bloc push_constant (32 octets) : width, height, affluent_threshold,
## riviere_threshold, fleuve_threshold, 3 × padding. La sortie
## `river_type_out` est écrite dans ocean_reachable (texture réaffectée).
func _dispatch_river_type_assign(w: int, h: int, groups_x: int, groups_y: int, affluent_threshold: float, riviere_threshold: float, fleuve_threshold: float) -> void:
	if not ctx.gpu.shaders.has("river_type_assign") or not ctx.gpu.shaders["river_type_assign"].is_valid():
		push_warning("[Orchestrator] ⚠️ river_type_assign shader not ready, skipping")
		return
	var tex_set := ctx.gpu.get_image_set("river_type_assign_textures", "river_type_assign",
		{0: "river_flux", 1: "water_mask", 2: "ocean_reachable"})
	ctx.gpu.dispatch("river_type_assign", tex_set, PGGPUContext.pack_push_constants([
		w, h, affluent_threshold, riviere_threshold, fleuve_threshold, 0.0, 0.0, 0.0,
	]), Vector3i(groups_x, groups_y, 1))


## Bloc push_constant (16 octets) : width, height, 2 × padding.
func _dispatch_river_classify(w: int, h: int, groups_x: int, groups_y: int, atmosphere_type: int) -> void:
	if not ctx.gpu.shaders.has("river_classify") or not ctx.gpu.shaders["river_classify"].is_valid():
		push_warning("[Orchestrator] ⚠️ river_classify shader not ready, skipping")
		return
	# Set 0 : type de rivière promu (ocean_reachable), climat, biome de rivière.
	var tex_set := ctx.gpu.get_image_set("river_classify_textures", "river_classify",
		{0: "ocean_reachable", 1: "climate", 2: "river_biome_id"})

	# Set 2 : table des biomes de rivière (SSBO).
	var river_biomes_data = PGPlanetData.build_river_biomes_gpu_buffer(atmosphere_type, true)  # is_vegetation = true
	var river_ssbo = ctx.rd.storage_buffer_create(river_biomes_data.size(), river_biomes_data)
	if not river_ssbo.is_valid():
		push_error("[Orchestrator] ❌ Failed to create river biomes SSBO")
		return
	var ssbo_set := ctx.gpu.get_storage_set("river_classify_biomes", "river_classify", river_ssbo, 2)

	ctx.gpu.dispatch("river_classify", [tex_set, RID(), ssbo_set],
		PGGPUContext.pack_push_constants([w, h, 0, 0]), Vector3i(groups_x, groups_y, 1))

	ctx.gpu.release_rid(river_ssbo)

	print("  [Orchestrator] ✅ Rivières classifiées en biomes")
