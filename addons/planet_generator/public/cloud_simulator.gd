class_name PGCloudSimulator
extends RefCounted
## Simulation continue des nuages au runtime, pour les jeux (lot L17).
##
## Les nuages de la planète générée vivent pendant la partie : ils sont portés
## par les vents du climat physique (L10), se forment là où l'air humide monte
## (orographie, convergence intertropicale, fronts des latitudes moyennes,
## cyclones) et se dissipent dans l'air sec et sous la subsidence ; des
## cyclones tropicaux naissent sur les océans chauds, tournent dans le sens de
## leur hémisphère et se dissipent sur terre ou sur eau froide. Tout tourne sur
## le GPU par pas fixes : l'état ne dépend que de la graine, des champs de la
## planète et du nombre de pas.
##
## Usage minimal :
##   var sim := PGCloudSimulator.new()
##   sim.setup_from_result(result)            # ou setup_from_gpu(gpu, params)
##   sim.set_time_scale(3600.0)               # 1 s de jeu = 1 h simulée
##   sim.start()
##   # à chaque trame :
##   sim.step(delta)
##   sprite.texture = sim.get_cloud_texture() # alpha droit, ciel clair = 0
##   var cover := sim.get_cloud_cover_at(48.8, 2.3)
##
## La texture de nuages suit la convention de la texture `clouds` de la
## génération (rgb = couleur, a = opacité) : elle se pose sur `final_map` avec
## PGSurfaceCompositor, qui ajoute les ombres portées du soleil partagé.
##
## Les longueurs de transport suivent un rayon de référence (6371 km par
## défaut), comme le transport d'humidité de L10 : un système nuageux garde la
## même taille angulaire et la même vitesse angulaire sur toute planète ; c'est
## le facteur de temps (`set_time_scale`) qui règle la vitesse perçue.

## Un cyclone vient de naître : info = {id, lat_deg, lon_deg, hemisphere, ...}.
signal cyclone_born(info: Dictionary)
## Un cyclone s'est dissipé : info contient aussi lifetime (age_days), max_intensity
## et limiter (« land », « cold_water », « extratropical », « equator »).
signal cyclone_ended(info: Dictionary)

const COMPOSITE_SHADER := "res://addons/planet_generator/runtime/shaders/compute/final_composite_clouds.glsl"
const SHADER_DIR := "res://addons/planet_generator/runtime/shaders/compute/clouds_runtime/"
## Taille maximale des champs de la planète avant leur passage en RGBA32F (16
## octets par case) : la simulation les ramène de toute façon à `sim_size`.
const SOURCE_SIZE := Vector2i(1024, 512)
const _Environment := preload("res://addons/planet_generator/runtime/clouds/cloud_environment.gd")
const _CycloneModel := preload("res://addons/planet_generator/runtime/clouds/cloud_cyclone_model.gd")

## Canaux de l'état : R = eau nuageuse (mm), G = vapeur (mm), B = pluie (mm/jour),
## A = ascendance effective (cm/s).
const DEFAULT_OPTIONS := {
	"sim_size": Vector2i(1024, 512),
	## 0,0 = même taille que la simulation. Une taille supérieure ajoute du
	## détail net sans changer la dynamique.
	"render_size": Vector2i(0, 0),
	"substep_s": 900.0,
	"max_substeps_per_step": 4,
	"time_scale": 3600.0,
	"seed": 0,
	"cloud_coverage": 0.5,
	"cloud_density": 0.8,
	"atmosphere_type": 0,
	"cloud_height_km": 6.0,
	"shadow_strength": 0.45,
	"planet_radius_km": 0.0,
	"reference_radius_km": 6371.0,
	"year_days": 365.25,
	"start_time_days": 0.0,
	"wind_multiplier": 2.0,
	"front_strength": 1.0,
	"turbulence": 0.9,
	"cyclones_enabled": true,
	"cyclones_per_year": 14.0,
	"cyclone_strength": 1.0,
	"cyclone_cloud_gain": 1.0,
	"detail_gain": 1.0,
	## -1 = automatique : 3 jours si la génération n'a pas fourni de nuages, 1 jour
	## sinon (l'état initial se cale sur la dynamique tout en gardant la carte).
	"spin_up_days": -1.0,
}

var options: Dictionary = {}
var cyclones: PGCloudCycloneModel
var environment: PGCloudEnvironment

