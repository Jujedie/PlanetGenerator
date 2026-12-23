// Classe exposée à GDScript : PGNativeHydrology.
// Équivalents natifs de PGHydrologySolver (Priority-Flood, lacs, composantes
// d'eau, accumulation de flux) et de PGFluvialErosion (FastScape). Chaque
// méthode renvoie exactement les mêmes données que le GDScript, durées *_ms
// mises à part. Le GDScript l'appelle via PGNative.hydrology().
#pragma once

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_float64_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

namespace godot {

class PGNativeHydrology : public RefCounted {
	GDCLASS(PGNativeHydrology, RefCounted)

protected:
	static void _bind_methods();

public:
	String get_version() const;

	Dictionary solve_surface_and_water(const PackedByteArray &geo_data, const PackedByteArray &climate_data,
			const PackedByteArray &initial_water_mask, int64_t width, int64_t height, double sea_level,
			double min_lake_depth_m, int64_t min_lake_cells, int64_t saltwater_min_cells, int64_t atmosphere_type,
			int64_t polar_rows, const PackedByteArray &closed_lakes);
	Dictionary condition_relief(const PackedByteArray &geo_data, const PackedByteArray &source_geo, int64_t width,
			int64_t height, double sea_level, double min_depth_m, int64_t min_cells, int64_t polar_rows,
			double delivery);
	Dictionary find_closed_lakes(const PackedByteArray &geo_data, const PackedByteArray &climate_data,
			const PackedByteArray &ocean_mask, int64_t width, int64_t height, double min_depth_m,
			int64_t min_cells, int64_t polar_rows);
	Dictionary accumulate_flow_ordered(const PackedInt32Array &routing_parent, const PackedByteArray &water_mask,
			const PackedByteArray &local_flux_data, int64_t width, int64_t height,
			const PackedByteArray &flow_direction, int64_t seam_links, const PackedInt32Array &routing_order,
			int64_t polar_rows);
	Dictionary erode(const PackedFloat32Array &heights, const PackedFloat32Array &bedrock, int64_t width,
			int64_t height, const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m,
			const Dictionary &config);
	Dictionary erode_geo(const PackedByteArray &geo_data, int64_t width, int64_t height,
			const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m, const Dictionary &config);
};

} // namespace godot
