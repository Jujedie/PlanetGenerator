class_name PGClimateModel
extends RefCounted

## Modèle climatique zonal du lot L10 (CPU, quelques millisecondes).
##
## 1. Insolation journalière moyenne par latitude (orbite circulaire), intégrée
##    sur l'année : moyenne annuelle et premier harmonique (cycle saisonnier).
## 2. Bilan d'énergie 1D diffusif de North (1975) en x = sin(latitude) :
##        Q s(x) (1 - a(T)) = A + B T - d/dx[ D(x) (1 - x²) dT/dx ]
##    avec rétroaction glace-albédo. Les bandes sont uniformes en sin(latitude),
##    donc d'aire égale, comme les lignes de la grille de Lambert.
## 3. La constante A (rayonnement sortant à 0 °C) est recalée pour que la
##    moyenne surfacique égale la température moyenne demandée : le paramètre
##    `avg_temperature` reste la référence, le flux stellaire, l'effet de serre,
##    l'obliquité et la rotation agissent sur la répartition (gradient
##    équateur-pôles, saisons, extension des glaces).
##
## Toutes les grandeurs sont en unités SI (W/m², °C, J/m²/K).

## Forçage radiatif par doublement de l'effet de serre (W/m²) : le rayonnement
## sortant à 0 °C vaut A_terre - GREENHOUSE_FORCING_PER_DOUBLING * log2(g).
## La pente B inclut déjà la rétroaction de la vapeur d'eau. 3,7 W/m² est le
## forçage d'un doublement du CO2 ; un facteur 2 de l'effet de serre total
## correspond à bien davantage (~150 W/m² d'effet de serre terrestre), d'où
## une valeur intermédiaire qui donne ~+12 °C pour g = 2.
const GREENHOUSE_FORCING_PER_DOUBLING := 25.0
## Température moyenne terrestre servant à caler A_terre (°C).
const EARTH_MEAN_C := 15.0

## Constante solaire terrestre (W/m²).
const SOLAR_CONSTANT := 1361.0
## Pente du rayonnement sortant (W/m²/°C), North et al. (1981).
const OLR_SLOPE_B := 2.09
## Diffusion méridienne terrestre (W/m²/°C). Calibrée avec DIFFUSION_POLAR_TAPER
## pour retrouver le profil zonal annuel terrestre : ~27 °C à l'équateur,
## ~-25 °C au pôle (atmosphère réelle : transport très efficace dans les
## tropiques, faible sous l'inversion polaire).
const DIFFUSION_EARTH := 1.0
## D(x) = D0 (1 - k x²) : le transport par les tourbillons diminue vers les pôles.
const DIFFUSION_POLAR_TAPER := 0.85
## Albédo sans glace (nuages compris), dépendant de la latitude via P2(x).
const ALBEDO_FREE := 0.30
const ALBEDO_FREE_P2 := 0.09
## Albédo de la glace et de la neige.
const ALBEDO_ICE := 0.62
## Température annuelle de la ligne de glace (°C) et largeur de la transition.
const ICE_LINE_C := -5.0
const ICE_TRANSITION_C := 3.0
## Pulsation annuelle (rad/s), année terrestre.
const YEAR_OMEGA := TAU / (365.25 * 86400.0)
## Capacités thermiques effectives (J/m²/K) : couche de mélange océanique de
## 50 m ; sol continental couplé à la basse atmosphère (donne ~30 °C de
## demi-amplitude au cœur d'un continent à 60° de latitude).
const HEAT_CAPACITY_OCEAN := 2.0e8
const HEAT_CAPACITY_LAND := 2.3e7
## Largeur de la cellule de Hadley terrestre (degrés) et période de référence.
const HADLEY_EDGE_EARTH_DEG := 30.0
const EARTH_ROTATION_HOURS := 24.0

const DEFAULT_BANDS := 180


## Paramètres physiques lus dans le dictionnaire de génération, bornés.
static func physical_parameters(params: Dictionary) -> Dictionary:
	return {
		"obliquity_deg": clampf(float(params.get("obliquity_deg", 23.44)), 0.0, 90.0),
		"rotation_period_hours": clampf(float(params.get("rotation_period_hours", 24.0)), 1.0, 10000.0),
		"stellar_flux": clampf(float(params.get("stellar_flux", 1.0)), 0.05, 20.0),
		"greenhouse_factor": clampf(float(params.get("greenhouse_factor", 1.0)), 0.05, 100.0),
		"physical_mean_temperature": bool(params.get("physical_mean_temperature", false)),
	}


