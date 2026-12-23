extends RefCounted
class_name PGDrainageBasins

## Bassins fermés du relief : petits creux comblés et bilan d'eau des lacs.
##
## Deux usages, sur la même décomposition en bassins emboîtés :
##   - condition_relief(), à la fin de la phase d'érosion : les creux trop
##     petits ou trop peu profonds pour porter un lac sont comblés de sédiments
##     avec une pente de 1 à 4 cm par cellule, et les plus grands le sont aussi si
##     l'érosion de leur bassin versant fournit assez de matière. Sans cela, une
##     rivière routée par Priority-Flood devait remonter pour en sortir ;
##   - find_closed_lakes(), dans la phase eau : chaque bassin restant reçoit le
##     ruissellement de son bassin versant et le perd par évaporation. S'il en
##     reste au niveau du seuil, le lac est plein et déborde vers l'aval ; sinon
##     il s'arrête au niveau où apports et évaporation s'équilibrent (Caspienne,
##     mer Morte) et devient le terminus de ses rivières.
##
## La décomposition suit l'idée de Fill-Spill-Merge (Barnes et al., 2020) : un
## Priority-Flood depuis la mer donne les bassins principaux, puis un
## Priority-Flood interne à chacun, depuis son point le plus bas, donne ses
## sous-bassins, et ainsi de suite.
##
## Portage natif identique à l'octet : native/src/drainage.cpp.

## Dénivelé minimal (m) d'une cellule à son aval après comblement.
const FILL_GRADIENT_M := 0.01
## Évapotranspiration potentielle (mm/an) à 25 °C et paramètre de la courbe de
## Fu (Budyko) : mêmes valeurs que climate_moisture.glsl.
const PET_25C_MM := 1400.0
const FU_OMEGA := 2.6
## Surcroît d'évaporation d'un plan d'eau libre sur la végétation (mm/an),
## atteint progressivement entre -15 et 5 °C (lac pris par la glace).
const OPEN_WATER_EXTRA_MM := 300.0

const OCEAN := 1
const WAITING := 1
const QUEUED := 2
const DONE := 3

const NEIGHBOR_DX: Array[int] = [-1, 0, 1, -1, 1, -1, 0, 1]

const FULL := 0
const TERMINAL := 1
const SPILLS_INSIDE := 2


## Bassin fermé : `program` liste ses cellules hors sous-bassins dans l'ordre de
## découverte ; -(id + 1) y marque la place du sous-bassin `id`.
class Basin:
	var cells := PackedInt32Array()
	var spill := 0.0
	var pit := -1
	var exit_target := -1
	var program := PackedInt32Array()
	var subs := PackedInt32Array()
	var sorted_main := PackedInt64Array()
	var supply := 0.0
	var state := FULL
	var base_full := false
	var lake_cells := 0


var _w := 0
var _h := 0
var _heights := PackedFloat32Array()
var _level := PackedFloat32Array()
var _parent := PackedInt32Array()
var _state := PackedByteArray()
var _basins: Array[Basin] = []
var _min_depth := 0.0
var _min_cells := 1
var _raising := false
var _silted_basins := 0
## Matière érodée (m par cellule) qui descend vers les bassins, si `_raising`.
var _sediment := PackedFloat64Array()
var _balance := PackedFloat64Array()
var _demand := PackedFloat64Array()


