class_name PGHeightmapCodec
extends RefCounted

## Lot L13 — export de la hauteur de surface en données brutes.
##
## Deux formats sont produits à partir de la couche `geo` (canal R, mètres,
## datum absolu du générateur, le même que
## PlanetGenerationResult.get_surface_elevation_at()) :
##
## * `heightmap_16.png` : PNG niveaux de gris 16 bits par pixel (IHDR bit
##   depth 16, colour type 0). Godot 4.7 n'écrit que du PNG 8 bits
##   (Image.save_png convertit FORMAT_RF/RH en RGB8) et relit les PNG 16 bits
##   en 8 bits : ce fichier est donc encodé et décodé ici, sans dépendance
##   externe. Valeur stockée = round((h - h_min_m) / step_m), paramètres écrits
##   dans le JSON compagnon `heightmap_16.json`. step_m vaut 1 m tant que la
##   plage tient dans 65 535 m (erreur ≤ 0,5 m), sinon plage / 65 535 et le
##   JSON le signale (`step_exceeds_1m`).
## * `heightmap.exr` : Image FORMAT_RF (float32, mètres bruts) écrite par
##   Image.save_exr. Ce chemin dépend du module TinyEXR, absent des modèles
##   d'export (ERR_UNAVAILABLE) : l'erreur est rapportée, jamais fatale.

const FORMAT_ID := "png_gray16_be_quantized_v1"
const MAX_CODE := 65535
const PNG_SIGNATURE := [137, 80, 78, 71, 13, 10, 26, 10]
const PNG_FILTER_NONE := 0
const PNG_FILTER_SUB := 1
const PNG_FILTER_UP := 2
const PNG_FILTER_AVERAGE := 3
const PNG_FILTER_PAETH := 4
## TinyEXR (Godot 4.7) corrompt le tas sur certaines images minuscules
## (crash reproduit sur 8×4 FORMAT_RF). Les cartes du générateur font au moins
## 128×64 ; en dessous de ce seuil l'EXR est refusé au lieu de risquer un crash.
const MIN_EXR_PIXELS := 1024


## Paramètres de quantification pour une plage [min_h, max_h] en mètres.
static func quantization_for_range(min_h: float, max_h: float) -> Dictionary:
	if not is_finite(min_h) or not is_finite(max_h) or max_h < min_h:
		return {"h_min_m": 0.0, "step_m": 1.0, "step_exceeds_1m": false}
	# Base entière : avec un pas de 1 m, chaque code décode vers un mètre entier.
	var base := floorf(min_h)
	if max_h - base <= float(MAX_CODE):
		return {"h_min_m": base, "step_m": 1.0, "step_exceeds_1m": false}
	return {
		"h_min_m": min_h,
		"step_m": (max_h - min_h) / float(MAX_CODE),
		"step_exceeds_1m": true,
	}


## Encode un champ de hauteur en PNG gris 16 bits.
## `heights` contient width*height échantillons espacés de `stride` floats
## (4 pour une relecture RGBA32F de geo, 1 pour un tableau scalaire).
## Retourne {"ok", "png": PackedByteArray, "metadata": Dictionary}.
static func encode_png16(heights: PackedFloat32Array, stride: int,
		width: int, height: int) -> Dictionary:
	var pixel_count := width * height
	if width <= 0 or height <= 0 or stride <= 0 or heights.size() < (pixel_count - 1) * stride + 1:
		return {"ok": false, "reason": "invalid height buffer"}
	var min_h := INF
	var max_h := -INF
	var non_finite := 0
	for pixel_index in range(pixel_count):
		var h := heights[pixel_index * stride]
		if not is_finite(h):
			non_finite += 1
			continue
		if h < min_h:
			min_h = h
		if h > max_h:
			max_h = h
	var quant := quantization_for_range(min_h, max_h)
	var h_min: float = quant["h_min_m"]
	var inv_step: float = 1.0 / float(quant["step_m"])

	# Filtre PNG « Up » sur chaque ligne : les reliefs voisins diffèrent peu
	# d'une ligne à l'autre, ce qui rend les octets bien plus compressibles que
	# le filtre « None », pour un coût négligeable dans la boucle de quantification.
	var row_bytes := width * 2
	var raw := PackedByteArray()
	raw.resize(height * (row_bytes + 1))
	var previous := PackedInt32Array()
	previous.resize(width)
	previous.fill(0)
	var offset := 0
	for y in range(height):
		raw[offset] = PNG_FILTER_UP
		offset += 1
		var row_start := y * width
		for x in range(width):
			var h := heights[(row_start + x) * stride]
			var code := 0
			if is_finite(h):
				code = clampi(roundi((h - h_min) * inv_step), 0, MAX_CODE)
			var above := previous[x]
			raw[offset] = ((code >> 8) - (above >> 8)) & 0xFF
			raw[offset + 1] = ((code & 0xFF) - (above & 0xFF)) & 0xFF
			previous[x] = code
			offset += 2

	var ihdr := PackedByteArray()
	ihdr.resize(13)
	ihdr.encode_u32(0, _bswap32(width))
	ihdr.encode_u32(4, _bswap32(height))
	ihdr[8] = 16  # bit depth
	ihdr[9] = 0   # colour type : niveaux de gris
	ihdr[10] = 0  # compression deflate
	ihdr[11] = 0  # filtrage adaptatif standard
	ihdr[12] = 0  # non entrelacé
	var png := PackedByteArray(PNG_SIGNATURE)
	png.append_array(_chunk("IHDR", ihdr))
	png.append_array(_chunk("IDAT", zlib_compress(raw)))
	png.append_array(_chunk("IEND", PackedByteArray()))

	var metadata := {
		"format": FORMAT_ID,
		"width": width,
		"height": height,
		"bit_depth": 16,
		"h_min_m": h_min,
		"step_m": float(quant["step_m"]),
		"step_exceeds_1m": bool(quant["step_exceeds_1m"]),
		"max_quantization_error_m": float(quant["step_m"]) * 0.5,
		"data_min_m": min_h if is_finite(min_h) else 0.0,
		"data_max_m": max_h if is_finite(max_h) else 0.0,
		"non_finite_samples": non_finite,
		"decode": "h_m = h_min_m + value * step_m",
	}
	return {"ok": true, "png": png, "metadata": metadata}


