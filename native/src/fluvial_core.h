// Cœur de calcul de l'érosion fluviale (FastScape et diffusion de versant),
// sans type Godot. Mêmes altitudes, au bit près, que PGFluvialErosion.erode(),
// quel que soit le nombre de fils : voir fluvial_core.cpp.
#pragma once

#include <cstdint>
#include <vector>

namespace pg {

struct FluvialParams {
	int64_t width = 0;
	int64_t height = 0;
	const double *row_dx_m = nullptr;
	const double *row_dy_m = nullptr;
	float sea_level = 0.0f;
	double cell_area = 1.0;
	double erodibility = 0.0;
	double area_exponent = 0.45;
	double duration = 0.0;
	int64_t steps = 0;
	double kappa = 0.0;
	double contrast = 0.0;
	int64_t polar_rows = 1;
	// Vitesse de soulèvement par case (m/an) ; nul = croissance depuis le relief.
	const float *uplift = nullptr;
	// 0 = choix selon le processeur.
	int threads = 0;
};

// Érode `heights` (width × height) et écrit les altitudes finales, océan
// compris, dans `result`. Renvoie le nombre de cases dépilées par le
// Priority-Flood de référence.
int64_t fluvial_core(const FluvialParams &params, const float *heights, const float *bedrock, float *result);

} // namespace pg
