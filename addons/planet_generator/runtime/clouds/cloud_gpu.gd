class_name PGCloudGpu
extends RefCounted
## Petit contexte de calcul GPU propre à la simulation de nuages (lot L17).
##
## Pourquoi pas PGGPUContext : son RenderingDevice partagé appartient au thread
## qui l'a créé (le worker de génération, tant que le service tourne) et ne peut
## pas être utilisé depuis le thread principal du jeu. Un RenderingDevice local
## est lié à son thread créateur ; la simulation en crée donc un à elle, sur le
## thread qui l'instancie, ce qui la rend utilisable pendant qu'une génération
## tourne en arrière-plan. Les helpers statiques de PGGPUContext (push constants,
## uniforms) sont réutilisés tels quels.

var rd: RenderingDevice
var shaders: Dictionary = {}
var pipelines: Dictionary = {}
var textures: Dictionary = {}

var _owns_device := true
var _uniform_sets: Dictionary = {}
var _pending := false


func _init(device: RenderingDevice = null) -> void:
	if device != null:
		rd = device
		_owns_device = false
	else:
		rd = RenderingServer.create_local_rendering_device()


func is_valid() -> bool:
	return rd != null


func load_shader(path: String, shader_name: String) -> bool:
	if rd == null:
		return false
	var shader_file := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
	if shader_file == null:
		push_error("PGCloudGpu : échec de chargement de " + path)
		return false
	var spirv: RDShaderSPIRV = shader_file.get_spirv()
	if spirv == null:
		return false
	var compile_error := spirv.get_stage_compile_error(RenderingDevice.SHADER_STAGE_COMPUTE)
	if not compile_error.is_empty():
		push_error("PGCloudGpu : compilation GLSL [%s] :\n%s" % [shader_name, compile_error])
		return false
	var shader_rid := rd.shader_create_from_spirv(spirv, shader_name)
	if not shader_rid.is_valid():
		return false
	var pipeline_rid := rd.compute_pipeline_create(shader_rid)
	if not pipeline_rid.is_valid():
		rd.free_rid(shader_rid)
		return false
	shaders[shader_name] = shader_rid
	pipelines[shader_name] = pipeline_rid
	return true


## Uniform set créé une fois par clé et réutilisé à chaque pas.
func uniform_set(key: String, shader_name: String, uniforms: Array[RDUniform]) -> RID:
	if _uniform_sets.has(key):
		var existing: RID = _uniform_sets[key]
		if existing.is_valid() and rd.uniform_set_is_valid(existing):
			return existing
	if not shaders.has(shader_name):
		return RID()
	var created := rd.uniform_set_create(uniforms, shaders[shader_name], 0)
	if created.is_valid():
		_uniform_sets[key] = created
	return created


## Met un dispatch en file (une compute list). Pas de synchronisation.
func dispatch(shader_name: String, set_rid: RID, push_constants: PackedByteArray,
		groups: Vector3i) -> bool:
	if rd == null or not pipelines.has(shader_name) or not set_rid.is_valid():
		return false
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, pipelines[shader_name])
	rd.compute_list_bind_uniform_set(list, set_rid, 0)
	if not push_constants.is_empty():
		rd.compute_list_set_push_constant(list, push_constants, push_constants.size())
	rd.compute_list_dispatch(list, maxi(groups.x, 1), maxi(groups.y, 1), maxi(groups.z, 1))
	rd.compute_list_end()
	_pending = true
	return true


## Soumet la file et attend la fin du GPU.
func sync() -> void:
	if rd == null or not _pending:
		return
	rd.submit()
	rd.sync()
	_pending = false


func read_texture(rid: RID) -> PackedByteArray:
	sync()
	return rd.texture_get_data(rid, 0)


func read_named_texture(texture_name: String) -> PackedByteArray:
	return read_texture(textures[texture_name])


func make_texture(size: Vector2i, format_id: int, data: PackedByteArray = PackedByteArray()) -> RID:
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = format_id
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	if data.is_empty():
		return rd.texture_create(format, RDTextureView.new())
	return rd.texture_create(format, RDTextureView.new(), [data])


## Libère une ressource après la fin des commandes en cours.
func release(rid: RID) -> void:
	if rd != null and rid.is_valid():
		sync()
		rd.free_rid(rid)


func cleanup() -> void:
	if rd == null:
		return
	sync()
	for rid in _uniform_sets.values():
		if (rid as RID).is_valid() and rd.uniform_set_is_valid(rid):
			rd.free_rid(rid)
	_uniform_sets.clear()
	for rid in pipelines.values():
		if (rid as RID).is_valid():
			rd.free_rid(rid)
	pipelines.clear()
	for rid in shaders.values():
		if (rid as RID).is_valid():
			rd.free_rid(rid)
	shaders.clear()
	for rid in textures.values():
		if (rid as RID).is_valid():
			rd.free_rid(rid)
	textures.clear()
	if _owns_device:
		# Un RenderingDevice local est un Object : il faut le libérer à la main.
		rd.free()
	rd = null