## Décode un PNG gris 16 bits non entrelacé (les cinq filtres PNG sont gérés,
## pour relire aussi un fichier réenregistré par un autre outil).
## Retourne {"ok", "width", "height", "values": PackedInt32Array}.
static func decode_png16(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < 8 + 25 or bytes.slice(0, 8) != PackedByteArray(PNG_SIGNATURE):
		return {"ok": false, "reason": "not a PNG file"}
	var offset := 8
	var width := 0
	var height := 0
	var idat := PackedByteArray()
	while offset + 12 <= bytes.size():
		var length := _read_u32_be(bytes, offset)
		var type := bytes.slice(offset + 4, offset + 8).get_string_from_ascii()
		var data_start := offset + 8
		if data_start + length + 4 > bytes.size():
			return {"ok": false, "reason": "truncated chunk " + type}
		if type == "IHDR":
			width = _read_u32_be(bytes, data_start)
			height = _read_u32_be(bytes, data_start + 4)
			var bit_depth := bytes[data_start + 8]
			var colour_type := bytes[data_start + 9]
			var interlace := bytes[data_start + 12]
			if bit_depth != 16 or colour_type != 0 or interlace != 0:
				return {"ok": false, "reason": "expected non-interlaced 16-bit greyscale PNG (got depth %d, colour type %d, interlace %d)" % [bit_depth, colour_type, interlace]}
		elif type == "IDAT":
			idat.append_array(bytes.slice(data_start, data_start + length))
		elif type == "IEND":
			break
		offset = data_start + length + 4
	if width <= 0 or height <= 0 or idat.is_empty():
		return {"ok": false, "reason": "missing IHDR or IDAT"}
	var row_bytes := width * 2
	var expected := height * (row_bytes + 1)
	var raw := idat.decompress(expected, FileAccess.COMPRESSION_DEFLATE)
	if raw.size() != expected:
		return {"ok": false, "reason": "IDAT inflated to %d bytes, expected %d" % [raw.size(), expected]}
	var values := PackedInt32Array()
	values.resize(width * height)
	var previous_row := PackedByteArray()
	previous_row.resize(row_bytes)
	previous_row.fill(0)
	var row := PackedByteArray()
	row.resize(row_bytes)
	for y in range(height):
		var row_offset := y * (row_bytes + 1)
		var filter := raw[row_offset]
		for i in range(row_bytes):
			var value := raw[row_offset + 1 + i]
			var left := row[i - 2] if i >= 2 else 0
			var up := previous_row[i]
			var up_left := previous_row[i - 2] if i >= 2 else 0
			match filter:
				PNG_FILTER_NONE:
					pass
				PNG_FILTER_SUB:
					value += left
				PNG_FILTER_UP:
					value += up
				PNG_FILTER_AVERAGE:
					value += (left + up) >> 1
				PNG_FILTER_PAETH:
					value += _paeth(left, up, up_left)
				_:
					return {"ok": false, "reason": "unknown PNG filter %d" % filter}
			row[i] = value & 0xFF
		var value_offset := y * width
		for x in range(width):
			values[value_offset + x] = (row[x * 2] << 8) | row[x * 2 + 1]
		previous_row = row.duplicate()
	return {"ok": true, "width": width, "height": height, "values": values}


## Reconstruit une Image FORMAT_RF (mètres) depuis les codes 16 bits et les
## paramètres du JSON compagnon.
static func codes_to_image(values: PackedInt32Array, width: int, height: int,
		metadata: Dictionary) -> Image:
	if width <= 0 or height <= 0 or values.size() != width * height:
		return null
	var h_min := float(metadata.get("h_min_m", 0.0))
	var step := float(metadata.get("step_m", 1.0))
	var heights := PackedFloat32Array()
	heights.resize(values.size())
	for i in range(values.size()):
		heights[i] = h_min + float(values[i]) * step
	return Image.create_from_data(width, height, false, Image.FORMAT_RF, heights.to_byte_array())


## Lit `heightmap_16.png` + `heightmap_16.json` et renvoie une Image FORMAT_RF.
static func load_png16_image(png_path: String, metadata_path: String) -> Image:
	if not FileAccess.file_exists(png_path) or not FileAccess.file_exists(metadata_path):
		return null
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(metadata_path))
	if not parsed is Dictionary:
		return null
	var decoded := decode_png16(FileAccess.get_file_as_bytes(png_path))
	if not bool(decoded.get("ok", false)):
		push_warning("[PGHeightmapCodec] " + str(decoded.get("reason", "decode failed")))
		return null
	return codes_to_image(decoded["values"], int(decoded["width"]), int(decoded["height"]), parsed)


