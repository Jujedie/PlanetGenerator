extends RefCounted
## Phase « RESSOURCES & PÉTROLE » du pipeline GPU (lot L12).
##
## Les gisements sont placés selon leur contexte géologique et climatique :
## plaques (signal de frontière), relief, climat, débit des rivières et masque
## d'eau sont lus par `ressources/resources.glsl` et `ressources/petrole.glsl`,
## avec la table de règles de PGResourceGeology envoyée en buffer de stockage.
## Les deux shaders partagent une même compute list (aucune dépendance entre
## eux) et leurs uniform sets sont créés ici, pour cette exécution seulement.

const LOG_TAG := "Resources"

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Génère les cartes de pétrole et de ressources minérales.
func run(params: Dictionary, w: int, h: int) -> void:
	var gpu := ctx.gpu
	gpu.initialize_resources_textures()
	for name in ["geo", "climate", "plates", "river_flux", "water_mask", "petrole", "resources", "resources_multi"]:
		if not gpu.textures.has(name) or not gpu.textures[name].is_valid():
			PGLog.warn("Texture '%s' indisponible : phase ressources ignorée" % name, LOG_TAG)
			return

	var groups := Vector3i(ceili(float(w) / 16.0), ceili(float(h) / 16.0), 1)
	var seed_val := int(params.get("seed", 12345)) & 0xFFFFFFFF
	var planet_type := int(params.get("planet_type", PGPlanetData.TYPE_TERRAN))
	var sea_level := float(params.get("sea_level", 0.0))
	# Rayon physique : les échelles des shaders sont en km, indépendantes de w.
	var radius_km := maxf(float(params.get("planet_radius", float(w) / (2.0 * PI))), 1.0)
	# Seuils de rivières calculés par la phase eau (INF sans hydrologie).
	var flux_lo := float(params.get("river_affluent_threshold", INF))
	var flux_hi := float(params.get("river_riviere_threshold", INF))
	var petrole_probability := float(params.get("petrole_probability", 0.025))
	var petrole_deposit_size := float(params.get("petrole_deposit_size", 200.0))
	var global_richness := float(params.get("global_richness", 1.0))

	var batch := gpu.begin_compute()
	var owned: Array[RID] = []

	var oil_set := _create_set("petrole", [
		gpu.create_texture_uniform(5, gpu.textures["petrole"]),
	])
	if oil_set.is_valid():
		owned.append(oil_set)
		batch.dispatch("petrole", oil_set, PGGPUContext.pack_push_constants([
			w, h, seed_val, planet_type,
			sea_level, radius_km, petrole_probability, petrole_deposit_size,
			flux_lo, flux_hi, 0, 0,
		]), groups)

	var table := PGResourceGeology.build_gpu_table().to_byte_array()
	var table_buffer := gpu.rd.storage_buffer_create(table.size(), table)
	if table_buffer.is_valid():
		var table_uniform := RDUniform.new()
		table_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		table_uniform.binding = 7
		table_uniform.add_id(table_buffer)
		var res_set := _create_set("resources", [
			gpu.create_texture_uniform(5, gpu.textures["resources"]),
			gpu.create_texture_uniform(6, gpu.textures["resources_multi"]),
			table_uniform,
		])
		if res_set.is_valid():
			owned.append(res_set)
			batch.dispatch("resources", res_set, PGGPUContext.pack_push_constants([
				w, h, seed_val, planet_type,
				sea_level, radius_km, global_richness, flux_lo,
				flux_hi, PGPlanetData.RESSOURCES.size(), 0, 0,
			]), groups)
	else:
		PGLog.error("Buffer de règles des ressources non créé", LOG_TAG)

	if not batch.end():
		PGLog.error("Dispatch des ressources en échec", LOG_TAG)
	# Les sets d'abord, puis le buffer qu'ils référencent (libération différée
	# par le contexte tant que le travail GPU n'est pas terminé).
	for rid in owned:
		gpu.release_rid(rid)
	if table_buffer.is_valid():
		gpu.release_rid(table_buffer)


## Uniform set 0 commun aux deux shaders : entrées en lecture (bindings 0 à 4)
## plus les sorties propres à chacun.
func _create_set(shader_name: String, extra: Array) -> RID:
	var gpu := ctx.gpu
	if not gpu.shaders.has(shader_name) or not gpu.shaders[shader_name].is_valid():
		PGLog.warn("Shader '%s' indisponible" % shader_name, LOG_TAG)
		return RID()
	var uniforms: Array[RDUniform] = [
		gpu.create_texture_uniform(0, gpu.textures["geo"]),
		gpu.create_texture_uniform(1, gpu.textures["climate"]),
		gpu.create_texture_uniform(2, gpu.textures["plates"]),
		gpu.create_texture_uniform(3, gpu.textures["river_flux"]),
		gpu.create_texture_uniform(4, gpu.textures["water_mask"]),
	]
	for uniform in extra:
		uniforms.append(uniform)
	var set_rid := gpu.rd.uniform_set_create(uniforms, gpu.shaders[shader_name], 0)
	if not set_rid.is_valid():
		PGLog.error("Uniform set '%s' non créé" % shader_name, LOG_TAG)
	return set_rid
