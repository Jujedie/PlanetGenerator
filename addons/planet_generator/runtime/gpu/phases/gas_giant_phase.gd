extends RefCounted
## Phase « PIPELINE SIMPLIFIÉ » du pipeline GPU, extraite de PGGPUOrchestrator :
## génération d'une planète gazeuse par advection d'un colorant.
##
## Lot L13 (audit R8) : la structure atmosphérique suit désormais la physique
## des géantes gazeuses, calculée ici côté CPU puis transmise aux shaders.
##
## 1. Jets zonaux (échelle de Rhines). La turbulence bidimensionnelle sur une
##    sphère en rotation s'organise en jets zonaux espacés de
##        L_β = π·sqrt(U / β),   β = 2Ω·cos(lat) / R
##    Le nombre de bandes par hémisphère varie donc comme sqrt(Ω·R / U) :
##    rotation rapide, grand rayon ou vents faibles = jets plus nombreux et
##    étroits ; l'espacement s'élargit vers les pôles (β ∝ cos lat). Le profil
##    est calculé pour une demi-sphère puis appliqué aux deux hémisphères, avec
##    une petite perturbation aléatoire propre à chacun (Jupiter n'est pas
##    parfaitement symétrique). Le jet équatorial est prograde, large et
##    superrotatif ; les jets rétrogrades sont plus faibles que les progrades.
## 2. Zones et ceintures. Une zone (claire, ascendance) se trouve entre un jet
##    rétrograde côté équateur et un jet prograde côté pôle (cisaillement
##    anticyclonique) ; une ceinture (sombre, subsidence) entre un jet prograde
##    côté équateur et un rétrograde côté pôle. Les couleurs sont calées sur
##    ces positions.
## 3. Vortex longue durée. Un grand anticyclone ovale (type Grande Tache Rouge)
##    au centre d'une zone tropicale, quelques ovales blancs anticycloniques
##    dans les zones tempérées, quelques cyclones sombres allongés (« barges »)
##    dans les ceintures. Un anticyclone tourne dans le sens horaire au Nord et
##    antihoraire au Sud (vorticité de signe opposé à f = 2Ω·sin(lat)). Leur
##    fonction de courant est stationnaire : leurs lignes de courant restent
##    fermées pendant toute l'advection, le colorant piégé y persiste.
## 4. Régime polaire. Au-delà d'environ 60-65° (borne tirée par hémisphère),
##    les jets et les bandes s'atténuent ; une brume plus sombre et moins
##    contrastée et de petits cyclones (cf. amas de cyclones polaires vus par
##    Juno) remplacent la structure zonale.
## 5. Couleur pilotée par la température moyenne (classes de Sudarsky) :
##    nuages d'ammoniac crème et brun-orangé (Jupiter, ~ -110 °C), plus pâles
##    vers -140 °C (Saturne), méthane cyan-bleu sous ~ -170 °C (Uranus,
##    Neptune), nuages d'eau blancs vers 0 °C, atmosphère sans nuages bleu
##    azur, puis géantes très chaudes sombres. La graine ne fait que nuancer.
##
## Paramètres conservés : `gas_giant_num_bands` devient un multiplicateur du
## nombre de bandes issu de Rhines (12 = ×1, 6 = ×0,5, 24 = ×2) ;
## `gas_giant_jet_strength` fixe la vitesse U des jets (et entre dans Rhines) ;
## `gas_giant_eddy_strength` l'intensité des tourbillons ; dt, itérations et
## netteté pilotent toujours l'advection.

var ctx: PGGPUOrchestrator
## Dernier champ calculé par run() (lot L16) : nom de la texture de colorant
## final et structure CPU (profil, vortex, palette), pour le détail à la demande.
var last_field: Dictionary = {}

## Références de l'échelle de Rhines : la valeur par défaut de
## `gas_giant_num_bands` (12 alternances zone/ceinture par hémisphère, comme
## Jupiter) correspond à la rotation de Jupiter (≈ 10 h), au rayon par défaut
## du schéma et à la vitesse de jet par défaut. Les rayons du générateur ne
## sont pas des rayons physiques de géante : seul le rapport R / R_ref compte.
const RHINES_REF_PERIOD_H := 10.0
const RHINES_REF_RADIUS_KM := 150.0
const RHINES_REF_JET := 4.0
const RHINES_REF_BANDS := 12.0
## Bornes du nombre d'alternances par hémisphère (au-delà de ~26 les bandes
## ne mesurent plus que quelques pixels sur une carte 1024×512).
const MIN_BANDS := 3.0
const SOFT_MAX_BANDS := 16.0
const HARD_MAX_BANDS := 26.0
## Latitude de référence de la région à bandes (degrés).
const BAND_REGION_DEG := 65.0

