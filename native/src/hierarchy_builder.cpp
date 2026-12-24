// Portage natif, octet pour octet, du calcul de PGHierarchyBuilder.
//
// Les fonctions gardent le nom et l'ordre des opérations de leur équivalent
// GDScript (préfixe _ retiré). Les dictionnaires GDScript sont remplacés par
// des OrderedMap qui conservent l'ordre d'insertion : l'ordre de parcours des
// voisins décide des égalités de distance, des composantes et des graines.
#include "hierarchy_builder.h"

#include "pg_common.h"

#include <godot_cpp/variant/string.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>

using namespace godot;

namespace pg {

namespace {

constexpr Id ID_LAND = 10000000;
constexpr Id ID_SEA = 50000000;
constexpr int64_t INVALID_ID = 0xFFFFFFFFLL;
constexpr double DIST_EPSILON = 0.000001;
constexpr int64_t SEED_EXACT_PAIR_BUDGET = 8000000;
constexpr int64_t SEED_CANDIDATE_FACTOR = 4;
constexpr int64_t SEED_MIN_CANDIDATES = 4096;

using Units = std::vector<Id>;
using Mapping = OrderedMap<Id>;
using Coords = OrderedMap<Vector2>;
using Weights = OrderedMap<int64_t>;
using Adjacency = OrderedMap<SmallOrderedSet>;
using Children = OrderedMap<Units>;

const SmallOrderedSet EMPTY_SET;
const Units EMPTY_UNITS;

int64_t now_usec() {
	return std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch())
			.count();
}

void say(const char *fmt, ...) {
	char buffer[512];
	va_list args;
	va_start(args, fmt);
	vsnprintf(buffer, sizeof(buffer), fmt, args);
	va_end(args);
	UtilityFunctions::print(String::utf8(buffer));
}

const SmallOrderedSet &neighbors_of(const Adjacency &adjacency, Id unit) {
	int32_t i = adjacency.find(unit);
	return i < 0 ? EMPTY_SET : adjacency.values[i];
}

Vector2 coord_of(const Coords &coords, Id unit) {
	int32_t i = coords.find(unit);
	return i < 0 ? Vector2() : coords.values[i];
}

int64_t weight_of(const Weights &weights, Id unit) {
	int32_t i = weights.find(unit);
	return i < 0 ? 1 : weights.values[i];
}

// ---------------------------------------------------------------------------
// Conversions Variant <-> structures internes
// ---------------------------------------------------------------------------

Units to_units(const Array &array) {
	Units out;
	out.reserve(array.size());
	for (int64_t i = 0; i < array.size(); i++) {
		out.push_back(static_cast<int64_t>(array[i]));
	}
	return out;
}

Coords to_coords(const Dictionary &dict) {
	Coords out;
	Array keys = dict.keys();
	Array values = dict.values();
	out.reserve(keys.size());
	for (int64_t i = 0; i < keys.size(); i++) {
		out.set(static_cast<int64_t>(keys[i]), static_cast<Vector2>(values[i]));
	}
	return out;
}

Weights to_weights(const Dictionary &dict) {
	Weights out;
	Array keys = dict.keys();
	Array values = dict.values();
	out.reserve(keys.size());
	for (int64_t i = 0; i < keys.size(); i++) {
		out.set(static_cast<int64_t>(keys[i]), static_cast<int64_t>(values[i]));
	}
	return out;
}

Adjacency to_adjacency(const Dictionary &dict) {
	Adjacency out;
	Array keys = dict.keys();
	Array values = dict.values();
	out.reserve(keys.size());
	for (int64_t i = 0; i < keys.size(); i++) {
		SmallOrderedSet set;
		Dictionary inner = values[i];
		Array inner_keys = inner.keys();
		set.keys.reserve(inner_keys.size());
		for (int64_t j = 0; j < inner_keys.size(); j++) {
			// Les clés d'un Dictionary sont uniques : pas de recherche nécessaire.
			set.keys.push_back(static_cast<int64_t>(inner_keys[j]));
		}
		out.set(static_cast<int64_t>(keys[i]), set);
	}
	return out;
}

Mapping to_mapping(const Dictionary &dict) {
	Mapping out;
	Array keys = dict.keys();
	Array values = dict.values();
	out.reserve(keys.size());
	for (int64_t i = 0; i < keys.size(); i++) {
		out.set(static_cast<int64_t>(keys[i]), static_cast<int64_t>(values[i]));
	}
	return out;
}

Dictionary from_mapping(const Mapping &mapping) {
	Dictionary out;
	for (size_t i = 0; i < mapping.size(); i++) {
		out[mapping.keys[i]] = mapping.values[i];
	}
	return out;
}

Array from_units(const Units &units) {
	Array out;
	out.resize(static_cast<int64_t>(units.size()));
	for (size_t i = 0; i < units.size(); i++) {
		out[static_cast<int64_t>(i)] = units[i];
	}
	return out;
}

// ---------------------------------------------------------------------------
// Géométrie
// ---------------------------------------------------------------------------

double map_distance_squared(const Vector2 &a, const Vector2 &b, int64_t w, int64_t h) {
	const double ax = a.x, ay = a.y, bx = b.x, by = b.y;
	double dx_pixels = std::fabs(ax - bx);
	dx_pixels = minf(dx_pixels, maxf(static_cast<double>(w) - dx_pixels, 0.0));
	double dx = dx_pixels * PG_TAU / static_cast<double>(maxi(w, 1));
	double latitude_a = row_latitude(ay, h);
	double latitude_b = row_latitude(by, h);
	double dy = latitude_a - latitude_b;
	dx *= maxf(pg_cos((latitude_a + latitude_b) * 0.5), 0.05);
	return dx * dx + dy * dy;
}

Vector2 weighted_center(const Units &units, const Coords &coords, const Weights &weights, int64_t w) {
	double sum_cos = 0.0;
	double sum_sin = 0.0;
	double sum_y = 0.0;
	double sum_weight = 0.0;
	for (Id unit : units) {
		Vector2 position = coord_of(coords, unit);
		double weight = maxf(static_cast<double>(weight_of(weights, unit)), 1.0);
		double angle = PG_TAU * (static_cast<double>(position.x) + 0.5) / static_cast<double>(maxi(w, 1));
		sum_cos += pg_cos(angle) * weight;
		sum_sin += pg_sin(angle) * weight;
		sum_y += static_cast<double>(position.y) * weight;
		sum_weight += weight;
	}
	double center_angle = pg_atan2(sum_sin, sum_cos);
	if (center_angle < 0.0) {
		center_angle += PG_TAU;
	}
	return Vector2(
			static_cast<real_t>(center_angle * static_cast<double>(w) / PG_TAU - 0.5),
			static_cast<real_t>(sum_y / maxf(sum_weight, 1.0)));
}

Id representative(const Units &units, const Coords &coords, const Weights &weights, int64_t w) {
	if (units.empty()) {
		return -1;
	}
	Vector2 center = weighted_center(units, coords, weights, w);
	const double cx = center.x, cy = center.y;
	Id best = units[0];
	double best_distance = INFINITY;
	for (Id unit : units) {
		Vector2 position = coord_of(coords, unit);
		double dx = std::fabs(static_cast<double>(position.x) - cx);
		dx = minf(dx, static_cast<double>(w) - dx);
		double dy = static_cast<double>(position.y) - cy;
		double distance_squared = dx * dx + dy * dy;
		if (distance_squared < best_distance) {
			best_distance = distance_squared;
			best = unit;
		}
	}
	return best;
}

int64_t sum_weights(const Units &units, const Weights &weights) {
	int64_t total = 0;
	for (Id unit : units) {
		total += maxi(weight_of(weights, unit), 1);
	}
	return total;
}

std::vector<Units> connected_components(const Units &units, const Adjacency &adjacency) {
	IdSet allowed;
	allowed.reserve(units.size());
	for (Id unit : units) {
		allowed.insert(unit);
	}
	IdSet visited;
	visited.reserve(units.size());
	std::vector<Units> components;
	for (Id start : units) {
		if (visited.has(start)) {
			continue;
		}
		Units component;
		Units queue;
		queue.push_back(start);
		visited.insert(start);
		size_t head = 0;
		while (head < queue.size()) {
			Id current = queue[head++];
			component.push_back(current);
			for (Id neighbor : neighbors_of(adjacency, current).keys) {
				if (allowed.has(neighbor) && !visited.has(neighbor)) {
					visited.insert(neighbor);
					queue.push_back(neighbor);
				}
			}
		}
		components.push_back(std::move(component));
	}
	return components;
}

Units units_in_components_at_least(const Units &units, const Adjacency &adjacency, size_t minimum_size) {
	Units result;
	for (const Units &component : connected_components(units, adjacency)) {
		if (component.size() >= minimum_size) {
			result.insert(result.end(), component.begin(), component.end());
		}
	}
	return result;
}

Units unique_values(const Mapping &mapping) {
	IdSet seen;
	Units out;
	for (Id value : mapping.values) {
		if (seen.insert(value)) {
			out.push_back(value);
		}
	}
	return out;
}

Children invert(const Mapping &mapping) {
	Children out;
	for (size_t i = 0; i < mapping.size(); i++) {
		out.at_or_insert(mapping.values[i], Units()).push_back(mapping.keys[i]);
	}
	return out;
}

const Units &children_of(const Children &children, Id group) {
	int32_t i = children.find(group);
	return i < 0 ? EMPTY_UNITS : children.values[i];
}

Adjacency adj_children(const Units &group_ids, const Children &group_children, const Adjacency &child_adjacency) {
	Mapping child_to_group;
	for (Id group : group_ids) {
		for (Id child : children_of(group_children, group)) {
			child_to_group.set(child, group);
		}
	}
	Adjacency adjacency;
	adjacency.reserve(group_ids.size());
	for (Id group : group_ids) {
		adjacency.set(group, SmallOrderedSet());
	}
	for (size_t i = 0; i < child_adjacency.size(); i++) {
		Id group_a = child_to_group.get(child_adjacency.keys[i], -1);
		if (group_a == -1) {
			continue;
		}
		for (Id neighbor : child_adjacency.values[i].keys) {
			Id group_b = child_to_group.get(neighbor, -1);
			if (group_b == -1 || group_b == group_a) {
				continue;
			}
			adjacency.value_ref(group_a).insert(group_b);
			adjacency.value_ref(group_b).insert(group_a);
		}
	}
	return adjacency;
}

void aggregate_geometry(const Units &group_ids, const Children &group_children,
		const Coords &child_coords, const Weights &child_weights, int64_t w,
		Coords &out_coords, Weights &out_weights) {
	out_coords = Coords();
	out_weights = Weights();
	out_coords.reserve(group_ids.size());
	out_weights.reserve(group_ids.size());
	for (Id group : group_ids) {
		const Units &children = children_of(group_children, group);
		out_coords.set(group, weighted_center(children, child_coords, child_weights, w));
		int64_t total_weight = 0;
		for (Id child : children) {
			total_weight += weight_of(child_weights, child);
		}
		out_weights.set(group, maxi(total_weight, 1));
	}
}

Dictionary measure_group_weights(const Mapping &mapping, const Weights *child_weights) {
	Dictionary out;
	if (mapping.empty()) {
		out["count"] = 0;
		out["mean"] = 0.0;
		out["min"] = 0;
		out["median"] = 0;
		out["p95"] = 0;
		out["max"] = 0;
		return out;
	}
	Weights totals;
	for (size_t i = 0; i < mapping.size(); i++) {
		int64_t weight = child_weights ? weight_of(*child_weights, mapping.keys[i]) : 1;
		totals.at_or_insert(mapping.values[i], 0) += maxi(weight, 1);
	}
	std::vector<int64_t> sizes = totals.values;
	std::sort(sizes.begin(), sizes.end());
	int64_t total = 0;
	for (int64_t size : sizes) {
		total += size;
	}
	const double n = static_cast<double>(sizes.size());
	const double mean = static_cast<double>(total) / static_cast<double>(maxi(static_cast<int64_t>(sizes.size()), 1));
	out["count"] = static_cast<int64_t>(sizes.size());
	out["mean"] = mean;
	out["min"] = sizes.front();
	out["median"] = sizes[static_cast<size_t>(std::floor((n - 1.0) * 0.50))];
	out["p95"] = sizes[static_cast<size_t>(std::floor((n - 1.0) * 0.95))];
	out["max"] = sizes.back();
	out["min_to_mean"] = static_cast<double>(sizes.front()) / maxf(mean, 1.0);
	out["max_to_mean"] = static_cast<double>(sizes.back()) / maxf(mean, 1.0);
	return out;
}

// ---------------------------------------------------------------------------
// Tas binaire (copie exacte de _heap_push / _heap_pop)
// ---------------------------------------------------------------------------

struct Heap {
	std::vector<Id> nodes;
	std::vector<double> distances;

