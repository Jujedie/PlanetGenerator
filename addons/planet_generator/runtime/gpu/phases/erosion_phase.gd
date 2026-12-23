extends RefCounted
## Phase « ÉROSION FLUVIALE » (lot L11) : FastScape implicite et diffusion de
## versant sur l'altitude de la texture geo, entre les cratères et le climat.
##
## Les petits creux restants sont ensuite comblés (PGDrainageBasins).
##
## Le climat est calculé ensuite sur le relief érodé, ce qui garde température,
## lacs et biomes cohérents avec les vallées. L'érosion utilise donc une pluie
## uniforme : l'aire drainée tient lieu de débit.
##
## Les grandeurs sont physiques (mètres, m², années) : la taille des cellules
## vient de PGPlanetGridContract pour le rayon demandé, ce qui donne le même
## modèle sur la grille grossière du pipeline tuilé (lot L8) et sur la grille
## 1 km². Le calcul passe par PGFluvialErosion, natif quand l'extension est
## chargée.

## Nombre de pas de temps implicites. Le schéma est inconditionnellement
## stable ; 12 pas suffisent à faire converger les profils (écart < 1 % avec 48).
const TIME_STEPS := 12
## Exposant de l'aire dans la loi de puissance (m avec n = 1 : concavité
## m/n ≈ 0,45, valeur médiane mesurée sur les rivières terrestres).
const AREA_EXPONENT := 0.45
## Contraste d'érodabilité entre roche tendre (dureté 0) et dure (dureté 1) :
## K varie de 1,5 K à 0,5 K selon le canal G de la texture geo.
const BEDROCK_CONTRAST := 0.5
## Part de la matière érodée qui se dépose dans les bassins fermés du trajet.
const SEDIMENT_DELIVERY := 0.2
## Types de planète sans écoulement de surface.
const DRY_TYPES := [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE, PGPlanetData.TYPE_GAZEUZE]

var ctx: PGGPUOrchestrator
## Relief érodé déjà connu du CPU : évite de relire `geo` pour combler les creux.
var _eroded_geo := PackedByteArray()


func _init(context: PGGPUOrchestrator) -> void:
	ctx = context


func run(params: Dictionary, w: int, h: int) -> void:
	ctx.last_erosion_stats = {}
	var atmosphere_type := int(params.get("planet_type", 0))
	if atmosphere_type in DRY_TYPES:
		print("[Orchestrator] ⏭️ Érosion fluviale ignorée (pas d'écoulement de surface)")
		return
	_fill_small_hollows(params, w, h, _erode(params, w, h))


## Renvoie la texture geo d'avant l'érosion, vide si rien n'a été érodé.
func _erode(params: Dictionary, w: int, h: int) -> PackedByteArray:
	var config := build_config(params, w, h)
	if float(config["erodibility"]) <= 0.0 and float(config["hillslope_diffusivity"]) <= 0.0:
		print("[Orchestrator] ⏭️ Érosion fluviale désactivée")
		return PackedByteArray()

	print("[Orchestrator] 🏞️ Érosion fluviale (FastScape, %d pas, %.2f Myr, natif=%s)" % [
		TIME_STEPS, float(config["duration_yr"]) / 1.0e6, PGNative.hydrology() != null
	])
	var started := Time.get_ticks_usec()
	var geo_data := ctx.gpu.readback_texture_raw("geo")
	var geometry := row_geometry(params, w, h)
	var result := PGFluvialErosion.erode_geo(
		geo_data, w, h, geometry["row_dx_m"], geometry["row_dy_m"], config
	)
	if result.is_empty():
		push_error("[Orchestrator] Érosion fluviale en échec, relief conservé")
		return PackedByteArray()
	_eroded_geo = result["geo_data"]
	ctx.rd.texture_update(ctx.gpu.textures["geo"], 0, _eroded_geo)
	var stats: Dictionary = Dictionary(result["stats"]).duplicate()
	stats["phase_wall_ms"] = float(Time.get_ticks_usec() - started) / 1000.0
	stats["native"] = PGNative.hydrology() != null
	ctx.last_erosion_stats = stats
	print(
		"    Altitude moyenne des terres : ", snappedf(float(stats.get("mean_land_height_before_m", 0.0)), 0.1),
		" -> ", snappedf(float(stats.get("mean_land_height_after_m", 0.0)), 0.1), " m",
		" | incision max ", snappedf(float(stats.get("max_incision_m", 0.0)), 0.1), " m",
		" | ", snappedf(float(stats["phase_wall_ms"]), 0.1), " ms",
	)
	return geo_data


