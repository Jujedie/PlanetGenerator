class_name PGCartographicRenderer
extends RefCounted

## Intensité des isolignes (miroir de export_cartography.glsl).
const MAJOR_CONTOUR_MIX := 0.55
const MINOR_CONTOUR_MIX := 0.32
const WATER_MAJOR_CONTOUR_SHADE := 0.82

## Cartographic output renderer. It never mutates physical simulation buffers.
## render_full_map is the CPU reference (also used on haloed tile data by the
## tiled path); render_full_map_gpu applies the same pixel rules in
## export_cartography.glsl and is the normal export path.

const GPU_SHADER_PATH := "res://addons/planet_generator/runtime/shaders/compute/export/export_cartography.glsl"
const GPU_SHADER_NAME := "export_cartography"
const _GPU_PALETTE_HEADER_ENTRIES := 7

const VIEW_PLANET := "planet"
const VIEW_REGIONAL := "regional"
const VIEW_LOCAL := "local"

static func contour_intervals(view: String) -> Vector2:
	match view:
		VIEW_LOCAL:
			return Vector2(5.0, 25.0)
		VIEW_REGIONAL:
			return Vector2(50.0, 250.0)
		_:
			return Vector2(250.0, 1000.0)

static func line_width(view: String) -> int:
	match view:
		VIEW_LOCAL:
			return 2
		VIEW_REGIONAL:
			return 1
		_:
			return 1

static func render_full_map(geo_data: PackedByteArray, water_data: PackedByteArray,
		biome_data: PackedByteArray, dimensions: Vector2i, radius_km: float,
		sea_level: float, palette: PGCartographicPalette,
		options: Dictionary = {}) -> Dictionary:
	var pixel_count := dimensions.x * dimensions.y
	if geo_data.size() != pixel_count * 16 or water_data.size() != pixel_count:
		return {}
	var has_biome := biome_data.size() == pixel_count * 4
	var view := str(options.get("view", VIEW_PLANET))
	var intervals := contour_intervals(view)
	var waterless_surface := bool(options.get("waterless_surface", false))
	var waterless_min := float(options.get("waterless_min_elevation", INF))
	var waterless_max := float(options.get("waterless_max_elevation", -INF))
	if waterless_surface and (
		not is_finite(waterless_min)
		or not is_finite(waterless_max)
		or waterless_max <= waterless_min
	):
		waterless_min = INF
		waterless_max = -INF
		for index in range(pixel_count):
			var relative_height := geo_data.decode_float(index * 16) - sea_level
			waterless_min = minf(waterless_min, relative_height)
			waterless_max = maxf(waterless_max, relative_height)
	var output := PackedByteArray()
	output.resize(pixel_count * 4)
	var label_placements: Array = []

	for y in range(dimensions.y):
		for x in range(dimensions.x):
			var index := y * dimensions.x + x
			var height_m := geo_data.decode_float(index * 16)
			var water_type := int(water_data[index])
			var palette_height := height_m
			if waterless_surface:
				palette_height = _waterless_palette_elevation(
					height_m - sea_level, waterless_min, waterless_max
				)
			var color := _base_color(palette_height, water_type, palette, sea_level)
			if water_type == 0:
				var shade := _hillshade(geo_data, x, y, dimensions, radius_km)
				var strength := palette.hillshade_strength
				color = color * lerpf(1.0 - strength, 1.0 + strength * 0.55, shade)
				if has_biome:
					var biome_id := int(biome_data.decode_u32(index * 4))
					color = _modulate_biome(color, biome_id, palette.biome_modulation_strength)

			var contour_kind := _contour_kind(geo_data, x, y, dimensions,
				height_m, water_type, sea_level, intervals,
				waterless_surface, waterless_min)
			if water_type != 0:
				# En mer, seulement les isobathes majeures, en bleu assombri :
				# les mineures couvraient l'océan de hachures.
				if contour_kind == 2:
					color = color * WATER_MAJOR_CONTOUR_SHADE
			elif contour_kind == 2:
				color = color.lerp(palette.major_contour, MAJOR_CONTOUR_MIX)
			elif contour_kind == 1:
				color = color.lerp(palette.minor_contour, MINOR_CONTOUR_MIX)
			if _is_coast(water_data, x, y, dimensions):
				color = color.lerp(palette.coastline, 0.82)
			_write_color(output, index * 4, color)

	for marker_value in options.get("markers", []):
		if not marker_value is Dictionary:
			continue
		var marker: Dictionary = marker_value
		var lon := deg_to_rad(float(marker.get("longitude_deg", 0.0)))
		var lat := deg_to_rad(float(marker.get("latitude_deg", 0.0)))
		var cell := PGPlanetGridContract.world_to_global_cell(lon, lat, dimensions)
		_draw_marker(output, dimensions, cell, palette.marker, line_width(view))
		label_placements.append({
			"text": str(marker.get("label", "")),
			"cell": cell,
			"longitude_deg": float(marker.get("longitude_deg", 0.0)),
			"latitude_deg": float(marker.get("latitude_deg", 0.0)),
		})

	return {
		"image": Image.create_from_data(dimensions.x, dimensions.y, false, Image.FORMAT_RGBA8, output),
		"labels": label_placements,
		"palette": palette.name,
		"palette_version": palette.version,
		"view": view,
		"minor_contour_m": intervals.x,
		"major_contour_m": intervals.y,
	}

