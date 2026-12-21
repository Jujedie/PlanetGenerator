extends Node

## Le « Mode avancé » masque les réglages de détail sans changer leurs valeurs.

func _ready() -> void:
	var workspace := ParameterWorkspace.new()
	add_child(workspace)
	await get_tree().process_frame

	assert(not workspace.is_advanced_mode())
	var visible_default := _visible_rows(workspace)
	var total := PGParameterSchema.keys().size()
	assert(visible_default < total * 0.5)  # l'interface par défaut est nettement plus courte

	# Les paramètres essentiels sont visibles, les avancés non.
	for key in ["seed", "planet_radius", "planet_type", "avg_temperature", "ocean_ratio", "terrain_scale"]:
		assert(not PGParameterSchema.is_advanced(key), key)
		assert(_row(workspace, key).visible, key)
	for key in ["planet_density", "crater_max_radius", "region_cost_hill", "lake_threshold"]:
		assert(PGParameterSchema.is_advanced(key), key)
		assert(not _row(workspace, key).visible, key)

	# Masquer ne change aucune valeur : get_values reste complet et par défaut.
	var values := workspace.get_values()
	assert(values.size() == total)
	assert(is_equal_approx(float(values["planet_density"]), float(PGParameterSchema.defaults()["planet_density"])))
	assert(workspace.set_value("lake_threshold", 42.0))
	assert(is_equal_approx(float(workspace.get_value("lake_threshold")), 42.0))

	workspace.set_advanced_mode(true)
	assert(_visible_rows(workspace) == total)
	assert(_row(workspace, "lake_threshold").visible)
	assert(is_equal_approx(float(workspace.get_value("lake_threshold")), 42.0))
	workspace.set_advanced_mode(false)
	assert(_visible_rows(workspace) == visible_default)

	# Le type de planète continue de piloter les catégories (géante gazeuse).
	workspace.set_value("planet_type", PGPlanetData.TYPE_GAZEUZE)
	var panels: Dictionary = workspace.get("_category_panels")
	assert(panels["GAS"].visible and not panels["EROSION"].visible and not panels["REGION"].visible)
	workspace.set_value("planet_type", 0)
	assert(not panels["GAS"].visible and panels["EROSION"].visible)

	print("Parameter advanced mode: PASS (%d/%d paramètres visibles par défaut)" % [visible_default, total])
	get_tree().quit()


func _row(workspace: ParameterWorkspace, key: String) -> Control:
	return (workspace.get("_parameter_rows") as Dictionary)[key]


func _visible_rows(workspace: ParameterWorkspace) -> int:
	var count := 0
	for row in (workspace.get("_parameter_rows") as Dictionary).values():
		if (row as Control).visible:
			count += 1
	return count
