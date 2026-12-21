class_name PGTiledPhaseGpuRunner
extends RefCounted

## GPU worker of the coarse + detail generation (lot L8). The authoritative
## monolithic pipeline has already run on the macro grid inside `context`; its
## textures stay resident and are sampled directly by the detail shaders. Only
## one tile (+ a one-cell halo) of 1 km² cells is resident at a time, so active
## VRAM is the macro working set plus a constant per-tile allocation.

const SHADERS := {
	"tiled_detail_field": "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_field.glsl",
	"tiled_detail_flow": "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_flow.glsl",
	"tiled_detail_categorical": "res://addons/planet_generator/runtime/shaders/compute/tiled_global/tiled_detail_categorical.glsl",
}

const HALO := 1
const HIST_BINS := 65536
const HIST_MIN_M := -4096.0
const HIST_BIN_M := 0.125
## Hurst exponent of the detail relief (amplitude ~ wavelength^H). 0.7 is the
## usual value for terrestrial topography at kilometre scales.
const DETAIL_HURST := 0.7
## Detail amplitude = floor + gain * local macro relief (metres).
const DETAIL_RELIEF_GAIN := 0.35
const DETAIL_LAND_FLOOR_M := 12.0
const DETAIL_OCEAN_FLOOR_M := 25.0
const LAPSE_RATE_C_PER_M := 0.0065
const RIVER_HALF_WIDTH_CELLS := 0.75
const CATEGORY_WARP_MACRO_CELLS := 0.45
const SHADE_STRENGTH := 1.0

## Layer name -> bytes per cell, in the order tiles are written.
const LAYERS := {
	"height": 4,
	"water_mask": 1,
	"climate": 16,
	"flow_direction": 1,
	"river_flux": 4,
	"biome_id": 4,
	"region_map": 4,
	"ocean_region_map": 4,
	"plates": 4,
	"resources": 4,
	"final_map": 4,
}

var context: PGGPUContext
var rd: RenderingDevice
var params: Dictionary
var fine_dimensions: Vector2i
var macro_dimensions: Vector2i
var factor := 1
var tile_size := PGPlanetGridContract.DEFAULT_TILE_SIZE
var height_shift := 0.0
var peak_active_bytes := 0
var _histogram: RID
var _tile_textures: Dictionary = {}
var _cleaned_up := false
var _ready := false

func _init(generation_params: Dictionary, macro_context: PGGPUContext,
		layout: Dictionary, configured_tile_size: int) -> void:
	params = generation_params.duplicate(true)
	context = macro_context
	fine_dimensions = layout["fine_dimensions"]
	macro_dimensions = layout["macro_dimensions"]
	factor = int(layout["factor"])
	tile_size = configured_tile_size
	if context == null or context.rd == null:
		return
	rd = context.rd
	for shader_name in SHADERS.keys():
		if not context.load_compute_shader(SHADERS[shader_name], shader_name):
			push_error("Unable to load tiled detail shader: " + shader_name)
			return
	for required in ["geo", "climate", "water_mask", "flow_direction", "river_flux",
			"biome_id", "region_map", "ocean_region_map", "plates", "resources", "final_map"]:
		if not context.textures.has(required) or not (context.textures[required] as RID).is_valid():
			push_error("Macro texture missing for tiled detail: " + required)
			return
	var zeros := PackedByteArray()
	zeros.resize(HIST_BINS * 4)
	_histogram = rd.storage_buffer_create(zeros.size(), zeros)
	if not _allocate_tile_textures():
		return
	_ready = true

## Rangées macro ouvertes au drainage à chaque pôle, identiques à celles de
## la simulation macro (bande physique de PGHydrologySolver).
func polar_outlet_rows() -> int:
	return PGHydrologySolver.polar_outlet_rows(macro_dimensions.y, float(params.get("planet_radius", 150.0)))

func is_ready() -> bool:
	return _ready and not _cleaned_up and rd != null

## Bytes allocated for one tile working set (constant during the detail pass).
func tile_working_bytes() -> int:
	var total := 0
	for name in _tile_textures.keys():
		var entry: Dictionary = _tile_textures[name]
		total += int(entry["bytes"])
	return total + HIST_BINS * 4

# --- Ocean ratio ------------------------------------------------------------

func reset_histogram() -> void:
	var zeros := PackedByteArray()
	zeros.resize(HIST_BINS * 4)
	rd.buffer_update(_histogram, 0, zeros.size(), zeros)