## Comble les creux insignifiants ou ensablés d'une texture geo RGBA32F (canal
## R). `source_geo` est le relief avant érosion (vide = pas de sédiments) et
## `delivery` la part de la matière érodée qui se dépose dans les bassins.
static func condition_relief(geo_data: PackedByteArray, source_geo: PackedByteArray, width: int,
		height: int, sea_level: float, min_depth_m: float, min_cells: int, polar_rows: int,
		delivery: float) -> Dictionary:
	var native := PGNative.hydrology()
	if native != null:
		return native.condition_relief(geo_data, source_geo, width, height, sea_level,
			min_depth_m, min_cells, polar_rows, delivery)
	var count := width * height
	if width < 3 or height < 5 or geo_data.size() != count * 16:
		push_error("[Drainage] Invalid geo texture size")
		return {}
	var texels := geo_data.to_float32_array()
	var solver := PGDrainageBasins.new()
	solver._setup(texels, width, height, min_depth_m, min_cells)
	solver._raising = true
	var sea := PackedFloat32Array([sea_level])[0]
	var outlets := PackedByteArray()
	outlets.resize(count)
	for index in range(count):
		outlets[index] = OCEAN if solver._heights[index] < sea else 0
	solver._sediment.resize(count)
	if source_geo.size() == geo_data.size():
		var source := source_geo.to_float32_array()
		for index in range(count):
			if outlets[index] == 0:
				solver._sediment[index] = maxf(source[index * 4] - texels[index * 4], 0.0) * delivery
	var pocket_cells := solver._raise_small_pockets(outlets, sea)
	solver._flood_map(outlets, polar_rows)
	var raised := 0
	var max_fill := 0.0
	for index in range(count):
		var before: float = texels[index * 4]
		var after: float = solver._heights[index]
		if after != before:
			raised += 1
			max_fill = maxf(max_fill, after - before)
			texels[index * 4] = after
	return {
		"geo_data": texels.to_byte_array(),
		"stats": {
			"basins_kept": solver._basins.size() - solver._silted_basins,
			"basins_silted": solver._silted_basins,
			"raised_cells": raised,
			"raised_pocket_cells": pocket_cells,
			"max_raise_m": max_fill,
		},
	}


## Masque (1 = eau) des lacs sans exutoire, d'après le bilan d'eau de chaque
## bassin. Les autres bassins sont pleins : le Priority-Flood les remplit.
static func find_closed_lakes(geo_data: PackedByteArray, climate_data: PackedByteArray,
		ocean_mask: PackedByteArray, width: int, height: int, min_depth_m: float,
		min_cells: int, polar_rows: int) -> Dictionary:
	var native := PGNative.hydrology()
	if native != null:
		return native.find_closed_lakes(geo_data, climate_data, ocean_mask, width, height,
			min_depth_m, min_cells, polar_rows)
	var count := width * height
	if (width < 3 or height < 5 or geo_data.size() != count * 16
			or climate_data.size() != count * 16 or ocean_mask.size() != count):
		push_error("[Drainage] Invalid input sizes")
		return {}
	var solver := PGDrainageBasins.new()
	solver._setup(geo_data.to_float32_array(), width, height, min_depth_m, min_cells)
	var program := solver._flood_map(ocean_mask, polar_rows)
	solver._load_climate(climate_data.to_float32_array(), ocean_mask)
	solver._accumulate(program)
	var lakes := PackedByteArray()
	lakes.resize(count)
	var closed := 0
	var full := 0
	# Seuls les bassins principaux sont listés ici ; _collect descend ensuite.
	for entry in program:
		if entry < 0:
			if solver._basins[-entry - 1].state == FULL:
				full += 1
			else:
				closed += 1
				solver._collect(-entry - 1, lakes)
	return {
		"closed_lakes": lakes,
		"stats": {
			"basins": solver._basins.size(),
			"overflowing_basins": full,
			"closed_basins": closed,
			"closed_lake_cells": lakes.count(1),
		},
	}


func _setup(texels: PackedFloat32Array, width: int, height: int, min_depth_m: float, min_cells: int) -> void:
	_w = width
	_h = height
	_min_depth = maxf(min_depth_m, FILL_GRADIENT_M)
	_min_cells = maxi(min_cells, 1)
	var count := width * height
	_heights.resize(count)
	for index in range(count):
		_heights[index] = texels[index * 4]
	_level.resize(count)
	_parent.resize(count)
	_parent.fill(-1)
	_state.resize(count)


func _neighbor(cell: int, k: int) -> int:
	var x := cell % _w
	var y := int(cell / _w)
	var ny := y
	if k < 3:
		ny = maxi(y - 1, 0)
	elif k > 4:
		ny = mini(y + 1, _h - 1)
	var nx := x + NEIGHBOR_DX[k]
	if nx < 0:
		nx = _w - 1
	elif nx >= _w:
		nx = 0
	return ny * _w + nx


