// Portage natif, octet pour octet, de PGHydrologySolver.solve_surface_and_water()
// et de son accumulation en ordre Priority-Flood inverse. Chaque boucle suit
// l'ordre du GDScript (voisins, files, sommes en double stockées en float32) :
// la moindre divergence changerait un parent de drainage, donc les rivières.
#include "hydrology.h"

#include "pg_common.h"

#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <vector>

using namespace godot;

namespace pg {

namespace {

constexpr uint8_t DIR_SINK = 255;
constexpr uint8_t WATER_NONE = 0;
constexpr uint8_t WATER_SALT = 1;
constexpr uint8_t WATER_FRESH = 2;
constexpr double WATER_MAX_TEMP = 100.0;
constexpr double MIN_ROUTING_EPSILON_M = 0.01;

int64_t now_usec() {
	return std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch())
			.count();
}

double elapsed_ms(int64_t start_usec) {
	return double(now_usec() - start_usec) / 1000.0;
}

inline float read_f32(const uint8_t *bytes, int64_t offset) {
	float value;
	std::memcpy(&value, bytes + offset, sizeof(float));
	return value;
}

inline uint32_t read_u32(const uint8_t *bytes, int64_t offset) {
	uint32_t value;
	std::memcpy(&value, bytes + offset, sizeof(uint32_t));
	return value;
}

// _priority_key_from_bits() : ordre total (altitude float32, index), -0 == +0.
inline int64_t priority_key_from_bits(uint32_t raw_bits, int64_t index) {
	if ((raw_bits & 0x7FFFFFFFu) == 0) {
		raw_bits = 0;
	}
	uint32_t ordered_bits = (raw_bits & 0x80000000u) != 0 ? ~raw_bits : (raw_bits ^ 0x80000000u);
	int64_t signed_order = int64_t(ordered_bits) - 0x80000000LL;
	return int64_t(uint64_t(signed_order) << 32) | index;
}

inline uint32_t float_bits(float value) {
	uint32_t bits;
	std::memcpy(&bits, &value, sizeof(uint32_t));
	return bits;
}

bool temperature_allows_surface_fluid(double temperature, int64_t atmosphere_type) {
	switch (atmosphere_type) {
		case 1:
			return temperature <= 550.0;
		case 2:
			return temperature >= 150.0 && temperature <= 550.0;
		default:
			return temperature <= WATER_MAX_TEMP;
	}
}

// --- _build_binary_runs_8 -------------------------------------------------

struct Runs {
	std::vector<int32_t> starts;
	std::vector<int32_t> ends;
	std::vector<int32_t> rows;
	std::vector<int32_t> root_by_run;
	std::vector<int32_t> root_sizes;
	int64_t component_count = 0;
};

int32_t run_find_root(std::vector<int32_t> &parent, int32_t value) {
	int32_t root = value;
	while (parent[root] != root) {
		root = parent[root];
	}
	int32_t current = value;
	while (parent[current] != current) {
		int32_t next = parent[current];
		parent[current] = root;
		current = next;
	}
	return root;
}

void run_union_smallest(std::vector<int32_t> &parent, int32_t a, int32_t b) {
	int32_t root_a = run_find_root(parent, a);
	int32_t root_b = run_find_root(parent, b);
	if (root_a == root_b) {
		return;
	}
	if (root_a < root_b) {
		parent[root_b] = root_a;
	} else {
		parent[root_a] = root_b;
	}
}

Runs build_binary_runs_8(const uint8_t *mask, int64_t width, int64_t height) {
	Runs runs;
	std::vector<int32_t> run_parent;
	std::vector<int32_t> row_run_begin(height);
	std::vector<int32_t> row_run_end(height);

	for (int64_t y = 0; y < height; y++) {
		const int64_t row = y * width;
		const int32_t row_begin = int32_t(runs.starts.size());
		row_run_begin[y] = row_begin;
		int64_t x = 0;
		while (x < width) {
			while (x < width && mask[row + x] == WATER_NONE) {
				x++;
			}
			if (x >= width) {
				break;
			}
			const int64_t start_x = x;
			x++;
			while (x < width && mask[row + x] != WATER_NONE) {
				x++;
			}
			const int32_t run_index = int32_t(runs.starts.size());
			runs.starts.push_back(int32_t(start_x));
			runs.ends.push_back(int32_t(x - 1));
			runs.rows.push_back(int32_t(y));
			run_parent.push_back(run_index);
		}
		const int32_t row_end = int32_t(runs.starts.size());
		row_run_end[y] = row_end;

		if (row_end - row_begin >= 2 && runs.starts[row_begin] == 0 && runs.ends[row_end - 1] == width - 1) {
			run_union_smallest(run_parent, row_begin, row_end - 1);
		}

		if (y == 0 || row_begin >= row_end) {
			continue;
		}
		const int32_t previous_begin = row_run_begin[y - 1];
		const int32_t previous_end = row_run_end[y - 1];
		int32_t previous_cursor = previous_begin;
		for (int32_t current_run = row_begin; current_run < row_end; current_run++) {
			const int64_t start_x = runs.starts[current_run];
			const int64_t end_x = runs.ends[current_run];
			while (previous_cursor < previous_end && runs.ends[previous_cursor] < start_x - 1) {
				previous_cursor++;
			}
			int32_t candidate_run = previous_cursor;
			while (candidate_run < previous_end && runs.starts[candidate_run] <= end_x + 1) {
				if (runs.ends[candidate_run] >= start_x - 1) {
					run_union_smallest(run_parent, current_run, candidate_run);
				}
				candidate_run++;
			}
			if (start_x == 0 && previous_end > previous_begin && runs.ends[previous_end - 1] == width - 1) {
				run_union_smallest(run_parent, current_run, previous_end - 1);
			}
			if (end_x == width - 1 && previous_end > previous_begin && runs.starts[previous_begin] == 0) {
				run_union_smallest(run_parent, current_run, previous_begin);
			}
		}
	}

	const size_t run_count = runs.starts.size();
	runs.root_by_run.assign(run_count, 0);
	runs.root_sizes.assign(run_count, 0);
	for (size_t run_index = 0; run_index < run_count; run_index++) {
		const int32_t root = run_find_root(run_parent, int32_t(run_index));
		runs.root_by_run[run_index] = root;
		if (runs.root_sizes[root] == 0) {
			runs.component_count++;
		}
		runs.root_sizes[root] += runs.ends[run_index] - runs.starts[run_index] + 1;
	}
	return runs;
}

Dictionary retain_lake_components(const uint8_t *candidates, const uint8_t *deep_mask, uint8_t *water_mask, int64_t width,
		int64_t height, int64_t minimum_size, uint8_t *flow_direction) {
	Runs runs = build_binary_runs_8(candidates, width, height);
	const size_t run_count = runs.starts.size();
	std::vector<uint8_t> retained_root(run_count, 0);
	std::vector<uint8_t> root_is_deep(run_count, 0);
	for (size_t run_index = 0; run_index < run_count; run_index++) {
		const int64_t row = int64_t(runs.rows[run_index]) * width;
		for (int64_t x = runs.starts[run_index]; x <= runs.ends[run_index]; x++) {
			if (deep_mask[row + x] != 0) {
				root_is_deep[runs.root_by_run[run_index]] = 1;
				break;
			}
		}
	}
	int64_t retained_components = 0;
	int64_t retained_cells = 0;
	int64_t removed_cells = 0;
	for (size_t root = 0; root < run_count; root++) {
		const int64_t size = runs.root_sizes[root];
		if (size <= 0) {
			continue;
		}
		if (size >= minimum_size && root_is_deep[root] != 0) {
			retained_root[root] = 1;
			retained_components++;
			retained_cells += size;
		} else {
			removed_cells += size;
		}
	}
	for (size_t run_index = 0; run_index < run_count; run_index++) {
		if (retained_root[runs.root_by_run[run_index]] == 0) {
			continue;
		}
		const int64_t row = int64_t(runs.rows[run_index]) * width;
		for (int64_t x = runs.starts[run_index]; x <= runs.ends[run_index]; x++) {
			const int64_t cell = row + x;
			water_mask[cell] = WATER_FRESH;
			flow_direction[cell] = DIR_SINK;
		}
	}
	Dictionary stats;
	stats["lake_candidate_components"] = runs.component_count;
	stats["lake_components_retained"] = retained_components;
	stats["lake_cells_retained"] = retained_cells;
	stats["lake_cells_removed"] = removed_cells;
	stats["lake_component_runs"] = int64_t(run_count);
	return stats;
}

Dictionary classify_water_components(uint8_t *water_mask, const uint8_t *initial_water_mask, int64_t width,
		int64_t height, int64_t saltwater_min_cells) {
	Runs runs = build_binary_runs_8(water_mask, width, height);
	const size_t run_count = runs.starts.size();
	std::vector<uint8_t> root_touches_ocean(run_count, 0);
	for (size_t run_index = 0; run_index < run_count; run_index++) {
		const int32_t root = runs.root_by_run[run_index];
		if (root_touches_ocean[root] != 0) {
			continue;
		}
		const int64_t row = int64_t(runs.rows[run_index]) * width;
		for (int64_t x = runs.starts[run_index]; x <= runs.ends[run_index]; x++) {
			if (initial_water_mask[row + x] != WATER_NONE) {
				root_touches_ocean[root] = 1;
				break;
			}
		}
	}

	std::vector<uint8_t> root_water_type(run_count, WATER_NONE);
	int64_t salt_components = 0;
	int64_t fresh_components = 0;
	int64_t total_water_cells = 0;
	int64_t largest_component = 0;
	for (size_t root = 0; root < run_count; root++) {
		const int64_t size = runs.root_sizes[root];
		if (size <= 0) {
			continue;
		}
		uint8_t water_type = WATER_FRESH;
		if (root_touches_ocean[root] != 0 && size >= saltwater_min_cells) {
			water_type = WATER_SALT;
			salt_components++;
		} else {
			fresh_components++;
		}
		root_water_type[root] = water_type;
		total_water_cells += size;
		largest_component = maxi(largest_component, size);
	}
	for (size_t run_index = 0; run_index < run_count; run_index++) {
		const uint8_t water_type = root_water_type[runs.root_by_run[run_index]];
		const int64_t row = int64_t(runs.rows[run_index]) * width;
		for (int64_t x = runs.starts[run_index]; x <= runs.ends[run_index]; x++) {
			water_mask[row + x] = water_type;
		}
	}

	Dictionary stats;
	stats["water_components"] = salt_components + fresh_components;
	stats["saltwater_components"] = salt_components;
	stats["freshwater_components"] = fresh_components;
	stats["total_water_cells"] = total_water_cells;
	stats["largest_water_component"] = largest_component;
	stats["water_component_runs"] = int64_t(run_count);
	return stats;
}

void merge_into(Dictionary &target, const Dictionary &source) {
	Array keys = source.keys();
	for (int64_t i = 0; i < keys.size(); i++) {
		target[keys[i]] = source[keys[i]];
	}
}

} // namespace

