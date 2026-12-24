extends Node

## Mondes sans vie (types 3 et 5) : le relief et les biomes doivent porter les
## formes qu'on observe sur la Lune, Mercure et Mars. Vérifie des ordres de
## grandeur physiques, jamais des empreintes figées.

const Common := preload("res://tests/plausibility/plausibility_common.gd")
const RESOLUTION := Vector2i(752, 376)
const SEEDS := [4242, 77]

var _failures := 0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	for seed_value in SEEDS:
		_check_moon(seed_value)
		_check_mars(seed_value)
	_check_ocean_ratio_is_ignored()
	print("[DryWorldRelief] result=", "PASS" if _failures == 0 else "FAIL")
	PGGPUContext.shutdown_shared_device()
	get_tree().quit(0 if _failures == 0 else 1)


func _check(label: String, ok: bool, measured: Variant) -> void:
	print("[DryWorldRelief] ", "ok   " if ok else "ÉCHEC", " ", label, " : ", measured)
	if not ok:
		_failures += 1


func _check_moon(seed_value: int) -> void:
	var world := _generate({"planet_type": PGPlanetData.TYPE_NO_ATMOS, "seed": seed_value,
		"avg_temperature": -4.0, "crater_density": 0.8, "obliquity_deg": 1.54, "ice_probability": 0.4})
	if world.is_empty():
		return
	var tag := "lune %d, " % seed_value
	_check_datum(tag, world)
	# Mers lunaires : 17 % de la Lune ; plaines lisses : 27 % de Mercure.
	var mare: float = world.share.get("Mare (Mer Lunaire - Basalte)", 0.0)
	_check(tag + "part des mers de basalte", mare > 0.08 and mare < 0.33, mare)
	var crater: float = world.share.get("Cratère d'Impact", 0.0)
	_check(tag + "part des cratères", crater > 0.04 and crater < 0.40, crater)
	# Pièges froids : réels mais rares, et seulement près des pôles.
	var ice: float = world.share.get("Glace de Cratère Polaire", 0.0)
	_check(tag + "part de la glace polaire", ice > 0.0 and ice < 0.01, ice)
	# Sur la Lune, des ombres permanentes existent jusque vers 58° de latitude.
	_check(tag + "latitude la plus basse de la glace", world.ice_min_latitude > 55.0, world.ice_min_latitude)
	# Les mers sont des bassins : plus basses que les hauts plateaux.
	_check(tag + "mers sous les terres", world.mare_mean < world.mean - 600.0, [world.mare_mean, world.mean])


func _check_mars(seed_value: int) -> void:
	var world := _generate({"planet_type": PGPlanetData.TYPE_STERILE, "seed": seed_value,
		"avg_temperature": -60.0, "crater_density": 0.65, "obliquity_deg": 25.2, "ocean_ratio": 0.0})
	if world.is_empty():
		return
	var tag := "mars %d, " % seed_value
	_check_datum(tag, world)
	for item in [["Vallées Profondes", 0.002, 0.03], ["Cratères Secs", 0.02, 0.30],
			["Plaine Rocheuse", 0.15, 0.50], ["Glaciers Stériles", 0.003, 0.08],
			["Montagnes Rocheuses", 0.003, 0.20]]:
		var share: float = world.share.get(item[0], 0.0)
		_check(tag + str(item[0]), share >= item[1] and share <= item[2], share)


## Sans mer, l'altitude 0 est la surface moyenne, comme sur la Lune et Mars.
func _check_datum(tag: String, world: Dictionary) -> void:
	_check(tag + "altitude moyenne proche de 0", absf(world.mean) < 700.0, world.mean)
	_check(tag + "part sous 0", world.below > 0.25 and world.below < 0.75, world.below)


## Un monde sans eau n'a ni océan ni côte : le ratio océan ne change rien.
func _check_ocean_ratio_is_ignored() -> void:
	var hashes := []
	for ratio in [0.0, 55.0]:
		var p := Common.params(Vector2i(256, 128), {"planet_type": PGPlanetData.TYPE_NO_ATMOS, "ocean_ratio": ratio})
		var layers := Common.run_until_climate(p)
		if layers.is_empty():
			_check("génération", false, "RenderingDevice indisponible")
			return
		hashes.append(Common.sha256(layers["geo"]))
	_check("ratio océan sans effet", hashes[0] == hashes[1], hashes)


func _generate(overrides: Dictionary) -> Dictionary:
	var layers := Common.run_full(Common.params(RESOLUTION, overrides))
	if layers.is_empty():
		_check("génération", false, "RenderingDevice indisponible")
		return {}
	var height := Common.channel_r_rgba32f(layers["geo"])
	var ids: PackedInt32Array = layers["biome_id"].to_int32_array()
	var names := []
	for biome in PGPlanetData.get_biomes_for_gpu(int(overrides["planet_type"])):
		names.append(biome.get_nom())
	var counts := PackedInt32Array()
	counts.resize(names.size())
	var ice_id := names.find("Glace de Cratère Polaire")
	var mare_id := names.find("Mare (Mer Lunaire - Basalte)")
	var total := 0.0
	var below := 0
	var mare_total := 0.0
	var ice_min_latitude := 90.0
	for i in height.size():
		counts[ids[i]] += 1
		total += height[i]
		below += 1 if height[i] < 0.0 else 0
		if ids[i] == mare_id:
			mare_total += height[i]
		elif ids[i] == ice_id:
			ice_min_latitude = minf(ice_min_latitude, absf(Common.contract_latitude_deg(i / RESOLUTION.x, RESOLUTION)))
	var share := {}
	for i in names.size():
		share[names[i]] = float(counts[i]) / float(height.size())
	return {
		"share": share, "mean": total / float(height.size()), "below": float(below) / float(height.size()),
		"mare_mean": mare_total / float(maxi(counts[mare_id], 1)) if mare_id >= 0 else 0.0,
		"ice_min_latitude": ice_min_latitude,
	}
