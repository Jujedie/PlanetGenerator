class_name PGPlanetCache
extends Node

## Lot L18 : génération de planètes à la demande, sans les stocker.
##
## Un jeu garde seulement des PGPlanetDescriptor (graine + paramètres, ~1,5 Ko
## chacun). Quand le joueur s'approche d'une planète, le jeu appelle
## request_planet() : le cache génère la planète en arrière-plan (un seul calcul
## GPU à la fois, file de priorité), ne garde en mémoire que les couches de jeu
## demandées, et évince les planètes les moins récemment utilisées dès que le
## budget mémoire est atteint. Les aperçus 512×256 (request_preview()) restent
## en mémoire pour toutes les planètes connues, pour les vues galaxie et système.
##
## Garanties :
##  - un même descripteur redonne les mêmes couches à l'octet, quels que soient
##    l'ordre des requêtes, les couches demandées en même temps et l'état du
##    cache (mémoire, disque ou génération) ;
##  - la mémoire des planètes complètes ne dépasse pas `memory_budget_bytes`,
##    sauf pour une unique planète plus grosse que le budget ;
##  - une demande annulée sort de la file, ou interrompt la génération en cours
##    (libération des ressources GPU par le pipeline) ;
##  - un descripteur issu d'un générateur aux sorties différentes est signalé
##    (signal version_mismatch ; option `reject_outdated`).
##
## Les planètes tuilées (rayon au-delà de l'enveloppe monolithique, ~1630 km)
## passent par le pipeline tuilé : le jeu de données reste sur disque et seules
## les tuiles demandées sont chargées.
##
## Le cache appartient à PlanetGeneratorServiceRuntime (autoload) :
## `PlanetGeneratorService.get_runtime().request_planet(...)`. Il peut aussi
## s'utiliser seul (add_child + attach_runtime), par exemple dans un test.

signal planet_ready(request: PGPlanetRequest, entry: PGPlanetCacheEntry)
signal preview_ready(descriptor_id: String, preview: PGPlanetPreview)
signal request_failed(request: PGPlanetRequest, error: Dictionary)
signal request_cancelled(request: PGPlanetRequest, reason: String)
signal planet_evicted(descriptor_id: String, reason: String)
## Émis quand un descripteur ne donnerait plus la même planète (voir
## PGPlanetDescriptor.check_version()).
signal version_mismatch(descriptor: PGPlanetDescriptor, info: Dictionary)
signal queue_changed(queued_count: int, active_descriptor_id: String)
## Lot L16 : tuiles à 1 km² d'une géante gazeuse prêtes (voir request_gas_giant_tiles()).
signal gas_giant_ready(request: PGPlanetRequest, field: PGGasGiantField)

const DEFAULT_MEMORY_BUDGET_BYTES := 256 * 1024 * 1024
const DEFAULT_DISK_BUDGET_BYTES := 4 * 1024 * 1024 * 1024
const DEFAULT_TEMP_ROOT := "user://planet_generator/cache_tmp"
const DEFAULT_DISK_ROOT := "user://planet_generator/cache"
const META_FILE := "cache_meta.json"
const META_VERSION := 1
## Priorité des aperçus lancés automatiquement après une planète complète.
const AUTO_PREVIEW_PRIORITY := -1000.0
## Raison transmise au service pour interrompre une génération : le service ne
## traite sans message d'erreur que ses raisons connues (user, cleanup...).
const JOB_CANCEL_REASON := "user"

enum WorkState { QUEUED, RUNNING, LOADING, DONE }

## Genre de travail des géantes gazeuses à 1 km² (lot L16) : champ atmosphérique
## grossier + tuiles, calculés sur le worker GPU. Distinct de
## PGPlanetRequest.Kind.PLANET (0) et PREVIEW (1).
const WORK_GAS := 2
## Budget mémoire des géantes gazeuses à 1 km² (champ grossier ~40 Mo + tuiles).
const DEFAULT_GAS_GIANT_BUDGET_BYTES := 256 * 1024 * 1024

## Budget mémoire des planètes complètes (couches + tuiles), en octets.
var memory_budget_bytes: int = DEFAULT_MEMORY_BUDGET_BYTES
## Cache disque : les sorties générées restent sur disque (réduites aux couches
## demandées) et servent de deuxième niveau avant de relancer le GPU.
var disk_cache_enabled: bool = false
var disk_cache_root: String = DEFAULT_DISK_ROOT
var disk_budget_bytes: int = DEFAULT_DISK_BUDGET_BYTES
## Quand une planète complète est chargée et qu'on ne connaît pas son aperçu,
## lance l'aperçu en arrière-plan (priorité la plus basse).
var auto_preview: bool = true
## Taille des tuiles des planètes tuilées (0 = défaut du générateur).
var tile_size: int = 0
## Réservé aux tests : génère par le pipeline tuilé même sous l'enveloppe
## monolithique. La planète obtenue est alors différente de la monolithique :
## le cache la range sous une autre clé.
var force_tiled_generation: bool = false
## Fabrique de générations pour les tests sans GPU. Signature :
## func(descriptor, kind, layers, overrides, output_dir) -> objet avec les
## signaux de PlanetGenerationJob et une méthode cancel(reason).
var generation_backend: Callable = Callable()

## Budget mémoire des géantes gazeuses à 1 km² (champs grossiers et tuiles).
var gas_giant_budget_bytes: int = DEFAULT_GAS_GIANT_BUDGET_BYTES
## Paramètres ajoutés à ceux des descripteurs de géantes (tests : largeur du
## champ grossier, taille de tuile). Hors usage normal.
var gas_giant_overrides: Dictionary = {}

var _runtime: Node = null
var _gas_fields: Dictionary = {}       # id -> PGGasGiantField
var _gas_lru: Array[String] = []       # ids, le plus ancien en premier
var _entries: Dictionary = {}          # clé -> PGPlanetCacheEntry
var _lru: Array[String] = []           # clés, la plus ancienne en premier
var _previews: Dictionary = {}         # id -> PGPlanetPreview
var _works: Dictionary = {}            # clé de travail -> work (Dictionary)
var _queue: Array = []                 # works en attente
var _active_work: Dictionary = {}      # work dont le GPU tourne
var _request_counter: int = 0
var _work_counter: int = 0
var _temp_root: String = ""
var _disk_mutex: Mutex = Mutex.new()
var _shutting_down: bool = false
var _stats: Dictionary = {"generated": 0, "memory_hits": 0, "disk_hits": 0, "evicted": 0,
		"cancelled": 0, "failed": 0}
var last_generation_stats: Array = []


func attach_runtime(runtime: Node) -> void:
	_runtime = runtime


func _exit_tree() -> void:
	shutdown()


# ---------------------------------------------------------------------------
# API publique
# ---------------------------------------------------------------------------

## Demande une planète. `layers` : couches de jeu à garder en mémoire (voir
## PGPlanetCacheEntry.CATALOG ; par défaut couleur, altitude, eau, biomes).
## `priority` : plus grand = plus urgent (la planète dont le joueur s'approche).
## `options` : "tiles" (Array[Vector2i], planètes tuilées : tuiles à charger),
## "reject_outdated" (bool : échoue au lieu de générer une autre planète),
## "with_preview" (bool, défaut auto_preview).
func request_planet(descriptor: PGPlanetDescriptor,
		layers: Variant = PGPlanetCacheEntry.DEFAULT_LAYERS,
		priority: float = 0.0, options: Dictionary = {}) -> PGPlanetRequest:
	var request := _new_request(descriptor, PGPlanetRequest.Kind.PLANET, priority)
	request.layers = PGPlanetCacheEntry.normalize_layers(layers)
	for tile_value in options.get("tiles", []):
		if tile_value is Vector2i:
			request.tiles.append(tile_value)
	request.set_meta("with_preview", bool(options.get("with_preview", auto_preview)))
	_submit(request, bool(options.get("reject_outdated", false)))
	return request


