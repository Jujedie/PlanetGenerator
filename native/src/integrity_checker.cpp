// Portage natif, à résultat identique, de _scan_department_topology() de
// planet_integrity_checker.gd : même ordre de parcours et d'insertion des clés,
// car le rapport cite les premiers identifiants fautifs dans cet ordre.
#include "integrity_checker.h"

#include "pg_common.h"

#include <cstring>

using namespace godot;

namespace pg {

namespace {

constexpr uint32_t INVALID_ID = 0xFFFFFFFFu;

class DepartmentScan {
public:
	OrderedMap<int64_t> components;
	OrderedMap<int64_t> areas;
	// Voisins de chaque département : identifiant -> une de ses cases.
	OrderedMap<SmallOrderedMap<int64_t>> neighbors;
	int64_t seam_contacts = 0;

	DepartmentScan(const uint8_t *ids, const uint8_t *water, int64_t w, int64_t h, bool maritime) :
			ids_(ids), water_(water), w_(w), h_(h), maritime_(maritime), visited_(w * h, 0) {}

	void flood(int64_t start) {
		if (visited_[start]) {
			return;
		}
		visited_[start] = 1;
		if (!in_domain(start)) {
			return;
		}
		const uint32_t id = id_at(start);
		if (id == INVALID_ID) {
			return;
		}
		components.at_or_insert(id, 0) += 1;
		queue_.clear();
		queue_.push_back(start);
		// Voisins notés à part : la clé n'est créée que s'il y en a un.
		SmallOrderedMap<int64_t> *known = neighbors.has(id) ? &neighbors.value_ref(id) : nullptr;
		for (size_t head = 0; head < queue_.size(); head++) {
			const int64_t current = queue_[head];
			const int64_t x = current % w_;
			const int64_t y = current / w_;
			if (x == 0) {
				seam_contacts++;
			}
			if (x == w_ - 1) {
				seam_contacts++;
			}
			visit(x == 0 ? current + w_ - 1 : current - 1, id, known);
			visit(x == w_ - 1 ? current - (w_ - 1) : current + 1, id, known);
			if (y > 0) {
				visit(current - w_, id, known);
			}
			if (y < h_ - 1) {
				visit(current + w_, id, known);
			}
		}
		areas.at_or_insert(id, 0) += static_cast<int64_t>(queue_.size());
	}

private:
	const uint8_t *ids_;
	const uint8_t *water_;
	const int64_t w_;
	const int64_t h_;
	const bool maritime_;
	std::vector<uint8_t> visited_;
	std::vector<int64_t> queue_;

	bool in_domain(int64_t cell) const { return (water_[cell] > 0) == maritime_; }

	uint32_t id_at(int64_t cell) const {
		uint32_t id;
		std::memcpy(&id, ids_ + cell * 4, sizeof(id));
		return id;
	}

	void visit(int64_t cell, uint32_t id, SmallOrderedMap<int64_t> *&known) {
		if (!in_domain(cell)) {
			return;
		}
		const uint32_t other = id_at(cell);
		if (other == id) {
			if (!visited_[cell]) {
				visited_[cell] = 1;
				queue_.push_back(cell);
			}
			return;
		}
		if (other == INVALID_ID) {
			return;
		}
		if (known == nullptr) {
			known = &neighbors.at_or_insert(id, SmallOrderedMap<int64_t>());
		}
		if (!known->has(other)) {
			known->set(other, cell);
		}
	}
};

} // namespace

Dictionary scan_department_topology(const PackedByteArray &ids, const PackedByteArray &water, int64_t w,
		int64_t h, bool maritime, const PackedInt32Array &start_rows, int64_t min_cells) {
	if (w <= 0 || h <= 0 || ids.size() != w * h * 4 || water.size() != w * h) {
		return Dictionary();
	}
	DepartmentScan scan(ids.ptr(), water.ptr(), w, h, maritime);
	if (start_rows.is_empty()) {
		for (int64_t start = 0; start < w * h; start++) {
			scan.flood(start);
		}
	} else {
		for (int64_t i = 0; i < start_rows.size(); i++) {
			const int64_t row = start_rows[i];
			if (row < 0 || row >= h) {
				continue;
			}
			for (int64_t start = row * w; start < (row + 1) * w; start++) {
				scan.flood(start);
			}
		}
		// Un petit département se juge d'après la surface de ses voisins :
		// parcourir ceux que les lignes choisies n'ont pas touchés.
		std::vector<Id> pending = scan.areas.keys;
		while (!pending.empty()) {
			const Id id = pending.back();
			pending.pop_back();
			if (scan.areas.get(id, 0) >= min_cells || !scan.neighbors.has(id)) {
				continue;
			}
			// Copie : flood() peut agrandir `neighbors`.
			const auto entries = scan.neighbors.value_ref(id).entries;
			for (const auto &entry : entries) {
				if (scan.areas.has(entry.first)) {
					continue;
				}
				scan.flood(entry.second);
				if (scan.areas.has(entry.first)) {
					pending.push_back(entry.first);
				}
			}
		}
	}

	Dictionary components;
	for (size_t i = 0; i < scan.components.size(); i++) {
		components[scan.components.keys[i]] = scan.components.values[i];
	}
	Dictionary areas;
	Dictionary neighbors;
	for (size_t i = 0; i < scan.areas.size(); i++) {
		const Id id = scan.areas.keys[i];
		areas[id] = scan.areas.values[i];
		// Seuls les petits départements regardent leurs voisins.
		if (scan.areas.values[i] < min_cells && scan.neighbors.has(id)) {
			Dictionary cells;
			for (const auto &entry : scan.neighbors.value_ref(id).entries) {
				cells[entry.first] = entry.second;
			}
			neighbors[id] = cells;
		}
	}
	Dictionary result;
	result["components"] = components;
	result["areas"] = areas;
	result["neighbors"] = neighbors;
	result["seam_contacts"] = scan.seam_contacts;
	return result;
}

} // namespace pg