## Une mare isolée sous le niveau de la mer, plus petite qu'un lac, n'est pas
## une mer : ses cellules remontent juste au-dessus, en gardant leur ordre.
func _raise_small_pockets(outlets: PackedByteArray, sea: float) -> int:
	var count := _w * _h
	var seen := PackedByteArray()
	seen.resize(count)
	var raised := 0
	for start in range(count):
		if outlets[start] == 0 or seen[start] != 0:
			continue
		var queue := PackedInt32Array([start])
		seen[start] = 1
		var head := 0
		while head < queue.size():
			var cell := queue[head]
			head += 1
			for k in range(8):
				var other := _neighbor(cell, k)
				if outlets[other] != 0 and seen[other] == 0:
					seen[other] = 1
					queue.append(other)
		if queue.size() >= _min_cells:
			continue
		for cell in queue:
			outlets[cell] = 0
			_heights[cell] = sea + 1.0 / (1.0 + (sea - _heights[cell]))
			raised += 1
	return raised


## Priority-Flood de toute la carte depuis la mer et les bandes polaires.
func _flood_map(outlets: PackedByteArray, polar_rows: int) -> PackedInt32Array:
	var count := _w * _h
	for index in range(count):
		var y := int(index / _w)
		var open := outlets[index] != 0 or y < polar_rows or y >= _h - polar_rows
		_state[index] = DONE if open else WAITING
		_level[index] = _heights[index]
	var bits := _heights.to_byte_array().to_int32_array()
	var keys := PackedInt64Array()
	keys.resize(count)
	var key_count := 0
	var pending := 0
	for index in range(count):
		if _state[index] == DONE:
			var frontier := false
			for k in range(8):
				if _state[_neighbor(index, k)] == WAITING:
					frontier = true
					break
			if not frontier:
				continue
			_state[index] = QUEUED
			pending += 1
		keys[key_count] = _priority_key(bits[index], index)
		key_count += 1
	keys.resize(key_count)
	return _flood(keys, pending)


## Priority-Flood interne d'un bassin, depuis son point le plus bas.
func _flood_basin(basin: Basin) -> void:
	var values := PackedFloat32Array()
	values.resize(basin.cells.size())
	for i in range(basin.cells.size()):
		values[i] = _heights[basin.cells[i]]
	var bits := values.to_byte_array().to_int32_array()
	var keys := PackedInt64Array()
	keys.resize(basin.cells.size())
	for i in range(basin.cells.size()):
		var cell := basin.cells[i]
		_state[cell] = WAITING
		_level[cell] = _heights[cell]
		keys[i] = _priority_key(bits[i], cell)
	keys.sort()
	basin.pit = int(keys[0] & 0xFFFFFFFF)
	_state[basin.pit] = QUEUED
	_parent[basin.pit] = -1
	var program := _flood(keys, 1)
	program.insert(0, basin.pit)
	basin.program = program
	for entry in program:
		if entry < 0:
			basin.subs.append(-entry - 1)


## Tirage reproductible par cellule : une plaine comblée dans l'ordre de
## découverte donnait des rivières parallèles, droites le long de la grille.
static func _scatter(cell: int) -> int:
	return ((cell * 2654435761) & 0xFFFFFFFF) >> 16