## Latitude (degrés, signe nord) du centre de la bande `i` sur `n`, bande 0 au
## pôle Sud (x = sin(latitude) croissant).
static func band_latitude_deg(i: int, n: int) -> float:
	var x := -1.0 + (float(i) + 0.5) * 2.0 / float(n)
	return rad_to_deg(asin(clampf(x, -1.0, 1.0)))


## Insolation journalière moyenne (W/m²) au sommet de l'atmosphère pour une
## latitude et une déclinaison données.
static func daily_insolation(lat_rad: float, declination_rad: float, solar_flux: float) -> float:
	var c := clampf(-tan(lat_rad) * tan(declination_rad), -1.0, 1.0)
	var h0 := acos(c)
	return solar_flux / PI * (
		h0 * sin(lat_rad) * sin(declination_rad)
		+ cos(lat_rad) * cos(declination_rad) * sin(h0)
	)


## Moyenne annuelle et premier harmonique saisonnier de l'insolation par bande.
## `seasonal` est la demi-amplitude signée : positive quand le maximum tombe au
## solstice de juin (été boréal).
static func insolation_profiles(n: int, obliquity_deg: float, stellar_flux: float,
		steps: int = 96) -> Dictionary:
	var annual := PackedFloat32Array()
	var seasonal := PackedFloat32Array()
	annual.resize(n)
	seasonal.resize(n)
	var eps := deg_to_rad(obliquity_deg)
	var flux := SOLAR_CONSTANT * stellar_flux
	for i in range(n):
		var lat := deg_to_rad(band_latitude_deg(i, n))
		var total := 0.0
		var first := 0.0
		for k in range(steps):
			var lam := (float(k) + 0.5) / float(steps) * TAU
			var dec := asin(sin(eps) * sin(lam))
			var q := daily_insolation(lat, dec, flux)
			total += q
			first += q * sin(lam)
		annual[i] = total / float(steps)
		seasonal[i] = 2.0 * first / float(steps)
	return {"annual": annual, "seasonal": seasonal}


## Coefficient de diffusion méridienne effectif (W/m²/°C). Williams et Kasting
## (1997) : D ∝ (p/p0)(Ω0/Ω)². L'effet de serre est traité comme une
## atmosphère plus épaisse (transport proportionnel), la rotation lente élargit
## les cellules et homogénéise les températures. Borné pour rester réaliste.
static func diffusion_coefficient(physical: Dictionary) -> float:
	var rot_ratio := float(physical["rotation_period_hours"]) / EARTH_ROTATION_HOURS
	var d := DIFFUSION_EARTH * float(physical["greenhouse_factor"]) * rot_ratio * rot_ratio
	return clampf(d, DIFFUSION_EARTH * 0.05, DIFFUSION_EARTH * 200.0)


## Latitude (degrés) du bord de la cellule de Hadley. Held et Hou (1980) donnent
## une largeur en 1/Ω ; les simulations de circulation générale montrent une
## dépendance plus faible : on retient (P / 24 h)^0.5, bornée à 8-90°.
static func hadley_edge_deg(physical: Dictionary) -> float:
	var rot_ratio := float(physical["rotation_period_hours"]) / EARTH_ROTATION_HOURS
	return clampf(HADLEY_EDGE_EARTH_DEG * sqrt(rot_ratio), 8.0, 90.0)


## Bord polaire de la cellule de Ferrel (degrés) : à mi-chemin entre le bord
## de Hadley et le pôle (60° sur Terre). Égal à 90° si Hadley couvre tout.
static func ferrel_edge_deg(hadley_deg: float) -> float:
	if hadley_deg >= 75.0:
		return 90.0
	return hadley_deg + (90.0 - hadley_deg) * 0.5


static func _albedo(x: float, temperature_c: float) -> float:
	var p2 := (3.0 * x * x - 1.0) * 0.5
	var free := ALBEDO_FREE + ALBEDO_FREE_P2 * p2
	var ice_weight := 0.5 * (1.0 - tanh((temperature_c - ICE_LINE_C) / ICE_TRANSITION_C))
	return lerpf(free, ALBEDO_ICE, ice_weight)


