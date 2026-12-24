// Le modèle de référence (fluvial_erosion.gd) parcourt à chaque pas toutes les
// terres dans un Priority-Flood, sur un seul fil. Ce fichier obtient les mêmes
// octets sans tri ni parcours global :
//
//   * Le résultat d'un pas ne dépend du Priority-Flood que par le récepteur de
//     chaque case, qui est sa première voisine dépilée. Une voisine hors
//     dépression est dépilée au rang de sa propre clé (altitude, puis numéro),
//     une voisine en dépression après toutes les cases plus basses qu'elle.
//     Donc, dès que la plus basse voisine est seule à cette altitude et hors
//     dépression, elle est le récepteur.
//   * En suivant ces plus basses voisines, une case arrive à un exutoire
//     (récepteur définitif) ou à un minimum local. Dans le second cas, voir
//     flood_basins().
//   * L'aire drainée est une somme en virgule flottante, qui dépend de l'ordre
//     des additions. Le modèle ajoute les donneuses d'une case de la direction
//     7 à la direction 0 : un parcours en profondeur de chaque arbre, relu à
//     l'envers, donne le même ordre. Les arbres sont indépendants, donc
//     répartis entre les fils.
//
// La grille de travail porte une colonne de garde de chaque côté (raccord
// est-ouest), pour que les huit voisines soient à décalage constant.
#include "fluvial_core.h"

#include "pg_common.h"

#include <atomic>
#include <condition_variable>
#include <cstring>
#include <functional>
#include <limits>
#include <mutex>
#include <queue>
#include <thread>

#if defined(_MSC_VER)
#define PG_RESTRICT __restrict
#else
#define PG_RESTRICT __restrict__
#endif

namespace pg {

namespace {

constexpr uint8_t NO_DIRECTION = 255;
constexpr int32_t TIED = 16;
constexpr int DX[8] = { -1, 0, 1, -1, 1, -1, 0, 1 };
constexpr int DY[8] = { -1, -1, -1, 0, 0, 1, 1, 1 };

// Fils d'exécution gardés pendant toute l'érosion. run() appelle la tâche une
// fois par fil et attend la fin de toutes.
class Workers {
public:
	explicit Workers(int count) : count_(count) {
		for (int id = 1; id < count; id++) {
			try {
				threads_.emplace_back([this, id]() { loop(id); });
			} catch (...) {
				// Système sans fil disponible : on continue avec ceux qu'on a.
				count_ = id;
				break;
			}
		}
	}

	~Workers() {
		{
			std::lock_guard<std::mutex> lock(mutex_);
			stopping_ = true;
		}
		wake_.notify_all();
		for (std::thread &thread : threads_) {
			thread.join();
		}
	}

	int count() const { return count_; }

	void run(const std::function<void(int)> &task) {
		if (threads_.empty()) {
			task(0);
			return;
		}
		{
			std::lock_guard<std::mutex> lock(mutex_);
			task_ = &task;
			running_ = int(threads_.size());
			turn_++;
		}
		wake_.notify_all();
		task(0);
		std::unique_lock<std::mutex> lock(mutex_);
		done_.wait(lock, [this]() { return running_ == 0; });
	}

	// Distribue [0, total) par paquets de `grain`.
	template <typename Task>
	void chunks(int64_t total, int64_t grain, const Task &task) {
		std::atomic<int64_t> next{ 0 };
		run([&](int id) {
			for (;;) {
				const int64_t from = next.fetch_add(grain);
				if (from >= total) {
					return;
				}
				task(from, mini(from + grain, total), id);
			}
		});
	}

private:
	void loop(int id) {
		uint64_t seen = 0;
		for (;;) {
			const std::function<void(int)> *task;
			{
				std::unique_lock<std::mutex> lock(mutex_);
				wake_.wait(lock, [&]() { return stopping_ || turn_ != seen; });
				if (stopping_) {
					return;
				}
				seen = turn_;
				task = task_;
			}
			(*task)(id);
			std::lock_guard<std::mutex> lock(mutex_);
			if (--running_ == 0) {
				done_.notify_one();
			}
		}
	}

	int count_;
	std::vector<std::thread> threads_;
	std::mutex mutex_;
	std::condition_variable wake_;
	std::condition_variable done_;
	const std::function<void(int)> *task_ = nullptr;
	uint64_t turn_ = 0;
	int running_ = 0;
	bool stopping_ = false;
};

// Puissances déjà calculées : les mêmes aires reviennent d'une case et d'un pas
// à l'autre. La valeur gardée est celle de pg_pow().
class PowerCache {
public:
	void setup(double exponent) {
		exponent_ = exponent;
		slots_.assign(SIZE, Slot());
	}

