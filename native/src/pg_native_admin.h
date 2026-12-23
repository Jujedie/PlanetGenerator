// Classe exposée à GDScript : PGNativeAdmin.
// Chaque méthode est l'équivalent natif d'une fonction de
// department_normalizer.gd, hierarchy_builder.gd ou planet_integrity_checker.gd et renvoie exactement les
// mêmes données. Le GDScript l'appelle via PGNative.admin() quand
// l'extension est chargée, sinon il exécute son propre code.
#pragma once

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

namespace godot {

class PGNativeAdmin : public RefCounted {
	GDCLASS(PGNativeAdmin, RefCounted)

protected:
	static void _bind_methods();

public:
	String get_version() const;

	Dictionary build_surface_mask(const PackedByteArray &water_data, int64_t w, int64_t h, bool select_water);
	Dictionary normalize(const PackedByteArray &region_data, const PackedByteArray &land_mask,
			int64_t w, int64_t h, double target_cells, double minimum_ratio, double maximum_ratio,
			bool discard_isolated_undersized, bool enforce_global_minimum, bool assume_complete_gpu_map);

	Array hierarchy_scan(const PackedByteArray &data, int64_t w, int64_t h, const Dictionary &merge);
	Array build_land_hierarchy(const Array &info, int64_t w, int64_t h, const Dictionary &config);
	Array build_sea_hierarchy(const Array &info, const Array &eligible, int64_t w, int64_t h,
			const Dictionary &config);
	Array eligible_sea_units_from_contacts(const Array &sea_units, const Dictionary &sea_adjacency,
			const Dictionary &contacts, const Dictionary &saltwater_units, const Array &land_hierarchy);
	Array eligible_sea_units(const Array &sea_units, const Dictionary &sea_adjacency,
			const PackedByteArray &sea_data, const PackedByteArray &land_data, int64_t w, int64_t h,
			const Dictionary &sea_merge, const Dictionary &land_merge, const Array &land_hierarchy,
			const PackedByteArray &water_mask_data);

	Dictionary scan_department_topology(const PackedByteArray &ids, const PackedByteArray &water, int64_t w,
			int64_t h, bool maritime, const PackedInt32Array &start_rows, int64_t min_cells);
};

} // namespace godot
