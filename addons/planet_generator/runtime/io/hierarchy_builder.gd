class_name PGHierarchyBuilder
extends RefCounted

## Construit les hiérarchies administratives à partir des départements GPU.
## Chaque niveau choisit d'abord ses graines, puis fige l'affectation de tous
## les enfants à leur graine la plus proche. La croissance d'un groupe ne peut
## donc plus déplacer le centre de référence ni avaler les groupes suivants.

const REFERENCE_RADIUS_KM: float = 150.0
const REFERENCE_LAND_RATIO: float = 0.45
const DEPARTMENTS_PER_REGION: float = 9.0
const LAND_DEPARTMENTS_PER_REGION_TARGET: float = 10.0
const LAND_REFERENCE_REGIONS: float = 128.0
const LAND_REGIONS_PER_COUNTRY: float = 22.0
const LAND_COUNTRIES_PER_CONTINENT: float = 5.0
const SEA_REGIONS_PER_BASIN: float = 10.0
const SEA_BASINS_PER_OCEAN: float = 9.0

const _ID_LAND: int = 10_000_000
const _ID_SEA: int = 50_000_000
const _INVALID_ID: int = 0xFFFFFFFF
const _DIST_EPSILON: float = 0.000001
# Exact farthest-point seed selection is O(unit_count * seed_count). That is
# excellent for small graphs but becomes the dominant export cost once a
# high-resolution world contains 100k+ departments. Above this pair budget we
# first build a deterministic spatial candidate set, then run the same farthest
# selection on that bounded set. Connectivity and final ownership are still
# resolved on the complete graph by _stable_nearest_groups().
const _SEED_EXACT_PAIR_BUDGET: int = 8_000_000
const _SEED_CANDIDATE_FACTOR: int = 4
const _SEED_MIN_CANDIDATES: int = 4096


static func compute_merge_map(_data: PackedByteArray, _w: int, _h: int) -> Dictionary:
	# Les cartes JFA sont déjà raccordées horizontalement. Fusionner les IDs
	# présents de part et d'autre de la couture créerait des zones disjointes.
	return {}


## Les densités sont calculées depuis la surface réelle de la planète. La
## résolution ne sert que de garde-fou pour conserver assez de texels par zone.
static func compute_physical_targets(settings: Dictionary, maritime: bool = false,
		sample_capacity: int = 0x7FFFFFFF) -> Dictionary:
	var radius_km := maxf(float(settings.get("planet_radius", REFERENCE_RADIUS_KM)), 1.0)
	var ocean_fraction := clampf(float(settings.get("ocean_ratio", 55.0)) / 100.0, 0.01, 0.99)
	var coverage := ocean_fraction if maritime else 1.0 - ocean_fraction
	var reference_coverage := 1.0 - REFERENCE_LAND_RATIO if maritime else REFERENCE_LAND_RATIO
	var surface_km2 := 4.0 * PI * radius_km * radius_km * coverage
	var reference_surface_km2 := (
		4.0 * PI * REFERENCE_RADIUS_KM * REFERENCE_RADIUS_KM * reference_coverage
	)
	var surface_scale := maxf(surface_km2 / maxf(reference_surface_km2, 1.0), 0.0001)
	var radius_scale := maxf(radius_km / REFERENCE_RADIUS_KM, 0.01)
	# La taille locale des départements terrestres (`nb_cases_regions`) ne doit
	# pas modifier le nombre de régions/pays/continents. Les niveaux supérieurs
	# conservent une référence physique indépendante, surchargeable au besoin.
	var base_key := "nb_cases_ocean_regions" if maritime else "admin_reference_land_regions"
	var base_default := 100.0 if maritime else LAND_REFERENCE_REGIONS
	var base_regions := maxf(float(settings.get(base_key, base_default)), 1.0)

	# Sous-linéaire en surface : une grande planète reçoit davantage de zones,
	# mais chacune couvre aussi une aire physique plus grande.
	var regions := maxi(1, int(round(base_regions * pow(surface_scale, 0.72))))
	var departments := maxi(regions, int(round(float(regions) * DEPARTMENTS_PER_REGION)))
	var capacity := maxi(sample_capacity, 1)
	departments = mini(departments, maxi(1, capacity / 20))
	regions = mini(regions, departments)

	var middle_ratio_base := float(settings.get(
		"admin_sea_regions_per_basin" if maritime else "admin_regions_per_country",
		SEA_REGIONS_PER_BASIN if maritime else LAND_REGIONS_PER_COUNTRY
	))
	var top_ratio_base := float(settings.get(
		"admin_sea_basins_per_ocean" if maritime else "admin_countries_per_continent",
		SEA_BASINS_PER_OCEAN if maritime else LAND_COUNTRIES_PER_CONTINENT
	))
	var middle_ratio := maxf(middle_ratio_base, 2.0) * pow(radius_scale, 0.12)
	var top_ratio := maxf(top_ratio_base, 2.0) * pow(radius_scale, 0.08)
	# Sur terre, ceil() borne réellement la taille maximale d'une entité. La mer
	# conserve ses quotas historiques arrondis pour ne pas modifier la densité des
	# bassins et océans.
	var middle_raw := (
		int(round(float(regions) / maxf(middle_ratio, 2.0)))
		if maritime else int(ceil(float(regions) / maxf(middle_ratio, 2.0)))
	)
	var middle := clampi(middle_raw, 1, regions)
	var top_raw := (
		int(round(float(middle) / maxf(top_ratio, 2.0)))
		if maritime else int(ceil(float(middle) / maxf(top_ratio, 2.0)))
	)
	var top := clampi(top_raw, 1, middle)

	return {
		"surface_km2": surface_km2,
		"regions": regions,
		"departments": departments,
		"middle": middle,
		"top": top,
		"middle_ratio": middle_ratio,
		"top_ratio": top_ratio,
	}


## Dérive les niveaux terrestres de la surface physique. Le nombre de
## départements effectivement lu ne sert que de borne de capacité : augmenter
## la résolution ne doit jamais multiplier régions, pays et continents.
static func compute_land_hierarchy_targets(department_count: int,
		settings: Dictionary = {}) -> Dictionary:
	var departments := maxi(department_count, 1)
	# department_count * 20 reproduit uniquement la borne de capacité interne
	# (au moins 20 texels par unité) sans faire dépendre la cible de ce nombre.
	var physical := compute_physical_targets(settings, false, departments * 20)
	var departments_per_region := clampf(float(settings.get(
		"admin_departments_per_region", LAND_DEPARTMENTS_PER_REGION_TARGET
	)), 2.0, 100.0)
	var min_regions_per_country := clampi(int(settings.get(
		"admin_min_regions_per_country", 3
	)), 2, 32)
	var min_countries_per_continent := clampi(int(settings.get(
		"admin_min_countries_per_continent", 2
	)), 2, 32)
	var min_world_continents := clampi(int(settings.get(
		"admin_min_world_continents", 2
	)), 1, 8)
	var region_capacity := maxi(1, int(floor(
		float(departments) / departments_per_region
	)))
	var regions := clampi(int(physical["regions"]), 1, region_capacity)
	var regions_per_country := float(physical["middle_ratio"])
	var countries_per_continent := float(physical["top_ratio"])
	var country_capacity := maxi(1, regions / min_regions_per_country)
	# ceil() borne la taille maximale : dès qu'un niveau dépasse son ratio
	# nominal, une nouvelle entité est créée au lieu de gonfler la dernière.
	var countries := clampi(
		maxi(
			int(ceil(float(regions) / regions_per_country)),
			min_world_continents * min_countries_per_continent
		), 1, country_capacity
	)
	var continent_capacity := maxi(1, countries / min_countries_per_continent)
	var continents := clampi(
		maxi(
			int(ceil(float(countries) / countries_per_continent)),
			min_world_continents
		),
		1, continent_capacity
	)
	return {
		"surface_km2": float(physical["surface_km2"]),
		"departments": departments,
		"regions": regions,
		"middle": countries,
		"top": continents,
		"departments_per_region": departments_per_region,
		"regions_per_country": regions_per_country,
		"countries_per_continent": countries_per_continent,
		"min_regions_per_country": min_regions_per_country,
		"min_countries_per_continent": min_countries_per_continent,
		"min_world_continents": min_world_continents,
	}


## Retourne [département→région, département→pays, département→continent].
static func build_land(data: PackedByteArray, w: int, h: int,
		merge: Dictionary, settings: Dictionary = {}) -> Array:
	return build_land_from_graph(_scan(data, w, h, merge), w, h, settings)


