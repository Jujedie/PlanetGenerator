extends Control
## Démo jouable de la simulation de nuages au runtime (lot L17).
##
## Génère (ou recharge) une petite planète, puis fait vivre ses nuages : vents,
## fronts, cyclones. Les nuages sont composés sur la carte finale par le
## simulateur lui-même (ombres portées incluses, soleil de L13).
##
## Commandes : Espace = pause, + / - = vitesse du temps, C = faire naître un
## cyclone sur un océan chaud, R = tout recalculer avec une nouvelle graine.
## Pour ouvrir une planète déjà générée : variable d'environnement
## PG_CLOUD_DEMO_PROJECT = dossier du projet (ou fichier .planetGeneratorProject).

const MAP_SIZE := Vector2i(1024, 512)
const REFRESH_INTERVAL_S := 0.12
const TIME_SCALES := [900.0, 3600.0, 14400.0, 43200.0, 86400.0]
const SURFACE_KEYS := ["final_map", "biome_colored", "topographie_map"]

var _sim: PGCloudSimulator
var _radius_km := 150.0
var _scale_index := 1
var _refresh_timer := 0.0
var _view: TextureRect
var _hud: Label
var _texture: ImageTexture
var _log: Array[String] = []
var _seed := 424242
## Capture automatique (tests, intégration continue) : PG_CLOUD_DEMO_SHOT = fichier
## PNG écrit après PG_CLOUD_DEMO_SECONDS secondes de jeu, puis le programme quitte.
var _elapsed := 0.0
var _capturing := false


func _ready() -> void:
	_view = TextureRect.new()
	_view.set_anchors_preset(Control.PRESET_FULL_RECT)
	_view.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_view.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	add_child(_view)
	_hud = Label.new()
	_hud.position = Vector2(12, 8)
	_hud.add_theme_color_override("font_color", Color.WHITE)
	_hud.add_theme_color_override("font_outline_color", Color.BLACK)
	_hud.add_theme_constant_override("outline_size", 6)
	add_child(_hud)
	_hud.text = "Génération de la planète…"
	await get_tree().process_frame
	await _start()


func _start() -> void:
	var project_path := OS.get_environment("PG_CLOUD_DEMO_PROJECT")
	var result: PlanetGenerationResult = null
	if project_path != "":
		result = PlanetGenerationResult.load_existing(project_path)
	if result == null:
		result = await _generate()
	if result == null:
		_hud.text = "Génération impossible (voir la console)."
		return
	_radius_km = float(result.parameters.get("planet_radius", 150.0))
	_sim = PGCloudSimulator.new()
	_sim.cyclone_born.connect(func(info: Dictionary) -> void: _note("naissance cyclone #%d (%.0f°, %.0f°)" % [
		info["id"], info["lat_deg"], info["lon_deg"]]))
	_sim.cyclone_ended.connect(func(info: Dictionary) -> void: _note("fin cyclone #%d après %.1f j (%s)" % [
		info["id"], info["age_days"], info["limiter"]]))
	var options := {"sim_size": MAP_SIZE, "render_size": MAP_SIZE, "time_scale": TIME_SCALES[_scale_index]}
	if not _sim.setup_from_result(result, options):
		_hud.text = "Simulation impossible : couches runtime absentes."
		return
	_prepare_surface(result)
	_sim.set_time_scale(TIME_SCALES[_scale_index])
	_sim.start()


func _generate() -> PlanetGenerationResult:
	var template := PlanetGeneratorService.create_template("Earth-like")
	template.planet_name = "Cloud Demo"
	template.seed = _seed
	var spec := PlanetGenerationSpec.from_template(template)
	spec.runtime_profile = PlanetGenerationSpec.PROFILE_RUNTIME
	spec.export_preset = "standard"
	spec.export_runtime_query_data = true
	var job := PlanetGeneratorService.generate_planet(spec)
	return await job.wait_for_result()


## Charge la surface (carte finale sans nuages) et la donne au simulateur.
func _prepare_surface(result: PlanetGenerationResult) -> void:
	var image: Image = null
	for key in SURFACE_KEYS:
		image = result.load_layer_image(key)
		if image != null:
			break
	if image == null:
		image = Image.create(MAP_SIZE.x, MAP_SIZE.y, false, Image.FORMAT_RGBA8)
		image.fill(Color(0.1, 0.25, 0.45))
	_sim.set_surface(image)


func _note(message: String) -> void:
	_log.append(message)
	if _log.size() > 6:
		_log.pop_front()


func _process(delta: float) -> void:
	if _sim == null or not _sim.is_ready():
		return
	_sim.step(delta)
	_elapsed += delta
	_maybe_capture()
	_refresh_timer += delta
	if _refresh_timer < REFRESH_INTERVAL_S:
		return
	_refresh_timer = 0.0
	var image := _sim.get_composited_image()
	if image == null:
		return
	if _texture == null:
		_texture = ImageTexture.create_from_image(image)
		_view.texture = _texture
	else:
		_texture.update(image)
	var lines: Array[String] = [
		"Jour %.1f   couverture %.0f %%   vitesse x%d   %s" % [
			_sim.get_simulation_time_days(), _sim.get_mean_cloud_cover() * 100.0,
			int(_sim.get_time_scale()), "PAUSE" if not _sim.is_running() else "",
		],
	]
	for cyclone in _sim.get_cyclones():
		lines.append("cyclone #%d  %+.0f°/%+.0f°  intensité %.2f  vent %.0f m/s" % [
			cyclone["id"], cyclone["lat_deg"], cyclone["lon_deg"], cyclone["intensity"], cyclone["max_wind_ms"]])
	lines.append_array(_log)
	lines.append("[Espace] pause  [+/-] vitesse  [C] cyclone  [R] nouvelle planète")
	_hud.text = "\n".join(lines)


func _maybe_capture() -> void:
	var shot := OS.get_environment("PG_CLOUD_DEMO_SHOT")
	if shot == "" or _elapsed < float(OS.get_environment("PG_CLOUD_DEMO_SECONDS") if OS.get_environment("PG_CLOUD_DEMO_SECONDS") != "" else "3"):
		return
	if _texture == null or _capturing:
		return
	_capturing = true
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(shot)
	print("[CloudDemo] capture : ", shot)
	get_tree().quit(0)


func _unhandled_key_input(event: InputEvent) -> void:
	if _sim == null or not event is InputEventKey or not event.pressed:
		return
	match event.keycode:
		KEY_SPACE:
			if _sim.is_running():
				_sim.pause()
			else:
				_sim.resume()
		KEY_PLUS, KEY_KP_ADD, KEY_EQUAL:
			_scale_index = mini(_scale_index + 1, TIME_SCALES.size() - 1)
			_sim.set_time_scale(TIME_SCALES[_scale_index])
		KEY_MINUS, KEY_KP_SUBTRACT:
			_scale_index = maxi(_scale_index - 1, 0)
			_sim.set_time_scale(TIME_SCALES[_scale_index])
		KEY_C:
			var env := _sim.environment
			for attempt in range(40):
				var lat := randf_range(8.0, 18.0) * (1.0 if randf() < 0.5 else -1.0)
				var lon := randf_range(-180.0, 180.0)
				if env.ocean_at(deg_to_rad(lat), deg_to_rad(lon)) > 0.9:
					_sim.spawn_cyclone(lat, lon, 0.6)
					break
		KEY_R:
			_seed += 1
			_sim.cleanup()
			_sim = null
			_hud.text = "Génération de la planète…"
			await _start()
