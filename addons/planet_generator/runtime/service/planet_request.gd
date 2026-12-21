class_name PGPlanetRequest
extends RefCounted

## Lot L18 : poignée d'une demande faite à PGPlanetCache (planète complète ou
## aperçu). La demande vit tant qu'elle n'est ni terminée ni annulée ; plusieurs
## demandes sur le même descripteur partagent une seule génération.

signal progress(phase: String, ratio: float)
## Émis quand le résultat est prêt : un PGPlanetCacheEntry (planète) ou un
## PGPlanetPreview (aperçu).
signal completed(result: Variant)
signal failed(error: Dictionary)
signal cancelled(reason: String)
signal finished(request: PGPlanetRequest)

enum State { QUEUED, RUNNING, COMPLETED, FAILED, CANCELLED }
enum Kind { PLANET, PREVIEW }

var id: int = 0
var kind: int = Kind.PLANET
var descriptor: PGPlanetDescriptor = null
var layers: PackedStringArray = PackedStringArray()
## Tuiles demandées (planètes tuilées) : chargées en mémoire avec la planète.
var tiles: Array[Vector2i] = []
var state: int = State.QUEUED
var result: Variant = null
var error: Dictionary = {}
var cancel_reason: String = ""
var current_phase: String = "queued"
var progress_ratio: float = 0.0
## Statut du contrôle de version (voir PGPlanetDescriptor.check_version()).
var version_info: Dictionary = {}

var _priority: float = 0.0
var _cache: Object = null  # PGPlanetCache ; évite une référence circulaire de type


func get_priority() -> float:
	return _priority


## Change la priorité d'une demande en attente (le joueur s'approche : valeur
## plus grande). Sans effet sur une génération déjà démarrée.
func set_priority(value: float) -> void:
	if is_done():
		return
	_priority = value
	if _cache != null:
		_cache._on_priority_changed(self)


## Annule la demande. Si c'était la dernière demande de sa génération, la
## génération en attente est retirée de la file ; si elle tourne, elle est
## interrompue au prochain point de contrôle et ses ressources GPU sont libérées.
func cancel(reason: String = "user") -> void:
	if is_done():
		return
	if _cache != null:
		_cache._cancel_request(self, reason)
	else:
		_finish_cancelled(reason)


func is_done() -> bool:
	return state in [State.COMPLETED, State.FAILED, State.CANCELLED]


func succeeded() -> bool:
	return state == State.COMPLETED


func wait_for_result() -> Variant:
	if not is_done():
		await finished
	return result


func _update_progress(phase: String, ratio: float) -> void:
	if is_done():
		return
	current_phase = phase
	progress_ratio = clampf(ratio, 0.0, 1.0)
	emit_signal("progress", phase, progress_ratio)


func _finish_completed(value: Variant) -> void:
	if is_done():
		return
	result = value
	state = State.COMPLETED
	current_phase = "complete"
	progress_ratio = 1.0
	emit_signal("progress", current_phase, 1.0)
	emit_signal("completed", value)
	emit_signal("finished", self)


func _finish_failed(value: Dictionary) -> void:
	if is_done():
		return
	error = value.duplicate(true)
	state = State.FAILED
	emit_signal("failed", error)
	emit_signal("finished", self)


func _finish_cancelled(reason: String) -> void:
	if is_done():
		return
	cancel_reason = reason
	state = State.CANCELLED
	emit_signal("cancelled", reason)
	emit_signal("finished", self)