## Table du profil zonal : une entrée tous les 0,25° de -90° à +90°.
const PROFILE_STEP_DEG := 0.25
const PROFILE_SIZE := 721
const MAX_VORTICES := 32

const VORTEX_GREAT_SPOT := 0
const VORTEX_WHITE_OVAL := 1
const VORTEX_BARGE := 2
const VORTEX_POLAR := 3


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


## Exécute le pipeline complet de génération d'une planète gazeuse :
## 1. Calcul du champ de vélocité (jets de Rhines + vortex + tourbillons)
## 2. Initialisation du colorant (zones/ceintures, vortex)
## 3. Advection semi-lagrangienne du colorant sur N itérations (ping-pong)
## 4. Composition finale (vortex nets, brume polaire, tonalité)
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
	var num_bands_param = clampf(float(params.get("gas_giant_num_bands", 12)), 6.0, 24.0)
	var jet_strength = maxf(float(params.get("gas_giant_jet_strength", 4.0)), 0.1)
	var eddy_strength = float(params.get("gas_giant_eddy_strength", 2.5))
	var advection_dt = float(params.get("gas_giant_advection_dt", 1.4))
	var rotation_h = maxf(float(params.get("rotation_period_hours", 24.0)), 1.0)
	var radius_km = rhines_radius_km(params)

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
	# Sous la largeur de référence, le nombre d'itérations ne baisse pas : on
	# réduit plutôt les vitesses pour que la fraction de circonférence
	# parcourue (donc l'aspect) reste la même qu'en 1024 px.
	var velocity_scale = minf(float(w) / reference_width, 1.0)

	# --- Sharpen: keep TOTAL compounded contrast fixed, not per-step -------
	# La correction agit maintenant sur la saturation autour de la luminance,
	# pas sur chaque canal autour de 0.5. Une correction totale faible conserve
	# les filaments sans pousser les bandes claires vers le blanc pur ni les
	# bandes sombres vers le noir.
	var target_total_sharpen = clampf(float(params.get("gas_giant_target_sharpen", 1.18)), 1.0, 1.5)
	var advection_sharpen = pow(target_total_sharpen, 1.0 / float(advection_iterations))

	# --- Structure physique (CPU, déterministe) ------------------------------
	var built := build_structure(params)
	var vortices: Array = built["vortices"]
	print("  • Rhines : %.1f bandes/hémisphère (P=%.1f h, R=%.0f km, U=%.1f, ×%.2f), %d vortex" % [
		float(built["band_count"]), rotation_h, radius_km, jet_strength, num_bands_param / RHINES_REF_BANDS, vortices.size(),
	])

	var profile_bytes: PackedByteArray = built["profile"]["bytes"]
	var profile_buffer: RID = ctx.rd.storage_buffer_create(profile_bytes.size(), profile_bytes)
	var vortex_bytes: PackedByteArray = built["vortex_bytes"]
	var vortex_buffer: RID = ctx.rd.storage_buffer_create(vortex_bytes.size(), vortex_bytes)
	var structure := {
		"profile_buffer": profile_buffer,
		"vortex_buffer": vortex_buffer,
		"vortex_count": vortices.size(),
		"band_count": built["band_count"],
		"polar_lat_n": built["polar_lat_n"],
		"polar_lat_s": built["polar_lat_s"],
		"palette": built["palette"],
	}

	# === PASSE 1 : CHAMP DE VÉLOCITÉ (calculé une seule fois) ===
	_dispatch_gas_giant_velocity_init(w, h, groups_x, groups_y, seed_val, cylinder_radius,
		jet_strength * velocity_scale, eddy_strength * velocity_scale, structure)

	# === PASSE 2 : INITIALISATION DU COLORANT ===
	_dispatch_gas_giant_dye_init(w, h, groups_x, groups_y, seed_val, cylinder_radius, avg_temperature, structure)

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

	# Champ grossier réutilisable (lot L16) : colorant final et structure CPU.
	last_field = {
		"dye_texture_name": "gas_dye_b" if final_dye_texture == ctx.gpu.textures["gas_dye_b"] else "gas_dye_a",
		"structure": built,
		"seed": seed_val,
		"avg_temperature": avg_temperature,
		"cylinder_radius": cylinder_radius,
		"advection_iterations": advection_iterations,
	}

	# === PASSE 4 : COMPOSITION FINALE ===
	_dispatch_gas_giant_final(w, h, groups_x, groups_y, seed_val, cylinder_radius, avg_temperature, final_dye_texture, structure)

	ctx.gpu.release_rid(vortex_buffer)
	ctx.gpu.release_rid(profile_buffer)
	print("[Orchestrator] ✅ Pipeline gazeuse terminée")


