extends RefCounted
class_name PGResourceGeology

## Contexte géologique et climatique de chaque ressource (lot L12).
##
## Source unique des règles de placement : la table est envoyée telle quelle
## au shader `ressources/resources.glsl` (buffer de stockage), et les tests de
## plausibilité la relisent pour vérifier que chaque famille se concentre bien
## dans son contexte. L'ordre des ressources est celui de
## `PGPlanetData.RESSOURCES` ; la probabilité et la taille de gisement viennent
## de `PGResourceDefinition`.
##
## Chaque ressource liste jusqu'à trois contextes pondérés. Le shader calcule
## pour chaque cellule l'intensité (0..1) de chaque contexte, prend le maximum
## pondéré, puis découpe des districts minéralisés dans les zones favorables
## avec un bruit dont la taille et la couverture dépendent de la ressource.

# --- Contextes (indices partagés avec resources.glsl, ne pas renuméroter) ---
const CTX_CROUTE := 0          ## Croûte continentale émergée quelconque (roches communes).
const CTX_ARC := 1             ## Arc de subduction : porphyres Cu-Mo-Au, épithermaux Au-Ag.
const CTX_COLLISION := 2       ## Orogène de collision : granites Sn-W, pegmatites, métamorphisme.
const CTX_RIFT := 3            ## Rift continental : carbonatites (terres rares, Nb), fluorine.
const CTX_DORSALE := 4         ## Dorsale océanique : sulfures massifs volcanogènes (Cu, Zn, Ag).
const CTX_CRATON := 5          ## Bouclier stable : fer rubané, Ni-Cu-EGP, chromite, kimberlites.
const CTX_BASSIN := 6          ## Bassin sédimentaire continental (plaines basses) : charbon, gaz.
const CTX_PLATEAU := 7         ## Plateau continental (0 à 200 m) : phosphorites, calcaires.
const CTX_TALUS := 8           ## Talus continental (300 à 3000 m) : hydrates de méthane.
const CTX_ABYSSAL := 9         ## Plaine abyssale loin des dorsales : nodules polymétalliques.
const CTX_LATERITE := 10       ## Altération tropicale humide : bauxite, Ni latéritique.
const CTX_EVAPORITE := 11      ## Bassin aride : sel, gypse, potasse, borates, lithium.
const CTX_PLACER := 12         ## Rivières à fort débit : placers d'or, d'étain, de gemmes.
const CTX_TOURBIERE := 13      ## Zone humide fraîche et plate : tourbe.
const CTX_VOLCANIQUE := 14     ## Volcanisme d'arc ou de rift en altitude : soufre, obsidienne.
const CTX_LITTORAL := 15       ## Côte : sables à minéraux lourds (Ti, Zr, monazite).
const CTX_DESERT := 16         ## Terre aride : sables, opale sédimentaire.
const CONTEXT_COUNT := 17

const CONTEXT_NAMES := [
	"croute", "arc", "collision", "rift", "dorsale", "craton", "bassin",
	"plateau", "talus", "abyssal", "laterite", "evaporite", "placer",
	"tourbiere", "volcanique", "littoral", "desert",
]

# --- Conditions planétaires (masque de bits) ---
## Combustible fossile : exige une biosphère passée (Terran ou monde mort).
const NEEDS_FOSSIL_LIFE := 1
## Exige une biosphère active (Terran uniquement), par exemple la tourbe.
const NEEDS_ACTIVE_LIFE := 2

## Nombre de flottants par ressource dans le buffer du shader (3 vec4).
const FLOATS_PER_RESOURCE := 12
const NO_CONTEXT := -1

