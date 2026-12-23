// Portage natif du parcours des départements de PGPlanetIntegrityChecker
// (planet_integrity_checker.gd).
#pragma once

#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

namespace pg {

// `start_rows` vide : carte entière. Sinon seuls les départements touchés par
// ces lignes sont parcourus, puis les voisins des départements plus petits que
// `min_cells`. Renvoie un dictionnaire vide si les tailles sont incohérentes.
godot::Dictionary scan_department_topology(const godot::PackedByteArray &ids,
		const godot::PackedByteArray &water, int64_t w, int64_t h, bool maritime,
		const godot::PackedInt32Array &start_rows, int64_t min_cells);

} // namespace pg
