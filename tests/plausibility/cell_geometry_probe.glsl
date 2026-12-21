#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// Sonde de test : écrit, pour chaque cellule, ce que planet_geometry.glslinc
// calcule (vecteur unitaire, latitude, dimensions physiques, forme et décalage
// isotrope), afin de le comparer à PGPlanetGridContract côté GDScript.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0, std430) restrict writeonly buffer Probe {
    float values[];
} probe;

layout(push_constant, std430) uniform Params {
    uint width;
    uint height;
    float radius_km;
    float padding;
} params;

const uint STRIDE = 10u;

void main() {
    ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
    if (cell.x >= int(params.width) || cell.y >= int(params.height)) {
        return;
    }
    uint base = (uint(cell.y) * params.width + uint(cell.x)) * STRIDE;
    vec3 n = pg_cell_unit_vector(cell, params.width, params.height);
    vec2 size_km = pg_cell_size_km(cell, params.width, params.height, params.radius_km);
    vec2 shape = pg_cell_shape(cell, params.width, params.height);
    probe.values[base + 0u] = n.x;
    probe.values[base + 1u] = n.y;
    probe.values[base + 2u] = n.z;
    probe.values[base + 3u] = pg_cell_longitude(cell, params.width, params.height);
    probe.values[base + 4u] = pg_cell_latitude(cell, params.width, params.height);
    probe.values[base + 5u] = size_km.x;
    probe.values[base + 6u] = size_km.y;
    probe.values[base + 7u] = shape.x * shape.y;
    // Distance physique (km) couverte par un décalage isotrope de 4 largeurs
    // équatoriales vers l'est puis vers le sud : doit être identique.
    vec2 east = pg_isotropic_offset_f(cell, vec2(4.0, 0.0), params.width, params.height);
    vec2 south = pg_isotropic_offset_f(cell, vec2(0.0, 4.0), params.width, params.height);
    probe.values[base + 8u] = east.x * size_km.x;
    probe.values[base + 9u] = south.y * size_km.y;
}