# ============================================================================
# STRUCTURE PHYSIQUE
# ============================================================================

## Rayon utilisé pour l'échelle de Rhines. Par défaut le rayon de la planète
## (les rayons de maquette du générateur n'ont de sens que rapportés à
## RHINES_REF_RADIUS_KM). Le chemin à 1 km² des géantes (PGGasGiantAtmosphere)
## fournit `gas_giant_rhines_radius_km` : le rayon réel ramené à la référence
## de Jupiter, si bien que Jupiter donne 12 bandes par hémisphère.
static func rhines_radius_km(params: Dictionary) -> float:
	return maxf(float(params.get("gas_giant_rhines_radius_km",
		params.get("planet_radius", RHINES_REF_RADIUS_KM))), 1.0)


## Structure physique déterministe d'une géante (nombre de bandes, profil des
## jets, vortex, palette) : fonction pure des paramètres. Une génération
## complète et un détail calculé plus tard pour une tuile obtiennent donc
## exactement la même planète.
static func build_structure(params: Dictionary) -> Dictionary:
	var seed_val := int(params.get("seed", 12345))
	var avg_temperature := float(params.get("avg_temperature", 15.0))
	var num_bands_param := clampf(float(params.get("gas_giant_num_bands", 12)), 6.0, 24.0)
	var jet_strength := maxf(float(params.get("gas_giant_jet_strength", 4.0)), 0.1)
	var rotation_h := maxf(float(params.get("rotation_period_hours", 24.0)), 1.0)
	var radius_km := rhines_radius_km(params)
	var band_count := rhines_band_count(rotation_h, radius_km, jet_strength, num_bands_param)
	var rng := RandomNumberGenerator.new()
	rng.seed = hash([seed_val, "pg_gas_giant_structure"])
	var polar_lat_n := 62.0 + rng.randf_range(-3.0, 3.0)
	var polar_lat_s := 62.0 + rng.randf_range(-3.0, 3.0)
	var profile := build_jet_profile(rng, band_count, polar_lat_n, polar_lat_s)
	var vortices := build_vortices(rng, profile)
	return {
		"band_count": band_count,
		"polar_lat_n": polar_lat_n,
		"polar_lat_s": polar_lat_s,
		"profile": profile,
		"vortices": vortices,
		"vortex_bytes": _encode_vortices(vortices),
		"palette": gas_palette(avg_temperature, seed_val),
	}

## Nombre d'alternances zone/ceinture par hémisphère (équateur → ~65°).
## Rhines : N ∝ R / L_β ∝ sqrt(Ω·R / U), normalisé sur Jupiter (12 bandes à
## 10 h) puis multiplié par gas_giant_num_bands / 12. Au-delà de 16 bandes la
## croissance est adoucie (plafond 26) ; plancher 3.
static func rhines_band_count(rotation_h: float, radius_km: float, jet_strength: float, num_bands_param: float) -> float:
	var omega_ratio := RHINES_REF_PERIOD_H / maxf(rotation_h, 0.1)
	var radius_ratio := maxf(radius_km, 1.0) / RHINES_REF_RADIUS_KM
	var wind_ratio := RHINES_REF_JET / maxf(jet_strength, 0.1)
	var raw := num_bands_param * sqrt(omega_ratio * radius_ratio * wind_ratio)
	if raw > SOFT_MAX_BANDS:
		var span := HARD_MAX_BANDS - SOFT_MAX_BANDS
		raw = SOFT_MAX_BANDS + span * (1.0 - exp(-(raw - SOFT_MAX_BANDS) / span))
	return maxf(raw, MIN_BANDS)


static func _smoothstep(e0: float, e1: float, x: float) -> float:
	var t := clampf((x - e0) / (e1 - e0), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)