## Cœur commun : inonde les cellules WAITING dans l'ordre des altitudes et
## renvoie le programme (cellules découvertes, sous-bassins à leur place).
func _flood(keys: PackedInt64Array, pending_count: int) -> PackedInt32Array:
	keys.sort()
	var pending := pending_count
	var cursor := 0
	var order := PackedInt32Array()
	var run := PackedInt32Array()
	var run_head := 0
	var found := PackedInt32Array()
	while pending > 0 or run_head < run.size():
		var cell: int
		if run_head < run.size():
			if _raising:
				var pick := run_head + _scatter(run[run_head]) % (run.size() - run_head)
				var swapped := run[run_head]
				run[run_head] = run[pick]
				run[pick] = swapped
			cell = run[run_head]
			run_head += 1
		else:
			if run.size() >= _min_cells:
				_split_run(run, found)
			run.clear()
			run_head = 0
			cell = int(keys[cursor] & 0xFFFFFFFF)
			cursor += 1
			if _state[cell] != QUEUED:
				continue
			_state[cell] = DONE
			pending -= 1
		var current_level: float = _level[cell]
		for k in range(8):
			var other := _neighbor(cell, k)
			if _state[other] != WAITING:
				continue
			_parent[other] = cell
			order.append(other)
			if _heights[other] <= current_level:
				_state[other] = DONE
				_level[other] = current_level
				run.append(other)
			else:
				_state[other] = QUEUED
				pending += 1
	if run.size() >= _min_cells:
		_split_run(run, found)

	if _raising:
		found = _drop_silted_basins(order, found)

	# Membres des bassins trouvés : tous hors programme, sauf le premier
	# découvert, qui porte la place du bassin.
	var owner := {}
	for id in found:
		for cell in _basins[id].cells:
			owner[cell] = id
	var program := PackedInt32Array()
	for cell in order:
		if owner.has(cell):
			var id: int = owner[cell]
			if _basins[id].exit_target < 0:
				_basins[id].exit_target = _parent[cell]
				program.append(-id - 1)
			continue
		program.append(cell)
		if _raising and _heights[cell] <= _heights[_parent[cell]]:
			_heights[cell] = (
				_heights[_parent[cell]] + FILL_GRADIENT_M * float(1 + (_scatter(cell) & 3))
			)
	for id in found:
		_flood_basin(_basins[id])
	return program


## Fait descendre les sédiments et retire de `found` les bassins qu'ils
## remplissent jusqu'au seuil ; le surplus continue vers l'aval.
func _drop_silted_basins(order: PackedInt32Array, found: PackedInt32Array) -> PackedInt32Array:
	var owner := {}
	var remaining := {}
	var received := {}
	for id in found:
		remaining[id] = _basins[id].cells.size()
		received[id] = 0.0
		for cell in _basins[id].cells:
			owner[cell] = id
	var silted := {}
	for offset in range(order.size() - 1, -1, -1):
		var cell := order[offset]
		var target := _parent[cell]
		if not owner.has(cell):
			_sediment[target] += _sediment[cell]
			continue
		var id: int = owner[cell]
		received[id] += _sediment[cell]
		remaining[id] -= 1
		if remaining[id] > 0:
			continue
		var volume := 0.0
		for member in _basins[id].cells:
			volume += _basins[id].spill - _heights[member]
		if received[id] >= volume:
			silted[id] = true
			_sediment[target] += received[id] - volume
	var kept := PackedInt32Array()
	for id in found:
		if not silted.has(id):
			kept.append(id)
		else:
			_silted_basins += 1
	return kept


## Sépare une dépression du Priority-Flood en composantes connexes et garde
## celles qui peuvent porter un lac.
func _split_run(run: PackedInt32Array, found: PackedInt32Array) -> void:
	var members := {}
	for cell in run:
		if _heights[cell] < _level[cell]:
			members[cell] = true
	for start in run:
		if not members.has(start):
			continue
		members.erase(start)
		var cells := PackedInt32Array([start])
		var depth: float = _level[start] - _heights[start]
		var head := 0
		while head < cells.size():
			var cell := cells[head]
			head += 1
			for k in range(8):
				var other := _neighbor(cell, k)
				if members.has(other):
					members.erase(other)
					cells.append(other)
					depth = maxf(depth, _level[other] - _heights[other])
		if cells.size() < _min_cells or depth < _min_depth:
			continue
		var basin := Basin.new()
		basin.cells = cells
		basin.spill = _level[start]
		found.append(_basins.size())
		_basins.append(basin)


