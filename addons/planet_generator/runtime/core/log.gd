extends RefCounted
class_name PGLog

## Journal à niveaux du générateur, partagé par le standalone et l'add-on.
##
## Niveaux, du plus au moins sévère : ERROR, WARNING, INFO, DEBUG. Un message
## n'est émis que si son niveau est inférieur ou égal au niveau courant.
## Les erreurs passent par push_error() et les avertissements par
## push_warning(), pour rester visibles dans le débogueur de l'éditeur ; les
## niveaux INFO et DEBUG utilisent print().
##
## Le niveau se règle, par ordre de priorité :
## 1. par set_level() (par exemple depuis PlanetGeneratorService) ;
## 2. par la variable d'environnement PG_LOG_LEVEL (CI, diagnostic ponctuel) ;
## 3. par le réglage de projet `planet_generator/logging/level` ;
## 4. sinon WARNING, valeur par défaut de l'add-on, qui reste silencieux
##    dans les projets hôtes. Le standalone règle INFO dans son project.godot.
##
## Toutes les fonctions sont statiques et sûres depuis le thread de travail GPU.

enum Level { ERROR = 0, WARNING = 1, INFO = 2, DEBUG = 3 }

const SETTING_PATH := "planet_generator/logging/level"
const ENV_VARIABLE := "PG_LOG_LEVEL"
const DEFAULT_LEVEL := Level.WARNING
const _LEVEL_NAMES := ["error", "warning", "info", "debug"]

static var _level: int = -1


## Niveau courant (résolu au premier appel puis mis en cache).
static func get_level() -> int:
	if _level < 0:
		_level = _resolve_initial_level()
	return _level


## Force le niveau. Accepte une valeur de Level ou son nom ("info", "debug"...).
static func set_level(level: Variant) -> void:
	var parsed := parse_level(level)
	if parsed >= 0:
		_level = parsed
	else:
		push_warning("[PGLog] Niveau de journal inconnu : %s" % str(level))


## Revient au niveau défini par l'environnement ou le projet.
static func reset_level() -> void:
	_level = -1


static func get_level_name() -> String:
	return _LEVEL_NAMES[get_level()]


static func is_enabled(level: int) -> bool:
	return level <= get_level()


static func error(message: String, tag: String = "") -> void:
	# Les erreurs ne sont jamais filtrées.
	push_error(_format(message, tag))


static func warn(message: String, tag: String = "") -> void:
	if is_enabled(Level.WARNING):
		push_warning(_format(message, tag))


static func info(message: String, tag: String = "") -> void:
	if is_enabled(Level.INFO):
		print(_format(message, tag))


static func debug(message: String, tag: String = "") -> void:
	if is_enabled(Level.DEBUG):
		print(_format(message, tag))


## Convertit un entier ou un nom de niveau ; renvoie -1 si la valeur est invalide.
static func parse_level(level: Variant) -> int:
	if level is int:
		return int(level) if int(level) >= Level.ERROR and int(level) <= Level.DEBUG else -1
	var text := str(level).strip_edges().to_lower()
	match text:
		"error", "erreur":
			return Level.ERROR
		"warning", "warn", "avertissement":
			return Level.WARNING
		"info":
			return Level.INFO
		"debug":
			return Level.DEBUG
	if text.is_valid_int():
		return parse_level(text.to_int())
	return -1


static func _resolve_initial_level() -> int:
	var from_env := OS.get_environment(ENV_VARIABLE)
	if not from_env.is_empty():
		var parsed_env := parse_level(from_env)
		if parsed_env >= 0:
			return parsed_env
	if ProjectSettings.has_setting(SETTING_PATH):
		var parsed_setting := parse_level(ProjectSettings.get_setting(SETTING_PATH))
		if parsed_setting >= 0:
			return parsed_setting
	return DEFAULT_LEVEL


static func _format(message: String, tag: String) -> String:
	if tag.is_empty():
		return message
	return "[%s] %s" % [tag, message]
