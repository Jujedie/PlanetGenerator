// Portage natif, octet pour octet, de PGDrainageBasins
// (addons/planet_generator/runtime/gpu/drainage_basins.gd). Voir ce fichier
// pour le modèle : décomposition du relief en bassins emboîtés, comblement des
// petits creux et bilan d'eau des lacs. Altitudes en float32, calculs
// intermédiaires en double, dans l'ordre exact du GDScript.
#include "hydrology.h"

#include "pg_common.h"

#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <cstring>
#include <vector>

using namespace godot;

namespace pg {

namespace {

constexpr double FILL_GRADIENT_M = 0.01;
constexpr double PET_25C_MM = 1400.0;
constexpr double FU_OMEGA = 2.6;
constexpr double OPEN_WATER_EXTRA_MM = 300.0;

constexpr uint8_t WAITING = 1;
constexpr uint8_t QUEUED = 2;
constexpr uint8_t DONE = 3;

enum BasinState { FULL, TERMINAL, SPILLS_INSIDE };

inline float texel(const uint8_t *bytes, int64_t index, int64_t channel) {
	float value;
	std::memcpy(&value, bytes + index * 16 + channel * 4, sizeof(float));
	return value;
}

struct Basin {
	std::vector<int32_t> cells;
	double spill = 0.0;
	int32_t pit = -1;
	int32_t exit_target = -1;
	std::vector<int32_t> program;
	std::vector<int32_t> subs;
	std::vector<int64_t> sorted_main;
	double supply = 0.0;
	BasinState state = FULL;
	bool base_full = false;
	int64_t lake_cells = 0;
};

class DrainageBasins {
public:
	std::vector<float> heights;
	std::vector<Basin> basins;
	bool raising = false;
	int64_t silted_basins = 0;
	std::vector<double> sediment;

	DrainageBasins(const uint8_t *geo, int64_t width, int64_t height, double min_depth_m, int64_t min_cells) :
			heights(width * height), w_(width), h_(height), min_depth_(maxf(min_depth_m, FILL_GRADIENT_M)),
			min_cells_(maxi(min_cells, 1)), level_(width * height), parent_(width * height, -1),
			state_(width * height, 0), owner_(width * height, -1) {
		for (int64_t index = 0; index < width * height; index++) {
			heights[index] = texel(geo, index, 0);
		}
	}

	// Étendues d'exutoires 8-connexes trop petites, relevées au-dessus de la mer.
	// Repérées par segments de ligne réunis, sans parcourir l'océan case à case.
	int64_t raise_small_pockets(std::vector<uint8_t> &outlets, double sea) {
		struct Segment {
			int32_t from;
			int32_t to; // Exclu.
			int32_t root;
			int64_t cells;
		};
		std::vector<Segment> segments;
		const auto find = [&](int32_t id) {
			while (segments[id].root != id) {
				segments[id].root = segments[segments[id].root].root;
				id = segments[id].root;
			}
			return id;
		};
		const auto join = [&](int32_t a, int32_t b) {
			a = find(a);
			b = find(b);
			if (a != b) {
				segments[b].root = a;
				segments[a].cells += segments[b].cells;
			}
		};
		int32_t above_from = 0;
		int32_t above_to = 0;
		for (int32_t row = 0; row < int32_t(w_ * h_); row += int32_t(w_)) {
			const int32_t row_end = row + int32_t(w_);
			const int32_t row_from = int32_t(segments.size());
			for (int32_t cell = row; cell < row_end; cell++) {
				if (outlets[cell] == 0) {
					continue;
				}
				const int32_t from = cell;
				while (cell < row_end && outlets[cell] != 0) {
					cell++;
				}
				const int32_t id = int32_t(segments.size());
				segments.push_back({ from, cell, id, cell - from });
			}
			const int32_t row_to = int32_t(segments.size());
			int32_t above = above_from;
			for (int32_t id = row_from; id < row_to; id++) {
				// Voisins de la ligne du dessus, diagonales comprises.
				const int32_t from = segments[id].from - int32_t(w_) - 1;
				const int32_t to = segments[id].to - int32_t(w_) + 1;
				while (above < above_to && segments[above].to <= from) {
					above++;
				}
				for (int32_t other = above; other < above_to && segments[other].from < to; other++) {
					join(other, id);
				}
			}
			if (row_from < row_to) {
				// Raccord est-ouest, sur la même ligne et en diagonale.
				const bool west = segments[row_from].from == row;
				const bool east = segments[row_to - 1].to == row_end;
				if (west && east) {
					join(row_from, row_to - 1);
				}
				if (above_from < above_to) {
					if (west && segments[above_to - 1].to == row) {
						join(above_to - 1, row_from);
					}
					if (east && segments[above_from].from == row - int32_t(w_)) {
						join(above_from, row_to - 1);
					}
				}
			}
			above_from = row_from;
			above_to = row_to;
		}
		int64_t raised = 0;
		for (int32_t id = 0; id < int32_t(segments.size()); id++) {
			if (segments[find(id)].cells >= min_cells_) {
				continue;
			}
			for (int32_t cell = segments[id].from; cell < segments[id].to; cell++) {
				outlets[cell] = 0;
				heights[cell] = float(sea + 1.0 / (1.0 + (sea - double(heights[cell]))));
				raised++;
			}
		}
		return raised;
	}

