// Entrée Godot de PGFluvialErosion.erode() et erode_geo()
// (addons/planet_generator/runtime/gpu/fluvial_erosion.gd) : lecture de la
// configuration et statistiques. Le calcul, identique octet pour octet au
// GDScript, est dans fluvial_core.cpp.
#include "hydrology.h"

#include "fluvial_core.h"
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

int64_t now_usec() {
	return std::chrono::duration_cast<std::chrono::microseconds>(
			std::chrono::steady_clock::now().time_since_epoch())
			.count();
}

double config_float(const Dictionary &config, const char *key, double fallback) {
	return config.has(key) ? double(config[key]) : fallback;
}

int64_t config_int(const Dictionary &config, const char *key, int64_t fallback) {
	return config.has(key) ? int64_t(config[key]) : fallback;
}

// Érode `heights` dans `result` (pixel_count cases) et remplit les statistiques.
// Faux si les tailles ne correspondent pas.
bool erode_into(const float *heights, const float *bedrock, int64_t width, int64_t height, float *result,
		const PackedFloat64Array &row_dx_array, const PackedFloat64Array &row_dy_array, const Dictionary &config,
		Dictionary &stats) {
	const int64_t started_usec = now_usec();
	const int64_t pixel_count = width * height;
	if (width < 3 || height < 5 || row_dx_array.size() != height || row_dy_array.size() != height) {
		UtilityFunctions::push_error("[Erosion] Invalid input sizes");
		return false;
	}
	FluvialParams params;
	params.width = width;
	params.height = height;
	params.row_dx_m = row_dx_array.ptr();
	params.row_dy_m = row_dy_array.ptr();
	params.sea_level = float(config_float(config, "sea_level", 0.0));
	params.cell_area = maxf(config_float(config, "cell_area_m2", 1000000.0), 1.0);
	params.erodibility = maxf(config_float(config, "erodibility", 0.0), 0.0);
	params.area_exponent = config_float(config, "area_exponent", 0.45);
	params.duration = maxf(config_float(config, "duration_yr", 0.0), 0.0);
	params.steps = maxi(config_int(config, "time_steps", 0), 0);
	params.kappa = maxf(config_float(config, "hillslope_diffusivity", 0.0), 0.0);
	params.contrast = clampf(config_float(config, "bedrock_contrast", 0.0), 0.0, 0.95);
	params.polar_rows = clampi(config_int(config, "polar_rows", 2), 1, maxi(height / 4, 1));
	// Nombre de fils, pour les tests ; le résultat n'en dépend pas.
	params.threads = int(clampi(config_int(config, "threads", 0), 0, 64));
	PackedFloat32Array uplift_array;
	if (config.has("uplift_m_per_yr") && config["uplift_m_per_yr"].get_type() == Variant::PACKED_FLOAT32_ARRAY) {
		uplift_array = config["uplift_m_per_yr"];
	}
	const bool growth = uplift_array.size() != pixel_count;
	params.uplift = growth ? nullptr : uplift_array.ptr();

	const float sea32 = params.sea_level;
	int64_t land_cells = 0;
	double land_sum_before = 0.0;
	for (int64_t index = 0; index < pixel_count; index++) {
		if (!(heights[index] < sea32)) {
			land_cells++;
			land_sum_before += heights[index];
		}
	}
	const bool active = params.steps > 0 && params.duration > 0.0 &&
			(params.erodibility > 0.0 || params.kappa > 0.0) && land_cells > 0;
	stats["erosion_active"] = active;
	stats["erosion_mode"] = growth ? "growth_from_relief" : "uplift_map";
	stats["time_steps"] = active ? params.steps : int64_t(0);
	stats["land_cells"] = land_cells;
	stats["flood_pops"] = int64_t(0);
	stats["diffusion_enabled"] = params.kappa > 0.0;
	if (!active) {
		std::copy(heights, heights + pixel_count, result);
		const double mean_before = land_sum_before / double(maxi(land_cells, 1));
		stats["mean_land_height_before_m"] = mean_before;
		stats["mean_land_height_after_m"] = mean_before;
		stats["max_incision_m"] = 0.0;
		stats["mean_incision_m"] = 0.0;
		stats["total_ms"] = double(now_usec() - started_usec) / 1000.0;
		return true;
	}

	const int64_t flood_pops = fluvial_core(params, heights, bedrock, result);

	double land_sum_after = 0.0;
	double incision_sum = 0.0;
	double max_incision = 0.0;
	for (int64_t index = 0; index < pixel_count; index++) {
		if (heights[index] < sea32) {
			continue;
		}
		land_sum_after += result[index];
		const double incision = double(heights[index]) - double(result[index]);
		incision_sum += incision;
		max_incision = maxf(max_incision, incision);
	}
	stats["flood_pops"] = flood_pops;
	stats["mean_land_height_before_m"] = land_sum_before / double(land_cells);
	stats["mean_land_height_after_m"] = land_sum_after / double(land_cells);
	stats["max_incision_m"] = max_incision;
	stats["mean_incision_m"] = incision_sum / double(land_cells);
	stats["total_ms"] = double(now_usec() - started_usec) / 1000.0;
	return true;
}

} // namespace

Dictionary fluvial_erode(const PackedFloat32Array &heights, const PackedFloat32Array &bedrock, int64_t width,
		int64_t height, const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m,
		const Dictionary &config) {
	const int64_t pixel_count = width * height;
	if (heights.size() != pixel_count || bedrock.size() != pixel_count) {
		UtilityFunctions::push_error("[Erosion] Invalid input sizes");
		return Dictionary();
	}
	PackedFloat32Array eroded;
	eroded.resize(pixel_count);
	Dictionary stats;
	if (!erode_into(heights.ptr(), bedrock.ptr(), width, height, eroded.ptrw(), row_dx_m, row_dy_m, config, stats)) {
		return Dictionary();
	}
	Dictionary result;
	result["heights"] = eroded;
	result["stats"] = stats;
	return result;
}

// PGFluvialErosion.erode_geo() : lit R (altitude) et G (dureté) d'une texture
// geo RGBA32F, érode, et renvoie la texture avec R remplacé.
Dictionary fluvial_erode_geo(const PackedByteArray &geo_data, int64_t width, int64_t height,
		const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m, const Dictionary &config) {
	const int64_t pixel_count = width * height;
	if (width <= 0 || height <= 0 || geo_data.size() != pixel_count * 16) {
		UtilityFunctions::push_error("[Erosion] Invalid geo texture size");
		return Dictionary();
	}
	const uint8_t *source = geo_data.ptr();
	std::vector<float> heights(pixel_count);
	std::vector<float> bedrock(pixel_count);
	std::vector<float> eroded(pixel_count);
	for (int64_t index = 0; index < pixel_count; index++) {
		std::memcpy(&heights[index], source + index * 16, sizeof(float));
		std::memcpy(&bedrock[index], source + index * 16 + 4, sizeof(float));
	}
	Dictionary stats;
	if (!erode_into(heights.data(), bedrock.data(), width, height, eroded.data(), row_dx_m, row_dy_m, config, stats)) {
		return Dictionary();
	}
	PackedByteArray result_geo = geo_data;
	uint8_t *target = result_geo.ptrw();
	for (int64_t index = 0; index < pixel_count; index++) {
		std::memcpy(target + index * 16, &eroded[index], sizeof(float));
	}
	Dictionary result;
	result["geo_data"] = result_geo;
	result["stats"] = stats;
	return result;
}

} // namespace pg