// ---------------------------------------------------------------------------
// solve_surface_and_water
// ---------------------------------------------------------------------------

Dictionary hydrology_solve_surface_and_water(const PackedByteArray &geo_data, const PackedByteArray &climate_data,
		const PackedByteArray &initial_water_mask_data, int64_t width, int64_t height, double sea_level,
		double min_lake_depth_m, int64_t min_lake_cells, int64_t saltwater_min_cells, int64_t atmosphere_type,
		int64_t polar_rows, const PackedByteArray &closed_lakes) {
	(void)sea_level;
	const int64_t solve_start_usec = now_usec();
	const int64_t pixel_count = width * height;
	if (width <= 0 || height <= 0 || geo_data.size() != pixel_count * 16 || climate_data.size() != pixel_count * 16 ||
			initial_water_mask_data.size() != pixel_count) {
		UtilityFunctions::push_error("[Hydrology] Invalid input sizes for surface solve");
		return Dictionary();
	}

	const uint8_t *geo = geo_data.ptr();
	const uint8_t *ocean_mask = initial_water_mask_data.ptr();
	// Un lac fermé est un terminus du drainage, comme l'océan.
	PackedByteArray outlet_mask_data = initial_water_mask_data;
	if (closed_lakes.size() == pixel_count) {
		uint8_t *outlet_mask = outlet_mask_data.ptrw();
		const uint8_t *closed = closed_lakes.ptr();
		for (int64_t index = 0; index < pixel_count; index++) {
			if (outlet_mask[index] == WATER_NONE && closed[index] != 0) {
				outlet_mask[index] = WATER_FRESH;
			}
		}
	}
	const uint8_t *initial_water_mask = outlet_mask_data.ptr();

	std::vector<float> original(pixel_count);
	PackedInt32Array routing_parent_array;
	routing_parent_array.resize(pixel_count);
	int32_t *routing_parent = routing_parent_array.ptrw();
	PackedByteArray flow_direction_array;
	flow_direction_array.resize(pixel_count);
	uint8_t *flow_direction = flow_direction_array.ptrw();
	std::vector<int64_t> priority_keys(pixel_count);
	PackedInt32Array routing_order_array;
	routing_order_array.resize(pixel_count);
	int32_t *routing_order = routing_order_array.ptrw();
	int64_t routing_order_count = 0;
	std::fill(routing_parent, routing_parent + pixel_count, -1);
	std::fill(flow_direction, flow_direction + pixel_count, DIR_SINK);
	int64_t priority_key_count = 0;
	for (int64_t index = 0; index < pixel_count; index++) {
		original[index] = read_f32(geo, index * 16);
		if (initial_water_mask[index] == WATER_NONE) {
			priority_keys[priority_key_count++] = priority_key_from_bits(read_u32(geo, index * 16), index);
		}
	}
	std::vector<float> filled = original;
	const double decode_ms = elapsed_ms(solve_start_usec);

	const int64_t flood_start_usec = now_usec();
	std::vector<uint8_t> visited(pixel_count, 0);
	int64_t visited_count = 0;

	std::vector<int64_t> left_x(width), right_x(width), up_row(height), down_row(height);
	for (int64_t x = 0; x < width; x++) {
		left_x[x] = x > 0 ? x - 1 : width - 1;
		right_x[x] = x + 1 < width ? x + 1 : 0;
	}
	for (int64_t y = 0; y < height; y++) {
		up_row[y] = maxi(y - 1, 0) * width;
		down_row[y] = mini(y + 1, height - 1) * width;
	}

	for (int64_t y = 0; y < height; y++) {
		const int64_t row = y * width;
		const bool polar_outlet = y < polar_rows || y >= height - polar_rows;
		for (int64_t x = 0; x < width; x++) {
			const int64_t index = row + x;
			if (initial_water_mask[index] > WATER_NONE || polar_outlet) {
				visited[index] = 1;
				visited_count++;
				if (polar_outlet && initial_water_mask[index] == WATER_NONE) {
					routing_order[routing_order_count++] = int32_t(index);
				}
			}
		}
	}

	std::vector<uint8_t> queued(pixel_count, 0);
	std::vector<int64_t> x_by_index(pixel_count);
	int64_t pending_count = 0;
	auto mark_outlet = [&](int64_t outlet) {
		if (visited[outlet] != 0 && queued[outlet] == 0) {
			queued[outlet] = 1;
			pending_count++;
			if (initial_water_mask[outlet] != WATER_NONE) {
				priority_keys[priority_key_count++] = priority_key_from_bits(read_u32(geo, outlet * 16), outlet);
			}
		}
	};
	if (visited_count * 2 > pixel_count) {
		for (int64_t y = 0; y < height; y++) {
			const int64_t row = y * width;
			const int64_t row_up = up_row[y];
			const int64_t row_down = down_row[y];
			for (int64_t x = 0; x < width; x++) {
				const int64_t index = row + x;
				x_by_index[index] = x;
				if (visited[index] != 0) {
					continue;
				}
				const int64_t left = left_x[x];
				const int64_t right = right_x[x];
				mark_outlet(row_up + left);
				mark_outlet(row_up + x);
				mark_outlet(row_up + right);
				mark_outlet(row + left);
				mark_outlet(row + right);
				mark_outlet(row_down + left);
				mark_outlet(row_down + x);
				mark_outlet(row_down + right);
			}
		}
	} else {
		for (int64_t y = 0; y < height; y++) {
			const int64_t row = y * width;
			const int64_t row_up = up_row[y];
			const int64_t row_down = down_row[y];
			for (int64_t x = 0; x < width; x++) {
				const int64_t index = row + x;
				x_by_index[index] = x;
				if (visited[index] == 0) {
					continue;
				}
				const int64_t left = left_x[x];
				const int64_t right = right_x[x];
				if (visited[row_up + left] == 0 || visited[row_up + x] == 0 || visited[row_up + right] == 0 ||
						visited[row + left] == 0 || visited[row + right] == 0 || visited[row_down + left] == 0 ||
						visited[row_down + x] == 0 || visited[row_down + right] == 0) {
					queued[index] = 1;
					pending_count++;
					if (initial_water_mask[index] != WATER_NONE) {
						priority_keys[priority_key_count++] =
								priority_key_from_bits(read_u32(geo, index * 16), index);
					}
				}
			}
		}
	}

	const int64_t outlet_frontier_cells = pending_count;
	priority_keys.resize(priority_key_count);
	const int64_t priority_sort_start_usec = now_usec();
	std::sort(priority_keys.begin(), priority_keys.end());
	const double priority_sort_ms = elapsed_ms(priority_sort_start_usec);

	std::vector<int32_t> pit_queue(pixel_count);
	int64_t pit_head = 0;
	int64_t pit_tail = 0;
	int64_t heap_pop_count = 0;
	int64_t pit_pop_count = 0;
	int64_t priority_cursor = 0;
	int64_t priority_scanned_cells = 0;
	std::vector<int32_t> seam_children;
	std::vector<int32_t> lake_bed_cells;
	lake_bed_cells.reserve(1024);
	std::vector<uint8_t> deep_mask(pixel_count, 0);
	int64_t filled_cell_count = 0;
	const double lake_depth_threshold = maxf(min_lake_depth_m, MIN_ROUTING_EPSILON_M);

	while (pending_count > 0 || pit_head < pit_tail) {
		int64_t current;
		if (pit_head < pit_tail) {
			current = pit_queue[pit_head++];
			pit_pop_count++;
		} else {
			pit_head = 0;
			pit_tail = 0;
			current = -1;
			while (priority_cursor < priority_key_count) {
				const int64_t candidate = priority_keys[priority_cursor] & 0xFFFFFFFFLL;
				priority_cursor++;
				priority_scanned_cells++;
				if (queued[candidate] == 0) {
					continue;
				}
				queued[candidate] = 0;
				pending_count--;
				current = candidate;
				break;
			}
			if (current < 0) {
				UtilityFunctions::push_error("[Hydrology] Monotone priority cursor exhausted before open set");
				break;
			}
			heap_pop_count++;
		}

		const double current_level = filled[current];
		const int64_t current_x = x_by_index[current];
		const int64_t row_base = current - current_x;
		const int64_t left = left_x[current_x];
		const int64_t right = right_x[current_x];
		const int64_t row_up = row_base >= width ? row_base - width : row_base;
		const int64_t row_down = row_base + width < pixel_count ? row_base + width : row_base;

		auto discover = [&](int64_t neighbor, uint8_t direction, bool seam) {
			if (visited[neighbor] != 0) {
				return;
			}
			visited[neighbor] = 1;
			visited_count++;
			routing_parent[neighbor] = int32_t(current);
			routing_order[routing_order_count++] = int32_t(neighbor);
			flow_direction[neighbor] = direction;
			if (seam) {
				seam_children.push_back(int32_t(neighbor));
			}
			const double neighbor_level = original[neighbor];
			if (neighbor_level <= current_level) {
				filled[neighbor] = float(current_level);
				const double fill_depth = current_level - neighbor_level;
				if (fill_depth > MIN_ROUTING_EPSILON_M) {
					filled_cell_count++;
					lake_bed_cells.push_back(int32_t(neighbor));
				}
				if (fill_depth >= lake_depth_threshold) {
					deep_mask[neighbor] = 1;
				}
				pit_queue[pit_tail++] = int32_t(neighbor);
			} else {
				filled[neighbor] = float(neighbor_level);
				queued[neighbor] = 1;
				pending_count++;
			}
		};
		const bool left_seam = current_x == 0;
		const bool right_seam = current_x + 1 == width;
		discover(row_up + left, 7, left_seam);
		discover(row_up + current_x, 6, false);
		discover(row_up + right, 5, right_seam);
		discover(row_base + left, 4, left_seam);
		discover(row_base + right, 3, right_seam);
		discover(row_down + left, 2, left_seam);
		discover(row_down + current_x, 1, false);
		discover(row_down + right, 0, right_seam);
	}

	if (visited_count != pixel_count) {
		UtilityFunctions::push_error("[Hydrology] Priority flood did not visit the complete map");
	}
	routing_order_array.resize(routing_order_count);
	const double priority_flood_ms = elapsed_ms(flood_start_usec);
	std::vector<int64_t>().swap(priority_keys);
	std::vector<uint8_t>().swap(queued);
	std::vector<int64_t>().swap(x_by_index);

	const int64_t candidate_start_usec = now_usec();
	std::vector<uint8_t> candidate_mask(pixel_count, 0);
	int64_t lake_candidate_cells = 0;
	const uint8_t *climate = climate_data.ptr();
	for (int32_t index : lake_bed_cells) {
		const double temperature = read_f32(climate, int64_t(index) * 16);
		if (temperature_allows_surface_fluid(temperature, atmosphere_type)) {
			candidate_mask[index] = 1;
			lake_candidate_cells++;
		}
	}
	std::vector<int32_t>().swap(lake_bed_cells);
	const double candidate_ms = elapsed_ms(candidate_start_usec);

	PackedByteArray water_mask_array = outlet_mask_data;
	uint8_t *water_mask = water_mask_array.ptrw();
	// ptrw() a pu copier le tableau (copie sur écriture) : flow_direction est
	// relu ici pour écrire dans le tampon définitif.
	flow_direction = flow_direction_array.ptrw();
	const int64_t lake_components_start_usec = now_usec();
	Dictionary lake_component_stats = retain_lake_components(
			candidate_mask.data(), deep_mask.data(), water_mask, width, height, maxi(min_lake_cells, 1), flow_direction);
	const double lake_components_ms = elapsed_ms(lake_components_start_usec);
	std::vector<uint8_t>().swap(candidate_mask);

	std::vector<float>().swap(filled);
	std::vector<float>().swap(original);
	const int64_t water_components_start_usec = now_usec();
	Dictionary water_stats = classify_water_components(
			water_mask, ocean_mask, width, height, maxi(saltwater_min_cells, 1));
	const double water_components_ms = elapsed_ms(water_components_start_usec);

	const double surface_total_ms = elapsed_ms(solve_start_usec);
	int64_t routing_seam_links = 0;
	for (int32_t child : seam_children) {
		if (water_mask[child] == WATER_NONE) {
			routing_seam_links++;
		}
	}

	Dictionary stats;
	stats["priority_flood_visited_cells"] = visited_count;
	stats["routing_order_cells"] = routing_order_count;
	stats["priority_flood_outlet_frontier_cells"] = outlet_frontier_cells;
	stats["priority_flood_heap_pops"] = heap_pop_count;
	stats["priority_flood_pit_pops"] = pit_pop_count;
	stats["depression_filled_cells"] = filled_cell_count;
	stats["lake_candidate_cells"] = lake_candidate_cells;
	stats["surface_decode_ms"] = decode_ms;
	stats["priority_sort_ms"] = priority_sort_ms;
	stats["priority_sorted_cells"] = priority_key_count;
	stats["priority_flood_ms"] = priority_flood_ms;
	stats["priority_scanned_cells"] = priority_scanned_cells;
	stats["lake_candidate_ms"] = candidate_ms;
	stats["lake_components_ms"] = lake_components_ms;
	stats["water_components_ms"] = water_components_ms;
	stats["surface_total_ms"] = surface_total_ms;
	merge_into(stats, lake_component_stats);
	merge_into(stats, water_stats);

	if (width < 3) {
		flow_direction_array = PackedByteArray();
		routing_order_array = PackedInt32Array();
	}

	Dictionary result;
	result["water_mask"] = water_mask_array;
	result["routing_parent"] = routing_parent_array;
	result["routing_child_count"] = PackedByteArray();
	result["routing_order"] = routing_order_array;
	result["flow_direction"] = flow_direction_array;
	result["routing_seam_links"] = routing_seam_links;
	result["stats"] = stats;
	return result;
}

