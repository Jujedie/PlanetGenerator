// Portage natif de PGHydrologySolver (runtime/gpu/hydrology_solver.gd) :
// Priority-Flood, lacs, composantes d'eau et accumulation de flux, plus
// l'érosion fluviale FastScape de PGFluvialErosion (runtime/gpu/fluvial_erosion.gd).
#pragma once

#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_float64_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

namespace pg {

godot::Dictionary hydrology_solve_surface_and_water(const godot::PackedByteArray &geo_data,
		const godot::PackedByteArray &climate_data, const godot::PackedByteArray &initial_water_mask,
		int64_t width, int64_t height, double sea_level, double min_lake_depth_m, int64_t min_lake_cells,
		int64_t saltwater_min_cells, int64_t atmosphere_type, int64_t polar_rows,
		const godot::PackedByteArray &closed_lakes);

godot::Dictionary hydrology_accumulate_flow_ordered(const godot::PackedInt32Array &routing_parent,
		const godot::PackedByteArray &water_mask, const godot::PackedByteArray &local_flux_data,
		int64_t width, int64_t height, const godot::PackedByteArray &flow_direction,
		int64_t precomputed_seam_links, const godot::PackedInt32Array &routing_order, int64_t polar_rows);

// Bassins fermés (runtime/gpu/drainage_basins.gd).
godot::Dictionary drainage_condition_relief(const godot::PackedByteArray &geo_data,
		const godot::PackedByteArray &source_geo, int64_t width, int64_t height, double sea_level,
		double min_depth_m, int64_t min_cells, int64_t polar_rows, double delivery);

godot::Dictionary drainage_find_closed_lakes(const godot::PackedByteArray &geo_data,
		const godot::PackedByteArray &climate_data, const godot::PackedByteArray &ocean_mask, int64_t width,
		int64_t height, double min_depth_m, int64_t min_cells, int64_t polar_rows);

godot::Dictionary fluvial_erode(const godot::PackedFloat32Array &heights,
		const godot::PackedFloat32Array &bedrock, int64_t width, int64_t height,
		const godot::PackedFloat64Array &row_dx_m, const godot::PackedFloat64Array &row_dy_m,
		const godot::Dictionary &config);

godot::Dictionary fluvial_erode_geo(const godot::PackedByteArray &geo_data, int64_t width, int64_t height,
		const godot::PackedFloat64Array &row_dx_m, const godot::PackedFloat64Array &row_dy_m,
		const godot::Dictionary &config);

} // namespace pg