## Same hierarchy algorithm as build_land(), but consumes a compact graph that
## can be extracted on the GPU. `info` is [ids, coords, adjacency, weights].
static func build_land_from_graph(info: Array, w: int, h: int,
		settings: Dictionary = {}) -> Array:
	if info.size() < 4:
		return [{}, {}, {}]
	var depts: Array = info[0]
	var coords: Dictionary = info[1]
	var adjacency: Dictionary = info[2]
	var weights: Dictionary = info[3]
	if depts.is_empty():
		return [{}, {}, {}]

	var land_hierarchy_started_usec: int = Time.get_ticks_usec()
	var region_level_started_usec: int = land_hierarchy_started_usec
	var gen := [_ID_LAND]
	var radius_km := maxf(float(settings.get("planet_radius", REFERENCE_RADIUS_KM)), 1.0)
	var targets := compute_land_hierarchy_targets(depts.size(), settings)
	var target_regions := clampi(int(targets["regions"]), 1, depts.size())
	var surface_km2 := float(targets["surface_km2"])
	var total_land_weight := float(_sum_weights(depts, weights))
	var max_region_factor := clampf(float(settings.get(
		"admin_max_region_area_factor", 2.5
	)), 1.5, 4.0)
	var max_country_factor := clampf(float(settings.get(
		"admin_max_country_area_factor", 2.5
	)), 1.5, 4.0)
	var max_continent_factor := clampf(float(settings.get(
		"admin_max_continent_area_factor", 1.75
	)), 1.25, 3.0)
	var min_continent_fraction := clampf(float(settings.get(
		"admin_min_continent_area_fraction", 0.55
	)), 0.15, 0.75)
	var min_region_fraction := clampf(float(settings.get(
		"admin_min_region_area_fraction", 0.20
	)), 0.05, 0.60)
	var min_country_fraction := clampf(float(settings.get(
		"admin_min_country_area_fraction", 0.25
	)), 0.05, 0.60)
	var min_regions_per_country := int(targets["min_regions_per_country"])
	var min_countries_per_continent := int(targets["min_countries_per_continent"])
	var min_world_continents := int(targets["min_world_continents"])
	var enclave_cleanup := bool(settings.get("admin_country_enclave_cleanup", true))
	var enclave_max_fraction := clampf(float(settings.get(
		"admin_country_enclave_max_fraction", 0.22
	)), 0.02, 0.60)
	var enclave_dominance := clampf(float(settings.get(
		"admin_country_enclave_dominance", 0.75
	)), 0.50, 1.0)
	var enclave_proximity_factor := clampf(float(settings.get(
		"admin_country_enclave_proximity_factor", 0.30
	)), 0.05, 0.80)

	# Chemin natif (native/src/hierarchy_builder.cpp) : mêmes étapes, mêmes
	# résultats à l'octet. Les paramètres sont résolus ci-dessus, une seule fois.
	var native := PGNative.admin()
	if native != null:
		return native.build_land_hierarchy(info, w, h, {
			"radius_km": radius_km,
			"target_regions": target_regions,
			"surface_km2": surface_km2,
			"regions_per_country": float(targets["regions_per_country"]),
			"countries_per_continent": float(targets["countries_per_continent"]),
			"max_region_factor": max_region_factor,
			"max_country_factor": max_country_factor,
			"max_continent_factor": max_continent_factor,
			"min_continent_fraction": min_continent_fraction,
			"min_region_fraction": min_region_fraction,
			"min_country_fraction": min_country_fraction,
			"min_regions_per_country": min_regions_per_country,
			"min_countries_per_continent": min_countries_per_continent,
			"min_world_continents": min_world_continents,
			"enclave_cleanup": enclave_cleanup,
			"enclave_max_fraction": enclave_max_fraction,
			"enclave_dominance": enclave_dominance,
			"enclave_proximity_factor": enclave_proximity_factor,
		})

	# Les composantes sans graine sont des îles entières : elles rejoignent la
	# zone géographiquement la plus proche. La croissance sur chaque masse
	# terrestre reste topologique et ne peut donc pas créer d'enclave terrestre.
	print("    %d départements terrestres" % depts.size())
	var dept_to_region := _stable_nearest_groups(
		depts, adjacency, coords, weights, target_regions, w, h, radius_km,
		-1.0, false, gen
	)
	dept_to_region = _split_oversized_groups(
		dept_to_region, adjacency, coords, weights,
		total_land_weight / float(target_regions), max_region_factor,
		w, h, radius_km, gen, false
	)
	var target_region_weight := total_land_weight / float(target_regions)
	dept_to_region = _merge_undersized_groups(
		dept_to_region, adjacency, coords, weights, w, h,
		target_region_weight * min_region_fraction, 2,
		target_region_weight * max_region_factor
	)
	var region_level_ms: float = float(
		Time.get_ticks_usec() - region_level_started_usec
	) / 1000.0
	var country_level_started_usec: int = Time.get_ticks_usec()
	print("    → %d régions" % _unique_values(dept_to_region).size())
	print("      tailles régions: ", measure_group_weights(dept_to_region, weights))

	var region_ids := _unique_values(dept_to_region)
	# Les niveaux supérieurs sont recalculés depuis le nombre effectivement
	# obtenu après la borne de taille, pas depuis le nombre théorique initial.
	var country_capacity := maxi(1, region_ids.size() / min_regions_per_country)
	var target_countries := clampi(
		maxi(
			int(ceil(
				float(region_ids.size()) / float(targets["regions_per_country"])
			)),
			min_world_continents * min_countries_per_continent
		), 1, country_capacity
	)
	var country_bridge_km := 2.6 * sqrt(surface_km2 / float(target_countries))
	var region_children := _invert(dept_to_region)
	var region_adjacency := _adj_children(region_ids, region_children, adjacency)
	var region_info := _aggregate_geometry(region_ids, region_children, coords, weights, w)
	var region_coords: Dictionary = region_info[0]
	var region_weights: Dictionary = region_info[1]
	var region_to_country := _stable_nearest_groups(
		region_ids, region_adjacency, region_coords, region_weights,
		mini(target_countries, region_ids.size()), w, h, radius_km,
		-1.0, false, gen
	)
	var target_country_weight := total_land_weight / float(target_countries)
	region_to_country = _split_oversized_groups(
		region_to_country, region_adjacency, region_coords, region_weights,
		target_country_weight, max_country_factor,
		w, h, radius_km, gen, false
	)

	# Nettoyage territorial des pays. Le groupement par plus court chemin peut
	# laisser une très petite composante d'un pays à l'intérieur (ou juste au
	# milieu de l'archipel) d'un autre pays. Ce n'est pas une nouvelle croissance
	# politique : seules les composantes très inférieures à la taille cible sont
	# candidates, et elles ne changent de propriétaire que si un pays voisin
	# domine nettement leur environnement local. Les îles éloignées restent donc
	# des territoires valides de leur pays d'origine.
	if enclave_cleanup:
		var before_enclave_cleanup := region_to_country.duplicate()
		var enclave_proximity_km := country_bridge_km * enclave_proximity_factor
		region_to_country = _absorb_small_country_enclaves(
			region_to_country, region_adjacency, region_coords, region_weights,
			target_country_weight, max_country_factor, w, h, radius_km,
			enclave_proximity_km, enclave_max_fraction, enclave_dominance
		)
		var moved_regions := 0
		for region in region_to_country.keys():
			if before_enclave_cleanup.get(region, -1) != region_to_country[region]:
				moved_regions += 1
		if moved_regions > 0:
			print("      enclaves pays absorbées: %d région(s)" % moved_regions)
	region_to_country = _merge_undersized_groups(
		region_to_country, region_adjacency, region_coords, region_weights,
		w, h, target_country_weight * min_country_fraction,
		min_regions_per_country, target_country_weight * max_country_factor
	)

	var country_level_ms: float = float(
		Time.get_ticks_usec() - country_level_started_usec
	) / 1000.0
	var continent_level_started_usec: int = Time.get_ticks_usec()
	print("    → %d pays" % _unique_values(region_to_country).size())
	print("      tailles pays: ", measure_group_weights(region_to_country, region_weights))

	var country_ids := _unique_values(region_to_country)
	var continent_capacity := maxi(
		1, country_ids.size() / min_countries_per_continent
	)
	var target_continents := clampi(
		maxi(
			int(ceil(
				float(country_ids.size()) / float(targets["countries_per_continent"])
			)),
			min_world_continents
		), 1, continent_capacity
	)
	var country_children := _invert(region_to_country)
	var country_adjacency := _adj_children(country_ids, country_children, region_adjacency)
	var country_info := _aggregate_geometry(
		country_ids, country_children, region_coords, region_weights, w
	)
	var country_to_continent := _stable_nearest_groups(
		country_ids, country_adjacency, country_info[0], country_info[1],
		mini(target_continents, country_ids.size()), w, h, radius_km,
		-1.0, false, gen
	)
	var target_continent_weight := total_land_weight / float(target_continents)
	country_to_continent = _split_oversized_groups(
		country_to_continent, country_adjacency, country_info[0], country_info[1],
		target_continent_weight, max_continent_factor,
		w, h, radius_km, gen, false
	)
	# Un continent minuscule n'est pas un niveau administratif pertinent. Les
	# continents sous la fraction minimale de la taille physique cible rejoignent
	# uniquement un voisin frontalier. Une composante insulaire isolée reste donc
	# autonome et aucun territoire ne peut devenir une enclave outre-mer.
	country_to_continent = _merge_undersized_groups(
		country_to_continent, country_adjacency, country_info[0],
		country_info[1], w, h,
		target_continent_weight * min_continent_fraction,
		min_countries_per_continent,
		target_continent_weight * max_continent_factor
	)
	print("    → %d continents" % _unique_values(country_to_continent).size())
	print("      tailles continents: ", measure_group_weights(
		country_to_continent, country_info[1]
	))

	var dept_to_country: Dictionary = {}
	var dept_to_continent: Dictionary = {}
	for dept in depts:
		var region: int = dept_to_region.get(dept, -1)
		var country: int = region_to_country.get(region, -1)
		if country == -1:
			continue
		dept_to_country[dept] = country
		var continent: int = country_to_continent.get(country, -1)
		if continent != -1:
			dept_to_continent[dept] = continent
	var continent_level_ms: float = float(
		Time.get_ticks_usec() - continent_level_started_usec
	) / 1000.0
	var land_total_ms: float = float(
		Time.get_ticks_usec() - land_hierarchy_started_usec
	) / 1000.0
	print(
		(
			"[Admin Timing] land hierarchy = %.2f ms "
			+ "(regions=%.2f, countries=%.2f, continents=%.2f)"
		) % [land_total_ms, region_level_ms, country_level_ms, continent_level_ms]
	)
	return [dept_to_region, dept_to_country, dept_to_continent]


## Retourne [département-mer→région-mer, →bassin, →océan]. Seules les
## composantes marines reliées à une zone terrestre valide montent
## dans la hiérarchie. Les lacs/départements isolés restent uniquement au
## niveau départemental et ne peuvent jamais devenir un « océan ».
static func build_sea(data: PackedByteArray, w: int, h: int,
		merge: Dictionary, settings: Dictionary = {},
		land_data: PackedByteArray = PackedByteArray(),
		land_merge: Dictionary = {}, land_hierarchy: Array = [],
		water_mask_data: PackedByteArray = PackedByteArray()) -> Array:
	var info := _scan(data, w, h, merge)
	var all_depts: Array = info[0]
	if all_depts.is_empty():
		return [{}, {}, {}]

	var eligible := _eligible_sea_units(
		all_depts, info[2], data, land_data, w, h, merge, land_merge,
		land_hierarchy, water_mask_data
	)
	if eligible.is_empty():
		print("    %d départements maritimes, aucun ancrage terrestre valide" % all_depts.size())
		return [{}, {}, {}]

	return _build_sea_from_info_and_eligible(info, eligible, w, h, settings)


## GPU-export fast path. Contacts and saltwater membership were extracted in
## compute shaders, so no full-resolution administrative raster is scanned here.
static func build_sea_from_graph(info: Array, w: int, h: int,
		settings: Dictionary, land_hierarchy: Array,
		contacts: Dictionary, saltwater_units: Dictionary) -> Array:
	if info.size() < 4:
		return [{}, {}, {}]
	var all_depts: Array = info[0]
	if all_depts.is_empty():
		return [{}, {}, {}]
	var eligible := _eligible_sea_units_from_contacts(
		all_depts, info[2], contacts, saltwater_units, land_hierarchy
	)
	if eligible.is_empty():
		print("    %d départements maritimes, aucun ancrage terrestre valide" % all_depts.size())
		return [{}, {}, {}]
	return _build_sea_from_info_and_eligible(info, eligible, w, h, settings)