## Construit la table du profil zonal (PROFILE_SIZE × vec4 float32) :
##   x = vent zonal u (unités de jet, + = prograde vers l'est)
##   y = zone/ceinture Z dans [-1, 1] (+ = zone claire), amplitude par bande
##       et atténuation polaire incluses
##   z = indice de bande k (0 = zone équatoriale, impair = ceinture)
##   w = facteur d'intensité des tourbillons (ceintures et pôles plus agités)
## Retourne aussi, par hémisphère, les latitudes (degrés, positives) des
## centres de zones et de ceintures et leurs largeurs, pour placer les vortex.
static func build_jet_profile(rng: RandomNumberGenerator, band_count: float, polar_lat_n: float, polar_lat_s: float) -> Dictionary:
	# Phase Ψ(φ) = π·N·ξ(φ)/ξ(65°), dξ/dφ = sqrt(cos φ) (1/L_β) avec une
	# réduction près de l'équateur : la zone équatoriale (Ψ < π/2) est plus
	# large que les autres, comme sur Jupiter et surtout Saturne.
	var half_size := int(90.0 / PROFILE_STEP_DEG) + 1
	var eq_width := clampf(0.9 * BAND_REGION_DEG / band_count, 4.0, 25.0)
	var xi := PackedFloat32Array()
	xi.resize(half_size)
	var acc := 0.0
	for i in range(half_size):
		var phi := float(i) * PROFILE_STEP_DEG
		var weight := sqrt(maxf(cos(deg_to_rad(phi)), 0.0)) * (1.0 - 0.5 * exp(-pow(phi / eq_width, 2.0)))
		if i > 0:
			acc += weight * PROFILE_STEP_DEG
		xi[i] = acc
	var xi_ref := xi[int(BAND_REGION_DEG / PROFILE_STEP_DEG)]

	# Amplitude de contraste par bande : commune aux deux hémisphères (symétrie)
	# avec une petite part propre à chacun.
	var max_band := int(ceil(band_count * 1.6)) + 4
	var band_amp_sym := PackedFloat32Array()
	for k in range(max_band):
		band_amp_sym.append(rng.randf_range(0.55, 1.05) if k > 0 else rng.randf_range(0.75, 1.0))
	# Largeur relative de chaque bande (Jupiter : bandes inégales), commune aux
	# deux hémisphères, distribution log-uniforme centrée sur 1.
	var band_width_sym := PackedFloat32Array()
	for k in range(max_band):
		band_width_sym.append(exp(rng.randf_range(-0.38, 0.38)))

	var bytes := PackedByteArray()
	bytes.resize(PROFILE_SIZE * 16)
	var hemispheres := {}
	for hemisphere in [1, -1]:
		var polar_lat := polar_lat_n if hemisphere > 0 else polar_lat_s
		# Perturbation lente de la phase propre à l'hémisphère (nulle à l'équateur).
		var perturb: Array[float] = []
		for k in range(3):
			perturb.append(rng.randf_range(-0.20, 0.20) / float(k + 1))
		var band_amp_h := PackedFloat32Array()
		var band_width_h := PackedFloat32Array()
		for k in range(max_band):
			band_amp_h.append(clampf(band_amp_sym[k] + rng.randf_range(-0.10, 0.10), 0.3, 1.2))
			band_width_h.append(band_width_sym[k] * exp(rng.randf_range(-0.04, 0.04)))

		# dΨ/dφ = π·N·(dξ/dφ)/ξ(65°) divisé par la largeur relative de la bande
		# courante, plus une perturbation lente nulle à l'équateur.
		var psi_values := PackedFloat32Array()
		psi_values.resize(half_size)
		var psi_acc := 0.0
		for i in range(half_size):
			var phi := float(i) * PROFILE_STEP_DEG
			if i > 0:
				var current_band := clampi(int(floor((psi_acc + PI * 0.5) / PI)), 0, max_band - 1)
				psi_acc += PI * band_count * (xi[i] - xi[i - 1]) / xi_ref / band_width_h[current_band]
			var psi := psi_acc
			for k in range(3):
				psi += perturb[k] * sin(float(k + 1) * PI * phi / 90.0)
			psi_values[i] = psi

		# Latitude du premier jet prograde (bord de la zone équatoriale).
		var first_jet := 90.0
		for i in range(half_size):
			if psi_values[i] >= PI * 0.5:
				first_jet = float(i) * PROFILE_STEP_DEG
				break
		var superrotation_width := maxf(first_jet * 1.3, 3.0)

		for i in range(half_size):
			var phi := float(i) * PROFILE_STEP_DEG
			var psi := psi_values[i]
			var polar_fade := 1.0 - _smoothstep(polar_lat - 8.0, polar_lat + 4.0, phi)
			var band_index := int(floor((psi + PI * 0.5) / PI))
			var amp := band_amp_h[mini(band_index, max_band - 1)]
			var z_raw := tanh(1.8 * cos(psi)) / tanh(1.8)
			var z := z_raw * amp * (0.12 + 0.88 * polar_fade)
			var s := sin(psi)
			var u := (s if s > 0.0 else 0.45 * s) * (0.35 + 0.65 * polar_fade)
			u += 1.3 * exp(-pow(phi / superrotation_width, 2.0))
			var eddy := lerpf(0.9, 0.5 + 0.25 * (1.0 - z_raw), polar_fade)
			var index := int(round((90.0 + hemisphere * phi) / PROFILE_STEP_DEG))
			if hemisphere < 0 and i == 0:
				continue  # l'équateur est écrit par l'hémisphère Nord
			bytes.encode_float(index * 16, u)
			bytes.encode_float(index * 16 + 4, z)
			bytes.encode_float(index * 16 + 8, float(band_index))
			bytes.encode_float(index * 16 + 12, eddy)

		# Centres de zones (Ψ = 2πm) et de ceintures (Ψ = π(2m+1)), m ≥ 1 pour
		# les zones : la zone équatoriale n'accueille pas de grand vortex.
		var zones: Array[Dictionary] = []
		var belts: Array[Dictionary] = []
		var m := 1
		while PI * float(m) < psi_values[half_size - 1]:
			var target := PI * float(m)
			var center := _psi_to_lat(psi_values, target)
			var low_edge := _psi_to_lat(psi_values, target - PI * 0.5)
			var high_edge := _psi_to_lat(psi_values, target + PI * 0.5)
			var entry := {"lat": center, "width": high_edge - low_edge}
			if m % 2 == 0:
				zones.append(entry)
			else:
				belts.append(entry)
			m += 1
		hemispheres[hemisphere] = {"zones": zones, "belts": belts, "polar_lat": polar_lat}

	return {
		"bytes": bytes,
		"hemispheres": hemispheres,
		"band_count": band_count,
	}