	void push(Id node, double value) {
		nodes.push_back(node);
		distances.push_back(value);
		size_t index = nodes.size() - 1;
		while (index > 0) {
			size_t parent = (index - 1) >> 1;
			if (distances[parent] <= value) {
				break;
			}
			nodes[index] = nodes[parent];
			distances[index] = distances[parent];
			index = parent;
		}
		nodes[index] = node;
		distances[index] = value;
	}

	void pop(Id &out_node, double &out_distance) {
		out_node = nodes[0];
		out_distance = distances[0];
		Id last_node = nodes.back();
		double last_distance = distances.back();
		nodes.pop_back();
		distances.pop_back();
		if (!nodes.empty()) {
			size_t index = 0;
			while (true) {
				size_t left = index * 2 + 1;
				if (left >= nodes.size()) {
					break;
				}
				size_t right = left + 1;
				size_t child = left;
				if (right < nodes.size() && distances[right] < distances[left]) {
					child = right;
				}
				if (distances[child] >= last_distance) {
					break;
				}
				nodes[index] = nodes[child];
				distances[index] = distances[child];
				index = child;
			}
			nodes[index] = last_node;
			distances[index] = last_distance;
		}
	}

	bool empty() const { return nodes.empty(); }
};

// ---------------------------------------------------------------------------
// Graines
// ---------------------------------------------------------------------------

Units select_component_seeds_exact(const Units &component, int64_t seed_limit,
		const Coords &coords, const Weights &weights, int64_t w, int64_t h) {
	Id first = representative(component, coords, weights, w);
	Units seeds;
	seeds.push_back(first);
	// Index local : les unités d'une composante sont distinctes.
	const size_t n = component.size();
	std::vector<uint8_t> selected(n, 0);
	std::vector<double> nearest_distance(n);
	std::vector<double> weight_factor(n);
	std::vector<Vector2> positions(n);
	Vector2 first_position = coord_of(coords, first);
	for (size_t i = 0; i < n; i++) {
		Id unit = component[i];
		if (unit == first) {
			selected[i] = 1;
		}
		positions[i] = coord_of(coords, unit);
		nearest_distance[i] = map_distance_squared(positions[i], first_position, w, h);
		weight_factor[i] = pg_pow(maxf(static_cast<double>(weight_of(weights, unit)), 1.0), 0.08);
	}

	while (static_cast<int64_t>(seeds.size()) < seed_limit) {
		int64_t best_index = -1;
		double best_score = -1.0;
		for (size_t i = 0; i < n; i++) {
			if (selected[i]) {
				continue;
			}
			double score = nearest_distance[i] * weight_factor[i];
			if (score > best_score) {
				best_score = score;
				best_index = static_cast<int64_t>(i);
			}
		}
		if (best_index == -1) {
			break;
		}
		Id best_unit = component[best_index];
		seeds.push_back(best_unit);
		// selected[] est indexé par position ; une unité en double dans la
		// composante n'existe pas, mais on marque toutes les occurrences pour
		// rester fidèle à la sémantique du dictionnaire `selected`.
		for (size_t i = 0; i < n; i++) {
			if (component[i] == best_unit) {
				selected[i] = 1;
			}
		}
		Vector2 best_position = positions[best_index];
		for (size_t i = 0; i < n; i++) {
			if (selected[i]) {
				continue;
			}
			double candidate_distance = map_distance_squared(positions[i], best_position, w, h);
			if (candidate_distance < nearest_distance[i]) {
				nearest_distance[i] = candidate_distance;
			}
		}
	}
	return seeds;
}

Units build_seed_candidates(const Units &component, int64_t seed_limit,
		const Coords &coords, const Weights &weights, int64_t w, int64_t h) {
	const int64_t size = static_cast<int64_t>(component.size());
	int64_t desired_bins = mini(size, maxi(SEED_MIN_CANDIDATES, seed_limit * SEED_CANDIDATE_FACTOR));
	if (desired_bins >= size) {
		return component;
	}
	double aspect = maxf(static_cast<double>(maxi(w, 1)) / static_cast<double>(maxi(h, 1)), 0.125);
	int64_t grid_x = maxi(1, static_cast<int64_t>(std::round(std::sqrt(static_cast<double>(desired_bins) * aspect))));
	int64_t grid_y = maxi(1, static_cast<int64_t>(std::ceil(static_cast<double>(desired_bins) / static_cast<double>(grid_x))));
	OrderedMap<Id> best_by_bin;
	OrderedMap<double> distance_by_bin;
	OrderedMap<double> weight_by_bin;
	const double fw = static_cast<double>(maxi(w, 1));
	const double fh = static_cast<double>(maxi(h, 1));

	for (Id unit : component) {
		Vector2 position = coord_of(coords, unit);
		double normalized_x = Math::fposmod(static_cast<double>(position.x) + 0.5, fw) / fw;
		double normalized_y = clampf((static_cast<double>(position.y) + 0.5) / fh, 0.0, 0.999999);
		int64_t bin_x = clampi(static_cast<int64_t>(std::floor(normalized_x * static_cast<double>(grid_x))), 0, grid_x - 1);
		int64_t bin_y = clampi(static_cast<int64_t>(std::floor(normalized_y * static_cast<double>(grid_y))), 0, grid_y - 1);
		Id bin_key = bin_y * grid_x + bin_x;
		Vector2 bin_center(
				static_cast<real_t>((static_cast<double>(bin_x) + 0.5) * fw / static_cast<double>(grid_x) - 0.5),
				static_cast<real_t>((static_cast<double>(bin_y) + 0.5) * fh / static_cast<double>(grid_y) - 0.5));
		double distance_to_center = map_distance_squared(position, bin_center, w, h);
		double unit_weight = maxf(static_cast<double>(weight_of(weights, unit)), 1.0);
		int32_t slot = best_by_bin.find(bin_key);
		if (slot < 0 ||
				distance_to_center < distance_by_bin.values[slot] - DIST_EPSILON ||
				(std::fabs(distance_to_center - distance_by_bin.values[slot]) <= DIST_EPSILON &&
						unit_weight > weight_by_bin.values[slot])) {
			best_by_bin.set(bin_key, unit);
			distance_by_bin.set(bin_key, distance_to_center);
			weight_by_bin.set(bin_key, unit_weight);
		}
	}

	std::vector<size_t> order(best_by_bin.size());
	for (size_t i = 0; i < order.size(); i++) {
		order[i] = i;
	}
	std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
		return best_by_bin.keys[a] < best_by_bin.keys[b];
	});
	Units candidates;
	IdSet seen;
	for (size_t i : order) {
		Id candidate = best_by_bin.values[i];
		candidates.push_back(candidate);
		seen.insert(candidate);
	}

	int64_t fill_target = mini(size, maxi(seed_limit, seed_limit * 2));
	if (static_cast<int64_t>(candidates.size()) < fill_target) {
		double stride = static_cast<double>(size) / static_cast<double>(maxi(fill_target, 1));
		double cursor = 0.0;
		int64_t guard = 0;
		while (static_cast<int64_t>(candidates.size()) < fill_target && guard < fill_target * 3) {
			int64_t source_index = mini(static_cast<int64_t>(std::floor(cursor)), size - 1);
			Id unit = component[source_index];
			if (seen.insert(unit)) {
				candidates.push_back(unit);
			}
			cursor += stride;
			guard++;
		}
		if (static_cast<int64_t>(candidates.size()) < fill_target) {
			for (Id unit : component) {
				if (seen.insert(unit)) {
					candidates.push_back(unit);
					if (static_cast<int64_t>(candidates.size()) >= fill_target) {
						break;
					}
				}
			}
		}
	}
	return candidates;
}

