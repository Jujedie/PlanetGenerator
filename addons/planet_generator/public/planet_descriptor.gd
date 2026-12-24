class_name PGPlanetDescriptor
extends RefCounted

## Lot L18 : une planète tient dans sa graine et ses paramètres.
##
## Un descripteur pèse environ 1,5 Ko une fois sérialisé : un jeu peut en garder
## des centaines dans une sauvegarde et ne générer la planète que quand le
## joueur s'en approche (voir PGPlanetCache). Il contient toutes les valeurs du
## PlanetGenerationTemplate (pas seulement celles qui diffèrent des défauts),
## de sorte qu'un changement ultérieur des défauts ne modifie jamais une
## planète déjà décrite.
##
## Contrôle de version : `generator_version` est la version de l'add-on qui a
## créé le descripteur et `output_revision` la révision des sorties du
## générateur (OUTPUT_REVISION ci-dessous). Un descripteur dont la révision
## n'est plus la révision courante produirait une AUTRE planète : check_version()
## le signale pour qu'une sauvegarde de jeu ne change jamais de planète sans
## prévenir.

const FORMAT_VERSION := 1

## Révision des sorties du générateur. À incrémenter à chaque changement
## volontaire de ce que produit une même graine avec les mêmes paramètres
## (relief, climat, hydrologie, palettes de la carte finale, etc.).
## Historique : 1 = version 4.0.0 (première version avec descripteurs, après les lots L1 à L13 et le rendu).
## 2 = version 4.0.1 (fonds marins : début de talus plus doux sous le plateau).
## 3 = version 4.2.0 (pluies, creux, lacs, rivières). 4 = version 4.3.0 (biomes).
## 5 = version 4.6.0 (relief des mondes sans air et stériles).
const OUTPUT_REVISION := 5

## Révisions qui n'ont changé que certains types de planète. Une révision absente
## de cette table a changé tous les types.
const REVISION_PLANET_TYPES := {
	5: [PGPlanetData.TYPE_NO_ATMOS, PGPlanetData.TYPE_STERILE],
}

## Clés du template qui n'influencent pas les sorties : exclues de l'identifiant.
const NON_IDENTITY_KEYS := ["planet_name", "export_worker_count"]

const STATUS_CURRENT := "current"
const STATUS_COMPATIBLE := "compatible"
const STATUS_OUTPUTS_CHANGED := "outputs_changed"
const STATUS_NEWER := "newer_generator"
const STATUS_INVALID := "invalid"

var seed: int = 0
var planet_name: String = "Generated Planet"
## Valeurs du template (clés de PGParameterSchema), seed et planet_name inclus.
var values: Dictionary = {}
var generator_version: String = PGAddonInfo.VERSION
var output_revision: int = OUTPUT_REVISION

var _id_cache: String = ""


## Crée un descripteur depuis un nom de préréglage (« Earth-like »), un
## PlanetGenerationTemplate ou un Dictionary de valeurs de template. Une graine
## nulle (aléatoire) est tirée une seule fois ici : un descripteur a toujours
## une graine concrète.
static func create(source: Variant = "Earth-like", seed_value: int = 0,
		overrides: Dictionary = {}) -> PGPlanetDescriptor:
	var template: PlanetGenerationTemplate = null
	if source is PlanetGenerationTemplate:
		template = (source as PlanetGenerationTemplate).duplicate_template()
	elif source is Dictionary:
		template = PlanetGenerationTemplate.defaults()
		template.apply_dictionary(source as Dictionary)
	else:
		template = PlanetGenerationTemplate.from_preset(str(source))
	if template == null:
		return null
	if not overrides.is_empty():
		template.apply_dictionary(overrides)
	if seed_value != 0:
		template.seed = PGParameterSchema.clamp_seed(seed_value)
	return from_template(template)


static func from_template(template: PlanetGenerationTemplate) -> PGPlanetDescriptor:
	var result := PGPlanetDescriptor.new()
	var data := template.validated_values()
	var seed_value := int(data.get("seed", 0))
	if seed_value == 0:
		var rng := RandomNumberGenerator.new()
		rng.randomize()
		seed_value = PGParameterSchema.clamp_seed(rng.randi())
		if seed_value == 0:
			seed_value = 1
		data["seed"] = seed_value
	result.seed = seed_value
	result.planet_name = str(data.get("planet_name", "Generated Planet"))
	result.values = data
	return result


static func current_output_revision() -> int:
	return OUTPUT_REVISION


## Identifiant stable (16 caractères hexadécimaux) : même graine, mêmes
## paramètres de génération et même révision de sorties donnent le même
## identifiant, quels que soient le nom de la planète ou la version de l'add-on.
## C'est la clé de tous les caches.
func get_id() -> String:
	if _id_cache.is_empty():
		_id_cache = _compute_id()
	return _id_cache


func get_planet_radius_km() -> float:
	return float(values.get("planet_radius", 150.0))


func get_planet_type() -> int:
	return int(values.get("planet_type", 0))


## Grille logique à 1 km² par cellule (identique à celle de la génération).
func get_grid_dimensions() -> Vector2i:
	return PGPlanetGridContract.dimensions_for_type(get_planet_radius_km(), get_planet_type())


## Vrai si la grille dépasse l'enveloppe monolithique : la génération passe alors
## par le pipeline tuilé (jeu de tuiles sur disque, chargées à la demande).
func uses_tiled_pipeline() -> bool:
	return get_planet_type() != 6 \
		and not PGTiledGlobalGenerator.fits_monolithic_envelope(get_grid_dimensions())


