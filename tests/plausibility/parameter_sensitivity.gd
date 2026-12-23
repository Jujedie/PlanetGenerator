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
		"categories": ["GENERAL", "CLIMAT", "EROSION", "EAU", "NUAGE", "REGION", "OCEAN", "RESSOURCES"]},
	{"name": "airless", "planet_type": 3, "categories": ["CRATER"]},
	{"name": "gas_giant", "planet_type": 6, "categories": ["GAS"]},
]
## Couches internes : une modification limitée à ces couches n'est visible
## dans aucune carte exportée et ne compte donc pas comme un effet.
const INTERNAL_LAYERS := ["geo.state"]
## Valeurs de test explicites lorsque la règle générale ne convient pas.
## max_crust_age est un plafond : le relever n'a d'effet que si une croûte
## dépasse l'âge par défaut (200 Ma), ce qui dépend de la géographie tirée
## (dorsales proches partout : âge maximal 193 Ma sur la graine de test). Un
## plafond abaissé modifie toujours les fonds anciens.
## lake_threshold est la profondeur minimale d'un lac : les sédiments comblent
## déjà les bassins peu profonds, et les 9 bassins gardés de la graine de test
## ont tous plus de 60 m. Le maximum du curseur en retire un.
const VALUE_OVERRIDES := {
	"planet_density": 10.0,
	"max_crust_age": 100.0,
	"lake_threshold": 100.0,
}
## Curseurs testés sur une autre famille que celle de leur catégorie, avec le
## contexte où leur effet existe. La densité ne fixe que la gravité, qui ne
## sert qu'à la transition cratère simple / complexe (diamètre ≈ 29 km / g) des
## planètes sans atmosphère. Sur un corps de 150 km de rayon (g ≈ 0,23 m/s² à
## 5,51 g/cm³), cette transition vaut ≈ 126 km : elle n'est franchie qu'avec
## une densité de 10 g/cm³ (≈ 69 km) et les plus grands cratères permis
## (rayon plafonné à 25 % du rayon planétaire, soit 37,5 km).
const KEY_CONTEXT_OVERRIDES := {
	"planet_density": {"family": "airless", "base": {"crater_max_radius": 37.0}},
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
		for definition in PGParameterSchema.DEFINITIONS:
			if str(definition.get("kind", "")) != "slider":
				continue
			var key := str(definition["key"])
			if key in IGNORED_KEYS:
				continue
			var key_reference := reference
			var overrides := base_overrides.duplicate()
			if KEY_CONTEXT_OVERRIDES.has(key):
				var context: Dictionary = KEY_CONTEXT_OVERRIDES[key]
				if str(context["family"]) != str(family["name"]):
					continue
				overrides.merge(context.get("base", {}), true)
				key_reference = C.fingerprint(C.run_full(C.params(RESOLUTION, overrides)))
			elif not (str(definition["category"]) in family["categories"]):
				continue
			var value := _test_value(definition)
			overrides[key] = value
			var changed := _changed_layers(key_reference, C.fingerprint(C.run_full(C.params(RESOLUTION, overrides))))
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