## Demande l'aperçu 512×256 d'une planète. Il est produit par une passe
## grossière du générateur (bien plus rapide que la planète complète au-delà de
## ~150 km de rayon) et gardé pour toutes les planètes connues.
func request_preview(descriptor: PGPlanetDescriptor, priority: float = 0.0,
		options: Dictionary = {}) -> PGPlanetRequest:
	var request := _new_request(descriptor, PGPlanetRequest.Kind.PREVIEW, priority)
	request.layers = PGPlanetCacheEntry.normalize_layers(["color", "altitude", "water"])
	_submit(request, bool(options.get("reject_outdated", false)))
	return request


## Lot L16 : demande des tuiles à 1 km² d'une géante gazeuse à rayon réaliste
## (descripteur pour lequel uses_atmospheric_tiles() est vrai). `tiles` : tuiles
## de la grille de tuiles du champ (côté PGGasGiantAtmosphere.DEFAULT_TILE_SIZE,
## voir PGGasGiantField.get_tile_grid() ; une tuile couvre 1024 × 1024 km).
## La demande se résout avec un PGGasGiantField dont get_tile() renvoie les
## images RGBA8. Le champ grossier est calculé une seule fois par géante ; chaque
## tuile ne coûte ensuite que quelques secondes au pire (quelques millisecondes
## sur un vrai GPU) et sort identique quel que soit l'ordre des requêtes.
## `options` : "reject_outdated" (bool).
func request_gas_giant_tiles(descriptor: PGPlanetDescriptor, tiles: Array = [],
		priority: float = 0.0, options: Dictionary = {}) -> PGPlanetRequest:
	var request := _new_request(descriptor, PGPlanetRequest.Kind.PLANET, priority)
	request.set_meta("gas_tiles", true)
	for tile_value in tiles:
		if tile_value is Vector2i:
			request.tiles.append(tile_value)
	_submit(request, bool(options.get("reject_outdated", false)))
	return request


## Géante à 1 km² en mémoire (sans lancer de calcul), ou null.
func get_gas_giant(descriptor: Variant) -> PGGasGiantField:
	var id := _id_of(descriptor)
	var field := _gas_fields.get(id) as PGGasGiantField
	if field != null:
		_touch_gas(id)
	return field


func has_gas_giant(descriptor: Variant) -> bool:
	return _gas_fields.has(_id_of(descriptor))


## Vide les géantes à 1 km² en mémoire (celles sans calcul en cours ni épinglées).
func clear_gas_giants() -> void:
	for id in _gas_lru.duplicate():
		var field := _gas_fields.get(id) as PGGasGiantField
		if field != null and field.pin_count == 0 and not _works.has("%s|gas" % id):
			_evict_gas(id, "clear")


## Mémoire occupée par les géantes à 1 km² (champs grossiers et tuiles).
func gas_giant_memory_bytes() -> int:
	var total := 0
	for field_value in _gas_fields.values():
		total += (field_value as PGGasGiantField).memory_bytes()
	return total


## Planète en mémoire (sans lancer de génération), ou null. Compte comme un
## usage pour l'éviction LRU.
func get_planet(descriptor: Variant) -> PGPlanetCacheEntry:
	var key := _entry_key(_id_of(descriptor))
	var entry := _entries.get(key) as PGPlanetCacheEntry
	if entry != null:
		_touch(key)
	return entry


func has_planet(descriptor: Variant) -> bool:
	return _entries.has(_entry_key(_id_of(descriptor)))


func get_preview(descriptor: Variant) -> PGPlanetPreview:
	var id := _id_of(descriptor)
	var preview := _previews.get(id) as PGPlanetPreview
	if preview == null and disk_cache_enabled:
		preview = _load_preview_from_disk(id)
		if preview != null:
			_previews[id] = preview
	return preview


func has_preview(descriptor: Variant) -> bool:
	return get_preview(descriptor) != null


## Empêche l'éviction d'une planète (celle où se trouve le joueur).
func pin(entry: PGPlanetCacheEntry) -> void:
	if entry != null:
		entry.pin_count += 1


func unpin(entry: PGPlanetCacheEntry) -> void:
	if entry != null and entry.pin_count > 0:
		entry.pin_count -= 1
		_enforce_memory_budget()


func set_memory_budget(bytes: int) -> void:
	memory_budget_bytes = maxi(bytes, 0)
	_enforce_memory_budget()


## Active le cache disque. Reprend les sorties déjà présentes dans `root`.
func configure_disk_cache(root: String = DEFAULT_DISK_ROOT,
		budget_bytes: int = DEFAULT_DISK_BUDGET_BYTES) -> void:
	disk_cache_enabled = true
	disk_cache_root = root.simplify_path()
	disk_budget_bytes = budget_bytes
	DirAccess.make_dir_recursive_absolute(disk_cache_root)


func disable_disk_cache() -> void:
	disk_cache_enabled = false


func evict(descriptor: Variant, reason: String = "manual") -> bool:
	var key := _entry_key(_id_of(descriptor))
	var entry := _entries.get(key) as PGPlanetCacheEntry
	if entry == null or entry.pin_count > 0:
		return false
	_evict_key(key, reason)
	return true


## Vide les planètes en mémoire (les aperçus restent).
func clear_planets() -> void:
	for key in _lru.duplicate():
		var entry := _entries.get(key) as PGPlanetCacheEntry
		if entry != null and entry.pin_count == 0:
			_evict_key(key, "clear")


func memory_used_bytes() -> int:
	var total := 0
	for entry_value in _entries.values():
		total += (entry_value as PGPlanetCacheEntry).memory_bytes()
	return total


func preview_memory_bytes() -> int:
	var total := 0
	for preview_value in _previews.values():
		total += (preview_value as PGPlanetPreview).memory_bytes()
	return total


func preview_count() -> int:
	return _previews.size()


func planet_count() -> int:
	return _entries.size()


func cached_ids() -> PackedStringArray:
	var ids := PackedStringArray()
	for key in _lru:
		ids.append((_entries[key] as PGPlanetCacheEntry).id)
	return ids


func queued_count() -> int:
	return _queue.size()


func active_descriptor_id() -> String:
	return str(_active_work.get("id", ""))


func get_stats() -> Dictionary:
	var result := _stats.duplicate()
	result["memory_used_bytes"] = memory_used_bytes()
	result["memory_budget_bytes"] = memory_budget_bytes
	result["planets"] = _entries.size()
	result["previews"] = _previews.size()
	result["preview_bytes"] = preview_memory_bytes()
	result["gas_giants"] = _gas_fields.size()
	result["gas_giant_bytes"] = gas_giant_memory_bytes()
	result["queued"] = _queue.size()
	return result


## Annule toutes les demandes en attente ou en cours.
func cancel_all(reason: String = "cancel_all") -> void:
	var all_requests: Array = []
	for work_value in _works.values():
		var work := work_value as Dictionary
		all_requests.append_array(work["requests"])
		all_requests.append_array(work["followups"])
	for request_value in all_requests:
		(request_value as PGPlanetRequest).cancel(reason)


func shutdown() -> void:
	if _shutting_down:
		return
	_shutting_down = true
	cancel_all("service_shutdown")
	for work_value in _works.values():
		var pending := work_value as Dictionary
		if pending.has("task"):
			WorkerThreadPool.wait_for_task_completion(int(pending["task"]))
			pending.erase("task")
	for key in _lru.duplicate():
		_evict_key(key, "shutdown")
	for gas_id in _gas_lru.duplicate():
		_evict_gas(gas_id, "shutdown")
	if not disk_cache_enabled and not _temp_root.is_empty():
		_remove_tree(_temp_root)
	_shutting_down = false