## GPU version of render_full_map. Reads geo, water_mask and (optionally)
## biome_id directly from the simulation textures, so no 16-byte-per-cell geo
## readback is needed. Returns {} when the shader or a required texture is
## missing; the caller then falls back to the CPU reference.
static func render_full_map_gpu(gpu: PGGPUContext, radius_km: float,
		sea_level: float, palette: PGCartographicPalette,
		options: Dictionary = {}) -> Dictionary:
	if gpu == null or gpu.rd == null:
		return {}
	if not gpu.pipelines.has(GPU_SHADER_NAME) or not gpu.shaders.has(GPU_SHADER_NAME):
		return {}
	for texture_name in ["geo", "water_mask"]:
		if not gpu.textures.has(texture_name) or not gpu.textures[texture_name].is_valid():
			return {}
	var rd := gpu.rd
	var geo_format := rd.texture_get_format(gpu.textures["geo"])
	var dimensions := Vector2i(geo_format.width, geo_format.height)
	var view := str(options.get("view", VIEW_PLANET))
	var intervals := contour_intervals(view)
	var waterless_surface := bool(options.get("waterless_surface", false))
	var waterless_min := float(options.get("waterless_min_elevation", INF))
	var waterless_max := float(options.get("waterless_max_elevation", -INF))
	if waterless_surface and (
		not is_finite(waterless_min)
		or not is_finite(waterless_max)
		or waterless_max <= waterless_min
	):
		# Rare path (topography stage skipped): derive the dry relief range once.
		var geo_data := gpu.readback_texture_raw("geo")
		var range_values := _relative_height_range(geo_data, sea_level)
		waterless_min = range_values.x
		waterless_max = range_values.y
	if not is_finite(waterless_min) or not is_finite(waterless_max):
		waterless_min = 0.0
		waterless_max = 0.0

	var has_biome: bool = gpu.textures.has("biome_id") and gpu.textures["biome_id"].is_valid()
	var temporaries: Array[RID] = []
	var biome_rid: RID
	if has_biome:
		biome_rid = gpu.textures["biome_id"]
	else:
		# The shader always declares the binding; give it a 1x1 placeholder.
		var placeholder_format := RDTextureFormat.new()
		placeholder_format.width = 1
		placeholder_format.height = 1
		placeholder_format.format = PGGPUContext.FORMAT_R32UI
		placeholder_format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		biome_rid = rd.texture_create(placeholder_format, RDTextureView.new())
		temporaries.append(biome_rid)
	var output_format := RDTextureFormat.new()
	output_format.width = dimensions.x
	output_format.height = dimensions.y
	output_format.format = PGGPUContext.FORMAT_RGBA8
	output_format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	)
	var output_rid := rd.texture_create(output_format, RDTextureView.new())
	if not output_rid.is_valid() or not biome_rid.is_valid():
		for rid in temporaries:
			gpu.release_rid(rid)
		gpu.release_rid(output_rid)
		return {}

	var shader: RID = gpu.shaders[GPU_SHADER_NAME]
	var texture_set := rd.uniform_set_create([
		gpu.create_texture_uniform(0, gpu.textures["geo"]),
		gpu.create_texture_uniform(1, gpu.textures["water_mask"]),
		gpu.create_texture_uniform(2, biome_rid),
		gpu.create_texture_uniform(3, output_rid),
	], shader, 0)
	var palette_bytes := _build_gpu_palette_buffer(
		palette, sea_level, radius_km, intervals, waterless_min, waterless_max
	)
	var palette_buffer := rd.storage_buffer_create(palette_bytes.size(), palette_bytes)
	var palette_uniform := RDUniform.new()
	palette_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	palette_uniform.binding = 0
	palette_uniform.add_id(palette_buffer)
	var palette_set := rd.uniform_set_create([palette_uniform], shader, 1)
	var image: Image = null
	if texture_set.is_valid() and palette_set.is_valid():
		var push := PackedByteArray()
		push.resize(16)
		push.encode_u32(0, dimensions.x)
		push.encode_u32(4, dimensions.y)
		push.encode_u32(8, palette.terrain_stops.size())
		push.encode_u32(12, (1 if waterless_surface else 0) | (2 if has_biome else 0))
		var compute_list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(compute_list, gpu.pipelines[GPU_SHADER_NAME])
		rd.compute_list_bind_uniform_set(compute_list, texture_set, 0)
		rd.compute_list_bind_uniform_set(compute_list, palette_set, 1)
		rd.compute_list_set_push_constant(compute_list, push, push.size())
		rd.compute_list_dispatch(compute_list, ceili(dimensions.x / 16.0), ceili(dimensions.y / 16.0), 1)
		rd.compute_list_end()
		gpu.submit_gpu_work()
		gpu.sync_for_cpu("export_readback:cartography")
		var data := rd.texture_get_data(output_rid, 0)
		if data.size() == dimensions.x * dimensions.y * 4:
			image = Image.create_from_data(dimensions.x, dimensions.y, false, Image.FORMAT_RGBA8, data)
	# Uniform sets first: freeing a referenced resource invalidates its set.
	gpu.release_rid(texture_set)
	gpu.release_rid(palette_set)
	gpu.release_rid(palette_buffer)
	gpu.release_rid(output_rid)
	for rid in temporaries:
		gpu.release_rid(rid)
	if image == null:
		return {}

	var label_placements := _draw_markers_on_image(image, dimensions, palette, view,
		options.get("markers", []))
	return {
		"image": image,
		"labels": label_placements,
		"palette": palette.name,
		"palette_version": palette.version,
		"view": view,
		"minor_contour_m": intervals.x,
		"major_contour_m": intervals.y,
		"renderer": "gpu",
	}

