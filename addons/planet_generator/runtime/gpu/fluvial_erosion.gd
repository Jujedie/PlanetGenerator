extends RefCounted
class_name PGFluvialErosion

## Érosion fluviale FastScape (Braun et Willett, 2013) et diffusion de versant.
##
## Modèle : dh/dt = U - K A^m S + kappa laplacien(h), avec n = 1 pour que le
## schéma implicite reste linéaire. À chaque pas de temps :
##   1. soulèvement U dt ;
##   2. Priority-Flood depuis les exutoires (océan au niveau de la mer et deux
##      lignes polaires ouvertes, comme PGHydrologySolver) : il donne pour chaque
##      cellule terrestre un récepteur et un ordre topologique, dépressions
##      comprises ;
##   3. aire drainée A (m²) accumulée dans l'ordre inverse ;
##   4. incision implicite dans l'ordre direct (récepteur déjà mis à jour) :
##      h = (h + F h_r) / (1 + F), F = K dt A^m / L. Une cellule qui n'est pas
##      plus haute que son récepteur (fond de dépression) n'est pas incisée ;
##   5. diffusion linéaire explicite sur les terres (coefficients bornés à 0,2
##      par axe pour rester stable près des pôles où la maille s'allonge).
##
## Sans carte de soulèvement fournie (config.uplift_m_per_yr), le relief initial
## sert de cible tectonique : les terres partent du niveau de la mer et montent
## à vitesse constante (h0 - niveau) / durée, pendant que les rivières incisent.
## Sans érosion on retrouverait exactement h0 ; avec elle, les crêtes restent
## proches de h0 et les vallées se creusent avec des profils concaves. Une
## cellule terrestre ne passe jamais sous le niveau de la mer, donc le trait de
## côte et le ratio océan sont conservés.
##
## Les altitudes restent en float32 (comme la texture geo) et chaque opération
## suit le même ordre que le portage natif (native/src/erosion.cpp) : les deux
## chemins donnent les mêmes octets. Ce code GDScript est le repli quand la
## bibliothèque native est absente ; il est environ 30 fois plus lent.

const DIR_NONE := 255


## Érode le canal R (altitude) d'une texture geo RGBA32F, avec le canal G
## (dureté du substratum, 0-1) comme modulation de l'érodabilité. Renvoie
## {"geo_data": texture modifiée, "stats": ...}, ou {} en cas d'erreur.
## Passe par l'extension native quand elle est chargée (mêmes octets).
static func erode_geo(
	geo_data: PackedByteArray,
	width: int,
	height: int,
	row_dx_m: PackedFloat64Array,
	row_dy_m: PackedFloat64Array,
	config: Dictionary,
) -> Dictionary:
	var native := PGNative.hydrology()
	if native != null:
		return native.erode_geo(geo_data, width, height, row_dx_m, row_dy_m, config)
	var pixel_count := width * height
	if width <= 0 or height <= 0 or geo_data.size() != pixel_count * 16:
		push_error("[Erosion] Invalid geo texture size")
		return {}
	var texels := geo_data.to_float32_array()
	var heights := PackedFloat32Array()
	var bedrock := PackedFloat32Array()
	heights.resize(pixel_count)
	bedrock.resize(pixel_count)
	for index in range(pixel_count):
		heights[index] = texels[index * 4]
		bedrock[index] = texels[index * 4 + 1]
	var eroded := erode(heights, bedrock, width, height, row_dx_m, row_dy_m, config)
	if eroded.is_empty():
		return {}
	var new_heights: PackedFloat32Array = eroded["heights"]
	for index in range(pixel_count):
		texels[index * 4] = new_heights[index]
	return {"geo_data": texels.to_byte_array(), "stats": eroded["stats"]}