// ---------------------------------------------------------------------------
// _accumulate_flow_reverse_priority_order
// ---------------------------------------------------------------------------

Dictionary hydrology_accumulate_flow_ordered(const PackedInt32Array &routing_parent_array,
		const PackedByteArray &water_mask_array, const PackedByteArray &local_flux_data, int64_t width,
		int64_t height, const PackedByteArray &flow_direction_array, int64_t precomputed_seam_links,
		const PackedInt32Array &routing_order_array, int64_t polar_rows) {
	const int64_t pixel_count = width * height;
	if (routing_parent_array.size() != pixel_count || water_mask_array.size() != pixel_count ||
			local_flux_data.size() != pixel_count * 4 || flow_direction_array.size() != pixel_count) {
		UtilityFunctions::push_error("[Hydrology] Invalid input sizes for flow accumulation");
		return Dictionary();
	}
	const int32_t *routing_parent = routing_parent_array.ptr();
	const uint8_t *water_mask = water_mask_array.ptr();
	const uint8_t *flow_direction = flow_direction_array.ptr();
	const int32_t *routing_order = routing_order_array.ptr();
	const int64_t order_size = routing_order_array.size();

	PackedFloat32Array flux_array = local_flux_data.to_float32_array();
	float *flux = flux_array.ptrw();
	int64_t land_cells = 0;
	double local_precipitation = 0.0;
	double terminal_flux = 0.0;
	double max_land_flux = 0.0;
	int64_t routing_invalid_parents = 0;
	int64_t nonpolar_land_sinks = 0;
	const int64_t seam_flow_links = maxi(precomputed_seam_links, 0);

	for (int64_t index = 0; index < pixel_count; index++) {
		const double value = flux[index];
		const double local_flux = maxf(value, 0.0);
		if (local_flux != value) {
			flux[index] = float(local_flux);
		}
		if (water_mask[index] != WATER_NONE) {
			local_precipitation += local_flux;
			if (routing_parent[index] < 0) {
				terminal_flux += local_flux;
			}
			continue;
		}
		land_cells++;
		local_precipitation += local_flux;
		const int64_t parent = routing_parent[index];
		if (parent < 0) {
			const int64_t sink_y = index / width;
			if (sink_y >= polar_rows && sink_y < height - polar_rows) {
				routing_invalid_parents++;
				nonpolar_land_sinks++;
			}
		} else if (parent >= pixel_count || flow_direction[index] == DIR_SINK) {
			routing_invalid_parents++;
			nonpolar_land_sinks++;
		}
	}

	int64_t processed_land_cells = 0;
	for (int64_t order_offset = order_size - 1; order_offset >= 0; order_offset--) {
		const int64_t current = routing_order[order_offset];
		if (current < 0 || current >= pixel_count) {
			continue;
		}
		const int64_t target = routing_parent[current];
		if (water_mask[current] == WATER_NONE) {
			processed_land_cells++;
			max_land_flux = maxf(max_land_flux, flux[current]);
			if (target < 0 || target >= pixel_count) {
				terminal_flux += flux[current];
				continue;
			}
		} else if (target < 0 || target >= pixel_count) {
			continue;
		}
		flux[target] = float(double(flux[target]) + double(flux[current]));
		// Un lac plein transmet son débit au déversoir ; l'océan et les lacs
		// fermés, sans aval, le gardent.
		if (water_mask[target] != WATER_NONE && routing_parent[target] < 0) {
			terminal_flux += flux[current];
		}
	}

	const int64_t unresolved_land_cells = land_cells - processed_land_cells;
	const double mass_error = std::fabs(terminal_flux - local_precipitation);
	const double relative_mass_error = mass_error / maxf(local_precipitation, 0.000001);

	Dictionary stats;
	stats["accumulation_mode"] = "reverse_priority_flood_order";
	stats["routing_order_cells"] = order_size;
	stats["land_cells"] = land_cells;
	stats["processed_land_cells"] = processed_land_cells;
	stats["unresolved_land_cells"] = unresolved_land_cells;
	stats["nonpolar_land_sinks"] = nonpolar_land_sinks;
	stats["seam_flow_links"] = seam_flow_links;
	stats["routing_invalid_parents"] = routing_invalid_parents;
	stats["routing_seam_links"] = seam_flow_links;
	stats["local_precipitation"] = local_precipitation;
	stats["terminal_flux"] = terminal_flux;
	stats["mass_error"] = mass_error;
	stats["relative_mass_error"] = relative_mass_error;

	Dictionary result;
	result["flux_data"] = flux_array.to_byte_array();
	result["flow_direction"] = flow_direction_array;
	result["max_land_flux"] = max_land_flux;
	result["stats"] = stats;
	return result;
}

} // namespace pg