Units select_component_seeds_from_candidates(const Units &component, const Units &candidates,
		int64_t seed_limit, const Coords &coords, const Weights &weights, int64_t w, int64_t h) {
	Id first = representative(component, coords, weights, w);
	Units candidate_ids = candidates;
	if (std::find(candidate_ids.begin(), candidate_ids.end(), first) == candidate_ids.end()) {
		candidate_ids.push_back(first);
	}
	const size_t candidate_count = candidate_ids.size();
	std::vector<Vector2> positions(candidate_count);
	std::vector<float> weight_factors(candidate_count); // PackedFloat32Array
	std::vector<double> nearest(candidate_count);
	std::vector<uint8_t> selected(candidate_count, 0);
	int64_t first_index = -1;
	for (size_t i = 0; i < candidate_count; i++) {
		Id unit = candidate_ids[i];
		positions[i] = coord_of(coords, unit);
		weight_factors[i] = static_cast<float>(pg_pow(maxf(static_cast<double>(weight_of(weights, unit)), 1.0), 0.08));
		if (unit == first) {
			first_index = static_cast<int64_t>(i);
		}
	}
	if (first_index < 0) {
		return select_component_seeds_exact(component, seed_limit, coords, weights, w, h);
	}

	Units seeds;
	seeds.push_back(first);
	selected[first_index] = 1;
	Vector2 first_position = positions[first_index];
	for (size_t i = 0; i < candidate_count; i++) {
		nearest[i] = map_distance_squared(positions[i], first_position, w, h);
	}

	while (static_cast<int64_t>(seeds.size()) < seed_limit) {
		int64_t best_index = -1;
		double best_score = -1.0;
		Id best_id = 0x7FFFFFFF;
		for (size_t i = 0; i < candidate_count; i++) {
			if (selected[i]) {
				continue;
			}
			double score = nearest[i] * static_cast<double>(weight_factors[i]);
			Id candidate_id = candidate_ids[i];
			if (score > best_score + DIST_EPSILON ||
					(std::fabs(score - best_score) <= DIST_EPSILON && candidate_id < best_id)) {
				best_score = score;
				best_index = static_cast<int64_t>(i);
				best_id = candidate_id;
			}
		}
		if (best_index < 0) {
			break;
		}
		selected[best_index] = 1;
		seeds.push_back(candidate_ids[best_index]);
		Vector2 best_position = positions[best_index];
		for (size_t i = 0; i < candidate_count; i++) {
			if (selected[i]) {
				continue;
			}
			double candidate_distance = map_distance_squared(positions[i], best_position, w, h);
			if (candidate_distance < nearest[i]) {
				nearest[i] = candidate_distance;
			}
		}
	}
	return seeds;
}

Units select_component_seeds(const Units &component, int64_t quota,
		const Coords &coords, const Weights &weights, int64_t w, int64_t h) {
	if (component.empty() || quota <= 0) {
		return Units();
	}
	int64_t seed_limit = mini(quota, static_cast<int64_t>(component.size()));
	if (static_cast<int64_t>(component.size()) * seed_limit <= SEED_EXACT_PAIR_BUDGET) {
		return select_component_seeds_exact(component, seed_limit, coords, weights, w, h);
	}
	Units candidates = build_seed_candidates(component, seed_limit, coords, weights, w, h);
	if (static_cast<int64_t>(candidates.size()) < seed_limit) {
		return select_component_seeds_exact(component, seed_limit, coords, weights, w, h);
	}
	return select_component_seeds_from_candidates(component, candidates, seed_limit, coords, weights, w, h);
}

Units select_fixed_seeds(const Units &units, const std::vector<Units> &components,
		const Coords &coords, const Weights &weights, int64_t target_count, int64_t w, int64_t h,
		bool keep_components_separate, int64_t component_seed_floor) {
	if (units.empty() || components.empty()) {
		return Units();
	}
	int64_t effective_target = clampi(target_count, 1, static_cast<int64_t>(units.size()));
	std::vector<int64_t> reservations;
	int64_t reserved = 0;
	for (const Units &component : components) {
		int64_t reservation = 0;
		if (keep_components_separate) {
			reservation = mini(maxi(component_seed_floor, 1), static_cast<int64_t>(component.size()));
		}
		reservations.push_back(reservation);
		reserved += reservation;
	}
	if (keep_components_separate) {
		effective_target = mini(static_cast<int64_t>(units.size()), maxi(effective_target, reserved));
	}
	std::vector<double> component_weights;
	double total_weight = 0.0;
	for (const Units &component : components) {
		double component_weight = static_cast<double>(sum_weights(component, weights));
		component_weights.push_back(component_weight);
		total_weight += component_weight;
	}
	total_weight = maxf(total_weight, 1.0);

	std::vector<int64_t> quotas;
	std::vector<double> remainders;
	int64_t allocated = 0;
	int64_t distributable = maxi(effective_target - reserved, 0);
	for (size_t i = 0; i < components.size(); i++) {
		double exact = static_cast<double>(distributable) * component_weights[i] / total_weight;
		int64_t quota = static_cast<int64_t>(std::floor(exact)) + reservations[i];
		quota = mini(quota, static_cast<int64_t>(components[i].size()));
		quotas.push_back(quota);
		remainders.push_back(exact - std::floor(exact));
		allocated += quota;
	}

	while (allocated < effective_target) {
		int64_t best_index = -1;
		double best_remainder = -INFINITY;
		double best_weight = -1.0;
		for (size_t i = 0; i < components.size(); i++) {
			if (quotas[i] >= static_cast<int64_t>(components[i].size())) {
				continue;
			}
			double remainder = remainders[i];
			double component_weight = component_weights[i];
			if (remainder > best_remainder ||
					(Math::is_equal_approx(remainder, best_remainder) && component_weight > best_weight)) {
				best_index = static_cast<int64_t>(i);
				best_remainder = remainder;
				best_weight = component_weight;
			}
		}
		if (best_index == -1) {
			break;
		}
		quotas[best_index] += 1;
		remainders[best_index] = -1.0;
		allocated++;
	}

	Units seeds;
	for (size_t i = 0; i < components.size(); i++) {
		Units part = select_component_seeds(components[i], quotas[i], coords, weights, w, h);
		seeds.insert(seeds.end(), part.begin(), part.end());
	}
	return seeds;
}

