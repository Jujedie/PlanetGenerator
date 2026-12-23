extends RefCounted
## Phase « OUTILS COMMUNS AUX RÉGIONS TERRESTRES ET OCÉANIQUES » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


func _measure_partition_sizes_from_data(
	raw: PackedByteArray,
	target_cells: float,
) -> Dictionary:
	var counts: Dictionary = {}
	for offset in range(0, raw.size(), 4):
		var region_id := raw.decode_u32(offset)
		if region_id == 0xFFFFFFFF:
			continue
		counts[region_id] = int(counts.get(region_id, 0)) + 1
	var sizes: Array[int] = []
	for size in counts.values():
		sizes.append(int(size))
	return _measure_partition_sizes_from_sizes(sizes, target_cells)


func _measure_partition_sizes_from_sizes(
	raw_sizes: Array,
	target_cells: float,
) -> Dictionary:
	var sizes: Array[int] = []
	var total_cells := 0
	for raw_size in raw_sizes:
		var cell_count := int(raw_size)
		if cell_count <= 0:
			continue
		sizes.append(cell_count)
		total_cells += cell_count
	sizes.sort()
	if sizes.is_empty():
		return {}
	var outlier_threshold := maxi(int(ceil(target_cells * 4.0)), 1)
	var outlier_count := 0
	for size in sizes:
		if size > outlier_threshold:
			outlier_count += 1
	return {
		"count": sizes.size(),
		"cells": total_cells,
		"target_cells": target_cells,
		"mean": float(total_cells) / float(sizes.size()),
		"minimum": sizes[0],
		"p05": _partition_percentile(sizes, 0.05),
		"p10": _partition_percentile(sizes, 0.10),
		"median": _partition_percentile(sizes, 0.50),
		"p75": _partition_percentile(sizes, 0.75),
		"p90": _partition_percentile(sizes, 0.90),
		"p95": _partition_percentile(sizes, 0.95),
		"p99": _partition_percentile(sizes, 0.99),
		"maximum": sizes[sizes.size() - 1],
		"extreme_outlier_threshold": outlier_threshold,
		"extreme_outliers": outlier_count,
	}


func _partition_percentile(sorted_sizes: Array[int], percentile: float) -> int:
	var index := clampi(
		int(floor(float(sorted_sizes.size() - 1) * percentile)),
		0,
		sorted_sizes.size() - 1
	)
	return sorted_sizes[index]


func _measure_normalized_partition_stats(
		normalization: Dictionary, normalized_data: PackedByteArray,
		target_cells: float
	) -> Dictionary:
	# normalize() can legitimately return a non-empty metadata dictionary with an
	# empty partition_sizes array (for example when the active mask contains no
	# measurable component). In that case, measure the authoritative normalized
	# ID bytes before declaring that no partition exists.
	var stats: Dictionary = {}
	if not normalization.is_empty():
		stats = _measure_partition_sizes_from_sizes(
			normalization.get("partition_sizes", []), target_cells
		)
	if not stats.has("count"):
		stats = _measure_partition_sizes_from_data(normalized_data, target_cells)
	return stats


func _print_partition_stats(label: String, stats: Dictionary) -> void:
	# Timing/normalization metadata may be appended even when no statistical
	# payload exists. Test the required core field rather than Dictionary.is_empty().
	if not stats.has("count") or int(stats.get("count", 0)) <= 0:
		print("  ⚠️ ", label, " : aucune zone mesurable")
		return
	print(
		"  ", label, " : n=", stats.get("count", 0),
		" | moyenne=", snappedf(float(stats.get("mean", 0.0)), 0.01),
		" | médiane=", stats.get("median", 0),
		" | min/max=", stats.get("minimum", 0), "/", stats.get("maximum", 0),
		" | p90/p95/p99=", stats.get("p90", 0), "/", stats.get("p95", 0), "/", stats.get("p99", 0),
		" | extrêmes >", stats.get("extreme_outlier_threshold", 0),
		": ", stats.get("extreme_outliers", 0)
	)


func _create_growth_convergence_resources(
		shader_name: String, groups_x: int, groups_y: int) -> Dictionary:
	var group_count := maxi(groups_x * groups_y, 1)
	var initial_data := PackedByteArray()
	# Trois segments d'un uvec2 par groupe : état lu par le CPU, puis groupes
	# changés aux passes paires et impaires (common/active_tiles.glslinc).
	initial_data.resize(group_count * 24)
	initial_data.fill(0)
	var buffer := ctx.rd.storage_buffer_create(initial_data.size(), initial_data)
	if not buffer.is_valid():
		push_error("[Orchestrator] Impossible de créer le buffer de convergence administrative")
		return {}

	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = 0
	uniform.add_id(buffer)
	var uniform_set := ctx.rd.uniform_set_create([uniform], ctx.gpu.shaders[shader_name], 1)
	if not uniform_set.is_valid():
		ctx.gpu.release_rid(buffer)
		push_error("[Orchestrator] Impossible de créer le set de convergence administrative")
		return {}
	return {
		"buffer": buffer,
		"set": uniform_set,
		"group_count": group_count,
	}


func _release_growth_convergence_resources(resources: Dictionary) -> void:
	if resources.is_empty():
		return
	var uniform_set: RID = resources.get("set", RID())
	var buffer: RID = resources.get("buffer", RID())
	ctx.gpu.release_rid(uniform_set)
	ctx.gpu.release_rid(buffer)


func _read_growth_batch_status(
		stats_buffer: RID, group_count: int, sync_reason: String) -> Dictionary:
	if not stats_buffer.is_valid():
		return {"changed": true, "unassigned": -1}
	# This is the only synchronization introduced by early convergence. The
	# transfer is one uvec2 per 16x16 workgroup (64 KiB at 2048x1024), not a full
	# region texture readback.
	# read_buffer() synchronise puis lit, en préservant les horodatages GPU.
	var byte_count := group_count * 8
	var flags := ctx.gpu.read_buffer(stats_buffer, 0, byte_count, sync_reason)
	if flags.size() != byte_count:
		return {"changed": true, "unassigned": -1}
	# Native bulk reinterpretation is substantially cheaper than two byte-array
	# decode calls per workgroup on 4K/8K maps. Values are at most 256 per group,
	# so signed PackedInt32 storage is equivalent here.
	var values := flags.to_int32_array()
	var changed := false
	var unassigned := 0
	for value_index in range(0, values.size(), 2):
		changed = changed or values[value_index] != 0
		unassigned += int(values[value_index + 1])
	return {"changed": changed, "unassigned": unassigned}
