extends RefCounted
## Phase « PIPELINE SIMPLIFIÉ » du pipeline GPU, extraite de PGGPUOrchestrator.
##
## Le code est déplacé tel quel depuis l'orchestrateur : seules les références
## à l'état partagé passent désormais par `ctx` (l'orchestrateur), qui garde
## l'enchaînement, le minutage et l'annulation. Une instance est créée pour
## chaque exécution, elle ne conserve donc aucune référence durable.

var ctx: PGGPUOrchestrator


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Exécute le pipeline complet de génération d'une planète gazeuse :
## 1. Calcul du champ de vélocité (jets zonaux + tourbillons curl-noise)
## 2. Initialisation du colorant (bandes de couleur)
## 3. Advection semi-lagrangienne du colorant sur N itérations (ping-pong)
## 4. Composition finale (climat + tempêtes + assombrissement polaire)
func run(params: Dictionary, w: int, h: int) -> void:
	print("[Orchestrator] 🪐 Pipeline gazeuse multi-passes (advection fluide)")

	if not ctx.rd:
		push_warning("[Orchestrator] ⚠️ RD non disponible, pipeline gazeuse ignoré")
		return

	ctx.gpu.initialize_gas_giant_textures()
	ctx.gpu.initialize_final_map_textures()

	var groups_x = ceili(float(w) / 16.0)
	var groups_y = ceili(float(h) / 16.0)

	var seed_val = int(params.get("seed", 12345))
	var cylinder_radius = float(w) / (2.0 * PI)
	var avg_temperature = float(params.get("avg_temperature", 15.0))
	var num_bands = clampi(int(params.get("gas_giant_num_bands", 12)), 6, 24)
	var jet_strength = float(params.get("gas_giant_jet_strength", 4.0))
	var eddy_strength = float(params.get("gas_giant_eddy_strength", 2.5))
	var advection_dt = float(params.get("gas_giant_advection_dt", 1.4))

	# --- Iteration count: scale with resolution -----------------------------
	# Displacement per iteration is roughly constant in PIXELS (velocity/dt
	# are resolution-independent by design), so the fraction of the
	# circumference actually mixed per iteration shrinks as resolution
	# grows. Compensate with more, smaller, accurate steps at higher
	# resolution-scaled loop keeps gas giant detail stable across output sizes.
	var base_iterations = int(params.get("gas_giant_advection_iterations", 40))
	var reference_width = float(params.get("gas_giant_reference_width", 1024.0))
	var resolution_scale = max(float(w) / reference_width, 1.0)
	var advection_iterations = int(round(float(base_iterations) * resolution_scale))
	advection_iterations = clampi(advection_iterations, base_iterations, base_iterations * 8)

	# --- Sharpen: keep TOTAL compounded contrast fixed, not per-step -------
	# La correction agit maintenant sur la saturation autour de la luminance,
	# pas sur chaque canal autour de 0.5. Une correction totale faible conserve
	# les filaments sans pousser les bandes claires vers le blanc pur ni les
	# bandes sombres vers le noir.
	var target_total_sharpen = clampf(float(params.get("gas_giant_target_sharpen", 1.18)), 1.0, 1.5)
	var advection_sharpen = pow(target_total_sharpen, 1.0 / float(advection_iterations))

	# === PASSE 1 : CHAMP DE VÉLOCITÉ (calculé une seule fois) ===
	_dispatch_gas_giant_velocity_init(w, h, groups_x, groups_y, seed_val, cylinder_radius, num_bands, jet_strength, eddy_strength)

	# === PASSE 2 : INITIALISATION DU COLORANT ===
	_dispatch_gas_giant_dye_init(w, h, groups_x, groups_y, seed_val, cylinder_radius, avg_temperature, num_bands)

	# === PASSE 3 : ADVECTION (ping-pong dye_a <-> dye_b) ===
	print("  • Advection du colorant (", advection_iterations, " passes, sharpen/step=", advection_sharpen, ")...")
	var advection_completed := _dispatch_gas_giant_advection(
		w,
		h,
		groups_x,
		groups_y,
		advection_iterations,
		advection_dt,
		advection_sharpen,
	)

	# The final composition can consume either side of the ping-pong pair,
	# avoiding another GPU submission just to copy an odd final pass.
	var final_dye_texture: RID = ctx.gpu.textures["gas_dye_a"]
	if advection_completed and advection_iterations % 2 == 1:
		final_dye_texture = ctx.gpu.textures["gas_dye_b"]

	# === PASSE 4 : COMPOSITION FINALE ===
	_dispatch_gas_giant_final(w, h, groups_x, groups_y, seed_val, cylinder_radius, avg_temperature, final_dye_texture)

	print("[Orchestrator] ✅ Pipeline gazeuse terminée")


func _dispatch_gas_giant_velocity_init(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, num_bands: int, jet_strength: float, eddy_strength: float) -> void:
	if not ctx.gpu.shaders.has("gas_giant_velocity_init") or not ctx.gpu.shaders["gas_giant_velocity_init"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_velocity_init shader non disponible")
		return

	var tex_uniforms: Array[RDUniform] = [
		ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["gas_velocity"]),
	]
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_velocity_init"], 0)

	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_float(12, cylinder_radius)
	buffer_bytes.encode_u32(16, num_bands)
	buffer_bytes.encode_float(20, jet_strength)
	buffer_bytes.encode_float(24, eddy_strength)
	buffer_bytes.encode_float(28, 0.0)

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["gas_giant_velocity_init"], 1)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_velocity_init"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_gas_giant_dye_init(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, avg_temperature: float, num_bands: int) -> void:
	if not ctx.gpu.shaders.has("gas_giant_dye_init") or not ctx.gpu.shaders["gas_giant_dye_init"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_dye_init shader non disponible")
		return

	var tex_uniforms: Array[RDUniform] = [
		ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["gas_dye_a"]),
	]
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_dye_init"], 0)

	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_u32(12, num_bands)
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_float(20, avg_temperature)
	buffer_bytes.encode_float(24, 0.0)
	buffer_bytes.encode_float(28, 0.0)

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["gas_giant_dye_init"], 1)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_dye_init"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)


