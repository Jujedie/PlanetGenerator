class_name PGPlanetCacheEntry
extends RefCounted

## Lot L18 : une planète chargée en mémoire par PGPlanetCache, limitée aux
## couches de jeu demandées.
##
## Planète monolithique : chaque couche est une Image pleine grille
## (1 km² par cellule). Planète tuilée (rayon au-delà de l'enveloppe
## monolithique) : seules les tuiles demandées sont en mémoire, dans un petit
## cache LRU propre à l'entrée ; le reste du jeu de données reste sur disque.
##
## Couches (noms, formats d'image) :
##   color         RGBA8  couleur finale
##   altitude      RF     altitude en mètres (repère du générateur)
##   water         R8     0 terre, 1 eau salée, 2 eau douce
##   biomes        R8     identifiant de biome du sol
##   temperature   RF     °C (planètes monolithiques seulement)
##   precipitation RF     précipitations normalisées 0..1 (monolithiques seulement)

const LAYER_COLOR := "color"
const LAYER_ALTITUDE := "altitude"
const LAYER_WATER := "water"
const LAYER_BIOMES := "biomes"
const LAYER_TEMPERATURE := "temperature"
const LAYER_PRECIPITATION := "precipitation"

## Couches de jeu par défaut (couleur, altitude, eau, biomes).
const DEFAULT_LAYERS: PackedStringArray = ["color", "altitude", "water", "biomes"]

## Source de chaque couche : fichier exporté (`export`) ou couche de données
## d'exécution (`runtime`), couche du jeu de tuiles (`tile`, octets par cellule
## `tile_bpp`) et format d'image résultant. `u32_low_byte` : entier 32 bits dont
## on garde l'octet de poids faible (identifiants < 255).
const CATALOG := {
	"color": {"export": "final_map", "tile": "final_map", "tile_bpp": 4, "format": Image.FORMAT_RGBA8},
	"altitude": {"runtime": "surface_elevation_m", "tile": "height", "tile_bpp": 4, "format": Image.FORMAT_RF},
	"water": {"runtime": "water_type", "tile": "water_mask", "tile_bpp": 1, "format": Image.FORMAT_R8},
	"biomes": {"runtime": "biome_id", "tile": "biome_id", "tile_bpp": 4, "format": Image.FORMAT_R8, "u32_low_byte": true},
	"temperature": {"runtime": "temperature_c", "format": Image.FORMAT_RF},
	"precipitation": {"runtime": "precipitation", "format": Image.FORMAT_RF},
}

var descriptor: PGPlanetDescriptor = null
var id: String = ""
var dimensions: Vector2i = Vector2i.ZERO
var tiled: bool = false
var tile_size: int = PGPlanetGridContract.DEFAULT_TILE_SIZE
var sea_level_m: float = 0.0
## Images pleines (planètes monolithiques) : nom de couche -> Image.
var layers: Dictionary = {}
## Couches demandées mais que cette planète ne produit pas (géante gazeuse...).
var missing_layers: PackedStringArray = PackedStringArray()
var version_info: Dictionary = {}
var generation_ms: int = 0
var generation_report: Dictionary = {}
var pin_count: int = 0
var last_access_msec: int = 0

var _layer_bytes: Dictionary = {}
var _tile_root: String = ""
var _tile_cache: Dictionary = {}
var _tile_order: Array[String] = []
var _tile_bytes: int = 0
var tile_budget_bytes: int = 64 * 1024 * 1024
var _mutex: Mutex = Mutex.new()


static func normalize_layers(requested: Variant) -> PackedStringArray:
	var result := PackedStringArray()
	if requested is PackedStringArray or requested is Array:
		for value in requested:
			var name := str(value)
			if CATALOG.has(name) and not result.has(name):
				result.append(name)
	if result.is_empty():
		result = DEFAULT_LAYERS.duplicate()
	var sorted: Array = Array(result)
	sorted.sort()
	return PackedStringArray(sorted)


## Estimation de la mémoire d'une planète monolithique pour ces couches.
static func estimate_bytes(grid: Vector2i, layer_names: PackedStringArray) -> int:
	var cells := grid.x * grid.y
	var total := 0
	for layer in layer_names:
		total += cells * _bytes_per_pixel(int((CATALOG[layer] as Dictionary)["format"]))
	return total