	std::vector<int32_t> flood_map(const uint8_t *outlets, int64_t polar_rows) {
		const int64_t count = w_ * h_;
		for (int64_t y = 0; y < h_; y++) {
			const bool polar = y < polar_rows || y >= h_ - polar_rows;
			for (int64_t index = y * w_; index < (y + 1) * w_; index++) {
				state_[index] = polar || outlets[index] != 0 ? DONE : WAITING;
			}
		}
		std::copy(heights.begin(), heights.end(), level_.begin());
		std::vector<int64_t> keys;
		keys.reserve(count);
		int64_t pending = 0;
		// Colonnes qui ont une case en attente sur la ligne ou ses deux voisines.
		std::vector<uint8_t> waiting(w_);
		std::vector<int32_t> frontier;
		for (int64_t y = 0; y < h_; y++) {
			const uint8_t *here = state_.data() + y * w_;
			const uint8_t *above = y > 0 ? here - w_ : here;
			const uint8_t *below = y + 1 < h_ ? here + w_ : here;
			uint8_t *column = waiting.data();
			for (int64_t x = 0; x < w_; x++) {
				column[x] = uint8_t((here[x] == WAITING) | (above[x] == WAITING) | (below[x] == WAITING));
			}
			for (int64_t x = 0; x < w_; x++) {
				const int64_t index = y * w_ + x;
				if (here[x] == DONE) {
					const int64_t left = x > 0 ? x - 1 : w_ - 1;
					const int64_t right = x + 1 < w_ ? x + 1 : 0;
					if ((column[left] | column[x] | column[right]) == 0) {
						continue;
					}
					frontier.push_back(int32_t(index));
					pending++;
				}
				keys.push_back(priority_key(heights[index], index));
			}
		}
		// Après la passe : elle ne doit voir que les états de départ.
		for (int32_t cell : frontier) {
			state_[cell] = QUEUED;
		}
		return flood(keys, pending);
	}

	void load_climate(const uint8_t *climate, const uint8_t *ocean_mask) {
		const int64_t count = w_ * h_;
		balance_.assign(count, 0.0);
		demand_.assign(count, 0.0);
		for (int64_t index = 0; index < count; index++) {
			if (ocean_mask[index] != 0) {
				continue;
			}
			const double temperature = texel(climate, index, 0);
			const double humidity = clampf(texel(climate, index, 1), 0.0, 0.999);
			const double rain = 1000.0 * humidity / (1.0 - humidity);
			const double pet = PET_25C_MM * pg_pow(clampf((temperature + 5.0) / 30.0, 0.0, 1.4), 1.5);
			double evaporated = 0.0;
			if (rain > 0.0) {
				const double phi = pet / rain;
				evaporated = rain *
						clampf(1.0 + phi - pg_pow(1.0 + pg_pow(phi, FU_OMEGA), 1.0 / FU_OMEGA), 0.0, 1.0);
			}
			balance_[index] = rain - evaporated;
			const double open_water = pet + OPEN_WATER_EXTRA_MM * clampf((temperature + 15.0) / 20.0, 0.0, 1.0);
			demand_[index] = maxf(open_water - evaporated, 0.0);
		}
	}

	void accumulate(const std::vector<int32_t> &program) {
		for (int64_t offset = int64_t(program.size()) - 1; offset >= 0; offset--) {
			const int32_t entry = program[offset];
			if (entry >= 0) {
				const int32_t target = parent_[entry];
				if (target >= 0) {
					balance_[target] += balance_[entry];
				}
				continue;
			}
			Basin &basin = basins[-entry - 1];
			accumulate(basin.program);
			basin.supply = balance_[basin.pit];
			for (int32_t cell : basin.program) {
				if (cell >= 0) {
					basin.sorted_main.push_back(priority_key(heights[cell], cell));
				}
			}
			std::sort(basin.sorted_main.begin(), basin.sorted_main.end());
			const double overflow = settle(basin, 0.0);
			basin.base_full = overflow >= 0.0;
			if (basin.base_full) {
				balance_[basin.exit_target] += overflow;
			}
		}
	}