## Comble les creux trop petits pour un lac (sédiments). Fait ici, avant le
## climat, pour que toutes les cartes lisent le même relief et qu'aucune rivière
## n'ait à remonter pour sortir d'un creux.
func _fill_small_hollows(params: Dictionary, w: int, h: int, source_geo: PackedByteArray) -> void:
	var started := Time.get_ticks_usec()
	var limits := PGHydrologySolver.lake_limits(params, w, h)
	var geo_data := _eroded_geo if not _eroded_geo.is_empty() else ctx.gpu.readback_texture_raw("geo")
	var result := PGDrainageBasins.condition_relief(
		geo_data, source_geo, w, h, float(params.get("sea_level", 0.0)),
		float(limits["min_depth_m"]), int(limits["min_cells"]),
		PGHydrologySolver.polar_outlet_rows(h, maxf(float(params.get("planet_radius", 150.0)), 1.0)),
		SEDIMENT_DELIVERY
	)
	if result.is_empty():
		push_error("[Orchestrator] Comblement des creux en échec, relief conservé")
		return
	ctx.rd.texture_update(ctx.gpu.textures["geo"], 0, result["geo_data"])
	ctx.store_conditioned_geo(result["geo_data"])
	var stats: Dictionary = result["stats"]
	ctx.last_erosion_stats["hollows"] = stats
	ctx.last_erosion_stats["hollows_wall_ms"] = float(Time.get_ticks_usec() - started) / 1000.0
	print(
		"    Creux comblés : ", stats["raised_cells"], " cellules, ", snappedf(float(stats["max_raise_m"]), 0.1),
		" m au plus | bassins gardés : ", stats["basins_kept"], ", ensablés : ", stats["basins_silted"],
		" | ", snappedf(float(ctx.last_erosion_stats["hollows_wall_ms"]), 0.1), " ms",
	)


## Paramètres physiques du modèle à partir des curseurs du schéma.
static func build_config(params: Dictionary, w: int, h: int) -> Dictionary:
	var radius_km := maxf(float(params.get("planet_radius", 150.0)), 1.0)
	var cell_area_km2 := PGHydrologySolver.cell_area_km2(params, w, h)
	return {
		"sea_level": float(params.get("sea_level", 0.0)),
		"cell_area_m2": cell_area_km2 * 1.0e6,
		# Curseur en 10⁻⁶ /an (valeurs terrestres pour m = 0,45 : 1 à 10).
		"erodibility": maxf(float(params.get("fluvial_erodibility", 3.0)), 0.0) * 1.0e-6,
		"area_exponent": AREA_EXPONENT,
		"duration_yr": maxf(float(params.get("erosion_duration", 1.0)), 0.0) * 1.0e6,
		"time_steps": TIME_STEPS,
		"hillslope_diffusivity": maxf(float(params.get("hillslope_diffusion", 0.2)), 0.0),
		"bedrock_contrast": BEDROCK_CONTRAST,
		"polar_rows": PGHydrologySolver.polar_outlet_rows(h, radius_km),
	}


## Taille est-ouest et nord-sud des cellules de chaque ligne, en mètres.
static func row_geometry(params: Dictionary, w: int, h: int) -> Dictionary:
	var radius_km := maxf(float(params.get("planet_radius", 150.0)), 1.0)
	# Même formule que PGPlanetGridContract.cell_size_km(), en double : la
	# version Vector2 du contrat arrondit en float32.
	var row_dx := PackedFloat64Array()
	var row_dy := PackedFloat64Array()
	row_dx.resize(h)
	row_dy.resize(h)
	for y in range(h):
		var sin_latitude := clampf(1.0 - 2.0 * ((float(y) + 0.5) / float(h)), -1.0, 1.0)
		var cos_latitude := maxf(sqrt(maxf(1.0 - sin_latitude * sin_latitude, 0.0)), 1e-4)
		row_dx[y] = TAU * radius_km * cos_latitude / float(w) * 1000.0
		row_dy[y] = 2.0 * radius_km / (float(h) * cos_latitude) * 1000.0
	return {"row_dx_m": row_dx, "row_dy_m": row_dy}
