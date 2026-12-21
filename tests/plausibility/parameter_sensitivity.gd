extends Node

## A4 et Q5 : déterminisme et effet réel de chaque curseur exposé.
##
## Pour chaque famille de planète, la simulation de référence est exécutée deux
## fois : les empreintes de toutes les couches conservées pour l'export doivent
## être identiques. Ensuite, chaque curseur du schéma qui s'applique à cette
## famille est déplacé seul ; au moins une couche doit changer. Un curseur sans
## effet visible trompe l'utilisateur et doit être corrigé ou masqué.

const C := preload("res://tests/plausibility/plausibility_common.gd")

## Curseurs sans lien avec le contenu des cartes.
const IGNORED_KEYS := ["seed", "export_worker_count"]
## Familles de planètes et catégories de curseurs qui s'y appliquent.
const FAMILIES := [
	{"name": "terran", "planet_type": 0,
		"categories": ["GENERAL", "EROSION", "EAU", "NUAGE", "REGION", "OCEAN", "RESSOURCES"]},
	{"name": "airless", "planet_type": 3, "categories": ["CRATER"]},
	{"name": "gas_giant", "planet_type": 6, "categories": ["GAS"]},
]
## Couches internes : une modification limitée à ces couches n'est visible
## dans aucune carte exportée et ne compte donc pas comme un effet.
const INTERNAL_LAYERS := ["geo.state"]
## Valeurs de test explicites lorsque la règle générale coûterait trop cher.
const VALUE_OVERRIDES := {
	"erosion_iterations": 10.0,
}
## Rayon 150 km et cellules fixes de 1 km² (100 ha), comme les autres scènes.
const RESOLUTION := C.DEFAULT_RESOLUTION


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	for family in FAMILIES:
		var base_overrides := {"planet_type": int(family["planet_type"])}
		var reference := C.fingerprint(C.run_full(C.params(RESOLUTION, base_overrides)))
		if reference.is_empty():
			C.finish(get_tree(), false)
			return
		var again := C.fingerprint(C.run_full(C.params(RESOLUTION, base_overrides)))
		var unstable := _changed_layers(reference, again)
		C.report(
			"determinism.%s" % family["name"],
			unstable.is_empty(),
			unstable,
			[],
			"couches qui diffèrent entre deux exécutions identiques"
		)
		for definition in PlanetParameterSchema.DEFINITIONS:
			if str(definition.get("kind", "")) != "slider":
				continue
			var key := str(definition["key"])
			if key in IGNORED_KEYS or not (str(definition["category"]) in family["categories"]):
				continue
			var value := _test_value(definition)
			var overrides := base_overrides.duplicate()
			overrides[key] = value
			var changed := _changed_layers(reference, C.fingerprint(C.run_full(C.params(RESOLUTION, overrides))))
			var visible := changed.filter(func(layer_name): return not (layer_name in INTERNAL_LAYERS))
			C.report(
				"sensitivity.%s.%s" % [family["name"], key],
				not visible.is_empty(),
				changed,
				"au moins une couche exportée modifiée (hors %s)" % ", ".join(INTERNAL_LAYERS),
				"%s : %s -> %s" % [key, str(definition["default"]), str(value)]
			)
	C.finish(get_tree(), true)


func _test_value(definition: Dictionary) -> float:
	var key := str(definition["key"])
	if VALUE_OVERRIDES.has(key):
		return float(VALUE_OVERRIDES[key])
	var default_value := float(definition["default"])
	var min_value := float(definition["min"])
	var max_value := float(definition["max"])
	var step := float(definition.get("step", 0.0))
	var target := default_value + (max_value - default_value) * 0.5
	if max_value - default_value < default_value - min_value:
		target = default_value - (default_value - min_value) * 0.5
	if step > 0.0:
		target = snappedf(target, step)
	if is_equal_approx(target, default_value):
		target = max_value if not is_equal_approx(max_value, default_value) else min_value
	return target


func _changed_layers(a: Dictionary, b: Dictionary) -> Array:
	var names := {}
	for layer_name in a.keys():
		names[layer_name] = true
	for layer_name in b.keys():
		names[layer_name] = true
	var changed: Array = []
	for layer_name in names.keys():
		if str(a.get(layer_name, "")) != str(b.get(layer_name, "")):
			changed.append(layer_name)
	changed.sort()
	return changed