static func _psi_to_lat(psi_values: PackedFloat32Array, target: float) -> float:
	for i in range(1, psi_values.size()):
		if psi_values[i] >= target:
			var t := (target - psi_values[i - 1]) / maxf(psi_values[i] - psi_values[i - 1], 1e-6)
			return (float(i - 1) + t) * PROFILE_STEP_DEG
	return 90.0


static func profile_u_at(profile: Dictionary, lat_deg: float) -> float:
	var index := clampi(int(round((90.0 + lat_deg) / PROFILE_STEP_DEG)), 0, PROFILE_SIZE - 1)
	return (profile["bytes"] as PackedByteArray).decode_float(index * 16)


## Vortex longue durée. Chaque entrée : lon, lat (radians), a, b (demi-axes
## gaussiens est-ouest et nord-sud, radians d'arc), strength (vitesse de
## rotation maximale en unités de jet, signée : + = fonction de courant
## maximale = rotation horaire vue de dessus), type, u_c (vent de fond au
## centre, compensé localement pour que le vortex reste en place).
static func build_vortices(rng: RandomNumberGenerator, profile: Dictionary) -> Array[Dictionary]:
	var vortices: Array[Dictionary] = []
	var hemispheres: Dictionary = profile["hemispheres"]

	# 1. Grand anticyclone (Grande Tache Rouge : 22° S, au centre d'une zone).
	var spot_hemisphere := -1 if rng.randf() < 0.65 else 1
	var spot_zone := _pick_band(hemispheres[spot_hemisphere]["zones"], rng.randf_range(18.0, 30.0), 12.0, 45.0)
	if not spot_zone.is_empty():
		# Plus large que sa zone (≈ 12° de latitude sur Jupiter) : il repousse
		# les jets voisins, qui le contournent.
		var b := deg_to_rad(clampf(0.8 * float(spot_zone["width"]), 4.0, 9.0))
		vortices.append(_make_vortex(profile, rng.randf_range(-PI, PI), spot_hemisphere * float(spot_zone["lat"]),
			b * rng.randf_range(1.7, 2.1), b, 1.1, true, VORTEX_GREAT_SPOT))

	# 2. Ovales blancs anticycloniques dans les zones tempérées.
	var oval_count := rng.randi_range(2, 4)
	for i in range(oval_count):
		var hemisphere := spot_hemisphere if rng.randf() < 0.6 else -spot_hemisphere
		var zone := _pick_band(hemispheres[hemisphere]["zones"], rng.randf_range(25.0, 50.0), 15.0, 55.0)
		if zone.is_empty():
			continue
		var b := deg_to_rad(clampf(0.4 * float(zone["width"]), 1.6, 4.0))
		var candidate := _make_vortex(profile, rng.randf_range(-PI, PI), hemisphere * float(zone["lat"]),
			b * rng.randf_range(1.3, 1.6), b, 0.9, true, VORTEX_WHITE_OVAL)
		if not _overlaps(candidate, vortices):
			vortices.append(candidate)

	# 3. Cyclones sombres allongés (« barges ») dans les ceintures tropicales.
	var barge_count := rng.randi_range(1, 3)
	for i in range(barge_count):
		var hemisphere := 1 if rng.randf() < 0.65 else -1
		var belt := _pick_band(hemispheres[hemisphere]["belts"], rng.randf_range(8.0, 25.0), 4.0, 35.0)
		if belt.is_empty():
			continue
		var b := deg_to_rad(maxf(0.28 * float(belt["width"]), 1.0))
		var candidate := _make_vortex(profile, rng.randf_range(-PI, PI), hemisphere * float(belt["lat"]),
			b * rng.randf_range(2.0, 2.8), b, 0.7, false, VORTEX_BARGE)
		if not _overlaps(candidate, vortices):
			vortices.append(candidate)

	# 4. Régime polaire : petits vortex, majoritairement cyclones (Juno).
	for hemisphere in [1, -1]:
		var polar_lat: float = hemispheres[hemisphere]["polar_lat"]
		var count := rng.randi_range(7, 11)
		for i in range(count):
			if vortices.size() >= MAX_VORTICES:
				break
			var lat := rng.randf_range(polar_lat + 1.0, 86.0)
			var b := deg_to_rad(rng.randf_range(1.2, 2.2))
			var cyclone := rng.randf() < 0.75
			var candidate := _make_vortex(profile, rng.randf_range(-PI, PI), hemisphere * lat,
				b * rng.randf_range(1.1, 1.5), b, 0.8, not cyclone, VORTEX_POLAR)
			if not _overlaps(candidate, vortices):
				vortices.append(candidate)
	return vortices