## Résolution de la grille de l'aperçu : (facteur de grossissement, grille de
## simulation). Au facteur 1 l'aperçu est une réduction de la planète complète.
static func preview_grid(descriptor: PGPlanetDescriptor) -> Dictionary:
	var canonical := descriptor.get_grid_dimensions()
	var factor := maxi(1, int(round(float(canonical.x) / float(PGPlanetPreview.WIDTH))))
	var layout := PGPlanetGridContract.coarse_detail_layout(descriptor.get_planet_radius_km(), factor)
	return {"factor": factor, "dimensions": layout["macro_dimensions"], "layout": layout}


# ---------------------------------------------------------------------------
# Soumission des demandes
# ---------------------------------------------------------------------------

func _new_request(descriptor: PGPlanetDescriptor, kind: int, priority: float) -> PGPlanetRequest:
	var request := PGPlanetRequest.new()
	_request_counter += 1
	request.id = _request_counter
	request.kind = kind
	request.descriptor = descriptor
	request._priority = priority
	request._cache = self
	return request


func _submit(request: PGPlanetRequest, reject_outdated: bool) -> void:
	var descriptor := request.descriptor
	if descriptor == null or _shutting_down:
		_fail_deferred(request, {"code": "invalid_request", "message": "Descripteur manquant ou cache arrêté."})
		return
	var validation := descriptor.validate()
	if not bool(validation.get("ok", false)):
		_fail_deferred(request, {"code": "invalid_descriptor", "message": "Le descripteur ne compile pas.",
				"errors": validation.get("errors", [])})
		return
	request.version_info = descriptor.check_version()
	if not bool(request.version_info.get("compatible", true)):
		emit_signal("version_mismatch", descriptor, request.version_info)
		if reject_outdated:
			_fail_deferred(request, {"code": "descriptor_outdated",
					"message": str(request.version_info.get("message", "")), "version": request.version_info})
			return
	_route(request)


## Chemin d'une demande : mémoire, aperçu connu, disque, ou file de génération.
func _route(request: PGPlanetRequest) -> void:
	var id := request.descriptor.get_id()
	if request.descriptor.uses_atmospheric_tiles():
		_route_gas(request)
		return
	if request.has_meta("gas_tiles"):
		_fail_deferred(request, {"code": "not_atmospheric",
				"message": "Ce descripteur n'est pas une géante gazeuse à rayon réaliste (rayon d'environ 1630 km et plus)."})
		return
	if request.kind == PGPlanetRequest.Kind.PREVIEW:
		var known := get_preview(id)
		if known != null:
			_stats["memory_hits"] += 1
			call_deferred("_resolve", request, known)
			return
		var planet_key := _entry_key(id)
		var cached := _entries.get(planet_key) as PGPlanetCacheEntry
		if cached != null and int(preview_grid(request.descriptor)["factor"]) == 1 \
				and _preview_from_entry(cached) != null:
			call_deferred("_resolve", request, _previews[id])
			return
	else:
		var key := _entry_key(id)
		var entry := _entries.get(key) as PGPlanetCacheEntry
		if entry != null and _entry_satisfies(entry, request):
			_touch(key)
			_stats["memory_hits"] += 1
			if _tiles_ready(entry, request):
				call_deferred("_resolve", request, entry)
			else:
				_start_tile_load(entry, request)
			return
	_attach_or_create_work(request)


func _entry_satisfies(entry: PGPlanetCacheEntry, request: PGPlanetRequest) -> bool:
	for layer in request.layers:
		if entry.layers.has(layer) or entry.missing_layers.has(layer):
			continue
		if entry.tiled and entry.has_layer(layer):
			continue
		return false
	return true


func _tiles_ready(entry: PGPlanetCacheEntry, request: PGPlanetRequest) -> bool:
	if not entry.tiled:
		return true
	for tile in request.tiles:
		for layer in request.layers:
			if entry.has_layer(layer) and not entry.is_tile_loaded(layer, tile):
				return false
	return true


func _attach_or_create_work(request: PGPlanetRequest) -> void:
	var id := request.descriptor.get_id()
	var wants_planet := request.kind == PGPlanetRequest.Kind.PLANET
	var preview_as_planet := (not wants_planet) and int(preview_grid(request.descriptor)["factor"]) == 1
	var work_kind: int = PGPlanetRequest.Kind.PLANET if (wants_planet or preview_as_planet) else PGPlanetRequest.Kind.PREVIEW
	var key := "%s|%d" % [_entry_key(id), work_kind]
	var work := _works.get(key, {}) as Dictionary
	if not work.is_empty():
		if work["state"] == WorkState.QUEUED:
			_merge_into_work(work, request)
			request.state = PGPlanetRequest.State.QUEUED
			_emit_queue_changed()
			return
		if work["state"] == WorkState.RUNNING and not bool(work["cancelling"]) \
				and _work_covers(work, request):
			_merge_into_work(work, request)
			request.state = PGPlanetRequest.State.RUNNING
			return
		(work["followups"] as Array).append(request)
		return
	# Cache disque : relecture sans GPU.
	if disk_cache_enabled and wants_planet and _disk_has(id, request):
		_start_disk_load(request)
		return
	work = _new_work(key, work_kind, request)
	var previous := _entries.get(_entry_key(id)) as PGPlanetCacheEntry
	if previous != null and work_kind == PGPlanetRequest.Kind.PLANET and not previous.tiled:
		# Régénération plus large : garde aussi les couches déjà en mémoire.
		var merged: PackedStringArray = work["layers"]
		for layer in previous.layers.keys():
			if not merged.has(str(layer)):
				merged.append(str(layer))
		var merged_sorted: Array = Array(merged)
		merged_sorted.sort()
		work["layers"] = PackedStringArray(merged_sorted)
	_works[key] = work
	_queue.append(work)
	_emit_queue_changed()
	_pump()


func _new_work(key: String, work_kind: int, request: PGPlanetRequest) -> Dictionary:
	_work_counter += 1
	var work := {
		"key": key,
		"id": request.descriptor.get_id(),
		"descriptor": request.descriptor,
		"kind": work_kind,
		"layers": PackedStringArray(),
		"tiles": [],
		"requests": [],
		"followups": [],
		"state": WorkState.QUEUED,
		"priority": request._priority,
		"seq": _work_counter,
		"job": null,
		"cancelling": false,
		"discard": false,
		"started_msec": 0,
		"dir": "",
	}
	_merge_into_work(work, request)
	return work


func _merge_into_work(work: Dictionary, request: PGPlanetRequest) -> void:
	(work["requests"] as Array).append(request)
	var layers: PackedStringArray = work["layers"]
	var wanted := request.layers
	if int(work["kind"]) == PGPlanetRequest.Kind.PLANET and request.kind == PGPlanetRequest.Kind.PREVIEW:
		wanted = PGPlanetCacheEntry.normalize_layers(["color", "altitude", "water"])
	for layer in wanted:
		if not layers.has(layer):
			layers.append(layer)
	var sorted: Array = Array(layers)
	sorted.sort()
	work["layers"] = PackedStringArray(sorted)
	for tile in request.tiles:
		if not (work["tiles"] as Array).has(tile):
			(work["tiles"] as Array).append(tile)
	work["priority"] = maxf(float(work["priority"]), request._priority)
	if request.kind == PGPlanetRequest.Kind.PLANET and bool(request.get_meta("with_preview", false)):
		work["with_preview"] = true


