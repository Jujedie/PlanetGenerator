class_name PGGasGiantAtmosphere
extends RefCounted

## Lot L16 : géante gazeuse à 1 km² par cellule, générée à la demande.
##
## À rayon réaliste (Jupiter : 69 911 km), la grille à 1 km² fait environ
## 350 000 × 175 000 cellules, soit 61 milliards de cellules et 245 Go par
## couche de 4 octets : aucune génération complète n'est possible. La planète
## est donc décrite en deux niveaux.
##
## 1. Champ grossier (prepare) : le pipeline gazeux monolithique, inchangé, tourne
##    sur une grille de quelques milliers de cellules (2048 × 1024 par défaut,
##    environ 215 km par cellule pour Jupiter). Il fixe tout ce qui est
##    global : nombre de bandes (échelle de Rhines au rayon réel), profil des
##    jets, vortex, palette, et le colorant advecté. Le résultat tient en
##    mémoire (une quarantaine de Mo) et se recalcule à l'identique.
## 2. Détail fin (render_window / render_tile) : le shader gas_giant_tile.glsl
##    évalue la surface pour n'importe quelle fenêtre de la grille à 1 km² en
##    prolongeant la cascade turbulente jusqu'à la cellule. Chaque cellule est
##    une fonction pure de ses coordonnées globales, de la graine et du champ
##    grossier. Le résultat ne dépend ni de la taille de la fenêtre, ni de
##    l'ordre des requêtes, ni des tuiles voisines, et deux tuiles contiguës se
##    raccordent sans couture.
##
## Tous les appels GPU (prepare, render_*) doivent partir du même thread, le
## worker GPU du service (PGGPUGenerationWorker) : voir les méthodes asynchrones
## de PGGasGiantAtmosphereService ou de PGPlanetCache.
##
## Paramètres optionnels (tests, réglages avancés) :
##   gas_giant_coarse_width  largeur du champ grossier, 256..4096 (défaut 2048)
##   gas_giant_tile_size     côté d'une tuile, 64..4096 (défaut 1024)
##   gas_giant_detail_gain   amplitude du détail fin (défaut 4,0 ; 0 = aucun :
##                           avec un champ grossier de la largeur de la grille
##                           fine, le rendu est alors celui de la carte entière)
##   gas_giant_rhines_radius_km  rayon de l'échelle de Rhines (défaut : rayon
##                           réel ramené à la référence de Jupiter)

const GasGiantPhase := preload("res://addons/planet_generator/runtime/gpu/phases/gas_giant_phase.gd")

const TILE_SHADER_PATH := "res://addons/planet_generator/runtime/shaders/compute/gas_giant_tile.glsl"
const TILE_SHADER_NAME := "gas_giant_tile"

## Rayon à partir duquel l'échelle de Rhines quitte celle des maquettes (frontière monolithique).
const RHINES_BLEND_START_KM := 1630.0
## Rayon moyen de Jupiter (km) : référence de l'échelle de Rhines du générateur
## (12 bandes par hémisphère à 10 h de rotation et jets de 4 unités).
const JUPITER_RADIUS_KM := 69911.0
const DEFAULT_COARSE_WIDTH := 2048
const MIN_COARSE_WIDTH := 256
const MAX_COARSE_WIDTH := 4096
const DEFAULT_TILE_SIZE := 1024
const MIN_TILE_SIZE := 64
const MAX_TILE_SIZE := 4096
const DEFAULT_DETAIL_GAIN := 4.0
const LOG_TAG := "PGGasGiantAtmosphere"

