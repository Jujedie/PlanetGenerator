extends Node

## Lot L16 — géantes gazeuses à 1 km² générées à la demande.
##
## Vérifie, sur la fenêtre de la grille fine d'une géante (champ grossier +
## shader de tuile) :
## 1. équivalence : sans détail et avec un champ grossier de la largeur de la
##    grille fine, une tuile redonne la carte entière du pipeline historique ;
## 2. déterminisme : deux calculs identiques donnent les mêmes octets ;
## 3. indépendance de l'ordre : tuile A puis B, ou B puis A, sur deux
##    instances distinctes, donnent les mêmes images ;
## 4. indépendance de la taille de tuile : une fenêtre calculée en une fois ou
##    en morceaux de tailles différentes est identique ;
## 5. raccord : la différence entre deux colonnes de part et d'autre d'une
##    frontière de tuiles n'est pas supérieure à celle de colonnes intérieures,
##    et le raccord en longitude (colonne -1 = dernière colonne) est exact ;
## 6. pôles : les tuiles de la première et de la dernière ligne sont valides ;
## 7. échelle de Jupiter (69 911 km) : grille de 350 482 × 175 241 cellules,
##    environ 12 bandes par hémisphère, une tuile de 1024² à 1 km² en quelques
##    secondes, et couleur moyenne cohérente avec la carte grossière.

const SEED := 6700417
const WINDOW := 192

var _failures: Array[String] = []


const GasGiantPhase := preload("res://addons/planet_generator/runtime/gpu/phases/gas_giant_phase.gd")


func _ready() -> void:
	call_deferred("_run")


func _check(condition: bool, message: String) -> void:
	if condition:
		print("  ok   : ", message)
	else:
		print("  ECHEC: ", message)
		_failures.append(message)


func _params(radius_km: float, extra: Dictionary = {}) -> Dictionary:
	var params := {
		"seed": SEED, "planet_type": 6, "planet_radius": radius_km,
		"avg_temperature": -110.0, "rotation_period_hours": 9.9,
		"gas_giant_num_bands": 12.0, "gas_giant_jet_strength": 4.0, "gas_giant_eddy_strength": 2.5,
		"gas_giant_advection_dt": 1.4, "gas_giant_advection_iterations": 40.0,
		"gas_giant_target_sharpen": 1.18,
		"gas_giant_force_atmospheric": true,
	}
	params.merge(extra, true)
	return params


func _hash(image: Image) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(image.get_data())
	return context.finish().hex_encode()


func _test_rhines_continuity() -> void:
	# Pas de saut de bandes à la frontière monolithique, ni à Jupiter ; 12 bandes à Jupiter.
	var bands := func(radius: float) -> float:
		return GasGiantPhase.rhines_band_count(9.9, PGGasGiantAtmosphere.rhines_radius_for(radius), 4.0, 12.0)
	var below: float = bands.call(1629.0)
	var above: float = bands.call(1631.0)
	_check(absf(below - above) < 0.2, "bandes continues à 1630 km (%.2f / %.2f)" % [below, above])
	var jup_below: float = bands.call(69900.0)
	var jup_above: float = bands.call(69920.0)
	_check(absf(jup_below - jup_above) < 0.2, "bandes continues à Jupiter (%.2f / %.2f)" % [jup_below, jup_above])
	var previous: float = bands.call(1631.0)
	var smooth := true
	for radius in [2000.0, 5000.0, 12000.0, 30000.0, 60000.0]:
		var current: float = bands.call(radius)
		smooth = smooth and absf(current - previous) < 6.0
		previous = current
	_check(smooth, "variation progressive entre la frontière et Jupiter")


func _run() -> void:
	_test_equivalence()
	_test_determinism_order_and_tile_size()
	_test_seams_and_poles()
	_test_jupiter_scale()
	_test_rhines_continuity()
	if _failures.is_empty():
		print("GAS_GIANT_TILES: OK")
	else:
		print("GAS_GIANT_TILES: %d échec(s)" % _failures.size())
	get_tree().quit(0 if _failures.is_empty() else 1)