func _work_covers(work: Dictionary, request: PGPlanetRequest) -> bool:
	var layers: PackedStringArray = work["layers"]
	for layer in request.layers:
		if not layers.has(layer):
			return false
	for tile in request.tiles:
		if not (work["tiles"] as Array).has(tile):
			return false
	return true


func _on_priority_changed(request: PGPlanetRequest) -> void:
	for work_value in _works.values():
		var work := work_value as Dictionary
		if (work["requests"] as Array).has(request):
			var best := -INF
			for other in work["requests"]:
				best = maxf(best, (other as PGPlanetRequest)._priority)
			work["priority"] = best
	_emit_queue_changed()


# ---------------------------------------------------------------------------
# File de génération (un seul calcul GPU à la fois)
# ---------------------------------------------------------------------------

func _pump() -> void:
	if _shutting_down or not _active_work.is_empty() or _queue.is_empty():
		return
	var best_index := 0
	for index in range(1, _queue.size()):
		var candidate := _queue[index] as Dictionary
		var best := _queue[best_index] as Dictionary
		if float(candidate["priority"]) > float(best["priority"]) \
				or (float(candidate["priority"]) == float(best["priority"]) and int(candidate["seq"]) < int(best["seq"])):
			best_index = index
	var work := _queue[best_index] as Dictionary
	_queue.remove_at(best_index)
	_start_work(work)


func _start_work(work: Dictionary) -> void:
	if int(work["kind"]) == WORK_GAS:
		_start_gas_work(work)
		return
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	work["state"] = WorkState.RUNNING
	work["started_msec"] = Time.get_ticks_msec()
	work["dir"] = _work_directory(work)
	_remove_tree(str(work["dir"]))
	DirAccess.make_dir_recursive_absolute(str(work["dir"]))
	_active_work = work
	for request_value in work["requests"]:
		(request_value as PGPlanetRequest).state = PGPlanetRequest.State.RUNNING
	if int(work["kind"]) == PGPlanetRequest.Kind.PLANET and not descriptor.uses_tiled_pipeline():
		# Libère la place avant le calcul : la planète chargée ne fait jamais
		# dépasser le budget, même un court instant.
		_ensure_room_for(PGPlanetCacheEntry.estimate_bytes(descriptor.get_grid_dimensions(), work["layers"]),
				_entry_key(str(work["id"])))

	var overrides := _generation_overrides(work)
	var job: Object = null
	if generation_backend.is_valid():
		job = generation_backend.call(descriptor, work["kind"], work["layers"], overrides, work["dir"])
	else:
		var runtime := _get_runtime()
		if runtime != null:
			job = runtime.generate_planet(_build_spec(work), str(work["dir"]), true, overrides)
	if job == null:
		_active_work = {}
		_finish_work_failed(work, {"code": "generation_not_started",
				"message": "Service runtime indisponible ou génération refusée."})
		_pump()
		return
	work["job"] = job
	job.progress.connect(_on_job_progress.bind(work))
	job.completed.connect(_on_job_completed.bind(work))
	job.failed.connect(_on_job_failed.bind(work))
	job.cancelled.connect(_on_job_cancelled.bind(work))
	_emit_queue_changed()
	if bool(work["cancelling"]):
		job.cancel(JOB_CANCEL_REASON)


func _build_spec(work: Dictionary) -> PlanetGenerationSpec:
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	var spec := descriptor.to_spec()
	spec.runtime_profile = PlanetGenerationSpec.PROFILE_RUNTIME
	spec.export_preset = "custom"
	var keys: Array[String] = []
	var runtime_layers: Array[String] = []
	for layer in work["layers"]:
		var source: Dictionary = PGPlanetCacheEntry.CATALOG[layer]
		if source.has("export"):
			keys.append(str(source["export"]))
		else:
			runtime_layers.append(str(source["runtime"]))
	spec.export_enabled_keys = keys
	spec.export_runtime_query_data = not runtime_layers.is_empty()
	# Les régions et les ressources ne sont jamais gardées : ne pas les simuler.
	spec.runtime_query_layers = runtime_layers
	spec.run_integrity_checks = false
	spec.export_cartographic_map = false
	spec.export_grid_overlay = false
	spec.output_mode = PlanetGenerationSpec.OUTPUT_EXACT_DIRECTORY
	spec.output_root = str(work["dir"])
	spec.experimental_tiled_generation = force_tiled_generation and int(work["kind"]) == PGPlanetRequest.Kind.PLANET
	return spec


## Paramètres de génération modifiés par rapport à la compilation du spec :
## planète tuilée (taille de tuile, pas d'aperçu grossier inutile) ou passe
## grossière de l'aperçu.
func _generation_overrides(work: Dictionary) -> Dictionary:
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	var overrides := {}
	if int(work["kind"]) == PGPlanetRequest.Kind.PLANET:
		if descriptor.uses_tiled_pipeline() or force_tiled_generation:
			overrides["tiled_export_preview"] = false
			if tile_size > 0:
				overrides["tile_size"] = tile_size
		return overrides
	var grid := preview_grid(descriptor)
	var compiled := _build_spec(work).compile()
	if not bool(compiled.get("ok", false)):
		return overrides
	var params: Dictionary = compiled["params"]
	var macro := PGTiledGlobalSimulationPipeline.macro_parameters(params, grid["layout"])
	for key in macro.keys():
		if not params.has(key) or params[key] != macro[key]:
			overrides[key] = macro[key]
	return overrides


func _get_runtime() -> Node:
	if _runtime != null:
		return _runtime
	if PlanetGeneratorService.is_runtime_available():
		_runtime = PlanetGeneratorService.get_runtime()
	return _runtime


func _on_job_progress(phase: String, _completed: int, _total: int, ratio: float, work: Dictionary) -> void:
	for request_value in work["requests"]:
		(request_value as PGPlanetRequest)._update_progress(phase, ratio * 0.9)


func _on_job_completed(result: Variant, work: Dictionary) -> void:
	if _active_work.get("key", "") == work["key"]:
		_active_work = {}
	work["generation_ms"] = Time.get_ticks_msec() - int(work["started_msec"])
	if bool(work["cancelling"]) and (work["requests"] as Array).is_empty():
		work["discard"] = true
	work["state"] = WorkState.LOADING
	work["job"] = null
	_pump()
	_spawn_load(work, str(work["dir"]), false)


func _on_job_failed(error: Dictionary, work: Dictionary) -> void:
	if _active_work.get("key", "") == work["key"]:
		_active_work = {}
	_remove_tree(str(work["dir"]))
	_finish_work_failed(work, error)
	_pump()


func _on_job_cancelled(reason: String, work: Dictionary) -> void:
	if _active_work.get("key", "") == work["key"]:
		_active_work = {}
	_remove_tree(str(work["dir"]))
	_stats["cancelled"] += 1
	work["state"] = WorkState.DONE
	_works.erase(work["key"])
	# Les demandes encore attachées (annulation générale du service) sont annulées.
	for request_value in (work["requests"] as Array).duplicate():
		var request := request_value as PGPlanetRequest
		request._finish_cancelled(reason)
		emit_signal("request_cancelled", request, reason)
	_reroute_followups(work)
	_emit_queue_changed()
	_pump()


func _work_directory(work: Dictionary) -> String:
	var suffix := "" if int(work["kind"]) == PGPlanetRequest.Kind.PLANET else "_preview"
	return _cache_root().path_join("%s%s" % [_entry_key(str(work["id"])), suffix])


func _cache_root() -> String:
	if disk_cache_enabled:
		return disk_cache_root
	if _temp_root.is_empty():
		_temp_root = DEFAULT_TEMP_ROOT.path_join("%d_%d" % [OS.get_process_id(), Time.get_ticks_usec()])
		DirAccess.make_dir_recursive_absolute(_temp_root)
	return _temp_root