var params: Dictionary
var radius_km: float = 0.0
## Grille à 1 km² par cellule : jamais allouée en entier.
var fine_dimensions: Vector2i = Vector2i.ZERO
var coarse_dimensions: Vector2i = Vector2i.ZERO
var tile_size: int = DEFAULT_TILE_SIZE
var detail_gain: float = DEFAULT_DETAIL_GAIN
## Structure physique CPU (profil, vortex, palette) : voir
## PGGasGiantPhase.build_structure().
var structure: Dictionary = {}
## Colorant grossier final (RGBA32F brut) et carte entière à la résolution
## grossière (RGBA8), produits par prepare().
var coarse_dye: PackedByteArray = PackedByteArray()
var overview: Image = null
var prepared: bool = false
var prepare_ms: int = 0
var last_render_ms: int = 0
var rendered_cells: int = 0

var _coarse_params: Dictionary
var _gpu: PGGPUContext = null
var _param_buffer: RID
var _profile_buffer: RID
var _vortex_buffer: RID
var _tile_set0: RID
var _out_size: int = 0
var _cleaned_up: bool = false


## Vrai si la génération gazeuse de ces paramètres sort de l'enveloppe
## monolithique (rayon d'environ 1630 km et plus) : elle passe alors par le champ
## grossier et les tuiles à la demande.
static func applies_to(generation_params: Dictionary) -> bool:
	if int(generation_params.get("planet_type", 0)) != PGPlanetGridContract.GAS_GIANT_TYPE:
		return false
	if bool(generation_params.get("gas_giant_force_atmospheric", false)):
		return true
	var dimensions := PGPlanetGridContract.dimensions_for_type(
		float(generation_params.get("planet_radius", 150.0)), PGPlanetGridContract.GAS_GIANT_TYPE)
	return not PGTiledGlobalGenerator.fits_monolithic_envelope(dimensions)


static func fine_dimensions_for(generation_params: Dictionary) -> Vector2i:
	return PGPlanetGridContract.dimensions_for_type(
		float(generation_params.get("planet_radius", 150.0)), PGPlanetGridContract.GAS_GIANT_TYPE)


## Largeur du champ grossier retenue pour ces paramètres.
static func coarse_width_for(generation_params: Dictionary) -> int:
	var fine := fine_dimensions_for(generation_params)
	var width := clampi(int(generation_params.get("gas_giant_coarse_width", DEFAULT_COARSE_WIDTH)),
		MIN_COARSE_WIDTH, MAX_COARSE_WIDTH)
	if bool(generation_params.get("gas_giant_coarse_equals_fine", false)):
		width = fine.x
	return mini(width, fine.x)


## Paramètres de la passe grossière : mêmes réglages, grille plus petite, échelle
## de Rhines au rayon réel ramené à la référence de Jupiter. C'est aussi ce que
## génère le pipeline classique pour une géante au-delà de l'enveloppe
## monolithique (carte globale à la résolution grossière).
static func coarse_parameters(generation_params: Dictionary) -> Dictionary:
	var fine := fine_dimensions_for(generation_params)
	var coarse_width := coarse_width_for(generation_params)
	var coarse := Vector2i(coarse_width, maxi(1, int(round(float(coarse_width) * 0.5))))
	if coarse_width == fine.x:
		coarse = fine
	var radius := clampf(float(generation_params.get("planet_radius", JUPITER_RADIUS_KM)), 1.0,
		PGPlanetGridContract.MAX_GAS_GIANT_RADIUS_KM)
	var result := generation_params.duplicate(true)
	result["resolution"] = coarse
	result["global_dimensions"] = coarse
	result["planet_type"] = PGPlanetGridContract.GAS_GIANT_TYPE
	result["global_cell_area_km2"] = PGPlanetGridContract.effective_cell_area_km2(radius, coarse)
	result["gas_giant_atmospheric"] = true
	if not result.has("gas_giant_rhines_radius_km"):
		result["gas_giant_rhines_radius_km"] = rhines_radius_for(radius)
	return result