static func _relative_height_range(geo_data: PackedByteArray, sea_level: float) -> Vector2:
	var minimum := INF
	var maximum := -INF
	for index in range(geo_data.size() / 16):
		var relative_height := geo_data.decode_float(index * 16) - sea_level
		minimum = minf(minimum, relative_height)
		maximum = maxf(maximum, relative_height)
	return Vector2(minimum, maximum)

static func _build_gpu_palette_buffer(palette: PGCartographicPalette, sea_level: float,
		radius_km: float, intervals: Vector2, waterless_min: float,
		waterless_max: float) -> PackedByteArray:
	if palette.terrain_stops.is_empty():
		palette._set_fallback_stops()
	var entries: Array = [
		[palette.saltwater.r, palette.saltwater.g, palette.saltwater.b, palette.hillshade_strength],
		[palette.freshwater.r, palette.freshwater.g, palette.freshwater.b, palette.biome_modulation_strength],
		[palette.coastline.r, palette.coastline.g, palette.coastline.b, 0.0],
		[palette.minor_contour.r, palette.minor_contour.g, palette.minor_contour.b, 0.0],
		[palette.major_contour.r, palette.major_contour.g, palette.major_contour.b, 0.0],
		[sea_level, radius_km, intervals.x, intervals.y],
		[waterless_min, waterless_max, 0.0, 0.0],
	]
	assert(entries.size() == _GPU_PALETTE_HEADER_ENTRIES)
	for stop in palette.terrain_stops:
		var stop_color: Color = stop[1]
		entries.append([float(stop[0]), stop_color.r, stop_color.g, stop_color.b])
	var bytes := PackedByteArray()
	bytes.resize(entries.size() * 16)
	for i in range(entries.size()):
		for c in range(4):
			bytes.encode_float(i * 16 + c * 4, float(entries[i][c]))
	return bytes

static func _draw_markers_on_image(image: Image, dimensions: Vector2i,
		palette: PGCartographicPalette, view: String, markers: Array) -> Array:
	var label_placements: Array = []
	if markers.is_empty():
		return label_placements
	var output := image.get_data()
	for marker_value in markers:
		if not marker_value is Dictionary:
			continue
		var marker: Dictionary = marker_value
		var lon := deg_to_rad(float(marker.get("longitude_deg", 0.0)))
		var lat := deg_to_rad(float(marker.get("latitude_deg", 0.0)))
		var cell := PGPlanetGridContract.world_to_global_cell(lon, lat, dimensions)
		_draw_marker(output, dimensions, cell, palette.marker, line_width(view))
		label_placements.append({
			"text": str(marker.get("label", "")),
			"cell": cell,
			"longitude_deg": float(marker.get("longitude_deg", 0.0)),
			"latitude_deg": float(marker.get("latitude_deg", 0.0)),
		})
	image.set_data(dimensions.x, dimensions.y, false, Image.FORMAT_RGBA8, output)
	return label_placements