## Règles par nom de ressource : [[contexte, poids], ...], conditions.
## Les poids secondaires restent sous 1 pour que le contexte principal domine.
const RULES := {
	# Ultra-abondants : roches communes, présents presque partout.
	"Silicium": [[[CTX_CROUTE, 1.0]], 0],
	"Aluminium": [[[CTX_LATERITE, 1.0], [CTX_CROUTE, 0.6]], 0],
	"Fer": [[[CTX_CRATON, 1.0], [CTX_LATERITE, 0.6]], 0],
	"Calcium": [[[CTX_BASSIN, 1.0], [CTX_PLATEAU, 0.9]], 0],
	"Magnésium": [[[CTX_COLLISION, 1.0], [CTX_CRATON, 0.6]], 0],
	"Potassium": [[[CTX_EVAPORITE, 1.0], [CTX_CROUTE, 0.4]], 0],
	# Très communs.
	"Titane": [[[CTX_LITTORAL, 1.0], [CTX_CRATON, 0.6]], 0],
	"Phosphate": [[[CTX_PLATEAU, 1.0], [CTX_BASSIN, 0.5]], NEEDS_FOSSIL_LIFE],
	"Manganèse": [[[CTX_ABYSSAL, 1.0], [CTX_BASSIN, 0.5]], 0],
	"Soufre": [[[CTX_VOLCANIQUE, 1.0], [CTX_EVAPORITE, 0.6]], 0],
	"Charbon": [[[CTX_BASSIN, 1.0]], NEEDS_FOSSIL_LIFE],
	"Calcaire": [[[CTX_PLATEAU, 1.0], [CTX_BASSIN, 0.8]], 0],
	# Communs.
	"Baryum": [[[CTX_BASSIN, 1.0], [CTX_RIFT, 0.7]], 0],
	"Strontium": [[[CTX_EVAPORITE, 1.0]], 0],
	"Zirconium": [[[CTX_LITTORAL, 1.0], [CTX_PLACER, 0.6]], 0],
	"Vanadium": [[[CTX_CRATON, 1.0], [CTX_BASSIN, 0.5]], 0],
	"Chrome": [[[CTX_CRATON, 1.0], [CTX_COLLISION, 0.6]], 0],
	"Nickel": [[[CTX_CRATON, 1.0], [CTX_LATERITE, 0.9], [CTX_ABYSSAL, 0.5]], 0],
	"Zinc": [[[CTX_DORSALE, 1.0], [CTX_BASSIN, 0.7]], 0],
	"Cuivre": [[[CTX_ARC, 1.0], [CTX_DORSALE, 0.6]], 0],
	"Sel": [[[CTX_EVAPORITE, 1.0]], 0],
	"Fluorine": [[[CTX_RIFT, 1.0], [CTX_COLLISION, 0.6]], 0],
	# Modérément rares.
	"Cobalt": [[[CTX_ABYSSAL, 1.0], [CTX_LATERITE, 0.8], [CTX_CRATON, 0.5]], 0],
	"Lithium": [[[CTX_EVAPORITE, 1.0], [CTX_COLLISION, 0.7]], 0],
	"Niobium": [[[CTX_RIFT, 1.0], [CTX_CRATON, 0.5]], 0],
	"Plomb": [[[CTX_BASSIN, 1.0], [CTX_ARC, 0.6]], 0],
	"Bore": [[[CTX_EVAPORITE, 1.0], [CTX_VOLCANIQUE, 0.5]], 0],
	"Thorium": [[[CTX_LITTORAL, 1.0], [CTX_RIFT, 0.7]], 0],
	"Graphite": [[[CTX_COLLISION, 1.0], [CTX_CRATON, 0.6]], 0],
	# Rares.
	"Étain": [[[CTX_COLLISION, 1.0], [CTX_PLACER, 0.8]], 0],
	"Béryllium": [[[CTX_COLLISION, 1.0]], 0],
	"Arsenic": [[[CTX_ARC, 1.0]], 0],
	"Germanium": [[[CTX_BASSIN, 1.0], [CTX_ARC, 0.5]], 0],
	"Uranium": [[[CTX_CRATON, 1.0], [CTX_BASSIN, 0.7]], 0],
	"Molybdène": [[[CTX_ARC, 1.0]], 0],
	"Tungstène": [[[CTX_COLLISION, 1.0]], 0],
	"Antimoine": [[[CTX_ARC, 1.0], [CTX_COLLISION, 0.6]], 0],
	"Tantale": [[[CTX_COLLISION, 1.0], [CTX_CRATON, 0.6]], 0],
	# Très rares.
	"Argent": [[[CTX_ARC, 1.0], [CTX_DORSALE, 0.7]], 0],
	"Cadmium": [[[CTX_DORSALE, 1.0], [CTX_BASSIN, 0.6]], 0],
	"Mercure": [[[CTX_VOLCANIQUE, 1.0], [CTX_ARC, 0.8]], 0],
	"Sélénium": [[[CTX_ARC, 1.0], [CTX_BASSIN, 0.5]], 0],
	"Indium": [[[CTX_ARC, 1.0], [CTX_DORSALE, 0.6]], 0],
	"Bismuth": [[[CTX_COLLISION, 1.0], [CTX_ARC, 0.6]], 0],
	"Tellure": [[[CTX_ARC, 1.0], [CTX_VOLCANIQUE, 0.6]], 0],
	# Extrêmement rares : or et platinoïdes.
	"Or": [[[CTX_ARC, 1.0], [CTX_PLACER, 0.9], [CTX_CRATON, 0.7]], 0],
	"Platine": [[[CTX_CRATON, 1.0], [CTX_PLACER, 0.6]], 0],
	"Palladium": [[[CTX_CRATON, 1.0], [CTX_PLACER, 0.5]], 0],
	"Rhodium": [[[CTX_CRATON, 1.0]], 0],
	"Iridium": [[[CTX_CRATON, 1.0]], 0],
	"Osmium": [[[CTX_CRATON, 1.0]], 0],
	"Ruthénium": [[[CTX_CRATON, 1.0]], 0],
	"Rhénium": [[[CTX_ARC, 1.0]], 0],
	# Terres rares : carbonatites de rift, sables à monazite, argiles latéritiques.
	"Cérium": [[[CTX_RIFT, 1.0], [CTX_LITTORAL, 0.7], [CTX_LATERITE, 0.6]], 0],
	"Lanthane": [[[CTX_RIFT, 1.0], [CTX_LITTORAL, 0.7], [CTX_LATERITE, 0.6]], 0],
	"Néodyme": [[[CTX_RIFT, 1.0], [CTX_LITTORAL, 0.6], [CTX_LATERITE, 0.6]], 0],
	"Yttrium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.7]], 0],
	"Praséodyme": [[[CTX_RIFT, 1.0], [CTX_LITTORAL, 0.6]], 0],
	"Samarium": [[[CTX_RIFT, 1.0], [CTX_LITTORAL, 0.6]], 0],
	"Gadolinium": [[[CTX_RIFT, 1.0], [CTX_LATERITE, 0.7]], 0],
	"Dysprosium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.7]], 0],
	"Erbium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Europium": [[[CTX_RIFT, 1.0], [CTX_LATERITE, 0.6]], 0],
	"Terbium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Holmium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Thulium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Ytterbium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Lutétium": [[[CTX_LATERITE, 1.0], [CTX_RIFT, 0.6]], 0],
	"Scandium": [[[CTX_LATERITE, 1.0], [CTX_CRATON, 0.6]], 0],
	# Hydrocarbures et combustibles (le pétrole est géré par petrole.glsl).
	"Gaz naturel": [[[CTX_BASSIN, 1.0], [CTX_PLATEAU, 0.9]], NEEDS_FOSSIL_LIFE],
	"Lignite": [[[CTX_BASSIN, 1.0], [CTX_TOURBIERE, 0.6]], NEEDS_FOSSIL_LIFE],
	"Anthracite": [[[CTX_BASSIN, 1.0], [CTX_COLLISION, 0.6]], NEEDS_FOSSIL_LIFE],
	"Tourbe": [[[CTX_TOURBIERE, 1.0]], NEEDS_ACTIVE_LIFE],
	"Schiste bitumineux": [[[CTX_BASSIN, 1.0], [CTX_RIFT, 0.6]], NEEDS_FOSSIL_LIFE],
	"Méthane hydraté": [[[CTX_TALUS, 1.0]], NEEDS_FOSSIL_LIFE],
	# Pierres précieuses.
	"Diamant": [[[CTX_CRATON, 1.0], [CTX_PLACER, 0.7], [CTX_LITTORAL, 0.5]], 0],
	"Émeraude": [[[CTX_COLLISION, 1.0]], 0],
	"Rubis": [[[CTX_COLLISION, 1.0], [CTX_PLACER, 0.5]], 0],
	"Saphir": [[[CTX_COLLISION, 1.0], [CTX_PLACER, 0.6]], 0],
	"Topaze": [[[CTX_COLLISION, 1.0]], 0],
	"Améthyste": [[[CTX_VOLCANIQUE, 1.0], [CTX_RIFT, 0.7]], 0],
	"Opale": [[[CTX_DESERT, 1.0], [CTX_VOLCANIQUE, 0.6]], 0],
	"Turquoise": [[[CTX_ARC, 1.0], [CTX_DESERT, 0.6]], 0],
	"Grenat": [[[CTX_COLLISION, 1.0], [CTX_LITTORAL, 0.6]], 0],
	"Péridot": [[[CTX_VOLCANIQUE, 1.0], [CTX_RIFT, 0.7]], 0],
	"Jade": [[[CTX_COLLISION, 1.0]], 0],
	"Lapis-lazuli": [[[CTX_COLLISION, 1.0]], 0],
	# Minéraux industriels et matériaux de construction.
	"Quartz": [[[CTX_CROUTE, 1.0], [CTX_COLLISION, 0.6]], 0],
	"Feldspath": [[[CTX_CROUTE, 1.0], [CTX_COLLISION, 0.6]], 0],
	"Mica": [[[CTX_COLLISION, 1.0], [CTX_CROUTE, 0.4]], 0],
	"Argile": [[[CTX_BASSIN, 1.0], [CTX_LATERITE, 0.8]], 0],
	"Kaolin": [[[CTX_LATERITE, 1.0], [CTX_CROUTE, 0.4]], 0],
	"Gypse": [[[CTX_EVAPORITE, 1.0]], 0],
	"Talc": [[[CTX_COLLISION, 1.0]], 0],
	"Bauxite": [[[CTX_LATERITE, 1.0]], 0],
	"Marbre": [[[CTX_COLLISION, 1.0]], 0],
	"Granit": [[[CTX_CROUTE, 1.0], [CTX_COLLISION, 0.8], [CTX_ARC, 0.6]], 0],
	"Ardoise": [[[CTX_COLLISION, 1.0]], 0],
	"Grès": [[[CTX_BASSIN, 1.0], [CTX_DESERT, 0.7]], 0],
	"Sable": [[[CTX_LITTORAL, 1.0], [CTX_DESERT, 0.9], [CTX_PLACER, 0.5]], 0],
	"Gravier": [[[CTX_PLACER, 1.0]], 0],
	"Basalte": [[[CTX_VOLCANIQUE, 1.0], [CTX_RIFT, 0.8], [CTX_DORSALE, 0.6]], 0],
	"Obsidienne": [[[CTX_VOLCANIQUE, 1.0]], 0],
	"Pierre ponce": [[[CTX_VOLCANIQUE, 1.0]], 0],
	"Amiante": [[[CTX_COLLISION, 1.0]], 0],
	"Vermiculite": [[[CTX_CRATON, 1.0], [CTX_COLLISION, 0.6]], 0],
	"Perlite": [[[CTX_VOLCANIQUE, 1.0]], 0],
	"Bentonite": [[[CTX_BASSIN, 1.0], [CTX_VOLCANIQUE, 0.6]], 0],
	"Zéolite": [[[CTX_VOLCANIQUE, 1.0], [CTX_EVAPORITE, 0.5]], 0],
	# Minéraux spéciaux et stratégiques.
	"Hafnium": [[[CTX_LITTORAL, 1.0]], 0],
	"Gallium": [[[CTX_LATERITE, 1.0]], 0],
	"Césium": [[[CTX_COLLISION, 1.0]], 0],
	"Rubidium": [[[CTX_COLLISION, 1.0]], 0],
	"Hélium": [[[CTX_BASSIN, 1.0], [CTX_CRATON, 0.6]], 0],
	"Terres rares mélangées": [[[CTX_RIFT, 1.0], [CTX_LATERITE, 0.7], [CTX_LITTORAL, 0.6]], 0],
}


