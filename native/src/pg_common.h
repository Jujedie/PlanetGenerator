// Outils partagés par les portages natifs de Planet Generator.
//
// Les portages doivent produire exactement les mêmes octets que le code
// GDScript qu'ils remplacent. Trois points le garantissent :
//   * les dictionnaires GDScript conservent l'ordre d'insertion : OrderedMap et
//     SmallOrderedMap reproduisent cet ordre, y compris après un erase() ;
//   * Vector2 est en float 32 bits : les coordonnées sont stockées en
//     godot::Vector2 et relues en double, comme le fait GDScript ;
//   * les fonctions transcendantes passent par pg_cos/pg_sin/pg_atan2/pg_pow,
//     qui utilisent la même bibliothèque mathématique que le moteur.
#pragma once

#include <godot_cpp/core/math.hpp>
#include <godot_cpp/variant/utility_functions.hpp>
#include <godot_cpp/variant/vector2.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

namespace pg {

using Id = int64_t;

constexpr double PG_PI = 3.1415926535897932384626433833;
constexpr double PG_TAU = 6.2831853071795864769252867666;

// Équivalents exacts de minf/maxf/mini/maxi de GDScript (macros MIN/MAX du moteur).
inline double minf(double a, double b) { return a < b ? a : b; }
inline double maxf(double a, double b) { return a > b ? a : b; }
inline int64_t mini(int64_t a, int64_t b) { return a < b ? a : b; }
inline int64_t maxi(int64_t a, int64_t b) { return a > b ? a : b; }
inline int64_t clampi(int64_t v, int64_t lo, int64_t hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline double clampf(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }

// Sous Linux, le moteur officiel et cette bibliothèque utilisent la même libm
// (glibc, liée dynamiquement) : l'appel direct est identique au bit près.
// Ailleurs, la bibliothèque C de l'éditeur peut différer de celle du compilateur
// de l'extension ; on délègue alors au moteur pour garantir l'égalité.
#if defined(__linux__)
inline double pg_cos(double x) { return std::cos(x); }
inline double pg_sin(double x) { return std::sin(x); }
inline double pg_atan2(double y, double x) { return std::atan2(y, x); }
inline double pg_asin(double x) { return std::asin(x); }
inline double pg_pow(double x, double y) { return std::pow(x, y); }
#else
inline double pg_cos(double x) { return godot::UtilityFunctions::cos(x); }
inline double pg_sin(double x) { return godot::UtilityFunctions::sin(x); }
inline double pg_atan2(double y, double x) { return godot::UtilityFunctions::atan2(y, x); }
inline double pg_asin(double x) { return godot::UtilityFunctions::asin(x); }
inline double pg_pow(double x, double y) { return godot::UtilityFunctions::pow(x, y); }
#endif

// Grille équivalente de Lambert (PGPlanetGridContract) : ligne 0 au nord,
// Y linéaire en sin(latitude). Latitude du centre d'une ligne fractionnaire y.
inline double row_latitude(double y, int64_t h) {
	return pg_asin(clampf(1.0 - 2.0 * (y + 0.5) / static_cast<double>(maxi(h, 1)), -1.0, 1.0));
}

inline uint64_t hash_id(Id key) {
	uint64_t z = static_cast<uint64_t>(key) + 0x9E3779B97F4A7C15ULL;
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
	z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
	return z ^ (z >> 31);
}

// Clé de Priority-Flood : altitude ordonnée sur 32 bits, puis numéro de case.
inline int64_t priority_key(float level, int64_t index) {
	uint32_t raw_bits;
	std::memcpy(&raw_bits, &level, sizeof(uint32_t));
	if ((raw_bits & 0x7FFFFFFFu) == 0) {
		raw_bits = 0;
	}
	const uint32_t ordered_bits = (raw_bits & 0x80000000u) != 0 ? ~raw_bits : (raw_bits ^ 0x80000000u);
	const int64_t signed_order = int64_t(ordered_bits) - 0x80000000LL;
	return int64_t(uint64_t(signed_order) << 32) | index;
}

// Trie des clés « altitude sur 32 bits, puis numéro de case sur 32 bits ».
// Les clés sont toutes différentes, donc le résultat est celui de std::sort.
// Grandes listes : tri par base, stable, en passes de 11 bits. Trois passes sur
// l'altitude suffisent quand les cases arrivent déjà dans l'ordre ; sinon trois
// passes sur leur numéro les précèdent.
inline void sort_priority_keys(std::vector<int64_t> &keys) {
	constexpr int BITS = 11;
	constexpr size_t BUCKETS = size_t(1) << BITS;
	const size_t count = keys.size();
	if (count < 4096) {
		std::sort(keys.begin(), keys.end());
		return;
	}
	bool by_cell = true;
	for (size_t i = 1; by_cell && i < count; i++) {
		by_cell = uint32_t(keys[i - 1]) < uint32_t(keys[i]);
	}
	// Capture explicite : MSVC l'exige, même pour des constantes.
	const auto digit = [=](int64_t key, int pass) {
		// Bit de signe inversé : l'ordre non signé devient celui des clés.
		const uint32_t word = pass < 3 ? uint32_t(key) : uint32_t(uint64_t(key) >> 32) ^ 0x80000000u;
		return size_t(word >> (pass % 3 * BITS)) & (BUCKETS - 1);
	};
	const int first_pass = by_cell ? 3 : 0;
	std::vector<size_t> starts(6 * BUCKETS, 0);
	for (int64_t key : keys) {
		for (int pass = first_pass; pass < 6; pass++) {
			starts[pass * BUCKETS + digit(key, pass)]++;
		}
	}
	std::vector<int64_t> sorted(count);
	for (int pass = first_pass; pass < 6; pass++) {
		size_t *start = starts.data() + pass * BUCKETS;
		size_t total = 0;
		for (size_t bucket = 0; bucket < BUCKETS; bucket++) {
			const size_t size = start[bucket];
			start[bucket] = total;
			total += size;
		}
		for (int64_t key : keys) {
			sorted[start[digit(key, pass)]++] = key;
		}
		keys.swap(sorted);
	}
}

// Table d'index à adressage ouvert : clé -> position dans un vecteur.
// Pas de suppression (les grandes tables du portage n'en ont pas besoin).
class IdIndex {
public:
	int32_t find(Id key) const {
		if (slots_.empty()) {
			return -1;
		}
		size_t mask = slots_.size() - 1;
		size_t pos = static_cast<size_t>(hash_id(key)) & mask;
		while (true) {
			const Slot &slot = slots_[pos];
			if (slot.index < 0) {
				return -1;
			}
			if (slot.key == key) {
				return slot.index;
			}
			pos = (pos + 1) & mask;
		}
	}

	void insert(Id key, int32_t index) {
		if ((count_ + 1) * 2 > slots_.size()) {
			grow();
		}
		place(key, index);
		count_++;
	}

	void reserve(size_t n) {
		size_t cap = 16;
		while (cap < n * 2 + 2) {
			cap <<= 1;
		}
		if (cap > slots_.size()) {
			rehash(cap);
		}
	}

	void clear() {
		slots_.clear();
		count_ = 0;
	}

private:
	struct Slot {
		Id key = 0;
		int32_t index = -1;
	};
	std::vector<Slot> slots_;
	size_t count_ = 0;

	void place(Id key, int32_t index) {
		size_t mask = slots_.size() - 1;
		size_t pos = static_cast<size_t>(hash_id(key)) & mask;
		while (slots_[pos].index >= 0) {
			pos = (pos + 1) & mask;
		}
		slots_[pos].key = key;
		slots_[pos].index = index;
	}

	void grow() { rehash(slots_.empty() ? 16 : slots_.size() * 2); }

	void rehash(size_t cap) {
		std::vector<Slot> old;
		old.swap(slots_);
		slots_.assign(cap, Slot());
		for (const Slot &slot : old) {
			if (slot.index >= 0) {
				place(slot.key, slot.index);
			}
		}
	}
};

// Dictionnaire ordonné par ordre d'insertion, sans suppression.
// Écrire une clé existante garde sa position, comme Dictionary.
template <typename V>
class OrderedMap {
public:
	std::vector<Id> keys;
	std::vector<V> values;

	size_t size() const { return keys.size(); }
	bool empty() const { return keys.empty(); }
	bool has(Id key) const { return index_.find(key) >= 0; }
	int32_t find(Id key) const { return index_.find(key); }

	V get(Id key, const V &fallback) const {
		int32_t i = index_.find(key);
		return i < 0 ? fallback : values[i];
	}

	// Équivalent de `dict[key] = value`.
	void set(Id key, const V &value) {
		int32_t i = index_.find(key);
		if (i >= 0) {
			values[i] = value;
			return;
		}
		index_.insert(key, static_cast<int32_t>(keys.size()));
		keys.push_back(key);
		values.push_back(value);
	}

	// Retourne la valeur, en l'insérant d'abord avec `initial` si absente.
	V &at_or_insert(Id key, const V &initial) {
		int32_t i = index_.find(key);
		if (i < 0) {
			i = static_cast<int32_t>(keys.size());
			index_.insert(key, i);
			keys.push_back(key);
			values.push_back(initial);
		}
		return values[i];
	}

	V &value_ref(Id key) { return values[index_.find(key)]; }

	void reserve(size_t n) {
		keys.reserve(n);
		values.reserve(n);
		index_.reserve(n);
	}

private:
	IdIndex index_;
};

// Petit dictionnaire ordonné à recherche linéaire, avec suppression.
// Un erase() suivi d'une réinsertion place la clé en fin d'itération, comme
// le HashMap ordonné du moteur. Adapté aux listes de voisins (quelques entrées).
template <typename V>
class SmallOrderedMap {
public:
	std::vector<std::pair<Id, V>> entries;

	size_t size() const { return entries.size(); }
	bool empty() const { return entries.empty(); }

	int find(Id key) const {
		for (size_t i = 0; i < entries.size(); i++) {
			if (entries[i].first == key) {
				return static_cast<int>(i);
			}
		}
		return -1;
	}
	bool has(Id key) const { return find(key) >= 0; }
	V get(Id key, const V &fallback) const {
		int i = find(key);
		return i < 0 ? fallback : entries[i].second;
	}
	void set(Id key, const V &value) {
		int i = find(key);
		if (i >= 0) {
			entries[i].second = value;
		} else {
			entries.emplace_back(key, value);
		}
	}
	void add(Id key, const V &delta) {
		int i = find(key);
		if (i >= 0) {
			entries[i].second += delta;
		} else {
			entries.emplace_back(key, delta);
		}
	}
	void erase(Id key) {
		int i = find(key);
		if (i >= 0) {
			entries.erase(entries.begin() + i);
		}
	}
	void clear() { entries.clear(); }
};

// Ensemble ordonné (dictionnaire dont les valeurs valent true).
class SmallOrderedSet {
public:
	std::vector<Id> keys;
	bool has(Id key) const {
		for (Id k : keys) {
			if (k == key) {
				return true;
			}
		}
		return false;
	}
	void insert(Id key) {
		if (!has(key)) {
			keys.push_back(key);
		}
	}
	size_t size() const { return keys.size(); }
	bool empty() const { return keys.empty(); }
};

// Ensemble d'appartenance sans ordre (Dictionary utilisé seulement via has()).
class IdSet {
public:
	bool has(Id key) const { return index_.find(key) >= 0; }
	// Retourne true si la clé vient d'être insérée.
	bool insert(Id key) {
		if (index_.find(key) >= 0) {
			return false;
		}
		index_.insert(key, static_cast<int32_t>(count_++));
		return true;
	}
	size_t size() const { return count_; }
	void reserve(size_t n) { index_.reserve(n); }

private:
	IdIndex index_;
	size_t count_ = 0;
};

} // namespace pg
