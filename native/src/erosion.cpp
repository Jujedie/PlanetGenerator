// Portage natif, octet pour octet, de PGFluvialErosion.erode()
// (addons/planet_generator/runtime/gpu/fluvial_erosion.gd). Voir ce fichier
// pour le modèle : FastScape (Braun et Willett, 2013) avec n = 1, récepteurs
// et ordre topologique issus d'un Priority-Flood, diffusion de versant
// explicite. Altitudes en float32, calculs intermédiaires en double, dans
// l'ordre exact du GDScript.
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

constexpr uint8_t DIR_NONE = 255;

int64_t now_usec() {
	return std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch())
			.count();
}

inline int64_t priority_key(float level, int64_t index) {
	uint32_t raw_bits;
	std::memcpy(&raw_bits, &level, sizeof(uint32_t));
	if ((raw_bits & 0x7FFFFFFFu) == 0) {
		raw_bits = 0;
	}
	uint32_t ordered_bits = (raw_bits & 0x80000000u) != 0 ? ~raw_bits : (raw_bits ^ 0x80000000u);
	int64_t signed_order = int64_t(ordered_bits) - 0x80000000LL;
	return int64_t(uint64_t(signed_order) << 32) | index;
}

double config_float(const Dictionary &config, const char *key, double fallback) {
	return config.has(key) ? double(config[key]) : fallback;
}

int64_t config_int(const Dictionary &config, const char *key, int64_t fallback) {
	return config.has(key) ? int64_t(config[key]) : fallback;
}

} // namespace

