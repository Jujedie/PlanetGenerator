class_name PGGalaxyDemoCatalog
extends RefCounted

## Lot L18 : catalogue de la démo galaxie. Une centaine de planètes se résument
## à des descripteurs (graine + paramètres) et à une position sur la carte : le
## catalogue entier tient dans une sauvegarde de moins de 200 Ko.

const DEFAULT_COUNT := 100


## `count` planètes déterministes à partir de `master_seed`.
static func build(master_seed: int = 20261221, count: int = DEFAULT_COUNT) -> Array[PGPlanetDescriptor]:
	var rng := RandomNumberGenerator.new()
	rng.seed = master_seed
	var presets := PlanetGeneratorService.get_template_names() if PlanetGeneratorService.is_runtime_available() else ["Earth-like"]
	var result: Array[PGPlanetDescriptor] = []
	for index in range(count):
		var preset := str(presets[rng.randi() % presets.size()])
		var radius := snappedf(rng.randf_range(150.0, 900.0), 10.0)
		var descriptor := PGPlanetDescriptor.create(preset, int(rng.randi() % 2000000000) + 1, {
			"planet_radius": radius,
			"planet_name": "P-%03d" % index,
		})
		result.append(descriptor)
	return result


## Positions sur une carte de `size` pixels (déterministes).
static func positions(count: int, size: Vector2, master_seed: int = 20261221) -> PackedVector2Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = master_seed + 1
	var result := PackedVector2Array()
	for index in range(count):
		result.append(Vector2(rng.randf_range(40.0, size.x - 40.0), rng.randf_range(60.0, size.y - 40.0)))
	return result


static func to_json(descriptors: Array[PGPlanetDescriptor]) -> String:
	var items: Array = []
	for descriptor in descriptors:
		items.append(descriptor.to_dictionary())
	return JSON.stringify({"format": 1, "planets": items})


## Relit une sauvegarde ; les descripteurs créés par un générateur aux sorties
## différentes sont signalés dans `outdated`.
static func from_json(text: String, outdated: Array = []) -> Array[PGPlanetDescriptor]:
	var result: Array[PGPlanetDescriptor] = []
	var parsed: Variant = JSON.parse_string(text)
	if not parsed is Dictionary:
		return result
	for item in (parsed as Dictionary).get("planets", []):
		var descriptor := PGPlanetDescriptor.from_dictionary(item as Dictionary)
		if descriptor == null:
			continue
		if not bool(descriptor.check_version().get("compatible", true)):
			outdated.append(descriptor)
		result.append(descriptor)
	return result