// ---------------------------------------------------------------------------
// Groupement
// ---------------------------------------------------------------------------

Mapping stable_nearest_groups(const Units &units, const Adjacency &adjacency,
		const Coords &coords, const Weights &weights, int64_t target_count,
		int64_t w, int64_t h, double radius_km, double bridge_limit_km,
		bool keep_components_separate, Id &gen, int64_t component_seed_floor = 1) {
	if (units.empty()) {
		return Mapping();
	}
	std::vector<Units> components = connected_components(units, adjacency);
	int64_t seed_target = clampi(target_count, 1, static_cast<int64_t>(units.size()));
	if (keep_components_separate) {
		int64_t required_component_seeds = 0;
		for (const Units &component : components) {
			required_component_seeds += mini(maxi(component_seed_floor, 1), static_cast<int64_t>(component.size()));
		}
		seed_target = mini(static_cast<int64_t>(units.size()), maxi(seed_target, required_component_seeds));
	}
	Units seeds = select_fixed_seeds(units, components, coords, weights, seed_target, w, h,
			keep_components_separate, component_seed_floor);

	Mapping owner;
	OrderedMap<double> distance;
	Mapping seed_group;
	owner.reserve(units.size());
	distance.reserve(units.size());
	Heap heap;
	for (Id seed : seeds) {
		Id gid = gen;
		gen++;
		seed_group.set(seed, gid);
		owner.set(seed, seed);
		distance.set(seed, 0.0);
		heap.push(seed, 0.0);
	}

	IdSet allowed;
	allowed.reserve(units.size());
	for (Id unit : units) {
		allowed.insert(unit);
	}

	while (!heap.empty()) {
		Id current;
		double current_distance;
		heap.pop(current, current_distance);
		if (current_distance > distance.get(current, INFINITY) + DIST_EPSILON) {
			continue;
		}
		const Vector2 current_position = coord_of(coords, current);
		const Id candidate_owner = owner.get(current, 0);
		for (Id neighbor : neighbors_of(adjacency, current).keys) {
			if (!allowed.has(neighbor)) {
				continue;
			}
			double step = maxf(std::sqrt(map_distance_squared(current_position, coord_of(coords, neighbor), w, h)), DIST_EPSILON);
			double candidate = current_distance + step;
			double old_distance = distance.get(neighbor, INFINITY);
			Id old_owner = owner.get(neighbor, 0x7FFFFFFF);
			if (candidate < old_distance - DIST_EPSILON ||
					(std::fabs(candidate - old_distance) <= DIST_EPSILON && candidate_owner < old_owner)) {
				distance.set(neighbor, candidate);
				owner.set(neighbor, candidate_owner);
				heap.push(neighbor, candidate);
			}
		}
	}

	Mapping result;
	result.reserve(units.size());
	for (Id unit : units) {
		int32_t i = owner.find(unit);
		if (i >= 0) {
			result.set(unit, seed_group.get(owner.values[i], 0));
		}
	}

	for (const Units &component : components) {
		if (component.empty() || result.has(component[0])) {
			continue;
		}
		Id rep = representative(component, coords, weights, w);
		Id nearest_seed = -1;
		double nearest_distance = INFINITY;
		const Vector2 rep_position = coord_of(coords, rep);
		for (Id seed : seeds) {
			double angular = std::sqrt(map_distance_squared(rep_position, coord_of(coords, seed), w, h));
			double physical_km = angular * radius_km;
			if (physical_km < nearest_distance) {
				nearest_distance = physical_km;
				nearest_seed = seed;
			}
		}
		Id gid = -1;
		if (!keep_components_separate && nearest_seed != -1 &&
				(bridge_limit_km < 0.0 || nearest_distance <= bridge_limit_km)) {
			gid = seed_group.get(nearest_seed, 0);
		} else {
			gid = gen;
			gen++;
		}
		for (Id unit : component) {
			result.set(unit, gid);
		}
	}
	return result;
}

Mapping split_oversized_groups(const Mapping &mapping, const Adjacency &adjacency,
		const Coords &coords, const Weights &weights, double target_weight, double max_factor,
		int64_t w, int64_t h, double radius_km, Id &gen, bool keep_components_separate) {
	if (mapping.empty() || target_weight <= 0.0) {
		return mapping;
	}
	Mapping current = mapping;
	const double maximum_weight = target_weight * max_factor;
	for (int pass = 0; pass < 3; pass++) {
		Children children_by_group = invert(current);
		bool changed = false;
		Mapping next = current;
		for (size_t g = 0; g < children_by_group.size(); g++) {
			const Id group = children_by_group.keys[g];
			const Units &children = children_by_group.values[g];
			double group_weight = static_cast<double>(sum_weights(children, weights));
			if (group_weight <= maximum_weight || children.size() <= 1) {
				continue;
			}
			int64_t split_count = clampi(static_cast<int64_t>(std::ceil(group_weight / target_weight)), 2,
					static_cast<int64_t>(children.size()));
			Mapping local = stable_nearest_groups(children, adjacency, coords, weights, split_count,
					w, h, radius_km, -1.0, keep_components_separate, gen);
			for (Id child : children) {
				next.set(child, local.get(child, group));
			}
			changed = true;
		}
		current = next;
		if (!changed) {
			break;
		}
	}
	return current;
}

Mapping merge_undersized_groups(const Mapping &mapping, const Adjacency &unit_adjacency,
		const Coords &unit_coords, const Weights &unit_weights, int64_t w, int64_t h,
		double minimum_weight, int64_t minimum_children = 1, double maximum_weight = INFINITY) {
	if (mapping.empty()) {
		return mapping;
	}
	Mapping current = mapping;
	const int64_t merge_guard = maxi(static_cast<int64_t>(mapping.size()), 1);
	for (int64_t pass = 0; pass < merge_guard; pass++) {
		Units group_ids = unique_values(current);
		std::sort(group_ids.begin(), group_ids.end());
		if (group_ids.size() <= 1) {
			break;
		}
		Children children_by_group = invert(current);
		Coords group_coords;
		Weights group_weights;
		aggregate_geometry(group_ids, children_by_group, unit_coords, unit_weights, w, group_coords, group_weights);
		bool changed = false;

		for (Id group : group_ids) {
			const Units &children = children_of(children_by_group, group);
			double source_weight = static_cast<double>(group_weights.get(group, 0));
			if (static_cast<int64_t>(children.size()) >= maxi(minimum_children, 1) &&
					source_weight + DIST_EPSILON >= minimum_weight) {
				continue;
			}

			OrderedMap<int64_t> boundary_counts;
			for (Id child : children) {
				for (Id neighbor : neighbors_of(unit_adjacency, child).keys) {
					Id candidate = current.get(neighbor, -1);
					if (candidate == -1 || candidate == group) {
						continue;
					}
					boundary_counts.at_or_insert(candidate, 0) += 1;
				}
			}
			if (boundary_counts.empty()) {
				continue;
			}

			Units candidates = boundary_counts.keys;
			std::sort(candidates.begin(), candidates.end());
			Id best = -1;
			bool best_within_max = false;
			int64_t best_boundary = -1;
			double best_distance = INFINITY;
			double best_combined_weight = INFINITY;
			const Vector2 group_position = coord_of(group_coords, group);
			for (Id candidate : candidates) {
				double combined_weight = source_weight + static_cast<double>(group_weights.get(candidate, 0));
				bool within_max = combined_weight <= maximum_weight + DIST_EPSILON;
				int64_t boundary = boundary_counts.get(candidate, 0);
				double distance = map_distance_squared(group_position, coord_of(group_coords, candidate), w, h);
				bool better = best == -1;
				if (!better && within_max != best_within_max) {
					better = within_max;
				} else if (!better && within_max && best_within_max) {
					better = boundary > best_boundary ||
							(boundary == best_boundary && distance < best_distance - DIST_EPSILON);
				} else if (!better && !within_max && !best_within_max) {
					better = combined_weight < best_combined_weight - DIST_EPSILON ||
							(std::fabs(combined_weight - best_combined_weight) <= DIST_EPSILON && boundary > best_boundary);
				}
				if (better) {
					best = candidate;
					best_within_max = within_max;
					best_boundary = boundary;
					best_distance = distance;
					best_combined_weight = combined_weight;
				}
			}

			if (best == -1) {
				continue;
			}
			for (Id child : children) {
				current.set(child, best);
			}
			changed = true;
			break;
		}
		if (!changed) {
			break;
		}
	}
	return current;
}

