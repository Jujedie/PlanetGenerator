extends RefCounted
## Phase « GÉNÉRATION TOPOGRAPHIQUE DE BASE » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


const _ADJUST_SHADER_PATH := "res://addons/planet_generator/runtime/shaders/compute/topographie/ocean_level_adjust.glsl"
const _ADJUST_SHADER_NAME := "ocean_level_adjust"

## Doit rester identique aux constantes NOISE_HISTOGRAM_* de base_elevation.glsl.
const NOISE_HISTOGRAM_BINS := 4096
const NOISE_HISTOGRAM_MIN := -1.5
const NOISE_HISTOGRAM_MAX := 1.5

## Plage de l'histogramme des altitudes, cases d'environ 1 m. Les reliefs
## bornés par la gravité d'une petite planète peuvent dépasser cette plage :
## ils tombent alors dans les cases extrêmes, loin du niveau de la mer.
const HEIGHT_HISTOGRAM_BINS := 32768
const HEIGHT_HISTOGRAM_MIN := -16000.0
const HEIGHT_HISTOGRAM_MAX := 16000.0

## Part de l'océan occupée par le plateau continental (0 à -200 m environ) et
## par le talus, en rang du champ de croûte. Sur Terre, les plateaux couvrent
## environ 7 à 8 % de l'océan.
const SHELF_OCEAN_FRACTION := 0.062
const SLOPE_OCEAN_FRACTION := 0.16

## Références terrestres pour les bornes liées à la gravité.
const EARTH_GRAVITY := 9.81
const EARTH_MAX_ELEVATION_M := 9000.0
const EARTH_MAX_DEPTH_M := 11000.0
## Au-delà, les reliefs d'une très petite planète restent plausibles à l'œil.
const MAX_ELEVATION_CAP_M := 30000.0
## Profondeur minimale (m) sous la côte sur laquelle s'éteint le remappage.
const MIN_ADJUST_BLEND_DEPTH_M := 600.0