# ---------------------------------------------------------------------------
# Chargement des couches (threads de travail)
# ---------------------------------------------------------------------------

func _spawn_load(work: Dictionary, directory: String, from_disk: bool) -> void:
	# Les noms protégés de l'éviction disque sont lus ici, sur le thread principal.
	var task := _load_task.bind(work, directory, from_disk, disk_cache_enabled, _protected_directory_names())
	# La clé existe avant le lancement : l'ajouter ensuite réorganisait le
	# dictionnaire pendant que le thread de travail le lisait (chargement perdu).
	work["task"] = -1
	work["task"] = WorkerThreadPool.add_task(task, false, "PGPlanetCache.load")


func _load_task(work: Dictionary, directory: String, from_disk: bool, persist: bool,
		protected: PackedStringArray) -> void:
	var started := Time.get_ticks_msec()
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	var layer_names: PackedStringArray = work["layers"]
	var payload := {"ok": false, "from_disk": from_disk}
	var is_planet := int(work["kind"]) == PGPlanetRequest.Kind.PLANET
	if is_planet:
		var entry := PGPlanetCacheEntry.new()
		entry.descriptor = descriptor
		entry.id = descriptor.get_id()
		entry.sea_level_m = float(descriptor.values.get("sea_level", 0.0))
		var tiled_root := directory.path_join("tiled_dataset")
		var tiled_manifest_path := tiled_root.path_join("tiled_planet_manifest.json")
		if FileAccess.file_exists(tiled_manifest_path):
			var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(tiled_manifest_path))
			if parsed is Dictionary:
				var grid: Dictionary = (parsed as Dictionary).get("grid", {})
				var size_value: Array = grid.get("dimensions", [0, 0])
				entry.configure_tiled(tiled_root, Vector2i(int(size_value[0]), int(size_value[1])),
						int(grid.get("tile_size", PGPlanetGridContract.DEFAULT_TILE_SIZE)))
				for layer in layer_names:
					if not (PGPlanetCacheEntry.CATALOG[layer] as Dictionary).has("tile"):
						entry.missing_layers.append(layer)
				for tile in work["tiles"]:
					for layer in layer_names:
						if not entry.missing_layers.has(layer):
							entry.load_tile_blocking(layer, tile)
				payload["ok"] = entry.dimensions.x > 0
		else:
			var manifest := PGPlanetCacheEntry.read_runtime_manifest(directory)
			var raw_dimensions: Array = manifest.get("dimensions", [0, 0])
			entry.dimensions = Vector2i(int(raw_dimensions[0]), int(raw_dimensions[1])) if raw_dimensions.size() >= 2 else Vector2i.ZERO
			entry.sea_level_m = float(manifest.get("sea_level_m", entry.sea_level_m))
			for layer in layer_names:
				var image := PGPlanetCacheEntry.load_layer_from_directory(directory, layer)
				if image == null:
					entry.missing_layers.append(layer)
				else:
					entry.set_layer(layer, image)
					if entry.dimensions == Vector2i.ZERO:
						entry.dimensions = image.get_size()
			payload["ok"] = not entry.layers.is_empty()
		payload["entry"] = entry
		# Planète tuilée : le jeu de données est le produit conservé. Sinon, le
		# dossier ne sert plus une fois les images en mémoire (hors cache disque).
		if bool(payload["ok"]) and not entry.tiled:
			if persist:
				_prune_directory(directory, layer_names)
				_write_meta(directory, entry, layer_names)
			else:
				_remove_tree(directory)
		elif bool(payload["ok"]) and entry.tiled and persist:
			_write_meta(directory, entry, layer_names)
	else:
		var color := PGPlanetCacheEntry.load_layer_from_directory(directory, "color")
		var altitude := PGPlanetCacheEntry.load_layer_from_directory(directory, "altitude")
		var water := PGPlanetCacheEntry.load_layer_from_directory(directory, "water")
		if color != null:
			var manifest := PGPlanetCacheEntry.read_runtime_manifest(directory)
			payload["preview"] = PGPlanetPreview.build(descriptor.get_id(), descriptor.output_revision,
					color, altitude, water, float(manifest.get("sea_level_m", 0.0)), color.get_size())
			payload["ok"] = true
		_remove_tree(directory)
	payload["load_ms"] = Time.get_ticks_msec() - started
	if persist and not bool(work.get("discard", false)):
		_enforce_disk_budget(protected)
	call_deferred("_on_load_done", work, payload)


func _on_load_done(work: Dictionary, payload: Dictionary) -> void:
	# Une tâche du pool doit toujours être attendue, sinon Godot plante à l'arrêt.
	if work.has("task"):
		WorkerThreadPool.wait_for_task_completion(int(work["task"]))
		work.erase("task")
	work["state"] = WorkState.DONE
	_works.erase(work["key"])
	var requests: Array = (work["requests"] as Array).duplicate()
	if _shutting_down or bool(work["discard"]):
		if bool(work["discard"]) and not disk_cache_enabled:
			_remove_tree(str(work["dir"]))
		for request_value in requests:
			var request := request_value as PGPlanetRequest
			if not request.is_done():
				request._finish_cancelled("discarded")
				emit_signal("request_cancelled", request, "discarded")
		_reroute_followups(work)
		_emit_queue_changed()
		return
	if not bool(payload.get("ok", false)):
		_stats["failed"] += 1
		_finish_work_failed(work, {"code": "layers_unavailable",
				"message": "Aucune couche demandée n'a pu être lue après la génération."}, false)
		_reroute_followups(work)
		_emit_queue_changed()
		return
	if not bool(payload.get("from_disk", false)):
		_stats["generated"] += 1
		var record := {
			"id": work["id"],
			"kind": "planet" if int(work["kind"]) == PGPlanetRequest.Kind.PLANET else "preview",
			"radius_km": (work["descriptor"] as PGPlanetDescriptor).get_planet_radius_km(),
			"generation_ms": int(work.get("generation_ms", 0)),
			"load_ms": int(payload.get("load_ms", 0)),
		}
		last_generation_stats.append(record)
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	var entry := payload.get("entry") as PGPlanetCacheEntry
	if entry != null:
		entry.version_info = descriptor.check_version()
		entry.generation_ms = int(work.get("generation_ms", 0))
		entry.touch()
	var keep_entry := false
	for request_value in requests:
		if (request_value as PGPlanetRequest).kind == PGPlanetRequest.Kind.PLANET:
			keep_entry = true
	if entry != null and bool(payload.get("from_disk", false)):
		keep_entry = true
	if entry != null and keep_entry:
		_insert_entry(entry)
	# Aperçu : produit par la planète complète quand la grille d'aperçu est la
	# grille canonique, sinon par la passe grossière.
	var preview := payload.get("preview") as PGPlanetPreview
	if preview != null:
		_store_preview(preview)
	elif entry != null and not _previews.has(entry.id) and int(preview_grid(descriptor)["factor"]) == 1:
		_preview_from_entry(entry)
	for request_value in requests:
		var request := request_value as PGPlanetRequest
		if request.is_done():
			continue
		if request.kind == PGPlanetRequest.Kind.PREVIEW:
			var ready_preview: PGPlanetPreview = _previews.get(entry.id if entry != null else descriptor.get_id())
			if ready_preview != null:
				_resolve(request, ready_preview)
			else:
				_finish_request_failed(request, {"code": "preview_unavailable",
						"message": "L'aperçu n'a pas pu être produit."})
		else:
			_resolve(request, entry)
	if entry != null and keep_entry and bool(work.get("with_preview", false)) \
			and not _previews.has(entry.id) and auto_preview:
		request_preview(descriptor, AUTO_PREVIEW_PRIORITY)
	_reroute_followups(work)
	_emit_queue_changed()