## Contextes pondérés de la ressource d'indice `index` : [[contexte, poids], ...].
static func contexts_for(index: int) -> Array:
	var rule := _rule_for(index)
	return rule[0] if not rule.is_empty() else [[CTX_CROUTE, 1.0]]


## Contexte principal de la ressource (le plus fort poids).
static func primary_context(index: int) -> int:
	var best := CTX_CROUTE
	var best_weight := -1.0
	for entry in contexts_for(index):
		if float(entry[1]) > best_weight:
			best_weight = float(entry[1])
			best = int(entry[0])
	return best


static func flags_for(index: int) -> int:
	var rule := _rule_for(index)
	return int(rule[1]) if not rule.is_empty() else 0


## Abondance normalisée 0..1 (0 = la plus rare, 1 = roche commune), d'après la
## probabilité relative de PGResourceDefinition.
static func abundance(index: int) -> float:
	var definition: PGResourceDefinition = PGPlanetData.RESSOURCES[index]
	return clampf((log(maxf(definition.probabilite, 1e-9)) / log(10.0) + 7.0) / 8.5, 0.0, 1.0)


## Fraction de la surface favorable qui porte effectivement un gisement.
static func coverage(index: int) -> float:
	return lerpf(0.06, 0.5, abundance(index))


## Taille caractéristique d'un district minéralisé, en kilomètres. Les tailles
## historiques étaient exprimées en pixels d'une carte de 2048 de large.
static func district_size_km(index: int) -> float:
	var definition: PGResourceDefinition = PGPlanetData.RESSOURCES[index]
	return clampf(definition.taille * 0.15, 12.0, 150.0)


