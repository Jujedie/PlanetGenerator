extends RefCounted
## Phase « CLIMAT PRÉLIMINAIRE POUR L'ÉROSION » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.
const _AtmospherePhase := preload("res://addons/planet_generator/runtime/gpu/phases/atmosphere_phase.gd")

var ctx: PGGPUOrchestrator
var _atmosphere: _AtmospherePhase


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context
	_atmosphere = _AtmospherePhase.new(context)


## Calcule uniquement température et précipitation sur le relief pré-érodé.
## Ce pré-passage fournit à l'érosion une pluie valide sans générer deux fois
## les nuages. Le passage climatique complet est recalculé après l'érosion.
func run(params: Dictionary, w: int, h: int) -> void:
	var atmosphere_type = int(params.get("planet_type", 0))
	if atmosphere_type in [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE]:
		return

	print("[Orchestrator] 🌦️ Phase 1.5 : Climat préliminaire pour l'érosion")
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	var seed_val = int(params.get("seed", 12345))
	var avg_temperature = float(params.get("avg_temperature", 15.0))
	var avg_precipitation = float(params.get("global_humidity", 0.5))
	var sea_level = float(params.get("sea_level", 0.0))
	var cylinder_radius = float(w) / (2.0 * PI)

	_atmosphere._dispatch_temperature(w, h, groups_x, groups_y, seed_val, avg_temperature, sea_level, cylinder_radius, atmosphere_type)
	_atmosphere._dispatch_precipitation(w, h, groups_x, groups_y, seed_val, avg_precipitation, cylinder_radius, atmosphere_type, sea_level)
	print("[Orchestrator] ✅ Climat préliminaire prêt")