	double get(double area) {
		uint64_t bits;
		std::memcpy(&bits, &area, sizeof(bits));
		Slot &slot = slots_[hash_id(Id(bits)) & (SIZE - 1)];
		if (slot.area != area) {
			slot.area = area;
			slot.power = pg_pow(area, exponent_);
		}
		return slot.power;
	}

private:
	static constexpr size_t SIZE = 8192;
	struct Slot {
		double area = -1.0;
		double power = 0.0;
	};
	double exponent_ = 0.0;
	std::vector<Slot> slots_;
};

struct Run {
	int32_t row;
	int32_t from; // Case de la grille de travail.
	int32_t to;
};

class FluvialCore {
public:
	FluvialCore(const FluvialParams &params, const float *heights, const float *bedrock, int threads) :
			p_(params), w_(params.width), h_(params.height), stride_(params.width + 2), workers_(threads),
			scratch_(workers_.count()) {
		for (int k = 0; k < 8; k++) {
			offset_[k] = int32_t(DY[k] * stride_ + DX[k]);
		}
		for (int bits = 2; bits < 256; bits++) {
			highest_bit_[bits] = uint8_t(highest_bit_[bits >> 1] + 1);
		}
		for (Scratch &scratch : scratch_) {
			scratch.powers.setup(p_.area_exponent);
		}
		load(heights, bedrock);
	}

	int64_t run() {
		uplift_only();
		for (int64_t step = 0; step < p_.steps; step++) {
			if (p_.erodibility > 0.0) {
				route();
				incise();
			}
			const bool last = step + 1 == p_.steps;
			if (p_.kappa > 0.0) {
				diffuse(!last);
			} else if (!last) {
				uplift_only();
			}
		}
		return (frontier_cells_ + inner_cells_) * p_.steps;
	}

	void store(const float *heights, float *result) {
		workers_.chunks(h_, 32, [&](int64_t from, int64_t to, int) {
			for (int64_t y = from; y < to; y++) {
				const float *source = heights + y * w_;
				const float *eroded = height_.data() + y * stride_ + 1;
				float *target = result + y * w_;
				for (int64_t x = 0; x < w_; x++) {
					target[x] = source[x] < p_.sea_level ? source[x]
														 : (eroded[x] < p_.sea_level ? p_.sea_level : eroded[x]);
				}
			}
		});
	}

private:
	struct Pending {
		int32_t cell;
		int32_t parent; // Position dans `cells`, -1 pour l'exutoire.
		int32_t row;
	};
	struct Link {
		int32_t basin;
		float pass;
	};
	struct Basin {
		int32_t bottom = 0;
		int32_t owner = 0; // Fil dont `cells` contient les cases du bassin.
		int64_t from = 0;
		int64_t to = 0;
		int32_t links_owner = 0;
		float water = std::numeric_limits<float>::infinity();
		int64_t links_from = 0;
		int64_t links_to = 0;
		int64_t drowned = 0; // Cases noyées, en tête de la liste.
		int32_t position = 0; // De la première dans flooded_.
	};
	// Groupe de bassins dont les cases noyées se touchent.
	struct Lake {
		int32_t basins_from;
		int32_t basins_to;
		int32_t from; // Positions dans flooded_.
		int32_t to;
	};
	enum FloodState : uint8_t { WAITING, QUEUED, DONE };
	struct Flooded {
		int64_t source_key = 0;
		int64_t rank = 0;
		float level = 0.0f;
		FloodState state = WAITING;
	};
	struct Scratch {
		std::vector<Pending> stack;
		std::vector<int32_t> cells;
		std::vector<int32_t> parents;
		std::vector<int32_t> rows;
		std::vector<double> area;
		std::vector<float> height;
		std::vector<int32_t> found;
		std::vector<Link> links;
		std::vector<float> lowest_pass;
		std::vector<std::pair<int32_t, int32_t>> pairs;
		std::vector<int64_t> keys;
		std::vector<int32_t> pits;
		std::vector<int32_t> codes;
		std::vector<float> lowest;
		PowerCache powers;
	};

	const FluvialParams &p_;
	const int64_t w_;
	const int64_t h_;
	const int64_t stride_;
	Workers workers_;
	std::vector<Scratch> scratch_;
	int32_t offset_[8];
	uint8_t highest_bit_[256] = {};

	std::vector<float> height_; // Océan au niveau de la mer.
	std::vector<float> next_;
	std::vector<double> lift_; // Soulèvement par pas.
	std::vector<double> erodibility_; // Érodabilité fois durée du pas.
	std::vector<double> distance_; // Par ligne et par direction.
	std::vector<Run> land_; // Terres de chaque ligne.
	std::vector<Run> inner_; // Terres hors lignes polaires.
	std::vector<uint8_t> inner_mask_;
	std::vector<int32_t> outlets_; // Exutoires qui touchent une case d'inner_.
	int64_t frontier_cells_ = 0;
	int64_t inner_cells_ = 0;

