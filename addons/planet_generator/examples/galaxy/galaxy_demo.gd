extends Control

## Lot L18 : démo galaxie. Cent planètes décrites par une graine et des
## paramètres, aucune stockée : les aperçus 512×256 se génèrent en arrière-plan
## (les plus proches du curseur d'abord), et la planète survolée se génère en
## entier à l'approche. La mémoire reste bornée par le budget du cache.
##
## Souris : déplace le vaisseau ; maintenir le curseur sur une planète la charge ;
## clic : l'épingle (elle n'est plus évincée). S : sauvegarde les descripteurs
## (user://galaxy_demo_save.json). Échap : quitte.

const PLANET_COUNT := 100
const APPROACH_RADIUS := 36.0
const APPROACH_DELAY_SEC := 0.8
const MEMORY_BUDGET_BYTES := 192 * 1024 * 1024
const SAVE_PATH := "user://galaxy_demo_save.json"

var _descriptors: Array[PGPlanetDescriptor] = []
var _positions: PackedVector2Array = PackedVector2Array()
var _cache: PGPlanetCache = null
var _preview_requests: Dictionary = {}      # indice -> PGPlanetRequest
var _preview_textures: Dictionary = {}      # indice -> ImageTexture
var _planet_request: PGPlanetRequest = null
var _planet_index := -1
var _hover_index := -1
var _hover_time := 0.0
var _landed: PGPlanetCacheEntry = null
var _landed_texture: ImageTexture = null
var _pinned: PGPlanetCacheEntry = null
var _worst_frame_ms := 0.0
var _hud_worst_ms := 0.0
var _hud_timer := 0.0
var _message := ""


func _ready() -> void:
	set_process(true)
	if not PlanetGeneratorService.is_runtime_available():
		_message = "PlanetGeneratorServiceRuntime absent : active le plugin Planet Generator."
		return
	_cache = PlanetGeneratorService.get_runtime().get_planet_cache()
	_cache.memory_budget_bytes = MEMORY_BUDGET_BYTES
	_cache.preview_ready.connect(_on_preview_ready)
	_cache.version_mismatch.connect(func(_descriptor: PGPlanetDescriptor, info: Dictionary) -> void:
		_message = str(info.get("message", "")))
	_descriptors = _load_or_build()
	_positions = PGGalaxyDemoCatalog.positions(_descriptors.size(), get_viewport_rect().size)
	for index in range(_descriptors.size()):
		_preview_requests[index] = _cache.request_preview(_descriptors[index], -1.0)
	_refresh_priorities()


func _load_or_build() -> Array[PGPlanetDescriptor]:
	if FileAccess.file_exists(SAVE_PATH):
		var outdated: Array = []
		var restored := PGGalaxyDemoCatalog.from_json(FileAccess.get_file_as_string(SAVE_PATH), outdated)
		if restored.size() == PLANET_COUNT:
			if not outdated.is_empty():
				_message = "%d planètes d'une sauvegarde ancienne ne donneraient plus la même planète." % outdated.size()
			return restored
	return PGGalaxyDemoCatalog.build(20261221, PLANET_COUNT)


func _process(delta: float) -> void:
	_worst_frame_ms = maxf(_worst_frame_ms, delta * 1000.0)
	_hud_timer += delta
	if _hud_timer >= 1.0:
		_hud_timer = 0.0
		_hud_worst_ms = _worst_frame_ms
		_worst_frame_ms = 0.0
	if _cache == null:
		return
	var mouse := get_local_mouse_position()
	var nearest := -1
	var nearest_distance := APPROACH_RADIUS
	for index in range(_positions.size()):
		var distance := _positions[index].distance_to(mouse)
		if distance < nearest_distance:
			nearest_distance = distance
			nearest = index
	if nearest != _hover_index:
		_hover_index = nearest
		_hover_time = 0.0
	elif nearest >= 0:
		_hover_time += delta
		if _hover_time >= APPROACH_DELAY_SEC and nearest != _planet_index:
			_approach(nearest)
	_refresh_priorities()
	queue_redraw()