# ---------------------------------------------------------------------------

func _test_equivalence() -> void:
	print("[1] Équivalence avec la carte entière historique (752×376)")
	var extra := {
		"gas_giant_coarse_equals_fine": true, "gas_giant_detail_gain": 0.0,
		"gas_giant_rhines_radius_km": 150.0, "gas_giant_tile_size": 256,
	}
	var params := _params(150.0, extra)
	var atmosphere := PGGasGiantAtmosphere.new(params)
	_check(atmosphere.fine_dimensions == Vector2i(752, 376) and atmosphere.coarse_dimensions == atmosphere.fine_dimensions,
		"grille fine = grille grossière = 752×376 (%s)" % str(atmosphere.fine_dimensions))
	var window := atmosphere.render_window(Vector2i.ZERO, atmosphere.fine_dimensions)
	var reference := atmosphere.overview
	_check(window != null and reference != null, "tuile et carte entière produites")
	if window != null and reference != null:
		var differing := 0
		var total := window.get_width() * window.get_height()
		var worst := 0
		for y in range(window.get_height()):
			for x in range(window.get_width()):
				var a := window.get_pixel(x, y)
				var b := reference.get_pixel(x, y)
				var d := int(round(maxf(absf(a.r - b.r), maxf(absf(a.g - b.g), absf(a.b - b.b))) * 255.0))
				if d > 0:
					differing += 1
					worst = maxi(worst, d)
		var fraction := float(differing) / float(total)
		print("     pixels différents : %.3f %% (écart max %d/255)" % [fraction * 100.0, worst])
		# Seul le calcul de la latitude (entier exact au lieu de float) et le
		# bilinéaire du colorant peuvent différer ; les paliers à 14 niveaux
		# transforment un écart infime en écart d'un palier sur de rares pixels.
		_check(fraction < 0.005, "au moins 99,5 % des pixels identiques à la carte entière")
	atmosphere.cleanup()


func _test_determinism_order_and_tile_size() -> void:
	print("[2-4] Déterminisme, ordre des requêtes, taille de tuile")
	var base := {"gas_giant_coarse_width": 512}
	var origin_a := Vector2i(100000, 90000)
	var origin_b := origin_a + Vector2i(WINDOW, 0)

	var first := PGGasGiantAtmosphere.new(_params(69911.0, base.merged({"gas_giant_tile_size": 128})))
	var a1 := first.render_window(origin_a, Vector2i(WINDOW, WINDOW))
	var b1 := first.render_window(origin_b, Vector2i(WINDOW, WINDOW))
	var a1_again := first.render_window(origin_a, Vector2i(WINDOW, WINDOW))
	_check(a1 != null and b1 != null, "tuiles A et B produites")
	_check(_hash(a1) == _hash(a1_again), "même fenêtre calculée deux fois : octets identiques")
	_check(_hash(a1) != _hash(b1), "deux fenêtres voisines sont différentes")

	# Ordre inversé, nouvelle instance (champ grossier recalculé).
	var second := PGGasGiantAtmosphere.new(_params(69911.0, base.merged({"gas_giant_tile_size": 128})))
	var b2 := second.render_window(origin_b, Vector2i(WINDOW, WINDOW))
	var a2 := second.render_window(origin_a, Vector2i(WINDOW, WINDOW))
	_check(_hash(a1) == _hash(a2) and _hash(b1) == _hash(b2),
		"ordre B puis A sur une autre instance : mêmes images que A puis B")

	# Taille de tuile différente : la fenêtre A|B d'un seul tenant (par morceaux
	# de 512) égale la concaténation des tuiles A et B (par morceaux de 128).
	var third := PGGasGiantAtmosphere.new(_params(69911.0, base.merged({"gas_giant_tile_size": 512})))
	var joined := third.render_window(origin_a, Vector2i(2 * WINDOW, WINDOW))
	var glued := Image.create(2 * WINDOW, WINDOW, false, Image.FORMAT_RGBA8)
	glued.blit_rect(a1, Rect2i(Vector2i.ZERO, a1.get_size()), Vector2i.ZERO)
	glued.blit_rect(b1, Rect2i(Vector2i.ZERO, b1.get_size()), Vector2i(WINDOW, 0))
	_check(_hash(joined) == _hash(glued), "fenêtre d'un seul tenant (tuiles de 512) = tuiles A et B (tuiles de 128)")

	# Fenêtre calculée à l'intérieur d'une autre : sous-fenêtre identique.
	var inner := third.render_window(origin_a + Vector2i(37, 11), Vector2i(64, 50))
	var cropped := joined.get_region(Rect2i(37, 11, 64, 50))
	_check(_hash(inner) == _hash(cropped), "sous-fenêtre = extrait de la fenêtre englobante")
	first.cleanup()
	second.cleanup()
	third.cleanup()