	std::vector<uint8_t> direction_; // Vue du récepteur, comme le modèle.
	std::vector<uint8_t> donors_; // Un bit par direction.
	std::vector<Basin> basins_;
	std::vector<int32_t> label_;
	std::vector<int32_t> groups_;
	std::vector<std::pair<int32_t, int32_t>> sorted_basins_; // Groupe, bassin.
	std::vector<Lake> lakes_;
	std::vector<Flooded> flooded_;

	inline int32_t row_of(int32_t cell) const { return cell / int32_t(stride_); }

	// Ramène une case de garde sur la case qu'elle double.
	inline int32_t wrap(int32_t cell, int64_t row) const {
		const int64_t column = cell - row * stride_;
		if (column == 0) {
			return cell + int32_t(w_);
		}
		if (column == w_ + 1) {
			return cell - int32_t(w_);
		}
		return cell;
	}

	template <typename T>
	inline void guard(std::vector<T> &grid, int64_t row) {
		T *line = grid.data() + row * stride_;
		line[0] = line[w_];
		line[w_ + 1] = line[1];
	}

	template <typename T>
	void guard_all(std::vector<T> &grid) {
		workers_.chunks(h_, 128, [&](int64_t from, int64_t to, int) {
			for (int64_t y = from; y < to; y++) {
				guard(grid, y);
			}
		});
	}

	void load(const float *heights, const float *bedrock) {
		const int64_t count = stride_ * h_;
		const double dt = p_.duration / double(p_.steps);
		const double sea = p_.sea_level;
		height_.assign(count, p_.sea_level);
		lift_.assign(count, 0.0);
		erodibility_.assign(count, 0.0);
		direction_.assign(count, NO_DIRECTION);
		donors_.assign(count, 0);
		workers_.chunks(h_, 32, [&](int64_t from, int64_t to, int) {
			for (int64_t y = from; y < to; y++) {
				for (int64_t x = 0; x < w_; x++) {
					const int64_t index = y * w_ + x;
					if (heights[index] < p_.sea_level) {
						continue;
					}
					const int64_t cell = y * stride_ + x + 1;
					double rate;
					if (p_.uplift == nullptr) {
						rate = (double(heights[index]) - sea) / p_.duration;
					} else {
						rate = p_.uplift[index];
						height_[cell] = heights[index];
					}
					lift_[cell] = rate * dt;
					const double hardness = clampf(bedrock[index], 0.0, 1.0);
					erodibility_[cell] = p_.erodibility * (1.0 + p_.contrast * (1.0 - 2.0 * hardness)) * dt;
				}
			}
		});
		if (p_.kappa > 0.0) {
			next_ = height_;
		}

		inner_mask_.assign(count, 0);
		for (int64_t y = 0; y < h_; y++) {
			const bool polar = y < p_.polar_rows || y >= h_ - p_.polar_rows;
			for (int64_t x = 0; x < w_;) {
				if (heights[y * w_ + x] < p_.sea_level) {
					x++;
					continue;
				}
				const int64_t begin = x;
				while (x < w_ && !(heights[y * w_ + x] < p_.sea_level)) {
					x++;
				}
				const Run run{ int32_t(y), int32_t(y * stride_ + begin + 1), int32_t(y * stride_ + x + 1) };
				land_.push_back(run);
				if (!polar) {
					inner_.push_back(run);
					inner_cells_ += x - begin;
					std::memset(inner_mask_.data() + run.from, 1, size_t(x - begin));
				}
			}
			guard(inner_mask_, y);
		}
		for (int64_t y = p_.polar_rows - 1; y <= h_ - p_.polar_rows; y++) {
			for (int64_t x = 1; x <= w_; x++) {
				const int64_t cell = y * stride_ + x;
				if (inner_mask_[cell] != 0) {
					continue;
				}
				uint8_t touches = 0;
				for (int k = 0; k < 8; k++) {
					const int64_t other = cell + offset_[k];
					touches |= other >= 0 && other < count ? inner_mask_[other] : 0;
				}
				if (touches != 0) {
					outlets_.push_back(int32_t(cell));
				}
			}
		}
		frontier_cells_ = int64_t(outlets_.size());

		distance_.assign(h_ * 8, 0.0);
		for (int64_t y = p_.polar_rows; y < h_ - p_.polar_rows; y++) {
			for (int k = 0; k < 8; k++) {
				// La direction va du récepteur vers la case.
				const double north_south = 0.5 * (p_.row_dy_m[y] + p_.row_dy_m[y - DY[k]]);
				distance_[y * 8 + k] = DY[k] == 0 ? p_.row_dx_m[y]
						: DX[k] == 0			  ? north_south
										 : std::sqrt(p_.row_dx_m[y] * p_.row_dx_m[y] + north_south * north_south);
			}
		}
	}