static func _pick_band(bands: Array, target_lat: float, min_lat: float, max_lat: float) -> Dictionary:
	var best := {}
	var best_distance := INF
	for band in bands:
		var lat := float(band["lat"])
		if lat < min_lat or lat > max_lat:
			continue
		var distance := absf(lat - target_lat)
		if distance < best_distance:
			best_distance = distance
			best = band
	return best


static func _make_vortex(profile: Dictionary, lon: float, lat_deg: float, a: float, b: float,
		strength: float, anticyclone: bool, kind: int) -> Dictionary:
	# Fonction de courant ψ = Γ·exp(-r²) : Γ > 0 donne une rotation horaire
	# (vorticité négative). Anticyclone : vorticité opposée à f, donc horaire
	# au Nord (Γ > 0) et antihoraire au Sud (Γ < 0) ; cyclone : l'inverse.
	var hemisphere_sign := 1.0 if lat_deg >= 0.0 else -1.0
	var rotation_sign := hemisphere_sign if anticyclone else -hemisphere_sign
	return {
		"lon": lon,
		"lat": deg_to_rad(lat_deg),
		"a": a,
		"b": b,
		"strength": strength * rotation_sign,
		"anticyclone": anticyclone,
		"type": kind,
		"u_c": profile_u_at(profile, lat_deg),
	}


static func _overlaps(candidate: Dictionary, vortices: Array[Dictionary]) -> bool:
	for other in vortices:
		var dlat := absf(float(candidate["lat"]) - float(other["lat"]))
		var dlon := absf(wrapf(float(candidate["lon"]) - float(other["lon"]), -PI, PI))
		dlon *= cos(0.5 * (float(candidate["lat"]) + float(other["lat"])))
		var reach_lat := 1.6 * (float(candidate["b"]) + float(other["b"]))
		var reach_lon := 1.6 * (float(candidate["a"]) + float(other["a"]))
		if dlat < reach_lat and dlon < reach_lon:
			return true
	return false


## std430 : 2 × vec4 par vortex.
static func _encode_vortices(vortices: Array[Dictionary]) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(maxi(vortices.size(), 1) * 32)
	for i in range(vortices.size()):
		var v: Dictionary = vortices[i]
		var o := i * 32
		bytes.encode_float(o, float(v["lon"]))
		bytes.encode_float(o + 4, float(v["lat"]))
		bytes.encode_float(o + 8, float(v["a"]))
		bytes.encode_float(o + 12, float(v["b"]))
		bytes.encode_float(o + 16, float(v["strength"]))
		bytes.encode_float(o + 20, float(v["type"]))
		bytes.encode_float(o + 24, float(v["u_c"]))
		bytes.encode_float(o + 28, 1.0 if bool(v["anticyclone"]) else -1.0)
	return bytes