static func render_grid_overlay(dimensions: Vector2i, palette: PGCartographicPalette,
		options: Dictionary = {}) -> Dictionary:
	var pixel_count := dimensions.x * dimensions.y
	var output := PackedByteArray()
	output.resize(pixel_count * 4)
	var view := str(options.get("view", VIEW_PLANET))
	var alpha := clampi(int(options.get("alpha", 166)), 0, 255)
	if view != VIEW_LOCAL and pixel_count > 0:
		# A meridian depends only on the column and a parallel only on the row
		# (see _is_coordinate_grid), so build two template rows once and copy
		# them instead of testing every pixel.
		var grid_pixel := PackedByteArray()
		grid_pixel.resize(4)
		_write_color(grid_pixel, 0, palette.grid, alpha)
		var meridian_row := PackedByteArray()
		meridian_row.resize(dimensions.x * 4)
		var full_row := PackedByteArray()
		full_row.resize(dimensions.x * 4)
		for x in range(dimensions.x):
			full_row.encode_u32(x * 4, grid_pixel.decode_u32(0))
			if _is_meridian_column(x, dimensions, view):
				meridian_row.encode_u32(x * 4, grid_pixel.decode_u32(0))
		output.clear()
		for y in range(dimensions.y):
			output.append_array(full_row if _is_parallel_row(y, dimensions, view) else meridian_row)
	return {
		"image": Image.create_from_data(dimensions.x, dimensions.y, false, Image.FORMAT_RGBA8, output),
		"view": view,
		"palette": palette.name,
		"palette_version": palette.version,
		"alpha": alpha,
	}


static func _base_color(height_m: float, water_type: int,
		palette: PGCartographicPalette, sea_level: float) -> Color:
	if water_type == 1:
		# Bathymétrie en teintes de la palette (bleus plus sombres en profondeur).
		return palette.color_for_elevation(minf(height_m - sea_level, -1.0))
	if water_type == 2:
		return palette.freshwater
	return palette.color_for_elevation(height_m)


static func _waterless_palette_elevation(relative_height: float,
		minimum_height: float, maximum_height: float) -> float:
	var normalized := clampf(
		(relative_height - minimum_height) / maxf(maximum_height - minimum_height, 1.0),
		0.0,
		1.0
	)
	return lerpf(20.0, 6000.0, pow(normalized, 0.88))

static func _height(geo_data: PackedByteArray, x: int, y: int,
		dimensions: Vector2i) -> float:
	var px := posmod(x, dimensions.x)
	var py := clampi(y, 0, dimensions.y - 1)
	return geo_data.decode_float((py * dimensions.x + px) * 16)

static func _hillshade(geo_data: PackedByteArray, x: int, y: int,
		dimensions: Vector2i, radius_km: float) -> float:
	var lon_lat := PGPlanetGridContract.global_cell_to_world(Vector2i(x, y), dimensions)
	var dlon := TAU / float(dimensions.x)
	var dx_m := maxf(radius_km * 1000.0 * dlon * maxf(cos(lon_lat.y), 0.02), 1.0)
	var y0 := maxi(y - 1, 0)
	var y1 := mini(y + 1, dimensions.y - 1)
	var lat0 := PGPlanetGridContract.global_cell_to_world(Vector2i(x, y0), dimensions).y
	var lat1 := PGPlanetGridContract.global_cell_to_world(Vector2i(x, y1), dimensions).y
	var dy_m := maxf(radius_km * 1000.0 * absf(lat1 - lat0), 1.0)
	var dzdx := (_height(geo_data, x + 1, y, dimensions) - _height(geo_data, x - 1, y, dimensions)) / (2.0 * dx_m)
	var dzdy := (_height(geo_data, x, y + 1, dimensions) - _height(geo_data, x, y - 1, dimensions)) / (2.0 * dy_m)
	var normal := Vector3(-dzdx, 1.0, -dzdy).normalized()
	var light := Vector3(-0.55, 0.78, -0.30).normalized()
	return clampf(normal.dot(light) * 0.5 + 0.5, 0.0, 1.0)