## Résout le bilan d'énergie annuel. Retourne, par bande (pôle Sud -> pôle Nord) :
## - temperature : température annuelle au niveau de la mer (°C) ;
## - absorbed_seasonal : demi-amplitude signée du forçage solaire absorbé (W/m²) ;
## - albedo ; et les scalaires olr_a, diffusion, hadley_edge_deg, ferrel_edge_deg.
##
## En mode physique (`physical_mean_temperature`), la moyenne n'est plus
## imposée : A découle de l'effet de serre (calé sur la Terre) et la
## température moyenne résulte du flux stellaire, de l'effet de serre et de
## la rétroaction glace-albédo. `target_mean_c` sert alors de décalage
## d'altitude uniquement (voir `mean_offset_c`).
static func solve(params: Dictionary, target_mean_c: float, n: int = DEFAULT_BANDS,
		mean_offset_c: float = 0.0) -> Dictionary:
	var physical := physical_parameters(params)
	var fixed_olr := bool(physical["physical_mean_temperature"])
	var fixed_olr_a := 0.0
	if fixed_olr:
		fixed_olr_a = earth_olr_a(n) - GREENHOUSE_FORCING_PER_DOUBLING * log(float(physical["greenhouse_factor"])) / log(2.0)
		# Le décalage d'altitude (refroidissement moyen des reliefs) est retiré
		# du profil au niveau de la mer pour que la moyenne de surface reste
		# celle du bilan radiatif.
		fixed_olr_a += OLR_SLOPE_B * mean_offset_c
	var insolation := insolation_profiles(n, physical["obliquity_deg"], physical["stellar_flux"])
	var annual: PackedFloat32Array = insolation["annual"]
	var seasonal: PackedFloat32Array = insolation["seasonal"]
	var d0 := diffusion_coefficient(physical)
	var b := OLR_SLOPE_B
	var dx := 2.0 / float(n)

	# Conductances aux interfaces entre bandes (n - 1 interfaces internes ; le
	# flux est nul aux pôles car 1 - x² = 0).
	var conductance := PackedFloat64Array()
	conductance.resize(n + 1)
	for e in range(n + 1):
		var xe := -1.0 + float(e) * dx
		var taper := maxf(1.0 - DIFFUSION_POLAR_TAPER * xe * xe, 0.0)
		conductance[e] = d0 * (1.0 - xe * xe) * taper / (dx * dx)

	var temperature := PackedFloat64Array()
	temperature.resize(n)
	temperature.fill(target_mean_c if not fixed_olr else EARTH_MEAN_C)
	var albedo := PackedFloat64Array()
	albedo.resize(n)
	var olr_a := 0.0
	var rhs := PackedFloat64Array()
	rhs.resize(n)
	var diag := PackedFloat64Array()
	diag.resize(n)
	var c_prime := PackedFloat64Array()
	c_prime.resize(n)
	var d_prime := PackedFloat64Array()
	d_prime.resize(n)

	for iteration in range(300):
		var absorbed_mean := 0.0
		for i in range(n):
			var x := -1.0 + (float(i) + 0.5) * dx
			albedo[i] = _albedo(x, temperature[i])
			absorbed_mean += annual[i] * (1.0 - albedo[i])
		absorbed_mean /= float(n)
		# Moyenne surfacique imposée : la diffusion conserve la moyenne, donc
		# A = <Q s (1 - a)> - B * T_cible.
		olr_a = fixed_olr_a if fixed_olr else absorbed_mean - b * target_mean_c
		for i in range(n):
			rhs[i] = annual[i] * (1.0 - albedo[i]) - olr_a
			diag[i] = b + conductance[i] + conductance[i + 1]
		# Algorithme de Thomas (système tridiagonal symétrique).
		c_prime[0] = -conductance[1] / diag[0]
		d_prime[0] = rhs[0] / diag[0]
		for i in range(1, n):
			var lower := -conductance[i]
			var denom := diag[i] - lower * c_prime[i - 1]
			c_prime[i] = (-conductance[i + 1] / denom) if i < n - 1 else 0.0
			d_prime[i] = (rhs[i] - lower * d_prime[i - 1]) / denom
		var max_change := 0.0
		var next := d_prime[n - 1]
		var solved := PackedFloat64Array()
		solved.resize(n)
		solved[n - 1] = next
		for i in range(n - 2, -1, -1):
			solved[i] = d_prime[i] - c_prime[i] * solved[i + 1]
		for i in range(n):
			var relaxed := 0.5 * temperature[i] + 0.5 * solved[i]
			max_change = maxf(max_change, absf(relaxed - temperature[i]))
			temperature[i] = relaxed
		if max_change < 1.0e-4:
			break

	var out_temperature := PackedFloat32Array()
	var out_seasonal := PackedFloat32Array()
	var out_albedo := PackedFloat32Array()
	out_temperature.resize(n)
	out_seasonal.resize(n)
	out_albedo.resize(n)
	for i in range(n):
		out_temperature[i] = float(temperature[i])
		out_albedo[i] = float(albedo[i])
		# Le forçage saisonnier est absorbé avec l'albédo de la saison chaude,
		# approximé par l'albédo annuel sans le plein effet de la glace.
		var x := -1.0 + (float(i) + 0.5) * dx
		var summer_albedo := lerpf(_albedo(x, 30.0), float(albedo[i]), 0.5)
		out_seasonal[i] = seasonal[i] * (1.0 - summer_albedo)
	var hadley := hadley_edge_deg(physical)
	var mean_c := 0.0
	for t in out_temperature:
		mean_c += t
	mean_c /= float(n)
	return {
		"mean_c": mean_c,
		"bands": n,
		"temperature": out_temperature,
		"absorbed_seasonal": out_seasonal,
		"albedo": out_albedo,
		"olr_a": olr_a,
		"olr_b": b,
		"diffusion": d0,
		"hadley_edge_deg": hadley,
		"ferrel_edge_deg": ferrel_edge_deg(hadley),
		"physical": physical,
	}


