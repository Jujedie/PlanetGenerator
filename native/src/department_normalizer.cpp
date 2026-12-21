// Portage natif, octet pour octet, de PGDepartmentNormalizer.normalize() et
// build_surface_mask(). Chaque bloc reprend l'ordre des opérations du
// GDScript (sommes flottantes, départages, ordre d'itération des voisins) :
// toute divergence changerait la cible d'une fusion et donc la carte.
#include "department_normalizer.h"

#include "pg_common.h"

#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/typed_array.hpp>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <unordered_set>

using namespace godot;

namespace pg {

namespace {

int64_t now_usec() {
	return std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch())
			.count();
}

using Contacts = SmallOrderedMap<int64_t>;

void add_contact_count(int32_t a, int32_t b, int64_t count, std::vector<Contacts> &adjacency) {
	if (a < 0 || b < 0 || a == b || count <= 0) {
		return;
	}
	adjacency[a].add(b, count);
	adjacency[b].add(a, count);
}

int32_t find_root(std::vector<int32_t> &parent, int32_t component) {
	int32_t root = component;
	while (parent[root] != root) {
		root = parent[root];
	}
	int32_t current = component;
	while (parent[current] != current) {
		int32_t next = parent[current];
		parent[current] = root;
		current = next;
	}
	return root;
}

Contacts canonical_neighbors(int32_t root, std::vector<int32_t> &parent,
		const std::vector<Contacts> &adjacency) {
	Contacts result;
	// Copie : find_root() ne touche que parent, mais on garde la sémantique de keys().
	const auto entries = adjacency[root].entries;
	for (const auto &entry : entries) {
		int32_t neighbor = find_root(parent, static_cast<int32_t>(entry.first));
		if (neighbor == root) {
			continue;
		}
		result.add(neighbor, entry.second);
	}
	return result;
}

int64_t local_minimum(const Contacts &neighbors, const std::vector<int32_t> &areas,
		int64_t global_minimum) {
	std::vector<int64_t> nearby_sizes;
	nearby_sizes.reserve(neighbors.size());
	for (const auto &entry : neighbors.entries) {
		nearby_sizes.push_back(areas[entry.first]);
	}
	if (nearby_sizes.empty()) {
		return global_minimum;
	}
	std::sort(nearby_sizes.begin(), nearby_sizes.end());
	int64_t local_median = nearby_sizes[(nearby_sizes.size() - 1) / 2];
	return mini(global_minimum, maxi(static_cast<int64_t>(std::ceil(static_cast<double>(local_median) * 0.55)), 2));
}

struct Geometry {
	std::vector<int32_t> parent;
	std::vector<int32_t> areas;
	std::vector<int32_t> min_ys;
	std::vector<int32_t> max_ys;
	std::vector<double> sum_ys;
	std::vector<double> sum_cosines;
	std::vector<double> sum_sines;
	std::vector<Contacts> adjacency;
};

double cell_angle(int64_t w, int64_t h) {
	return std::sqrt(4.0 * PG_PI / static_cast<double>(maxi(w * h, 1)));
}

double row_span_cells(int64_t min_y, int64_t max_y, int64_t w, int64_t h) {
	const double fh = static_cast<double>(maxi(h, 1));
	double top = pg_asin(clampf(1.0 - 2.0 * static_cast<double>(min_y) / fh, -1.0, 1.0));
	double bottom = pg_asin(clampf(1.0 - 2.0 * static_cast<double>(max_y + 1) / fh, -1.0, 1.0));
	return (top - bottom) / cell_angle(w, h);
}

double centroid_distance(int32_t a, int32_t b, const Geometry &g, int64_t w, int64_t h) {
	double angle_a = pg_atan2(g.sum_sines[a], g.sum_cosines[a]);
	double angle_b = pg_atan2(g.sum_sines[b], g.sum_cosines[b]);
	double delta_angle = std::fabs(angle_a - angle_b);
	delta_angle = minf(delta_angle, PG_TAU - delta_angle);
	double y_a = g.sum_ys[a] / static_cast<double>(maxi(g.areas[a], 1));
	double y_b = g.sum_ys[b] / static_cast<double>(maxi(g.areas[b], 1));
	double latitude_a = row_latitude(y_a, h);
	double latitude_b = row_latitude(y_b, h);
	double dx = delta_angle * maxf(pg_cos((latitude_a + latitude_b) * 0.5), 0.05);
	double dy = latitude_a - latitude_b;
	double side = cell_angle(w, h);
	// Vector2 est en float 32 bits dans le moteur : même arrondi ici.
	return static_cast<double>(Vector2(static_cast<real_t>(dx / side), static_cast<real_t>(dy / side)).length());
}

int32_t select_merge_target(int32_t root, const Contacts &neighbors, Geometry &g,
		int64_t w, int64_t h, double target_cells, int64_t maximum_cells, bool allow_overflow) {
	int32_t best = -1;
	int64_t best_contact = -1;
	double best_shape = INFINITY;
	double best_target_delta = INFINITY;
	for (const auto &entry : neighbors.entries) {
		int32_t candidate = find_root(g.parent, static_cast<int32_t>(entry.first));
		if (candidate == root) {
			continue;
		}
		int64_t combined = static_cast<int64_t>(g.areas[root]) + g.areas[candidate];
		if (!allow_overflow && combined > maximum_cells) {
			continue;
		}
		int64_t contact = entry.second;
		double vertical_span = row_span_cells(mini(g.min_ys[root], g.min_ys[candidate]),
				maxi(g.max_ys[root], g.max_ys[candidate]), w, h);
		double equivalent_diameter = maxf(2.0 * std::sqrt(static_cast<double>(combined) / PG_PI), 1.0);
		double shape_score = vertical_span / equivalent_diameter;
		shape_score += centroid_distance(root, candidate, g, w, h) / maxf(std::sqrt(static_cast<double>(combined)), 1.0);
		double target_delta = std::fabs(static_cast<double>(combined) - target_cells);
		if (contact > best_contact ||
				(contact == best_contact && shape_score < best_shape - 0.000001) ||
				(contact == best_contact && std::fabs(shape_score - best_shape) <= 0.000001 &&
						target_delta < best_target_delta - 0.000001) ||
				(contact == best_contact && std::fabs(shape_score - best_shape) <= 0.000001 &&
						std::fabs(target_delta - best_target_delta) <= 0.000001 && candidate < best)) {
			best = candidate;
			best_contact = contact;
			best_shape = shape_score;
			best_target_delta = target_delta;
		}
	}
	return best;
}

void merge_root(int32_t source, int32_t target, Geometry &g) {
	g.parent[source] = target;
	g.areas[target] += g.areas[source];
	g.min_ys[target] = static_cast<int32_t>(mini(g.min_ys[target], g.min_ys[source]));
	g.max_ys[target] = static_cast<int32_t>(maxi(g.max_ys[target], g.max_ys[source]));
	g.sum_ys[target] += g.sum_ys[source];
	g.sum_cosines[target] += g.sum_cosines[source];
	g.sum_sines[target] += g.sum_sines[source];

	const auto entries = g.adjacency[source].entries;
	for (const auto &entry : entries) {
		int32_t neighbor = find_root(g.parent, static_cast<int32_t>(entry.first));
		if (neighbor == target) {
			g.adjacency[neighbor].erase(source);
			continue;
		}
		int64_t contact = entry.second;
		g.adjacency[target].add(neighbor, contact);
		g.adjacency[neighbor].add(target, contact);
		g.adjacency[neighbor].erase(source);
	}
	g.adjacency[target].erase(source);
	g.adjacency[target].erase(target);
	g.adjacency[source].clear();
}

PackedByteArray int32_to_bytes(const std::vector<int32_t> &values) {
	PackedByteArray out;
	out.resize(static_cast<int64_t>(values.size() * 4));
	if (!values.empty()) {
		std::memcpy(out.ptrw(), values.data(), values.size() * 4);
	}
	return out;
}

} // namespace

