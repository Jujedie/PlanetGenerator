// Portage natif de la partie calcul de PGHierarchyBuilder (hierarchy_builder.gd).
#pragma once

#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>

namespace pg {

// _scan() : retourne [ids, coords, adjacency, weights].
godot::Array hierarchy_scan(const godot::PackedByteArray &data, int64_t w, int64_t h,
		const godot::Dictionary &merge);

// build_land_from_graph() une fois les paramètres résolus en GDScript.
godot::Array hierarchy_build_land(const godot::Array &info, int64_t w, int64_t h,
		const godot::Dictionary &config);

// _build_sea_from_info_and_eligible() une fois les cibles résolues en GDScript.
godot::Array hierarchy_build_sea(const godot::Array &info, const godot::Array &eligible,
		int64_t w, int64_t h, const godot::Dictionary &config);

// _eligible_sea_units_from_contacts().
godot::Array hierarchy_eligible_sea_units_from_contacts(const godot::Array &sea_units,
		const godot::Dictionary &sea_adjacency, const godot::Dictionary &contacts,
		const godot::Dictionary &saltwater_units, const godot::Array &land_hierarchy);

// _eligible_sea_units() (chemin raster historique).
godot::Array hierarchy_eligible_sea_units(const godot::Array &sea_units,
		const godot::Dictionary &sea_adjacency, const godot::PackedByteArray &sea_data,
		const godot::PackedByteArray &land_data, int64_t w, int64_t h,
		const godot::Dictionary &sea_merge, const godot::Dictionary &land_merge,
		const godot::Array &land_hierarchy, const godot::PackedByteArray &water_mask_data);

} // namespace pg