	void uplift_only() {
		workers_.chunks(int64_t(land_.size()), 64, [&](int64_t from, int64_t to, int) {
			for (int64_t i = from; i < to; i++) {
				for (int32_t cell = land_[i].from; cell < land_[i].to; cell++) {
					height_[cell] = float(double(height_[cell]) + lift_[cell]);
				}
			}
		});
	}

	// Diffusion de versant, suivie du soulèvement du pas suivant.
	void diffuse(bool lift) {
		const double dt = p_.duration / double(p_.steps);
		guard_all(height_);
		workers_.chunks(int64_t(land_.size()), 64, [&](int64_t from, int64_t to, int) {
			for (int64_t i = from; i < to; i++) {
				const Run run = land_[i];
				const int64_t y = run.row;
				const int64_t length = run.to - run.from;
				const float *here = height_.data() + run.from;
				float *PG_RESTRICT out = next_.data() + run.from;
				if (y < p_.polar_rows || y >= h_ - p_.polar_rows) {
					std::copy(here, here + length, out);
				} else {
					const double ax = minf(p_.kappa * dt / (p_.row_dx_m[y] * p_.row_dx_m[y]), 0.2);
					const double ay = minf(p_.kappa * dt / (p_.row_dy_m[y] * p_.row_dy_m[y]), 0.2);
					const float *north = here - stride_;
					const float *south = here + stride_;
					for (int64_t x = 0; x < length; x++) {
						const double hc = here[x];
						const double hw = here[x - 1];
						const double he = here[x + 1];
						const double hn = north[x];
						const double hs = south[x];
						out[x] = float(hc + ax * (he - 2.0 * hc + hw) + ay * (hn - 2.0 * hc + hs));
					}
				}
				if (lift) {
					const double *lifts = lift_.data() + run.from;
					for (int64_t x = 0; x < length; x++) {
						out[x] = float(double(out[x]) + lifts[x]);
					}
				}
			}
		});
		height_.swap(next_);
	}

	// Direction de la plus petite clé (altitude, puis numéro) parmi les voisines
	// strictement plus basses. NO_DIRECTION s'il n'y en a pas, ou si une case
	// non exutoire est à égalité : seul le Priority-Flood peut alors trancher.
	inline uint8_t lowest_neighbor(int32_t cell, int64_t row) const {
		// Sur une ligne, la voisine au-delà du raccord a le plus grand numéro à
		// gauche et le plus petit à droite.
		static constexpr int INSIDE[8] = { 0, 1, 2, 3, 4, 5, 6, 7 };
		static constexpr int WEST[8] = { 1, 2, 0, 4, 3, 6, 7, 5 };
		static constexpr int EAST[8] = { 2, 0, 1, 4, 3, 7, 5, 6 };
		const int64_t column = cell - row * stride_;
		const int *order = column == 1 ? WEST : (column == w_ ? EAST : INSIDE);
		float best = height_[cell];
		uint8_t code = NO_DIRECTION;
		int at_best = 0;
		int inner_at_best = 0;
		for (int i = 0; i < 8; i++) {
			const int32_t other = cell + offset_[order[i]];
			const float level = height_[other];
			if (level < best) {
				best = level;
				code = uint8_t(7 - order[i]);
				at_best = 0;
				inner_at_best = 0;
			}
			if (level == best) {
				at_best++;
				inner_at_best += inner_mask_[other];
			}
		}
		return at_best > 1 && inner_at_best > 0 ? NO_DIRECTION : code;
	}

	void lowest_neighbors(const Run &run, Scratch &scratch) {
		const int64_t length = run.to - run.from;
		const float *here = height_.data() + run.from;
		scratch.lowest.assign(here, here + length);
		scratch.codes.assign(size_t(length), NO_DIRECTION);
		float *PG_RESTRICT lowest = scratch.lowest.data();
		int32_t *PG_RESTRICT codes = scratch.codes.data();
		for (int k = 0; k < 8; k++) {
			const float *levels = here + offset_[k];
			const int32_t code = 7 - k;
			for (int64_t x = 0; x < length; x++) {
				const float level = levels[x];
				const float best = lowest[x];
				// Masques plutôt que branches, pour que la boucle soit vectorisée.
				const int32_t lower = -int32_t(level < best);
				const int32_t tied = -int32_t(level == best) & TIED;
				codes[x] = (lower & code) | (~lower & (codes[x] | tied));
				lowest[x] = level < best ? level : best;
			}
		}
		uint8_t *out = direction_.data() + run.from;
		for (int64_t x = 0; x < length; x++) {
			out[x] = uint8_t(codes[x]);
		}
		for (int64_t x = 0; x < length; x++) {
			if ((codes[x] & TIED) != 0 && codes[x] != NO_DIRECTION) {
				out[x] = lowest_neighbor(int32_t(run.from + x), run.row);
			}
		}
		for (int32_t cell : { run.from, run.to - 1 }) {
			direction_[cell] = lowest_neighbor(cell, run.row);
		}
	}