// ---------------------------------------------------------------------------
// Enclaves de pays
// ---------------------------------------------------------------------------

struct ArticulationState {
	IdSet visited;
	OrderedMap<int64_t> discovery;
	OrderedMap<int64_t> low;
	Mapping parent;
	IdSet points_seen;
	Units points;
	int64_t clock = 0;
};

void articulation_dfs(Id node, const Adjacency &adjacency, ArticulationState &s) {
	s.visited.insert(node);
	s.discovery.set(node, s.clock);
	s.low.set(node, s.clock);
	s.clock++;
	int64_t child_count = 0;
	for (Id neighbor : neighbors_of(adjacency, node).keys) {
		if (!s.visited.has(neighbor)) {
			s.parent.set(neighbor, node);
			child_count++;
			articulation_dfs(neighbor, adjacency, s);
			s.low.set(node, mini(s.low.get(node, 0), s.low.get(neighbor, 0)));
			bool has_parent = s.parent.has(node);
			if (!has_parent && child_count > 1) {
				if (s.points_seen.insert(node)) {
					s.points.push_back(node);
				}
			} else if (has_parent && s.low.get(neighbor, 0) >= s.discovery.get(node, 0)) {
				if (s.points_seen.insert(node)) {
					s.points.push_back(node);
				}
			}
		} else {
			int32_t pi = s.parent.find(node);
			bool parent_is_neighbor = pi >= 0 && s.parent.values[pi] == neighbor;
			if (!parent_is_neighbor) {
				s.low.set(node, mini(s.low.get(node, 0), s.discovery.get(neighbor, 0)));
			}
		}
	}
}

Units articulation_points(const Units &nodes, const Adjacency &adjacency) {
	ArticulationState s;
	for (Id node : nodes) {
		if (!s.visited.has(node)) {
			articulation_dfs(node, adjacency, s);
		}
	}
	Units result = s.points;
	std::sort(result.begin(), result.end());
	return result;
}

std::vector<Units> country_articulation_pockets(const Units &children, const Adjacency &adjacency,
		const Weights &weights) {
	std::vector<Units> pockets;
	if (children.size() < 4) {
		return pockets;
	}
	IdSet allowed;
	for (Id child : children) {
		allowed.insert(child);
	}
	Adjacency local_adjacency;
	for (Id child : children) {
		SmallOrderedSet set;
		for (Id neighbor : neighbors_of(adjacency, child).keys) {
			if (allowed.has(neighbor)) {
				set.keys.push_back(neighbor);
			}
		}
		// `local_adjacency[child] = {}` remplace une éventuelle entrée précédente
		// (enfant en double) tout en gardant sa position.
		local_adjacency.set(child, set);
	}

	for (Id articulation : articulation_points(children, local_adjacency)) {
		Units remaining;
		for (Id child : children) {
			if (child != articulation) {
				remaining.push_back(child);
			}
		}
		if (remaining.empty()) {
			continue;
		}
		std::vector<Units> components = connected_components(remaining, local_adjacency);
		if (components.size() <= 1) {
			continue;
		}
		int64_t largest_index = -1;
		int64_t largest_weight = -1;
		for (size_t i = 0; i < components.size(); i++) {
			int64_t component_weight = sum_weights(components[i], weights);
			if (component_weight > largest_weight) {
				largest_weight = component_weight;
				largest_index = static_cast<int64_t>(i);
			}
		}
		for (size_t i = 0; i < components.size(); i++) {
			if (static_cast<int64_t>(i) != largest_index) {
				pockets.push_back(components[i]);
			}
		}
	}
	return pockets;
}

void dominant_vote(const OrderedMap<double> &votes, double total, Id &out_country, double &out_dominance) {
	Id winner = -1;
	double winner_vote = -1.0;
	for (size_t i = 0; i < votes.size(); i++) {
		double vote = votes.values[i];
		Id country = votes.keys[i];
		if (vote > winner_vote || (Math::is_equal_approx(vote, winner_vote) && country < winner)) {
			winner = country;
			winner_vote = vote;
		}
	}
	if (winner == -1 || total <= 0.0) {
		out_country = -1;
		out_dominance = 0.0;
		return;
	}
	out_country = winner;
	out_dominance = winner_vote / total;
}

void dominant_country_around_component(const Units &component, Id own_country,
		const Mapping &mapping, const Adjacency &adjacency, const Coords &coords,
		const Weights &weights, int64_t w, int64_t h, double radius_km,
		double proximity_limit_km, Id &out_country, double &out_dominance) {
	OrderedMap<double> boundary_votes;
	double boundary_total = 0.0;
	for (Id region : component) {
		for (Id neighbor : neighbors_of(adjacency, region).keys) {
			Id other_country = mapping.get(neighbor, -1);
			if (other_country == -1 || other_country == own_country) {
				continue;
			}
			double vote = pg_pow(maxf(static_cast<double>(weight_of(weights, neighbor)), 1.0), 0.10);
			boundary_votes.at_or_insert(other_country, 0.0) += vote;
			boundary_total += vote;
		}
	}
	if (boundary_total > 0.0) {
		dominant_vote(boundary_votes, boundary_total, out_country, out_dominance);
		return;
	}

	if (proximity_limit_km <= 0.0) {
		out_country = -1;
		out_dominance = 0.0;
		return;
	}
	Vector2 center = weighted_center(component, coords, weights, w);
	OrderedMap<double> nearby_votes;
	double nearby_total = 0.0;
	for (size_t i = 0; i < mapping.size(); i++) {
		Id region = mapping.keys[i];
		Id other_country = mapping.values[i];
		if (other_country == -1 || other_country == own_country) {
			continue;
		}
		double distance_km = std::sqrt(map_distance_squared(center, coord_of(coords, region), w, h)) * radius_km;
		if (distance_km > proximity_limit_km) {
			continue;
		}
		double influence = pg_pow(maxf(static_cast<double>(weight_of(weights, region)), 1.0), 0.08) /
				maxf(distance_km, 0.5);
		nearby_votes.at_or_insert(other_country, 0.0) += influence;
		nearby_total += influence;
	}
	if (nearby_total <= 0.0) {
		out_country = -1;
		out_dominance = 0.0;
		return;
	}
	dominant_vote(nearby_votes, nearby_total, out_country, out_dominance);
}

Mapping absorb_small_country_enclaves(const Mapping &mapping, const Adjacency &adjacency,
		const Coords &coords, const Weights &weights, double target_weight, double max_factor,
		int64_t w, int64_t h, double radius_km, double proximity_limit_km, double max_fraction,
		double dominance) {
	if (mapping.empty() || target_weight <= 0.0) {
		return mapping;
	}
	Mapping result = mapping;
	const double maximum_component_weight = target_weight * max_fraction;
	const double maximum_country_weight = target_weight * max_factor;

	for (int pass = 0; pass < 4; pass++) {
		Units country_ids = unique_values(result);
		if (country_ids.size() <= 1) {
			break;
		}
		Children children_by_country = invert(result);
		Weights country_weights;
		for (Id country : country_ids) {
			country_weights.set(country, sum_weights(children_of(children_by_country, country), weights));
		}
		bool changed = false;

		for (Id country : country_ids) {
			const Units children = children_of(children_by_country, country);
			if (children.empty()) {
				continue;
			}
			std::vector<Units> candidates = connected_components(children, adjacency);
			std::vector<Units> pockets = country_articulation_pockets(children, adjacency, weights);
			candidates.insert(candidates.end(), pockets.begin(), pockets.end());
			std::set<Units> seen_candidates;
			for (const Units &component : candidates) {
				if (component.empty()) {
					continue;
				}
				Units signature = component;
				std::sort(signature.begin(), signature.end());
				if (!seen_candidates.insert(signature).second) {
					continue;
				}
				Units still_owned;
				for (Id region : component) {
					if (result.get(region, -1) == country) {
						still_owned.push_back(region);
					}
				}
				if (still_owned.empty() || still_owned.size() == children.size()) {
					continue;
				}
				double component_weight = static_cast<double>(sum_weights(still_owned, weights));
				if (component_weight > maximum_component_weight) {
					continue;
				}

				Id target_country;
				double target_dominance;
				dominant_country_around_component(still_owned, country, result, adjacency, coords, weights,
						w, h, radius_km, proximity_limit_km, target_country, target_dominance);
				if (target_country == -1 || target_country == country) {
					continue;
				}
				if (target_dominance + DIST_EPSILON < dominance) {
					continue;
				}
				if (static_cast<double>(country_weights.get(target_country, 0)) + component_weight > maximum_country_weight) {
					continue;
				}

				for (Id region : still_owned) {
					result.set(region, target_country);
				}
				const int64_t moved = static_cast<int64_t>(component_weight);
				country_weights.set(country, maxi(country_weights.get(country, 0) - moved, 0));
				country_weights.set(target_country, country_weights.get(target_country, 0) + moved);
				changed = true;
			}
		}
		if (!changed) {
			break;
		}
	}
	return result;
}