var _gpu: PGCloudGpu
var _surface_rid := RID()
var _composite_rid := RID()
var _external_device: RenderingDevice
var _ready := false
var _running := false
var _sim_time_s := 0.0
var _accumulator_s := 0.0
var _step_count := 0
var _parity := 0
var _humidity_gain := 1.45
var _sim_size := Vector2i(1024, 512)
var _render_size := Vector2i(1024, 512)
var _cyclone_buffer := RID()
var _render_dirty := true
var _cover_bytes := PackedByteArray()
var _cover_valid := false
var _texture: ImageTexture
var _step_time_usec := 0
var _step_time_samples := 0
var _key := ""


## `device` : RenderingDevice local déjà créé sur le thread appelant (facultatif ;
## sinon la simulation en crée un et le libère dans cleanup()).
func _init(device: RenderingDevice = null) -> void:
	_external_device = device
	_key = str(get_instance_id())


# =============================================================================
# Mise en place
# =============================================================================

## Démarre depuis un contexte GPU qui vient de générer la planète : lit les
## textures `climate`, `climate_physics`, `water_mask` et `clouds`. `params` est
## le dictionnaire de génération (seed, planet_type, cloud_coverage...).
func setup_from_gpu(gpu: PGGPUContext, params: Dictionary = {}, user_options: Dictionary = {}) -> bool:
	if gpu == null or gpu.rd == null:
		push_error("PGCloudSimulator : contexte GPU absent")
		return false
	var layers := {}
	for texture_name in ["climate", "climate_physics", "water_mask", "clouds"]:
		if gpu.textures.has(texture_name) and gpu.textures[texture_name].is_valid():
			layers[texture_name] = gpu.readback_texture_raw(texture_name)
	return setup_from_layers(layers, gpu.resolution, params, user_options)


## Démarre depuis des couches brutes lues sur le GPU (octets de `climate` et
## `climate_physics` en RGBA32F, `water_mask` en R8, `clouds` en RGBA8).
func setup_from_layers(layers: Dictionary, dims: Vector2i, params: Dictionary = {},
		user_options: Dictionary = {}) -> bool:
	var sheets: Array[Dictionary] = []
	var count := dims.x * dims.y
	if not layers.has("climate") or not layers.has("climate_physics"):
		push_error("PGCloudSimulator : couches climate et climate_physics requises")
		return false
	var climate_bytes: PackedByteArray = layers["climate"]
	var physics_bytes: PackedByteArray = layers["climate_physics"]
	if climate_bytes.size() != count * 16 or physics_bytes.size() != count * 16:
		push_error("PGCloudSimulator : tailles de couches incohérentes")
		return false
	sheets.append({
		"image": Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RGBAF, climate_bytes),
		"passes": [
			{"target": 0, "map": [2, 3, -1, -1], "scale": [1.0, -1.0, 1.0, 1.0]},
			{"target": 1, "map": [0, -1, -1, -1], "scale": [1.0, 1.0, 1.0, 1.0]},
		],
	})
	sheets.append({
		"image": Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RGBAF, physics_bytes),
		"passes": [
			{"target": 0, "map": [-1, -1, 2, 3], "scale": [1.0, 1.0, 1.0, 1.0]},
			{"target": 1, "map": [-1, 1, -1, -1], "scale": [1.0, 1.0, 1.0, 1.0]},
		],
	})
	if layers.has("water_mask") and (layers["water_mask"] as PackedByteArray).size() == count:
		sheets.append(_scalar_sheet(
			Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_L8, layers["water_mask"]),
			1, 2, 1))
	if layers.has("clouds") and (layers["clouds"] as PackedByteArray).size() == count * 4:
		var clouds_image := Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RGBA8, layers["clouds"])
		sheets.append({
			"image": clouds_image,
			"passes": [{"target": 1, "map": [-1, -1, -1, 3], "scale": [1.0, 1.0, 1.0, 1.0]}],
		})
	var merged := _options_from_params(params)
	merged.merge(user_options, true)
	return setup_from_sheets(sheets, merged)