	void route() {
		guard_all(height_);
		for (Scratch &scratch : scratch_) {
			scratch.found.clear();
		}
		workers_.chunks(int64_t(inner_.size()), 64, [&](int64_t from, int64_t to, int id) {
			for (int64_t i = from; i < to; i++) {
				lowest_neighbors(inner_[i], scratch_[id]);
				for (int32_t cell = inner_[i].from; cell < inner_[i].to; cell++) {
					if (direction_[cell] == NO_DIRECTION) {
						scratch_[id].found.push_back(cell);
					}
				}
			}
		});
		collect_donors();
		flood_basins();
		if (!basins_.empty()) {
			collect_donors();
		}
	}

	// donors_ : bit k si la voisine k a cette case pour récepteur.
	void collect_donors() {
		guard_all(direction_);
		const int64_t first = p_.polar_rows - 1;
		workers_.chunks(h_ - 2 * p_.polar_rows + 2, 16, [&](int64_t from, int64_t to, int) {
			for (int64_t y = first + from; y < first + to; y++) {
				uint8_t *PG_RESTRICT out = donors_.data() + y * stride_ + 1;
				const int64_t width = w_;
				std::memset(out, 0, size_t(width));
				for (int k = 0; k < 8; k++) {
					if (y + DY[k] < 0 || y + DY[k] >= h_) {
						continue;
					}
					const uint8_t *codes = direction_.data() + y * stride_ + 1 + offset_[k];
					const uint8_t wanted = uint8_t(k);
					const uint8_t bit = uint8_t(1 << k);
					for (int64_t x = 0; x < width; x++) {
						out[x] = uint8_t(out[x] | (uint8_t(-int(codes[x] == wanted)) & bit));
					}
				}
			}
		});
	}

	// Récepteurs des cases dont la descente finit dans un minimum local.
	//
	// Ces cases forment un bassin par minimum. Le niveau d'eau W d'un bassin est
	// le plus petit « plus haut passage » vers l'extérieur, et le Priority-Flood
	// remplit chaque case jusqu'à max(altitude, W). Une case au-dessus de W est
	// donc hors dépression, dépilée au rang de sa clé. Seules les cases noyées
	// (altitude <= W) demandent un vrai Priority-Flood, lancé depuis les cases
	// émergées qui les entourent.
	void flood_basins() {
		basins_.clear();
		for (const Scratch &scratch : scratch_) {
			for (int32_t cell : scratch.found) {
				Basin basin;
				basin.bottom = cell;
				basins_.push_back(basin);
			}
		}
		if (basins_.empty()) {
			return;
		}
		if (label_.empty()) {
			label_.assign(height_.size(), 0);
		}
		label_basins();
		guard_all(label_);
		link_basins();
		fill_basins();
		group_basins();
		flood_lakes();
		workers_.chunks(int64_t(basins_.size()), 64, [&](int64_t from, int64_t to, int) {
			for (int64_t id = from; id < to; id++) {
				drain_shores(basins_[id]);
			}
		});
		workers_.chunks(int64_t(basins_.size()), 64, [&](int64_t from, int64_t to, int) {
			for (int64_t id = from; id < to; id++) {
				const Basin &basin = basins_[id];
				const std::vector<int32_t> &cells = scratch_[basin.owner].cells;
				for (int64_t i = basin.from; i < basin.to; i++) {
					label_[cells[i]] = 0;
				}
			}
		});
		guard_all(label_);
	}

	// Cases de chaque bassin, en remontant depuis son minimum.
	void label_basins() {
		for (Scratch &scratch : scratch_) {
			scratch.cells.clear();
		}
		workers_.chunks(int64_t(basins_.size()), 16, [&](int64_t from, int64_t to, int worker) {
			std::vector<int32_t> &cells = scratch_[worker].cells;
			for (int64_t id = from; id < to; id++) {
				Basin &basin = basins_[id];
				basin.owner = worker;
				basin.from = int64_t(cells.size());
				cells.push_back(basin.bottom);
				for (size_t head = size_t(basin.from); head < cells.size(); head++) {
					const int32_t cell = cells[head];
					label_[cell] = int32_t(id) + 1;
					const uint8_t donors = donors_[cell];
					if (donors == 0) {
						continue;
					}
					const int32_t row = row_of(cell);
					for (int k = 0; k < 8; k++) {
						if ((donors >> k & 1) != 0) {
							cells.push_back(wrap(cell + offset_[k], row + DY[k]));
						}
					}
				}
				basin.to = int64_t(cells.size());
			}
		});
	}