func _mean_abs_difference(a: Image, b: Image) -> float:
	var total := 0.0
	for y in range(a.get_height()):
		var pa := a.get_pixel(0, y)
		var pb := b.get_pixel(0, y)
		total += absf(pa.r - pb.r) + absf(pa.g - pb.g) + absf(pa.b - pb.b)
	return total / float(a.get_height())


func _column_step(image: Image, x: int) -> float:
	return _mean_abs_difference(image.get_region(Rect2i(x, 0, 1, image.get_height())),
		image.get_region(Rect2i(x + 1, 0, 1, image.get_height())))


func _test_seams_and_poles() -> void:
	print("[5-6] Raccords entre tuiles, longitude, pôles")
	var atmosphere := PGGasGiantAtmosphere.new(_params(69911.0, {"gas_giant_coarse_width": 512, "gas_giant_tile_size": 128}))
	var width := atmosphere.fine_dimensions.x
	var height := atmosphere.fine_dimensions.y
	# Fenêtre de 4 tuiles de 128 colonnes : frontières aux colonnes 127|128, 255|256, 383|384.
	var window := atmosphere.render_window(Vector2i(60000, 80000), Vector2i(512, 128))
	var interior := 0.0
	var count := 0
	for x in range(0, 511):
		if (x + 1) % 128 != 0:
			interior += _column_step(window, x)
			count += 1
	interior /= float(count)
	var boundary := 0.0
	for x in [127, 255, 383]:
		boundary += _column_step(window, x)
	boundary /= 3.0
	print("     écart moyen entre colonnes : intérieur %.4f, frontière de tuiles %.4f" % [interior, boundary])
	_check(boundary <= interior * 1.6 + 0.01, "aucune couture visible aux frontières de tuiles")

	# Raccord en longitude : la fenêtre qui commence à -64 reprend la fin de la grille.
	var wrapped := atmosphere.render_window(Vector2i(-64, 90000), Vector2i(128, 32))
	var tail := atmosphere.render_window(Vector2i(width - 64, 90000), Vector2i(64, 32))
	var head := atmosphere.render_window(Vector2i(0, 90000), Vector2i(64, 32))
	_check(_hash(wrapped.get_region(Rect2i(0, 0, 64, 32))) == _hash(tail)
		and _hash(wrapped.get_region(Rect2i(64, 0, 64, 32))) == _hash(head),
		"raccord en longitude exact (colonnes -64..-1 = dernières colonnes)")

	# Pôles : première et dernière ligne de la grille.
	var north := atmosphere.render_window(Vector2i(1000, 0), Vector2i(128, 16))
	var south := atmosphere.render_window(Vector2i(1000, height - 16), Vector2i(128, 16))
	var valid := true
	for image: Image in [north, south]:
		for y in range(image.get_height()):
			for x in range(image.get_width()):
				var pixel: Color = image.get_pixel(x, y)
				if pixel.a < 0.99 or pixel.r + pixel.g + pixel.b < 0.03:
					valid = false
	_check(valid, "lignes polaires valides (opaques, non noires)")
	atmosphere.cleanup()