## Démarre depuis une planète déjà exportée (PlanetGenerationResult) : lit les
## couches runtime `wind_ms`, `temperature_c`, `seasonal_amplitude_c`,
## `precipitable_water_mm`, `vertical_motion_cm_s`, `water_type` et, si elle est
## exportée, la carte de nuages `clouds`.
func setup_from_result(result: PlanetGenerationResult, user_options: Dictionary = {}) -> bool:
	if result == null:
		return false
	var reader := PGRuntimeDataReader.new()
	if not reader.open(result.output_root):
		push_error("PGCloudSimulator : données runtime absentes dans " + result.output_root)
		return false
	for key in ["wind_ms", "temperature_c", "seasonal_amplitude_c", "precipitable_water_mm",
			"vertical_motion_cm_s"]:
		if not reader.has_layer(key):
			push_error("PGCloudSimulator : couche runtime manquante : " + key)
			return false
	var dims := reader.dimensions
	var sheets: Array[Dictionary] = []
	var source_size := SOURCE_SIZE.max(user_options.get("sim_size", DEFAULT_OPTIONS["sim_size"]))
	var wind_bytes := _read_layer(reader, "wind_ms")
	if wind_bytes.size() != dims.x * dims.y * 8:
		return false
	sheets.append({
		"image": _expand_to_rgbaf(_reduce(Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RGF, wind_bytes), source_size)),
		"passes": [{"target": 0, "map": [0, 1, -1, -1], "scale": [1.0, 1.0, 1.0, 1.0]}],
	})
	sheets.append(_scalar_sheet(_reduce(_float_image(reader, "precipitable_water_mm", dims), source_size), 0, 2, 0))
	sheets.append(_scalar_sheet(_reduce(_float_image(reader, "vertical_motion_cm_s", dims), source_size), 0, 3, 0))
	sheets.append(_scalar_sheet(_reduce(_float_image(reader, "temperature_c", dims), source_size), 1, 0, 0))
	sheets.append(_scalar_sheet(_reduce(_float_image(reader, "seasonal_amplitude_c", dims), source_size), 1, 1, 0))
	if reader.has_layer("water_type"):
		var water_bytes := _read_layer(reader, "water_type")
		if water_bytes.size() == dims.x * dims.y:
			var water_image := Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_L8, water_bytes)
			sheets.append(_scalar_sheet(_reduce(water_image, source_size, true), 1, 2, 1))
	var clouds_image := result.load_layer_image("clouds")
	if clouds_image != null:
		var converted := _reduce(clouds_image.duplicate() as Image, source_size)
		converted.convert(Image.FORMAT_RGBAF)
		sheets.append({
			"image": converted,
			"passes": [{"target": 1, "map": [-1, -1, -1, 3], "scale": [1.0, 1.0, 1.0, 1.0]}],
		})
	reader.close()
	var merged := _options_from_params(result.parameters)
	merged.merge(user_options, true)
	return setup_from_sheets(sheets, merged)


## Cœur de la mise en place. Une « feuille » = {"image": Image RGBAF de n'importe
## quelle taille (projection de Lambert), "passes": [{"target": 0|1, "map":
## [canal source par canal destination, -1 = inchangé], "scale": [...], "mode":
## 0|1}]}. Les cibles : 0 = (vent est m/s, vent nord m/s, eau précipitable mm,
## ascendance cm/s), 1 = (température °C, amplitude °C, océan 0/1, nuages 0..1).
func setup_from_sheets(sheets: Array, user_options: Dictionary = {}) -> bool:
	cleanup()
	options = DEFAULT_OPTIONS.duplicate(true)
	options.merge(user_options, true)
	_sim_size = options["sim_size"]
	_render_size = options["render_size"]
	if _render_size.x <= 0 or _render_size.y <= 0:
		_render_size = _sim_size
	_gpu = PGCloudGpu.new(_external_device)
	if not _gpu.is_valid():
		push_error("PGCloudSimulator : pas de RenderingDevice")
		return false
	for entry in [["cloud_step", "cloud_step.glsl"], ["cloud_init_state", "cloud_init_state.glsl"],
			["cloud_resample", "cloud_resample.glsl"], ["cloud_render", "cloud_render.glsl"]]:
		if not _gpu.load_shader(SHADER_DIR + entry[1], entry[0]):
			push_error("PGCloudSimulator : shader %s indisponible" % entry[0])
			return false
	var coverage := clampf(float(options["cloud_coverage"]), 0.0, 1.0)
	_humidity_gain = lerpf(1.55, 1.1, coverage)
	if options.has("humidity_gain"):
		_humidity_gain = float(options["humidity_gain"])

	_create_textures()
	var has_initial_clouds := false
	for sheet in sheets:
		for pass_info in sheet["passes"]:
			if int(pass_info["target"]) == 1 and int(pass_info["map"][3]) >= 0:
				has_initial_clouds = true
		_resample_sheet(sheet)
	_initialise_state(has_initial_clouds)

	# Environnement CPU pour les cyclones.
	var env0 := _read_image("cloud_env0", _sim_size)
	var env1 := _read_image("cloud_env1", _sim_size)
	environment = _Environment.from_env_images(env0, env1)
	cyclones = _CycloneModel.new()
	var year_s := float(options["year_days"]) * 86400.0
	var rate := float(options["cyclones_per_year"]) if bool(options["cyclones_enabled"]) else 0.0
	cyclones.configure(environment, int(options["seed"]), year_s,
		float(options["reference_radius_km"]) * 1000.0, rate)
	_cyclone_buffer = _gpu.rd.storage_buffer_create(_CycloneModel.MAX_CYCLONES * 32,
		cyclones.get_gpu_bytes())

	_sim_time_s = float(options["start_time_days"]) * 86400.0
	_accumulator_s = 0.0
	_step_count = 0
	_parity = 0
	var spin_up := float(options["spin_up_days"])
	if spin_up < 0.0:
		spin_up = 1.0 if has_initial_clouds else 3.0
	if spin_up > 0.0:
		_spin_up(spin_up)
	_ready = true
	_running = false
	_render_dirty = true
	return true