	// Plus bas passage entre chaque bassin et chacun de ses voisins ; le numéro 0
	// est l'extérieur (exutoires et cases qui y descendent).
	void link_basins() {
		for (Scratch &scratch : scratch_) {
			scratch.links.clear();
			scratch.lowest_pass.assign(basins_.size() + 1, std::numeric_limits<float>::infinity());
		}
		workers_.chunks(int64_t(basins_.size()), 16, [&](int64_t from, int64_t to, int worker) {
			Scratch &s = scratch_[worker];
			for (int64_t id = from; id < to; id++) {
				Basin &basin = basins_[id];
				const std::vector<int32_t> &cells = scratch_[basin.owner].cells;
				const int32_t own = int32_t(id) + 1;
				basin.links_owner = worker;
				basin.links_from = int64_t(s.links.size());
				for (int64_t i = basin.from; i < basin.to; i++) {
					const int32_t cell = cells[i];
					int32_t foreign = 0;
					for (int k = 0; k < 8; k++) {
						foreign |= label_[cell + offset_[k]] ^ own;
					}
					if (foreign == 0) {
						continue;
					}
					const float level = height_[cell];
					for (int k = 0; k < 8; k++) {
						const int32_t other = cell + offset_[k];
						const int32_t label = label_[other];
						if (label == own) {
							continue;
						}
						const float pass = level > height_[other] ? level : height_[other];
						float &lowest = s.lowest_pass[label];
						if (lowest == std::numeric_limits<float>::infinity()) {
							s.links.push_back({ label, 0.0f });
						}
						if (pass < lowest) {
							lowest = pass;
						}
					}
				}
				basin.links_to = int64_t(s.links.size());
				for (int64_t i = basin.links_from; i < basin.links_to; i++) {
					Link &link = s.links[i];
					link.pass = s.lowest_pass[link.basin];
					s.lowest_pass[link.basin] = std::numeric_limits<float>::infinity();
				}
			}
		});
	}

	// Niveau d'eau des bassins, du plus bas au plus haut (Dijkstra « minimax »).
	void fill_basins() {
		using Entry = std::pair<float, int32_t>;
		std::priority_queue<Entry, std::vector<Entry>, std::greater<Entry>> open;
		const int64_t count = int64_t(basins_.size());
		for (int64_t id = 0; id < count; id++) {
			Basin &basin = basins_[id];
			const std::vector<Link> &links = scratch_[basin.links_owner].links;
			for (int64_t i = basin.links_from; i < basin.links_to; i++) {
				if (links[i].basin == 0) {
					basin.water = links[i].pass;
					open.push({ basin.water, int32_t(id) });
				}
			}
		}
		while (!open.empty()) {
			const Entry entry = open.top();
			open.pop();
			const Basin &basin = basins_[entry.second];
			if (entry.first > basin.water) {
				continue;
			}
			const std::vector<Link> &links = scratch_[basin.links_owner].links;
			for (int64_t i = basin.links_from; i < basin.links_to; i++) {
				if (links[i].basin == 0) {
					continue;
				}
				Basin &other = basins_[links[i].basin - 1];
				const float water = links[i].pass > entry.first ? links[i].pass : entry.first;
				if (water < other.water) {
					other.water = water;
					open.push({ water, links[i].basin - 1 });
				}
			}
		}
	}

	inline bool is_drowned(int32_t cell) const {
		return label_[cell] < 0;
	}

	inline Flooded &flooded(int32_t cell) { return flooded_[-1 - label_[cell]]; }

	int32_t group_of(int32_t id) {
		while (groups_[id] != id) {
			groups_[id] = groups_[groups_[id]];
			id = groups_[id];
		}
		return id;
	}

