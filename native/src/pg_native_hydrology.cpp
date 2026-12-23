#include "pg_native_hydrology.h"

#include "hydrology.h"

#include <godot_cpp/core/class_db.hpp>

namespace godot {

void PGNativeHydrology::_bind_methods() {
	ClassDB::bind_method(D_METHOD("get_version"), &PGNativeHydrology::get_version);
	ClassDB::bind_method(D_METHOD("solve_surface_and_water", "geo_data", "climate_data", "initial_water_mask",
								 "width", "height", "sea_level", "min_lake_depth_m", "min_lake_cells",
								 "saltwater_min_cells", "atmosphere_type", "polar_rows", "closed_lakes"),
			&PGNativeHydrology::solve_surface_and_water);
	ClassDB::bind_method(D_METHOD("condition_relief", "geo_data", "source_geo", "width", "height", "sea_level",
								 "min_depth_m", "min_cells", "polar_rows", "delivery"),
			&PGNativeHydrology::condition_relief);
	ClassDB::bind_method(D_METHOD("find_closed_lakes", "geo_data", "climate_data", "ocean_mask", "width",
								 "height", "min_depth_m", "min_cells", "polar_rows"),
			&PGNativeHydrology::find_closed_lakes);
	ClassDB::bind_method(D_METHOD("accumulate_flow_ordered", "routing_parent", "water_mask", "local_flux_data",
								 "width", "height", "flow_direction", "seam_links", "routing_order", "polar_rows"),
			&PGNativeHydrology::accumulate_flow_ordered);
	ClassDB::bind_method(D_METHOD("erode", "heights", "bedrock", "width", "height", "row_dx_m", "row_dy_m",
								 "config"),
			&PGNativeHydrology::erode);
	ClassDB::bind_method(D_METHOD("erode_geo", "geo_data", "width", "height", "row_dx_m", "row_dy_m", "config"),
			&PGNativeHydrology::erode_geo);
}

String PGNativeHydrology::get_version() const {
	return "2";
}

Dictionary PGNativeHydrology::solve_surface_and_water(const PackedByteArray &geo_data,
		const PackedByteArray &climate_data, const PackedByteArray &initial_water_mask, int64_t width,
		int64_t height, double sea_level, double min_lake_depth_m, int64_t min_lake_cells,
		int64_t saltwater_min_cells, int64_t atmosphere_type, int64_t polar_rows,
		const PackedByteArray &closed_lakes) {
	return pg::hydrology_solve_surface_and_water(geo_data, climate_data, initial_water_mask, width, height,
			sea_level, min_lake_depth_m, min_lake_cells, saltwater_min_cells, atmosphere_type, polar_rows,
			closed_lakes);
}

Dictionary PGNativeHydrology::condition_relief(const PackedByteArray &geo_data, const PackedByteArray &source_geo,
		int64_t width, int64_t height, double sea_level, double min_depth_m, int64_t min_cells, int64_t polar_rows,
		double delivery) {
	return pg::drainage_condition_relief(
			geo_data, source_geo, width, height, sea_level, min_depth_m, min_cells, polar_rows, delivery);
}

Dictionary PGNativeHydrology::find_closed_lakes(const PackedByteArray &geo_data,
		const PackedByteArray &climate_data, const PackedByteArray &ocean_mask, int64_t width, int64_t height,
		double min_depth_m, int64_t min_cells, int64_t polar_rows) {
	return pg::drainage_find_closed_lakes(
			geo_data, climate_data, ocean_mask, width, height, min_depth_m, min_cells, polar_rows);
}

Dictionary PGNativeHydrology::accumulate_flow_ordered(const PackedInt32Array &routing_parent,
		const PackedByteArray &water_mask, const PackedByteArray &local_flux_data, int64_t width, int64_t height,
		const PackedByteArray &flow_direction, int64_t seam_links, const PackedInt32Array &routing_order,
		int64_t polar_rows) {
	return pg::hydrology_accumulate_flow_ordered(routing_parent, water_mask, local_flux_data, width, height,
			flow_direction, seam_links, routing_order, polar_rows);
}

Dictionary PGNativeHydrology::erode(const PackedFloat32Array &heights, const PackedFloat32Array &bedrock,
		int64_t width, int64_t height, const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m,
		const Dictionary &config) {
	return pg::fluvial_erode(heights, bedrock, width, height, row_dx_m, row_dy_m, config);
}

Dictionary PGNativeHydrology::erode_geo(const PackedByteArray &geo_data, int64_t width, int64_t height,
		const PackedFloat64Array &row_dx_m, const PackedFloat64Array &row_dy_m, const Dictionary &config) {
	return pg::fluvial_erode_geo(geo_data, width, height, row_dx_m, row_dy_m, config);
}

} // namespace godot