# =============================================================================
# Contrôle du temps
# =============================================================================

func is_ready() -> bool:
	return _ready


## Lance la simulation (step() n'avance que lorsqu'elle tourne).
func start() -> void:
	if _ready:
		_running = true


func pause() -> void:
	_running = false


func resume() -> void:
	if _ready:
		_running = true


func is_running() -> bool:
	return _running


## Nombre de secondes simulées par seconde de jeu (3600 : 1 s = 1 h).
func set_time_scale(scale: float) -> void:
	options["time_scale"] = maxf(scale, 0.0)


func get_time_scale() -> float:
	return float(options.get("time_scale", 3600.0))


## Avance la simulation de `delta_s` secondes de jeu. Le coût par appel est
## borné par `max_substeps_per_step` ; le temps en retard au-delà est abandonné.
## Renvoie le nombre de pas exécutés.
func step(delta_s: float) -> int:
	if not _ready or not _running or delta_s <= 0.0:
		return 0
	var substep := float(options["substep_s"])
	_accumulator_s += delta_s * float(options["time_scale"])
	var due := int(floor(_accumulator_s / substep))
	var count := mini(due, int(options["max_substeps_per_step"]))
	_accumulator_s -= float(due) * substep
	if count > 0:
		_advance(count)
	return count


## Avance d'un nombre exact de pas fixes, quelle que soit la pause (tests,
## avance rapide, synchronisation réseau).
func advance_substeps(count: int) -> void:
	if _ready and count > 0:
		_advance(count)


## Avance de `days` jours simulés en pas fixes.
func advance_days(days: float) -> void:
	advance_substeps(int(round(days * 86400.0 / float(options["substep_s"]))))


func get_simulation_time_days() -> float:
	return _sim_time_s / 86400.0


func get_step_count() -> int:
	return _step_count


# =============================================================================
# Lecture des résultats
# =============================================================================

## RID de la texture RGBA8 de nuages (alpha droit), à utiliser avec le même
## RenderingDevice (par exemple PGSurfaceCompositor.composite()).
func get_cloud_texture_rid() -> RID:
	_ensure_rendered()
	return _gpu.textures["cloud_out"] if _gpu.textures.has("cloud_out") else RID()


## Image RGBA8 des nuages (lecture GPU : à limiter à quelques fois par seconde).
func get_cloud_image() -> Image:
	_ensure_rendered()
	var bytes := _gpu.read_named_texture("cloud_out")
	_cover_bytes = bytes
	_cover_valid = true
	return Image.create_from_data(_render_size.x, _render_size.y, false, Image.FORMAT_RGBA8, bytes)


## Texture Godot mise à jour sur place : à poser sur un sprite ou un matériau.
func get_cloud_texture() -> ImageTexture:
	var image := get_cloud_image()
	if _texture == null:
		_texture = ImageTexture.create_from_image(image)
	else:
		_texture.update(image)
	return _texture