## Rayon utilisé pour l'échelle de Rhines d'une géante de rayon réel `radius`.
## Jusqu'à la frontière du chemin monolithique (~1630 km) c'est le rayon lui-même
## (comme les maquettes) ; de là à Jupiter il est interpolé en logarithme vers la
## référence de Jupiter (150 km, 12 bandes), pour qu'aucun saut de bandes n'apparaisse
## à la frontière ; au-delà de Jupiter il croît proportionnellement au rayon.
static func rhines_radius_for(radius: float) -> float:
	var ref := GasGiantPhase.RHINES_REF_RADIUS_KM
	if radius <= RHINES_BLEND_START_KM:
		return radius
	if radius >= JUPITER_RADIUS_KM:
		return ref * radius / JUPITER_RADIUS_KM
	var t := log(radius / RHINES_BLEND_START_KM) / log(JUPITER_RADIUS_KM / RHINES_BLEND_START_KM)
	return exp(lerpf(log(RHINES_BLEND_START_KM), log(ref), t))


func _init(generation_params: Dictionary) -> void:
	params = generation_params.duplicate(true)
	radius_km = clampf(float(params.get("planet_radius", JUPITER_RADIUS_KM)), 1.0,
		PGPlanetGridContract.MAX_GAS_GIANT_RADIUS_KM)
	fine_dimensions = fine_dimensions_for(params)
	_coarse_params = coarse_parameters(params)
	coarse_dimensions = _coarse_params["resolution"]
	tile_size = clampi(int(params.get("gas_giant_tile_size", DEFAULT_TILE_SIZE)), MIN_TILE_SIZE, MAX_TILE_SIZE)
	detail_gain = maxf(float(params.get("gas_giant_detail_gain", DEFAULT_DETAIL_GAIN)), 0.0)
	structure = GasGiantPhase.build_structure(_coarse_params)


## Identifiant des paramètres du champ (pour les caches) : tout ce qui change
## les pixels y figure.
func field_signature() -> String:
	var parts: Array = [
		radius_km, int(params.get("seed", 0)), float(params.get("avg_temperature", 15.0)),
		float(params.get("rotation_period_hours", 24.0)), coarse_dimensions, detail_gain,
		float(params.get("gas_giant_num_bands", 12)), float(params.get("gas_giant_jet_strength", 4.0)),
		float(params.get("gas_giant_eddy_strength", 2.5)), float(params.get("gas_giant_advection_dt", 1.4)),
		int(params.get("gas_giant_advection_iterations", 40)), float(params.get("gas_giant_target_sharpen", 1.18)),
		float(_coarse_params["gas_giant_rhines_radius_km"]),
	]
	return str(hash(parts))


## Taille d'une cellule à l'équateur (km).
func cell_size_km() -> float:
	return TAU * radius_km / float(fine_dimensions.x)


func tile_grid() -> Vector2i:
	return PGPlanetGridContract.tile_grid_dimensions(fine_dimensions, tile_size)


func tile_rect(tile: Vector2i) -> Rect2i:
	return PGPlanetGridContract.tile_rect(tile, fine_dimensions, tile_size)


## Cellule de la grille fine contenant la position (longitude, latitude) en radians.
func world_to_cell(longitude: float, latitude: float) -> Vector2i:
	return PGPlanetGridContract.world_to_global_cell(longitude, latitude, fine_dimensions)


func cell_to_tile(cell: Vector2i) -> Vector2i:
	return (PGPlanetGridContract.cell_to_tile(cell, fine_dimensions, tile_size) as Dictionary)["tile"]


## Mémoire CPU tenue par le champ grossier (octets).
func memory_bytes() -> int:
	var total := coarse_dye.size()
	if overview != null:
		total += overview.get_width() * overview.get_height() * 4
	return total


# ---------------------------------------------------------------------------
# Champ grossier
# ---------------------------------------------------------------------------