Dictionary build_surface_mask(const PackedByteArray &water_data, int64_t w, int64_t h, bool select_water) {
	int64_t pixel_count = w * h;
	PackedByteArray result;
	Dictionary out;
	if (water_data.size() != pixel_count) {
		out["mask"] = result;
		out["active_cells"] = 0;
		return out;
	}
	result.resize(pixel_count);
	uint8_t *dst = result.ptrw();
	const uint8_t *src = water_data.ptr();
	int64_t active_cells = 0;
	for (int64_t i = 0; i < pixel_count; i++) {
		bool active = select_water ? src[i] > 0 : src[i] == 0;
		dst[i] = active ? 1 : 0;
		active_cells += active ? 1 : 0;
	}
	out["mask"] = result;
	out["active_cells"] = active_cells;
	return out;
}

Dictionary normalize_departments(const PackedByteArray &region_data, const PackedByteArray &land_mask_bytes,
		int64_t w, int64_t h, double target_cells, double minimum_ratio, double maximum_ratio,
		bool discard_isolated_undersized, bool enforce_global_minimum, bool assume_complete_gpu_map) {
	const int64_t pixel_count = w * h;
	if (region_data.size() != pixel_count * 4 || land_mask_bytes.size() != pixel_count) {
		return Dictionary();
	}
	const int64_t normalization_start_usec = now_usec();
	const uint8_t *land_mask = land_mask_bytes.ptr();

	std::vector<int32_t> region_ids(static_cast<size_t>(pixel_count));
	std::memcpy(region_ids.data(), region_data.ptr(), static_cast<size_t>(pixel_count) * 4);
	int64_t next_id = pixel_count;
	int64_t removed_non_land = 0;
	int64_t initial_unassigned = 0;
	int64_t active_cells = -1;
	std::vector<int32_t> unassigned_cells;

	if (!assume_complete_gpu_map) {
		active_cells = 0;
		for (int64_t index = 0; index < pixel_count; index++) {
			int32_t region_id = region_ids[index];
			if (land_mask[index] == 0) {
				if (region_id >= 0) {
					removed_non_land++;
				}
				region_ids[index] = -1;
				continue;
			}
			active_cells++;
			if (region_id >= 0) {
				next_id = maxi(next_id, static_cast<int64_t>(region_id) + 1);
			} else {
				initial_unassigned++;
				unassigned_cells.push_back(static_cast<int32_t>(index));
			}
		}
	}

	std::vector<int32_t> left_x;
	std::vector<int32_t> right_x;
	std::vector<int32_t> queue;
	int64_t filled_land = 0;
	int64_t head = 0;

	auto expand = [&](int32_t current, int32_t id, int64_t &tail) {
		int64_t x = current % w;
		int64_t y = current / w;
		int64_t row = current - x;
		int64_t neighbor = row + left_x[x];
		if (land_mask[neighbor] != 0 && region_ids[neighbor] < 0) {
			region_ids[neighbor] = id;
			filled_land++;
			queue[tail++] = static_cast<int32_t>(neighbor);
		}
		neighbor = row + right_x[x];
		if (land_mask[neighbor] != 0 && region_ids[neighbor] < 0) {
			region_ids[neighbor] = id;
			filled_land++;
			queue[tail++] = static_cast<int32_t>(neighbor);
		}
		if (y > 0) {
			neighbor = current - w;
			if (land_mask[neighbor] != 0 && region_ids[neighbor] < 0) {
				region_ids[neighbor] = id;
				filled_land++;
				queue[tail++] = static_cast<int32_t>(neighbor);
			}
		}
		if (y + 1 < h) {
			neighbor = current + w;
			if (land_mask[neighbor] != 0 && region_ids[neighbor] < 0) {
				region_ids[neighbor] = id;
				filled_land++;
				queue[tail++] = static_cast<int32_t>(neighbor);
			}
		}
	};

	if (initial_unassigned > 0) {
		left_x.resize(w);
		right_x.resize(w);
		for (int64_t x = 0; x < w; x++) {
			left_x[x] = static_cast<int32_t>(x > 0 ? x - 1 : w - 1);
			right_x[x] = static_cast<int32_t>(x + 1 < w ? x + 1 : 0);
		}
		queue.assign(static_cast<size_t>(pixel_count), 0);
		std::vector<uint8_t> boundary_mark(static_cast<size_t>(pixel_count), 0);
		std::vector<int32_t> boundary_seeds;
		auto mark = [&](int64_t neighbor) {
			if (land_mask[neighbor] != 0 && region_ids[neighbor] >= 0 && boundary_mark[neighbor] == 0) {
				boundary_mark[neighbor] = 1;
				boundary_seeds.push_back(static_cast<int32_t>(neighbor));
			}
		};
		for (int32_t hole : unassigned_cells) {
			int64_t x = hole % w;
			int64_t y = hole / w;
			int64_t row = hole - x;
			mark(row + left_x[x]);
			mark(row + right_x[x]);
			if (y > 0) {
				mark(hole - w);
			}
			if (y + 1 < h) {
				mark(hole + w);
			}
		}
		boundary_mark.clear();
		boundary_mark.shrink_to_fit();
		std::sort(boundary_seeds.begin(), boundary_seeds.end());
		int64_t assigned_tail = static_cast<int64_t>(boundary_seeds.size());
		for (int64_t i = 0; i < assigned_tail; i++) {
			queue[i] = boundary_seeds[i];
		}
		while (head < assigned_tail) {
			int32_t current = queue[head++];
			expand(current, region_ids[current], assigned_tail);
		}
	}
	unassigned_cells.clear();

	int64_t seedless_components = 0;
	if (initial_unassigned > filled_land) {
		for (int64_t start = 0; start < pixel_count; start++) {
			if (land_mask[start] == 0 || region_ids[start] >= 0) {
				continue;
			}
			int32_t component_id = static_cast<int32_t>(next_id);
			next_id++;
			seedless_components++;
			head = 0;
			int64_t tail = 1;
			queue[0] = static_cast<int32_t>(start);
			region_ids[start] = component_id;
			while (head < tail) {
				int32_t current = queue[head++];
				expand(current, component_id, tail);
			}
		}
	}
	const int64_t fill_done_usec = now_usec();

	// Étiquetage 4-connexe par segments horizontaux (union vers le plus petit indice).
	std::vector<int32_t> run_starts;
	std::vector<int32_t> run_ends;
	std::vector<int32_t> run_rows;
	std::vector<int32_t> run_raw_ids;
	std::vector<int32_t> run_parent;
	std::vector<int32_t> row_run_begin(static_cast<size_t>(h));
	std::vector<int32_t> row_run_end(static_cast<size_t>(h));

	auto root_of = [&](int32_t run) {
		while (run_parent[run] != run) {
			run = run_parent[run];
		}
		return run;
	};
	auto unite = [&](int32_t a, int32_t b) {
		int32_t ra = root_of(a);
		int32_t rb = root_of(b);
		if (ra != rb) {
			if (ra < rb) {
				run_parent[rb] = ra;
			} else {
				run_parent[ra] = rb;
			}
		}
	};

	for (int64_t y = 0; y < h; y++) {
		const int64_t row = y * w;
		const int32_t row_begin = static_cast<int32_t>(run_starts.size());
		row_run_begin[y] = row_begin;
		int64_t x = 0;
		while (x < w) {
			int64_t index = row + x;
			if (land_mask[index] == 0 || region_ids[index] < 0) {
				x++;
				continue;
			}
			int32_t raw_id = region_ids[index];
			int64_t start_x = x;
			x++;
			while (x < w) {
				index = row + x;
				if (land_mask[index] == 0 || region_ids[index] != raw_id) {
					break;
				}
				x++;
			}
			int32_t run_index = static_cast<int32_t>(run_starts.size());
			run_starts.push_back(static_cast<int32_t>(start_x));
			run_ends.push_back(static_cast<int32_t>(x - 1));
			run_rows.push_back(static_cast<int32_t>(y));
			run_raw_ids.push_back(raw_id);
			run_parent.push_back(run_index);
		}
		const int32_t row_end = static_cast<int32_t>(run_starts.size());
		row_run_end[y] = row_end;

		if (row_end - row_begin >= 2) {
			int32_t first_run = row_begin;
			int32_t last_run = row_end - 1;
			if (run_starts[first_run] == 0 && run_ends[last_run] == w - 1 &&
					run_raw_ids[first_run] == run_raw_ids[last_run]) {
				unite(first_run, last_run);
			}
		}

		if (y > 0 && row_begin < row_end) {
			int32_t previous_begin = row_run_begin[y - 1];
			int32_t previous_end = row_run_end[y - 1];
			int32_t previous_cursor = previous_begin;
			for (int32_t current_run = row_begin; current_run < row_end; current_run++) {
				int32_t start_x = run_starts[current_run];
				int32_t end_x = run_ends[current_run];
				while (previous_cursor < previous_end && run_ends[previous_cursor] < start_x) {
					previous_cursor++;
				}
				int32_t candidate_run = previous_cursor;
				while (candidate_run < previous_end && run_starts[candidate_run] <= end_x) {
					if (run_ends[candidate_run] >= start_x && run_raw_ids[candidate_run] == run_raw_ids[current_run]) {
						unite(current_run, candidate_run);
					}
					candidate_run++;
				}
			}
		}
	}

	const int32_t run_count = static_cast<int32_t>(run_starts.size());
	std::vector<int32_t> root_by_run(static_cast<size_t>(run_count));
	for (int32_t run_index = 0; run_index < run_count; run_index++) {
		int32_t root = root_of(run_index);
		root_by_run[run_index] = root;
		int32_t current = run_index;
		while (run_parent[current] != current) {
			int32_t next = run_parent[current];
			run_parent[current] = root;
			current = next;
		}
	}

	std::vector<double> longitude_cos(static_cast<size_t>(w));
	std::vector<double> longitude_sin(static_cast<size_t>(w));
	const double longitude_denominator = static_cast<double>(maxi(w, 1));
	for (int64_t x = 0; x < w; x++) {
		double angle = PG_TAU * (static_cast<double>(x) + 0.5) / longitude_denominator;
		longitude_cos[x] = pg_cos(angle);
		longitude_sin[x] = pg_sin(angle);
	}

	std::vector<int32_t> component_ids;
	Geometry g;
	std::vector<int32_t> component_for_root(static_cast<size_t>(run_count), -1);
	std::vector<int32_t> run_component(static_cast<size_t>(run_count));
	std::vector<uint8_t> completed_raw_ids(static_cast<size_t>(pixel_count), 0);
	std::unordered_set<int64_t> completed_large_ids;
	int64_t split_fragments = 0;
	int64_t represented_active_cells = 0;

	for (int32_t run_index = 0; run_index < run_count; run_index++) {
		int32_t root = root_by_run[run_index];
		int32_t component_index = component_for_root[root];
		int64_t raw_id = run_raw_ids[run_index];
		if (component_index < 0) {
			int64_t effective_id = raw_id;
			bool already_completed = false;
			if (raw_id >= 0 && raw_id < pixel_count) {
				already_completed = completed_raw_ids[raw_id] != 0;
				completed_raw_ids[raw_id] = 1;
			} else {
				already_completed = !completed_large_ids.insert(raw_id).second;
			}
			if (already_completed) {
				effective_id = next_id;
				next_id++;
				split_fragments++;
			}
			component_index = static_cast<int32_t>(component_ids.size());
			component_for_root[root] = component_index;
			component_ids.push_back(static_cast<int32_t>(effective_id));
			g.areas.push_back(0);
			g.min_ys.push_back(static_cast<int32_t>(h));
			g.max_ys.push_back(-1);
			g.sum_ys.push_back(0.0);
			g.sum_cosines.push_back(0.0);
			g.sum_sines.push_back(0.0);
		}
		run_component[run_index] = component_index;
		int32_t start_x = run_starts[run_index];
		int32_t end_x = run_ends[run_index];
		int32_t y = run_rows[run_index];
		int32_t run_length = end_x - start_x + 1;
		represented_active_cells += run_length;
		g.areas[component_index] += run_length;
		g.min_ys[component_index] = static_cast<int32_t>(mini(g.min_ys[component_index], y));
		g.max_ys[component_index] = static_cast<int32_t>(maxi(g.max_ys[component_index], y));
		g.sum_ys[component_index] += static_cast<double>(static_cast<int64_t>(y) * run_length);
		double sc = g.sum_cosines[component_index];
		double ss = g.sum_sines[component_index];
		for (int32_t x = start_x; x <= end_x; x++) {
			sc += longitude_cos[x];
			ss += longitude_sin[x];
		}
		g.sum_cosines[component_index] = sc;
		g.sum_sines[component_index] = ss;
	}
	const int64_t components_done_usec = now_usec();
	completed_raw_ids.clear();
	completed_raw_ids.shrink_to_fit();

	const int32_t component_count = static_cast<int32_t>(component_ids.size());
	if (component_count == 0) {
		std::vector<int32_t> empty_ids(static_cast<size_t>(pixel_count), -1);
		Dictionary out;
		out["data"] = int32_to_bytes(empty_ids);
		out["partition_sizes"] = Array();
		out["unassigned_active_cells"] = maxi(active_cells, 0);
		out["removed_non_land"] = removed_non_land;
		out["filled_land"] = filled_land;
		out["seedless_components"] = seedless_components;
		out["split_fragments"] = split_fragments;
		out["merged_components"] = 0;
		out["isolated_undersized"] = 0;
		out["undersized_nonisolated"] = 0;
		return out;
	}

	g.parent.resize(component_count);
	g.adjacency.resize(component_count);
	for (int32_t i = 0; i < component_count; i++) {
		g.parent[i] = i;
	}

	for (int64_t y = 0; y < h; y++) {
		int32_t row_begin = row_run_begin[y];
		int32_t row_end = row_run_end[y];
		for (int32_t run_index = row_begin; run_index < row_end - 1; run_index++) {
			int32_t next_run = run_index + 1;
			if (run_ends[run_index] + 1 == run_starts[next_run]) {
				add_contact_count(run_component[run_index], run_component[next_run], 1, g.adjacency);
			}
		}
		if (row_end > row_begin && w > 1) {
			int32_t first_run = row_begin;
			int32_t last_run = row_end - 1;
			if (run_starts[first_run] == 0 && run_ends[last_run] == w - 1) {
				add_contact_count(run_component[first_run], run_component[last_run], 1, g.adjacency);
			}
		}
		if (y + 1 >= h) {
			continue;
		}
		int32_t next_begin = row_run_begin[y + 1];
		int32_t next_end = row_run_end[y + 1];
		int32_t next_cursor = next_begin;
		for (int32_t run_index = row_begin; run_index < row_end; run_index++) {
			int32_t start_x = run_starts[run_index];
			int32_t end_x = run_ends[run_index];
			while (next_cursor < next_end && run_ends[next_cursor] < start_x) {
				next_cursor++;
			}
			int32_t next_run = next_cursor;
			while (next_run < next_end && run_starts[next_run] <= end_x) {
				int32_t overlap_start = std::max(start_x, run_starts[next_run]);
				int32_t overlap_end = std::min(end_x, run_ends[next_run]);
				if (overlap_start <= overlap_end) {
					add_contact_count(run_component[run_index], run_component[next_run],
							overlap_end - overlap_start + 1, g.adjacency);
				}
				next_run++;
			}
		}
	}
	const int64_t adjacency_done_usec = now_usec();

	const int64_t minimum_cells = maxi(static_cast<int64_t>(std::ceil(target_cells * clampf(minimum_ratio, 0.0, 1.0))), 2);
	const int64_t maximum_cells = maxi(
			static_cast<int64_t>(std::ceil(target_cells * maxf(maximum_ratio, minimum_ratio + 0.05))),
			minimum_cells + 1);
	int64_t merged_components = 0;
	int64_t forced_overflow_merges = 0;
	bool changed = true;
	std::vector<int32_t> candidates;
	while (changed) {
		changed = false;
		candidates.clear();
		for (int32_t component = 0; component < component_count; component++) {
			if (g.parent[component] == component && g.areas[component] < minimum_cells) {
				candidates.push_back(component);
			}
		}
		// Ordre total (aire puis identifiant unique) : std::sort donne le même
		// résultat que sort_custom.
		std::sort(candidates.begin(), candidates.end(), [&](int32_t a, int32_t b) {
			if (g.areas[a] == g.areas[b]) {
				return component_ids[a] < component_ids[b];
			}
			return g.areas[a] < g.areas[b];
		});
		for (int32_t original : candidates) {
			int32_t root = find_root(g.parent, original);
			if (root != original) {
				continue;
			}
			Contacts neighbors = canonical_neighbors(root, g.parent, g.adjacency);
			if (neighbors.empty()) {
				continue;
			}
			int64_t required_minimum = enforce_global_minimum ? minimum_cells
															  : local_minimum(neighbors, g.areas, minimum_cells);
			if (g.areas[root] >= required_minimum) {
				continue;
			}
			int32_t target = select_merge_target(root, neighbors, g, w, h, target_cells, maximum_cells, false);
			if (target < 0 && (enforce_global_minimum ||
									  g.areas[root] <= maxi(static_cast<int64_t>(std::floor(static_cast<double>(minimum_cells) * 0.5)), 2))) {
				target = select_merge_target(root, neighbors, g, w, h, target_cells, maximum_cells, true);
				if (target >= 0) {
					forced_overflow_merges++;
				}
			}
			if (target < 0) {
				continue;
			}
			merge_root(root, target, g);
			merged_components++;
			changed = true;
		}
	}
	const int64_t merge_done_usec = now_usec();

	int64_t isolated_undersized = 0;
	int64_t undersized_nonisolated = 0;
	int64_t locally_consistent_undersized = 0;
	int64_t oversized = 0;
	int64_t extreme_oversized = 0;
	const int64_t extreme_limit = static_cast<int64_t>(std::ceil(static_cast<double>(maximum_cells) * 1.5));
	for (int32_t component = 0; component < component_count; component++) {
		if (g.parent[component] != component) {
			continue;
		}
		if (g.areas[component] < minimum_cells) {
			Contacts neighbors = canonical_neighbors(component, g.parent, g.adjacency);
			if (neighbors.empty()) {
				isolated_undersized++;
			} else if (enforce_global_minimum || g.areas[component] < local_minimum(neighbors, g.areas, minimum_cells)) {
				undersized_nonisolated++;
			} else {
				locally_consistent_undersized++;
			}
		}
		if (g.areas[component] > maximum_cells) {
			oversized++;
		}
		if (g.areas[component] > extreme_limit) {
			extreme_oversized++;
		}
	}

	std::vector<uint8_t> discarded(static_cast<size_t>(component_count), 0);
	int64_t discarded_count = 0;
	int64_t discarded_cells = 0;
	if (discard_isolated_undersized) {
		for (int32_t component = 0; component < component_count; component++) {
			if (g.parent[component] != component || g.areas[component] >= minimum_cells) {
				continue;
			}
			Contacts neighbors = canonical_neighbors(component, g.parent, g.adjacency);
			if (neighbors.empty()) {
				discarded[component] = 1;
				discarded_count++;
				discarded_cells += g.areas[component];
			}
		}
	}

	TypedArray<int64_t> retained_partition_sizes;
	for (int32_t component = 0; component < component_count; component++) {
		if (g.parent[component] != component || discarded[component]) {
			continue;
		}
		retained_partition_sizes.push_back(static_cast<int64_t>(g.areas[component]));
	}

	region_ids.clear();
	region_ids.shrink_to_fit();
	queue.clear();
	queue.shrink_to_fit();
	std::vector<int32_t> output_ids(static_cast<size_t>(pixel_count), -1);
	std::vector<int32_t> root_by_component(static_cast<size_t>(component_count));
	for (int32_t component = 0; component < component_count; component++) {
		root_by_component[component] = find_root(g.parent, component);
	}
	for (int32_t run_index = 0; run_index < run_count; run_index++) {
		int32_t root = root_by_component[run_component[run_index]];
		if (discarded[root]) {
			continue;
		}
		int32_t output_id = component_ids[root];
		int32_t *row = output_ids.data() + static_cast<int64_t>(run_rows[run_index]) * w;
		std::fill(row + run_starts[run_index], row + run_ends[run_index] + 1, output_id);
	}

	int64_t unresolved_active_cells = 0;
	if (!assume_complete_gpu_map) {
		unresolved_active_cells = maxi(active_cells - represented_active_cells, 0);
	}
	const int64_t unassigned_active_cells = unresolved_active_cells + discarded_cells;
	PackedByteArray output = int32_to_bytes(output_ids);
	const int64_t finalize_done_usec = now_usec();

	Dictionary out;
	out["data"] = output;
	out["partition_sizes"] = retained_partition_sizes;
	out["unassigned_active_cells"] = unassigned_active_cells;
	out["removed_non_land"] = removed_non_land;
	out["filled_land"] = filled_land;
	out["seedless_components"] = seedless_components;
	out["split_fragments"] = split_fragments;
	out["merged_components"] = merged_components;
	out["forced_overflow_merges"] = forced_overflow_merges;
	out["minimum_cells"] = minimum_cells;
	out["maximum_cells"] = maximum_cells;
	out["isolated_undersized"] = isolated_undersized;
	out["undersized_nonisolated"] = undersized_nonisolated;
	out["locally_consistent_undersized"] = locally_consistent_undersized;
	out["oversized"] = oversized;
	out["extreme_oversized"] = extreme_oversized;
	out["discarded_isolated_undersized"] = discarded_count;
	out["discarded_isolated_cells"] = discarded_cells;
	out["final_count"] = static_cast<int64_t>(retained_partition_sizes.size());
	out["run_count"] = static_cast<int64_t>(run_count);
	out["timing_fill_ms"] = static_cast<double>(fill_done_usec - normalization_start_usec) / 1000.0;
	out["timing_components_ms"] = static_cast<double>(components_done_usec - fill_done_usec) / 1000.0;
	out["timing_adjacency_ms"] = static_cast<double>(adjacency_done_usec - components_done_usec) / 1000.0;
	out["timing_merge_ms"] = static_cast<double>(merge_done_usec - adjacency_done_usec) / 1000.0;
	out["timing_finalize_ms"] = static_cast<double>(finalize_done_usec - merge_done_usec) / 1000.0;
	out["timing_total_internal_ms"] = static_cast<double>(finalize_done_usec - normalization_start_usec) / 1000.0;
	return out;
}

} // namespace pg