func _dispatch_gas_giant_advection(w: int, h: int, groups_x: int, groups_y: int, iterations: int, dt: float, sharpen: float) -> bool:
	if not ctx.gpu.shaders.has("gas_giant_advect") or not ctx.gpu.shaders["gas_giant_advect"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_advect shader non disponible")
		return false
	if iterations <= 0:
		return true

	# Parameters must remain distinct because all commands are submitted
	# together. Texture bindings only have two ping-pong configurations.
	# Keep every RID alive until the single GPU sync below.
	var texture_sets: Array[RID] = []
	var param_buffers: Array[RID] = []
	var param_sets: Array[RID] = []

	for swap_index in range(mini(iterations, 2)):
		var use_swap := swap_index == 1
		var input_tex: RID = ctx.gpu.textures["gas_dye_b"] if use_swap else ctx.gpu.textures["gas_dye_a"]
		var output_tex: RID = ctx.gpu.textures["gas_dye_a"] if use_swap else ctx.gpu.textures["gas_dye_b"]

		var tex_uniforms: Array[RDUniform] = [
			ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["gas_velocity"]),
			ctx.gpu.create_texture_uniform(1, input_tex),
			ctx.gpu.create_texture_uniform(2, output_tex),
		]
		var tex_set := ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_advect"], 0)
		if not tex_set.is_valid():
			push_error("[Orchestrator] ❌ Failed to create gas advection texture set")
			ctx._free_rid_array(param_sets)
			ctx._free_rid_array(param_buffers)
			ctx._free_rid_array(texture_sets)
			return false
		texture_sets.append(tex_set)

	for pass_index in range(iterations):
		var buffer_bytes := PackedByteArray()
		buffer_bytes.resize(32)
		buffer_bytes.encode_u32(0, w)
		buffer_bytes.encode_u32(4, h)
		buffer_bytes.encode_u32(8, pass_index)
		buffer_bytes.encode_float(12, dt)
		buffer_bytes.encode_float(16, sharpen)
		buffer_bytes.encode_float(20, 0.0)
		buffer_bytes.encode_float(24, 0.0)
		buffer_bytes.encode_float(28, 0.0)

		var param_buffer := ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
		if not param_buffer.is_valid():
			push_error("[Orchestrator] ❌ Failed to create gas advection parameter buffer")
			ctx._free_rid_array(param_sets)
			ctx._free_rid_array(param_buffers)
			ctx._free_rid_array(texture_sets)
			return false
		param_buffers.append(param_buffer)

		var param_uniform := RDUniform.new()
		param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
		param_uniform.binding = 0
		param_uniform.add_id(param_buffer)
		var param_set := ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["gas_giant_advect"], 1)
		if not param_set.is_valid():
			push_error("[Orchestrator] ❌ Failed to create gas advection parameter set")
			ctx._free_rid_array(param_sets)
			ctx._free_rid_array(param_buffers)
			ctx._free_rid_array(texture_sets)
			return false
		param_sets.append(param_set)

	var compute_list := ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_advect"])
	for pass_index in range(iterations):
		ctx.rd.compute_list_bind_uniform_set(compute_list, texture_sets[pass_index % 2], 0)
		ctx.rd.compute_list_bind_uniform_set(compute_list, param_sets[pass_index], 1)
		ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
		if pass_index + 1 < iterations:
			ctx.rd.compute_list_add_barrier(compute_list)
	ctx.rd.compute_list_end()

	# One submit/sync replaces the previous CPU/GPU round-trip per iteration.
	ctx.gpu.submit_gpu_work()

	ctx._free_rid_array(param_sets)
	ctx._free_rid_array(param_buffers)
	ctx._free_rid_array(texture_sets)
	return true


func _dispatch_gas_giant_final(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, avg_temperature: float, dye_texture: RID) -> void:
	if not ctx.gpu.shaders.has("gas_giant_final") or not ctx.gpu.shaders["gas_giant_final"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_final shader non disponible")
		return

	var tex_uniforms: Array[RDUniform] = [
		ctx.gpu.create_texture_uniform(0, dye_texture),
		ctx.gpu.create_texture_uniform(1, ctx.gpu.textures["gas_velocity"]),
		ctx.gpu.create_texture_uniform(2, ctx.gpu.textures["climate"]),
		ctx.gpu.create_texture_uniform(3, ctx.gpu.textures["final_map"]),
	]
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_final"], 0)

	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(32)
	buffer_bytes.encode_u32(0, w)
	buffer_bytes.encode_u32(4, h)
	buffer_bytes.encode_u32(8, seed_val)
	buffer_bytes.encode_float(12, cylinder_radius)
	buffer_bytes.encode_float(16, avg_temperature)
	buffer_bytes.encode_float(20, 0.0)
	buffer_bytes.encode_float(24, 0.0)
	buffer_bytes.encode_float(28, 0.0)

	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var param_set = ctx.rd.uniform_set_create([param_uniform], ctx.gpu.shaders["gas_giant_final"], 1)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_final"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param_set, 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param_set)
	ctx.gpu.release_rid(param_buffer)
	ctx.gpu.release_rid(tex_set)