## Fraction of macro cells strictly below sea level, measured with the same
## histogram (detail disabled, factor 1: the height is the macro value).
func macro_below_sea_fraction() -> float:
	reset_histogram()
	var saved_shift := height_shift
	height_shift = 0.0
	_dispatch_field(Vector2i.ZERO, macro_dimensions, 0, true)
	height_shift = saved_shift
	var data := context.read_buffer(_histogram, 0, HIST_BINS * 4, "tiled_macro_histogram")
	var below := 0
	var total := 0
	var zero_bin := int(round(-HIST_MIN_M / HIST_BIN_M))
	for i in range(HIST_BINS):
		var count := data.decode_u32(i * 4)
		total += count
		if i < zero_bin:
			below += count
	return float(below) / float(maxi(total, 1))

func accumulate_histogram(descriptor: Dictionary, cancel_token: PGGenerationCancelToken) -> bool:
	if cancel_token.is_cancelled() or not is_ready():
		return false
	var core: Rect2i = descriptor["core"]
	_dispatch_field(core.position, core.size, 0)
	return true

## Reads the global histogram and returns the shift (metres) that makes the
## fraction of fine cells below sea level equal to target_fraction.
func solve_height_shift(target_fraction: float, total_cells: int) -> Dictionary:
	var data := context.read_buffer(_histogram, 0, HIST_BINS * 4, "tiled_ocean_histogram")
	var target := int(round(clampf(target_fraction, 0.0, 1.0) * float(total_cells)))
	var cumulative := 0
	var counted := 0
	var bin_index := HIST_BINS
	for i in range(HIST_BINS):
		counted += data.decode_u32(i * 4)
	for i in range(HIST_BINS):
		if cumulative >= target:
			bin_index = i
			# Keep the bin edge closest to the target count.
			var previous := cumulative - data.decode_u32((i - 1) * 4) if i > 0 else cumulative
			if i > 0 and target - previous < cumulative - target:
				bin_index = i - 1
				cumulative = previous
			break
		cumulative += data.decode_u32(i * 4)
	# Cells strictly below HIST_MIN + bin_index * BIN number `cumulative`.
	height_shift = HIST_MIN_M + float(bin_index) * HIST_BIN_M
	return {
		"height_shift_m": height_shift,
		"target_cells": target,
		"cells_below_after_shift": cumulative,
		"histogram_cells": counted,
		"bin_size_m": HIST_BIN_M,
	}

# --- Detail tile ------------------------------------------------------------

func generate_tile(descriptor: Dictionary, cancel_token: PGGenerationCancelToken) -> Dictionary:
	if cancel_token.is_cancelled() or not is_ready():
		return {}
	var core: Rect2i = descriptor["core"]
	var geometry := PGPlanetGridContract.tile_rect_with_halo(
		descriptor["tile"], fine_dimensions, HALO, tile_size
	)
	var sample_origin: Vector2i = geometry["sample_origin"]
	var sample_size: Vector2i = geometry["sample_size"]
	var crop: Vector2i = geometry["crop_offset"]
	_dispatch_field(sample_origin, sample_size, 1)
	_dispatch_flow(sample_origin, sample_size, crop, core.size)
	_dispatch_categorical(sample_origin, sample_size, crop, core.size)
	context.sync_for_cpu("tiled_detail_readback")
	var result := {}
	result["height"] = _read_crop("field_height", 4, crop, core.size)
	result["climate"] = _read_crop("field_climate", 16, crop, core.size)
	for spec in [
		["water_mask", "final_water", 1], ["flow_direction", "flow", 1],
		["river_flux", "flux", 4], ["biome_id", "biome", 4], ["region_map", "region", 4],
		["ocean_region_map", "ocean_region", 4], ["plates", "plate", 4],
		["resources", "resources", 4], ["final_map", "color", 4],
	]:
		result[str(spec[0])] = _read_crop(str(spec[1]), int(spec[2]), Vector2i.ZERO, core.size)
	return result

func cleanup() -> void:
	if _cleaned_up:
		return
	_cleaned_up = true
	if context != null and rd != null:
		context.sync_for_cpu("tiled_runner_cleanup")
		for name in _tile_textures.keys():
			var rid: RID = (_tile_textures[name] as Dictionary)["rid"]
			if rid.is_valid():
				context.release_rid(rid)
		if _histogram.is_valid():
			context.release_rid(_histogram)
	_tile_textures.clear()
	_histogram = RID()
	rd = null
	context = null

# --- Internals --------------------------------------------------------------

