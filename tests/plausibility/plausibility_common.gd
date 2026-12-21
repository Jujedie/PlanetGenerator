extends RefCounted

## Outils partagés par les scènes de plausibilité.
##
## Chaque contrôle est publié sur la sortie standard sous la forme
## `PLAUSIBILITY_CHECK {json}` avec les champs `id`, `ok`, `measured`,
## `expected` et `detail`. Le runner `tools/run_tests.py` confronte ces
## résultats à `tests/plausibility/known_failures.json` : une scène quitte
## avec le code 0 dès qu'elle a pu mesurer ses invariants, qu'ils soient
## respectés ou non, et avec le code 1 seulement si la mesure est impossible.
##
## Les tests ne comparent jamais à des empreintes figées : ils vérifient des
## invariants physiques et le déterminisme entre deux exécutions.

const CHECK_PREFIX := "PLAUSIBILITY_CHECK "
## Résolution de référence du plan de test : rayon 150 km, cellules de 1 km².
const DEFAULT_RESOLUTION := Vector2i(752, 376)
const DEFAULT_SEED := 2577655122


static func params(resolution: Vector2i, overrides: Dictionary = {}) -> Dictionary:
	var p := PGParameterSchema.defaults()
	p["seed"] = DEFAULT_SEED
	p["resolution"] = resolution
	p["global_dimensions"] = resolution
	p["planet_radius"] = 150.0
	p["planet_type"] = PGPlanetData.TYPE_TERRAN
	p["avg_temperature"] = 15.0
	p["ocean_ratio"] = 71.0
	p["large_monolithic_lifecycle"] = false
	for key in overrides:
		p[key] = overrides[key]
	# Clés dérivées, comme dans _compile_generation_params() de master.gd.
	p["global_cell_area_km2"] = PGPlanetGridContract.effective_cell_area_km2(float(p["planet_radius"]), resolution)
	p["admin_country_enclave_cleanup"] = true
	p["admin_country_enclave_max_fraction"] = 0.30
	p["admin_country_enclave_dominance"] = 0.60
	p["admin_country_enclave_proximity_factor"] = 0.35
	p["saltwater_min_size"] = float(p["freshwater_max_size"]) + 1.0
	p["region_iterations"] = maxi(resolution.x, resolution.y) * 2
	p["ocean_iterations"] = maxi(resolution.x, resolution.y) * 2
	return p


## Exécute la simulation complète et renvoie les textures conservées pour
## l'export (octets bruts), ou un dictionnaire vide si le GPU est indisponible.
static func run_full(p: Dictionary) -> Dictionary:
	var resolution: Vector2i = p["resolution"]
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		push_error("[Plausibility] RenderingDevice indisponible")
		return {}
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	if orchestrator == null or orchestrator.rd == null:
		push_error("[Plausibility] Orchestrateur non initialisé")
		gpu.cleanup()
		return {}
	orchestrator.run_simulation()
	var layers := {}
	for texture_name in gpu.textures.keys():
		var rid: RID = gpu.textures[texture_name]
		if rid.is_valid():
			layers[str(texture_name)] = gpu.readback_texture_raw(str(texture_name))
	orchestrator.cleanup()
	gpu.cleanup()
	return layers


## Exécute uniquement les phases nécessaires au climat final et renvoie la
## texture `climate` (R = température en °C) et `geo` (R = altitude en m).
static func run_until_climate(p: Dictionary) -> Dictionary:
	var resolution: Vector2i = p["resolution"]
	var w := resolution.x
	var h := resolution.y
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		push_error("[Plausibility] RenderingDevice indisponible")
		return {}
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	if orchestrator == null or orchestrator.rd == null:
		push_error("[Plausibility] Orchestrateur non initialisé")
		gpu.cleanup()
		return {}
	orchestrator.run_base_elevation_phase(p, w, h)
	orchestrator.run_crust_age_phase(p, w, h)
	orchestrator.run_cratering_phase(p, w, h)
	orchestrator.run_pre_erosion_climate_phase(p, w, h)
	orchestrator.run_erosion_phase(p, w, h)
	orchestrator.run_atmosphere_phase(p, w, h)
	gpu.sync_for_cpu("plausibility_climate")
	var result := {
		"geo": gpu.readback_texture_raw("geo"),
		"climate": gpu.readback_texture_raw("climate"),
	}
	orchestrator.cleanup()
	gpu.cleanup()
	return result


## Canal R d'une texture RGBA32F.
static func channel_r_rgba32f(bytes: PackedByteArray) -> PackedFloat32Array:
	var all := bytes.to_float32_array()
	var count := all.size() / 4
	var out := PackedFloat32Array()
	out.resize(count)
	for i in range(count):
		out[i] = all[i * 4]
	return out


static func sha256(bytes: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	if bytes.size() > 0:
		ctx.update(bytes)
	return ctx.finish().hex_encode()


## Empreinte SHA-256 de chaque couche. La texture `geo` est scindée en
## `geo.height` (canal R, l'altitude exportée) et `geo.state` (canaux G, B, A :
## socle, sédiments et eau transitoires de la phase d'érosion).
static func fingerprint(layers: Dictionary) -> Dictionary:
	var out := {}
	var names := layers.keys()
	names.sort()
	for layer_name in names:
		if layer_name == "geo":
			var bytes: PackedByteArray = layers[layer_name]
			var height := PackedByteArray()
			var state := PackedByteArray()
			height.resize(bytes.size() / 4)
			state.resize(bytes.size() - height.size())
			var texel_count := bytes.size() / 16
			for i in range(texel_count):
				for b in range(4):
					height[i * 4 + b] = bytes[i * 16 + b]
				for b in range(12):
					state[i * 12 + b] = bytes[i * 16 + 4 + b]
			out["geo.height"] = sha256(height)
			out["geo.state"] = sha256(state)
		else:
			out[layer_name] = sha256(layers[layer_name])
	return out


## Latitude réelle (degrés) du centre de la ligne `y` selon le contrat de
## grille (projection cylindrique équivalente de Lambert).
static func contract_latitude_deg(y: int, resolution: Vector2i) -> float:
	var lon_lat := PGPlanetGridContract.global_cell_to_world(Vector2i(0, y), resolution)
	return rad_to_deg(lon_lat.y)


static func report(id: String, ok: bool, measured: Variant, expected: Variant, detail: String = "") -> bool:
	var payload := {
		"id": id,
		"ok": ok,
		"measured": measured,
		"expected": expected,
		"detail": detail,
	}
	print(CHECK_PREFIX, JSON.stringify(payload))
	return ok


static func finish(tree: SceneTree, setup_ok: bool) -> void:
	PGGPUContext.shutdown_shared_device()
	tree.quit(0 if setup_ok else 1)