Dictionary fluvial_erode(const PackedFloat32Array &heights_array, const PackedFloat32Array &bedrock_array,
		int64_t width, int64_t height, const PackedFloat64Array &row_dx_array,
		const PackedFloat64Array &row_dy_array, const Dictionary &config) {
	const int64_t started_usec = now_usec();
	const int64_t pixel_count = width * height;
	if (width < 3 || height < 5 || heights_array.size() != pixel_count || bedrock_array.size() != pixel_count ||
			row_dx_array.size() != height || row_dy_array.size() != height) {
		UtilityFunctions::push_error("[Erosion] Invalid input sizes");
		return Dictionary();
	}
	const float *heights = heights_array.ptr();
	const float *bedrock = bedrock_array.ptr();
	const double *row_dx_m = row_dx_array.ptr();
	const double *row_dy_m = row_dy_array.ptr();

	const float sea32 = float(config_float(config, "sea_level", 0.0));
	const double cell_area = maxf(config_float(config, "cell_area_m2", 1000000.0), 1.0);
	const double erodibility = maxf(config_float(config, "erodibility", 0.0), 0.0);
	const double area_exponent = config_float(config, "area_exponent", 0.45);
	const double duration = maxf(config_float(config, "duration_yr", 0.0), 0.0);
	const int64_t steps = maxi(config_int(config, "time_steps", 0), 0);
	const double kappa = maxf(config_float(config, "hillslope_diffusivity", 0.0), 0.0);
	const double contrast = clampf(config_float(config, "bedrock_contrast", 0.0), 0.0, 0.95);
	const int64_t polar_rows = clampi(config_int(config, "polar_rows", 2), 1, maxi(height / 4, 1));
	PackedFloat32Array uplift_array;
	if (config.has("uplift_m_per_yr") && config["uplift_m_per_yr"].get_type() == Variant::PACKED_FLOAT32_ARRAY) {
		uplift_array = config["uplift_m_per_yr"];
	}
	const bool growth = uplift_array.size() != pixel_count;

	std::vector<uint8_t> ocean(pixel_count, 0);
	int64_t land_cells = 0;
	double land_sum_before = 0.0;
	for (int64_t index = 0; index < pixel_count; index++) {
		if (heights[index] < sea32) {
			ocean[index] = 1;
		} else {
			land_cells++;
			land_sum_before += heights[index];
		}
	}

	PackedFloat32Array current_array = heights_array;
	float *current = current_array.ptrw();
	const bool active = steps > 0 && duration > 0.0 && (erodibility > 0.0 || kappa > 0.0) && land_cells > 0;
	Dictionary stats;
	stats["erosion_active"] = active;
	stats["erosion_mode"] = growth ? "growth_from_relief" : "uplift_map";
	stats["time_steps"] = active ? steps : int64_t(0);
	stats["land_cells"] = land_cells;
	stats["flood_pops"] = int64_t(0);
	stats["diffusion_enabled"] = kappa > 0.0;
	if (!active) {
		const double mean_before = land_sum_before / double(maxi(land_cells, 1));
		stats["mean_land_height_before_m"] = mean_before;
		stats["mean_land_height_after_m"] = mean_before;
		stats["max_incision_m"] = 0.0;
		stats["mean_incision_m"] = 0.0;
		stats["total_ms"] = double(now_usec() - started_usec) / 1000.0;
		Dictionary result;
		result["heights"] = current_array;
		result["stats"] = stats;
		return result;
	}

	const double dt = duration / double(steps);
	std::vector<double> uplift_rate(pixel_count, 0.0);
	std::vector<double> erodibility_by_cell(pixel_count, 0.0);
	const float *uplift = uplift_array.ptr();
	for (int64_t index = 0; index < pixel_count; index++) {
		if (ocean[index] != 0) {
			continue;
		}
		if (growth) {
			uplift_rate[index] = (double(heights[index]) - double(sea32)) / duration;
			current[index] = sea32;
		} else {
			uplift_rate[index] = uplift[index];
		}
		const double hardness = clampf(bedrock[index], 0.0, 1.0);
		erodibility_by_cell[index] = erodibility * (1.0 + contrast * (1.0 - 2.0 * hardness));
	}

	std::vector<int64_t> left_x(width), right_x(width);
	for (int64_t x = 0; x < width; x++) {
		left_x[x] = x > 0 ? x - 1 : width - 1;
		right_x[x] = x + 1 < width ? x + 1 : 0;
	}

	std::vector<float> levels(pixel_count);
	std::vector<float> filled(pixel_count);
	std::vector<uint8_t> visited(pixel_count);
	std::vector<uint8_t> queued(pixel_count);
	std::vector<int32_t> parent(pixel_count);
	std::vector<uint8_t> direction(pixel_count);
	std::vector<int32_t> order(pixel_count);
	std::vector<int32_t> pit_queue(pixel_count);
	std::vector<double> area(pixel_count);
	std::vector<int64_t> keys;
	keys.reserve(pixel_count);
	std::vector<float> scratch;
	int64_t total_flood_pops = 0;

	for (int64_t step = 0; step < steps; step++) {
		// 1. Soulèvement.
		for (int64_t index = 0; index < pixel_count; index++) {
			if (ocean[index] == 0) {
				current[index] = float(double(current[index]) + uplift_rate[index] * dt);
			}
		}

		// 2. Priority-Flood.
		std::fill(visited.begin(), visited.end(), 0);
		std::fill(queued.begin(), queued.end(), 0);
		std::fill(parent.begin(), parent.end(), -1);
		std::fill(direction.begin(), direction.end(), DIR_NONE);
		for (int64_t index = 0; index < pixel_count; index++) {
			levels[index] = ocean[index] != 0 ? sea32 : current[index];
		}
		for (int64_t y = 0; y < height; y++) {
			const bool polar = y < polar_rows || y >= height - polar_rows;
			const int64_t row = y * width;
			for (int64_t x = 0; x < width; x++) {
				const int64_t index = row + x;
				if (polar || ocean[index] != 0) {
					visited[index] = 1;
				}
			}
		}
		keys.clear();
		int64_t pending = 0;
		for (int64_t y = 0; y < height; y++) {
			const int64_t row = y * width;
			const int64_t row_up = maxi(y - 1, 0) * width;
			const int64_t row_down = mini(y + 1, height - 1) * width;
			for (int64_t x = 0; x < width; x++) {
				const int64_t index = row + x;
				if (visited[index] == 0) {
					keys.push_back(priority_key(levels[index], index));
					continue;
				}
				const int64_t left = left_x[x];
				const int64_t right = right_x[x];
				if (visited[row_up + left] == 0 || visited[row_up + x] == 0 || visited[row_up + right] == 0 ||
						visited[row + left] == 0 || visited[row + right] == 0 || visited[row_down + left] == 0 ||
						visited[row_down + x] == 0 || visited[row_down + right] == 0) {
					queued[index] = 1;
					pending++;
					keys.push_back(priority_key(levels[index], index));
				}
			}
		}
		sort_priority_keys(keys);
		const int64_t key_count = int64_t(keys.size());

		std::copy(levels.begin(), levels.end(), filled.begin());
		int64_t order_count = 0;
		int64_t pit_head = 0;
		int64_t pit_tail = 0;
		int64_t cursor = 0;
		while (pending > 0 || pit_head < pit_tail) {
			int64_t cell;
			if (pit_head < pit_tail) {
				cell = pit_queue[pit_head++];
			} else {
				pit_head = 0;
				pit_tail = 0;
				cell = -1;
				while (cursor < key_count) {
					const int64_t candidate = keys[cursor] & 0xFFFFFFFFLL;
					cursor++;
					if (queued[candidate] == 0) {
						continue;
					}
					queued[candidate] = 0;
					pending--;
					cell = candidate;
					break;
				}
				if (cell < 0) {
					UtilityFunctions::push_error("[Erosion] Priority-Flood cursor exhausted before open set");
					break;
				}
			}
			total_flood_pops++;
			const double current_level = filled[cell];
			const int64_t cx = cell % width;
			const int64_t row_base = cell - cx;
			const int64_t cy = row_base / width;
			const int64_t row_up = maxi(cy - 1, 0) * width;
			const int64_t row_down = mini(cy + 1, height - 1) * width;
			const int64_t left = left_x[cx];
			const int64_t right = right_x[cx];
			const int64_t neighbors[8] = {
				row_up + left, row_up + cx, row_up + right,
				row_base + left, row_base + right,
				row_down + left, row_down + cx, row_down + right,
			};
			for (int k = 0; k < 8; k++) {
				const int64_t neighbor = neighbors[k];
				if (visited[neighbor] != 0) {
					continue;
				}
				visited[neighbor] = 1;
				parent[neighbor] = int32_t(cell);
				direction[neighbor] = uint8_t(k);
				order[order_count++] = int32_t(neighbor);
				const double neighbor_level = current[neighbor];
				if (neighbor_level <= current_level) {
					filled[neighbor] = float(current_level);
					pit_queue[pit_tail++] = int32_t(neighbor);
				} else {
					queued[neighbor] = 1;
					pending++;
				}
			}
		}

		// 3. Aire drainée.
		for (int64_t index = 0; index < pixel_count; index++) {
			area[index] = ocean[index] != 0 ? 0.0 : cell_area;
		}
		for (int64_t offset = order_count - 1; offset >= 0; offset--) {
			const int64_t cell = order[offset];
			const int64_t receiver = parent[cell];
			if (ocean[receiver] == 0) {
				area[receiver] += area[cell];
			}
		}

		// 4. Incision implicite.
		if (erodibility > 0.0) {
			// Les crêtes ne drainent que leur propre case : même puissance pour toutes.
			const double ridge_power = pg_pow(cell_area, area_exponent);
			for (int64_t offset = 0; offset < order_count; offset++) {
				const int64_t cell = order[offset];
				const int64_t receiver = parent[cell];
				const double receiver_height = ocean[receiver] != 0 ? double(sea32) : double(current[receiver]);
				const double cell_height = current[cell];
				if (cell_height <= receiver_height) {
					continue;
				}
				const int64_t y = cell / width;
				const int64_t receiver_y = receiver / width;
				const int k = direction[cell];
				double distance;
				if (k == 3 || k == 4) {
					distance = row_dx_m[y];
				} else {
					const double north_south = 0.5 * (row_dy_m[y] + row_dy_m[receiver_y]);
					if (k == 1 || k == 6) {
						distance = north_south;
					} else {
						distance = std::sqrt(row_dx_m[y] * row_dx_m[y] + north_south * north_south);
					}
				}
				const double power = area[cell] == cell_area ? ridge_power : pg_pow(area[cell], area_exponent);
				const double factor = erodibility_by_cell[cell] * dt * power / distance;
				current[cell] = float((cell_height + factor * receiver_height) / (1.0 + factor));
			}
		}

		// 5. Diffusion de versant.
		if (kappa > 0.0) {
			scratch.assign(current, current + pixel_count);
			for (int64_t y = polar_rows; y < height - polar_rows; y++) {
				const double ax = minf(kappa * dt / (row_dx_m[y] * row_dx_m[y]), 0.2);
				const double ay = minf(kappa * dt / (row_dy_m[y] * row_dy_m[y]), 0.2);
				const int64_t row = y * width;
				for (int64_t x = 0; x < width; x++) {
					const int64_t index = row + x;
					if (ocean[index] != 0) {
						continue;
					}
					const int64_t west = row + left_x[x];
					const int64_t east = row + right_x[x];
					const int64_t north = index - width;
					const int64_t south = index + width;
					const double hc = current[index];
					const double hw = ocean[west] != 0 ? double(sea32) : double(current[west]);
					const double he = ocean[east] != 0 ? double(sea32) : double(current[east]);
					const double hn = ocean[north] != 0 ? double(sea32) : double(current[north]);
					const double hs = ocean[south] != 0 ? double(sea32) : double(current[south]);
					scratch[index] = float(hc + ax * (he - 2.0 * hc + hw) + ay * (hn - 2.0 * hc + hs));
				}
			}
			std::copy(scratch.begin(), scratch.end(), current);
		}
	}

	double land_sum_after = 0.0;
	double incision_sum = 0.0;
	double max_incision = 0.0;
	for (int64_t index = 0; index < pixel_count; index++) {
		if (ocean[index] != 0) {
			continue;
		}
		if (current[index] < sea32) {
			current[index] = sea32;
		}
		land_sum_after += current[index];
		const double incision = double(heights[index]) - double(current[index]);
		incision_sum += incision;
		max_incision = maxf(max_incision, incision);
	}

	stats["flood_pops"] = total_flood_pops;
	stats["mean_land_height_before_m"] = land_sum_before / double(land_cells);
	stats["mean_land_height_after_m"] = land_sum_after / double(land_cells);
	stats["max_incision_m"] = max_incision;
	stats["mean_incision_m"] = incision_sum / double(land_cells);
	stats["total_ms"] = double(now_usec() - started_usec) / 1000.0;
	Dictionary result;
	result["heights"] = current_array;
	result["stats"] = stats;
	return result;
}

} // namespace pg