## Calcule le champ grossier. À appeler depuis le worker GPU. Renvoie false si
## aucun RenderingDevice n'est disponible.
func prepare() -> bool:
	if prepared:
		return true
	var started := Time.get_ticks_msec()
	var w := coarse_dimensions.x
	var h := coarse_dimensions.y
	var gpu := PGGPUContext.new(coarse_dimensions)
	if gpu == null or gpu.rd == null:
		push_error("[PGGasGiantAtmosphere] Aucun RenderingDevice : champ grossier impossible")
		return false
	var orchestrator := PGGPUOrchestrator.new(gpu, coarse_dimensions, _coarse_params)
	if orchestrator == null or orchestrator.rd == null:
		push_error("[PGGasGiantAtmosphere] Orchestrateur indisponible")
		gpu.cleanup()
		return false
	var phase := GasGiantPhase.new(orchestrator)
	phase.run(_coarse_params, w, h)
	var field: Dictionary = phase.last_field
	if field.is_empty():
		orchestrator.cleanup()
		return false
	gpu.sync_for_cpu("gas_atmosphere_coarse")
	var final_bytes := gpu.readback_texture_raw("final_map")
	coarse_dye = gpu.readback_texture_raw(str(field["dye_texture_name"]))
	orchestrator.cleanup()
	if final_bytes.size() != w * h * 4 or coarse_dye.size() != w * h * 16:
		push_error("[PGGasGiantAtmosphere] Lecture du champ grossier incohérente")
		coarse_dye = PackedByteArray()
		return false
	overview = Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, final_bytes)
	prepared = true
	prepare_ms = Time.get_ticks_msec() - started
	return true


# ---------------------------------------------------------------------------
# Détail fin
# ---------------------------------------------------------------------------

## Image RGBA8 de la fenêtre `origin`/`size` de la grille fine (cellules). La
## longitude se raccorde (colonnes hors grille ramenées dans [0, largeur[), la
## latitude est bornée. Les fenêtres plus grandes qu'une tuile sont calculées
## par morceaux : le résultat est le même. À appeler depuis le worker GPU.
func render_window(origin: Vector2i, size: Vector2i) -> Image:
	if size.x <= 0 or size.y <= 0:
		return null
	if not prepared and not prepare():
		return null
	if not _ensure_renderer():
		return null
	var started := Time.get_ticks_msec()
	if size.x <= tile_size and size.y <= tile_size:
		var single := _render_chunk(origin, size)
		last_render_ms = Time.get_ticks_msec() - started
		return single
	var result := Image.create(size.x, size.y, false, Image.FORMAT_RGBA8)
	var y := 0
	while y < size.y:
		var chunk_h := mini(tile_size, size.y - y)
		var x := 0
		while x < size.x:
			var chunk_w := mini(tile_size, size.x - x)
			var piece := _render_chunk(origin + Vector2i(x, y), Vector2i(chunk_w, chunk_h))
			if piece == null:
				return null
			result.blit_rect(piece, Rect2i(Vector2i.ZERO, piece.get_size()), Vector2i(x, y))
			x += chunk_w
		y += chunk_h
	last_render_ms = Time.get_ticks_msec() - started
	return result


## Image RGBA8 d'une tuile de la grille de tuiles (côté tile_size, plus petite
## en bordure de planète).
func render_tile(tile: Vector2i) -> Image:
	var rect := tile_rect(tile)
	if rect.size.x <= 0 or rect.size.y <= 0:
		return null
	return render_window(rect.position, rect.size)


## Fenêtre centrée sur une position (longitude/latitude en radians), pratique
## pour un zoom : `size` cellules de 1 km².
func render_around(longitude: float, latitude: float, size: Vector2i) -> Image:
	var center := world_to_cell(longitude, latitude)
	return render_window(center - size / 2, size)