static func _bytes_per_pixel(format: int) -> int:
	match format:
		Image.FORMAT_RGBA8, Image.FORMAT_RF:
			return 4
		Image.FORMAT_RGB8:
			return 3
		_:
			return 1


func touch() -> void:
	last_access_msec = Time.get_ticks_msec()


func get_layer_names() -> PackedStringArray:
	var names := PackedStringArray()
	for key in layers.keys():
		names.append(str(key))
	names.sort()
	return names


func has_layer(layer: String) -> bool:
	return layers.has(layer) or (tiled and CATALOG.has(layer) and (CATALOG[layer] as Dictionary).has("tile") and not missing_layers.has(layer))


## Image pleine grille d'une couche (planètes monolithiques), null sinon.
func get_layer_image(layer: String) -> Image:
	return layers.get(layer) as Image


## Valeur d'une cellule globale : Color pour la couleur, float pour l'altitude,
## la température et les précipitations, int pour l'eau et les biomes.
## Planète tuilée : la tuile doit être chargée (null sinon).
func sample(layer: String, cell: Vector2i) -> Variant:
	var wrapped := Vector2i(posmod(cell.x, dimensions.x), clampi(cell.y, 0, dimensions.y - 1))
	var image: Image = layers.get(layer) as Image
	var local := wrapped
	if image == null:
		if not tiled:
			return null
		var tile_coords := wrapped / tile_size
		image = get_tile(layer, tile_coords)
		if image == null:
			return null
		local = wrapped - tile_coords * tile_size
	var pixel := image.get_pixelv(local)
	var format := image.get_format()
	if format == Image.FORMAT_RGBA8:
		return pixel
	if format == Image.FORMAT_RF:
		return pixel.r
	return int(round(pixel.r * 255.0))


## Tuile d'une couche (grille de tuiles de `tile_size` cellules). Planète
## monolithique : découpée dans l'image pleine. Planète tuilée : lue dans le
## cache de tuiles de l'entrée (null si pas chargée : voir `tiles` de
## PGPlanetCache.request_planet() ; la lecture synchrone est possible avec
## load_tile_blocking()).
func get_tile(layer: String, tile: Vector2i) -> Image:
	if not tiled:
		var image := layers.get(layer) as Image
		if image == null:
			return null
		var rect := PGPlanetGridContract.tile_rect(tile, dimensions, tile_size)
		if rect.size.x <= 0 or rect.size.y <= 0:
			return null
		return image.get_region(rect)
	var key := _tile_key(layer, tile)
	_mutex.lock()
	var cached := _tile_cache.get(key) as Image
	if cached != null:
		_tile_order.erase(key)
		_tile_order.append(key)
	_mutex.unlock()
	return cached


func is_tile_loaded(layer: String, tile: Vector2i) -> bool:
	if not tiled:
		return layers.has(layer)
	_mutex.lock()
	var loaded := _tile_cache.has(_tile_key(layer, tile))
	_mutex.unlock()
	return loaded


## Lit une tuile du jeu de données sur disque (bloquant : à réserver aux
## threads de travail ou aux petites tuiles) et la garde dans le cache de tuiles.
func load_tile_blocking(layer: String, tile: Vector2i) -> Image:
	if not tiled:
		return get_tile(layer, tile)
	var existing := get_tile(layer, tile)
	if existing != null:
		return existing
	var spec: Dictionary = CATALOG.get(layer, {})
	if not spec.has("tile") or _tile_root.is_empty():
		return null
	var rect := PGPlanetGridContract.tile_rect(tile, dimensions, tile_size)
	if rect.size.x <= 0 or rect.size.y <= 0:
		return null
	var payload := PGPlanetTileStore.new(_tile_root).read_tile(str(spec["tile"]), 0, tile)
	var image := _image_from_bytes(payload, rect.size, spec)
	if image == null:
		return null
	var key := _tile_key(layer, tile)
	var size := _image_bytes(image)
	_mutex.lock()
	if not _tile_cache.has(key):
		_tile_cache[key] = image
		_tile_order.append(key)
		_tile_bytes += size
		_trim_tiles_locked(key)
	_mutex.unlock()
	return image


## Mémoire occupée par l'entrée (couches pleines + tuiles chargées), en octets.
func memory_bytes() -> int:
	var total := 0
	for value in _layer_bytes.values():
		total += int(value)
	_mutex.lock()
	total += _tile_bytes
	_mutex.unlock()
	return total