func _allocate_tile_textures() -> bool:
	var sample_edge := tile_size + HALO * 2
	var specs := [
		["field_height", RenderingDevice.DATA_FORMAT_R32_SFLOAT, 4, sample_edge],
		["field_water", RenderingDevice.DATA_FORMAT_R8_UINT, 1, sample_edge],
		["field_climate", RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT, 16, sample_edge],
		["flow", RenderingDevice.DATA_FORMAT_R8_UINT, 1, tile_size],
		["flux", RenderingDevice.DATA_FORMAT_R32_SFLOAT, 4, tile_size],
		["final_water", RenderingDevice.DATA_FORMAT_R8_UINT, 1, tile_size],
		["biome", RenderingDevice.DATA_FORMAT_R32_UINT, 4, tile_size],
		["region", RenderingDevice.DATA_FORMAT_R32_UINT, 4, tile_size],
		["ocean_region", RenderingDevice.DATA_FORMAT_R32_UINT, 4, tile_size],
		["plate", RenderingDevice.DATA_FORMAT_R32_UINT, 4, tile_size],
		["resources", RenderingDevice.DATA_FORMAT_R8G8B8A8_UINT, 4, tile_size],
		["color", RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, 4, tile_size],
	]
	for spec in specs:
		var edge := int(spec[3])
		var format := RDTextureFormat.new()
		format.width = edge
		format.height = edge
		format.format = int(spec[1])
		format.usage_bits = (
			RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
			| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
			| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
		)
		var rid := rd.texture_create(format, RDTextureView.new())
		if not rid.is_valid():
			push_error("Unable to allocate tiled detail texture " + str(spec[0]))
			return false
		_tile_textures[str(spec[0])] = {"rid": rid, "edge": edge, "bytes": edge * edge * int(spec[2])}
	peak_active_bytes = tile_working_bytes()
	return true

func _tex(name: String) -> RID:
	return (_tile_textures[name] as Dictionary)["rid"]

func _macro(name: String) -> RID:
	return context.textures[name]

func _dispatch_field(origin: Vector2i, size: Vector2i, mode: int, macro_only: bool = false) -> void:
	var grid := macro_dimensions if macro_only else fine_dimensions
	var grid_factor := 1 if macro_only else factor
	var detail_scale := 0.0 if macro_only else 1.0
	var uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, _macro("geo")),
		PGGPUContext.image_uniform(1, _macro("climate")),
		PGGPUContext.image_uniform(2, _macro("water_mask")),
		PGGPUContext.image_uniform(3, _tex("field_height")),
		PGGPUContext.image_uniform(4, _tex("field_water")),
		PGGPUContext.image_uniform(5, _tex("field_climate")),
		PGGPUContext.storage_buffer_uniform(6, _histogram),
	]
	var ubo := PackedByteArray()
	ubo.resize(96)
	ubo.encode_u32(0, size.x); ubo.encode_u32(4, size.y)
	ubo.encode_u32(8, grid.x); ubo.encode_u32(12, grid.y)
	ubo.encode_s32(16, origin.x); ubo.encode_s32(20, origin.y)
	ubo.encode_u32(24, macro_dimensions.x); ubo.encode_u32(28, macro_dimensions.y)
	ubo.encode_u32(32, grid_factor); ubo.encode_u32(36, int(params.get("seed", 0)) & 0xFFFFFFFF)
	ubo.encode_u32(40, mode); ubo.encode_u32(44, HIST_BINS)
	ubo.encode_float(48, float(params.get("planet_radius", 150.0)))
	ubo.encode_float(52, float(params.get("sea_level", 0.0)))
	ubo.encode_float(56, height_shift); ubo.encode_float(60, DETAIL_HURST)
	ubo.encode_float(64, HIST_MIN_M); ubo.encode_float(68, HIST_BIN_M)
	ubo.encode_float(72, LAPSE_RATE_C_PER_M); ubo.encode_float(76, DETAIL_RELIEF_GAIN * detail_scale)
	ubo.encode_float(80, DETAIL_LAND_FLOOR_M * detail_scale)
	ubo.encode_float(84, DETAIL_OCEAN_FLOOR_M * detail_scale)
	_run("tiled_detail_field", uniforms, ubo, size)