## Image FORMAT_RF du canal R d'une relecture RGBA32F (conversion native, sans
## boucle GDScript).
static func image_from_rgba32f(rgba32f: PackedByteArray, width: int, height: int) -> Image:
	if width <= 0 or height <= 0 or rgba32f.size() != width * height * 16:
		return null
	var image := Image.create_from_data(width, height, false, Image.FORMAT_RGBAF, rgba32f)
	image.convert(Image.FORMAT_RF)
	return image


## Écrit une Image FORMAT_RF en EXR float32 (Image.save_exr).
static func save_exr(image: Image, path: String) -> Error:
	if image == null or image.is_empty():
		return ERR_INVALID_DATA
	if image.get_width() * image.get_height() < MIN_EXR_PIXELS:
		return ERR_UNAVAILABLE
	if image.get_format() != Image.FORMAT_RF:
		image = image.duplicate()
		image.convert(Image.FORMAT_RF)
	return image.save_exr(path)


## Flux zlib (RFC 1950 : en-tête 2 octets + deflate + Adler-32). Godot 4.7
## produit déjà ce flux en mode COMPRESSION_DEFLATE (deflateInit2, windowBits
## 15) ; l'en-tête est tout de même vérifié et l'enveloppe ajoutée si une
## version future renvoyait du deflate brut.
static func zlib_compress(data: PackedByteArray) -> PackedByteArray:
	var compressed := data.compress(FileAccess.COMPRESSION_DEFLATE)
	if is_zlib_stream(compressed):
		return compressed
	var wrapped := PackedByteArray([0x78, 0x9C])
	wrapped.append_array(compressed)
	var adler := _adler32(data)
	wrapped.append_array(PackedByteArray([
		(adler >> 24) & 0xFF, (adler >> 16) & 0xFF, (adler >> 8) & 0xFF, adler & 0xFF,
	]))
	return wrapped


static func is_zlib_stream(data: PackedByteArray) -> bool:
	if data.size() < 6:
		return false
	return (data[0] & 0x0F) == 8 and (data[0] >> 4) <= 7 and ((data[0] << 8) | data[1]) % 31 == 0


## CRC-32 (polynôme PNG/zlib) calculé en C : Godot ne l'expose pas
## directement, mais le flux gzip produit par COMPRESSION_GZIP se termine par
## le CRC-32 (petit-boutiste) puis la taille des données non compressées.
static func crc32(data: PackedByteArray) -> int:
	var gzip := data.compress(FileAccess.COMPRESSION_GZIP)
	if gzip.size() < 18:
		return _crc32_table(data)
	return gzip.decode_u32(gzip.size() - 8)


static func _chunk(type: String, data: PackedByteArray) -> PackedByteArray:
	var type_and_data := type.to_ascii_buffer()
	type_and_data.append_array(data)
	var chunk := PackedByteArray()
	chunk.resize(4)
	chunk.encode_u32(0, _bswap32(data.size()))
	chunk.append_array(type_and_data)
	var crc := PackedByteArray()
	crc.resize(4)
	crc.encode_u32(0, _bswap32(crc32(type_and_data)))
	chunk.append_array(crc)
	return chunk


static func _bswap32(value: int) -> int:
	return ((value & 0xFF) << 24) | ((value >> 8) & 0xFF) << 16 | ((value >> 16) & 0xFF) << 8 | ((value >> 24) & 0xFF)


static func _read_u32_be(bytes: PackedByteArray, offset: int) -> int:
	return (bytes[offset] << 24) | (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3]


static func _paeth(a: int, b: int, c: int) -> int:
	var p := a + b - c
	var pa := absi(p - a)
	var pb := absi(p - b)
	var pc := absi(p - c)
	if pa <= pb and pa <= pc:
		return a
	if pb <= pc:
		return b
	return c


static func _adler32(data: PackedByteArray) -> int:
	var a := 1
	var b := 0
	for value in data:
		a = (a + value) % 65521
		b = (b + a) % 65521
	return (b << 16) | a


## Repli table-driven (utilisé seulement si le flux gzip est inattendu).
static func _crc32_table(data: PackedByteArray) -> int:
	var crc := 0xFFFFFFFF
	for value in data:
		crc ^= value
		for _bit in range(8):
			crc = (crc >> 1) ^ (0xEDB88320 if (crc & 1) != 0 else 0)
	return crc ^ 0xFFFFFFFF