## Opacité des nuages (0 = ciel clair, 1 = couvert) à la latitude et à la
## longitude données, en degrés (échantillonnage bilinéaire de la texture rendue).
func get_cloud_cover_at(lat_deg: float, lon_deg: float) -> float:
	if not _ready:
		return 0.0
	_ensure_cover()
	var lat := deg_to_rad(clampf(lat_deg, -90.0, 90.0))
	var fx := (fposmod(lon_deg + 180.0, 360.0) / 360.0) * float(_render_size.x) - 0.5
	var fy := (1.0 - sin(lat)) * 0.5 * float(_render_size.y) - 0.5
	var x0 := int(floor(fx))
	var y0 := int(floor(fy))
	var tx := fx - float(x0)
	var ty := fy - float(y0)
	var xa := posmod(x0, _render_size.x)
	var xb := posmod(x0 + 1, _render_size.x)
	var ya := clampi(y0, 0, _render_size.y - 1)
	var yb := clampi(y0 + 1, 0, _render_size.y - 1)
	var a := _alpha(xa, ya)
	var b := _alpha(xb, ya)
	var c := _alpha(xa, yb)
	var d := _alpha(xb, yb)
	return lerpf(lerpf(a, b, tx), lerpf(c, d, tx), ty)


## Couverture nuageuse moyenne de la planète (0..1, moyenne de l'opacité ; la
## projection équivalente de Lambert donne le même poids à chaque cellule).
func get_mean_cloud_cover() -> float:
	if not _ready:
		return 0.0
	_ensure_cover()
	var total := 0.0
	var count := _render_size.x * _render_size.y
	for i in range(count):
		total += float(_cover_bytes[i * 4 + 3])
	return total / (255.0 * float(count))


## Cyclones actifs : id, lat_deg, lon_deg, hemisphere (+1 nord / -1 sud),
## intensity (0..1), max_intensity, age_days, max_wind_ms, radius_deg, limiter.
func get_cyclones() -> Array[Dictionary]:
	return cyclones.describe_active() if cyclones != null else []


## Fait naître un cyclone à une position donnée (démo, scénarios de jeu).
func spawn_cyclone(lat_deg: float, lon_deg: float, intensity: float = 0.5) -> int:
	if cyclones == null:
		return -1
	var cyclone := cyclones.spawn(deg_to_rad(lat_deg), deg_to_rad(lon_deg), intensity)
	if cyclone.is_empty():
		return -1
	cyclone_born.emit(cyclones._event(cyclone, _sim_time_s))
	return int(cyclone["id"])


## RenderingDevice de la simulation (pour créer vos propres textures à composer).
func get_rendering_device() -> RenderingDevice:
	return _gpu.rd if _gpu != null else null


## Donne la surface (carte finale sans nuages) sur laquelle composer les nuages :
## l'image est convertie en RGBA8 et mise à la taille de rendu.
func set_surface(image: Image) -> bool:
	if not _ready or image == null:
		return false
	if not _gpu.shaders.has("cloud_composite"):
		if not _gpu.load_shader(COMPOSITE_SHADER, "cloud_composite"):
			return false
	var prepared := image.duplicate() as Image
	prepared.convert(Image.FORMAT_RGBA8)
	if prepared.get_size() != _render_size:
		prepared.resize(_render_size.x, _render_size.y, Image.INTERPOLATE_LANCZOS)
	if _surface_rid.is_valid():
		_gpu.rd.free_rid(_surface_rid)
	_surface_rid = _gpu.make_texture(_render_size, RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, prepared.get_data())
	if not _composite_rid.is_valid():
		_composite_rid = _gpu.make_texture(_render_size, RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM)
	_gpu.textures["surface"] = _surface_rid
	_gpu.textures["composite"] = _composite_rid
	return _surface_rid.is_valid() and _composite_rid.is_valid()


## Surface + nuages + ombres portées (soleil de PGSurfaceCompositor / L13), en
## RGBA8 à la taille de rendu. Nécessite set_surface().
func get_composited_image() -> Image:
	if not _ready or not _surface_rid.is_valid():
		return null
	_ensure_rendered()
	var set_rid := _gpu.uniform_set("cloud_composite", "cloud_composite", [
		PGGPUContext.image_uniform(0, _surface_rid),
		PGGPUContext.image_uniform(1, _gpu.textures["cloud_out"]),
		PGGPUContext.image_uniform(2, _composite_rid),
	])
	var push := PGGPUContext.pack_push_constants([
		_render_size.x, _render_size.y, float(options["planet_radius_km"]),
		float(options["cloud_height_km"]), float(options["shadow_strength"]), 0.0, 0.0, 0.0,
	])
	_gpu.dispatch("cloud_composite", set_rid, push, PGGPUContext.groups_for(_render_size))
	var bytes := _gpu.read_texture(_composite_rid)
	return Image.create_from_data(_render_size.x, _render_size.y, false, Image.FORMAT_RGBA8, bytes)