	void collect(int32_t id, uint8_t *lakes) const {
		const Basin &basin = basins[id];
		if (basin.state == FULL) {
			return;
		}
		if (basin.state == TERMINAL) {
			for (int64_t i = 0; i < basin.lake_cells; i++) {
				lakes[basin.sorted_main[i] & 0xFFFFFFFFLL] = 1;
			}
		}
		for (int32_t sub : basin.subs) {
			collect(sub, lakes);
		}
	}

private:
	int64_t w_;
	int64_t h_;
	double min_depth_;
	int64_t min_cells_;
	std::vector<float> level_;
	std::vector<int32_t> parent_;
	std::vector<uint8_t> state_;
	// Bassin en cours de découverte par cellule, -1 hors des bassins ; sert
	// aussi de marque « membre de la dépression » (-2) dans split_run().
	std::vector<int32_t> owner_;
	std::vector<double> balance_;
	std::vector<double> demand_;

	inline void neighbors(int32_t cell, int32_t *out) const {
		// Divisions sur 32 bits, nettement moins chères que sur 64.
		const int32_t width = int32_t(w_);
		const int32_t x = cell % width;
		const int32_t row = cell - x;
		const int32_t up = row >= width ? row - width : row;
		const int32_t down = row + width < int32_t(w_ * h_) ? row + width : row;
		const int32_t left = x > 0 ? x - 1 : width - 1;
		const int32_t right = x + 1 < width ? x + 1 : 0;
		out[0] = up + left;
		out[1] = up + x;
		out[2] = up + right;
		out[3] = row + left;
		out[4] = row + right;
		out[5] = down + left;
		out[6] = down + x;
		out[7] = down + right;
	}

	void flood_basin(int32_t id) {
		// flood() agrandit `basins` : aucune référence n'est gardée pendant l'appel.
		std::vector<int64_t> keys;
		keys.reserve(basins[id].cells.size());
		for (int32_t cell : basins[id].cells) {
			state_[cell] = WAITING;
			level_[cell] = heights[cell];
			keys.push_back(priority_key(heights[cell], cell));
		}
		const int32_t pit = int32_t(*std::min_element(keys.begin(), keys.end()) & 0xFFFFFFFFLL);
		basins[id].pit = pit;
		state_[pit] = QUEUED;
		parent_[pit] = -1;
		std::vector<int32_t> program = flood(keys, 1);
		program.insert(program.begin(), pit);
		for (int32_t entry : program) {
			if (entry < 0) {
				basins[id].subs.push_back(-entry - 1);
			}
		}
		basins[id].program = std::move(program);
	}

	// Tirage reproductible par cellule : une plaine comblée dans l'ordre de
	// découverte donnait des rivières parallèles, droites le long de la grille.
	static uint32_t scatter(int32_t cell) {
		return (uint32_t(cell) * 2654435761u) >> 16;
	}

	std::vector<int32_t> flood(std::vector<int64_t> &keys, int64_t pending) {
		sort_priority_keys(keys);
		size_t cursor = 0;
		std::vector<int32_t> order;
		order.reserve(keys.size());
		std::vector<int32_t> run;
		size_t run_head = 0;
		std::vector<int32_t> found;
		while (pending > 0 || run_head < run.size()) {
			int32_t cell;
			if (run_head < run.size()) {
				if (raising) {
					const size_t pick = run_head + size_t(scatter(run[run_head])) % (run.size() - run_head);
					std::swap(run[run_head], run[pick]);
				}
				cell = run[run_head++];
			} else {
				if (int64_t(run.size()) >= min_cells_) {
					split_run(run, found);
				}
				run.clear();
				run_head = 0;
				cell = int32_t(keys[cursor++] & 0xFFFFFFFFLL);
				if (state_[cell] != QUEUED) {
					continue;
				}
				state_[cell] = DONE;
				pending--;
			}
			const float current_level = level_[cell];
			int32_t around[8];
			neighbors(cell, around);
			for (int32_t other : around) {
				if (state_[other] != WAITING) {
					continue;
				}
				parent_[other] = cell;
				order.push_back(other);
				if (heights[other] <= current_level) {
					state_[other] = DONE;
					level_[other] = current_level;
					run.push_back(other);
				} else {
					state_[other] = QUEUED;
					pending++;
				}
			}
		}
		if (int64_t(run.size()) >= min_cells_) {
			split_run(run, found);
		}

		if (raising) {
			drop_silted_basins(order, found);
		}

		for (int32_t id : found) {
			for (int32_t cell : basins[id].cells) {
				owner_[cell] = id;
			}
		}
		std::vector<int32_t> program;
		program.reserve(order.size());
		for (int32_t cell : order) {
			const int32_t id = owner_[cell];
			if (id >= 0) {
				if (basins[id].exit_target < 0) {
					basins[id].exit_target = parent_[cell];
					program.push_back(-id - 1);
				}
				continue;
			}
			program.push_back(cell);
			if (raising && heights[cell] <= heights[parent_[cell]]) {
				heights[cell] = float(double(heights[parent_[cell]]) +
						FILL_GRADIENT_M * double(1 + (scatter(cell) & 3)));
			}
		}
		for (int32_t id : found) {
			for (int32_t cell : basins[id].cells) {
				owner_[cell] = -1;
			}
		}
		for (int32_t id : found) {
			flood_basin(id);
		}
		return program;
	}