func release() -> void:
	layers.clear()
	_layer_bytes.clear()
	_mutex.lock()
	_tile_cache.clear()
	_tile_order.clear()
	_tile_bytes = 0
	_mutex.unlock()


func set_layer(layer: String, image: Image) -> void:
	layers[layer] = image
	_layer_bytes[layer] = _image_bytes(image)


func configure_tiled(root: String, grid: Vector2i, size: int) -> void:
	tiled = true
	_tile_root = root
	dimensions = grid
	tile_size = size


func get_tile_root() -> String:
	return _tile_root


## Hash SHA-256 d'une couche (comparaisons d'identité à l'octet).
func layer_hash(layer: String) -> String:
	var image := layers.get(layer) as Image
	if image == null:
		return ""
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(image.get_data())
	return context.finish().hex_encode()


func _trim_tiles_locked(keep_key: String) -> void:
	while _tile_bytes > tile_budget_bytes and _tile_order.size() > 1:
		var oldest := _tile_order[0]
		if oldest == keep_key:
			break
		_tile_order.remove_at(0)
		var image := _tile_cache.get(oldest) as Image
		_tile_cache.erase(oldest)
		if image != null:
			_tile_bytes -= _image_bytes(image)


static func _tile_key(layer: String, tile: Vector2i) -> String:
	return "%s:%d:%d" % [layer, tile.x, tile.y]


static func _image_bytes(image: Image) -> int:
	return image.get_width() * image.get_height() * _bytes_per_pixel(image.get_format())


## Convertit des octets bruts d'une couche en Image. `bytes` : une cellule par
## `tile_bpp` ou par octets de couche d'exécution (4 pour f32/u32, 1 pour u8).
static func _image_from_bytes(bytes: PackedByteArray, size: Vector2i, spec: Dictionary) -> Image:
	if bytes.is_empty() or size.x <= 0 or size.y <= 0:
		return null
	var format := int(spec["format"])
	if bool(spec.get("u32_low_byte", false)):
		if bytes.size() != size.x * size.y * 4:
			return null
		var wide := Image.create_from_data(size.x, size.y, false, Image.FORMAT_RGBA8, bytes)
		wide.convert(Image.FORMAT_R8)
		return wide
	if bytes.size() != size.x * size.y * _bytes_per_pixel(format):
		return null
	return Image.create_from_data(size.x, size.y, false, format, bytes)


## Charge une couche depuis un dossier de sortie monolithique (maps/ et
## runtime_data/). Thread-safe. Renvoie null si la couche n'existe pas.
static func load_layer_from_directory(root: String, layer: String) -> Image:
	var spec: Dictionary = CATALOG.get(layer, {})
	if spec.is_empty():
		return null
	if spec.has("export"):
		var path := root.path_join("maps").path_join(str(spec["export"]) + ".png")
		if not FileAccess.file_exists(path):
			path = root.path_join(str(spec["export"]) + ".png")
		if not FileAccess.file_exists(path):
			return null
		var image := Image.load_from_file(path)
		if image == null or image.is_empty():
			return null
		if image.get_format() != Image.FORMAT_RGBA8:
			image.convert(Image.FORMAT_RGBA8)
		return image
	var manifest := read_runtime_manifest(root)
	if manifest.is_empty():
		return null
	var layers_value: Variant = manifest.get("layers", {})
	if not layers_value is Dictionary or not (layers_value as Dictionary).has(str(spec["runtime"])):
		return null
	var entry := (layers_value as Dictionary)[str(spec["runtime"])] as Dictionary
	var raw_dimensions: Array = manifest.get("dimensions", [0, 0])
	var size := Vector2i(int(raw_dimensions[0]), int(raw_dimensions[1]))
	var bytes := FileAccess.get_file_as_bytes(root.path_join(str(entry.get("path", ""))))
	var expected_bpc := 4 if (bool(spec.get("u32_low_byte", false)) or int(spec["format"]) == Image.FORMAT_RF) else 1
	if int(entry.get("bytes_per_cell", 0)) != expected_bpc:
		return null
	return _image_from_bytes(bytes, size, spec)


static func read_runtime_manifest(root: String) -> Dictionary:
	var path := root.path_join(PGRuntimeDataWriter.DIRECTORY_NAME).path_join(PGRuntimeDataWriter.MANIFEST_FILE)
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed as Dictionary if parsed is Dictionary else {}