## Palette (zone, ceinture, accent des grands vortex, brume polaire) pilotée
## par la température moyenne (°C), avec une nuance tirée de la graine.
## Repères : Jupiter ≈ -110 °C au niveau 1 bar, Saturne ≈ -140 °C,
## Uranus/Neptune ≈ -200 °C (palettes interpolées entre ces repères) ; nuages d'eau vers 0 °C ; au-delà de ~100 °C
## plus de nuages (bleu de diffusion Rayleigh) ; au-delà de ~600 °C absorption
## des alcalins et nuages de silicates (géantes sombres).
static func gas_palette(temperature: float, seed_value: int) -> Array[Color]:
	var rng := RandomNumberGenerator.new()
	rng.seed = hash([seed_value, "pg_gas_giant_palette"])
	var t := temperature + rng.randf_range(-8.0, 8.0)
	var neptune_mix := rng.randf()
	var tint := rng.randf_range(-1.0, 1.0)
	# [zone, ceinture, accent, brume]
	var uranus: Array[Color] = [Color(0.70, 0.87, 0.89), Color(0.63, 0.80, 0.84), Color(0.36, 0.52, 0.62), Color(0.64, 0.78, 0.82)]
	var neptune: Array[Color] = [Color(0.33, 0.50, 0.84), Color(0.28, 0.44, 0.78), Color(0.14, 0.21, 0.50), Color(0.26, 0.37, 0.64)]
	var cold: Array[Color] = _mix_palette(uranus, neptune, neptune_mix)
	var saturn: Array[Color] = [Color(0.90, 0.82, 0.62), Color(0.76, 0.63, 0.43), Color(0.94, 0.90, 0.78), Color(0.56, 0.60, 0.62)]
	var jupiter: Array[Color] = [Color(0.90, 0.86, 0.76), Color(0.62, 0.46, 0.34), Color(0.76, 0.38, 0.22), Color(0.50, 0.47, 0.45)]
	var water: Array[Color] = [Color(0.92, 0.92, 0.89), Color(0.76, 0.76, 0.74), Color(0.66, 0.62, 0.56), Color(0.62, 0.64, 0.66)]
	var azure: Array[Color] = [Color(0.30, 0.45, 0.70), Color(0.20, 0.32, 0.56), Color(0.12, 0.18, 0.36), Color(0.16, 0.22, 0.38)]
	var hot: Array[Color] = [Color(0.36, 0.27, 0.25), Color(0.22, 0.16, 0.16), Color(0.55, 0.22, 0.10), Color(0.14, 0.12, 0.13)]
	# Teinte de Jupiter nuancée par la graine (plus ocre ou plus rouge).
	jupiter[1] = jupiter[1].lerp(Color(0.64, 0.42, 0.28) if tint > 0.0 else Color(0.56, 0.47, 0.39), absf(tint) * 0.6)
	var keys: Array = [
		[-200.0, cold], [-172.0, cold], [-142.0, saturn], [-122.0, jupiter], [-75.0, jupiter],
		[-25.0, water], [70.0, water], [190.0, azure], [420.0, azure], [700.0, hot],
	]
	if t <= float(keys[0][0]):
		return keys[0][1]
	for i in range(1, keys.size()):
		if t <= float(keys[i][0]):
			var t0 := float(keys[i - 1][0])
			var t1 := float(keys[i][0])
			var f := _smoothstep(0.0, 1.0, (t - t0) / (t1 - t0))
			return _mix_palette(keys[i - 1][1], keys[i][1], f)
	return keys[keys.size() - 1][1]


static func _mix_palette(a: Array[Color], b: Array[Color], f: float) -> Array[Color]:
	var result: Array[Color] = []
	for i in range(a.size()):
		result.append(a[i].lerp(b[i], f))
	return result


static func _encode_color(bytes: PackedByteArray, offset: int, color: Color) -> void:
	bytes.encode_float(offset, color.r)
	bytes.encode_float(offset + 4, color.g)
	bytes.encode_float(offset + 8, color.b)
	bytes.encode_float(offset + 12, 1.0)


