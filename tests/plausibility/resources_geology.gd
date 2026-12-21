extends Node

## R7 (lot L12) : chaque famille de gisements doit se concentrer dans son
## contexte géologique ou climatique, plusieurs ressources doivent pouvoir
## coexister dans une cellule, et le résultat doit être déterministe.
##
## Les contextes sont mesurés ici avec des critères simples et indépendants
## du shader (signal de frontière des plaques, température, humidité, débit,
## profondeur), pour tester le résultat et non recopier l'implémentation.
## Mesure : « précision » = part des cellules porteuses de la ressource qui
## satisfont le critère, « enrichissement » = précision / part des cellules de
## référence (terres ou océans) qui le satisfont.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const MIN_ENRICHMENT := 2.0
const MIN_PRECISION := 0.6
## En dessous, la famille est trop rare pour une statistique : signalé, non testé.
const MIN_SAMPLE := 30


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var missing := PGResourceGeology.missing_rules()
	C.report("resources.rules_complete", missing.is_empty(), missing.size(), 0,
		"ressources de PGPlanetData.RESSOURCES sans règle géologique : %s" % ", ".join(missing))

	var p := C.params(C.DEFAULT_RESOLUTION)
	var layers := C.run_full(p)
	if not layers.has("resources_multi"):
		C.finish(get_tree(), false)
		return
	var again := C.run_full(C.params(C.DEFAULT_RESOLUTION))
	var deterministic := (
		C.sha256(layers["resources_multi"]) == C.sha256(again.get("resources_multi", PackedByteArray()))
		and C.sha256(layers["petrole"]) == C.sha256(again.get("petrole", PackedByteArray()))
	)
	C.report("resources.determinism", deterministic, deterministic, true,
		"deux générations identiques donnent les mêmes couches resources_multi et petrole")
	again.clear()

	var f := _fields(layers, p)
	_print_climate_summary(f)
	_report_multi(f)
	_report_families(f, FAMILIES)
	_report_petrole(f, layers["petrole"])
	layers.clear()

	var dry := C.params(C.DEFAULT_RESOLUTION, PGPlanetTemplates.values("Dry World"))
	var dry_layers := C.run_full(dry)
	if not dry_layers.has("resources_multi"):
		C.finish(get_tree(), false)
		return
	var dry_fields := _fields(dry_layers, dry)
	_print_climate_summary(dry_fields)
	_report_families(dry_fields, DRY_FAMILIES)
	C.finish(get_tree(), true)


## Champs utiles par cellule, déjà décodés.
func _fields(layers: Dictionary, p: Dictionary) -> Dictionary:
	var geo: PackedFloat32Array = layers["geo"].to_float32_array()
	var climate: PackedFloat32Array = layers["climate"].to_float32_array()
	var plates: PackedFloat32Array = layers["plates"].to_float32_array()
	var flux: PackedFloat32Array = layers["river_flux"].to_float32_array()
	var water: PackedByteArray = layers["water_mask"]
	var multi: PackedByteArray = layers["resources_multi"]
	var n := water.size()
	var sea_level := float(p.get("sea_level", 0.0))
	var land_flux := PackedFloat32Array()
	for i in range(n):
		if water[i] != 1:
			land_flux.append(flux[i])
	land_flux.sort()
	# Rivières : les 5 % de cellules de terre au plus fort débit.
	var river_threshold := land_flux[int(land_flux.size() * 0.95)] if land_flux.size() > 0 else INF
	var slots: Array = []
	slots.resize(n)
	for i in range(n):
		var ids: Array[int] = []
		for s in range(4):
			var v := multi.decode_u16(i * 8 + s * 2)
			if (v & 0xFF) > 0:
				ids.append(v >> 8)
		slots[i] = ids
	return {
		"n": n, "geo": geo, "climate": climate, "plates": plates, "flux": flux,
		"water": water, "slots": slots, "sea_level": sea_level,
		"river_threshold": river_threshold,
	}


func _report_multi(f: Dictionary) -> void:
	var multi_cells := 0
	var max_count := 0
	var present := 0
	for ids in f["slots"]:
		var count: int = (ids as Array).size()
		if count > 0:
			present += 1
		if count >= 2:
			multi_cells += 1
		max_count = maxi(max_count, count)
	C.report("resources.multi_per_cell", multi_cells > 0 and max_count >= 3, {
		"cells_with_2_or_more": multi_cells, "max_per_cell": max_count,
		"cells_with_resource": present, "cells": f["n"],
	}, "au moins une cellule portant 3 ressources", "masque resources_multi (4 emplacements)")


## Critères de contexte indépendants du shader.
func _criterion(name: String, f: Dictionary, i: int) -> bool:
	var rel: float = f["geo"][i * 4] - f["sea_level"]
	var ocean: bool = f["water"][i] == 1
	var boundary: float = f["plates"][i * 4 + 3]
	var temp: float = f["climate"][i * 4]
	var humidity: float = f["climate"][i * 4 + 1]
	if humidity > 1.5:
		humidity = humidity / 2000.0
	match name:
		"convergent":
			return not ocean and boundary > 0.05
		"divergent_ocean":
			return ocean and boundary < -0.05
		"tropical_humid":
			return not ocean and temp >= 18.0 and humidity >= 0.5
		"arid":
			return not ocean and humidity <= 0.3
		"river":
			return not ocean and f["flux"][i] >= f["river_threshold"]
		"lowland":
			return not ocean and rel <= 600.0
		"shelf":
			return ocean and -rel <= 260.0
		"abyssal":
			return ocean and -rel >= 2500.0
		"plate_interior":
			return not ocean and absf(boundary) < 0.08
	return false