## Teneur maximale relative : un gisement rare l'emporte sur une roche commune
## lorsqu'ils coexistent dans une cellule.
static func max_grade(index: int) -> float:
	return lerpf(1.0, 0.45, abundance(index))


## Table plate envoyée au shader (std430, 3 vec4 par ressource) :
## vec4(ctx0, ctx1, ctx2, flags), vec4(w0, w1, w2, max_grade),
## vec4(district_size_km, coverage, 0, 0). Contexte absent = -1.
static func build_gpu_table() -> PackedFloat32Array:
	var count: int = PGPlanetData.RESSOURCES.size()
	var data := PackedFloat32Array()
	data.resize(count * FLOATS_PER_RESOURCE)
	for i in range(count):
		var contexts := contexts_for(i)
		var base := i * FLOATS_PER_RESOURCE
		for slot in range(3):
			if slot < contexts.size():
				data[base + slot] = float(contexts[slot][0])
				data[base + 4 + slot] = float(contexts[slot][1])
			else:
				data[base + slot] = float(NO_CONTEXT)
				data[base + 4 + slot] = 0.0
		data[base + 3] = float(flags_for(i))
		data[base + 7] = max_grade(i)
		data[base + 8] = district_size_km(i)
		data[base + 9] = coverage(i)
	return data


## Indique si une ressource peut exister sur un type de planète donné.
static func allowed_on_planet(index: int, planet_type: int) -> bool:
	var flags := flags_for(index)
	if flags & NEEDS_ACTIVE_LIFE:
		return planet_type == PGPlanetData.TYPE_TERRAN
	if flags & NEEDS_FOSSIL_LIFE:
		return planet_type == PGPlanetData.TYPE_TERRAN or planet_type == PGPlanetData.TYPE_DEAD
	return true


## Noms des ressources sans règle explicite (doit rester vide ; vérifié par test).
static func missing_rules() -> Array[String]:
	var missing: Array[String] = []
	for definition in PGPlanetData.RESSOURCES:
		if not RULES.has(definition.nom):
			missing.append(definition.nom)
	return missing


static func _rule_for(index: int) -> Array:
	if index < 0 or index >= PGPlanetData.RESSOURCES.size():
		return []
	var definition: PGResourceDefinition = PGPlanetData.RESSOURCES[index]
	return RULES.get(definition.nom, [])
