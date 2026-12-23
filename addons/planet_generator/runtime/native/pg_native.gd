class_name PGNative
extends RefCounted

## Point d'accès unique à l'extension native facultative (dossier `native/`).
##
## La bibliothèque compilée vit dans `addons/planet_generator/bin/`. Quand elle
## est absente, mal chargée ou désactivée, admin() renvoie null et les appelants
## exécutent leur code GDScript, qui produit exactement les mêmes résultats.
##
## Désactivation : variable d'environnement PG_DISABLE_NATIVE=1, ou
## PGNative.set_enabled(false) (utilisé par les tests de parité).

const ADMIN_CLASS := &"PGNativeAdmin"
const HYDROLOGY_CLASS := &"PGNativeHydrology"

static var _enabled: bool = true
static var _checked: bool = false
static var _admin: Object = null
static var _hydrology: Object = null


## Instance de PGNativeAdmin, ou null si le chemin GDScript doit être utilisé.
static func admin() -> Object:
	if not _enabled:
		return null
	if not _checked:
		_checked = true
		if OS.get_environment("PG_DISABLE_NATIVE") == "1":
			_enabled = false
			return null
		if ClassDB.class_exists(ADMIN_CLASS) and ClassDB.can_instantiate(ADMIN_CLASS):
			_admin = ClassDB.instantiate(ADMIN_CLASS)
		if ClassDB.class_exists(HYDROLOGY_CLASS) and ClassDB.can_instantiate(HYDROLOGY_CLASS):
			_hydrology = ClassDB.instantiate(HYDROLOGY_CLASS)
			# Une bibliothèque compilée avant les bassins fermés donnerait des
			# lacs différents du GDScript : on l'ignore.
			if not _hydrology.has_method("find_closed_lakes"):
				_hydrology = null
	return _admin


## Instance de PGNativeHydrology (hydrologie et érosion, lot L11), ou null si
## le chemin GDScript doit être utilisé (bibliothèque absente, ancienne
## bibliothèque sans cette classe, ou chemin natif désactivé).
static func hydrology() -> Object:
	admin()
	return _hydrology if _enabled else null


static func is_available() -> bool:
	return admin() != null


## Active ou désactive le chemin natif pour la suite du processus.
static func set_enabled(enabled: bool) -> void:
	_enabled = enabled