static func _build_sea_from_info_and_eligible(info: Array, eligible: Array,
		w: int, h: int, settings: Dictionary) -> Array:
	var sea_hierarchy_started_usec: int = Time.get_ticks_usec()
	var sea_region_started_usec: int = sea_hierarchy_started_usec
	var all_depts: Array = info[0]
	var coords: Dictionary = info[1]
	var adjacency: Dictionary = info[2]
	var weights: Dictionary = info[3]
	var gen := [_ID_SEA]
	var radius_km := maxf(float(settings.get("planet_radius", REFERENCE_RADIUS_KM)), 1.0)
	var targets := compute_physical_targets(settings, true, eligible.size() * 20)
	var target_regions := clampi(int(targets["regions"]), 1, eligible.size())
	var target_basins := clampi(int(targets["middle"]), 1, target_regions)
	var target_oceans := clampi(int(targets["top"]), 1, target_basins)
	var native := PGNative.admin()
	if native != null:
		return native.build_sea_hierarchy(info, eligible, w, h, {
			"radius_km": radius_km,
			"target_regions": target_regions,
			"target_basins": target_basins,
			"target_oceans": target_oceans,
		})

	print("    %d/%d départements maritimes ancrés à la terre" % [eligible.size(), all_depts.size()])
	# Aucune liaison artificielle entre composantes marines : chaque région,
	# bassin et océan reste topologiquement continu et sans enclave.
	var dept_to_region := _stable_nearest_groups(
		eligible, adjacency, coords, weights, target_regions, w, h, radius_km,
		-1.0, true, gen, 1
	)
	var sea_region_ms: float = float(
		Time.get_ticks_usec() - sea_region_started_usec
	) / 1000.0
	var sea_basin_started_usec: int = Time.get_ticks_usec()
	print("    → %d régions-mer" % _unique_values(dept_to_region).size())

	var region_ids := _unique_values(dept_to_region)
	var region_children := _invert(dept_to_region)
	var region_adjacency := _adj_children(region_ids, region_children, adjacency)
	var region_info := _aggregate_geometry(region_ids, region_children, coords, weights, w)
	# Une composante qui ne possède pas au moins trois régions maritimes reste
	# au niveau régional. Elle ne peut donc pas fabriquer un bassin puis un océan
	# uniquement parce qu'elle est séparée du réseau marin principal.
	var basin_eligible_regions := _units_in_components_at_least(
		region_ids, region_adjacency, 3
	)
	if basin_eligible_regions.is_empty():
		print("    → 0 bassins (composantes trop petites)")
		print("    → 0 océans")
		return [dept_to_region, {}, {}]
	var region_to_basin := _stable_nearest_groups(
		basin_eligible_regions, region_adjacency, region_info[0], region_info[1],
		mini(target_basins, basin_eligible_regions.size()), w, h, radius_km,
		-1.0, true, gen, 1
	)
	var sea_basin_ms: float = float(
		Time.get_ticks_usec() - sea_basin_started_usec
	) / 1000.0
	var sea_ocean_started_usec: int = Time.get_ticks_usec()
	print("    → %d bassins" % _unique_values(region_to_basin).size())

	var basin_ids := _unique_values(region_to_basin)
	var basin_children := _invert(region_to_basin)
	var basin_adjacency := _adj_children(basin_ids, basin_children, region_adjacency)
	var basin_info := _aggregate_geometry(
		basin_ids, basin_children, region_info[0], region_info[1], w
	)
	# Même règle au niveau supérieur : au moins deux bassins continus sont
	# nécessaires pour constituer une entité d'échelle océanique.
	var ocean_eligible_basins := _units_in_components_at_least(
		basin_ids, basin_adjacency, 2
	)
	if ocean_eligible_basins.is_empty():
		print("    → 0 océans (bassins trop petits)")
		var only_dept_to_basin: Dictionary = {}
		for dept in eligible:
			var local_region: int = dept_to_region.get(dept, -1)
			var local_basin: int = region_to_basin.get(local_region, -1)
			if local_basin != -1:
				only_dept_to_basin[dept] = local_basin
		return [dept_to_region, only_dept_to_basin, {}]
	var basin_to_ocean := _stable_nearest_groups(
		ocean_eligible_basins, basin_adjacency, basin_info[0], basin_info[1],
		mini(target_oceans, ocean_eligible_basins.size()), w, h, radius_km,
		-1.0, true, gen, 1
	)
	print("    → %d océans" % _unique_values(basin_to_ocean).size())

	var dept_to_basin: Dictionary = {}
	var dept_to_ocean: Dictionary = {}
	for dept in eligible:
		var region: int = dept_to_region.get(dept, -1)
		var basin: int = region_to_basin.get(region, -1)
		if basin == -1:
			continue
		dept_to_basin[dept] = basin
		var ocean: int = basin_to_ocean.get(basin, -1)
		if ocean != -1:
			dept_to_ocean[dept] = ocean
	var sea_ocean_ms: float = float(
		Time.get_ticks_usec() - sea_ocean_started_usec
	) / 1000.0
	var sea_total_ms: float = float(
		Time.get_ticks_usec() - sea_hierarchy_started_usec
	) / 1000.0
	print(
		(
			"[Admin Timing] sea hierarchy = %.2f ms "
			+ "(regions=%.2f, basins=%.2f, oceans=%.2f)"
		) % [sea_total_ms, sea_region_ms, sea_basin_ms, sea_ocean_ms]
	)
	return [dept_to_region, dept_to_basin, dept_to_ocean]


## Familles de palettes administratives : les cartes terrestres et maritimes
## puisent dans deux ensembles de teintes disjoints (tons doux variés sans bleu
## pour les terres, bleus/cyans/violets pour les mers).
const ADMIN_FAMILY_LAND := 0
const ADMIN_FAMILY_SEA := 1

## Une couleur = une entité dans tout l'export (les PNG administratifs servent
## de cartes d'identifiants). L'espace RGB est découpé en 32^3 « cases » (5 bits
## de poids fort par canal) de 512 couleurs chacune (3 bits de poids faible).
## Une entité reçoit le centre d'une case (teinte visible) et un décalage de
## poids faible (invisible, ≤ 7/255) qui la distingue des autres entités de la
## même case. Les cases des deux familles sont disjointes ; au-delà de leur
## capacité, les ordinaux passent sur les cases restantes (hors gamme douce).
const _ADMIN_CELL_BITS := 3
const _ADMIN_CELL_SLOTS := 512  # (1 << _ADMIN_CELL_BITS) ^ 3
## Nombre de candidats examinés pour éloigner la teinte des voisins déjà colorés.
const _ADMIN_NEIGHBOUR_WINDOW := 12

static var _admin_family_cells: Array = []  # [land PackedInt32Array, sea ...]
static var _admin_family_labs: Array = []  # OKLab des centres, même ordre
static var _admin_overflow_cells := PackedInt32Array()

## Capacité totale d'ordinaux distincts (toutes cases hors noir).
const ADMIN_COLOR_CAPACITY: int = (32 * 32 * 32 - 1) * _ADMIN_CELL_SLOTS


static func _srgb_to_linear(c: float) -> float:
	return c / 12.92 if c <= 0.04045 else pow((c + 0.055) / 1.055, 2.4)


static func _oklab(r: float, g: float, b: float) -> Vector3:
	var lr := _srgb_to_linear(r)
	var lg := _srgb_to_linear(g)
	var lb := _srgb_to_linear(b)
	var l := pow(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb, 1.0 / 3.0)
	var m := pow(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb, 1.0 / 3.0)
	var s := pow(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb, 1.0 / 3.0)
	return Vector3(
		0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
		1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
		0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
	)


static func _admin_cell_center(cell: int) -> Color:
	return Color8(
		((cell >> 10) & 31) * 8 + 4, ((cell >> 5) & 31) * 8 + 4, (cell & 31) * 8 + 4
	)


## Construit (une fois) les cases de chaque famille, triées par teinte puis
## parcourues avec un pas « angle d'or » : deux ordinaux consécutifs tombent
## sur des teintes éloignées d'environ 137°.
static func _ensure_admin_palette() -> void:
	if not _admin_family_cells.is_empty():
		return
	var land: Array = []
	var sea: Array = []
	var overflow := PackedInt32Array()
	for cell in range(1, 32 * 32 * 32):
		var c := _admin_cell_center(cell)
		var lab := _oklab(c.r, c.g, c.b)
		var chroma := Vector2(lab.y, lab.z).length()
		var hue := fposmod(rad_to_deg(atan2(lab.z, lab.y)), 360.0)
		if (lab.x >= 0.74 and lab.x <= 0.90 and chroma >= 0.05 and chroma <= 0.115
				and (hue < 195.0 or hue > 265.0)):
			land.append([hue, lab.x, cell])
		elif (lab.x >= 0.66 and lab.x <= 0.88 and chroma >= 0.035 and chroma <= 0.095
				and hue >= 185.0 and hue <= 290.0):
			sea.append([hue, lab.x, cell])
		else:
			overflow.append(cell)
	_admin_overflow_cells = overflow
	for family in [land, sea]:
		family.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
		var count: int = family.size()
		var stride := maxi(roundi(float(count) * 0.381966), 1)
		while _gcd(stride, count) != 1:
			stride += 1
		var cells := PackedInt32Array()
		var labs := PackedVector3Array()
		cells.resize(count)
		labs.resize(count)
		for index in range(count):
			var cell: int = family[(index * stride) % count][2]
			cells[index] = cell
			var c := _admin_cell_center(cell)
			labs[index] = _oklab(c.r, c.g, c.b)
		_admin_family_cells.append(cells)
		_admin_family_labs.append(labs)


static func _gcd(a: int, b: int) -> int:
	while b != 0:
		var t := a % b
		a = b
		b = t
	return a


static func _admin_cell_and_slot(ordinal: int, family: int) -> Vector2i:
	_ensure_admin_palette()
	var cells: PackedInt32Array = _admin_family_cells[clampi(family, 0, 1)]
	if ordinal < cells.size() * _ADMIN_CELL_SLOTS:
		return Vector2i(cells[ordinal % cells.size()], ordinal / cells.size())
	var overflow_count := _admin_overflow_cells.size()
	return Vector2i(
		_admin_overflow_cells[ordinal % overflow_count], ordinal / overflow_count
	)