## Génère la heightmap de base avec bruit fBm et structures tectoniques.
##
## Cette phase remplace conceptuellement ElevationMapGenerator.gd (version CPU).
## Écrit dans GeoTexture (RGBA32F) :
## - R = height (élévation en mètres)
## - G = bedrock (résistance de la roche)
## - B = sediment (0 au départ, rempli par l'érosion)
## - A = water_height (colonne d'eau si sous niveau mer)
##
## La part de cellules sous `sea_level` vaut exactement `ocean_ratio` (grille
## équivalente : c'est une part de surface), de 0 à 100 %.
##
## @param params: Dictionnaire contenant seed, terrain_scale, sea_level, ocean_ratio, etc.
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	if not ctx.rd or not ctx.gpu.pipelines.has("base_elevation") or not ctx.gpu.pipelines["base_elevation"].is_valid():
		push_warning("[Orchestrator] ⚠️ base_elevation pipeline not ready, skipping")
		return
	
	if not ctx.gpu.uniform_sets.has("base_elevation_textures") or not ctx.gpu.uniform_sets["base_elevation_textures"].is_valid():
		push_warning("[Orchestrator] ⚠️ base_elevation uniform set not ready, skipping")
		return
	
	print("[Orchestrator] 🏔️ Phase 0 : Génération Topographique de Base")
	
	var seed_val = int(params.get("seed", 12345))
	var elevation_modifier = float(params.get("terrain_scale", 0.0))
	var sea_level = float(params.get("sea_level", 0.0))
	var cylinder_radius = float(w) / (2.0 * PI)  # Rayon du cylindre pour le bruit seamless
	var planet_radius_km = maxf(float(params.get("planet_radius", 150.0)), 1.0)
	var radius_scale = maxf(planet_radius_km / 150.0, 0.01)
	# Une douzaine de grandes plaques comme sur Terre, un peu plus sur les
	# grandes planètes : des plaques trop petites hachent les chaînes.
	var active_plate_count = clampi(int(round(12.0 * pow(radius_scale, 0.22))), 10, 24)
	var feature_frequency_scale = clampf(pow(radius_scale, 0.45), 0.65, 3.0)
	# Largeur de référence des chaînes : fraction fixe de la taille moyenne
	# d'une plaque, pour que la part des reliefs ne dépende pas du rayon.
	var chain_width_km = clampf(0.03 * planet_radius_km * sqrt(4.0 * PI / float(active_plate_count)), 6.0, 60.0)
	var ocean_ratio = clampf(float(params.get("ocean_ratio", 55.0)), 0.0, 100.0)
	var cell_count := w * h
	var ocean_cells := clampi(int(round(float(cell_count) * ocean_ratio / 100.0)), 0, cell_count)
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	var gravity: float = ctx.compute_gravity(planet_radius_km, float(params.get("planet_density", 5.51)))
	var relief_scale := clampf(EARTH_GRAVITY / maxf(gravity, 0.01), 0.25, MAX_ELEVATION_CAP_M / EARTH_MAX_ELEVATION_M)
	var tectonic_rate := clampf(sqrt(maxf(float(params.get("spreading_rate", 50.0)), 1.0) / 50.0), 0.5, 2.0)
	var ubo_values := {
		"seed": seed_val, "w": w, "h": h, "elevation_modifier": elevation_modifier,
		"sea_level": sea_level, "cylinder_radius": cylinder_radius,
		"planet_radius_km": planet_radius_km, "active_plate_count": active_plate_count,
		"feature_frequency_scale": feature_frequency_scale, "chain_width_km": chain_width_km,
		"max_elevation_m": EARTH_MAX_ELEVATION_M * relief_scale,
		"max_depth_m": EARTH_MAX_DEPTH_M * relief_scale,
		"tectonic_rate": tectonic_rate,
	}
	
	# Histogramme du bruit continental (set 2). Toujours lié, car le shader le
	# déclare ; il n'est rempli que par les passes pass_mode = 1 et 2.
	var noise_histogram := ctx.rd.storage_buffer_create(NOISE_HISTOGRAM_BINS * 4, _zeroed_bytes(NOISE_HISTOGRAM_BINS * 4))
	var histogram_uniform := RDUniform.new()
	histogram_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	histogram_uniform.binding = 0
	histogram_uniform.add_id(noise_histogram)
	var histogram_set := ctx.rd.uniform_set_create([histogram_uniform], ctx.gpu.shaders["base_elevation"], 2)
	if not histogram_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create base_elevation histogram set")
		ctx.gpu.release_rid(noise_histogram)
		return
	
	# 1. Seuil exact du champ de croûte (plaques + bruit continental) au
	#    percentile océan demandé, et seuils du plateau et du talus aux rangs
	#    océaniques correspondants. Les bornes 0 % et 100 % fixent le seuil
	#    hors plage : tout continent ou tout océan.
	var ocean_threshold: float = NOISE_HISTOGRAM_MIN - 1.0
	var shelf_threshold: float = ocean_threshold
	var slope_threshold: float = ocean_threshold
	if ocean_cells > 0:
		# 1a. Côte grossière (sans détail fractal) : elle borne le détail de
		#     côte (pas de cuvettes marines loin à l'intérieur des terres). Le
		#     shader n'y compte qu'une cellule sur 16 : ce seuil n'a pas besoin
		#     d'être exact, le ratio est fixé par la passe 1b.
		if not _dispatch_base_elevation(ubo_values, Vector3(0.0, 0.0, 0.0), 1.0, histogram_set, groups_x, groups_y):
			_release([histogram_set, noise_histogram])
			return
		var coarse_counts := ctx.gpu.read_buffer(noise_histogram, 0, 0, "ocean_ratio_coarse_histogram").to_int32_array()
		var sampled := 0
		for n in coarse_counts:
			sampled += n
		var sampled_ocean := int(round(float(sampled) * float(ocean_cells) / float(cell_count)))
		if ocean_cells >= cell_count:
			ubo_values["coarse_threshold"] = NOISE_HISTOGRAM_MAX + 1.0
		else:
			ubo_values["coarse_threshold"] = value_below_count(coarse_counts, sampled_ocean, NOISE_HISTOGRAM_MIN, NOISE_HISTOGRAM_MAX)
		ctx.rd.buffer_update(noise_histogram, 0, NOISE_HISTOGRAM_BINS * 4, _zeroed_bytes(NOISE_HISTOGRAM_BINS * 4))
		# 1b. Champ complet, avec le détail de côte.
		if not _dispatch_base_elevation(ubo_values, Vector3(0.0, 0.0, 0.0), 2.0, histogram_set, groups_x, groups_y):
			_release([histogram_set, noise_histogram])
			return
		var noise_counts := ctx.gpu.read_buffer(noise_histogram, 0, 0, "ocean_ratio_noise_histogram").to_int32_array()
		if ocean_cells >= cell_count:
			ocean_threshold = NOISE_HISTOGRAM_MAX + 1.0
		else:
			ocean_threshold = value_below_count(noise_counts, ocean_cells, NOISE_HISTOGRAM_MIN, NOISE_HISTOGRAM_MAX)
		var shelf_rank := int(round(float(ocean_cells) * (1.0 - SHELF_OCEAN_FRACTION)))
		var slope_rank := int(round(float(ocean_cells) * (1.0 - SHELF_OCEAN_FRACTION - SLOPE_OCEAN_FRACTION)))
		shelf_threshold = minf(value_below_count(noise_counts, shelf_rank, NOISE_HISTOGRAM_MIN, NOISE_HISTOGRAM_MAX), ocean_threshold)
		slope_threshold = minf(value_below_count(noise_counts, slope_rank, NOISE_HISTOGRAM_MIN, NOISE_HISTOGRAM_MAX), shelf_threshold)
	
	print("  Seed: ", seed_val)
	print("  Elevation Modifier: ", elevation_modifier)
	print("  Sea Level: ", sea_level)
	print("  Cylinder Radius: ", cylinder_radius)
	print("  Ocean Ratio: ", ocean_ratio, "% -> threshold: ", ocean_threshold,
		" (shelf ", snappedf(shelf_threshold, 0.0001), ", slope ", snappedf(slope_threshold, 0.0001), ")")
	print("  Gravity: ", snappedf(gravity, 0.01), " m/s² -> max relief ",
		int(ubo_values["max_elevation_m"]), " m, max depth ", int(ubo_values["max_depth_m"]),
		" m | tectonic rate ", snappedf(tectonic_rate, 0.01))
	print("  Physical tectonics: ", active_plate_count, " plates | feature scale: ",
		snappedf(feature_frequency_scale, 0.01), " | chain width: ",
		snappedf(chain_width_km, 0.1), " km")
	print("  Dispatch: ", groups_x, "x", groups_y, " groupes (", w, "x", h, " pixels)")
	
	# 2. Génération du relief avec ce seuil.
	var generated := _dispatch_base_elevation(ubo_values,
		Vector3(ocean_threshold, shelf_threshold, slope_threshold), 0.0, histogram_set, groups_x, groups_y)
	_release([histogram_set, noise_histogram])
	if not generated:
		return
	
	# 3. Le champ de croûte fixe déjà la côte (terres > 0, océan < 0), mais
	#    les arcs insulaires et les fossés peuvent franchir le niveau de la mer.
	#    Un remappage croissant, nul dans les fonds marins, rétablit le ratio
	#    exact sans remonter la bathymétrie.
	_adjust_sea_level(ocean_cells, cell_count, sea_level, w, h, groups_x, groups_y)
	
	print("[Orchestrator] ✅ Phase 0 : Topographie de base générée")


