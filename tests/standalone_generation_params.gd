extends Node

## Tout réglage de l'interface du standalone doit arriver au moteur (audit
## PG2-1 : cinq réglages de climat étaient oubliés par master.gd, et leurs
## curseurs n'avaient donc aucun effet).

var _failures: Array[String] = []


func _ready() -> void:
	var master := (load("res://data/scn/master.tscn") as PackedScene).instantiate()
	add_child(master)
	await get_tree().process_frame
	var workspace := master.get("_parameter_workspace") as ParameterWorkspace
	assert(workspace != null)

	# 1. L'interface neuve transmet exactement les valeurs par défaut du schéma :
	# un pas de curseur qui ne tombe pas sur le défaut l'arrondirait.
	workspace.apply_values(PGParameterSchema.defaults())
	var compiled: Dictionary = master.call("_compile_generation_params")
	for key in PGParameterSchema.keys():
		if key == "seed":
			continue  # 0 = graine tirée au hasard
		_check_value("défaut", key, compiled, PGParameterSchema.defaults()[key])

	# 2. Chaque réglage déplacé d'un cran arrive avec sa nouvelle valeur.
	var expected := {}
	for definition in PGParameterSchema.DEFINITIONS:
		var key := str(definition["key"])
		expected[key] = _other_value(definition)
		assert(workspace.set_value(key, expected[key]), key)
	compiled = master.call("_compile_generation_params")
	for key in expected:
		_check_value("réglage déplacé", key, compiled, expected[key])

	for failure in _failures:
		push_error("[StandaloneParams] " + failure)
	if _failures.is_empty():
		print("Standalone generation params: PASS (%d réglages)" % expected.size())
	get_tree().quit(0 if _failures.is_empty() else 1)


## Une valeur valide, différente du défaut.
func _other_value(definition: Dictionary) -> Variant:
	match str(definition["kind"]):
		"text":
			return "Planète témoin"
		"option":
			return int(definition["options"][1][1])
	var value := float(definition["default"]) + float(definition["step"])
	if value > float(definition["max"]):
		value = float(definition["default"]) - float(definition["step"])
	return value


func _check_value(label: String, key: String, compiled: Dictionary, expected: Variant) -> void:
	if not compiled.has(key):
		_failures.append("%s : « %s » n'est pas transmis au moteur" % [label, key])
		return
	var actual: Variant = compiled[key]
	var same := str(actual) == str(expected) if expected is String \
		else is_equal_approx(float(actual), float(expected))
	if not same:
		_failures.append("%s : « %s » vaut %s au lieu de %s" % [label, key, actual, expected])