## Returns an injective RGBA8 administrative colour for a palette ordinal.
##
## Two distinct ordinals never share a byte-exact colour, whatever their family:
## inside a family, ordinal -> (case, emplacement) is a bijection; the families'
## cases are disjoint; overflow ordinals use the remaining cases with the same
## bijection on the global ordinal. RGB(0,0,0) (case 0) is reserved for no-data.
static func administrative_color_for_ordinal(ordinal: int,
		family: int = ADMIN_FAMILY_LAND) -> Color:
	if ordinal < 0 or ordinal >= ADMIN_COLOR_CAPACITY:
		push_error(
			"Administrative palette exhausted: %d entities exceeds the RGBA8 unique-colour capacity"
			% (ordinal + 1)
		)
		return Color8(255, 0, 255, 255)
	var cell_slot := _admin_cell_and_slot(ordinal, family)
	var cell := cell_slot.x
	var slot := cell_slot.y
	# Décalage centré (4 = milieu de la case pour l'emplacement 0).
	var r := ((cell >> 10) & 31) * 8 + ((slot + 4) & 7)
	var g := ((cell >> 5) & 31) * 8 + (((slot >> 3) + 4) & 7)
	var b := (cell & 31) * 8 + (((slot >> 6) + 4) & 7)
	return Color8(r, g, b, 255)


static func _admin_ordinal_lab(ordinal: int, family: int) -> Vector3:
	_ensure_admin_palette()
	var cells: PackedInt32Array = _admin_family_cells[clampi(family, 0, 1)]
	if ordinal < cells.size() * _ADMIN_CELL_SLOTS:
		var labs: PackedVector3Array = _admin_family_labs[clampi(family, 0, 1)]
		return labs[ordinal % cells.size()]
	var c := administrative_color_for_ordinal(ordinal, family)
	return _oklab(c.r, c.g, c.b)


## Assigns deterministic, byte-exact unique colours to every supplied entity.
## first_ordinal lets the exporter reserve disjoint palette ranges for departments
## and every subsequent hierarchy level, guaranteeing uniqueness across all
## administrative PNGs produced by one export. The entities only permute the
## ordinals of their own range [first_ordinal, first_ordinal + count), so the
## shared namespace is unchanged.
##
## adjacency (optionnel) : {id: {voisin: true}}. Chaque entité choisit, parmi
## les _ADMIN_NEIGHBOUR_WINDOW prochains ordinaux libres, la teinte la plus
## éloignée (OKLab) de celles de ses voisins déjà colorés.
static func assign_colors(group_ids: Array, first_ordinal: int = 0,
		family: int = ADMIN_FAMILY_LAND, adjacency: Dictionary = {}) -> Dictionary:
	var out: Dictionary = {}
	var ordered: Array = []
	var seen: Dictionary = {}
	for gid in group_ids:
		if not seen.has(gid):
			seen[gid] = true
			ordered.append(gid)
	ordered.sort()
	var count := ordered.size()
	if adjacency.is_empty():
		for index in range(count):
			out[ordered[index]] = administrative_color_for_ordinal(first_ordinal + index, family)
		return out
	var pool := PackedInt32Array()
	pool.resize(count)
	for index in range(count):
		pool[index] = first_ordinal + index
	# Teinte de chaque ordinal du vivier, calculée une fois à son entrée dans la
	# fenêtre et déplacée avec lui.
	var pool_labs := PackedVector3Array()
	pool_labs.resize(count)
	var labs_ready := 0
	var chosen_lab: Dictionary = {}
	for head in range(count):
		var window_end := mini(head + _ADMIN_NEIGHBOUR_WINDOW, count)
		while labs_ready < window_end:
			pool_labs[labs_ready] = _admin_ordinal_lab(pool[labs_ready], family)
			labs_ready += 1
		var gid = ordered[head]
		var neighbour_labs: Array = []
		var neighbours: Dictionary = adjacency.get(gid, {})
		for neighbour in neighbours:
			if chosen_lab.has(neighbour):
				neighbour_labs.append(chosen_lab[neighbour])
		var best := head
		if not neighbour_labs.is_empty():
			var best_score := -1.0
			for candidate in range(head, window_end):
				var lab := pool_labs[candidate]
				var score := INF
				for other in neighbour_labs:
					score = minf(score, lab.distance_squared_to(other))
				if score > best_score:
					best_score = score
					best = candidate
		var ordinal := pool[best]
		pool[best] = pool[head]
		pool[head] = ordinal
		var ordinal_lab := pool_labs[best]
		pool_labs[best] = pool_labs[head]
		pool_labs[head] = ordinal_lab
		out[gid] = administrative_color_for_ordinal(ordinal, family)
		chosen_lab[gid] = ordinal_lab
	return out


