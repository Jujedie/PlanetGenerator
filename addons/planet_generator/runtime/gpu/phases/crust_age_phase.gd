extends RefCounted
## Phase « ÂGE DE CROÛTE OCÉANIQUE (JFA) » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Calcule l'âge de la croûte océanique via Jump Flooding Algorithm.
##
## Le JFA propage la distance depuis les dorsales (frontières divergentes).
## L'âge est ensuite calculé à partir de cette distance et du taux d'expansion.
## La subsidence thermique est appliquée au plancher océanique.
##
## @param params: Dictionnaire contenant les paramètres de simulation
## @param w: Largeur de la texture
## @param h: Hauteur de la texture
func run(params: Dictionary, w: int, h: int) -> void:
	# Vérifier que les shaders sont disponibles
	if not ctx.gpu.shaders.has("crust_age_jfa") or not ctx.gpu.shaders["crust_age_jfa"].is_valid():
		push_warning("[Orchestrator] ⚠️ crust_age_jfa shader non disponible, phase ignorée")
		return
	if not ctx.gpu.shaders.has("crust_age_finalize") or not ctx.gpu.shaders["crust_age_finalize"].is_valid():
		push_warning("[Orchestrator] ⚠️ crust_age_finalize shader non disponible, phase ignorée")
		return
	if (
		not ctx.gpu.uniform_sets.has("crust_age_jfa_textures")
		or not ctx.gpu.uniform_sets["crust_age_jfa_textures"].is_valid()
		or not ctx.gpu.uniform_sets.has("crust_age_jfa_textures_swap")
		or not ctx.gpu.uniform_sets["crust_age_jfa_textures_swap"].is_valid()
	):
		push_warning("[Orchestrator] ⚠️ crust_age_jfa uniform set non disponible, phase ignorée")
		return
	
	print("[Orchestrator] 🌊 Phase 0.5 : Âge de Croûte Océanique (JFA)")
	
	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)
	
	# Paramètres de simulation
	var spreading_rate = float(params.get("spreading_rate", 50.0))  # km/Ma
	var planet_radius = float(params.get("planet_radius", 6371.0))  # km
	var max_age = float(params.get("max_crust_age", 200.0))  # Ma
	var subsidence_coeff = float(params.get("subsidence_coeff", 2800.0))  # m
	var sea_level = float(params.get("sea_level", 0.0))
	
	# Calculer le nombre de passes JFA
	var max_dim = max(w, h)
	var num_passes = int(ceil(log(float(max_dim)) / log(2.0))) + 1
	
	print("  Spreading Rate: ", spreading_rate, " km/Ma")
	print("  Planet Radius: ", planet_radius, " km")
	print("  JFA Passes: ", num_passes)
	
	# === PASSES JFA : une seule compute list, barrière entre deux passes ===
	# La passe d'initialisation écrit toujours dans crust_age (B->A) ; chaque
	# propagation lit le résultat de la précédente (ping-pong A<->B).
	var batch := ctx.gpu.begin_compute()
	_queue_jfa_pass(batch, w, h, groups_x, groups_y, 0, max_dim, spreading_rate, sea_level, true)
	var step_size = max_dim / 2
	var pass_idx = 1
	var current_is_primary = true
	while step_size >= 1:
		# Si A est courant, écrire A->B. Sinon écrire B->A.
		batch.barrier()
		var write_to_primary = not current_is_primary
		_queue_jfa_pass(batch, w, h, groups_x, groups_y, pass_idx, step_size, spreading_rate, sea_level, write_to_primary)
		current_is_primary = not current_is_primary
		step_size = step_size / 2
		pass_idx += 1

	# La finalisation lit toujours crust_age. Si la dernière propagation a
	# produit crust_age_temp, une dernière relaxation step=1 la ramène dans A.
	if not current_is_primary:
		batch.barrier()
		_queue_jfa_pass(batch, w, h, groups_x, groups_y, pass_idx, 1, spreading_rate, sea_level, true)
		pass_idx += 1
	batch.end()
	
	print("  JFA terminé après ", pass_idx, " passes")
	
	# === PASSE FINALE : CALCUL ÂGE ET SUBSIDENCE ===
	_dispatch_crust_age_finalize(w, h, groups_x, groups_y, spreading_rate, planet_radius, max_age, subsidence_coeff, sea_level)
	
	print("[Orchestrator] ✅ Phase 0.5 : Âge de croûte calculé")


## Ajoute une passe JFA à la compute list `batch` (push constants, pas d'UBO).
## Bloc push_constant de crust_age_jfa : width, height, pass_index, step_size,
## spreading_rate, sea_level, padding2, padding3 (32 octets).
func _queue_jfa_pass(batch: PGGPUContext.PGComputeBatch, w: int, h: int, groups_x: int, groups_y: int, pass_index: int, step_size: int, spreading_rate: float, sea_level: float, use_swap: bool) -> void:
	var uniform_set_name = "crust_age_jfa_textures_swap" if use_swap else "crust_age_jfa_textures"
	batch.dispatch("crust_age_jfa", ctx.gpu.uniform_sets[uniform_set_name],
		PGGPUContext.pack_push_constants([
			w, h, pass_index, step_size, spreading_rate, sea_level, 0.0, 0.0,
		]), Vector3i(groups_x, groups_y, 1))


## Dispatch la passe de finalisation (calcul âge + subsidence).
## Bloc push_constant : width, height, spreading_rate, planet_radius, max_age,
## subsidence_coeff, sea_level, padding2 (32 octets).
func _dispatch_crust_age_finalize(w: int, h: int, groups_x: int, groups_y: int, spreading_rate: float, planet_radius: float, max_age: float, subsidence_coeff: float, sea_level: float) -> void:
	ctx.gpu.dispatch("crust_age_finalize", ctx.gpu.uniform_sets["crust_age_finalize_textures"],
		PGGPUContext.pack_push_constants([
			w, h, spreading_rate, planet_radius, max_age, subsidence_coeff, sea_level, 0.0,
		]), Vector3i(groups_x, groups_y, 1))