// ---------------------------------------------------------------------------
// Graphe d'entrée
// ---------------------------------------------------------------------------

struct Graph {
	Units ids;
	Coords coords;
	Adjacency adjacency;
	Weights weights;
};

bool graph_from_info(const Array &info, Graph &graph) {
	if (info.size() < 4) {
		return false;
	}
	graph.ids = to_units(info[0]);
	graph.coords = to_coords(info[1]);
	graph.adjacency = to_adjacency(info[2]);
	graph.weights = to_weights(info[3]);
	return true;
}

void print_sizes(const char *label, const Mapping &mapping, const Weights &weights) {
	UtilityFunctions::print(String::utf8(label), measure_group_weights(mapping, &weights));
}

} // namespace

// ---------------------------------------------------------------------------
// Points d'entrée
// ---------------------------------------------------------------------------

Array hierarchy_scan(const PackedByteArray &data, int64_t w, int64_t h, const Dictionary &merge_dict) {
	Mapping merge = to_mapping(merge_dict);
	const bool has_merge = !merge.empty();
	const uint8_t *bytes = data.ptr();
	auto raw_at = [&](int64_t pixel_index) -> int64_t {
		uint32_t value;
		std::memcpy(&value, bytes + pixel_index * 4, 4);
		return static_cast<int64_t>(value);
	};
	auto unit_of = [&](int64_t raw) -> Id { return has_merge ? merge.get(raw, raw) : raw; };

	struct Stat {
		double cos_sum = 0.0;
		double sin_sum = 0.0;
		double y_sum = 0.0;
		int64_t count = 0;
	};
	Units ids;
	IdSet seen;
	OrderedMap<Stat> stats;
	Adjacency adjacency;

	std::vector<double> column_cos(static_cast<size_t>(w));
	std::vector<double> column_sin(static_cast<size_t>(w));
	for (int64_t x = 0; x < w; x++) {
		double angle = PG_TAU * (static_cast<double>(x) + 0.5) / static_cast<double>(maxi(w, 1));
		column_cos[x] = pg_cos(angle);
		column_sin[x] = pg_sin(angle);
	}

	auto add_pixel_adjacency = [&](int64_t pixel_index, Id unit) {
		int64_t raw = raw_at(pixel_index);
		if (raw == INVALID_ID) {
			return;
		}
		Id neighbor = unit_of(raw);
		if (neighbor == unit) {
			return;
		}
		if (!adjacency.has(neighbor)) {
			adjacency.set(neighbor, SmallOrderedSet());
		}
		adjacency.value_ref(unit).insert(neighbor);
		adjacency.value_ref(neighbor).insert(unit);
	};

	for (int64_t y = 0; y < h; y++) {
		for (int64_t x = 0; x < w; x++) {
			int64_t raw = raw_at(y * w + x);
			if (raw == INVALID_ID) {
				continue;
			}
			Id unit = unit_of(raw);
			if (seen.insert(unit)) {
				ids.push_back(unit);
				stats.set(unit, Stat());
				// Reproduit `adjacency[unit] = {}` : une entrée créée plus tôt par
				// un voisin est remplacée (son contenu perdu), sa position gardée.
				adjacency.set(unit, SmallOrderedSet());
			}
			Stat &values = stats.value_ref(unit);
			values.cos_sum += column_cos[x];
			values.sin_sum += column_sin[x];
			values.y_sum += static_cast<double>(y);
			values.count += 1;

			if (x + 1 < w) {
				add_pixel_adjacency(y * w + x + 1, unit);
			}
			if (y + 1 < h) {
				add_pixel_adjacency((y + 1) * w + x, unit);
			}
			if (x == w - 1) {
				add_pixel_adjacency(y * w, unit);
			}
		}
	}

	Array ids_array = from_units(ids);
	Dictionary coords;
	Dictionary weights;
	for (Id unit : ids) {
		const Stat &values = stats.value_ref(unit);
		int64_t count = maxi(values.count, 1);
		double angle = pg_atan2(values.sin_sum, values.cos_sum);
		if (angle < 0.0) {
			angle += PG_TAU;
		}
		coords[unit] = Vector2(
				static_cast<real_t>(angle * static_cast<double>(w) / PG_TAU - 0.5),
				static_cast<real_t>(values.y_sum / static_cast<double>(count)));
		weights[unit] = count;
	}
	Dictionary adjacency_dict;
	for (size_t i = 0; i < adjacency.size(); i++) {
		Dictionary inner;
		for (Id neighbor : adjacency.values[i].keys) {
			inner[neighbor] = true;
		}
		adjacency_dict[adjacency.keys[i]] = inner;
	}
	Array info;
	info.push_back(ids_array);
	info.push_back(coords);
	info.push_back(adjacency_dict);
	info.push_back(weights);
	return info;
}