## Adjacence entre groupes d'un niveau, déduite de l'adjacence des unités
## (départements) et de la table unité -> groupe de ce niveau.
static func group_adjacency(unit_adjacency: Dictionary, unit_to_group: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for unit in unit_adjacency:
		if not unit_to_group.has(unit):
			continue
		var group = unit_to_group[unit]
		for other in unit_adjacency[unit]:
			if not unit_to_group.has(other):
				continue
			var other_group = unit_to_group[other]
			if other_group == group:
				continue
			if not out.has(group):
				out[group] = {}
			(out[group] as Dictionary)[other_group] = true
			if not out.has(other_group):
				out[other_group] = {}
			(out[other_group] as Dictionary)[group] = true
	return out


## Statistiques exprimées dans le poids physique des enfants (nombre de
## cellules au niveau départemental). Utilisées par les régressions pour
## détecter les régions/pays extrêmes et les continents trop petits.
static func measure_group_weights(mapping: Dictionary,
		child_weights: Dictionary = {}) -> Dictionary:
	if mapping.is_empty():
		return {"count": 0, "mean": 0.0, "min": 0, "median": 0, "p95": 0, "max": 0}
	var totals: Dictionary = {}
	for child in mapping.keys():
		var group = mapping[child]
		totals[group] = int(totals.get(group, 0)) + maxi(
			int(child_weights.get(child, 1)), 1
		)
	var sizes: Array = totals.values()
	sizes.sort()
	var total := 0
	for size in sizes:
		total += int(size)
	var mean := float(total) / float(maxi(sizes.size(), 1))
	return {
		"count": sizes.size(),
		"mean": mean,
		"min": int(sizes[0]),
		"median": int(sizes[int(floor(float(sizes.size() - 1) * 0.50))]),
		"p95": int(sizes[int(floor(float(sizes.size() - 1) * 0.95))]),
		"max": int(sizes[-1]),
		"min_to_mean": float(sizes[0]) / maxf(mean, 1.0),
		"max_to_mean": float(sizes[-1]) / maxf(mean, 1.0),
	}


## Extrait les IDs, centres pondérés, poids surfaciques et adjacences. La
## moyenne circulaire de X évite de déplacer les zones traversant la couture.
static func _scan(data: PackedByteArray, w: int, h: int,
		merge: Dictionary) -> Array:
	var native := PGNative.admin()
	if native != null:
		return native.hierarchy_scan(data, w, h, merge)
	var ids: Array = []
	var seen: Dictionary = {}
	var stats: Dictionary = {}
	var adjacency: Dictionary = {}
	for y in range(h):
		for x in range(w):
			var raw := data.decode_u32((y * w + x) * 4)
			if raw == _INVALID_ID:
				continue
			var unit: int = merge.get(raw, raw)
			if not seen.has(unit):
				seen[unit] = true
				ids.append(unit)
				stats[unit] = [0.0, 0.0, 0.0, 0]
				adjacency[unit] = {}
			var values: Array = stats[unit]
			var angle := TAU * (float(x) + 0.5) / float(maxi(w, 1))
			values[0] = float(values[0]) + cos(angle)
			values[1] = float(values[1]) + sin(angle)
			values[2] = float(values[2]) + float(y)
			values[3] = int(values[3]) + 1

			if x + 1 < w:
				_add_pixel_adjacency(data, y * w + x + 1, unit, merge, adjacency)
			if y + 1 < h:
				_add_pixel_adjacency(data, (y + 1) * w + x, unit, merge, adjacency)
			if x == w - 1:
				_add_pixel_adjacency(data, y * w, unit, merge, adjacency)

	var coords: Dictionary = {}
	var weights: Dictionary = {}
	for unit in ids:
		var values: Array = stats[unit]
		var count := maxi(int(values[3]), 1)
		var angle := atan2(float(values[1]), float(values[0]))
		if angle < 0.0:
			angle += TAU
		coords[unit] = Vector2(
			angle * float(w) / TAU - 0.5,
			float(values[2]) / float(count)
		)
		weights[unit] = count
	return [ids, coords, adjacency, weights]


static func _add_pixel_adjacency(data: PackedByteArray, pixel_index: int,
		unit: int, merge: Dictionary, adjacency: Dictionary) -> void:
	var raw := data.decode_u32(pixel_index * 4)
	if raw == _INVALID_ID:
		return
	var neighbor: int = merge.get(raw, raw)
	if neighbor == unit:
		return
	if not adjacency.has(neighbor):
		adjacency[neighbor] = {}
	(adjacency[unit] as Dictionary)[neighbor] = true
	(adjacency[neighbor] as Dictionary)[unit] = true


## Sélectionne les graines une seule fois, puis calcule le plus court chemin
## sur le graphe des voisins vers ces graines. Les propriétaires des graines
## restent immuables pendant toute l'agrégation.
static func _stable_nearest_groups(units: Array, adjacency: Dictionary,
		coords: Dictionary, weights: Dictionary, target_count: int,
		w: int, h: int, radius_km: float, bridge_limit_km: float,
		keep_components_separate: bool, gen: Array,
		component_seed_floor: int = 1) -> Dictionary:
	if units.is_empty():
		return {}
	var components := _connected_components(units, adjacency)
	var seed_target := clampi(target_count, 1, units.size())
	if keep_components_separate:
		var required_component_seeds := 0
		for component in components:
			required_component_seeds += mini(
				maxi(component_seed_floor, 1), (component as Array).size()
			)
		seed_target = mini(units.size(), maxi(seed_target, required_component_seeds))
	var seeds := _select_fixed_seeds(
		units, components, coords, weights, seed_target, w, h,
		keep_components_separate, component_seed_floor
	)

	var owner: Dictionary = {}
	var distance: Dictionary = {}
	var seed_group: Dictionary = {}
	var heap_nodes: Array = []
	var heap_distances: Array = []
	for seed in seeds:
		var gid: int = gen[0]
		gen[0] += 1
		seed_group[seed] = gid
		owner[seed] = seed
		distance[seed] = 0.0
		_heap_push(heap_nodes, heap_distances, seed, 0.0)

	var allowed: Dictionary = {}
	for unit in units:
		allowed[unit] = true

	while not heap_nodes.is_empty():
		var item := _heap_pop(heap_nodes, heap_distances)
		var current: int = item[0]
		var current_distance: float = item[1]
		if current_distance > float(distance.get(current, INF)) + _DIST_EPSILON:
			continue
		for neighbor in (adjacency.get(current, {}) as Dictionary).keys():
			if not allowed.has(neighbor):
				continue
			var step := maxf(sqrt(_map_distance_squared(
				coords.get(current, Vector2.ZERO),
				coords.get(neighbor, Vector2.ZERO), w, h
			)), _DIST_EPSILON)
			var candidate := current_distance + step
			var old_distance := float(distance.get(neighbor, INF))
			var candidate_owner: int = owner[current]
			var old_owner: int = owner.get(neighbor, 0x7FFFFFFF)
			if candidate < old_distance - _DIST_EPSILON or (
					absf(candidate - old_distance) <= _DIST_EPSILON
					and candidate_owner < old_owner):
				distance[neighbor] = candidate
				owner[neighbor] = candidate_owner
				_heap_push(heap_nodes, heap_distances, neighbor, candidate)

	var result: Dictionary = {}
	for unit in units:
		if owner.has(unit):
			result[unit] = seed_group[owner[unit]]

	# Une composante sans graine ne peut pas être atteinte par le graphe. Elle
	# rejoint en bloc la graine géographiquement la plus proche seulement dans
	# la limite physique autorisée; sinon elle conserve son indépendance.
	for component in components:
		if component.is_empty() or result.has(component[0]):
			continue
		var representative := _representative(component, coords, weights, w)
		var nearest_seed: int = -1
		var nearest_distance := INF
		for seed in seeds:
			var angular := sqrt(_map_distance_squared(
				coords.get(representative, Vector2.ZERO),
				coords.get(seed, Vector2.ZERO), w, h
			))
			var physical_km := angular * radius_km
			if physical_km < nearest_distance:
				nearest_distance = physical_km
				nearest_seed = seed
		var gid := -1
		if not keep_components_separate and nearest_seed != -1 and (
				bridge_limit_km < 0.0 or nearest_distance <= bridge_limit_km):
			gid = int(seed_group[nearest_seed])
		else:
			gid = int(gen[0])
			gen[0] += 1
		for unit in component:
			result[unit] = gid
	return result


static func _select_fixed_seeds(units: Array, components: Array,
		coords: Dictionary, weights: Dictionary, target_count: int,
		w: int, h: int, keep_components_separate: bool,
		component_seed_floor: int = 1) -> Array:
	if units.is_empty() or components.is_empty():
		return []

	# Le quota de graines est calculé séparément pour chaque masse terrestre.
	# Auparavant, une graine choisie sur le continent principal pouvait priver un
	# autre grand continent de toute graine : celui-ci devenait alors une seule
	# région ou un seul pays gigantesque. La répartition proportionnelle à la
	# surface réelle des enfants borne ce phénomène sans déplacer les références.
	var effective_target := clampi(target_count, 1, units.size())
	var component_reservations: Array = []
	var reserved := 0
	for component in components:
		var reservation := 0
		if keep_components_separate:
			reservation = mini(
				maxi(component_seed_floor, 1), (component as Array).size()
			)
		component_reservations.append(reservation)
		reserved += reservation
	if keep_components_separate:
		effective_target = mini(units.size(), maxi(effective_target, reserved))
	var component_weights: Array = []
	var total_weight := 0.0
	for component in components:
		var component_weight := float(_sum_weights(component, weights))
		component_weights.append(component_weight)
		total_weight += component_weight
	total_weight = maxf(total_weight, 1.0)

	var quotas: Array = []
	var remainders: Array = []
	var allocated := 0
	var distributable := maxi(effective_target - reserved, 0)
	for index in range(components.size()):
		var exact := float(distributable) * float(component_weights[index]) / total_weight
		var quota := int(floor(exact)) + int(component_reservations[index])
		quota = mini(quota, (components[index] as Array).size())
		quotas.append(quota)
		remainders.append(exact - floor(exact))
		allocated += quota

	# Méthode des plus forts restes. Le score de poids départage les fractions
	# identiques et garantit que les grandes composantes sont servies d'abord.
	while allocated < effective_target:
		var best_index := -1
		var best_remainder := -INF
		var best_weight := -1.0
		for index in range(components.size()):
			if int(quotas[index]) >= (components[index] as Array).size():
				continue
			var remainder := float(remainders[index])
			var component_weight := float(component_weights[index])
			if remainder > best_remainder or (
					is_equal_approx(remainder, best_remainder)
					and component_weight > best_weight):
				best_index = index
				best_remainder = remainder
				best_weight = component_weight
		if best_index == -1:
			break
		quotas[best_index] = int(quotas[best_index]) + 1
		# Un plus fort reste ne reçoit qu'une unité. Si des places demeurent à
		# cause de composantes saturées, un nouveau tour pondé les distribue.
		remainders[best_index] = -1.0
		allocated += 1

	var seeds: Array = []
	for index in range(components.size()):
		seeds.append_array(_select_component_seeds(
			components[index], int(quotas[index]), coords, weights, w, h
		))
	return seeds


static func _select_component_seeds(component: Array, quota: int,
		coords: Dictionary, weights: Dictionary, w: int, h: int) -> Array:
	if component.is_empty() or quota <= 0:
		return []
	var seed_limit: int = mini(quota, component.size())
	if component.size() * seed_limit <= _SEED_EXACT_PAIR_BUDGET:
		return _select_component_seeds_exact(
			component, seed_limit, coords, weights, w, h
		)

	var candidates: Array = _build_seed_candidates(
		component, seed_limit, coords, weights, w, h
	)
	if candidates.size() < seed_limit:
		# This should only happen for extremely degenerate coordinate sets. Exact
		# selection preserves correctness rather than returning too few seeds.
		return _select_component_seeds_exact(
			component, seed_limit, coords, weights, w, h
		)
	return _select_component_seeds_from_candidates(
		component, candidates, seed_limit, coords, weights, w, h
	)


static func _select_component_seeds_exact(component: Array, seed_limit: int,
		coords: Dictionary, weights: Dictionary, w: int, h: int) -> Array:
	var first := _representative(component, coords, weights, w)
	var seeds: Array = [first]
	var selected := {first: true}
	var nearest_distance: Dictionary = {}
	var first_position: Vector2 = coords.get(first, Vector2.ZERO)
	for unit in component:
		nearest_distance[unit] = _map_distance_squared(
			coords.get(unit, Vector2.ZERO), first_position, w, h
		)

	while seeds.size() < seed_limit:
		var best_unit: int = -1
		var best_score := -1.0
		for unit in component:
			if selected.has(unit):
				continue
			var weight_factor := pow(maxf(float(weights.get(unit, 1)), 1.0), 0.08)
			var score := float(nearest_distance[unit]) * weight_factor
			if score > best_score:
				best_score = score
				best_unit = unit
		if best_unit == -1:
			break
		seeds.append(best_unit)
		selected[best_unit] = true
		var best_position: Vector2 = coords.get(best_unit, Vector2.ZERO)
		for unit in component:
			if selected.has(unit):
				continue
			var candidate_distance := _map_distance_squared(
				coords.get(unit, Vector2.ZERO), best_position, w, h
			)
			if candidate_distance < float(nearest_distance[unit]):
				nearest_distance[unit] = candidate_distance
	return seeds


static func _build_seed_candidates(component: Array, seed_limit: int,
		coords: Dictionary, weights: Dictionary, w: int, h: int) -> Array:
	var desired_bins: int = mini(
		component.size(),
		maxi(_SEED_MIN_CANDIDATES, seed_limit * _SEED_CANDIDATE_FACTOR)
	)
	if desired_bins >= component.size():
		return component.duplicate()

	var aspect: float = maxf(float(maxi(w, 1)) / float(maxi(h, 1)), 0.125)
	var grid_x: int = maxi(1, roundi(sqrt(float(desired_bins) * aspect)))
	var grid_y: int = maxi(1, ceili(float(desired_bins) / float(grid_x)))
	var best_by_bin: Dictionary = {}
	var distance_by_bin: Dictionary = {}
	var weight_by_bin: Dictionary = {}
	var fw: float = float(maxi(w, 1))
	var fh: float = float(maxi(h, 1))

	for unit in component:
		var position: Vector2 = coords.get(unit, Vector2.ZERO)
		var normalized_x: float = fposmod(position.x + 0.5, fw) / fw
		var normalized_y: float = clampf((position.y + 0.5) / fh, 0.0, 0.999999)
		var bin_x: int = clampi(int(floor(normalized_x * float(grid_x))), 0, grid_x - 1)
		var bin_y: int = clampi(int(floor(normalized_y * float(grid_y))), 0, grid_y - 1)
		var bin_key: int = bin_y * grid_x + bin_x
		var bin_center := Vector2(
			(float(bin_x) + 0.5) * fw / float(grid_x) - 0.5,
			(float(bin_y) + 0.5) * fh / float(grid_y) - 0.5
		)
		var distance_to_center: float = _map_distance_squared(
			position, bin_center, w, h
		)
		var unit_weight: float = maxf(float(weights.get(unit, 1)), 1.0)
		if (
			not best_by_bin.has(bin_key)
			or distance_to_center < float(distance_by_bin[bin_key]) - _DIST_EPSILON
			or (
				absf(distance_to_center - float(distance_by_bin[bin_key])) <= _DIST_EPSILON
				and unit_weight > float(weight_by_bin[bin_key])
			)
		):
			best_by_bin[bin_key] = unit
			distance_by_bin[bin_key] = distance_to_center
			weight_by_bin[bin_key] = unit_weight

	var bin_keys: Array = best_by_bin.keys()
	bin_keys.sort()
	var candidates: Array = []
	var seen: Dictionary = {}
	for bin_key in bin_keys:
		var candidate = best_by_bin[bin_key]
		candidates.append(candidate)
		seen[candidate] = true

	# Sparse/fragmented land can occupy fewer spatial bins than the seed count.
	# Fill deterministically from the original component so the candidate path
	# always has enough choices while remaining O(N).
	var fill_target: int = mini(
		component.size(), maxi(seed_limit, seed_limit * 2)
	)
	if candidates.size() < fill_target:
		var stride: float = float(component.size()) / float(maxi(fill_target, 1))
		var cursor := 0.0
		var guard := 0
		while candidates.size() < fill_target and guard < fill_target * 3:
			var source_index: int = mini(int(floor(cursor)), component.size() - 1)
			var unit = component[source_index]
			if not seen.has(unit):
				seen[unit] = true
				candidates.append(unit)
			cursor += stride
			guard += 1
		if candidates.size() < fill_target:
			for unit in component:
				if not seen.has(unit):
					seen[unit] = true
					candidates.append(unit)
					if candidates.size() >= fill_target:
						break
	return candidates


static func _select_component_seeds_from_candidates(component: Array,
		candidates: Array, seed_limit: int, coords: Dictionary,
		weights: Dictionary, w: int, h: int) -> Array:
	var first: int = _representative(component, coords, weights, w)
	var candidate_ids := candidates.duplicate()
	if not candidate_ids.has(first):
		candidate_ids.append(first)
	var candidate_count: int = candidate_ids.size()
	var positions := PackedVector2Array()
	positions.resize(candidate_count)
	var weight_factors := PackedFloat32Array()
	weight_factors.resize(candidate_count)
	var nearest := PackedFloat64Array()
	nearest.resize(candidate_count)
	var selected := PackedByteArray()
	selected.resize(candidate_count)
	selected.fill(0)
	var first_index := -1
	for index in range(candidate_count):
		var unit = candidate_ids[index]
		positions[index] = coords.get(unit, Vector2.ZERO)
		weight_factors[index] = pow(
			maxf(float(weights.get(unit, 1)), 1.0), 0.08
		)
		if int(unit) == first:
			first_index = index
	if first_index < 0:
		return _select_component_seeds_exact(
			component, seed_limit, coords, weights, w, h
		)

	var seeds: Array = [first]
	selected[first_index] = 1
	var first_position: Vector2 = positions[first_index]
	for index in range(candidate_count):
		nearest[index] = _map_distance_squared(
			positions[index], first_position, w, h
		)

	while seeds.size() < seed_limit:
		var best_index := -1
		var best_score := -1.0
		var best_id := 0x7FFFFFFF
		for index in range(candidate_count):
			if selected[index] != 0:
				continue
			var score: float = float(nearest[index]) * float(weight_factors[index])
			var candidate_id := int(candidate_ids[index])
			if (
				score > best_score + _DIST_EPSILON
				or (
					absf(score - best_score) <= _DIST_EPSILON
					and candidate_id < best_id
				)
			):
				best_score = score
				best_index = index
				best_id = candidate_id
		if best_index < 0:
			break
		selected[best_index] = 1
		seeds.append(candidate_ids[best_index])
		var best_position: Vector2 = positions[best_index]
		for index in range(candidate_count):
			if selected[index] != 0:
				continue
			var candidate_distance: float = _map_distance_squared(
				positions[index], best_position, w, h
			)
			if candidate_distance < nearest[index]:
				nearest[index] = candidate_distance
	return seeds


## Scinde les groupes qui dépassent une borne physique relative à la taille
## moyenne cible. Chaque scission refait une affectation à des graines fixes
## uniquement parmi les enfants du groupe : aucun voisin ne peut être avalé et
## les masques/continuités d'origine restent inchangés.
static func _split_oversized_groups(mapping: Dictionary, adjacency: Dictionary,
		coords: Dictionary, weights: Dictionary, target_weight: float,
		max_factor: float, w: int, h: int, radius_km: float, gen: Array,
		keep_components_separate: bool = true) -> Dictionary:
	if mapping.is_empty() or target_weight <= 0.0:
		return mapping
	var current := mapping.duplicate()
	var maximum_weight := target_weight * max_factor
	for _pass in range(3):
		var children_by_group := _invert(current)
		var changed := false
		var next := current.duplicate()
		for group in children_by_group.keys():
			var children: Array = children_by_group[group]
			var group_weight := float(_sum_weights(children, weights))
			if group_weight <= maximum_weight or children.size() <= 1:
				continue
			var split_count := clampi(
				int(ceil(group_weight / target_weight)), 2, children.size()
			)
			var local := _stable_nearest_groups(
				children, adjacency, coords, weights, split_count,
				w, h, radius_km, -1.0, keep_components_separate, gen
			)
			for child in children:
				next[child] = local.get(child, group)
			changed = true
		current = next
		if not changed:
			break
	return current


## Fusionne les groupes trop petits uniquement avec un voisin frontalier.
## L'ancienne fusion au centre géographique pouvait sauter par-dessus un groupe
## intermédiaire et créer une enclave dans un autre continent. Le score donne la
## priorité à la frontière partagée, puis à la distance des centres ; chaque
## fusion conserve donc la continuité du groupe source et du groupe receveur.
static func _merge_undersized_groups(mapping: Dictionary,
		unit_adjacency: Dictionary, unit_coords: Dictionary,
		unit_weights: Dictionary, w: int, h: int, minimum_weight: float,
		minimum_children: int = 1, maximum_weight: float = INF) -> Dictionary:
	if mapping.is_empty():
		return mapping
	var current := mapping.duplicate()
	var merge_guard := maxi(mapping.size(), 1)
	for _pass in range(merge_guard):
		var group_ids := _unique_values(current)
		group_ids.sort()
		if group_ids.size() <= 1:
			break
		var children_by_group := _invert(current)
		var group_info := _aggregate_geometry(
			group_ids, children_by_group, unit_coords, unit_weights, w
		)
		var group_coords: Dictionary = group_info[0]
		var group_weights: Dictionary = group_info[1]
		var changed := false

		for group in group_ids:
			var children: Array = children_by_group.get(group, [])
			var source_weight := float(group_weights.get(group, 0))
			if (
				children.size() >= maxi(minimum_children, 1)
				and source_weight + _DIST_EPSILON >= minimum_weight
			):
				continue

			var boundary_counts: Dictionary = {}
			for child in children:
				for neighbor in (unit_adjacency.get(child, {}) as Dictionary).keys():
					var candidate = current.get(neighbor, -1)
					if candidate == -1 or candidate == group:
						continue
					boundary_counts[candidate] = int(
						boundary_counts.get(candidate, 0)
					) + 1
			if boundary_counts.is_empty():
				# Une île réellement isolée reste autonome. La rattacher seulement
				# par proximité recréerait précisément un territoire détaché.
				continue

			var candidates: Array = boundary_counts.keys()
			candidates.sort()
			var best = -1
			var best_within_max := false
			var best_boundary := -1
			var best_distance := INF
			var best_combined_weight := INF
			for candidate in candidates:
				var combined_weight := source_weight + float(
					group_weights.get(candidate, 0)
				)
				var within_max := combined_weight <= maximum_weight + _DIST_EPSILON
				var boundary := int(boundary_counts[candidate])
				var distance := _map_distance_squared(
					group_coords.get(group, Vector2.ZERO),
					group_coords.get(candidate, Vector2.ZERO), w, h
				)
				var better: bool = best == -1
				if not better and within_max != best_within_max:
					better = within_max
				elif not better and within_max and best_within_max:
					better = (
						boundary > best_boundary
						or (
							boundary == best_boundary
							and distance < best_distance - _DIST_EPSILON
						)
					)
				elif not better and not within_max and not best_within_max:
					better = (
						combined_weight < best_combined_weight - _DIST_EPSILON
						or (
							absf(combined_weight - best_combined_weight) <= _DIST_EPSILON
							and boundary > best_boundary
						)
					)
				if better:
					best = candidate
					best_within_max = within_max
					best_boundary = boundary
					best_distance = distance
					best_combined_weight = combined_weight

			if best == -1:
				continue
			for child in children:
				current[child] = best
			changed = true
			# Recalculer poids, centres et frontières après chaque fusion.
			break
		if not changed:
			break
	return current


## Vérifie la continuité topologique de chaque groupe sur un graphe connecté.
## Les tests l'utilisent pour empêcher le retour des enclaves continentales.
static func groups_are_contiguous(mapping: Dictionary,
		unit_adjacency: Dictionary) -> bool:
	for children_value in _invert(mapping).values():
		var children: Array = children_value
		if _connected_components(children, unit_adjacency).size() > 1:
			return false
	return true


## Autorise les îles entières, mais refuse qu'une composante secondaire soit
## bordée par un autre groupe. Une entité peut ainsi avoir des dépendances
## insulaires sans former une enclave au milieu d'un autre pays ou continent.
static func groups_have_no_land_enclaves(mapping: Dictionary,
		unit_adjacency: Dictionary) -> bool:
	for children_value in _invert(mapping).values():
		var children: Array = children_value
		var components := _connected_components(children, unit_adjacency)
		if components.size() <= 1:
			continue
		var primary_index := 0
		for index in range(1, components.size()):
			if (components[index] as Array).size() > (components[primary_index] as Array).size():
				primary_index = index
		for index in range(components.size()):
			if index == primary_index:
				continue
			var component_value = components[index]
			var component: Array = component_value
			for unit in component:
				for neighbor in (unit_adjacency.get(unit, {}) as Dictionary).keys():
					if mapping.get(neighbor, -1) != mapping.get(unit, -1):
						return false
	return true


## Absorbe uniquement les petites composantes territoriales qui sont dominées
## par un autre pays. Deux cas sont couverts :
##   1. enclave terrestre : la composante touche directement d'autres régions ;
##   2. enclave/îlot d'archipel : aucun contact terrestre, mais les régions
##      étrangères proches appartiennent très majoritairement au même pays.
##
## La limite de poids évite de déplacer une vraie masse territoriale et la
## limite max_country_weight empêche le nettoyage de recréer un pays géant.
static func _absorb_small_country_enclaves(mapping: Dictionary,
		adjacency: Dictionary, coords: Dictionary, weights: Dictionary,
		target_weight: float, max_factor: float, w: int, h: int, radius_km: float,
		proximity_limit_km: float, max_fraction: float, dominance: float) -> Dictionary:
	if mapping.is_empty() or target_weight <= 0.0:
		return mapping
	var result := mapping.duplicate()
	var maximum_component_weight := target_weight * max_fraction
	var maximum_country_weight := target_weight * max_factor

	# Plusieurs passes sont utiles lorsqu'une micro-enclave appartient à un pays
	# qui disparaît lui-même pendant le nettoyage. Le nombre est volontairement
	# borné afin que l'opération reste déterministe et bon marché.
	for _pass in range(4):
		var country_ids := _unique_values(result)
		if country_ids.size() <= 1:
			break
		var children_by_country := _invert(result)
		var country_weights: Dictionary = {}
		for country in country_ids:
			country_weights[country] = _sum_weights(
				children_by_country.get(country, []), weights
			)
		var changed := false

		for country in country_ids:
			var children: Array = children_by_country.get(country, [])
			if children.is_empty():
				continue

			# D'abord les composantes réellement détachées, comme dans le premier
			# correctif. Ensuite, on ajoute les poches situées derrière un point
			# d'articulation : elles sont topologiquement connectées au pays, mais
			# uniquement par un goulot d'une région. C'est le cas des pseudo-enclaves
			# qui restaient visibles sur pays_map malgré le premier nettoyage.
			var candidates: Array = _connected_components(children, adjacency)
			candidates.append_array(_country_articulation_pockets(children, adjacency, weights))
			var seen_candidates: Dictionary = {}
			for component_value in candidates:
				var component: Array = component_value
				if component.is_empty():
					continue
				var signature := _component_signature(component)
				if seen_candidates.has(signature):
					continue
				seen_candidates[signature] = true
				var still_owned: Array = []
				for region in component:
					if int(result.get(region, -1)) == int(country):
						still_owned.append(region)
				if still_owned.is_empty() or still_owned.size() == children.size():
					continue
				var component_weight := float(_sum_weights(still_owned, weights))
				if component_weight > maximum_component_weight:
					continue

				var candidate := _dominant_country_around_component(
					still_owned, int(country), result, adjacency, coords, weights,
					w, h, radius_km, proximity_limit_km
				)
				var target_country := int(candidate[0])
				var target_dominance := float(candidate[1])
				if target_country == -1 or target_country == int(country):
					continue
				if target_dominance + _DIST_EPSILON < dominance:
					continue
				if (
					float(country_weights.get(target_country, 0)) + component_weight
					> maximum_country_weight
				):
					continue

				for region in still_owned:
					result[region] = target_country
				country_weights[country] = maxi(
					int(country_weights.get(country, 0)) - int(component_weight), 0
				)
				country_weights[target_country] = int(
					country_weights.get(target_country, 0)
				) + int(component_weight)
				changed = true

		if not changed:
			break
	return result


## Retourne les petites branches d'un pays qui ne restent connectées au
## territoire principal que par un seul noeud d'articulation. On ne coupe rien
## dans les données : le retrait est uniquement logique pour identifier la poche.
static func _country_articulation_pockets(children: Array, adjacency: Dictionary,
		weights: Dictionary) -> Array:
	if children.size() < 4:
		return []
	var allowed: Dictionary = {}
	for child in children:
		allowed[child] = true
	var local_adjacency: Dictionary = {}
	for child in children:
		local_adjacency[child] = {}
		for neighbor in (adjacency.get(child, {}) as Dictionary).keys():
			if allowed.has(neighbor):
				(local_adjacency[child] as Dictionary)[neighbor] = true

	var pockets: Array = []
	for articulation in _articulation_points(children, local_adjacency):
		var remaining: Array = []
		for child in children:
			if child != articulation:
				remaining.append(child)
		if remaining.is_empty():
			continue
		var components := _connected_components(remaining, local_adjacency)
		if components.size() <= 1:
			continue
		var largest_index := -1
		var largest_weight := -1
		for i in range(components.size()):
			var component_weight := _sum_weights(components[i], weights)
			if component_weight > largest_weight:
				largest_weight = component_weight
				largest_index = i
		for i in range(components.size()):
			if i != largest_index:
				pockets.append(components[i])
	return pockets


static func _articulation_points(nodes: Array, adjacency: Dictionary) -> Array:
	var visited: Dictionary = {}
	var discovery: Dictionary = {}
	var low: Dictionary = {}
	var parent: Dictionary = {}
	var points: Dictionary = {}
	var clock := [0]
	for node in nodes:
		if not visited.has(node):
			_articulation_dfs(node, adjacency, visited, discovery, low, parent, points, clock)
	var result: Array = points.keys()
	result.sort()
	return result


static func _articulation_dfs(node, adjacency: Dictionary, visited: Dictionary,
		discovery: Dictionary, low: Dictionary, parent: Dictionary,
		points: Dictionary, clock: Array) -> void:
	visited[node] = true
	discovery[node] = int(clock[0])
	low[node] = int(clock[0])
	clock[0] = int(clock[0]) + 1
	var child_count := 0
	for neighbor in (adjacency.get(node, {}) as Dictionary).keys():
		if not visited.has(neighbor):
			parent[neighbor] = node
			child_count += 1
			_articulation_dfs(
				neighbor, adjacency, visited, discovery, low, parent, points, clock
			)
			low[node] = mini(int(low[node]), int(low[neighbor]))
			if not parent.has(node) and child_count > 1:
				points[node] = true
			elif parent.has(node) and int(low[neighbor]) >= int(discovery[node]):
				points[node] = true
		elif parent.get(node, null) != neighbor:
			low[node] = mini(int(low[node]), int(discovery[neighbor]))


static func _component_signature(component: Array) -> String:
	var ordered := component.duplicate()
	ordered.sort()
	var parts: PackedStringArray = []
	for value in ordered:
		parts.append(str(value))
	return ",".join(parts)


## Retourne [country_id, dominance]. La priorité va aux contacts terrestres :
## une enclave qui touche uniquement un pays hôte obtient une dominance de 1.
## Pour une petite île sans contact terrestre, on utilise une influence locale
## inversement proportionnelle à la distance des régions voisines.
static func _dominant_country_around_component(component: Array, own_country: int,
		mapping: Dictionary, adjacency: Dictionary, coords: Dictionary,
		weights: Dictionary, w: int, h: int, radius_km: float,
		proximity_limit_km: float) -> Array:
	var boundary_votes: Dictionary = {}
	var boundary_total := 0.0
	for region in component:
		for neighbor in (adjacency.get(region, {}) as Dictionary).keys():
			var other_country := int(mapping.get(neighbor, -1))
			if other_country == -1 or other_country == own_country:
				continue
			# Une frontière entre deux grosses régions ne doit pas compter des
			# centaines de fois plus qu'une autre : le poids est très faiblement
			# surfacique et reste surtout topologique.
			var vote := pow(maxf(float(weights.get(neighbor, 1)), 1.0), 0.10)
			boundary_votes[other_country] = float(
				boundary_votes.get(other_country, 0.0)
			) + vote
			boundary_total += vote
	if boundary_total > 0.0:
		return _dominant_vote(boundary_votes, boundary_total)

	if proximity_limit_km <= 0.0:
		return [-1, 0.0]
	var center := _weighted_center(component, coords, weights, w)
	var nearby_votes: Dictionary = {}
	var nearby_total := 0.0
	for region in mapping.keys():
		var other_country := int(mapping.get(region, -1))
		if other_country == -1 or other_country == own_country:
			continue
		var distance_km := sqrt(_map_distance_squared(
			center, coords.get(region, Vector2.ZERO), w, h
		)) * radius_km
		if distance_km > proximity_limit_km:
			continue
		var influence := (
			pow(maxf(float(weights.get(region, 1)), 1.0), 0.08)
			/ maxf(distance_km, 0.5)
		)
		nearby_votes[other_country] = float(nearby_votes.get(other_country, 0.0)) + influence
		nearby_total += influence
	if nearby_total <= 0.0:
		return [-1, 0.0]
	return _dominant_vote(nearby_votes, nearby_total)


static func _dominant_vote(votes: Dictionary, total: float) -> Array:
	var winner := -1
	var winner_vote := -1.0
	for country in votes.keys():
		var vote := float(votes[country])
		if vote > winner_vote or (is_equal_approx(vote, winner_vote) and int(country) < winner):
			winner = int(country)
			winner_vote = vote
	if winner == -1 or total <= 0.0:
		return [-1, 0.0]
	return [winner, winner_vote / total]


static func _sum_weights(units: Array, weights: Dictionary) -> int:
	var total := 0
	for unit in units:
		total += maxi(int(weights.get(unit, 1)), 1)
	return total


static func _connected_components(units: Array, adjacency: Dictionary) -> Array:
	var allowed: Dictionary = {}
	for unit in units:
		allowed[unit] = true
	var visited: Dictionary = {}
	var components: Array = []
	for start in units:
		if visited.has(start):
			continue
		var component: Array = []
		var queue: Array = [start]
		visited[start] = true
		var head := 0
		while head < queue.size():
			var current = queue[head]
			head += 1
			component.append(current)
			for neighbor in (adjacency.get(current, {}) as Dictionary).keys():
				if allowed.has(neighbor) and not visited.has(neighbor):
					visited[neighbor] = true
					queue.append(neighbor)
		components.append(component)
	return components


## Conserve intégralement les composantes qui ont assez d'unités pour porter
## le niveau hiérarchique suivant. Une petite mer demeure visible à son niveau
## courant au lieu d'être promue artificiellement jusqu'à l'échelle océanique.
static func _units_in_components_at_least(units: Array, adjacency: Dictionary,
		minimum_size: int) -> Array:
	var result: Array = []
	for component in _connected_components(units, adjacency):
		if (component as Array).size() >= minimum_size:
			result.append_array(component)
	return result


static func _representative(units: Array, coords: Dictionary,
		weights: Dictionary, w: int) -> int:
	if units.is_empty():
		return -1
	var center := _weighted_center(units, coords, weights, w)
	var best = units[0]
	var best_distance := INF
	for unit in units:
		var position: Vector2 = coords.get(unit, Vector2.ZERO)
		var dx := absf(position.x - center.x)
		dx = minf(dx, float(w) - dx)
		var dy := position.y - center.y
		var distance_squared := dx * dx + dy * dy
		if distance_squared < best_distance:
			best_distance = distance_squared
			best = unit
	return int(best)


static func _weighted_center(units: Array, coords: Dictionary,
		weights: Dictionary, w: int) -> Vector2:
	var sum_cos := 0.0
	var sum_sin := 0.0
	var sum_y := 0.0
	var sum_weight := 0.0
	for unit in units:
		var position: Vector2 = coords.get(unit, Vector2.ZERO)
		var weight := maxf(float(weights.get(unit, 1)), 1.0)
		var angle := TAU * (position.x + 0.5) / float(maxi(w, 1))
		sum_cos += cos(angle) * weight
		sum_sin += sin(angle) * weight
		sum_y += position.y * weight
		sum_weight += weight
	var center_angle := atan2(sum_sin, sum_cos)
	if center_angle < 0.0:
		center_angle += TAU
	return Vector2(
		center_angle * float(w) / TAU - 0.5,
		sum_y / maxf(sum_weight, 1.0)
	)


## Distance angulaire (radians²), raccordée en longitude. Grille équivalente
## de Lambert de PGPlanetGridContract : ligne 0 au nord, Y linéaire en
## sin(latitude). Multipliée par le rayon, sa racine donne des km.
static func _map_distance_squared(a: Vector2, b: Vector2, w: int, h: int) -> float:
	var dx_pixels := absf(a.x - b.x)
	dx_pixels = minf(dx_pixels, maxf(float(w) - dx_pixels, 0.0))
	var dx := dx_pixels * TAU / float(maxi(w, 1))
	var latitude_a := _row_latitude(a.y, h)
	var latitude_b := _row_latitude(b.y, h)
	var dy := latitude_a - latitude_b
	dx *= maxf(cos((latitude_a + latitude_b) * 0.5), 0.05)
	return dx * dx + dy * dy


## Latitude (radians) du centre d'une ligne fractionnaire y.
static func _row_latitude(y: float, h: int) -> float:
	return asin(clampf(1.0 - 2.0 * (y + 0.5) / float(maxi(h, 1)), -1.0, 1.0))


static func _heap_push(nodes: Array, distances: Array, node: int, value: float) -> void:
	nodes.append(node)
	distances.append(value)
	var index := nodes.size() - 1
	while index > 0:
		var parent := (index - 1) >> 1
		if float(distances[parent]) <= value:
			break
		nodes[index] = nodes[parent]
		distances[index] = distances[parent]
		index = parent
	nodes[index] = node
	distances[index] = value


static func _heap_pop(nodes: Array, distances: Array) -> Array:
	var result_node = nodes[0]
	var result_distance: float = distances[0]
	var last_node = nodes.pop_back()
	var last_distance = distances.pop_back()
	if not nodes.is_empty():
		var index := 0
		while true:
			var left := index * 2 + 1
			if left >= nodes.size():
				break
			var right := left + 1
			var child := left
			if right < nodes.size() and float(distances[right]) < float(distances[left]):
				child = right
			if float(distances[child]) >= float(last_distance):
				break
			nodes[index] = nodes[child]
			distances[index] = distances[child]
			index = child
		nodes[index] = last_node
		distances[index] = last_distance
	return [result_node, result_distance]


static func _adj_children(group_ids: Array, group_children: Dictionary,
		child_adjacency: Dictionary) -> Dictionary:
	var child_to_group: Dictionary = {}
	for group in group_ids:
		for child in (group_children.get(group, []) as Array):
			child_to_group[child] = group
	var adjacency: Dictionary = {}
	for group in group_ids:
		adjacency[group] = {}
	for child in child_adjacency.keys():
		var group_a: int = child_to_group.get(child, -1)
		if group_a == -1:
			continue
		for neighbor in (child_adjacency[child] as Dictionary).keys():
			var group_b: int = child_to_group.get(neighbor, -1)
			if group_b == -1 or group_b == group_a:
				continue
			(adjacency[group_a] as Dictionary)[group_b] = true
			(adjacency[group_b] as Dictionary)[group_a] = true
	return adjacency


static func _aggregate_geometry(group_ids: Array, group_children: Dictionary,
		child_coords: Dictionary, child_weights: Dictionary, w: int) -> Array:
	var coords: Dictionary = {}
	var weights: Dictionary = {}
	for group in group_ids:
		var children: Array = group_children.get(group, [])
		coords[group] = _weighted_center(children, child_coords, child_weights, w)
		var total_weight := 0
		for child in children:
			total_weight += int(child_weights.get(child, 1))
		weights[group] = maxi(total_weight, 1)
	return [coords, weights]


## Une composante maritime salée monte dans la hiérarchie lorsqu'elle touche
## au moins une zone terrestre déjà présente dans la hiérarchie. C'est la
## relation côte→terre, et non sa surface ni le nombre total de pays, qui rend
## la composante admissible. Les lacs restent exclus par le masque d'eau douce.
static func _eligible_sea_units_from_contacts(sea_units: Array,
		sea_adjacency: Dictionary, contacts: Dictionary,
		saltwater_units: Dictionary, land_hierarchy: Array) -> Array:
	if land_hierarchy.size() < 2:
		return []
	var native := PGNative.admin()
	if native != null:
		return native.eligible_sea_units_from_contacts(
			sea_units, sea_adjacency, contacts, saltwater_units, land_hierarchy
		)
	var dept_to_region: Dictionary = land_hierarchy[0]
	var dept_to_country: Dictionary = land_hierarchy[1]
	var saltwater_candidates: Array = []
	for sea_unit in sea_units:
		if saltwater_units.has(sea_unit):
			saltwater_candidates.append(sea_unit)
	var eligible: Array = []
	var saltwater_components := _connected_components(
		saltwater_candidates, sea_adjacency
	)
	var anchored_components := 0
	for component_value in saltwater_components:
		var component: Array = component_value
		if component.size() < 3:
			continue
		var land_regions: Dictionary = {}
		var land_countries: Dictionary = {}
		for sea_unit in component:
			var unit_contacts: Dictionary = contacts.get(sea_unit, {})
			for land_unit in unit_contacts.keys():
				var region: int = int(dept_to_region.get(land_unit, -1))
				var country: int = int(dept_to_country.get(land_unit, -1))
				if region != -1:
					land_regions[region] = true
				if country != -1:
					land_countries[country] = true
		if not land_regions.is_empty() and not land_countries.is_empty():
			anchored_components += 1
			eligible.append_array(component)
	print(
		"      ancrage maritime GPU: salés=%d/%d | composantes=%d | valides=%d"
		% [
			saltwater_candidates.size(), sea_units.size(),
			saltwater_components.size(), anchored_components,
		]
	)
	return eligible


static func _eligible_sea_units(sea_units: Array, sea_adjacency: Dictionary,
		sea_data: PackedByteArray, land_data: PackedByteArray, w: int, h: int,
		sea_merge: Dictionary, land_merge: Dictionary,
		land_hierarchy: Array, water_mask_data: PackedByteArray) -> Array:
	if land_data.is_empty() or land_data.size() != sea_data.size() or land_hierarchy.size() < 2:
		return []
	var native := PGNative.admin()
	if native != null:
		return native.eligible_sea_units(
			sea_units, sea_adjacency, sea_data, land_data, w, h, sea_merge,
			land_merge, land_hierarchy, water_mask_data
		)
	var contacts: Dictionary = {}
	var saltwater_units: Dictionary = {}
	var valid_water_mask := water_mask_data.size() == w * h
	for y in range(h):
		for x in range(w):
			var sea_raw := sea_data.decode_u32((y * w + x) * 4)
			if sea_raw == _INVALID_ID:
				continue
			var sea_unit: int = sea_merge.get(sea_raw, sea_raw)
			if valid_water_mask and water_mask_data[y * w + x] == 1:
				saltwater_units[sea_unit] = true
			if not contacts.has(sea_unit):
				contacts[sea_unit] = {}
			# Les deux cartes de départements peuvent laisser une couture côtière
			# d'un texel après leurs nettoyages de continuité respectifs. Une bande
			# bornée à deux texels rétablit le contact réel sans franchir un lac ou
			# une étendue marine. Le wrap horizontal reste celui de la planète.
			for dy in range(-2, 3):
				var neighbor_y := y + dy
				if neighbor_y < 0 or neighbor_y >= h:
					continue
				for dx in range(-2, 3):
					if absi(dx) + absi(dy) > 2:
						continue
					var neighbor_x := posmod(x + dx, w)
					var land_raw := land_data.decode_u32(
						(neighbor_y * w + neighbor_x) * 4
					)
					if land_raw == _INVALID_ID:
						continue
					var land_unit: int = land_merge.get(land_raw, land_raw)
					(contacts[sea_unit] as Dictionary)[land_unit] = true

	var dept_to_region: Dictionary = land_hierarchy[0]
	var dept_to_country: Dictionary = land_hierarchy[1]
	var saltwater_candidates: Array = []
	for sea_unit in sea_units:
		if saltwater_units.has(sea_unit):
			saltwater_candidates.append(sea_unit)
	var eligible: Array = []
	var saltwater_components := _connected_components(saltwater_candidates, sea_adjacency)
	var anchored_components := 0
	for component in saltwater_components:
		# Une hiérarchie région→bassin→océan exige au moins trois unités
		# maritimes continues. Une crique ou un département isolé reste visible
		# au niveau local mais ne devient jamais un océan miniature.
		if component.size() < 3:
			continue
		var land_regions: Dictionary = {}
		var land_countries: Dictionary = {}
		for sea_unit in component:
			for land_unit in (contacts.get(sea_unit, {}) as Dictionary).keys():
				var region: int = dept_to_region.get(land_unit, -1)
				var country: int = dept_to_country.get(land_unit, -1)
				if region != -1:
					land_regions[region] = true
				if country != -1:
					land_countries[country] = true
		# Une seule relation administrative valide suffit : exiger plusieurs
		# pays supprimait notamment les mers bordant un grand pays. La taille
		# minimale de composante ci-dessus empêche toujours qu'un département
		# isolé devienne à lui seul région, bassin et océan.
		var anchored := not land_regions.is_empty() and not land_countries.is_empty()
		if anchored:
			anchored_components += 1
			eligible.append_array(component)
	print(
		"      ancrage maritime: masque=%s | salés=%d/%d | composantes=%d | valides=%d"
		% [
			str(valid_water_mask), saltwater_candidates.size(), sea_units.size(),
			saltwater_components.size(), anchored_components,
		]
	)
	return eligible


static func _unique_values(mapping: Dictionary) -> Array:
	var seen: Dictionary = {}
	var out: Array = []
	for value in mapping.values():
		if not seen.has(value):
			seen[value] = true
			out.append(value)
	return out


static func _invert(child_to_group: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for child in child_to_group.keys():
		var group = child_to_group[child]
		if not out.has(group):
			out[group] = []
		(out[group] as Array).append(child)
	return out