static var _earth_olr_a_cache := {}


## A (W/m²) qui donne la Terre actuelle (15 °C, flux 1, obliquité 23,44°,
## rotation 24 h, effet de serre 1).
static func earth_olr_a(n: int = DEFAULT_BANDS) -> float:
	if _earth_olr_a_cache.has(n):
		return float(_earth_olr_a_cache[n])
	var earth := solve({}, EARTH_MEAN_C, n)
	_earth_olr_a_cache[n] = float(earth["olr_a"])
	return float(earth["olr_a"])


## Demi-amplitude du cycle annuel de température (°C) d'une surface de
## capacité thermique `heat_capacity`, forcée par `absorbed_half_amplitude`
## (réponse linéaire d'une couche à un forçage sinusoïdal).
static func seasonal_half_amplitude(absorbed_half_amplitude: float, heat_capacity: float) -> float:
	var wc := YEAR_OMEGA * heat_capacity
	return absf(absorbed_half_amplitude) / sqrt(OLR_SLOPE_B * OLR_SLOPE_B + wc * wc)


## Moyenne surfacique d'un profil par bandes (bandes d'aire égale).
static func area_mean(values: PackedFloat32Array) -> float:
	if values.is_empty():
		return 0.0
	var total := 0.0
	for v in values:
		total += v
	return total / float(values.size())


## Sérialise le profil pour le SSBO des shaders : en-tête de 16 octets
## (uint bands, float olr_b, float hadley_deg, float ferrel_deg), puis par
## bande un vec4 (température, forçage saisonnier signé, albédo, 0).
static func to_gpu_buffer(solution: Dictionary) -> PackedByteArray:
	var n := int(solution["bands"])
	var bytes := PackedByteArray()
	bytes.resize(16 + n * 16)
	bytes.encode_u32(0, n)
	bytes.encode_float(4, float(solution["olr_b"]))
	bytes.encode_float(8, float(solution["hadley_edge_deg"]))
	bytes.encode_float(12, float(solution["ferrel_edge_deg"]))
	var temperature: PackedFloat32Array = solution["temperature"]
	var seasonal: PackedFloat32Array = solution["absorbed_seasonal"]
	var albedo: PackedFloat32Array = solution["albedo"]
	for i in range(n):
		var offset := 16 + i * 16
		bytes.encode_float(offset, temperature[i])
		bytes.encode_float(offset + 4, seasonal[i])
		bytes.encode_float(offset + 8, albedo[i])
		bytes.encode_float(offset + 12, 0.0)
	return bytes