Array hierarchy_build_land(const Array &info, int64_t w, int64_t h, const Dictionary &config) {
	Array empty_result;
	empty_result.push_back(Dictionary());
	empty_result.push_back(Dictionary());
	empty_result.push_back(Dictionary());
	Graph graph;
	if (!graph_from_info(info, graph) || graph.ids.empty()) {
		return empty_result;
	}
	const Units &depts = graph.ids;
	const Coords &coords = graph.coords;
	const Adjacency &adjacency = graph.adjacency;
	const Weights &weights = graph.weights;

	const int64_t land_hierarchy_started_usec = now_usec();
	const int64_t region_level_started_usec = land_hierarchy_started_usec;
	Id gen = ID_LAND;
	const double radius_km = config["radius_km"];
	const int64_t target_regions = config["target_regions"];
	const double surface_km2 = config["surface_km2"];
	const double regions_per_country = config["regions_per_country"];
	const double countries_per_continent = config["countries_per_continent"];
	const double total_land_weight = static_cast<double>(sum_weights(depts, weights));
	const double max_region_factor = config["max_region_factor"];
	const double max_country_factor = config["max_country_factor"];
	const double max_continent_factor = config["max_continent_factor"];
	const double min_continent_fraction = config["min_continent_fraction"];
	const double min_region_fraction = config["min_region_fraction"];
	const double min_country_fraction = config["min_country_fraction"];
	const int64_t min_regions_per_country = config["min_regions_per_country"];
	const int64_t min_countries_per_continent = config["min_countries_per_continent"];
	const int64_t min_world_continents = config["min_world_continents"];

	say("    %lld départements terrestres", static_cast<long long>(depts.size()));
	Mapping dept_to_region = stable_nearest_groups(depts, adjacency, coords, weights, target_regions,
			w, h, radius_km, -1.0, false, gen);
	dept_to_region = split_oversized_groups(dept_to_region, adjacency, coords, weights,
			total_land_weight / static_cast<double>(target_regions), max_region_factor,
			w, h, radius_km, gen, false);
	const double target_region_weight = total_land_weight / static_cast<double>(target_regions);
	dept_to_region = merge_undersized_groups(dept_to_region, adjacency, coords, weights, w, h,
			target_region_weight * min_region_fraction, 2, target_region_weight * max_region_factor);
	const double region_level_ms = static_cast<double>(now_usec() - region_level_started_usec) / 1000.0;
	const int64_t country_level_started_usec = now_usec();
	Units region_ids = unique_values(dept_to_region);
	say("    → %lld régions", static_cast<long long>(region_ids.size()));
	print_sizes("      tailles régions: ", dept_to_region, weights);

	const int64_t region_count = static_cast<int64_t>(region_ids.size());
	const int64_t country_capacity = maxi(1, region_count / min_regions_per_country);
	const int64_t target_countries = clampi(
			maxi(static_cast<int64_t>(std::ceil(static_cast<double>(region_count) / regions_per_country)),
					min_world_continents * min_countries_per_continent),
			1, country_capacity);
	const double country_bridge_km = 2.6 * std::sqrt(surface_km2 / static_cast<double>(target_countries));
	Children region_children = invert(dept_to_region);
	Adjacency region_adjacency = adj_children(region_ids, region_children, adjacency);
	Coords region_coords;
	Weights region_weights;
	aggregate_geometry(region_ids, region_children, coords, weights, w, region_coords, region_weights);
	Mapping region_to_country = stable_nearest_groups(region_ids, region_adjacency, region_coords, region_weights,
			mini(target_countries, region_count), w, h, radius_km, -1.0, false, gen);
	const double target_country_weight = total_land_weight / static_cast<double>(target_countries);
	region_to_country = split_oversized_groups(region_to_country, region_adjacency, region_coords, region_weights,
			target_country_weight, max_country_factor, w, h, radius_km, gen, false);

	if (static_cast<bool>(config["enclave_cleanup"])) {
		Mapping before_enclave_cleanup = region_to_country;
		const double enclave_max_fraction = config["enclave_max_fraction"];
		const double enclave_dominance = config["enclave_dominance"];
		const double enclave_proximity_km = country_bridge_km * static_cast<double>(config["enclave_proximity_factor"]);
		region_to_country = absorb_small_country_enclaves(region_to_country, region_adjacency, region_coords,
				region_weights, target_country_weight, max_country_factor, w, h, radius_km,
				enclave_proximity_km, enclave_max_fraction, enclave_dominance);
		int64_t moved_regions = 0;
		for (size_t i = 0; i < region_to_country.size(); i++) {
			if (before_enclave_cleanup.get(region_to_country.keys[i], -1) != region_to_country.values[i]) {
				moved_regions++;
			}
		}
		if (moved_regions > 0) {
			say("      enclaves pays absorbées: %lld région(s)", static_cast<long long>(moved_regions));
		}
	}
	region_to_country = merge_undersized_groups(region_to_country, region_adjacency, region_coords, region_weights,
			w, h, target_country_weight * min_country_fraction, min_regions_per_country,
			target_country_weight * max_country_factor);

	const double country_level_ms = static_cast<double>(now_usec() - country_level_started_usec) / 1000.0;
	const int64_t continent_level_started_usec = now_usec();
	Units country_ids = unique_values(region_to_country);
	say("    → %lld pays", static_cast<long long>(country_ids.size()));
	print_sizes("      tailles pays: ", region_to_country, region_weights);

	const int64_t country_count = static_cast<int64_t>(country_ids.size());
	const int64_t continent_capacity = maxi(1, country_count / min_countries_per_continent);
	const int64_t target_continents = clampi(
			maxi(static_cast<int64_t>(std::ceil(static_cast<double>(country_count) / countries_per_continent)),
					min_world_continents),
			1, continent_capacity);
	Children country_children = invert(region_to_country);
	Adjacency country_adjacency = adj_children(country_ids, country_children, region_adjacency);
	Coords country_coords;
	Weights country_weights;
	aggregate_geometry(country_ids, country_children, region_coords, region_weights, w, country_coords, country_weights);
	Mapping country_to_continent = stable_nearest_groups(country_ids, country_adjacency, country_coords, country_weights,
			mini(target_continents, country_count), w, h, radius_km, -1.0, false, gen);
	const double target_continent_weight = total_land_weight / static_cast<double>(target_continents);
	country_to_continent = split_oversized_groups(country_to_continent, country_adjacency, country_coords,
			country_weights, target_continent_weight, max_continent_factor, w, h, radius_km, gen, false);
	country_to_continent = merge_undersized_groups(country_to_continent, country_adjacency, country_coords,
			country_weights, w, h, target_continent_weight * min_continent_fraction, min_countries_per_continent,
			target_continent_weight * max_continent_factor);
	say("    → %lld continents", static_cast<long long>(unique_values(country_to_continent).size()));
	print_sizes("      tailles continents: ", country_to_continent, country_weights);

	Mapping dept_to_country;
	Mapping dept_to_continent;
	for (Id dept : depts) {
		Id region = dept_to_region.get(dept, -1);
		Id country = region_to_country.get(region, -1);
		if (country == -1) {
			continue;
		}
		dept_to_country.set(dept, country);
		Id continent = country_to_continent.get(country, -1);
		if (continent != -1) {
			dept_to_continent.set(dept, continent);
		}
	}
	const double continent_level_ms = static_cast<double>(now_usec() - continent_level_started_usec) / 1000.0;
	const double land_total_ms = static_cast<double>(now_usec() - land_hierarchy_started_usec) / 1000.0;
	say("[Admin Timing] land hierarchy = %.2f ms (regions=%.2f, countries=%.2f, continents=%.2f) [natif]",
			land_total_ms, region_level_ms, country_level_ms, continent_level_ms);

	Array result;
	result.push_back(from_mapping(dept_to_region));
	result.push_back(from_mapping(dept_to_country));
	result.push_back(from_mapping(dept_to_continent));
	return result;
}

Array hierarchy_build_sea(const Array &info, const Array &eligible_array, int64_t w, int64_t h,
		const Dictionary &config) {
	Array result;
	Graph graph;
	if (!graph_from_info(info, graph)) {
		result.push_back(Dictionary());
		result.push_back(Dictionary());
		result.push_back(Dictionary());
		return result;
	}
	const Units eligible = to_units(eligible_array);
	const Coords &coords = graph.coords;
	const Adjacency &adjacency = graph.adjacency;
	const Weights &weights = graph.weights;

	const int64_t sea_hierarchy_started_usec = now_usec();
	const int64_t sea_region_started_usec = sea_hierarchy_started_usec;
	Id gen = ID_SEA;
	const double radius_km = config["radius_km"];
	const int64_t target_regions = config["target_regions"];
	const int64_t target_basins = config["target_basins"];
	const int64_t target_oceans = config["target_oceans"];

	say("    %lld/%lld départements maritimes ancrés à la terre",
			static_cast<long long>(eligible.size()), static_cast<long long>(graph.ids.size()));
	Mapping dept_to_region = stable_nearest_groups(eligible, adjacency, coords, weights, target_regions,
			w, h, radius_km, -1.0, true, gen, 1);
	const double sea_region_ms = static_cast<double>(now_usec() - sea_region_started_usec) / 1000.0;
	const int64_t sea_basin_started_usec = now_usec();
	Units region_ids = unique_values(dept_to_region);
	say("    → %lld régions-mer", static_cast<long long>(region_ids.size()));

	Children region_children = invert(dept_to_region);
	Adjacency region_adjacency = adj_children(region_ids, region_children, adjacency);
	Coords region_coords;
	Weights region_weights;
	aggregate_geometry(region_ids, region_children, coords, weights, w, region_coords, region_weights);
	Units basin_eligible_regions = units_in_components_at_least(region_ids, region_adjacency, 3);
	if (basin_eligible_regions.empty()) {
		say("    → 0 bassins (composantes trop petites)");
		say("    → 0 océans");
		result.push_back(from_mapping(dept_to_region));
		result.push_back(Dictionary());
		result.push_back(Dictionary());
		return result;
	}
	Mapping region_to_basin = stable_nearest_groups(basin_eligible_regions, region_adjacency, region_coords,
			region_weights, mini(target_basins, static_cast<int64_t>(basin_eligible_regions.size())),
			w, h, radius_km, -1.0, true, gen, 1);
	const double sea_basin_ms = static_cast<double>(now_usec() - sea_basin_started_usec) / 1000.0;
	const int64_t sea_ocean_started_usec = now_usec();
	Units basin_ids = unique_values(region_to_basin);
	say("    → %lld bassins", static_cast<long long>(basin_ids.size()));

	Children basin_children = invert(region_to_basin);
	Adjacency basin_adjacency = adj_children(basin_ids, basin_children, region_adjacency);
	Coords basin_coords;
	Weights basin_weights;
	aggregate_geometry(basin_ids, basin_children, region_coords, region_weights, w, basin_coords, basin_weights);
	Units ocean_eligible_basins = units_in_components_at_least(basin_ids, basin_adjacency, 2);
	if (ocean_eligible_basins.empty()) {
		say("    → 0 océans (bassins trop petits)");
		Mapping only_dept_to_basin;
		for (Id dept : eligible) {
			Id local_region = dept_to_region.get(dept, -1);
			Id local_basin = region_to_basin.get(local_region, -1);
			if (local_basin != -1) {
				only_dept_to_basin.set(dept, local_basin);
			}
		}
		result.push_back(from_mapping(dept_to_region));
		result.push_back(from_mapping(only_dept_to_basin));
		result.push_back(Dictionary());
		return result;
	}
	Mapping basin_to_ocean = stable_nearest_groups(ocean_eligible_basins, basin_adjacency, basin_coords,
			basin_weights, mini(target_oceans, static_cast<int64_t>(ocean_eligible_basins.size())),
			w, h, radius_km, -1.0, true, gen, 1);
	say("    → %lld océans", static_cast<long long>(unique_values(basin_to_ocean).size()));

	Mapping dept_to_basin;
	Mapping dept_to_ocean;
	for (Id dept : eligible) {
		Id region = dept_to_region.get(dept, -1);
		Id basin = region_to_basin.get(region, -1);
		if (basin == -1) {
			continue;
		}
		dept_to_basin.set(dept, basin);
		Id ocean = basin_to_ocean.get(basin, -1);
		if (ocean != -1) {
			dept_to_ocean.set(dept, ocean);
		}
	}
	const double sea_ocean_ms = static_cast<double>(now_usec() - sea_ocean_started_usec) / 1000.0;
	const double sea_total_ms = static_cast<double>(now_usec() - sea_hierarchy_started_usec) / 1000.0;
	say("[Admin Timing] sea hierarchy = %.2f ms (regions=%.2f, basins=%.2f, oceans=%.2f) [natif]",
			sea_total_ms, sea_region_ms, sea_basin_ms, sea_ocean_ms);
	result.push_back(from_mapping(dept_to_region));
	result.push_back(from_mapping(dept_to_basin));
	result.push_back(from_mapping(dept_to_ocean));
	return result;
}