## Ruissellement et demande en eau (mm/an) de chaque cellule terrestre.
func _load_climate(climate: PackedFloat32Array, ocean_mask: PackedByteArray) -> void:
	var count := _w * _h
	_balance.resize(count)
	_demand.resize(count)
	for index in range(count):
		if ocean_mask[index] != 0:
			continue
		var temperature: float = climate[index * 4]
		var humidity: float = clampf(climate[index * 4 + 1], 0.0, 0.999)
		var rain := 1000.0 * humidity / (1.0 - humidity)
		var pet := PET_25C_MM * pow(clampf((temperature + 5.0) / 30.0, 0.0, 1.4), 1.5)
		var evaporated := 0.0
		if rain > 0.0:
			var phi := pet / rain
			evaporated = rain * clampf(1.0 + phi - pow(1.0 + pow(phi, FU_OMEGA), 1.0 / FU_OMEGA), 0.0, 1.0)
		_balance[index] = rain - evaporated
		var open_water := pet + OPEN_WATER_EXTRA_MM * clampf((temperature + 15.0) / 20.0, 0.0, 1.0)
		# Inonder une cellule remplace son évapotranspiration par celle du lac.
		_demand[index] = maxf(open_water - evaporated, 0.0)


## Fait descendre les ruissellements le long d'un programme, amont d'abord. Un
## sous-bassin plein rend son trop-plein à l'aval, un sous-bassin fermé rien.
func _accumulate(program: PackedInt32Array) -> void:
	for offset in range(program.size() - 1, -1, -1):
		var entry := program[offset]
		if entry >= 0:
			var target := _parent[entry]
			if target >= 0:
				_balance[target] += _balance[entry]
			continue
		var basin := _basins[-entry - 1]
		_accumulate(basin.program)
		basin.supply = _balance[basin.pit]
		var keys := PackedInt64Array()
		var values := PackedFloat32Array()
		for cell in basin.program:
			if cell >= 0:
				values.append(_heights[cell])
		var bits := values.to_byte_array().to_int32_array()
		var i := 0
		for cell in basin.program:
			if cell >= 0:
				keys.append(_priority_key(bits[i], cell))
				i += 1
		keys.sort()
		basin.sorted_main = keys
		var overflow := _settle(basin, 0.0)
		basin.base_full = overflow >= 0.0
		if basin.base_full:
			_balance[basin.exit_target] += overflow


## Fait monter le lac d'un bassin avec ses apports et `extra`. Renvoie le
## trop-plein si le bassin déborde, -1 s'il reste fermé.
func _settle(basin: Basin, extra: float) -> float:
	var water := basin.supply + extra
	var closed: Array[Basin] = []
	for id in basin.subs:
		if not _basins[id].base_full:
			closed.append(_basins[id])
	closed.sort_custom(func(a: Basin, b: Basin) -> bool:
		return a.spill < b.spill if a.spill != b.spill else a.pit < b.pit)
	var next_sub := 0
	basin.lake_cells = 0
	for key in basin.sorted_main:
		var cell := int(key & 0xFFFFFFFF)
		# Le lac atteint le seuil d'un sous-bassin fermé : il s'y déverse, et ne
		# continue à monter que si ce sous-bassin se remplit.
		while next_sub < closed.size() and closed[next_sub].spill <= _heights[cell]:
			water = _settle(closed[next_sub], water)
			next_sub += 1
			if water < 0.0:
				basin.state = SPILLS_INSIDE
				return -1.0
		if water < _demand[cell]:
			basin.lake_cells = maxi(basin.lake_cells, 1)
			basin.state = TERMINAL
			return -1.0
		water -= _demand[cell]
		basin.lake_cells += 1
	while next_sub < closed.size():
		water = _settle(closed[next_sub], water)
		next_sub += 1
		if water < 0.0:
			basin.state = SPILLS_INSIDE
			return -1.0
	basin.state = FULL
	return water


func _collect(id: int, lakes: PackedByteArray) -> void:
	var basin := _basins[id]
	if basin.state == FULL:
		return
	if basin.state == TERMINAL:
		for i in range(basin.lake_cells):
			lakes[int(basin.sorted_main[i] & 0xFFFFFFFF)] = 1
	for sub in basin.subs:
		_collect(sub, lakes)


## Ordre total (altitude float32, index), -0 == +0, comme PGHydrologySolver.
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
