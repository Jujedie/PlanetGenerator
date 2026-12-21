class_name PGPlanetPreview
extends RefCounted

## Lot L18 : aperçu 512×256 d'une planète (couleur finale, altitude, masque
## d'eau), gardé en mémoire pour toutes les planètes connues afin d'alimenter
## les vues galaxie et système sans régénérer quoi que ce soit.
##
## Les trois couches sont stockées compressées (zstd, sans perte) : environ
## 0,4 Mo par aperçu, soit moins de 60 Mo pour 100 planètes. Les images sont
## reconstruites à la demande.
##
## L'aperçu est produit par la passe grossière du générateur (voir
## PGPlanetCache.preview_grid()), pas par réduction de la planète complète : il
## est donc identique à l'octet que la planète ait déjà été générée ou non.

const WIDTH := 512
const HEIGHT := 256
const FORMAT_VERSION := 1
const MAGIC := "PGPV"

var descriptor_id: String = ""
var output_revision: int = 0
var sea_level_m: float = 0.0
## Taille de la grille de génération dont l'aperçu est issu (information).
var source_dimensions: Vector2i = Vector2i.ZERO

var _color_z: PackedByteArray = PackedByteArray()      # RGB8, WIDTH*HEIGHT*3
var _altitude_z: PackedByteArray = PackedByteArray()   # RH (demi-flottant), WIDTH*HEIGHT*2
var _water_z: PackedByteArray = PackedByteArray()      # R8 : 0 terre, 1 eau salée, 2 eau douce
var _has_altitude: bool = false
var _has_water: bool = false


## Construit un aperçu depuis les images pleine résolution d'une génération.
## `altitude` (FORMAT_RF, mètres) et `water` (FORMAT_R8) peuvent être null
## (géante gazeuse).
static func build(id: String, revision: int, color: Image, altitude: Image,
		water: Image, sea_level: float, source_size: Vector2i) -> PGPlanetPreview:
	var preview := PGPlanetPreview.new()
	preview.descriptor_id = id
	preview.output_revision = revision
	preview.sea_level_m = sea_level
	preview.source_dimensions = source_size

	var small_color := color.duplicate() as Image
	if small_color.get_format() != Image.FORMAT_RGBA8:
		small_color.convert(Image.FORMAT_RGBA8)
	_resize(small_color, Image.INTERPOLATE_BILINEAR)
	small_color.convert(Image.FORMAT_RGB8)
	preview._color_z = small_color.get_data().compress(FileAccess.COMPRESSION_ZSTD)

	if altitude != null:
		var small_alt := altitude.duplicate() as Image
		if small_alt.get_format() != Image.FORMAT_RF:
			small_alt.convert(Image.FORMAT_RF)
		_resize(small_alt, Image.INTERPOLATE_BILINEAR)
		small_alt.convert(Image.FORMAT_RH)
		preview._altitude_z = small_alt.get_data().compress(FileAccess.COMPRESSION_ZSTD)
		preview._has_altitude = true
	if water != null:
		var small_water := water.duplicate() as Image
		if small_water.get_format() != Image.FORMAT_R8:
			small_water.convert(Image.FORMAT_R8)
		_resize(small_water, Image.INTERPOLATE_NEAREST)
		preview._water_z = small_water.get_data().compress(FileAccess.COMPRESSION_ZSTD)
		preview._has_water = true
	return preview


func has_altitude() -> bool:
	return _has_altitude


func has_water() -> bool:
	return _has_water


func get_size() -> Vector2i:
	return Vector2i(WIDTH, HEIGHT)


## Couleur finale, RGB8 512×256.
func get_color_image() -> Image:
	return _decode(_color_z, WIDTH * HEIGHT * 3, Image.FORMAT_RGB8)


## Altitude en mètres, FORMAT_RH (demi-flottant) 512×256. Soustraire
## sea_level_m pour obtenir l'altitude au-dessus de la mer.
func get_altitude_image() -> Image:
	if not _has_altitude:
		return null
	return _decode(_altitude_z, WIDTH * HEIGHT * 2, Image.FORMAT_RH)


## Masque d'eau, R8 512×256 : 0 terre, 1 eau salée, 2 eau douce.
func get_water_image() -> Image:
	if not _has_water:
		return null
	return _decode(_water_z, WIDTH * HEIGHT, Image.FORMAT_R8)


func get_color_texture() -> ImageTexture:
	return ImageTexture.create_from_image(get_color_image())


## Mémoire occupée par l'aperçu, en octets.
func memory_bytes() -> int:
	return _color_z.size() + _altitude_z.size() + _water_z.size()


func to_bytes() -> PackedByteArray:
	var payload := {
		"magic": MAGIC,
		"format": FORMAT_VERSION,
		"id": descriptor_id,
		"revision": output_revision,
		"sea_level": sea_level_m,
		"source": [source_dimensions.x, source_dimensions.y],
		"color": _color_z,
		"altitude": _altitude_z,
		"water": _water_z,
	}
	return var_to_bytes(payload)


static func from_bytes(bytes: PackedByteArray) -> PGPlanetPreview:
	var parsed: Variant = bytes_to_var(bytes) if not bytes.is_empty() else null
	if not parsed is Dictionary:
		return null
	var data := parsed as Dictionary
	if str(data.get("magic", "")) != MAGIC or int(data.get("format", 0)) != FORMAT_VERSION:
		return null
	var preview := PGPlanetPreview.new()
	preview.descriptor_id = str(data.get("id", ""))
	preview.output_revision = int(data.get("revision", 0))
	preview.sea_level_m = float(data.get("sea_level", 0.0))
	var source: Variant = data.get("source", [0, 0])
	if source is Array and source.size() >= 2:
		preview.source_dimensions = Vector2i(int(source[0]), int(source[1]))
	preview._color_z = data.get("color", PackedByteArray())
	preview._altitude_z = data.get("altitude", PackedByteArray())
	preview._water_z = data.get("water", PackedByteArray())
	preview._has_altitude = not preview._altitude_z.is_empty()
	preview._has_water = not preview._water_z.is_empty()
	if preview._color_z.is_empty():
		return null
	return preview


static func _resize(image: Image, interpolation: Image.Interpolation) -> void:
	if image.get_width() != WIDTH or image.get_height() != HEIGHT:
		image.resize(WIDTH, HEIGHT, interpolation)


static func _decode(compressed: PackedByteArray, raw_size: int, format: Image.Format) -> Image:
	if compressed.is_empty():
		return null
	var raw := compressed.decompress(raw_size, FileAccess.COMPRESSION_ZSTD)
	if raw.size() != raw_size:
		return null
	return Image.create_from_data(WIDTH, HEIGHT, false, format, raw)