namespace {

// Filtre commun aux deux variantes de _eligible_sea_units : une composante salée
// d'au moins trois unités est retenue si l'un de ses contacts terrestres a une
// région et l'un a un pays (les dictionnaires land_regions/land_countries du
// GDScript ne servent qu'à ce test de non-vacuité).
template <typename AnchorFn>
Units filter_anchored_components(const Units &sea_units, const Adjacency &sea_adjacency,
		const IdSet &saltwater_units, AnchorFn &&anchor_of, int64_t &out_saltwater,
		int64_t &out_components, int64_t &out_anchored) {
	Units saltwater_candidates;
	for (Id sea_unit : sea_units) {
		if (saltwater_units.has(sea_unit)) {
			saltwater_candidates.push_back(sea_unit);
		}
	}
	Units eligible;
	std::vector<Units> saltwater_components = connected_components(saltwater_candidates, sea_adjacency);
	int64_t anchored_components = 0;
	for (const Units &component : saltwater_components) {
		if (component.size() < 3) {
			continue;
		}
		bool has_region = false;
		bool has_country = false;
		for (Id sea_unit : component) {
			anchor_of(sea_unit, has_region, has_country);
		}
		if (has_region && has_country) {
			anchored_components++;
			eligible.insert(eligible.end(), component.begin(), component.end());
		}
	}
	out_saltwater = static_cast<int64_t>(saltwater_candidates.size());
	out_components = static_cast<int64_t>(saltwater_components.size());
	out_anchored = anchored_components;
	return eligible;
}

} // namespace

Array hierarchy_eligible_sea_units_from_contacts(const Array &sea_units_array, const Dictionary &sea_adjacency_dict,
		const Dictionary &contacts, const Dictionary &saltwater_dict, const Array &land_hierarchy) {
	if (land_hierarchy.size() < 2) {
		return Array();
	}
	const Units sea_units = to_units(sea_units_array);
	const Adjacency sea_adjacency = to_adjacency(sea_adjacency_dict);
	const Mapping dept_to_region = to_mapping(land_hierarchy[0]);
	const Mapping dept_to_country = to_mapping(land_hierarchy[1]);
	IdSet saltwater_units;
	Array salt_keys = saltwater_dict.keys();
	for (int64_t i = 0; i < salt_keys.size(); i++) {
		saltwater_units.insert(static_cast<int64_t>(salt_keys[i]));
	}
	int64_t saltwater = 0, components = 0, anchored = 0;
	Units eligible = filter_anchored_components(sea_units, sea_adjacency, saltwater_units,
			[&](Id sea_unit, bool &has_region, bool &has_country) {
				if (has_region && has_country) {
					return;
				}
				Variant value = contacts.get(sea_unit, Dictionary());
				Dictionary unit_contacts = value;
				Array land_units = unit_contacts.keys();
				for (int64_t i = 0; i < land_units.size(); i++) {
					Id land_unit = static_cast<int64_t>(land_units[i]);
					if (dept_to_region.get(land_unit, -1) != -1) {
						has_region = true;
					}
					if (dept_to_country.get(land_unit, -1) != -1) {
						has_country = true;
					}
				}
			},
			saltwater, components, anchored);
	say("      ancrage maritime GPU: salés=%lld/%lld | composantes=%lld | valides=%lld",
			static_cast<long long>(saltwater), static_cast<long long>(sea_units.size()),
			static_cast<long long>(components), static_cast<long long>(anchored));
	return from_units(eligible);
}

Array hierarchy_eligible_sea_units(const Array &sea_units_array, const Dictionary &sea_adjacency_dict,
		const PackedByteArray &sea_data, const PackedByteArray &land_data, int64_t w, int64_t h,
		const Dictionary &sea_merge_dict, const Dictionary &land_merge_dict, const Array &land_hierarchy,
		const PackedByteArray &water_mask_data) {
	if (land_data.is_empty() || land_data.size() != sea_data.size() || land_hierarchy.size() < 2) {
		return Array();
	}
	const Mapping sea_merge = to_mapping(sea_merge_dict);
	const Mapping land_merge = to_mapping(land_merge_dict);
	const Mapping dept_to_region = to_mapping(land_hierarchy[0]);
	const Mapping dept_to_country = to_mapping(land_hierarchy[1]);
	const bool valid_water_mask = water_mask_data.size() == w * h;
	const uint8_t *sea_bytes = sea_data.ptr();
	const uint8_t *land_bytes = land_data.ptr();
	const uint8_t *water = water_mask_data.ptr();
	auto read_u32 = [](const uint8_t *bytes, int64_t index) -> int64_t {
		uint32_t value;
		std::memcpy(&value, bytes + index * 4, 4);
		return static_cast<int64_t>(value);
	};

	// Pour chaque unité marine : un contact terrestre possède-t-il une région,
	// un pays ? Seule la non-vacuité des ensembles du GDScript compte.
	OrderedMap<uint8_t> anchors;
	IdSet saltwater_units;
	for (int64_t y = 0; y < h; y++) {
		for (int64_t x = 0; x < w; x++) {
			int64_t sea_raw = read_u32(sea_bytes, y * w + x);
			if (sea_raw == INVALID_ID) {
				continue;
			}
			Id sea_unit = sea_merge.get(sea_raw, sea_raw);
			if (valid_water_mask && water[y * w + x] == 1) {
				saltwater_units.insert(sea_unit);
			}
			uint8_t &flags = anchors.at_or_insert(sea_unit, 0);
			if (flags == 3) {
				continue;
			}
			for (int64_t dy = -2; dy <= 2; dy++) {
				int64_t neighbor_y = y + dy;
				if (neighbor_y < 0 || neighbor_y >= h) {
					continue;
				}
				for (int64_t dx = -2; dx <= 2; dx++) {
					if (std::llabs(dx) + std::llabs(dy) > 2) {
						continue;
					}
					int64_t neighbor_x = Math::posmod(x + dx, w);
					int64_t land_raw = read_u32(land_bytes, neighbor_y * w + neighbor_x);
					if (land_raw == INVALID_ID) {
						continue;
					}
					Id land_unit = land_merge.get(land_raw, land_raw);
					if (dept_to_region.get(land_unit, -1) != -1) {
						flags |= 1;
					}
					if (dept_to_country.get(land_unit, -1) != -1) {
						flags |= 2;
					}
				}
			}
		}
	}

	const Units sea_units = to_units(sea_units_array);
	const Adjacency sea_adjacency = to_adjacency(sea_adjacency_dict);
	int64_t saltwater = 0, components = 0, anchored = 0;
	Units eligible = filter_anchored_components(sea_units, sea_adjacency, saltwater_units,
			[&](Id sea_unit, bool &has_region, bool &has_country) {
				uint8_t flags = anchors.get(sea_unit, 0);
				has_region = has_region || (flags & 1);
				has_country = has_country || (flags & 2);
			},
			saltwater, components, anchored);
	say("      ancrage maritime: masque=%s | salés=%lld/%lld | composantes=%lld | valides=%lld",
			valid_water_mask ? "true" : "false", static_cast<long long>(saltwater),
			static_cast<long long>(sea_units.size()), static_cast<long long>(components),
			static_cast<long long>(anchored));
	return from_units(eligible);
}

} // namespace pg
