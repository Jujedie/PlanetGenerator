#include "pg_native_admin.h"

#include "department_normalizer.h"
#include "hierarchy_builder.h"
#include "integrity_checker.h"

#include <godot_cpp/core/class_db.hpp>

namespace godot {

void PGNativeAdmin::_bind_methods() {
	ClassDB::bind_method(D_METHOD("get_version"), &PGNativeAdmin::get_version);
	ClassDB::bind_method(D_METHOD("build_surface_mask", "water_data", "w", "h", "select_water"),
			&PGNativeAdmin::build_surface_mask);
	ClassDB::bind_method(D_METHOD("normalize", "region_data", "land_mask", "w", "h", "target_cells",
								 "minimum_ratio", "maximum_ratio", "discard_isolated_undersized",
								 "enforce_global_minimum", "assume_complete_gpu_map"),
			&PGNativeAdmin::normalize);
	ClassDB::bind_method(D_METHOD("hierarchy_scan", "data", "w", "h", "merge"), &PGNativeAdmin::hierarchy_scan);
	ClassDB::bind_method(D_METHOD("build_land_hierarchy", "info", "w", "h", "config"),
			&PGNativeAdmin::build_land_hierarchy);
	ClassDB::bind_method(D_METHOD("build_sea_hierarchy", "info", "eligible", "w", "h", "config"),
			&PGNativeAdmin::build_sea_hierarchy);
	ClassDB::bind_method(D_METHOD("eligible_sea_units_from_contacts", "sea_units", "sea_adjacency", "contacts",
								 "saltwater_units", "land_hierarchy"),
			&PGNativeAdmin::eligible_sea_units_from_contacts);
	ClassDB::bind_method(D_METHOD("eligible_sea_units", "sea_units", "sea_adjacency", "sea_data", "land_data", "w",
								 "h", "sea_merge", "land_merge", "land_hierarchy", "water_mask_data"),
			&PGNativeAdmin::eligible_sea_units);
	ClassDB::bind_method(D_METHOD("scan_department_topology", "ids", "water", "w", "h", "maritime", "start_rows",
								 "min_cells"),
			&PGNativeAdmin::scan_department_topology);
}

String PGNativeAdmin::get_version() const {
	return "1";
}

Dictionary PGNativeAdmin::build_surface_mask(const PackedByteArray &water_data, int64_t w, int64_t h, bool select_water) {
	return pg::build_surface_mask(water_data, w, h, select_water);
}

Dictionary PGNativeAdmin::normalize(const PackedByteArray &region_data, const PackedByteArray &land_mask,
		int64_t w, int64_t h, double target_cells, double minimum_ratio, double maximum_ratio,
		bool discard_isolated_undersized, bool enforce_global_minimum, bool assume_complete_gpu_map) {
	return pg::normalize_departments(region_data, land_mask, w, h, target_cells, minimum_ratio, maximum_ratio,
			discard_isolated_undersized, enforce_global_minimum, assume_complete_gpu_map);
}

Array PGNativeAdmin::hierarchy_scan(const PackedByteArray &data, int64_t w, int64_t h, const Dictionary &merge) {
	return pg::hierarchy_scan(data, w, h, merge);
}

Array PGNativeAdmin::build_land_hierarchy(const Array &info, int64_t w, int64_t h, const Dictionary &config) {
	return pg::hierarchy_build_land(info, w, h, config);
}

Array PGNativeAdmin::build_sea_hierarchy(const Array &info, const Array &eligible, int64_t w, int64_t h,
		const Dictionary &config) {
	return pg::hierarchy_build_sea(info, eligible, w, h, config);
}

Array PGNativeAdmin::eligible_sea_units_from_contacts(const Array &sea_units, const Dictionary &sea_adjacency,
		const Dictionary &contacts, const Dictionary &saltwater_units, const Array &land_hierarchy) {
	return pg::hierarchy_eligible_sea_units_from_contacts(sea_units, sea_adjacency, contacts, saltwater_units,
			land_hierarchy);
}

Array PGNativeAdmin::eligible_sea_units(const Array &sea_units, const Dictionary &sea_adjacency,
		const PackedByteArray &sea_data, const PackedByteArray &land_data, int64_t w, int64_t h,
		const Dictionary &sea_merge, const Dictionary &land_merge, const Array &land_hierarchy,
		const PackedByteArray &water_mask_data) {
	return pg::hierarchy_eligible_sea_units(sea_units, sea_adjacency, sea_data, land_data, w, h, sea_merge,
			land_merge, land_hierarchy, water_mask_data);
}

Dictionary PGNativeAdmin::scan_department_topology(const PackedByteArray &ids, const PackedByteArray &water,
		int64_t w, int64_t h, bool maritime, const PackedInt32Array &start_rows, int64_t min_cells) {
	return pg::scan_department_topology(ids, water, w, h, maritime, start_rows, min_cells);
}

} // namespace godot