## Plus un aperçu est proche du vaisseau, plus sa priorité est haute.
func _refresh_priorities() -> void:
	var mouse := get_local_mouse_position()
	for index in _preview_requests.keys():
		var request := _preview_requests[index] as PGPlanetRequest
		if request.is_done():
			continue
		request.set_priority(-_positions[index].distance_to(mouse) / 1000.0)


func _approach(index: int) -> void:
	# Une planète à la fois : la demande précédente, devenue inutile, est annulée.
	if _planet_request != null and not _planet_request.is_done():
		_planet_request.cancel("moved_away")
	_planet_index = index
	_planet_request = _cache.request_planet(_descriptors[index], PGPlanetCacheEntry.DEFAULT_LAYERS, 1000.0)
	_planet_request.completed.connect(_on_planet_ready.bind(index), CONNECT_ONE_SHOT)


func _on_planet_ready(entry: PGPlanetCacheEntry, index: int) -> void:
	if index != _planet_index:
		return
	_landed = entry
	_landed_texture = ImageTexture.create_from_image(entry.get_layer_image("color"))


func _on_preview_ready(descriptor_id: String, preview: PGPlanetPreview) -> void:
	for index in range(_descriptors.size()):
		if _descriptors[index].get_id() == descriptor_id:
			_preview_textures[index] = preview.get_color_texture()
			_preview_requests.erase(index)
			break
	queue_redraw()


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_ESCAPE:
			get_tree().quit()
		elif event.keycode == KEY_S and not _descriptors.is_empty():
			var text := PGGalaxyDemoCatalog.to_json(_descriptors)
			var file := FileAccess.open(SAVE_PATH, FileAccess.WRITE)
			if file != null:
				file.store_string(text)
				file.close()
				_message = "Sauvegarde : %d planètes, %d Ko." % [_descriptors.size(), text.length() / 1024]
	elif event is InputEventMouseButton and event.pressed and _landed != null:
		if _pinned != null:
			_cache.unpin(_pinned)
		_pinned = _landed
		_cache.pin(_pinned)
		_message = "Planète épinglée : elle reste en mémoire."


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.02, 0.02, 0.06))
	var font := ThemeDB.fallback_font
	for index in range(_positions.size()):
		var center := _positions[index]
		var texture := _preview_textures.get(index) as Texture2D
		if texture != null:
			draw_texture_rect(texture, Rect2(center - Vector2(16, 8), Vector2(32, 16)), false)
		else:
			draw_circle(center, 3.0, Color(0.4, 0.4, 0.5))
		if index == _planet_index:
			draw_arc(center, 14.0, 0.0, TAU, 24, Color(1, 0.9, 0.3), 1.5)
	if _hover_index >= 0:
		draw_string(font, _positions[_hover_index] + Vector2(18, -10),
			"%s  %.0f km" % [_descriptors[_hover_index].planet_name, _descriptors[_hover_index].get_planet_radius_km()],
			HORIZONTAL_ALIGNMENT_LEFT, -1, 14)
	if _landed_texture != null:
		var panel := Rect2(size.x - 532.0, size.y - 276.0, 512.0, 256.0)
		draw_texture_rect(_landed_texture, panel, false)
		draw_rect(panel, Color(1, 1, 1, 0.6), false, 1.0)
	var stats := _cache.get_stats() if _cache != null else {}
	var hud := "Planètes en mémoire : %d (%d Mo / %d Mo)   Aperçus : %d/%d (%d Ko)   File : %d%s\nPire image de la dernière seconde : %.1f ms   Descripteurs : %d Ko" % [
		int(stats.get("planets", 0)), int(stats.get("memory_used_bytes", 0)) / (1024 * 1024),
		MEMORY_BUDGET_BYTES / (1024 * 1024), int(stats.get("previews", 0)), _descriptors.size(),
		int(stats.get("preview_bytes", 0)) / 1024, int(stats.get("queued", 0)),
		("   En cours : " + _cache.active_descriptor_id()) if _cache != null and not _cache.active_descriptor_id().is_empty() else "",
		_hud_worst_ms, _descriptors.size() * 1500 / 1024]
	draw_multiline_string(font, Vector2(12, 20), hud, HORIZONTAL_ALIGNMENT_LEFT, -1, 14)
	if not _message.is_empty():
		draw_string(font, Vector2(12, size.y - 12), _message, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(1, 0.8, 0.4))
