#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/compute/atmosphere_climat/climate_common.glslinc"

// ============================================================================
// CLIMATE MOISTURE - Transport d'humidité et précipitations (lot L10)
// ============================================================================
// Un pas de temps semi-lagrangien sur la grille grossière, répété jusqu'à
// l'état stationnaire (ping-pong state_in -> state_out). Grandeurs :
//   q : eau précipitable de la colonne (mm)
//   m : indice maritime (1 = air océanique, décroît sur les terres avec une
//       longueur de continentalité d'environ 1500 km terrestres)
//   P : précipitation (mm/jour)
// Sources et puits :
//   - évaporation océanique vers une humidité relative cible, plus forte sur
//     une mer chaude (Clausius-Clapeyron) ;
//   - précipitation de fond q / tau modulée par l'humidité relative et la
//     vitesse verticale de grande échelle (ZCIT humide, subsidence
//     subtropicale sèche) ;
//   - soulèvement orographique : une colonne qui monte de dz mètres
//     condense la fraction 1 - exp(-dz / 2500 m) de son eau (échelle de
//     hauteur de la vapeur), d'où pluies au vent et ombre pluviométrique,
//     atténuée quand l'air est loin de son niveau de condensation ;
//   - sursaturation (air refroidi en altitude ou vers les pôles) ;
//   - recyclage par l'évapotranspiration continentale (fraction ET / P de
//     la courbe de Budyko, 40 à 95 % de la pluie selon l'aridité).
// Sortie : R = q, G = m, B = niveau de soulèvement de la colonne (m),
// A = somme de P (mm/jour) sur les dernières itérations (moyenne calculée
// par le shader de précipitation).
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D coarse_geo;
layout(set = 0, binding = 1, rgba32f) uniform readonly image2D coarse_wind;
layout(set = 0, binding = 2, rgba32f) uniform readonly image2D state_in;
layout(set = 0, binding = 3, rgba32f) uniform writeonly image2D state_out;

struct ZonalBand {
    float temperature;
    float seasonal_forcing;
    float albedo;
    float _pad;
};

layout(set = 1, binding = 0, std430) readonly buffer ZonalProfile {
    uint band_count;
    float olr_b;
    float hadley_deg;
    float ferrel_deg;
    ZonalBand bands[];
};

layout(push_constant, std430) uniform Params {
    uint coarse_width;
    uint coarse_height;
    uint iteration;
    uint accumulate_from;   // itération à partir de laquelle P est cumulé
    float dt_seconds;
    float target_humidity;  // humidité relative visée au-dessus des océans
    float evaporation_scale;
    float temperature_offset; // décalage global (°C) appliqué au profil zonal
} params;

const float TAU_EVAPORATION_S = 0.9 * 86400.0;
const float TAU_PRECIPITATION_S = 4.0 * 86400.0;
const float CONTINENTALITY_LENGTH_M = 1.5e6;
const float VAPOUR_SCALE_HEIGHT_M = 2500.0;
// Baisse relative de la saturation par mètre de soulèvement adiabatique sec
// (0,064 / °C × 9,8 °C/km) et longueur d'atténuation du soulèvement efficace :
// un relief n'est pleinement efficace que s'il dépasse le niveau de
// condensation de la colonne.
const float LCL_SATURATION_PER_M = 6.3e-4;
const float LCL_DAMPING_M = 800.0;
// Évapotranspiration potentielle (mm/an) à 25 °C et paramètre de la courbe
// de Fu (Budyko) ; part de l'ET qui retourne à la même colonne d'air.
const float PET_25C_MM = 1400.0;
const float FU_OMEGA = 2.6;
const float LAND_RECYCLING_MIN = 0.40;
const float LAND_RECYCLING_MAX = 0.95;
// Énergie disponible pour l'évaporation océanique (mm/an) : le rayonnement net
// borne le flux de chaleur latente quelle que soit la sécheresse de l'air.
// Plafond asymptotique : ~3100 mm/an à 27 °C, ~1900 à 15 °C, ~650 à 0 °C.
const float OCEAN_ENERGY_LIMIT_30C_MM = 3400.0;
// Part de l'eau condensée par le soulèvement qui atteint le sol : écoulement
// bloqué ou dévié, gouttes réévaporées, eau emportée au-delà de la crête. Les
// taux d'assèchement mesurés sur les grandes chaînes sont de 10 à 40 %.
const float OROGRAPHIC_EFFICIENCY = 0.30;
// Diffusivité des tourbillons transitoires (m²/s) : transport méridien de
// l'humidité par les perturbations des latitudes moyennes (Terre ~1e6).
const float EDDY_DIFFUSIVITY = 2.2e6;
const float EDDY_SAMPLE_DISTANCE_M = 5.0e5;