## heights, bedrock : canaux R et G de la texture geo (float32 par cellule).
## row_dx_m, row_dy_m : taille est-ouest et nord-sud d'une cellule par ligne.
## config : sea_level, cell_area_m2, erodibility (1/an), area_exponent,
## duration_yr, time_steps, hillslope_diffusivity (m²/an), bedrock_contrast,
## polar_rows (lignes polaires ouvertes, voir PGHydrologySolver.polar_outlet_rows),
## uplift_m_per_yr (PackedFloat32Array facultatif, une valeur par cellule).
static func erode(
	heights: PackedFloat32Array,
	bedrock: PackedFloat32Array,
	width: int,
	height: int,
	row_dx_m: PackedFloat64Array,
	row_dy_m: PackedFloat64Array,
	config: Dictionary,
) -> Dictionary:
	var native := PGNative.hydrology()
	if native != null:
		return native.erode(heights, bedrock, width, height, row_dx_m, row_dy_m, config)
	var started_usec := Time.get_ticks_usec()
	var pixel_count := width * height
	if (
		width < 3 or height < 5
		or heights.size() != pixel_count
		or bedrock.size() != pixel_count
		or row_dx_m.size() != height
		or row_dy_m.size() != height
	):
		push_error("[Erosion] Invalid input sizes")
		return {}

	var sea_buffer := PackedFloat32Array([float(config.get("sea_level", 0.0))])
	var sea32: float = sea_buffer[0]
	var cell_area: float = maxf(float(config.get("cell_area_m2", 1000000.0)), 1.0)
	var erodibility: float = maxf(float(config.get("erodibility", 0.0)), 0.0)
	var area_exponent: float = float(config.get("area_exponent", 0.45))
	var duration: float = maxf(float(config.get("duration_yr", 0.0)), 0.0)
	var steps: int = maxi(int(config.get("time_steps", 0)), 0)
	var kappa: float = maxf(float(config.get("hillslope_diffusivity", 0.0)), 0.0)
	var contrast: float = clampf(float(config.get("bedrock_contrast", 0.0)), 0.0, 0.95)
	var polar_rows: int = clampi(int(config.get("polar_rows", 2)), 1, maxi(height / 4, 1))
	var uplift_input: Variant = config.get("uplift_m_per_yr", PackedFloat32Array())
	var uplift: PackedFloat32Array = (
		uplift_input if uplift_input is PackedFloat32Array else PackedFloat32Array()
	)
	var growth := uplift.size() != pixel_count

	var ocean := PackedByteArray()
	ocean.resize(pixel_count)
	ocean.fill(0)
	var land_cells := 0
	var land_sum_before := 0.0
	for index in range(pixel_count):
		if heights[index] < sea32:
			ocean[index] = 1
		else:
			land_cells += 1
			land_sum_before += heights[index]

	var current := heights.duplicate()
	var active := steps > 0 and duration > 0.0 and (erodibility > 0.0 or kappa > 0.0) and land_cells > 0
	var stats := {
		"erosion_active": active,
		"erosion_mode": "growth_from_relief" if growth else "uplift_map",
		"time_steps": steps if active else 0,
		"land_cells": land_cells,
		"flood_pops": 0,
		"diffusion_enabled": kappa > 0.0,
	}
	if not active:
		stats["mean_land_height_before_m"] = land_sum_before / float(maxi(land_cells, 1))
		stats["mean_land_height_after_m"] = stats["mean_land_height_before_m"]
		stats["max_incision_m"] = 0.0
		stats["mean_incision_m"] = 0.0
		stats["total_ms"] = float(Time.get_ticks_usec() - started_usec) / 1000.0
		return {"heights": current, "stats": stats}

	var dt := duration / float(steps)
	var uplift_rate := PackedFloat64Array()
	uplift_rate.resize(pixel_count)
	var erodibility_by_cell := PackedFloat64Array()
	erodibility_by_cell.resize(pixel_count)
	for index in range(pixel_count):
		if ocean[index] != 0:
			uplift_rate[index] = 0.0
			erodibility_by_cell[index] = 0.0
			continue
		if growth:
			uplift_rate[index] = (heights[index] - sea32) / duration
			current[index] = sea32
		else:
			uplift_rate[index] = uplift[index]
		var hardness := clampf(bedrock[index], 0.0, 1.0)
		erodibility_by_cell[index] = erodibility * (1.0 + contrast * (1.0 - 2.0 * hardness))

	var left_x := PackedInt32Array()
	var right_x := PackedInt32Array()
	left_x.resize(width)
	right_x.resize(width)
	for x in range(width):
		left_x[x] = x - 1 if x > 0 else width - 1
		right_x[x] = x + 1 if x + 1 < width else 0

	var levels := PackedFloat32Array()
	levels.resize(pixel_count)
	var visited := PackedByteArray()
	visited.resize(pixel_count)
	var queued := PackedByteArray()
	queued.resize(pixel_count)
	var parent := PackedInt32Array()
	parent.resize(pixel_count)
	var direction := PackedByteArray()
	direction.resize(pixel_count)
	var order := PackedInt32Array()
	order.resize(pixel_count)
	var pit_queue := PackedInt32Array()
	pit_queue.resize(pixel_count)
	var area := PackedFloat64Array()
	area.resize(pixel_count)
	var scratch := PackedFloat32Array()
	var total_flood_pops := 0

	for _step in range(steps):
		# 1. Soulèvement.
		for index in range(pixel_count):
			if ocean[index] == 0:
				current[index] = current[index] + uplift_rate[index] * dt

		# 2. Priority-Flood : exutoires = océan (au niveau de la mer) et lignes polaires.
		visited.fill(0)
		queued.fill(0)
		parent.fill(-1)
		direction.fill(DIR_NONE)
		for index in range(pixel_count):
			levels[index] = sea32 if ocean[index] != 0 else current[index]
		for y in range(height):
			var polar := y < polar_rows or y >= height - polar_rows
			var row := y * width
			for x in range(width):
				var index := row + x
				if polar or ocean[index] != 0:
					visited[index] = 1
		var keys := PackedInt64Array()
		keys.resize(pixel_count)
		var key_count := 0
		var level_bits := levels.to_byte_array().to_int32_array()
		var pending := 0
		for y in range(height):
			var row := y * width
			var row_up := maxi(y - 1, 0) * width
			var row_down := mini(y + 1, height - 1) * width
			for x in range(width):
				var index := row + x
				if visited[index] == 0:
					keys[key_count] = _priority_key(int(level_bits[index]), index)
					key_count += 1
					continue
				var left := left_x[x]
				var right := right_x[x]
				if (
					visited[row_up + left] == 0 or visited[row_up + x] == 0
					or visited[row_up + right] == 0 or visited[row + left] == 0
					or visited[row + right] == 0 or visited[row_down + left] == 0
					or visited[row_down + x] == 0 or visited[row_down + right] == 0
				):
					queued[index] = 1
					pending += 1
					keys[key_count] = _priority_key(int(level_bits[index]), index)
					key_count += 1
		keys.resize(key_count)
		keys.sort()

		var filled := levels.duplicate()
		var order_count := 0
		var pit_head := 0
		var pit_tail := 0
		var cursor := 0
		while pending > 0 or pit_head < pit_tail:
			var cell: int
			if pit_head < pit_tail:
				cell = pit_queue[pit_head]
				pit_head += 1
			else:
				pit_head = 0
				pit_tail = 0
				cell = -1
				while cursor < key_count:
					var candidate := int(keys[cursor] & 0xFFFFFFFF)
					cursor += 1
					if queued[candidate] == 0:
						continue
					queued[candidate] = 0
					pending -= 1
					cell = candidate
					break
				if cell < 0:
					push_error("[Erosion] Priority-Flood cursor exhausted before open set")
					break
			total_flood_pops += 1
			var current_level: float = filled[cell]
			var cx := cell % width
			var row_base := cell - cx
			var cy := int(row_base / width)
			var row_up := maxi(cy - 1, 0) * width
			var row_down := mini(cy + 1, height - 1) * width
			var left := left_x[cx]
			var right := right_x[cx]
			for k in range(8):
				var neighbor: int
				match k:
					0: neighbor = row_up + left
					1: neighbor = row_up + cx
					2: neighbor = row_up + right
					3: neighbor = row_base + left
					4: neighbor = row_base + right
					5: neighbor = row_down + left
					6: neighbor = row_down + cx
					_: neighbor = row_down + right
				if visited[neighbor] != 0:
					continue
				visited[neighbor] = 1
				parent[neighbor] = cell
				direction[neighbor] = k
				order[order_count] = neighbor
				order_count += 1
				var neighbor_level: float = current[neighbor]
				if neighbor_level <= current_level:
					filled[neighbor] = current_level
					pit_queue[pit_tail] = neighbor
					pit_tail += 1
				else:
					queued[neighbor] = 1
					pending += 1

		# 3. Aire drainée.
		for index in range(pixel_count):
			area[index] = 0.0 if ocean[index] != 0 else cell_area
		for offset in range(order_count - 1, -1, -1):
			var cell := order[offset]
			var receiver := parent[cell]
			if ocean[receiver] == 0:
				area[receiver] += area[cell]

		# 4. Incision implicite, récepteurs d'abord.
		if erodibility > 0.0:
			for offset in range(order_count):
				var cell := order[offset]
				var receiver := parent[cell]
				var receiver_height: float = sea32 if ocean[receiver] != 0 else current[receiver]
				var cell_height: float = current[cell]
				if cell_height <= receiver_height:
					continue
				var y := int(cell / width)
				var receiver_y := int(receiver / width)
				var k := int(direction[cell])
				var distance: float
				if k == 3 or k == 4:
					distance = row_dx_m[y]
				else:
					var north_south: float = 0.5 * (row_dy_m[y] + row_dy_m[receiver_y])
					if k == 1 or k == 6:
						distance = north_south
					else:
						distance = sqrt(row_dx_m[y] * row_dx_m[y] + north_south * north_south)
				var factor: float = erodibility_by_cell[cell] * dt * pow(area[cell], area_exponent) / distance
				current[cell] = (cell_height + factor * receiver_height) / (1.0 + factor)

		# 5. Diffusion de versant (Jacobi, 4 voisins).
		if kappa > 0.0:
			scratch = current.duplicate()
			for y in range(polar_rows, height - polar_rows):
				var ax: float = minf(kappa * dt / (row_dx_m[y] * row_dx_m[y]), 0.2)
				var ay: float = minf(kappa * dt / (row_dy_m[y] * row_dy_m[y]), 0.2)
				var row := y * width
				for x in range(width):
					var index := row + x
					if ocean[index] != 0:
						continue
					var west := row + left_x[x]
					var east := row + right_x[x]
					var north := index - width
					var south := index + width
					var hc: float = current[index]
					var hw: float = sea32 if ocean[west] != 0 else current[west]
					var he: float = sea32 if ocean[east] != 0 else current[east]
					var hn: float = sea32 if ocean[north] != 0 else current[north]
					var hs: float = sea32 if ocean[south] != 0 else current[south]
					scratch[index] = hc + ax * (he - 2.0 * hc + hw) + ay * (hn - 2.0 * hc + hs)
			current = scratch

	var land_sum_after := 0.0
	var incision_sum := 0.0
	var max_incision := 0.0
	for index in range(pixel_count):
		if ocean[index] != 0:
			continue
		if current[index] < sea32:
			current[index] = sea32
		land_sum_after += current[index]
		var incision: float = heights[index] - current[index]
		incision_sum += incision
		max_incision = maxf(max_incision, incision)

	stats["flood_pops"] = total_flood_pops
	stats["mean_land_height_before_m"] = land_sum_before / float(land_cells)
	stats["mean_land_height_after_m"] = land_sum_after / float(land_cells)
	stats["max_incision_m"] = max_incision
	stats["mean_incision_m"] = incision_sum / float(land_cells)
	stats["total_ms"] = float(Time.get_ticks_usec() - started_usec) / 1000.0
	return {"heights": current, "stats": stats}


static func _priority_key(raw_bits_signed: int, index: int) -> int:
	var raw_bits := raw_bits_signed & 0xFFFFFFFF
	if (raw_bits & 0x7FFFFFFF) == 0:
		raw_bits = 0
	var ordered_bits: int
	if (raw_bits & 0x80000000) != 0:
		ordered_bits = (~raw_bits) & 0xFFFFFFFF
	else:
		ordered_bits = raw_bits ^ 0x80000000
	return ((ordered_bits - 0x80000000) << 32) | index