func _preview_from_entry(entry: PGPlanetCacheEntry) -> PGPlanetPreview:
	if _previews.has(entry.id):
		return _previews[entry.id]
	var color := entry.get_layer_image("color")
	if color == null:
		return null
	var preview := PGPlanetPreview.build(entry.id, entry.descriptor.output_revision, color,
			entry.get_layer_image("altitude"), entry.get_layer_image("water"),
			entry.sea_level_m, entry.dimensions)
	_store_preview(preview)
	return preview


func _store_preview(preview: PGPlanetPreview) -> void:
	_previews[preview.descriptor_id] = preview
	if disk_cache_enabled:
		_save_preview_to_disk(preview)
	emit_signal("preview_ready", preview.descriptor_id, preview)


func _reroute_followups(work: Dictionary) -> void:
	var followups: Array = (work["followups"] as Array).duplicate()
	(work["followups"] as Array).clear()
	for request_value in followups:
		var request := request_value as PGPlanetRequest
		if not request.is_done():
			_route(request)


# ---------------------------------------------------------------------------
# Entrées en mémoire et éviction LRU
# ---------------------------------------------------------------------------

func _entry_key(id: String) -> String:
	return id + ("_t" if force_tiled_generation else "")


func _id_of(value: Variant) -> String:
	if value is PGPlanetDescriptor:
		return (value as PGPlanetDescriptor).get_id()
	return str(value)


func _touch(key: String) -> void:
	var entry := _entries.get(key) as PGPlanetCacheEntry
	if entry == null:
		return
	_lru.erase(key)
	_lru.append(key)
	entry.touch()


func _insert_entry(entry: PGPlanetCacheEntry) -> void:
	var key := _entry_key(entry.id)
	var previous := _entries.get(key) as PGPlanetCacheEntry
	if previous != null:
		# Régénération avec davantage de couches : l'ancienne entrée est remplacée.
		_entries.erase(key)
		_lru.erase(key)
	_ensure_room_for(entry.memory_bytes(), key)
	_entries[key] = entry
	_lru.append(key)
	_enforce_memory_budget()


func _ensure_room_for(extra_bytes: int, protected_key: String = "") -> void:
	var guard := 0
	while memory_used_bytes() + extra_bytes > memory_budget_bytes and guard < 100000:
		guard += 1
		if not _evict_oldest(protected_key):
			break


func _enforce_memory_budget() -> void:
	var guard := 0
	while memory_used_bytes() > memory_budget_bytes and _lru.size() > 1 and guard < 100000:
		guard += 1
		# La planète la plus récente reste, même si elle dépasse seule le budget.
		if not _evict_oldest(_lru[_lru.size() - 1]):
			break


func _evict_oldest(protected_key: String) -> bool:
	for key in _lru:
		var entry := _entries.get(key) as PGPlanetCacheEntry
		if key == protected_key or entry == null or entry.pin_count > 0:
			continue
		_evict_key(key, "lru")
		return true
	return false


func _evict_key(key: String, reason: String) -> void:
	var entry := _entries.get(key) as PGPlanetCacheEntry
	_entries.erase(key)
	_lru.erase(key)
	if entry == null:
		return
	_stats["evicted"] += 1
	if entry.tiled and not disk_cache_enabled:
		_remove_tree(entry.get_tile_root().get_base_dir())
	emit_signal("planet_evicted", entry.id, reason)


# ---------------------------------------------------------------------------
# Géantes gazeuses à 1 km² (lot L16)
# ---------------------------------------------------------------------------

func _route_gas(request: PGPlanetRequest) -> void:
	var id := request.descriptor.get_id()
	var wants_tiles := request.has_meta("gas_tiles")
	if not wants_tiles and request.kind != PGPlanetRequest.Kind.PREVIEW:
		_fail_deferred(request, {"code": "use_gas_giant_tiles",
				"message": "Une géante gazeuse à rayon réaliste n'existe qu'à la demande : utiliser request_gas_giant_tiles()."})
		return
	if request.kind == PGPlanetRequest.Kind.PREVIEW:
		var known := get_preview(id)
		if known != null:
			_stats["memory_hits"] += 1
			call_deferred("_resolve", request, known)
			return
	var field := _gas_fields.get(id) as PGGasGiantField
	if field != null and field.is_ready():
		if wants_tiles and field.has_tiles(request.tiles):
			_stats["memory_hits"] += 1
			_touch_gas(id)
			call_deferred("_resolve_gas", request, field)
			return
		if request.kind == PGPlanetRequest.Kind.PREVIEW:
			_stats["memory_hits"] += 1
			call_deferred("_resolve_gas_preview", request, field)
			return
	var key := "%s|gas" % id
	var work := _works.get(key, {}) as Dictionary
	if not work.is_empty():
		if work["state"] == WorkState.QUEUED:
			_merge_into_work(work, request)
			request.state = PGPlanetRequest.State.QUEUED
			_emit_queue_changed()
			return
		if work["state"] == WorkState.RUNNING and not bool(work["cancelling"]) and _work_covers(work, request):
			_merge_into_work(work, request)
			request.state = PGPlanetRequest.State.RUNNING
			return
		(work["followups"] as Array).append(request)
		return
	work = _new_work(key, WORK_GAS, request)
	_works[key] = work
	_queue.append(work)
	_emit_queue_changed()
	_pump()


## Calcule sur le worker GPU le champ grossier (une fois) puis les tuiles demandées.
func _start_gas_work(work: Dictionary) -> void:
	var descriptor := work["descriptor"] as PGPlanetDescriptor
	var id := str(work["id"])
	work["state"] = WorkState.RUNNING
	work["started_msec"] = Time.get_ticks_msec()
	_active_work = work
	for request_value in work["requests"]:
		(request_value as PGPlanetRequest).state = PGPlanetRequest.State.RUNNING
		(request_value as PGPlanetRequest)._update_progress("gas_giant", 0.05)
	var field := _gas_fields.get(id) as PGGasGiantField
	if field == null:
		var params := descriptor.compile_parameters()
		if params.is_empty():
			_active_work = {}
			_finish_work_failed(work, {"code": "invalid_descriptor", "message": "Le descripteur ne compile pas."})
			_pump()
			return
		params.merge(gas_giant_overrides, true)
		field = PGGasGiantField.new(descriptor, params)
		_gas_fields[id] = field
		_gas_lru.append(id)
	_touch_gas(id)
	var tiles: Array = (work["tiles"] as Array).duplicate()
	var token := PGGenerationCancelToken.new()
	work["job"] = token
	work["field"] = field
	var submitted := PGGPUGenerationWorker.submit(func() -> void:
		var report := field.compute(tiles, token)
		call_deferred("_on_gas_done", work, report))
	if not submitted:
		_active_work = {}
		if not field.is_ready():
			_drop_gas(id)
		_finish_work_failed(work, {"code": "generation_not_started",
				"message": "Le worker GPU n'accepte pas de travail."})
		_pump()
		return
	_emit_queue_changed()
	if bool(work["cancelling"]):
		token.cancel(JOB_CANCEL_REASON)