vec4 sampleBilinear(vec2 pos) {
    // pos en cellules continues (centre = +0.5) ; enroulement en longitude.
    int w = int(params.coarse_width);
    int h = int(params.coarse_height);
    vec2 p = pos - vec2(0.5);
    ivec2 i0 = ivec2(floor(p));
    vec2 f = p - vec2(i0);
    int x0 = ((i0.x % w) + w) % w;
    int x1 = (x0 + 1) % w;
    int y0 = clamp(i0.y, 0, h - 1);
    int y1 = clamp(i0.y + 1, 0, h - 1);
    vec4 a = imageLoad(state_in, ivec2(x0, y0));
    vec4 b = imageLoad(state_in, ivec2(x1, y0));
    vec4 c = imageLoad(state_in, ivec2(x0, y1));
    vec4 d = imageLoad(state_in, ivec2(x1, y1));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

float zonalTemperature(float sin_lat) {
    float pos = pgc_band_position(sin_lat, band_count);
    uint i0 = uint(floor(pos));
    uint i1 = min(i0 + 1u, band_count - 1u);
    return mix(bands[i0].temperature, bands[i1].temperature, pos - float(i0));
}

// Fraction ET / P de la pluie rendue à l'air par les terres (Fu 1981) :
// ET / P = 1 + phi - (1 + phi^w)^(1/w), phi = PET / P.
float landRecycling(float temperature_c, float rain_mm_year) {
    float pet = PET_25C_MM * pow(clamp((temperature_c + 5.0) / 30.0, 0.0, 1.4), 1.5);
    float phi = pet / max(rain_mm_year, 1.0);
    float et_ratio = 1.0 + phi - pow(1.0 + pow(phi, FU_OMEGA), 1.0 / FU_OMEGA);
    // L'évapotranspiration ne dépasse jamais l'énergie disponible (phi) : sans
    // cette borne, une région très arrosée se réalimentait elle-même sans fin.
    return min(clamp(et_ratio, LAND_RECYCLING_MIN, LAND_RECYCLING_MAX), phi);
}

void main() {
    ivec2 c = ivec2(gl_GlobalInvocationID.xy);
    uint w = params.coarse_width;
    uint h = params.coarse_height;
    if (c.x >= int(w) || c.y >= int(h)) {
        return;
    }
    vec4 geo = imageLoad(coarse_geo, c);
    vec4 wind = imageLoad(coarse_wind, c);
    float ocean = geo.g;
    float temperature = zonalTemperature(pg_cell_sin_latitude(c, w, h))
        + params.temperature_offset
        + PGC_LAPSE_RATE * geo.r
        + wind.a;
    float qs = pgc_saturation_mm(temperature);

    // Point de départ de la trajectoire (repère terrestre de référence).
    vec3 n = pg_cell_unit_vector(c, w, h);
    vec2 uv = wind.rg;
    float speed = length(uv);
    vec4 upstream;
    if (params.iteration == 0u) {
        float q0 = qs * mix(0.4, params.target_humidity, ocean);
        upstream = vec4(q0, ocean, geo.r, 0.0);
    } else if (speed > 1e-4) {
        vec3 dir = (pg_east_at(n) * uv.x + pg_north_at(n) * uv.y) / speed;
        float angle = speed * params.dt_seconds / (PGC_ATMOSPHERE_REFERENCE_RADIUS_KM * 1000.0);
        vec3 departure = n * cos(angle) - dir * sin(angle);
        vec2 pos = pg_unit_vector_to_pos(departure, w, h);
        upstream = sampleBilinear(pos);
    } else {
        upstream = imageLoad(state_in, c);
    }
    float q = max(upstream.r, 0.0);
    // Diffusion turbulente : relaxation vers la moyenne d'un anneau de 4
    // points à 500 km (stable tant que 4 K dt / r² < 1).
    float ring_ocean = ocean;
    if (params.iteration > 0u) {
        ring_ocean = 0.0;
        vec3 east = pg_east_at(n);
        vec3 north = pg_north_at(n);
        float ring_angle = EDDY_SAMPLE_DISTANCE_M / (PGC_ATMOSPHERE_REFERENCE_RADIUS_KM * 1000.0);
        float ring = 0.0;
        for (int k = 0; k < 4; k++) {
            vec3 d = (k == 0) ? east : (k == 1) ? -east : (k == 2) ? north : -north;
            vec3 v = n * cos(ring_angle) + d * sin(ring_angle);
            vec2 ring_pos = pg_unit_vector_to_pos(v, w, h);
            ring += sampleBilinear(ring_pos).r;
            ring_ocean += imageLoad(coarse_geo, pg_wrap_cell(ivec2(floor(ring_pos)), w, h)).g;
        }
        ring *= 0.25;
        ring_ocean *= 0.25;
        float alpha = clamp(4.0 * EDDY_DIFFUSIVITY * params.dt_seconds
            / (EDDY_SAMPLE_DISTANCE_M * EDDY_SAMPLE_DISTANCE_M), 0.0, 0.5);
        // Seule la part de colonne située au-dessus du relief s'échange : l'air
        // humide des plaines voisines ne « pompe » pas de pluie sur un plateau.
        q = mix(q, clamp(ring, 0.0, max(qs, q)), alpha);
    }
    float m = upstream.g;
    float accumulated = params.iteration == 0u ? 0.0 : imageLoad(state_in, c).a;
    float dt = params.dt_seconds;

    // --- Indice maritime -------------------------------------------------
    float decay = exp(-max(speed, 3.0) * dt / CONTINENTALITY_LENGTH_M);
    m = mix(m * decay, 1.0, ocean);

    // --- Évaporation océanique -------------------------------------------
    float target = params.target_humidity * qs;
    // Les dépressions intérieures isolées (futurs lacs) évaporent bien moins
    // qu'un océan ouvert : leur fetch est court et leur surface limitée.
    float open_water = ocean * mix(0.3, 1.0, smoothstep(0.2, 0.6, ring_ocean));
    float evaporation = open_water * max(target - q, 0.0) * params.evaporation_scale
        * (dt / TAU_EVAPORATION_S);
    float energy_limit = OCEAN_ENERGY_LIMIT_30C_MM
        * pow(clamp((temperature + 10.0) / 40.0, 0.0, 1.2), 1.2)
        * dt / (86400.0 * 365.25);
    evaporation = energy_limit > 0.0
        ? energy_limit * (1.0 - exp(-evaporation / energy_limit)) : 0.0;
    q += evaporation;

    // --- Précipitations ---------------------------------------------------
    float rh = q / max(qs, 1e-3);
    float ascent = wind.b;
    // Une mer froide (upwelling) stabilise la basse atmosphère : brouillards
    // côtiers mais peu de pluie (Atacama, Namib).
    float stability = smoothstep(0.0, -3.0, wind.a) * ocean;
    float dynamics = (ascent > 0.0 ? 1.0 + 1.6 * ascent : max(0.25, 1.0 + 1.4 * ascent))
        * (1.0 - 0.6 * stability);
    float background = q * (dt / TAU_PRECIPITATION_S) * smoothstep(0.30, 1.0, rh) * dynamics;
    // Niveau atteint par la colonne : seule une montée au-dessus du niveau
    // déjà franchi condense (les petites ondulations du relief ne
    // « pompent » pas l'humidité) ; la colonne redescend de 1,5 km/jour.
    float parcel_level = upstream.b;
    float lift = max(geo.r - parcel_level, 0.0);
    parcel_level = max(geo.r, parcel_level - 1500.0 * dt / 86400.0);
    // Une colonne sèche doit d'abord monter jusqu'à son niveau de
    // condensation : refroidie de ~9,8 °C/km, sa saturation baisse de
    // ~0,63 par km (Clausius-Clapeyron), d'où z_lcl ≈ ln(1 / HR) / 0,63 km.
    // Les collines d'un désert (HR ~ 0,3, z_lcl ~ 2 km) ne font donc pas
    // pleuvoir ; un versant humide (HR ~ 0,8, z_lcl ~ 350 m) si.
    float lcl_m = log(1.0 / clamp(rh, 0.05, 1.0)) / LCL_SATURATION_PER_M;
    float lcl_factor = exp(-lcl_m / LCL_DAMPING_M);
    float orographic = q * (1.0 - exp(-lift / VAPOUR_SCALE_HEIGHT_M)) * lcl_factor
        * OROGRAPHIC_EFFICIENCY;
    float rain = min(background + orographic, q);
    float remaining = q - rain;
    float condensation = max(remaining - qs, 0.0);
    // Sursaturation : par refroidissement lent, tout tombe ; quand c'est le
    // relief qui force l'air à monter, l'excédent est surtout dévié.
    float forced = smoothstep(0.0, 300.0, lift);
    rain += condensation * mix(1.0, OROGRAPHIC_EFFICIENCY, forced);
    float diverted = condensation * forced * (1.0 - OROGRAPHIC_EFFICIENCY);
    // Recyclage continental : l'évapotranspiration des terres rend à l'air
    // une fraction ET / P de la pluie, donnée par la courbe de Budyko (Fu)
    // selon l'aridité PET / P. Climat chaud et sec : presque toute la pluie
    // repart ; climat froid ou très humide : une bonne part ruisselle.
    float rain_mm_year = rain * 86400.0 * 365.25 / dt;
    float recycled = rain * landRecycling(temperature, rain_mm_year) * (1.0 - ocean);
    q = max(q - rain - diverted + recycled, 0.0);

    float rain_mm_day = rain * 86400.0 / dt;
    if (params.iteration >= params.accumulate_from) {
        accumulated += rain_mm_day;
    }
    imageStore(state_out, c, vec4(q, m, parcel_level, accumulated));
}
