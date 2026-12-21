// Portage natif de PGDepartmentNormalizer (department_normalizer.gd).
#pragma once

#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>

namespace pg {

godot::Dictionary build_surface_mask(const godot::PackedByteArray &water_data,
		int64_t w, int64_t h, bool select_water);

godot::Dictionary normalize_departments(const godot::PackedByteArray &region_data,
		const godot::PackedByteArray &land_mask, int64_t w, int64_t h,
		double target_cells, double minimum_ratio, double maximum_ratio,
		bool discard_isolated_undersized, bool enforce_global_minimum,
		bool assume_complete_gpu_map);

} // namespace pg