static func _contour_kind(geo_data: PackedByteArray, x: int, y: int,
		dimensions: Vector2i, height_m: float, water_type: int, sea_level: float,
		intervals: Vector2, waterless_surface: bool = false,
		waterless_minimum: float = 0.0) -> int:
	var relative := (
		height_m - sea_level - waterless_minimum
		if waterless_surface
		else (absf(height_m - sea_level) if water_type != 0 else maxf(height_m - sea_level, 0.0))
	)
	var minor_band := floori(relative / intervals.x)
	var major_band := floori(relative / intervals.y)
	for offset in [Vector2i.RIGHT, Vector2i.DOWN]:
		var neighbor_height := _height(geo_data, x + offset.x, y + offset.y, dimensions)
		var neighbor_relative := (
			neighbor_height - sea_level - waterless_minimum
			if waterless_surface
			else (absf(neighbor_height - sea_level) if water_type != 0 else maxf(neighbor_height - sea_level, 0.0))
		)
		if floori(neighbor_relative / intervals.y) != major_band:
			return 2
		if floori(neighbor_relative / intervals.x) != minor_band:
			return 1
	return 0

static func _is_coast(water_data: PackedByteArray, x: int, y: int,
		dimensions: Vector2i) -> bool:
	var index := y * dimensions.x + x
	var water := water_data[index] != 0
	for offset in [Vector2i.LEFT, Vector2i.RIGHT, Vector2i.UP, Vector2i.DOWN]:
		var ny = y + offset.y
		if ny < 0 or ny >= dimensions.y:
			continue
		var nx := posmod(x + offset.x, dimensions.x)
		if (water_data[ny * dimensions.x + nx] != 0) != water:
			return true
	return false

static func _grid_steps(view: String) -> Vector2:
	return Vector2(10.0, 5.0) if view == VIEW_REGIONAL else Vector2(30.0, 15.0)

static func _is_meridian_column(x: int, dimensions: Vector2i, view: String) -> bool:
	var lon_step := _grid_steps(view).x
	var lon_deg := rad_to_deg(PGPlanetGridContract.global_cell_to_world(Vector2i(x, 0), dimensions).x)
	var next_lon_deg := rad_to_deg(PGPlanetGridContract.global_cell_to_world(
		Vector2i((x + 1) % dimensions.x, 0), dimensions).x)
	if next_lon_deg < lon_deg:
		next_lon_deg += 360.0
	return floori((lon_deg + 180.0) / lon_step) != floori((next_lon_deg + 180.0) / lon_step)

static func _is_parallel_row(y: int, dimensions: Vector2i, view: String) -> bool:
	var lat_step := _grid_steps(view).y
	var lat_deg := rad_to_deg(PGPlanetGridContract.global_cell_to_world(Vector2i(0, y), dimensions).y)
	var next_lat_deg := rad_to_deg(PGPlanetGridContract.global_cell_to_world(
		Vector2i(0, mini(y + 1, dimensions.y - 1)), dimensions).y)
	return floori((lat_deg + 90.0) / lat_step) != floori((next_lat_deg + 90.0) / lat_step)

## Per-pixel form of the grid rule (meridian column or parallel row).
static func _is_coordinate_grid(x: int, y: int, dimensions: Vector2i, view: String) -> bool:
	if view == VIEW_LOCAL:
		return false
	return _is_meridian_column(x, dimensions, view) or _is_parallel_row(y, dimensions, view)

static func _modulate_biome(color: Color, biome_id: int, strength: float) -> Color:
	if strength <= 0.0 or biome_id == 0xFFFFFFFF:
		return color
	var hash := PGAbsoluteFieldSampler.hash_u32(biome_id * 2654435761)
	var signed := (float(hash & 0xFFFF) / 65535.0) * 2.0 - 1.0
	return color.lightened(maxf(signed, 0.0) * strength).darkened(maxf(-signed, 0.0) * strength)

static func _draw_marker(output: PackedByteArray, dimensions: Vector2i,
		cell: Vector2i, color: Color, width: int) -> void:
	var radius := 2 + maxi(width, 1)
	for d in range(-radius, radius + 1):
		for offset in [Vector2i(d, 0), Vector2i(0, d)]:
			var x := posmod(cell.x + offset.x, dimensions.x)
			var y := clampi(cell.y + offset.y, 0, dimensions.y - 1)
			_write_color(output, (y * dimensions.x + x) * 4, color)

static func _write_color(output: PackedByteArray, offset: int, color: Color, alpha: int = 255) -> void:
	output[offset] = clampi(roundi(color.r * 255.0), 0, 255)
	output[offset + 1] = clampi(roundi(color.g * 255.0), 0, 255)
	output[offset + 2] = clampi(roundi(color.b * 255.0), 0, 255)
	output[offset + 3] = clampi(alpha, 0, 255)
