#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"
#include "res://addons/planet_generator/runtime/shaders/common/dry_geology.glslinc"

// ============================================================================
// PHYSICAL CRATERING SHADER
// ============================================================================
// Crater centres and radii are generated once in physical units by the CPU.
// The shader evaluates them on the unit sphere of the grid contract, so size no
// longer depends on texture resolution or on the overall map dimensions.
//
// Morphology includes:
// - physically fixed radius in kilometres
// - small-crater-heavy size distribution (built on CPU)
// - simple/complex crater transition controlled by surface gravity
// - continuous cavity + raised rim + ejecta blanket
// - central peaks only for genuinely complex craters
// - age/degradation variation (old craters are shallower and have weak ejecta)
// - rare mild ellipticity for grazing impacts
// - subtle non-circular rim degradation without stamped sinusoidal rings
// - uniform crater-centre distribution on the sphere
// - on dry worlds (types 3 and 5): younger craters erase older ones, fresh
//   ejecta rays, and permanently shadowed floors near the poles
//
// Craters are listed per band of 16 rows, so the cost follows the craters
// within reach instead of the whole population.
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform image2D geo_texture;

layout(push_constant, std430) uniform CrateringParams {
    uint seed;
    uint width;
    uint height;
    uint num_craters;
    float depth_ratio;
    float rim_height_ratio;
    float ejecta_extent;
    float ejecta_decay;
    float azimuth_variation;
    float meters_per_pixel_x;
    float meters_per_pixel_y;
    float complex_transition_diameter_km;
    uint dry;                  // 1 : monde sans vie (types 3 et 5)
    float max_sun_tilt;        // obliquité (rad) ; < 0 : pas de pièges froids
    float pad0;
    float pad1;
} params;

struct CraterData {
    // A: center_x_px, center_y_px, radius_km, degradation_age [0 fresh, 1 old]
    vec4 a;
    // B: minor/major axis ratio, rotation, rim phase, morphology random
    vec4 b;
    // C: cos(latitude) metric scale, unit vector of the centre (x, y, z)
    vec4 c;
};

layout(set = 1, binding = 0, std430) readonly buffer CraterBuffer {
    CraterData craters[];
} crater_buffer;

// row_bands[b] à row_bands[b + 1] : plage des indices de cratères de la bande b.
layout(set = 1, binding = 1, std430) readonly buffer CraterBands {
    uint row_bands[];
};

const float RAY_FRESH_AGE = 0.10;
const float RAY_EXTENT = 6.0;

const float PI = 3.14159265359;
const float EPSILON = 1e-5;

// Offset (east, north) in metres in the crater's tangent plane, from the
// shared grid contract (Lambert cylindrical equal-area). Working on the unit
// sphere keeps craters physically circular at every latitude, including
// across the poles and the 0/360 seam.
vec2 physicalOffsetMeters(vec3 p, CraterData crater) {
    vec3 c = crater.c.yzw;
    float radius_m = params.meters_per_pixel_x * float(params.width) / PG_TAU;
    // Far hemisphere: the tangent projection would fold back onto the crater.
    if (dot(p, c) <= 0.0) {
        return vec2(1e18);
    }
    vec3 d = p - c;
    return vec2(dot(d, pg_east_at(c)), dot(d, pg_north_at(c))) * radius_m;
}

vec2 rotateIntoCraterFrame(vec2 offset_m, float rotation) {
    float c = cos(rotation);
    float s = sin(rotation);
    return vec2(
        c * offset_m.x + s * offset_m.y,
        -s * offset_m.x + c * offset_m.y
    );
}