## Carte entière à une largeur donnée (aperçu), avec la même fonction de
## surface que les tuiles mais sans détail fin au-delà de la cellule. Pour
## `width` égal à la largeur grossière, renvoie la carte de la passe grossière.
func render_overview(width: int = 0) -> Image:
	if not prepared and not prepare():
		return null
	if width <= 0 or width == coarse_dimensions.x:
		return overview
	var target_w := clampi(width, 16, coarse_dimensions.x)
	var copy := overview.duplicate() as Image
	copy.resize(target_w, maxi(1, target_w / 2), Image.INTERPOLATE_LANCZOS)
	return copy


func _render_chunk(origin: Vector2i, size: Vector2i) -> Image:
	var tile_set1 := _create_tile_set1(origin, size)
	if not tile_set1[0].is_valid():
		return null
	var rd := _gpu.rd
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, _gpu.pipelines[TILE_SHADER_NAME])
	rd.compute_list_bind_uniform_set(list, _tile_set0, 0)
	rd.compute_list_bind_uniform_set(list, tile_set1[0], 1)
	# Seule la fenêtre demandée est calculée.
	var window_groups := PGGPUContext.groups_for(size)
	rd.compute_list_dispatch(list, window_groups.x, window_groups.y, 1)
	rd.compute_list_end()
	_gpu.submit_gpu_work()
	var bytes := _gpu.readback_texture_raw("gas_tile_out")
	_gpu.release_rid(tile_set1[0])
	_gpu.release_rid(tile_set1[1])
	if bytes.size() != _out_size * _out_size * 4:
		return null
	var full := Image.create_from_data(_out_size, _out_size, false, Image.FORMAT_RGBA8, bytes)
	rendered_cells += size.x * size.y
	if size.x == _out_size and size.y == _out_size:
		return full
	return full.get_region(Rect2i(0, 0, size.x, size.y))


func _create_tile_set1(origin: Vector2i, size: Vector2i) -> Array[RID]:
	var rd := _gpu.rd
	var tile_bytes := PackedByteArray()
	tile_bytes.resize(32)
	tile_bytes.encode_s32(0, origin.x)
	tile_bytes.encode_s32(4, origin.y)
	tile_bytes.encode_s32(8, size.x)
	tile_bytes.encode_s32(12, size.y)
	tile_bytes.encode_s32(16, coarse_dimensions.x)
	tile_bytes.encode_s32(20, coarse_dimensions.y)
	var tile_buffer := rd.uniform_buffer_create(tile_bytes.size(), tile_bytes)
	var uniforms: Array[RDUniform] = [
		PGGPUContext.uniform_buffer_uniform(0, _param_buffer),
		PGGPUContext.storage_buffer_uniform(1, _profile_buffer),
		PGGPUContext.storage_buffer_uniform(2, _vortex_buffer),
		PGGPUContext.uniform_buffer_uniform(3, tile_buffer),
	]
	var set1 := rd.uniform_set_create(uniforms, _gpu.shaders[TILE_SHADER_NAME], 1)
	return [set1, tile_buffer]