func _on_gas_done(work: Dictionary, report: Dictionary) -> void:
	if _active_work.get("key", "") == work["key"]:
		_active_work = {}
	work["generation_ms"] = Time.get_ticks_msec() - int(work["started_msec"])
	work["state"] = WorkState.DONE
	work["job"] = null
	_works.erase(work["key"])
	var id := str(work["id"])
	var field := work.get("field") as PGGasGiantField
	var requests: Array = (work["requests"] as Array).duplicate()
	if _shutting_down:
		for request_value in requests:
			var request := request_value as PGPlanetRequest
			if not request.is_done():
				request._finish_cancelled("service_shutdown")
		return
	if not bool(report.get("ok", false)):
		if field != null and not field.is_ready():
			_drop_gas(id)
		if bool(report.get("cancelled", false)):
			_stats["cancelled"] += 1
			for request_value in requests:
				var request := request_value as PGPlanetRequest
				if not request.is_done():
					request._finish_cancelled(str(report.get("reason", "user")))
					emit_signal("request_cancelled", request, str(report.get("reason", "user")))
		else:
			_stats["failed"] += 1
			for request_value in requests:
				_finish_request_failed(request_value as PGPlanetRequest, {"code": "gas_giant_failed",
						"message": "Le calcul de la géante a échoué (%s)." % str(report.get("reason", "")),
						"reason": str(report.get("reason", ""))})
		_reroute_followups(work)
		_emit_queue_changed()
		_pump()
		return
	_stats["generated"] += 1
	last_generation_stats.append({
		"id": id,
		"kind": "gas_tiles",
		"radius_km": (work["descriptor"] as PGPlanetDescriptor).get_planet_radius_km(),
		"generation_ms": int(work["generation_ms"]),
		"tiles": int(report.get("computed", 0)),
		"coarse_ms": field.coarse_ms if field != null else 0,
	})
	_touch_gas(id)
	_enforce_gas_budget(id)
	for request_value in requests:
		var request := request_value as PGPlanetRequest
		if request.is_done():
			continue
		if request.kind == PGPlanetRequest.Kind.PREVIEW:
			_resolve_gas_preview(request, field)
		else:
			_resolve_gas(request, field)
	_reroute_followups(work)
	_emit_queue_changed()
	_pump()


func _resolve_gas(request: PGPlanetRequest, field: PGGasGiantField) -> void:
	if request.is_done():
		return
	request._finish_completed(field)
	emit_signal("gas_giant_ready", request, field)


## L'aperçu 512×256 d'une géante est la carte globale du champ grossier réduite.
func _resolve_gas_preview(request: PGPlanetRequest, field: PGGasGiantField) -> void:
	if request.is_done():
		return
	var preview := _previews.get(field.id) as PGPlanetPreview
	if preview == null and field.get_overview() != null:
		preview = PGPlanetPreview.build(field.id, field.descriptor.output_revision, field.get_overview(),
				null, null, 0.0, field.get_dimensions())
		_store_preview(preview)
	if preview == null:
		_finish_request_failed(request, {"code": "preview_unavailable", "message": "L'aperçu n'a pas pu être produit."})
		return
	_resolve(request, preview)


func _touch_gas(id: String) -> void:
	var field := _gas_fields.get(id) as PGGasGiantField
	if field == null:
		return
	_gas_lru.erase(id)
	_gas_lru.append(id)
	field.touch()


func _enforce_gas_budget(protected_id: String) -> void:
	var guard := 0
	while gas_giant_memory_bytes() > gas_giant_budget_bytes and _gas_lru.size() > 1 and guard < 1000:
		guard += 1
		var victim := ""
		for id in _gas_lru:
			var field := _gas_fields.get(id) as PGGasGiantField
			if id == protected_id or field == null or field.pin_count > 0 or _works.has("%s|gas" % id):
				continue
			victim = id
			break
		if victim.is_empty():
			break
		_evict_gas(victim, "lru")


func _evict_gas(id: String, reason: String) -> void:
	if not _gas_fields.has(id):
		return
	_stats["evicted"] += 1
	_drop_gas(id)
	emit_signal("planet_evicted", id, reason)


## Retire une géante du cache et libère ses ressources GPU sur le worker GPU.
func _drop_gas(id: String) -> void:
	var field := _gas_fields.get(id) as PGGasGiantField
	_gas_fields.erase(id)
	_gas_lru.erase(id)
	if field == null:
		return
	field.release()
	PGGPUGenerationWorker.submit(func() -> void: field.release_gpu())


## Empêche l'éviction d'une géante (celle où se trouve le joueur).
func pin_gas_giant(field: PGGasGiantField) -> void:
	if field != null:
		field.pin_count += 1


func unpin_gas_giant(field: PGGasGiantField) -> void:
	if field != null and field.pin_count > 0:
		field.pin_count -= 1
		_enforce_gas_budget("")


# ---------------------------------------------------------------------------
# Tuiles des planètes tuilées
# ---------------------------------------------------------------------------

func _start_tile_load(entry: PGPlanetCacheEntry, request: PGPlanetRequest) -> void:
	request.state = PGPlanetRequest.State.RUNNING
	var request_layers := request.layers
	var tiles := request.tiles.duplicate()
	request.set_meta("task", WorkerThreadPool.add_task(func() -> void:
		for tile in tiles:
			for layer in request_layers:
				if entry.has_layer(layer):
					entry.load_tile_blocking(layer, tile)
		call_deferred("_resolve", request, entry), false, "PGPlanetCache.tiles"))


func _resolve(request: PGPlanetRequest, value: Variant) -> void:
	if request.has_meta("task"):
		WorkerThreadPool.wait_for_task_completion(int(request.get_meta("task")))
		request.remove_meta("task")
	if request.is_done():
		return
	if value is PGPlanetCacheEntry:
		_touch(_entry_key((value as PGPlanetCacheEntry).id))
	request._finish_completed(value)
	if value is PGPlanetCacheEntry:
		emit_signal("planet_ready", request, value)


# ---------------------------------------------------------------------------
# Annulation et échecs
# ---------------------------------------------------------------------------

func _cancel_request(request: PGPlanetRequest, reason: String) -> void:
	var found: Dictionary = {}
	for work_value in _works.values():
		var work := work_value as Dictionary
		if (work["requests"] as Array).has(request) or (work["followups"] as Array).has(request):
			found = work
			break
	if found.is_empty():
		request._finish_cancelled(reason)
		emit_signal("request_cancelled", request, reason)
		return
	(found["requests"] as Array).erase(request)
	(found["followups"] as Array).erase(request)
	request._finish_cancelled(reason)
	emit_signal("request_cancelled", request, reason)
	if not (found["requests"] as Array).is_empty():
		_on_priority_changed(found["requests"][0])
		return
	match int(found["state"]):
		WorkState.QUEUED:
			_queue.erase(found)
			_works.erase(found["key"])
			_reroute_followups(found)
			_stats["cancelled"] += 1
		WorkState.RUNNING:
			found["cancelling"] = true
			var job: Object = found.get("job")
			if job != null:
				job.cancel(JOB_CANCEL_REASON)
		WorkState.LOADING:
			found["discard"] = true
	_emit_queue_changed()


func _fail_deferred(request: PGPlanetRequest, error: Dictionary) -> void:
	call_deferred("_finish_request_failed", request, error)


func _finish_request_failed(request: PGPlanetRequest, error: Dictionary) -> void:
	if request.is_done():
		return
	_stats["failed"] += 1
	request._finish_failed(error)
	emit_signal("request_failed", request, error)


func _finish_work_failed(work: Dictionary, error: Dictionary, reroute: bool = true) -> void:
	work["state"] = WorkState.DONE
	_works.erase(work["key"])
	_queue.erase(work)
	for request_value in (work["requests"] as Array).duplicate():
		var request := request_value as PGPlanetRequest
		_finish_request_failed(request, error)
	if reroute:
		_reroute_followups(work)
	_emit_queue_changed()


func _emit_queue_changed() -> void:
	emit_signal("queue_changed", _queue.size(), active_descriptor_id())


# ---------------------------------------------------------------------------
# Cache disque
# ---------------------------------------------------------------------------

func _disk_dir(id: String) -> String:
	return disk_cache_root.path_join(_entry_key(id))