// x : dénivelé (m), y : roche mise à nu, z : distance en rayons, w : rempart (m).
vec4 craterProfile(vec3 pixel_point, CraterData crater) {
    float radius_m = max(crater.a.z * 1000.0, 1.0);
    float age = clamp(crater.a.w, 0.0, 1.0);
    float freshness = 1.0 - age;

    vec2 physical_offset = physicalOffsetMeters(pixel_point, crater);
    float conservative_distance = length(physical_offset);
    if (conservative_distance > radius_m * params.ejecta_extent) {
        return vec4(0.0, 0.0, 1e6, 0.0);
    }

    vec2 local = rotateIntoCraterFrame(physical_offset, crater.b.y);
    float axis_ratio = clamp(crater.b.x, 0.72, 1.0);
    local.y /= axis_ratio;

    float angle = atan(local.y, local.x);
    float normalized = length(local) / radius_m;

    // Fresh craters remain almost circular. Older rims acquire a few percent
    // of low-frequency degradation, avoiding the perfectly stamped look.
    float rim_irregularity = params.azimuth_variation * mix(0.015, 0.065, age);
    float shape_wave =
        sin(angle * 2.0 + crater.b.z) * 0.50 +
        sin(angle * 3.0 - crater.b.z * 0.73) * 0.30 +
        sin(angle * 5.0 + crater.b.z * 1.31) * 0.20;
    float effective_radius_scale = max(0.88, 1.0 + rim_irregularity * shape_wave);
    float x = normalized / effective_radius_scale;

    if (x > params.ejecta_extent) {
        return vec4(0.0, 0.0, 1e6, 0.0);
    }

    float diameter_km = crater.a.z * 2.0;
    float transition_km = max(params.complex_transition_diameter_km, 0.1);
    float complex_factor = smoothstep(transition_km * 0.85, transition_km * 1.35, diameter_km);

    // Complex craters are shallower relative to radius. Age and random impact
    // variability then reduce the preserved relief further.
    float random_depth = mix(0.86, 1.14, crater.b.w);
    float effective_depth_ratio = params.depth_ratio * mix(1.0, 0.56, complex_factor);
    float depth_m = radius_m * effective_depth_ratio * random_depth * mix(1.0, 0.48, age);
    float rim_height_m = depth_m * params.rim_height_ratio * mix(1.0, 0.28, age);

    float delta_height = 0.0;
    float delta_bedrock = 0.0;

    // One continuous rim, evaluated on both sides of x=1. Fresh rims are sharp;
    // old rims broaden and collapse.
    float rim_width = mix(0.055, 0.145, age);
    float rim = exp(-pow((x - 1.0) / max(rim_width, EPSILON), 2.0));
    delta_height += rim_height_m * rim;

    if (x < 1.0) {
        // Simple crater: rounded excavation bowl with steepening wall.
        float simple_cavity = -depth_m * pow(max(1.0 - x * x, 0.0), 1.18);

        // Complex crater: broad flatter floor and terraced inner wall. Blend is
        // gravity-dependent via the physical transition diameter.
        float complex_floor = -depth_m * 0.72 * (1.0 - smoothstep(0.42, 1.0, x));
        float terrace = complex_factor * depth_m * 0.055 * freshness *
            exp(-pow((x - 0.68) / 0.075, 2.0));
        float cavity = mix(simple_cavity, complex_floor, complex_factor) + terrace;

        // Degraded craters collect infill, especially near their floor.
        float infill = depth_m * 0.16 * age * age * (1.0 - smoothstep(0.15, 0.78, x));
        delta_height += cavity + infill;

        // Central peaks are restricted to complex craters and are progressively
        // subdued by degradation. On low-gravity small bodies the transition is
        // large, so ordinary craters correctly remain simple bowls.
        float peak_width = mix(0.10, 0.17, clamp(complex_factor, 0.0, 1.0));
        float peak = depth_m * mix(0.18, 0.30, crater.b.w) * complex_factor *
            mix(1.0, 0.45, age) * exp(-pow(x / peak_width, 2.0));
        delta_height += peak;

        // Bedrock exposure belongs on the excavated wall, not uniformly across
        // the entire crater floor.
        float wall_band = smoothstep(0.28, 0.62, x) * (1.0 - smoothstep(0.82, 0.98, x));
        delta_bedrock = 0.30 * wall_band * mix(1.0, 0.42, age);
    } else {
        // Thin ejecta blanket. It decays approximately as r^-3 and fades with
        // crater age, so old craters do not retain conspicuous radial rings.
        float ejecta_span = max(params.ejecta_extent - 1.0, 0.05);
        float ejecta_t = clamp((x - 1.0) / ejecta_span, 0.0, 1.0);
        float radial_decay = pow(max(x, 1.0), -3.0);
        float terminal_fade = 1.0 - smoothstep(0.72, 1.0, ejecta_t);
        float age_strength = freshness * freshness;

        // Low-amplitude, non-uniform ray texture only on relatively fresh ejecta.
        float ray_mix = sin(angle * 7.0 + crater.b.z) * sin(angle * 11.0 - crater.b.z * 0.61);
        float ray_factor = 1.0 + 0.12 * freshness * ray_mix;
        float ejecta = rim_height_m * 0.34 * age_strength * radial_decay * terminal_fade * ray_factor;
        ejecta *= exp(-params.ejecta_decay * ejecta_t * 0.35);
        delta_height += ejecta;

        delta_bedrock = 0.035 * age_strength * terminal_fade;
    }

    return vec4(delta_height, delta_bedrock, x, rim_height_m);
}

// Bruit périodique en angle : traînées d'éjectas d'épaisseurs inégales.
float raySpokes(float angle, float lobes, float phase) {
    float t = fract(angle / PG_TAU + 0.5) * lobes;
    float i = floor(t);
    float f = smoothstep(0.0, 1.0, t - i);
    float a = fract(sin((i + phase) * 78.233) * 43758.5453);
    float b = fract(sin((mod(i + 1.0, lobes) + phase) * 78.233) * 43758.5453);
    return mix(a, b, f);
}

