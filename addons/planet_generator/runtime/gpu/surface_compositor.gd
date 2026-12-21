class_name PGSurfaceCompositor
extends RefCounted
## Compose la carte finale (surface sans nuages) avec une couche de nuages et
## leurs ombres portées, sur le GPU (lot L13).
##
## Point d'entrée prévu pour le rendu des nuages au runtime (lot L17) : la
## simulation fournit sa texture de nuages RGBA8 en alpha droit (rgb = couleur,
## a = opacité, même convention que la texture `clouds` de la génération) et
## appelle `composite()` à chaque trame. Le soleil, l'ombre portée et la
## composition sont définis une seule fois dans
## `runtime/shaders/common/surface_lighting.glslinc`, partagé avec
## `final_map.glsl` : ombres des nuages et du relief vont dans le même sens.
##
## Exemple :
##   var compositor := PGSurfaceCompositor.new(gpu)
##   compositor.composite(gpu.textures["final_map"], gpu.textures["clouds"],
##       output_rid, gpu.resolution, {"planet_radius_km": 150.0})

const SHADER_PATH := "res://addons/planet_generator/runtime/shaders/compute/final_composite_clouds.glsl"
const SHADER_NAME := "final_composite_clouds"

## Altitude moyenne des sommets nuageux (km) : détermine la longueur de l'ombre.
const DEFAULT_CLOUD_HEIGHT_KM := 6.0
## Fraction de lumière directe retirée sous un nuage opaque.
const DEFAULT_SHADOW_STRENGTH := 0.45

var _gpu: PGGPUContext


func _init(gpu: PGGPUContext) -> void:
	_gpu = gpu


## Charge (ou reprend du cache) le shader. Renvoie false sans RenderingDevice.
func ensure_ready() -> bool:
	if _gpu == null or _gpu.rd == null:
		return false
	if _gpu.pipelines.has(SHADER_NAME) and _gpu.pipelines[SHADER_NAME].is_valid():
		return true
	return _gpu.load_compute_shader(SHADER_PATH, SHADER_NAME)


## Crée une texture RGBA8 de stockage adaptée à la sortie de composite().
## L'appelant la libère avec rd.free_rid().
func create_output_texture(size: Vector2i) -> RID:
	if _gpu == null or _gpu.rd == null:
		return RID()
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	)
	return _gpu.rd.texture_create(format, RDTextureView.new())


## Compose `surface_rid` et `clouds_rid` dans `output_rid` (trois textures
## RGBA8 de taille `size`). Options : planet_radius_km (0 = déduit de la
## grille), cloud_height_km, shadow_strength. Le dispatch est mis en file ; la
## lecture CPU éventuelle passe par gpu.readback_texture_raw() ou rd.
func composite(surface_rid: RID, clouds_rid: RID, output_rid: RID, size: Vector2i,
		options: Dictionary = {}) -> bool:
	if not ensure_ready():
		return false
	if not (surface_rid.is_valid() and clouds_rid.is_valid() and output_rid.is_valid()):
		return false
	var uniforms: Array[RDUniform] = [
		PGGPUContext.image_uniform(0, surface_rid),
		PGGPUContext.image_uniform(1, clouds_rid),
		PGGPUContext.image_uniform(2, output_rid),
	]
	var key := "%s_%d_%d_%d" % [SHADER_NAME, surface_rid.get_id(), clouds_rid.get_id(), output_rid.get_id()]
	var uniform_set := _gpu.get_or_create_uniform_set(key, SHADER_NAME, uniforms, 0)
	if not uniform_set.is_valid():
		return false
	var push := PGGPUContext.pack_push_constants([
		size.x, size.y,
		float(options.get("planet_radius_km", 0.0)),
		float(options.get("cloud_height_km", DEFAULT_CLOUD_HEIGHT_KM)),
		float(options.get("shadow_strength", DEFAULT_SHADOW_STRENGTH)),
		0.0, 0.0, 0.0,
	])
	var groups := Vector3i(int(ceil(size.x / 16.0)), int(ceil(size.y / 16.0)), 1)
	return _gpu.dispatch(SHADER_NAME, uniform_set, push, groups)