func _disk_has(id: String, request: PGPlanetRequest) -> bool:
	var meta := _read_meta(_disk_dir(id))
	if meta.is_empty() or str(meta.get("id", "")) != id:
		return false
	if int(meta.get("meta_version", 0)) != META_VERSION or not bool(meta.get("complete", false)):
		return false
	var stored: Array = meta.get("layers", [])
	for layer in request.layers:
		if not stored.has(layer):
			return false
	return true


func _start_disk_load(request: PGPlanetRequest) -> void:
	var id := request.descriptor.get_id()
	var key := "%s|%d" % [_entry_key(id), PGPlanetRequest.Kind.PLANET]
	var work := _new_work(key, PGPlanetRequest.Kind.PLANET, request)
	work["state"] = WorkState.LOADING
	work["dir"] = _disk_dir(id)
	work["generation_ms"] = 0
	_works[key] = work
	_stats["disk_hits"] += 1
	request.state = PGPlanetRequest.State.RUNNING
	var meta := _read_meta(str(work["dir"]))
	if meta.has("layers"):
		# Charge toutes les couches conservées : une demande ultérieure plus large
		# ne repasse alors pas par le disque.
		var stored := PackedStringArray()
		for layer in meta["layers"]:
			stored.append(str(layer))
		work["layers"] = stored
	if not request.descriptor.uses_tiled_pipeline():
		_ensure_room_for(PGPlanetCacheEntry.estimate_bytes(request.descriptor.get_grid_dimensions(),
				work["layers"]), _entry_key(id))
	_spawn_load(work, str(work["dir"]), true)


func _read_meta(directory: String) -> Dictionary:
	var path := directory.path_join(META_FILE)
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed as Dictionary if parsed is Dictionary else {}


## Écrit (ou met à jour) les métadonnées d'un dossier du cache disque. Appelé
## depuis les threads de chargement.
func _write_meta(directory: String, entry: PGPlanetCacheEntry, layer_names: PackedStringArray) -> void:
	var meta := {
		"meta_version": META_VERSION,
		"id": entry.id,
		"output_revision": entry.descriptor.output_revision,
		"layers": Array(layer_names),
		"tiled": entry.tiled,
		"complete": true,
		"bytes": _directory_size(directory),
		"last_access": Time.get_unix_time_from_system(),
	}
	var file := FileAccess.open(directory.path_join(META_FILE), FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify(meta))
		file.close()


## Supprime des sorties générées tout ce qui n'est pas une couche demandée
## (couches de données d'exécution inutiles, manifestes, cartes non demandées),
## puis réécrit le manifeste de données d'exécution.
func _prune_directory(directory: String, layer_names: PackedStringArray) -> void:
	var keep_runtime := {}
	for layer in layer_names:
		var source: Dictionary = PGPlanetCacheEntry.CATALOG[layer]
		if source.has("runtime"):
			keep_runtime[str(source["runtime"])] = true
	var manifest_path := directory.path_join(PGRuntimeDataWriter.DIRECTORY_NAME).path_join(PGRuntimeDataWriter.MANIFEST_FILE)
	if FileAccess.file_exists(manifest_path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(manifest_path))
		if parsed is Dictionary:
			var manifest := parsed as Dictionary
			var kept_layers := {}
			for layer_key in (manifest.get("layers", {}) as Dictionary).keys():
				var info := (manifest["layers"] as Dictionary)[layer_key] as Dictionary
				if keep_runtime.has(layer_key):
					kept_layers[layer_key] = info
				else:
					DirAccess.remove_absolute(directory.path_join(str(info.get("path", ""))))
			manifest["layers"] = kept_layers
			manifest.erase("resources")
			var file := FileAccess.open(manifest_path, FileAccess.WRITE)
			if file != null:
				file.store_string(JSON.stringify(manifest))
				file.close()
	for name in ["planet_project.json", "planet_manifest.json", "export_catalog.json"]:
		DirAccess.remove_absolute(directory.path_join(name))


func _protected_directory_names() -> PackedStringArray:
	var names := PackedStringArray()
	for work_value in _works.values():
		names.append(_entry_key(str((work_value as Dictionary)["id"])))
	# Une planète monolithique en mémoire n'a plus besoin de son dossier ; le
	# jeu de tuiles d'une planète tuilée chargée, si.
	for key in _entries.keys():
		if (_entries[key] as PGPlanetCacheEntry).tiled:
			names.append(str(key))
	return names


## Évince les dossiers les moins récemment utilisés au-delà du budget disque.
func _enforce_disk_budget(protected: PackedStringArray) -> void:
	_disk_mutex.lock()
	var records: Array = []
	var total := 0
	var root := DirAccess.open(disk_cache_root)
	if root != null:
		root.list_dir_begin()
		var name := root.get_next()
		while not name.is_empty():
			if root.current_is_dir() and name != "previews":
				var meta := _read_meta(disk_cache_root.path_join(name))
				if not meta.is_empty():
					var size := int(meta.get("bytes", 0))
					total += size
					records.append({"name": name, "bytes": size, "last_access": float(meta.get("last_access", 0.0))})
			name = root.get_next()
		root.list_dir_end()
	records.sort_custom(func(a, b): return float(a["last_access"]) < float(b["last_access"]))
	for record in records:
		if total <= disk_budget_bytes:
			break
		if protected.has(str(record["name"])):
			continue
		_remove_tree(disk_cache_root.path_join(str(record["name"])))
		total -= int(record["bytes"])
	_disk_mutex.unlock()


func disk_cache_bytes() -> int:
	if not disk_cache_enabled:
		return 0
	var total := 0
	var root := DirAccess.open(disk_cache_root)
	if root == null:
		return 0
	root.list_dir_begin()
	var name := root.get_next()
	while not name.is_empty():
		if root.current_is_dir() and name != "previews":
			total += int(_read_meta(disk_cache_root.path_join(name)).get("bytes", 0))
		name = root.get_next()
	root.list_dir_end()
	return total


func _preview_path(id: String) -> String:
	return disk_cache_root.path_join("previews").path_join(id + ".pgprev")


func _save_preview_to_disk(preview: PGPlanetPreview) -> void:
	DirAccess.make_dir_recursive_absolute(disk_cache_root.path_join("previews"))
	var file := FileAccess.open(_preview_path(preview.descriptor_id), FileAccess.WRITE)
	if file != null:
		file.store_buffer(preview.to_bytes())
		file.close()


func _load_preview_from_disk(id: String) -> PGPlanetPreview:
	var path := _preview_path(id)
	if not FileAccess.file_exists(path):
		return null
	var preview := PGPlanetPreview.from_bytes(FileAccess.get_file_as_bytes(path))
	if preview != null and preview.descriptor_id != id:
		return null
	return preview


static func _directory_size(path: String) -> int:
	var total := 0
	var dir := DirAccess.open(path)
	if dir == null:
		return 0
	dir.include_hidden = true
	dir.list_dir_begin()
	var name := dir.get_next()
	while not name.is_empty():
		var child := path.path_join(name)
		if dir.current_is_dir():
			total += _directory_size(child)
		else:
			var file := FileAccess.open(child, FileAccess.READ)
			if file != null:
				total += file.get_length()
				file.close()
		name = dir.get_next()
	dir.list_dir_end()
	return total


static func _remove_tree(path: String) -> void:
	if path.is_empty() or not DirAccess.dir_exists_absolute(path):
		return
	var dir := DirAccess.open(path)
	if dir == null:
		return
	dir.include_hidden = true
	# Listes complètes d'abord : supprimer pendant le parcours fait sauter des entrées.
	for sub in dir.get_directories():
		_remove_tree(path.path_join(sub))
	for file_name in dir.get_files():
		DirAccess.remove_absolute(path.path_join(file_name))
	DirAccess.remove_absolute(path)