	// Réunit les bassins dont des cases noyées se touchent. Deux groupes ne se
	// touchent jamais : chacun s'inonde sans rien savoir des autres. Donne aussi
	// à chaque case noyée sa position dans flooded_, contiguë par groupe ; elle
	// est gardée dans label_ (-1 - position).
	void group_basins() {
		const int32_t count = int32_t(basins_.size());
		for (Scratch &scratch : scratch_) {
			scratch.pairs.clear();
		}
		workers_.chunks(count, 32, [&](int64_t from, int64_t to, int worker) {
			std::vector<std::pair<int32_t, int32_t>> &pairs = scratch_[worker].pairs;
			for (int64_t id = from; id < to; id++) {
				Basin &basin = basins_[id];
				std::vector<int32_t> &cells = scratch_[basin.owner].cells;
				const int32_t own = int32_t(id) + 1;
				int32_t last = own;
				// Les cases noyées passent en tête de la liste du bassin.
				basin.drowned = 0;
				for (int64_t i = basin.from; i < basin.to; i++) {
					const int32_t cell = cells[i];
					if (height_[cell] > basin.water) {
						continue;
					}
					std::swap(cells[i], cells[basin.from + basin.drowned++]);
					for (int k = 0; k < 8; k++) {
						const int32_t other = cell + offset_[k];
						const int32_t label = label_[other];
						// Chaque paire est vue des deux côtés.
						if (label > own && label != last && height_[other] <= basins_[label - 1].water) {
							pairs.push_back({ own - 1, label - 1 });
							last = label;
						}
					}
				}
			}
		});
		groups_.resize(count);
		for (int32_t id = 0; id < count; id++) {
			groups_[id] = id;
		}
		for (const Scratch &scratch : scratch_) {
			for (const std::pair<int32_t, int32_t> &pair : scratch.pairs) {
				groups_[group_of(pair.first)] = group_of(pair.second);
			}
		}
		sorted_basins_.resize(count);
		for (int32_t id = 0; id < count; id++) {
			sorted_basins_[id] = { group_of(id), id };
		}
		std::sort(sorted_basins_.begin(), sorted_basins_.end());
		lakes_.clear();
		int32_t position = 0;
		for (int32_t i = 0; i < count; i++) {
			if (i == 0 || sorted_basins_[i].first != sorted_basins_[i - 1].first) {
				lakes_.push_back({ i, i, position, position });
			}
			Basin &basin = basins_[sorted_basins_[i].second];
			basin.position = position;
			position += int32_t(basin.drowned);
			lakes_.back().basins_to = i + 1;
			lakes_.back().to = position;
		}
		flooded_.assign(size_t(position), Flooded());
		workers_.chunks(count, 64, [&](int64_t from, int64_t to, int) {
			for (int64_t id = from; id < to; id++) {
				const Basin &basin = basins_[id];
				const int32_t *cells = scratch_[basin.owner].cells.data() + basin.from;
				for (int64_t i = 0; i < basin.drowned; i++) {
					label_[cells[i]] = -1 - basin.position - int32_t(i);
				}
			}
		});
		guard_all(label_);
	}

	void flood_lakes() {
		workers_.chunks(int64_t(lakes_.size()), 4, [&](int64_t from, int64_t to, int worker) {
			for (int64_t i = from; i < to; i++) {
				flood_lake(lakes_[i], scratch_[worker]);
			}
		});
	}

	// Priority-Flood du modèle, réduit aux cases noyées d'un groupe et aux cases
	// émergées ou exutoires qui les touchent.
	void flood_lake(const Lake &lake, Scratch &s) {
		s.keys.clear();
		for (int32_t i = lake.basins_from; i < lake.basins_to; i++) {
			const Basin &basin = basins_[sorted_basins_[i].second];
			const int32_t *cells = scratch_[basin.owner].cells.data() + basin.from;
			for (int64_t j = 0; j < basin.drowned; j++) {
				const int32_t cell = cells[j];
				s.keys.push_back(priority_key(height_[cell], cell));
				const int32_t row = row_of(cell);
				for (int k = 0; k < 8; k++) {
					const int32_t other = cell + offset_[k];
					if (!is_drowned(other)) {
						s.keys.push_back(priority_key(height_[other], wrap(other, row + DY[k])));
					}
				}
			}
		}
		sort_priority_keys(s.keys);
		s.pits.clear();
		size_t head = 0;
		size_t cursor = 0;
		int64_t source_key = 0;
		int32_t waiting = lake.to - lake.from;
		while (waiting > 0) {
			int32_t cell;
			float level;
			int64_t depth = 0;
			const bool source = head == s.pits.size();
			if (!source) {
				cell = s.pits[head++];
				const Flooded &node = flooded(cell);
				level = node.level;
				depth = node.rank;
			} else {
				s.pits.clear();
				head = 0;
				const int64_t key = s.keys[cursor++];
				cell = int32_t(key & 0xFFFFFFFFLL);
				// Une rive figure une fois par case noyée voisine.
				if (key == source_key && cursor > 1) {
					continue;
				}
				if (is_drowned(cell) && flooded(cell).state != QUEUED) {
					continue;
				}
				source_key = key;
				level = height_[cell];
			}
			const int32_t row = row_of(cell);
			for (int k = 0; k < 8; k++) {
				// Au-delà d'un pôle, il n'y a que des exutoires.
				if (row + DY[k] < 0 || row + DY[k] >= h_) {
					continue;
				}
				const int32_t position = -1 - label_[cell + offset_[k]];
				if (position < lake.from || position >= lake.to || flooded_[position].state != WAITING) {
					continue;
				}
				const int32_t other = wrap(cell + offset_[k], row + DY[k]);
				Flooded &node = flooded_[position];
				direction_[other] = uint8_t(k);
				waiting--;
				if (height_[other] <= level) {
					node.level = level;
					node.state = DONE;
					node.source_key = source_key;
					s.pits.push_back(other);
					// Une source peut ouvrir deux groupes. Dans la file unique du
					// modèle, l'ordre est celui de la distance à la source, puis de
					// la direction prise en la quittant, puis de la découverte.
					const int64_t start = source ? int64_t(k) << 32 : depth & (7LL << 32);
					node.rank = ((depth >> 35) + 1) << 35 | start | int64_t(s.pits.size());
				} else {
					node.state = QUEUED;
					node.source_key = priority_key(height_[other], other);
					node.rank = 0;
				}
			}
		}
	}