func get_diagnostics() -> Dictionary:
	return {
		"time_days": get_simulation_time_days(),
		"steps": _step_count,
		"sim_size": _sim_size,
		"render_size": _render_size,
		"humidity_gain": _humidity_gain,
		"cyclones_active": cyclones.active.size() if cyclones != null else 0,
		"cyclones_born": cyclones.total_born if cyclones != null else 0,
		"cyclones_ended": cyclones.total_ended if cyclones != null else 0,
		"mean_step_ms": (float(_step_time_usec) / 1000.0 / float(maxi(_step_time_samples, 1))),
	}


## Libère toutes les ressources GPU.
func cleanup() -> void:
	_ready = false
	_running = false
	if _gpu != null:
		if _cyclone_buffer.is_valid() and _gpu.rd != null:
			_gpu.release(_cyclone_buffer)
		_cyclone_buffer = RID()
		_surface_rid = RID()
		_composite_rid = RID()
		_gpu.cleanup()
		_gpu = null
	_texture = null
	_cover_valid = false


# =============================================================================
# Interne : GPU
# =============================================================================

func _create_textures() -> void:
	for entry in [["cloud_env0", _sim_size, true], ["cloud_env1", _sim_size, true],
			["cloud_state_a", _sim_size, false], ["cloud_state_b", _sim_size, false],
			["cloud_label_a", _sim_size, false], ["cloud_label_b", _sim_size, false]]:
		var size: Vector2i = entry[1]
		var data := PackedByteArray()
		data.resize(size.x * size.y * 16)
		data.fill(0)
		_gpu.textures[entry[0]] = _make_texture(size, RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT, data)
	var out_data := PackedByteArray()
	out_data.resize(_render_size.x * _render_size.y * 4)
	out_data.fill(0)
	_gpu.textures["cloud_out"] = _make_texture(_render_size, RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, out_data)


func _make_texture(size: Vector2i, format_id: int, data: PackedByteArray) -> RID:
	return _gpu.make_texture(size, format_id, data)


func _resample_sheet(sheet: Dictionary) -> void:
	var image: Image = sheet["image"]
	if image.get_format() != Image.FORMAT_RGBAF:
		image = image.duplicate() as Image
		image.convert(Image.FORMAT_RGBAF)
	var src_size := image.get_size()
	var src := _make_texture(src_size, RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT, image.get_data())
	var groups := PGGPUContext.groups_for(_sim_size)
	var to_free: Array[RID] = []
	for pass_info in sheet["passes"]:
		var dst: RID = _gpu.textures["cloud_env%d" % int(pass_info["target"])]
		var uniform_set := _gpu.rd.uniform_set_create([
			PGGPUContext.image_uniform(0, src),
			PGGPUContext.image_uniform(1, dst),
		], _gpu.shaders["cloud_resample"], 0)
		var map: Array = pass_info["map"]
		var scale: Array = pass_info["scale"]
		var push := PGGPUContext.pack_push_constants([
			src_size.x, src_size.y, _sim_size.x, _sim_size.y,
			int(map[0]), int(map[1]), int(map[2]), int(map[3]),
			float(scale[0]), float(scale[1]), float(scale[2]), float(scale[3]),
			int(pass_info.get("mode", 0)), 0, 0, 0,
		])
		_gpu.dispatch("cloud_resample", uniform_set, push, groups)
		to_free.append(uniform_set)
	for rid in to_free:
		_gpu.release(rid)
	_gpu.release(src)


func _initialise_state(with_clouds: bool) -> void:
	var set_rid := _gpu.rd.uniform_set_create([
		PGGPUContext.image_uniform(0, _gpu.textures["cloud_env0"]),
		PGGPUContext.image_uniform(1, _gpu.textures["cloud_env1"]),
		PGGPUContext.image_uniform(2, _gpu.textures["cloud_state_a"]),
		PGGPUContext.image_uniform(3, _gpu.textures["cloud_label_a"]),
	], _gpu.shaders["cloud_init_state"], 0)
	var push := PGGPUContext.pack_push_constants([
		_sim_size.x, _sim_size.y, _humidity_gain, 1.0 if with_clouds else 0.0,
	])
	_gpu.dispatch("cloud_init_state", set_rid, push, PGGPUContext.groups_for(_sim_size))
	_gpu.release(set_rid)
	_parity = 0