## Crée (une fois) le contexte de rendu des tuiles : texture du colorant
## grossier, texture de sortie, tampons du profil, des vortex et des
## paramètres. Les textures d'état de PGGPUContext restent minuscules (16×16).
func _ensure_renderer() -> bool:
	if _gpu != null:
		return true
	_gpu = PGGPUContext.new(Vector2i(16, 16))
	if _gpu == null or _gpu.rd == null:
		_gpu = null
		return false
	if not _gpu.load_compute_shader(TILE_SHADER_PATH, TILE_SHADER_NAME):
		push_error("[PGGasGiantAtmosphere] Shader de tuile indisponible")
		_gpu.cleanup()
		_gpu = null
		return false
	var rd := _gpu.rd

	var dye_format := RDTextureFormat.new()
	dye_format.width = coarse_dimensions.x
	dye_format.height = coarse_dimensions.y
	dye_format.format = PGGPUContext.FORMAT_STATE
	dye_format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	var dye_texture := rd.texture_create(dye_format, RDTextureView.new(), [coarse_dye])

	_out_size = tile_size
	var out_format := RDTextureFormat.new()
	out_format.width = _out_size
	out_format.height = _out_size
	out_format.format = PGGPUContext.FORMAT_RGBA8
	out_format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	var out_texture := rd.texture_create(out_format, RDTextureView.new())
	if not dye_texture.is_valid() or not out_texture.is_valid():
		push_error("[PGGasGiantAtmosphere] Textures de tuile non créées")
		_release_renderer()
		return false
	_gpu.textures["gas_coarse_dye"] = dye_texture
	_gpu.textures["gas_tile_out"] = out_texture

	var profile_bytes: PackedByteArray = structure["profile"]["bytes"]
	_profile_buffer = rd.storage_buffer_create(profile_bytes.size(), profile_bytes)
	var vortex_bytes: PackedByteArray = structure["vortex_bytes"]
	_vortex_buffer = rd.storage_buffer_create(vortex_bytes.size(), vortex_bytes)
	var param_bytes := _param_bytes()
	_param_buffer = rd.uniform_buffer_create(param_bytes.size(), param_bytes)

	var set0_uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, dye_texture),
		PGGPUContext.image_uniform(1, out_texture),
	]
	_tile_set0 = rd.uniform_set_create(set0_uniforms, _gpu.shaders[TILE_SHADER_NAME], 0)
	if not _tile_set0.is_valid() or not _profile_buffer.is_valid() or not _param_buffer.is_valid():
		push_error("[PGGasGiantAtmosphere] Ressources de tuile invalides")
		_release_renderer()
		return false
	return true


## Bloc FinalParams (std140) du shader : mêmes champs que la carte entière,
## avec les dimensions de la grille FINE et l'amplitude du détail.
func _param_bytes() -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(112)
	var palette: Array = structure["palette"]
	bytes.encode_u32(0, int(_coarse_params.get("seed", 12345)))
	bytes.encode_u32(4, fine_dimensions.x)
	bytes.encode_u32(8, fine_dimensions.y)
	bytes.encode_u32(12, (structure["vortices"] as Array).size())
	bytes.encode_float(16, float(fine_dimensions.x) / (2.0 * PI))
	bytes.encode_float(20, float(_coarse_params.get("avg_temperature", 15.0)))
	bytes.encode_float(24, float(structure["band_count"]))
	bytes.encode_float(28, detail_gain)
	bytes.encode_float(32, float(structure["polar_lat_n"]))
	bytes.encode_float(36, float(structure["polar_lat_s"]))
	bytes.encode_float(40, 0.0)
	bytes.encode_float(44, 0.0)
	for i in range(4):
		var color: Color = palette[i]
		bytes.encode_float(48 + i * 16, color.r)
		bytes.encode_float(52 + i * 16, color.g)
		bytes.encode_float(56 + i * 16, color.b)
		bytes.encode_float(60 + i * 16, 1.0)
	return bytes


func _release_renderer() -> void:
	if _gpu == null:
		return
	var rd := _gpu.rd
	if rd != null:
		_gpu.sync_for_cpu("gas_atmosphere_release")
		for buffer in [_param_buffer, _profile_buffer, _vortex_buffer]:
			if buffer is RID and (buffer as RID).is_valid():
				_gpu.release_rid(buffer)
		if _tile_set0.is_valid() and rd.uniform_set_is_valid(_tile_set0):
			_gpu.release_rid(_tile_set0)
	_param_buffer = RID()
	_profile_buffer = RID()
	_vortex_buffer = RID()
	_tile_set0 = RID()
	_gpu.cleanup()
	_gpu = null


## Libère les ressources GPU (à appeler depuis le worker GPU) et la mémoire du
## champ grossier.
func cleanup() -> void:
	if _cleaned_up:
		return
	_cleaned_up = true
	_release_renderer()
	coarse_dye = PackedByteArray()
	overview = null
	prepared = false