namespace pg {

// PGFluvialErosion.erode_geo() : lit R (altitude) et G (dureté) d'une texture
// geo RGBA32F, érode, et renvoie la texture avec R remplacé.
Dictionary fluvial_erode_geo(const PackedByteArray &geo_data, int64_t width, int64_t height,
		const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m, const Dictionary &config) {
	const int64_t pixel_count = width * height;
	if (width <= 0 || height <= 0 || geo_data.size() != pixel_count * 16) {
		UtilityFunctions::push_error("[Erosion] Invalid geo texture size");
		return Dictionary();
	}
	PackedFloat32Array texels = geo_data.to_float32_array();
	const float *source = texels.ptr();
	PackedFloat32Array heights;
	PackedFloat32Array bedrock;
	heights.resize(pixel_count);
	bedrock.resize(pixel_count);
	float *h = heights.ptrw();
	float *b = bedrock.ptrw();
	for (int64_t index = 0; index < pixel_count; index++) {
		h[index] = source[index * 4];
		b[index] = source[index * 4 + 1];
	}
	Dictionary eroded = fluvial_erode(heights, bedrock, width, height, row_dx_m, row_dy_m, config);
	if (eroded.is_empty()) {
		return Dictionary();
	}
	PackedFloat32Array new_heights = eroded["heights"];
	const float *nh = new_heights.ptr();
	float *target = texels.ptrw();
	for (int64_t index = 0; index < pixel_count; index++) {
		target[index * 4] = nh[index];
	}
	Dictionary result;
	result["geo_data"] = texels.to_byte_array();
	result["stats"] = eroded["stats"];
	return result;
}

} // namespace pg