	// Case émergée dont la plus basse voisine est noyée : le récepteur est la
	// voisine dépilée la première (clé de la case qui a ouvert l'inondation, puis
	// rang dans celle-ci).
	void drain_shores(const Basin &basin) {
		const std::vector<int32_t> &cells = scratch_[basin.owner].cells;
		for (int64_t i = basin.from + basin.drowned; i < basin.to; i++) {
			const int32_t cell = cells[i];
			const int32_t row = row_of(cell);
			if (!is_drowned(cell + offset_[7 - direction_[cell]])) {
				continue;
			}
			int64_t best_key = std::numeric_limits<int64_t>::max();
			int64_t best_rank = 0;
			for (int k = 0; k < 8; k++) {
				const int32_t other = cell + offset_[k];
				int64_t source;
				int64_t rank = 0;
				if (is_drowned(other)) {
					const Flooded &node = flooded(other);
					source = node.source_key;
					rank = node.rank;
				} else {
					source = priority_key(height_[other], wrap(other, row + DY[k]));
				}
				if (source < best_key || (source == best_key && rank < best_rank)) {
					best_key = source;
					best_rank = rank;
					direction_[cell] = uint8_t(7 - k);
				}
			}
		}
	}

	// Aire drainée puis incision implicite, arbre par arbre.
	void incise() {
		const double ridge_power = pg_pow(p_.cell_area, p_.area_exponent);
		workers_.chunks(int64_t(outlets_.size()), 16, [&](int64_t from, int64_t to, int id) {
			Scratch &s = scratch_[id];
			s.cells.clear();
			s.parents.clear();
			s.rows.clear();
			for (int64_t i = from; i < to; i++) {
				s.stack.push_back({ outlets_[i], -1, row_of(outlets_[i]) });
				while (!s.stack.empty()) {
					const Pending node = s.stack.back();
					s.stack.pop_back();
					const int32_t position = int32_t(s.cells.size());
					s.cells.push_back(node.cell);
					s.parents.push_back(node.parent);
					s.rows.push_back(node.row);
					// De 7 à 0 sur la pile : la direction 0 est visitée d'abord.
					for (uint32_t donors = donors_[node.cell]; donors != 0;) {
						const int k = highest_bit_[donors];
						donors ^= 1u << k;
						const int32_t row = node.row + DY[k];
						s.stack.push_back({ wrap(node.cell + offset_[k], row), position, row });
					}
				}
			}
			const int64_t count = int64_t(s.cells.size());
			s.area.assign(count, p_.cell_area);
			for (int64_t i = count - 1; i >= 0; i--) {
				if (s.parents[i] >= 0) {
					s.area[s.parents[i]] += s.area[i];
				}
			}
			s.height.resize(count);
			for (int64_t i = 0; i < count; i++) {
				const int32_t cell = s.cells[i];
				const float before = height_[cell];
				s.height[i] = before;
				if (s.parents[i] < 0) {
					continue;
				}
				const double receiver_height = s.height[s.parents[i]];
				const double cell_height = before;
				if (cell_height <= receiver_height) {
					continue;
				}
				const double area = s.area[i];
				const double power = area == p_.cell_area ? ridge_power : s.powers.get(area);
				const double factor =
						erodibility_[cell] * power / distance_[int64_t(s.rows[i]) * 8 + direction_[cell]];
				const float after = float((cell_height + factor * receiver_height) / (1.0 + factor));
				s.height[i] = after;
				height_[cell] = after;
			}
		});
	}
};

int default_threads() {
	// Un fil par cœur physique (deux fils logiques par cœur en général).
	const int logical = int(std::thread::hardware_concurrency());
	return int(clampi(maxi(logical / 2, mini(logical, 4)), 1, 8));
}

} // namespace

int64_t fluvial_core(const FluvialParams &params, const float *heights, const float *bedrock, float *result) {
	const int threads = params.threads > 0 ? params.threads
			: params.width * params.height < 65536 ? 1
												   : default_threads();
	FluvialCore core(params, heights, bedrock, threads);
	const int64_t pops = core.run();
	core.store(heights, result);
	return pops;
}

} // namespace pg