	void drop_silted_basins(const std::vector<int32_t> &order, std::vector<int32_t> &found) {
		std::vector<int64_t> remaining(found.size());
		std::vector<double> received(found.size(), 0.0);
		std::vector<uint8_t> silted(found.size(), 0);
		for (size_t slot = 0; slot < found.size(); slot++) {
			remaining[slot] = int64_t(basins[found[slot]].cells.size());
			for (int32_t cell : basins[found[slot]].cells) {
				owner_[cell] = int32_t(slot);
			}
		}
		for (int64_t offset = int64_t(order.size()) - 1; offset >= 0; offset--) {
			const int32_t cell = order[offset];
			const int32_t target = parent_[cell];
			const int32_t slot = owner_[cell];
			if (slot < 0) {
				sediment[target] += sediment[cell];
				continue;
			}
			received[slot] += sediment[cell];
			if (--remaining[slot] > 0) {
				continue;
			}
			const Basin &basin = basins[found[slot]];
			double volume = 0.0;
			for (int32_t member : basin.cells) {
				volume += basin.spill - double(heights[member]);
			}
			if (received[slot] >= volume) {
				silted[slot] = 1;
				sediment[target] += received[slot] - volume;
			}
		}
		std::vector<int32_t> kept;
		for (size_t slot = 0; slot < found.size(); slot++) {
			for (int32_t cell : basins[found[slot]].cells) {
				owner_[cell] = -1;
			}
			if (silted[slot] != 0) {
				silted_basins++;
			} else {
				kept.push_back(found[slot]);
			}
		}
		found.swap(kept);
	}

	void split_run(const std::vector<int32_t> &run, std::vector<int32_t> &found) {
		for (int32_t cell : run) {
			if (heights[cell] < level_[cell]) {
				owner_[cell] = -2;
			}
		}
		for (int32_t start : run) {
			if (owner_[start] != -2) {
				continue;
			}
			owner_[start] = -1;
			std::vector<int32_t> cells(1, start);
			double depth = double(level_[start]) - double(heights[start]);
			for (size_t head = 0; head < cells.size(); head++) {
				int32_t around[8];
				neighbors(cells[head], around);
				for (int32_t other : around) {
					if (owner_[other] == -2) {
						owner_[other] = -1;
						cells.push_back(other);
						depth = maxf(depth, double(level_[other]) - double(heights[other]));
					}
				}
			}
			if (int64_t(cells.size()) < min_cells_ || depth < min_depth_) {
				continue;
			}
			Basin basin;
			basin.spill = level_[start];
			basin.cells = std::move(cells);
			found.push_back(int32_t(basins.size()));
			basins.push_back(std::move(basin));
		}
	}