// Éclat des éjectas d'un cratère récent (Tycho, Copernic), de 0 à 1.
float craterRays(vec3 pixel_point, CraterData crater) {
    float age = crater.a.w;
    if (age > RAY_FRESH_AGE) return 0.0;
    vec2 offset = physicalOffsetMeters(pixel_point, crater) / max(crater.a.z * 1000.0, 1.0);
    float x = length(offset);
    if (x > RAY_EXTENT) return 0.0;
    float angle = atan(offset.y, offset.x);
    float spokes = 0.45 * raySpokes(angle, 29.0, floor(crater.b.z * 10.0)) + 0.55 * raySpokes(angle, 83.0, floor(crater.b.z * 23.0));
    float halo = 1.0 - smoothstep(1.0, 2.2, x);
    float streaks = smoothstep(0.55, 0.85, spokes) * (1.0 - smoothstep(1.5, RAY_EXTENT, x));
    return max(halo, streaks) * (1.0 - age / RAY_FRESH_AGE * 0.5);
}

// Vrai si le soleil n'éclaire jamais ce point du cratère. Pour chaque azimut,
// la hauteur maximale du soleil au solstice est comparée à celle du rempart.
bool permanentShadow(vec3 p, CraterData crater, float floor_height, float rim_height) {
    float sin_lat = abs(p.y);
    if (params.max_sun_tilt < 0.0 || sin_lat < 0.80) return false;
    float cos_lat = sqrt(max(1.0 - sin_lat * sin_lat, 0.0));
    float radius_m = crater.a.z * 1000.0;
    float planet_m = params.meters_per_pixel_x * float(params.width) / PG_TAU;
    vec2 local = physicalOffsetMeters(p, crater) / radius_m;
    float inner = 1.0 - dot(local, local);
    if (inner <= 0.0) return false;
    vec3 poleward = pg_north_at(p) * sign(p.y);
    vec3 sideways = pg_east_at(p);
    vec3 c = crater.c.yzw;
    for (int k = 0; k < 16; k++) {
        float azimuth = (float(k) + 0.5) * PG_TAU / 16.0;   // depuis le pôle
        float toward_pole = cos_lat * cos(azimuth);
        float reach = length(vec2(sin_lat, toward_pole));
        float sun = asin(clamp(sin(params.max_sun_tilt) / reach, -1.0, 1.0)) - atan(toward_pole, sin_lat);
        if (sun <= 0.0) continue;
        vec3 heading = poleward * cos(azimuth) + sideways * sin(azimuth);
        vec2 dir = vec2(dot(heading, pg_east_at(c)), dot(heading, pg_north_at(c)));
        dir /= max(length(dir), 1e-6);
        float along = dot(local, dir);
        float span_m = (sqrt(along * along + inner) - along) * radius_m;
        float horizon = atan(rim_height - floor_height, max(span_m, 1.0)) - span_m / (2.0 * planet_m);
        if (horizon < sun) return false;
    }
    return true;
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (pixel.x >= int(params.width) || pixel.y >= int(params.height)) {
        return;
    }

    vec4 geo = imageLoad(geo_texture, pixel);
    vec3 pixel_point = pg_cell_unit_vector(pixel, params.width, params.height);

    float total_delta_height = 0.0;
    float exposed_bedrock = 0.0;

    uint units = dry_units(geo.b);
    float rays = 0.0;
    uint band = uint(pixel.y) / 16u;
    for (uint k = row_bands[band]; k < row_bands[band + 1u]; ++k) {
        CraterData crater = crater_buffer.craters[row_bands[k]];
        vec4 delta = craterProfile(pixel_point, crater);
        if (params.dry != 0u) {
            rays = max(rays, craterRays(pixel_point, crater));
            if (delta.z < 1.0) {
                // Cratères rangés du plus ancien au plus récent : l'impact
                // efface ce qui se trouvait là.
                float inside = 1.0 - smoothstep(0.70, 1.0, delta.z);
                total_delta_height *= 1.0 - 0.85 * inside;
                rays *= 1.0 - inside * step(RAY_FRESH_AGE, crater.a.w);
                units &= ~DRY_COLD_TRAP;
                if (crater.a.w < 0.62) units |= DRY_CRATER;
                if (permanentShadow(pixel_point, crater, delta.x, delta.w)) units |= DRY_COLD_TRAP;
            }
        }
        total_delta_height += delta.x;
        exposed_bedrock = max(exposed_bedrock, delta.y);
    }
    if (params.dry != 0u) {
        geo.b = dry_encode(units, rays);
    }

    geo.r += total_delta_height;
    geo.g = clamp(geo.g + exposed_bedrock, 0.0, 1.0);
    imageStore(geo_texture, pixel, geo);
}
