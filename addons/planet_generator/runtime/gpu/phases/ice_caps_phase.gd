extends RefCounted
## Phase « BANQUISE » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Phase banquise - exécutée APRÈS l'eau afin de rester strictement maritime
func run(params: Dictionary, w: int, h: int) -> void:
	var atmosphere_type = int(params.get("planet_type", 0))

	# Ces types ne génèrent aucune surface liquide. Leur éventuel givre
	# terrestre est rendu directement dans la carte finale.
	if atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]:
		print("[Orchestrator] ⏭️ Phase 3.5 : pas de banquise sans surface liquide")
		return

	print("[Orchestrator] 🧊 Phase 3.5 : Banquise")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	var seed_val = int(params.get("seed", 12345))
	var ice_probability = float(params.get("ice_probability", 0.9))
	var sea_level = float(params.get("sea_level", 0.0))
	# Le shader travaille en kilomètres : il lui faut le rayon réel.
	var planet_radius_km = maxf(float(params.get("planet_radius", 150.0)), 1.0)
	
	_dispatch_ice_caps(w, h, groups_x, groups_y, seed_val, ice_probability, atmosphere_type, sea_level, planet_radius_km)
	
	print("[Orchestrator] ✅ Phase 3.5 : Banquise terminée")


## Dispatch le shader de banquise
func _dispatch_ice_caps(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, ice_probability: float, atmosphere_type: int, sea_level: float, planet_radius_km: float) -> void:
	if not ctx.gpu.shaders.has("ice_caps") or not ctx.gpu.shaders["ice_caps"].is_valid():
		push_warning("[Orchestrator] ⚠️ ice_caps shader non disponible")
		return
	
	# Uniform set créé à la demande (water_colored n'existe qu'après la phase eau).
	if not ctx.gpu.textures.has("water_colored") or not ctx.gpu.textures["water_colored"].is_valid():
		push_error("[Orchestrator] ❌ water_colored texture indisponible pour ice_caps")
		return
	var texture_set := ctx.gpu.get_image_set("ice_caps_textures", "ice_caps", {
		0: "geo", 1: "climate", 2: "ice_caps", 3: "water_colored",
	})
	if not texture_set.is_valid():
		push_error("[Orchestrator] ❌ Failed to create ice_caps textures uniform set")
		return
	
	print("  • Banquise (probabilité: ", ice_probability, ")")
	
	# Bloc push_constant (32 octets) : seed, width, height, ice_probability,
	# atmosphere_type, sea_level, planet_radius_km, padding.
	ctx.gpu.dispatch("ice_caps", texture_set,
		PGGPUContext.pack_push_constants([
			seed_val, w, h, ice_probability, atmosphere_type, sea_level,
			planet_radius_km, 0,
		]), Vector3i(groups_x, groups_y, 1))