## [id du contrôle, ressources de la famille, critère, référence, ressources
## dont seules les cellules de la référence comptent].
## Les évaporites sont mesurées sur le template Dry World : le climat actuel
## de la planète de référence n'a presque pas de terres arides (humidité
## minimale vers 0,4, à revoir avec le lot L10).
const DRY_FAMILIES := [
	["evaporites_arid", ["Sel", "Gypse", "Strontium"], "arid", "land"],
]
const FAMILIES := [
	["porphyry_cu_mo_arc", ["Cuivre", "Molybdène", "Rhénium", "Arsenic"], "convergent", "land"],
	["placer_gold_rivers", ["Or", "Gravier"], "river", "land"],
	["bauxite_tropical_humid", ["Bauxite", "Gallium"], "tropical_humid", "land"],
	["coal_sedimentary_basins", ["Charbon", "Lignite", "Schiste bitumineux"], "lowland", "land"],
	["hydrocarbons_shelf", ["Gaz naturel", "Calcaire", "Phosphate"], "shelf", "ocean"],
	["manganese_nodules_abyssal", ["Manganèse", "Cobalt"], "abyssal", "ocean"],
	["vms_ridges", ["Zinc", "Cadmium"], "divergent_ocean", "ocean"],
	["pgm_cratons", ["Platine", "Palladium", "Chrome"], "plate_interior", "land"],
]


func _report_families(f: Dictionary, families: Array) -> void:
	var index_by_name := {}
	for i in range(PGPlanetData.RESSOURCES.size()):
		index_by_name[PGPlanetData.RESSOURCES[i].nom] = i
	for family in families:
		var wanted := {}
		for name in family[1]:
			wanted[int(index_by_name[name])] = true
		var reference_ocean: bool = family[3] == "ocean"
		var ref_total := 0
		var ref_hit := 0
		var res_total := 0
		var res_hit := 0
		for i in range(int(f["n"])):
			var ocean: bool = f["water"][i] == 1
			if ocean != reference_ocean:
				continue
			var hit := _criterion(family[2], f, i)
			ref_total += 1
			if hit:
				ref_hit += 1
			var has := false
			for id in f["slots"][i]:
				if wanted.has(id):
					has = true
					break
			if has:
				res_total += 1
				if hit:
					res_hit += 1
		var base := float(ref_hit) / float(maxi(ref_total, 1))
		var precision := float(res_hit) / float(maxi(res_total, 1))
		var enrichment := precision / maxf(base, 1e-6)
		var measured := {
			"cells": res_total, "precision": snappedf(precision, 0.001),
			"baseline": snappedf(base, 0.001), "enrichment": snappedf(enrichment, 0.01),
		}
		# Une famille à plusieurs contextes (l'or : arcs, cratons et placers)
		# n'est pas tenue à la précision, seulement à l'enrichissement ; un
		# critère déjà majoritaire (plaines basses) est tenu à la précision.
		var ok := res_total >= MIN_SAMPLE and (
			enrichment >= MIN_ENRICHMENT or (base >= 0.5 and precision >= 0.9)
		) and (precision >= MIN_PRECISION or enrichment >= MIN_ENRICHMENT * 2.0)
		C.report("resources.%s" % family[0], ok, measured,
			"≥ %d cellules, précision ≥ %.2f, enrichissement ≥ %.1f" % [MIN_SAMPLE, MIN_PRECISION, MIN_ENRICHMENT],
			"%s : critère « %s » sur %s" % [", ".join(family[1]), family[2], family[3]])


func _report_petrole(f: Dictionary, petrole: PackedByteArray) -> void:
	var total := 0
	var in_basin := 0
	for i in range(int(f["n"])):
		if petrole[i * 4 + 3] == 0:
			continue
		total += 1
		var rel: float = f["geo"][i * 4] - f["sea_level"]
		var ocean: bool = f["water"][i] == 1
		if (not ocean and rel <= 600.0) or (ocean and -rel <= 1800.0):
			in_basin += 1
	var share := float(in_basin) / float(maxi(total, 1))
	C.report("resources.petrole_in_basins", total >= MIN_SAMPLE and share >= 0.95, {
		"cells": total, "share_in_basins": snappedf(share, 0.001),
	}, "≥ 95 % des cellules pétrolières en plaine basse ou sous moins de 1800 m d'eau",
		"bassins sédimentaires, plateau et haut de talus")


## Répartition climatique des terres (information pour l'analyse, pas un contrôle).
func _print_climate_summary(f: Dictionary) -> void:
	var hum := PackedFloat32Array()
	var temp := PackedFloat32Array()
	for i in range(int(f["n"])):
		if f["water"][i] != 1:
			hum.append(f["climate"][i * 4 + 1])
			temp.append(f["climate"][i * 4])
	hum.sort()
	temp.sort()
	if hum.is_empty():
		return
	var q := func(a: PackedFloat32Array, t: float) -> float: return snappedf(a[int((a.size() - 1) * t)], 0.01)
	print("[ResourcesGeology] terres : humidité p5/p50/p95 = %s/%s/%s, température p5/p50/p95 = %s/%s/%s, seuil rivière = %s" % [
		q.call(hum, 0.05), q.call(hum, 0.5), q.call(hum, 0.95),
		q.call(temp, 0.05), q.call(temp, 0.5), q.call(temp, 0.95), f["river_threshold"],
	])
