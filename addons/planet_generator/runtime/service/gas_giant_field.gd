class_name PGGasGiantField
extends RefCounted

## Lot L16 : une géante gazeuse à 1 km² tenue par PGPlanetCache.
##
## Contient le champ atmosphérique grossier (PGGasGiantAtmosphere, ~40 Mo pour
## 2048 × 1024) et un petit cache LRU des tuiles de 1 km² déjà calculées. Les
## tuiles sont des images RGBA8 (couleur finale). Une tuile est identique quels
## que soient l'ordre des requêtes, les tuiles voisines et son éviction : en
## redemander une évincée redonne les mêmes octets.
##
## Le calcul GPU se fait sur le worker GPU (voir PGPlanetCache) ; la lecture
## (get_tile, sample, get_overview) est sûre depuis le thread principal.

const DEFAULT_TILE_BUDGET_BYTES := 96 * 1024 * 1024

var descriptor: PGPlanetDescriptor = null
var id: String = ""
var atmosphere: PGGasGiantAtmosphere = null
var tile_budget_bytes: int = DEFAULT_TILE_BUDGET_BYTES
var pin_count: int = 0
var last_access_msec: int = 0
## Durée du dernier calcul de tuile (ms) et du champ grossier (ms).
var last_tile_ms: int = 0
var coarse_ms: int = 0

var _tiles: Dictionary = {}       # Vector2i -> Image
var _order: Array[Vector2i] = []  # LRU, la plus ancienne en premier
var _tile_bytes: int = 0
var _mutex: Mutex = Mutex.new()


func _init(source: PGPlanetDescriptor = null, params: Dictionary = {}) -> void:
	descriptor = source
	if source != null:
		id = source.get_id()
	if not params.is_empty():
		atmosphere = PGGasGiantAtmosphere.new(params)


func touch() -> void:
	last_access_msec = Time.get_ticks_msec()


## Grille à 1 km² par cellule (jamais allouée en entier).
func get_dimensions() -> Vector2i:
	return atmosphere.fine_dimensions if atmosphere != null else Vector2i.ZERO


func get_tile_size() -> int:
	return atmosphere.tile_size if atmosphere != null else PGGasGiantAtmosphere.DEFAULT_TILE_SIZE


func get_tile_grid() -> Vector2i:
	return atmosphere.tile_grid() if atmosphere != null else Vector2i.ZERO


## Carte globale à la résolution du champ grossier (RGBA8), ou null avant le
## premier calcul.
func get_overview() -> Image:
	return atmosphere.overview if atmosphere != null else null


func is_ready() -> bool:
	return atmosphere != null and atmosphere.prepared


func is_tile_loaded(tile: Vector2i) -> bool:
	_mutex.lock()
	var loaded := _tiles.has(tile)
	_mutex.unlock()
	return loaded


func has_tiles(tiles: Array) -> bool:
	for tile in tiles:
		if not is_tile_loaded(tile):
			return false
	return true


## Tuile de la grille de tuiles (côté tile_size) ou null si elle n'est pas en
## mémoire : voir PGPlanetCache.request_gas_giant_tiles().
func get_tile(tile: Vector2i) -> Image:
	_mutex.lock()
	var image := _tiles.get(tile) as Image
	if image != null:
		_order.erase(tile)
		_order.append(tile)
	_mutex.unlock()
	return image


## Couleur d'une cellule de la grille fine si sa tuile est en mémoire, sinon null.
func sample(cell: Vector2i) -> Variant:
	if atmosphere == null:
		return null
	var info: Dictionary = PGPlanetGridContract.cell_to_tile(cell, atmosphere.fine_dimensions, atmosphere.tile_size)
	var image := get_tile(info["tile"])
	if image == null:
		return null
	return image.get_pixelv(info["local"])


func loaded_tiles() -> Array[Vector2i]:
	_mutex.lock()
	var result: Array[Vector2i] = []
	for tile in _order:
		result.append(tile)
	_mutex.unlock()
	return result


## Mémoire occupée (champ grossier + tuiles), en octets.
func memory_bytes() -> int:
	_mutex.lock()
	var total := _tile_bytes
	_mutex.unlock()
	return total + (atmosphere.memory_bytes() if atmosphere != null else 0)


## Calcule le champ grossier (si besoin) puis les tuiles demandées qui ne sont
## pas en mémoire. À appeler depuis le worker GPU. `cancel_token` peut être null.
## Renvoie {"ok": bool, "cancelled": bool, "computed": int, "reason": String}.
func compute(tiles: Array, cancel_token: PGGenerationCancelToken = null) -> Dictionary:
	var started := Time.get_ticks_msec()
	if atmosphere == null:
		return {"ok": false, "cancelled": false, "computed": 0, "reason": "no_atmosphere"}
	if not atmosphere.prepared:
		if not atmosphere.prepare():
			return {"ok": false, "cancelled": false, "computed": 0, "reason": "gpu_unavailable"}
		coarse_ms = atmosphere.prepare_ms
	var computed := 0
	for tile_value in tiles:
		var tile: Vector2i = tile_value
		if cancel_token != null and cancel_token.is_cancelled():
			return {"ok": false, "cancelled": true, "computed": computed, "reason": cancel_token.reason}
		if is_tile_loaded(tile):
			continue
		var tile_started := Time.get_ticks_msec()
		var image := atmosphere.render_tile(tile)
		if image == null:
			return {"ok": false, "cancelled": false, "computed": computed, "reason": "tile_failed"}
		last_tile_ms = Time.get_ticks_msec() - tile_started
		_store_tile(tile, image)
		computed += 1
	return {"ok": true, "cancelled": false, "computed": computed, "reason": "",
			"elapsed_ms": Time.get_ticks_msec() - started}


func _store_tile(tile: Vector2i, image: Image) -> void:
	var size := image.get_width() * image.get_height() * 4
	_mutex.lock()
	if not _tiles.has(tile):
		_tiles[tile] = image
		_order.append(tile)
		_tile_bytes += size
	while _tile_bytes > tile_budget_bytes and _order.size() > 1:
		var oldest: Vector2i = _order[0]
		if oldest == tile:
			break
		_order.remove_at(0)
		var evicted := _tiles.get(oldest) as Image
		_tiles.erase(oldest)
		if evicted != null:
			_tile_bytes -= evicted.get_width() * evicted.get_height() * 4
	_mutex.unlock()


## Libère les tuiles et la mémoire du champ. Les ressources GPU appartiennent au
## worker GPU : appeler release_gpu() depuis ce thread avant d'abandonner le champ.
func release() -> void:
	_mutex.lock()
	_tiles.clear()
	_order.clear()
	_tile_bytes = 0
	_mutex.unlock()


## Libère les ressources GPU du champ (à appeler depuis le worker GPU).
func release_gpu() -> void:
	if atmosphere != null:
		atmosphere.cleanup()