func _step_uniform_set(parity: int) -> RID:
	var from_suffix := "a" if parity == 0 else "b"
	var to_suffix := "b" if parity == 0 else "a"
	var uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, _gpu.textures["cloud_env0"]),
		PGGPUContext.image_uniform(1, _gpu.textures["cloud_env1"]),
		PGGPUContext.image_uniform(2, _gpu.textures["cloud_state_" + from_suffix]),
		PGGPUContext.image_uniform(3, _gpu.textures["cloud_state_" + to_suffix]),
		PGGPUContext.image_uniform(4, _gpu.textures["cloud_label_" + from_suffix]),
		PGGPUContext.image_uniform(5, _gpu.textures["cloud_label_" + to_suffix]),
		PGGPUContext.storage_buffer_uniform(6, _cyclone_buffer),
	]
	return _gpu.uniform_set("cloud_step_%d" % parity, "cloud_step", uniforms)


func _advance(count: int, substep_override: float = -1.0) -> void:
	var started := Time.get_ticks_usec()
	var substep := float(options["substep_s"]) if substep_override <= 0.0 else substep_override
	var year_s := float(options["year_days"]) * 86400.0
	var ref_radius_m := float(options["reference_radius_km"]) * 1000.0
	var wave_speed := 10.0 / (ref_radius_m * cos(deg_to_rad(47.0)))
	# Ondes d'est : 8 m/s vers l'ouest à 10° de latitude.
	var wave_speed_tropics := 8.0 / (ref_radius_m * cos(deg_to_rad(10.0)))
	var born: Array[Dictionary] = []
	var ended: Array[Dictionary] = []
	var groups := PGGPUContext.groups_for(_sim_size)
	var cyclone_gain := float(options["cyclone_strength"])
	for i in range(count):
		var events: Dictionary = cyclones.advance(_sim_time_s, substep)
		born.append_array(events["born"])
		ended.append_array(events["ended"])
		_gpu.rd.buffer_update(_cyclone_buffer, 0, _CycloneModel.MAX_CYCLONES * 32, cyclones.get_gpu_bytes())
		var season := sin(TAU * fposmod(_sim_time_s, year_s) / year_s)
		var push := PGGPUContext.pack_push_constants([
			_sim_size.x, _sim_size.y, cyclones.active.size(), int(options["seed"]) & 0x7FFFFFFF,
			substep, season, ref_radius_m, float(options["wind_multiplier"]),
			_humidity_gain, float(options["front_strength"]),
			fposmod(wave_speed * _sim_time_s, TAU), fposmod(0.6 * wave_speed * _sim_time_s, TAU),
			float(options["turbulence"]), cyclone_gain, float(options["cyclone_cloud_gain"]),
			fposmod(wave_speed_tropics * _sim_time_s, TAU),
		])
		var uniform_set := _step_uniform_set(_parity)
		if not uniform_set.is_valid():
			push_error("PGCloudSimulator : uniform set invalide")
			return
		_gpu.dispatch("cloud_step", uniform_set, push, groups)
		_parity = 1 - _parity
		_sim_time_s += substep
		_step_count += 1
	_gpu.sync()
	_render_dirty = true
	_cover_valid = false
	_step_time_usec += Time.get_ticks_usec() - started
	_step_time_samples += count
	for info in born:
		cyclone_born.emit(info)
	for info in ended:
		cyclone_ended.emit(info)


func _spin_up(days: float) -> void:
	# Mise à l'équilibre avec des pas plus longs (le schéma est inconditionnellement
	# stable) ; les cyclones sont figés pendant cette période.
	var saved_rate := cyclones.birth_rate_per_year
	var spin_substep := 3600.0
	var count := int(round(days * 86400.0 / spin_substep))
	var saved_cyclone_model := cyclones
	cyclones = _CycloneModel.new()
	cyclones.configure(environment, int(options["seed"]), float(options["year_days"]) * 86400.0,
		float(options["reference_radius_km"]) * 1000.0, 0.0)
	_advance(count, spin_substep)
	cyclones = saved_cyclone_model
	cyclones.birth_rate_per_year = saved_rate
	_step_count = 0
	_sim_time_s = float(options["start_time_days"]) * 86400.0