static func _storage_uniform(binding: int, buffer: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = binding
	uniform.add_id(buffer)
	return uniform


## Jeu de paramètres (set 1) : uniforme binding 0, profil binding 1, vortex
## binding 2. Retourne [param_set, param_buffer].
func _create_param_set(shader_name: String, buffer_bytes: PackedByteArray, structure: Dictionary) -> Array[RID]:
	var param_buffer = ctx.rd.uniform_buffer_create(buffer_bytes.size(), buffer_bytes)
	var param_uniform = RDUniform.new()
	param_uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	param_uniform.binding = 0
	param_uniform.add_id(param_buffer)
	var uniforms: Array[RDUniform] = [
		param_uniform,
		_storage_uniform(1, structure["profile_buffer"]),
		_storage_uniform(2, structure["vortex_buffer"]),
	]
	var param_set = ctx.rd.uniform_set_create(uniforms, ctx.gpu.shaders[shader_name], 1)
	return [param_set, param_buffer]


func _dispatch_gas_giant_velocity_init(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, jet_strength: float, eddy_strength: float, structure: Dictionary) -> void:
	if not ctx.gpu.shaders.has("gas_giant_velocity_init") or not ctx.gpu.shaders["gas_giant_velocity_init"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_velocity_init shader non disponible")
		return

	var tex_uniforms: Array[RDUniform] = [
		ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["gas_velocity"]),
	]
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_velocity_init"], 0)

	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(48)
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_u32(12, int(structure["vortex_count"]))
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_float(20, jet_strength)
	buffer_bytes.encode_float(24, eddy_strength)
	buffer_bytes.encode_float(28, float(structure["band_count"]))
	buffer_bytes.encode_float(32, float(structure["polar_lat_n"]))
	buffer_bytes.encode_float(36, float(structure["polar_lat_s"]))
	buffer_bytes.encode_float(40, 0.0)
	buffer_bytes.encode_float(44, 0.0)
	var param := _create_param_set("gas_giant_velocity_init", buffer_bytes, structure)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_velocity_init"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param[0], 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param[0])
	ctx.gpu.release_rid(param[1])
	ctx.gpu.release_rid(tex_set)


func _palette_params(w: int, h: int, seed_val: int, cylinder_radius: float, avg_temperature: float, structure: Dictionary) -> PackedByteArray:
	var buffer_bytes = PackedByteArray()
	buffer_bytes.resize(112)
	buffer_bytes.encode_u32(0, seed_val)
	buffer_bytes.encode_u32(4, w)
	buffer_bytes.encode_u32(8, h)
	buffer_bytes.encode_u32(12, int(structure["vortex_count"]))
	buffer_bytes.encode_float(16, cylinder_radius)
	buffer_bytes.encode_float(20, avg_temperature)
	buffer_bytes.encode_float(24, float(structure["band_count"]))
	buffer_bytes.encode_float(28, 0.0)
	buffer_bytes.encode_float(32, float(structure["polar_lat_n"]))
	buffer_bytes.encode_float(36, float(structure["polar_lat_s"]))
	buffer_bytes.encode_float(40, 0.0)
	buffer_bytes.encode_float(44, 0.0)
	var palette: Array = structure["palette"]
	for i in range(4):
		_encode_color(buffer_bytes, 48 + i * 16, palette[i])
	return buffer_bytes


func _dispatch_gas_giant_dye_init(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, avg_temperature: float, structure: Dictionary) -> void:
	if not ctx.gpu.shaders.has("gas_giant_dye_init") or not ctx.gpu.shaders["gas_giant_dye_init"].is_valid():
		push_warning("[Orchestrator] ⚠️ gas_giant_dye_init shader non disponible")
		return

	var tex_uniforms: Array[RDUniform] = [
		ctx.gpu.create_texture_uniform(0, ctx.gpu.textures["gas_dye_a"]),
	]
	var tex_set = ctx.rd.uniform_set_create(tex_uniforms, ctx.gpu.shaders["gas_giant_dye_init"], 0)
	var param := _create_param_set("gas_giant_dye_init",
		_palette_params(w, h, seed_val, cylinder_radius, avg_temperature, structure), structure)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_dye_init"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param[0], 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param[0])
	ctx.gpu.release_rid(param[1])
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


func _dispatch_gas_giant_final(w: int, h: int, groups_x: int, groups_y: int, seed_val: int, cylinder_radius: float, avg_temperature: float, dye_texture: RID, structure: Dictionary) -> void:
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
	var param := _create_param_set("gas_giant_final",
		_palette_params(w, h, seed_val, cylinder_radius, avg_temperature, structure), structure)

	var compute_list = ctx.rd.compute_list_begin()
	ctx.rd.compute_list_bind_compute_pipeline(compute_list, ctx.gpu.pipelines["gas_giant_final"])
	ctx.rd.compute_list_bind_uniform_set(compute_list, tex_set, 0)
	ctx.rd.compute_list_bind_uniform_set(compute_list, param[0], 1)
	ctx.rd.compute_list_dispatch(compute_list, groups_x, groups_y, 1)
	ctx.rd.compute_list_end()

	ctx.gpu.submit_gpu_work()

	ctx.gpu.release_rid(param[0])
	ctx.gpu.release_rid(param[1])
	ctx.gpu.release_rid(tex_set)