## Une exécution de base_elevation.glsl. pass_mode = 1 remplit l'histogramme
## du champ de croûte grossier, pass_mode = 2 celui du champ complet (avec le
## détail fractal de la côte) ; 0 génère le relief.
func _dispatch_base_elevation(v: Dictionary, thresholds: Vector3, pass_mode: float,
		histogram_set: RID, groups_x: int, groups_y: int) -> bool:
	# Structure alignée std140 (80 bytes) :
	# - uint seed, width, height ; float elevation_modifier
	# - float sea_level, cylinder_radius, ocean_threshold, pass_mode
	# - float planet_radius_km ; uint active_plate_count
	# - float feature_frequency_scale, chain_width_km
	# - float shelf_threshold, slope_threshold, max_elevation_m, max_depth_m
	# - float tectonic_rate, coarse_threshold, padding x2
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(80)
	buffer_bytes.fill(0)
	buffer_bytes.encode_u32(0, int(v["seed"]))
	buffer_bytes.encode_u32(4, int(v["w"]))
	buffer_bytes.encode_u32(8, int(v["h"]))
	buffer_bytes.encode_float(12, float(v["elevation_modifier"]))
	buffer_bytes.encode_float(16, float(v["sea_level"]))
	buffer_bytes.encode_float(20, float(v["cylinder_radius"]))
	buffer_bytes.encode_float(24, thresholds.x)
	buffer_bytes.encode_float(28, pass_mode)
	buffer_bytes.encode_float(32, float(v["planet_radius_km"]))
	buffer_bytes.encode_u32(36, int(v["active_plate_count"]))
	buffer_bytes.encode_float(40, float(v["feature_frequency_scale"]))
	buffer_bytes.encode_float(44, float(v["chain_width_km"]))
	buffer_bytes.encode_float(48, thresholds.y)
	buffer_bytes.encode_float(52, thresholds.z)
	buffer_bytes.encode_float(56, float(v["max_elevation_m"]))
	buffer_bytes.encode_float(60, float(v["max_depth_m"]))
	buffer_bytes.encode_float(64, float(v["tectonic_rate"]))
	buffer_bytes.encode_float(68, float(v.get("coarse_threshold", NOISE_HISTOGRAM_MIN - 1.0)))
	
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	if not param_buffer.is_valid():
		push_error("[Orchestrator] ❌ Failed to create base_elevation param buffer")
		return false
	
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["base_elevation"], 1)
	if not param_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create base_elevation param set")
		ctx.gpu.release_rid(param_buffer)
		return false
	
	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["base_elevation"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, ctx.gpu.uniform_sets["base_elevation_textures"], 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_bind_uniform_set(compute_list, histogram_set, 2)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()
	
	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	return true


## Mesure l'histogramme des altitudes puis remappe le relief (fonction
## croissante, nulle en profondeur) pour placer exactement `ocean_cells`
## cellules sous `sea_level`.
func _adjust_sea_level(ocean_cells: int, cell_count: int, sea_level: float,
		w: int, h: int, groups_x: int, groups_y: int) -> void:
	if not ctx.gpu.pipelines.has(_ADJUST_SHADER_NAME) or not ctx.gpu.pipelines[_ADJUST_SHADER_NAME].is_valid():
		if not ctx.gpu.load_compute_shader(_ADJUST_SHADER_PATH, _ADJUST_SHADER_NAME):
			push_error("[Orchestrator] ❌ ocean_level_adjust indisponible : ratio océan non garanti")
			return
	
	var histogram := ctx.rd.storage_buffer_create(HEIGHT_HISTOGRAM_BINS * 4, _zeroed_bytes(HEIGHT_HISTOGRAM_BINS * 4))
	var histogram_uniform := RDUniform.new()
	histogram_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	histogram_uniform.binding = 1
	histogram_uniform.add_id(histogram)
	var uniform_set := ctx.rd.uniform_set_create(
		[ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["geo"]), histogram_uniform],
		ctx.gpu.shaders[_ADJUST_SHADER_NAME], 0
	)
	if not uniform_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create ocean_level_adjust set")
		ctx.gpu.release_rid(histogram)
		return
	
	_dispatch_adjust(uniform_set, 0, 0.0, sea_level, w, h, groups_x, groups_y, 0.0, 1.0)
	var counts := ctx.gpu.read_buffer(histogram, 0, 0, "ocean_ratio_height_histogram").to_int32_array()
	var target_height := value_below_count(counts, ocean_cells, HEIGHT_HISTOGRAM_MIN, HEIGHT_HISTOGRAM_MAX)
	var shift := sea_level - target_height
	var blend_depth := maxf(MIN_ADJUST_BLEND_DEPTH_M, 3.0 * absf(shift))
	print("  Ocean level adjust: ", ocean_cells, "/", cell_count, " cellules sous la mer, décalage ",
		snappedf(shift, 0.1), " m (atténué sur ", int(blend_depth), " m sous la côte)")
	if absf(shift) > 0.0:
		_dispatch_adjust(uniform_set, 1, shift, sea_level, w, h, groups_x, groups_y, target_height, blend_depth)
	_release([uniform_set, histogram])