func _ensure_rendered() -> void:
	if not _ready or not _render_dirty:
		return
	var suffix := "a" if _parity == 0 else "b"
	var uniform_set := _gpu.uniform_set("cloud_render_%d" % _parity, "cloud_render", [
		PGGPUContext.image_uniform(0, _gpu.textures["cloud_state_" + suffix]),
		PGGPUContext.image_uniform(1, _gpu.textures["cloud_label_" + suffix]),
		PGGPUContext.image_uniform(2, _gpu.textures["cloud_out"]),
	])
	var detail_gain := float(options["detail_gain"])
	var push := PGGPUContext.pack_push_constants([
		_render_size.x, _render_size.y, _sim_size.x, _sim_size.y,
		int(options["seed"]) & 0x7FFFFFFF, int(options["atmosphere_type"]),
		float(options["cloud_coverage"]), 0.30, 0.045, detail_gain,
		float(options["cloud_density"]), 0.0,
	])
	_gpu.dispatch("cloud_render", uniform_set, push, PGGPUContext.groups_for(_render_size))
	_render_dirty = false
	_cover_valid = false


func _ensure_cover() -> void:
	_ensure_rendered()
	if not _cover_valid:
		_cover_bytes = _gpu.read_named_texture("cloud_out")
		_cover_valid = true


func _alpha(x: int, y: int) -> float:
	return float(_cover_bytes[(y * _render_size.x + x) * 4 + 3]) / 255.0


func _read_image(texture_name: String, size: Vector2i) -> Image:
	var bytes := _gpu.read_named_texture(texture_name)
	return Image.create_from_data(size.x, size.y, false, Image.FORMAT_RGBAF, bytes)


# =============================================================================
# Interne : conversion des sources
# =============================================================================

func _options_from_params(params: Dictionary) -> Dictionary:
	var result := {}
	if params.has("seed"):
		result["seed"] = int(params["seed"])
	if params.has("cloud_coverage"):
		result["cloud_coverage"] = float(params["cloud_coverage"])
	if params.has("cloud_density"):
		result["cloud_density"] = float(params["cloud_density"])
	if params.has("planet_type"):
		result["atmosphere_type"] = int(params["planet_type"])
	if params.has("planet_radius"):
		result["planet_radius_km"] = float(params["planet_radius"])
	return result


static func _scalar_sheet(image: Image, target: int, channel: int, mode: int) -> Dictionary:
	var map := [-1, -1, -1, -1]
	map[channel] = 0
	return {
		"image": _expand_to_rgbaf(image),
		"passes": [{"target": target, "map": map, "scale": [1.0, 1.0, 1.0, 1.0], "mode": mode}],
	}


## Ramène une image plus grande que `target` à cette taille : moyennes 2 × 2
## successives, puis interpolation. `categorical` garde les valeurs exactes (type
## d'eau : une moyenne entre terre et eau douce donnerait de la mer).
static func _reduce(image: Image, target: Vector2i, categorical: bool = false) -> Image:
	if image.get_width() <= target.x and image.get_height() <= target.y:
		return image
	var size := image.get_size().min(target)
	if categorical:
		image.resize(size.x, size.y, Image.INTERPOLATE_NEAREST)
		return image
	while image.get_width() >= size.x * 2 and image.get_height() >= size.y * 2:
		image.shrink_x2()
	if image.get_size() != size:
		image.resize(size.x, size.y, Image.INTERPOLATE_BILINEAR)
	return image


static func _expand_to_rgbaf(image: Image) -> Image:
	if image.get_format() != Image.FORMAT_RGBAF:
		image.convert(Image.FORMAT_RGBAF)
	return image


static func _read_layer(reader: PGRuntimeDataReader, key: String) -> PackedByteArray:
	var layers: Dictionary = reader.manifest.get("layers", {})
	var entry: Dictionary = layers.get(key, {})
	var path := reader.output_root.path_join(str(entry.get("path", ""))).simplify_path()
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var bytes := file.get_buffer(file.get_length())
	file.close()
	return bytes


static func _float_image(reader: PGRuntimeDataReader, key: String, dims: Vector2i) -> Image:
	var bytes := _read_layer(reader, key)
	if bytes.size() != dims.x * dims.y * 4:
		return Image.create(1, 1, false, Image.FORMAT_RF)
	return Image.create_from_data(dims.x, dims.y, false, Image.FORMAT_RF, bytes)
