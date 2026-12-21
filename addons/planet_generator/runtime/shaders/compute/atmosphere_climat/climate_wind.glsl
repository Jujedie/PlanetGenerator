#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/climate_common.glslinc"

// ============================================================================
// CLIMATE WIND - Vent de surface sur la grille grossière (lot L10)
// ============================================================================
// Circulation à trois cellules dont la largeur dépend de la rotation (bords
// de Hadley et de Ferrel fournis par PGClimateModel), freinée sur les terres
// et contournant les reliefs (blocage de la composante montante).
// Sortie coarse_wind : R = u (m/s, vers l'est), G = v (m/s, vers le nord),
//                      B = ascendance de grande échelle (cm/s),
//                      A = anomalie thermique des courants océaniques (°C).
// Courants : dans les gyres subtropicaux, la façade est des océans (côtes
// ouest des continents) est froide (upwelling, Californie, Benguela), la
// façade ouest est chaude (Gulf Stream, Kuroshio) ; aux latitudes subpolaires
// le motif s'inverse (dérive nord-atlantique douce, Labrador froid).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D coarse_geo;
layout(set = 0, binding = 1, rgba32f) uniform writeonly image2D coarse_wind;

layout(push_constant, std430) uniform Params {
    uint coarse_width;
    uint coarse_height;
    float hadley_deg;
    float ferrel_deg;
    float radius_km;
    float wind_scale;   // 0 sans atmosphère
    float obliquity_deg; // migration saisonnière de la ZCIT
    float _pad1;
} params;

// Amplitude de la migration saisonnière de la circulation tropicale, en
// fraction de l'obliquité (Terre : ZCIT ~5° sur les océans, 10-15° sur les
// continents de mousson).
const float ITCZ_MIGRATION_OCEAN = 0.25;
const float ITCZ_MIGRATION_LAND = 0.55;
const int ITCZ_SEASON_SAMPLES = 8;

float landAt(vec3 n, vec3 dir, float distance_km) {
    float angle = distance_km / PGC_ATMOSPHERE_REFERENCE_RADIUS_KM;
    vec3 v = n * cos(angle) + dir * sin(angle);
    vec2 pos = pg_unit_vector_to_pos(v, params.coarse_width, params.coarse_height);
    ivec2 c = pg_wrap_cell(ivec2(floor(pos)), params.coarse_width, params.coarse_height);
    return 1.0 - imageLoad(coarse_geo, c).g;
}

// Proximité (0-1) d'une terre dans la direction `dir` (jusqu'à ~2500 km).
float landProximity(vec3 n, vec3 dir) {
    const float D[5] = float[5](250.0, 600.0, 1100.0, 1700.0, 2500.0);
    float best = 0.0;
    for (int i = 0; i < 5; i++) {
        best = max(best, smoothstep(0.3, 0.8, landAt(n, dir, D[i])) * (1.0 - float(i) * 0.15));
    }
    return best;
}

float heightAt(ivec2 c) {
    return imageLoad(coarse_geo, pg_wrap_cell(c, params.coarse_width, params.coarse_height)).r;
}

void main() {
    ivec2 c = ivec2(gl_GlobalInvocationID.xy);
    uint w = params.coarse_width;
    uint h = params.coarse_height;
    if (c.x >= int(w) || c.y >= int(h)) {
        return;
    }
    float lat = pg_cell_latitude(c, w, h);
    float abs_lat_deg = degrees(abs(lat));
    float hemisphere = lat >= 0.0 ? 1.0 : -1.0;
    vec2 zonal = pgc_zonal_wind(abs_lat_deg, params.hadley_deg, params.ferrel_deg);
    // Près du pôle, la composante méridienne s'annule (le pôle est un point).
    vec2 wind = vec2(zonal.x, zonal.y * hemisphere) * smoothstep(90.0, 86.0, abs_lat_deg);

    vec4 geo = imageLoad(coarse_geo, c);
    float land = 1.0 - geo.g;
    // Frottement : vent de surface plus faible sur les continents.
    wind *= mix(1.0, 0.7, land);

    // Gradient de relief (m/km) à l'échelle de la cellule grossière.
    vec2 size_km = pg_cell_size_km(c, w, h, params.radius_km);
    float dhdx = (heightAt(c + ivec2(1, 0)) - heightAt(c - ivec2(1, 0))) / (2.0 * size_km.x);
    float dhdy = (heightAt(c - ivec2(0, 1)) - heightAt(c + ivec2(0, 1))) / (2.0 * size_km.y);
    vec2 grad = vec2(dhdx, dhdy);
    float grad_len = length(grad);
    if (grad_len > 1e-6) {
        vec2 n = grad / grad_len;
        float upslope = dot(wind, n);
        // Une chaîne de 2 à 3 km dévie l'essentiel du flux qui la remonte.
        float relief = max(geo.b, geo.r);
        float blocking = smoothstep(800.0, 3500.0, relief) * clamp(grad_len * 0.15, 0.0, 1.0);
        if (upslope > 0.0) {
            wind -= n * upslope * blocking;
        }
    }
    wind *= params.wind_scale;
    // Moyenne annuelle de l'ascendance : la ZCIT et les cellules de Hadley
    // suivent le soleil, nettement plus sur les continents (moussons) que
    // sur les océans. Sans cela, la bande pluvieuse équatoriale des terres
    // serait celle d'un équinoxe perpétuel (savanes et moussons absentes).
    float migration_deg = params.obliquity_deg * mix(ITCZ_MIGRATION_OCEAN, ITCZ_MIGRATION_LAND, land);
    float signed_lat_deg = degrees(lat);
    float ascent = 0.0;
    for (int k = 0; k < ITCZ_SEASON_SAMPLES; k++) {
        float phase = (float(k) + 0.5) * (PG_TAU / float(ITCZ_SEASON_SAMPLES));
        float shifted = abs(signed_lat_deg - migration_deg * sin(phase));
        ascent += pgc_zonal_ascent(min(shifted, 90.0), params.hadley_deg, params.ferrel_deg);
    }
    ascent *= params.wind_scale / float(ITCZ_SEASON_SAMPLES);

    // --- Courants océaniques ------------------------------------------------
    vec3 n = pg_cell_unit_vector(c, w, h);
    vec3 east = pg_east_at(n);
    float land_east = landProximity(n, east);   // océan bordé à l'est : façade est du bassin
    float land_west = landProximity(n, -east);  // océan bordé à l'ouest : façade ouest
    float hd = max(params.hadley_deg, 8.0);
    float subtropical = exp(-pow((abs_lat_deg - 0.8 * hd) / (0.45 * hd), 2.0));
    float subpolar = params.ferrel_deg < 89.0
        ? exp(-pow((abs_lat_deg - 0.5 * (hd + params.ferrel_deg) - 5.0) / 10.0, 2.0))
        : 0.0;
    float current = subtropical * (2.5 * land_west - 4.0 * land_east)
        + subpolar * (3.0 * land_east - 3.0 * land_west);
    current *= mix(0.35, 1.0, geo.g) * params.wind_scale;
    imageStore(coarse_wind, c, vec4(wind, ascent, current));
}