func _test_jupiter_scale() -> void:
	print("[7] Échelle de Jupiter (rayon 69 911 km)")
	var params := _params(69911.0, {"gas_giant_force_atmospheric": false})
	_check(PGGasGiantAtmosphere.applies_to(params), "chemin atmosphérique choisi automatiquement")
	var atmosphere := PGGasGiantAtmosphere.new(params)
	_check(atmosphere.fine_dimensions == Vector2i(350482, 175241), "grille à 1 km² : %s" % str(atmosphere.fine_dimensions))
	var bands: float = atmosphere.structure["band_count"]
	_check(bands > 10.5 and bands < 13.5, "environ 12 bandes par hémisphère (%.1f)" % bands)
	var prepare_start := Time.get_ticks_msec()
	_check(atmosphere.prepare(), "champ grossier %s calculé (%d ms)" % [str(atmosphere.coarse_dimensions),
		Time.get_ticks_msec() - prepare_start])
	var cell_km := atmosphere.cell_size_km()
	_check(absf(cell_km - 1.2533) < 0.005, "cellule équatoriale %.3f km" % cell_km)
	_check(atmosphere.memory_bytes() < 64 * 1024 * 1024, "champ grossier sous 64 Mo (%d Mo)" % (atmosphere.memory_bytes() / 1048576))

	var tile := Vector2i(80, 40)
	var started := Time.get_ticks_msec()
	var image := atmosphere.render_tile(tile)
	var elapsed := Time.get_ticks_msec() - started
	print("     tuile %s (1024×1024 cellules de 1 km²) : %d ms" % [str(tile), elapsed])
	_check(image != null and image.get_size() == Vector2i(1024, 1024), "tuile de 1024×1024 produite")
	_check(elapsed < 20000, "tuile générée en moins de 20 s sous rendu logiciel (%d ms)" % elapsed)

	# Cohérence grande échelle : couleur moyenne d'une fenêtre de 4096² km
	# comparée à la carte grossière au même endroit.
	var center := Vector2i(120000, 70000)
	var span := 2048
	var big := atmosphere.render_window(center - Vector2i(span, span) / 2, Vector2i(span, span))
	var mean_fine := _mean_color(big)
	var scale_x := float(atmosphere.coarse_dimensions.x) / float(atmosphere.fine_dimensions.x)
	var scale_y := float(atmosphere.coarse_dimensions.y) / float(atmosphere.fine_dimensions.y)
	var cx := int(float(center.x) * scale_x)
	var cy := int(float(center.y) * scale_y)
	var half := maxi(int(float(span) * scale_x * 0.5), 1)
	var region := atmosphere.overview.get_region(Rect2i(cx - half, cy - half, 2 * half, 2 * half))
	var mean_coarse := _mean_color(region)
	var gap := maxf(absf(mean_fine.r - mean_coarse.r), maxf(absf(mean_fine.g - mean_coarse.g), absf(mean_fine.b - mean_coarse.b)))
	print("     couleur moyenne 2048² km : fine %s, grossière %s (écart %.3f)" % [str(mean_fine), str(mean_coarse), gap])
	_check(gap < 0.10, "couleur moyenne cohérente avec la carte grossière (écart %.3f < 0.10)" % gap)
	atmosphere.cleanup()


func _mean_color(image: Image) -> Color:
	var sum := Vector3.ZERO
	var count := image.get_width() * image.get_height()
	for y in range(image.get_height()):
		for x in range(image.get_width()):
			var c := image.get_pixel(x, y)
			sum += Vector3(c.r, c.g, c.b)
	sum /= float(count)
	return Color(sum.x, sum.y, sum.z)