## Vrai pour une géante gazeuse dont la grille à 1 km² dépasse l'enveloppe
## monolithique (rayon d'environ 1630 km et plus ; Jupiter : 350 482 × 175 241
## cellules) : elle n'existe qu'à la demande, par fenêtres de 1 km² calculées à
## partir d'un champ atmosphérique grossier (PGGasGiantAtmosphere). Voir
## PGPlanetCache.request_gas_giant_tiles().
func uses_atmospheric_tiles() -> bool:
	return get_planet_type() == PGPlanetGridContract.GAS_GIANT_TYPE \
		and not PGTiledGlobalGenerator.fits_monolithic_envelope(get_grid_dimensions())


## Paramètres de génération compilés (ou {} si le descripteur est invalide).
func compile_parameters() -> Dictionary:
	var compiled := to_spec().compile()
	if not bool(compiled.get("ok", false)):
		return {}
	return compiled["params"]


func to_template() -> PlanetGenerationTemplate:
	var template := PlanetGenerationTemplate.defaults()
	template.apply_dictionary(values, false)
	template.seed = seed
	template.planet_name = planet_name
	return template


## Spécification de génération prête pour PlanetGeneratorService. La graine est
## toujours celle du descripteur.
func to_spec() -> PlanetGenerationSpec:
	return PlanetGenerationSpec.from_template(to_template())


## Vérifie que le descripteur compile en une génération valide.
func validate() -> Dictionary:
	var compiled := to_spec().compile()
	if not bool(compiled.get("ok", false)):
		return {"ok": false, "errors": compiled.get("errors", [])}
	return {"ok": true, "errors": []}


## Vrai si une révision plus récente que celle du descripteur a changé les sorties
## de son type de planète.
func _outputs_changed() -> bool:
	for revision in range(output_revision + 1, OUTPUT_REVISION + 1):
		if get_planet_type() in REVISION_PLANET_TYPES.get(revision, [get_planet_type()]):
			return true
	return false


## Compare la version du générateur du descripteur à celle de l'add-on
## installé. `compatible` est faux quand la planète régénérée serait différente
## ou quand le descripteur vient d'un générateur plus récent.
func check_version() -> Dictionary:
	var status := STATUS_CURRENT
	var message := ""
	var compatible := true
	if output_revision > OUTPUT_REVISION:
		status = STATUS_NEWER
		compatible = false
		message = "Descripteur créé par un générateur plus récent (%s, révision %d) que celui installé (%s, révision %d)." % [
			generator_version, output_revision, PGAddonInfo.VERSION, OUTPUT_REVISION]
	elif _outputs_changed():
		status = STATUS_OUTPUTS_CHANGED
		compatible = false
		message = "Les sorties du générateur ont changé depuis %s (révision %d, courante %d) : cette graine donne maintenant une autre planète." % [
			generator_version, output_revision, OUTPUT_REVISION]
	elif generator_version != PGAddonInfo.VERSION or output_revision != OUTPUT_REVISION:
		status = STATUS_COMPATIBLE
		message = "Créé avec l'add-on %s ; mêmes sorties que la version %s installée." % [
			generator_version, PGAddonInfo.VERSION]
	return {
		"status": status,
		"compatible": compatible,
		"message": message,
		"descriptor_version": generator_version,
		"descriptor_revision": output_revision,
		"current_version": PGAddonInfo.VERSION,
		"current_revision": OUTPUT_REVISION,
	}


func to_dictionary() -> Dictionary:
	return {
		"format": FORMAT_VERSION,
		"generator_version": generator_version,
		"output_revision": output_revision,
		"seed": seed,
		"planet_name": planet_name,
		"values": values.duplicate(true),
	}


static func from_dictionary(data: Dictionary) -> PGPlanetDescriptor:
	if int(data.get("format", 0)) != FORMAT_VERSION or not data.get("values") is Dictionary:
		return null
	var result := PGPlanetDescriptor.new()
	result.values = (data["values"] as Dictionary).duplicate(true)
	# JSON rend tous les nombres flottants : rétablit les entiers du schéma.
	for key in ["seed", "planet_type", "physical_mean_temperature", "export_worker_count",
			"nb_cases_regions", "nb_cases_ocean_regions", "gas_giant_num_bands",
			"gas_giant_advection_iterations"]:
		if result.values.has(key):
			result.values[key] = int(result.values[key])
	result.seed = int(data.get("seed", result.values.get("seed", 0)))
	result.values["seed"] = result.seed
	result.planet_name = str(data.get("planet_name", result.values.get("planet_name", "")))
	result.generator_version = str(data.get("generator_version", "unknown"))
	result.output_revision = int(data.get("output_revision", 0))
	if result.seed == 0:
		return null
	return result


func to_json() -> String:
	return JSON.stringify(to_dictionary(), "", true)


static func from_json(text: String) -> PGPlanetDescriptor:
	var parsed: Variant = JSON.parse_string(text)
	if not parsed is Dictionary:
		return null
	return from_dictionary(parsed as Dictionary)


## Taille sérialisée (JSON compact) en octets.
func serialized_size() -> int:
	return to_json().to_utf8_buffer().size()


func duplicate_descriptor() -> PGPlanetDescriptor:
	return PGPlanetDescriptor.from_dictionary(to_dictionary())


func _compute_id() -> String:
	var keys: Array = values.keys()
	keys.sort()
	var text := "r%d|seed=%d" % [output_revision, seed]
	for key in keys:
		var key_text := str(key)
		if key_text in NON_IDENTITY_KEYS or key_text == "seed":
			continue
		var value: Variant = values[key]
		var value_text := ""
		if value is float:
			value_text = String.num(float(value), 9)
		else:
			value_text = str(value)
		text += "|%s=%s" % [key_text, value_text]
	return text.sha256_text().left(16)