	double settle(Basin &basin, double extra) {
		double water = basin.supply + extra;
		std::vector<int32_t> closed;
		for (int32_t id : basin.subs) {
			if (!basins[id].base_full) {
				closed.push_back(id);
			}
		}
		std::sort(closed.begin(), closed.end(), [&](int32_t a, int32_t b) {
			return basins[a].spill != basins[b].spill ? basins[a].spill < basins[b].spill
													  : basins[a].pit < basins[b].pit;
		});
		size_t next_sub = 0;
		basin.lake_cells = 0;
		for (int64_t key : basin.sorted_main) {
			const int64_t cell = key & 0xFFFFFFFFLL;
			while (next_sub < closed.size() && basins[closed[next_sub]].spill <= heights[cell]) {
				water = settle(basins[closed[next_sub++]], water);
				if (water < 0.0) {
					basin.state = SPILLS_INSIDE;
					return -1.0;
				}
			}
			if (water < demand_[cell]) {
				basin.lake_cells = maxi(basin.lake_cells, 1);
				basin.state = TERMINAL;
				return -1.0;
			}
			water -= demand_[cell];
			basin.lake_cells++;
		}
		while (next_sub < closed.size()) {
			water = settle(basins[closed[next_sub++]], water);
			if (water < 0.0) {
				basin.state = SPILLS_INSIDE;
				return -1.0;
			}
		}
		basin.state = FULL;
		return water;
	}
};

} // namespace

Dictionary drainage_condition_relief(const PackedByteArray &geo_data, const PackedByteArray &source_geo,
		int64_t width, int64_t height, double sea_level, double min_depth_m, int64_t min_cells,
		int64_t polar_rows, double delivery) {
	const int64_t count = width * height;
	if (width < 3 || height < 5 || geo_data.size() != count * 16) {
		UtilityFunctions::push_error("[Drainage] Invalid geo texture size");
		return Dictionary();
	}
	const uint8_t *geo = geo_data.ptr();
	DrainageBasins solver(geo, width, height, min_depth_m, min_cells);
	solver.raising = true;
	const float sea = float(sea_level);
	std::vector<uint8_t> outlets(count);
	for (int64_t index = 0; index < count; index++) {
		outlets[index] = solver.heights[index] < sea ? 1 : 0;
	}
	solver.sediment.assign(count, 0.0);
	if (source_geo.size() == geo_data.size()) {
		const uint8_t *source = source_geo.ptr();
		for (int64_t index = 0; index < count; index++) {
			if (outlets[index] == 0) {
				solver.sediment[index] =
						maxf(double(texel(source, index, 0)) - double(texel(geo, index, 0)), 0.0) * delivery;
			}
		}
	}
	const int64_t pocket_cells = solver.raise_small_pockets(outlets, sea);
	solver.flood_map(outlets.data(), polar_rows);
	PackedByteArray result_geo = geo_data;
	uint8_t *out = result_geo.ptrw();
	int64_t raised = 0;
	double max_fill = 0.0;
	for (int64_t index = 0; index < count; index++) {
		const float before = texel(out, index, 0);
		const float after = solver.heights[index];
		if (after != before) {
			raised++;
			max_fill = maxf(max_fill, double(after) - double(before));
			std::memcpy(out + index * 16, &after, sizeof(float));
		}
	}
	Dictionary stats;
	stats["basins_kept"] = int64_t(solver.basins.size()) - solver.silted_basins;
	stats["basins_silted"] = solver.silted_basins;
	stats["raised_cells"] = raised;
	stats["raised_pocket_cells"] = pocket_cells;
	stats["max_raise_m"] = max_fill;
	Dictionary result;
	result["geo_data"] = result_geo;
	result["stats"] = stats;
	return result;
}

Dictionary drainage_find_closed_lakes(const PackedByteArray &geo_data, const PackedByteArray &climate_data,
		const PackedByteArray &ocean_mask, int64_t width, int64_t height, double min_depth_m,
		int64_t min_cells, int64_t polar_rows) {
	const int64_t count = width * height;
	if (width < 3 || height < 5 || geo_data.size() != count * 16 || climate_data.size() != count * 16 ||
			ocean_mask.size() != count) {
		UtilityFunctions::push_error("[Drainage] Invalid input sizes");
		return Dictionary();
	}
	DrainageBasins solver(geo_data.ptr(), width, height, min_depth_m, min_cells);
	const std::vector<int32_t> program = solver.flood_map(ocean_mask.ptr(), polar_rows);
	solver.load_climate(climate_data.ptr(), ocean_mask.ptr());
	solver.accumulate(program);
	PackedByteArray lakes_array;
	lakes_array.resize(count);
	uint8_t *lakes = lakes_array.ptrw();
	std::memset(lakes, 0, count);
	int64_t closed = 0;
	int64_t full = 0;
	for (int32_t entry : program) {
		if (entry < 0) {
			if (solver.basins[-entry - 1].state == FULL) {
				full++;
			} else {
				closed++;
				solver.collect(-entry - 1, lakes);
			}
		}
	}
	int64_t lake_cells = 0;
	for (int64_t index = 0; index < count; index++) {
		lake_cells += lakes[index];
	}
	Dictionary stats;
	stats["basins"] = int64_t(solver.basins.size());
	stats["overflowing_basins"] = full;
	stats["closed_basins"] = closed;
	stats["closed_lake_cells"] = lake_cells;
	Dictionary result;
	result["closed_lakes"] = lakes_array;
	result["stats"] = stats;
	return result;
}

} // namespace pg