func _dispatch_flow(origin: Vector2i, size: Vector2i, crop: Vector2i, core_size: Vector2i) -> void:
	var uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, _tex("field_height")),
		PGGPUContext.image_uniform(1, _tex("field_water")),
		PGGPUContext.image_uniform(2, _tex("field_climate")),
		PGGPUContext.image_uniform(3, _macro("flow_direction")),
		PGGPUContext.image_uniform(4, _macro("river_flux")),
		PGGPUContext.image_uniform(5, _macro("water_mask")),
		PGGPUContext.image_uniform(6, _tex("flow")),
		PGGPUContext.image_uniform(7, _tex("flux")),
		PGGPUContext.image_uniform(8, _tex("final_water")),
	]
	var ubo := PackedByteArray()
	ubo.resize(64)
	ubo.encode_u32(0, size.x); ubo.encode_u32(4, size.y)
	ubo.encode_u32(8, fine_dimensions.x); ubo.encode_u32(12, fine_dimensions.y)
	ubo.encode_s32(16, origin.x); ubo.encode_s32(20, origin.y)
	ubo.encode_u32(24, macro_dimensions.x); ubo.encode_u32(28, macro_dimensions.y)
	ubo.encode_u32(32, factor); ubo.encode_u32(36, core_size.x)
	ubo.encode_u32(40, core_size.y); ubo.encode_u32(44, polar_outlet_rows())
	ubo.encode_s32(48, crop.x); ubo.encode_s32(52, crop.y)
	# Flux en précipitation × km², comme l'hydrologie macro (lot L11).
	ubo.encode_float(56, maxf(float(params.get("river_precip_scale", 1.0)), 0.0)
		* PGPlanetGridContract.effective_cell_area_km2(float(params.get("planet_radius", 150.0)), fine_dimensions))
	ubo.encode_float(60, RIVER_HALF_WIDTH_CELLS)
	_run("tiled_detail_flow", uniforms, ubo, core_size)

func _dispatch_categorical(origin: Vector2i, size: Vector2i, crop: Vector2i, core_size: Vector2i) -> void:
	var uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, _tex("field_height")),
		PGGPUContext.image_uniform(1, _tex("final_water")),
		PGGPUContext.image_uniform(2, _macro("water_mask")),
		PGGPUContext.image_uniform(3, _macro("biome_id")),
		PGGPUContext.image_uniform(4, _macro("region_map")),
		PGGPUContext.image_uniform(5, _macro("ocean_region_map")),
		PGGPUContext.image_uniform(6, _macro("plates")),
		PGGPUContext.image_uniform(7, _macro("resources")),
		PGGPUContext.image_uniform(8, _macro("final_map")),
		PGGPUContext.image_uniform(9, _tex("biome")),
		PGGPUContext.image_uniform(10, _tex("region")),
		PGGPUContext.image_uniform(11, _tex("ocean_region")),
		PGGPUContext.image_uniform(12, _tex("plate")),
		PGGPUContext.image_uniform(13, _tex("resources")),
		PGGPUContext.image_uniform(14, _tex("color")),
	]
	var ubo := PackedByteArray()
	ubo.resize(80)
	ubo.encode_u32(0, size.x); ubo.encode_u32(4, size.y)
	ubo.encode_u32(8, fine_dimensions.x); ubo.encode_u32(12, fine_dimensions.y)
	ubo.encode_s32(16, origin.x); ubo.encode_s32(20, origin.y)
	ubo.encode_u32(24, macro_dimensions.x); ubo.encode_u32(28, macro_dimensions.y)
	ubo.encode_u32(32, factor); ubo.encode_u32(36, int(params.get("seed", 0)) & 0xFFFFFFFF)
	ubo.encode_u32(40, core_size.x); ubo.encode_u32(44, core_size.y)
	ubo.encode_s32(48, crop.x); ubo.encode_s32(52, crop.y)
	ubo.encode_float(56, float(params.get("planet_radius", 150.0)))
	ubo.encode_float(60, CATEGORY_WARP_MACRO_CELLS)
	ubo.encode_float(64, SHADE_STRENGTH)
	_run("tiled_detail_categorical", uniforms, ubo, core_size)

func _run(shader_name: String, uniforms: Array[RDUniform], ubo: PackedByteArray, size: Vector2i) -> void:
	var texture_set := rd.uniform_set_create(uniforms, context.shaders[shader_name], 0)
	var buffer := rd.uniform_buffer_create(ubo.size(), ubo)
	var param_set := rd.uniform_set_create(
		[PGGPUContext.uniform_buffer_uniform(0, buffer)], context.shaders[shader_name], 1
	)
	context.dispatch(shader_name, [texture_set, param_set], PackedByteArray(),
		PGGPUContext.groups_for(size))
	context.release_rid(texture_set)
	context.release_rid(param_set)
	context.release_rid(buffer)

func _read_crop(name: String, bytes_per_cell: int, offset: Vector2i, size: Vector2i) -> PackedByteArray:
	var entry: Dictionary = _tile_textures[name]
	var edge := int(entry["edge"])
	var data := rd.texture_get_data(entry["rid"], 0)
	if offset == Vector2i.ZERO and size.x == edge and size.y == edge:
		return data
	var output := PackedByteArray()
	var row_bytes := size.x * bytes_per_cell
	for y in range(size.y):
		var src := ((y + offset.y) * edge + offset.x) * bytes_per_cell
		output.append_array(data.slice(src, src + row_bytes))
	return output