func _dispatch_adjust(uniform_set: RID, mode: int, shift: float, sea_level: float,
		w: int, h: int, groups_x: int, groups_y: int, threshold: float, blend_depth: float) -> void:
	var push := PackedByteArray()
	push.resize(48)
	push.fill(0)
	push.encode_u32(0, mode)
	push.encode_u32(4, w)
	push.encode_u32(8, h)
	push.encode_u32(12, HEIGHT_HISTOGRAM_BINS)
	push.encode_float(16, HEIGHT_HISTOGRAM_MIN)
	push.encode_float(20, HEIGHT_HISTOGRAM_MAX)
	push.encode_float(24, shift)
	push.encode_float(28, sea_level)
	push.encode_float(32, threshold)
	push.encode_float(36, blend_depth)
	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines[_ADJUST_SHADER_NAME])
	ctx.rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
	ctx.rd.compute_list_set_push_constant(compute_list, push, push.size())
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()
	ctx.gpu.submit_gpu_work()


## Valeur t telle que `count` éléments de l'histogramme soient strictement
## inférieurs à t, par interpolation linéaire dans la case qui franchit ce
## rang. count = 0 renvoie le bord bas de la première case non vide, count =
## total le bord haut de la dernière (toutes les valeurs passent sous t).
static func value_below_count(counts: PackedInt32Array, count: int, range_min: float, range_max: float) -> float:
	var bins := counts.size()
	var width := (range_max - range_min) / float(maxi(bins, 1))
	var cumulative := 0
	var last_non_empty := -1
	for i in bins:
		var n := counts[i]
		if n <= 0:
			continue
		if count <= cumulative:
			return range_min + width * float(i)
		if count < cumulative + n:
			return range_min + width * (float(i) + float(count - cumulative) / float(n))
		cumulative += n
		last_non_empty = i
	if last_non_empty < 0:
		return range_min
	return range_min + width * float(last_non_empty + 1)


static func _zeroed_bytes(size: int) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(size)
	bytes.fill(0)
	return bytes


func _release(rids: Array) -> void:
	for rid in rids:
		ctx.gpu.release_rid(rid)
