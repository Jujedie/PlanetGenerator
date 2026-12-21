#[compute]
#version 450

#include "res://addons/planet_generator/runtime/shaders/common/planet_geometry.glslinc"

// ============================================================================
// GAS GIANT TILE — fenêtre de la surface d'une géante à 1 km² par cellule
// ============================================================================
// Lot L16. Une géante de 70 000 km représente 350 000 × 175 000 cellules de
// 1 km² : on ne la génère jamais en entier. Un champ grossier (colorant
// advecté, calculé une fois par gas_giant_phase.gd sur une grille de
// quelques milliers de cellules) fixe la structure à grande échelle ; ce
// shader calcule le détail d'une fenêtre quelconque de la grille fine.
//
// Chaque cellule est une fonction pure de ses coordonnées globales (colonne,
// ligne), de la graine et du champ grossier : aucune lecture d'une cellule
// voisine, aucun état par tuile. Le résultat est donc identique quels que
// soient la taille de la fenêtre, l'ordre des requêtes et les tuiles voisines
// déjà calculées, et deux tuiles contiguës se raccordent sans couture. La
// couleur vient du même code que la carte entière (gas_giant_surface.glslinc),
// avec le détail fin du lot L16 (params.detail_gain > 0).
//
// Entrées :
// - dye_texture (RGBA32F) : colorant grossier (largeur/hauteur coarse_size)
// - params.width/height   : dimensions de la GRILLE FINE (1 km² par cellule)
// - tile.origin/size      : fenêtre demandée, en cellules de la grille fine
// Sortie :
// - tile_out (RGBA8) : couleurs de la fenêtre
// ============================================================================

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba32f) uniform readonly image2D dye_texture;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2D tile_out;

layout(set = 1, binding = 0, std140) uniform FinalParams {
    uint seed;
    uint width;
    uint height;
    uint vortex_count;
    float cylinder_radius;
    float avg_temperature;
    float band_count;
    float detail_gain;
    float polar_lat_n;
    float polar_lat_s;
    float padding1;
    float padding2;
    vec4 zone_color;
    vec4 belt_color;
    vec4 accent_color;
    vec4 haze_color;
} params;

layout(set = 1, binding = 1, std430) readonly buffer JetProfile {
    vec4 profile[];
};

struct Vortex {
    vec4 a;
    vec4 b;
};
layout(set = 1, binding = 2, std430) readonly buffer Vortices {
    Vortex vortices[];
};

layout(set = 1, binding = 3, std140) uniform TileParams {
    ivec2 origin;       // coin haut-gauche de la fenêtre (grille fine)
    ivec2 size;         // taille de la fenêtre
    ivec2 coarse_size;  // dimensions de la texture de colorant grossier
    ivec2 padding;
} tile;

#include "res://addons/planet_generator/runtime/shaders/common/gas_giant_surface.glslinc"

int wrap_x(int x, int w) { return ((x % w) + w) % w; }

// Colorant grossier au centre de la cellule fine (gx, gy) : les deux grilles
// sont des projections équivalentes de Lambert de même rapport 2:1, la
// correspondance est donc linéaire en colonne et en ligne. Bilinéaire avec
// raccord en longitude et bord en latitude, comme l'advection.
vec3 coarse_dye(int gx, int gy) {
    int fw = int(params.width);
    int fh = int(params.height);
    float cx = (float(gx) + 0.5) / float(fw) * float(tile.coarse_size.x) - 0.5;
    float cy = (float(gy) + 0.5) / float(fh) * float(tile.coarse_size.y) - 0.5;
    float fx = floor(cx);
    float fy = floor(cy);
    float tx = cx - fx;
    float ty = cy - fy;
    int x0 = wrap_x(int(fx), tile.coarse_size.x);
    int x1 = wrap_x(int(fx) + 1, tile.coarse_size.x);
    int y0 = clamp(int(fy), 0, tile.coarse_size.y - 1);
    int y1 = clamp(int(fy) + 1, 0, tile.coarse_size.y - 1);
    vec3 c00 = imageLoad(dye_texture, ivec2(x0, y0)).rgb;
    vec3 c10 = imageLoad(dye_texture, ivec2(x1, y0)).rgb;
    vec3 c01 = imageLoad(dye_texture, ivec2(x0, y1)).rgb;
    vec3 c11 = imageLoad(dye_texture, ivec2(x1, y1)).rgb;
    return mix(mix(c00, c10, tx), mix(c01, c11, tx), ty);
}

void main() {
    ivec2 local = ivec2(gl_GlobalInvocationID.xy);
    if (local.x >= tile.size.x || local.y >= tile.size.y) return;

    int fw = int(params.width);
    int fh = int(params.height);
    ivec2 cell = tile.origin + local;
    int gx = wrap_x(cell.x, fw);
    int gy = clamp(cell.y, 0, fh - 1);

    // Longitude et sinus de la latitude du centre de la cellule, calculés à
    // partir des indices entiers globaux : sin(lat) = (h - 2·gy - 1) / h est
    // exact jusqu'aux pôles, où 1 - sin(lat) vaut quelques 1/h.
    float lon = (float(gx) + 0.5) / float(fw) * PG_TAU - PG_PI;
    float sin_lat = float(fh - 2 * gy - 1) / float(fh);
    float lat = asin(clamp(sin_lat, -1.0, 1.0));
    float cell_rad = PG_TAU / float(fw);

    vec3 color = gas_surface_color(lon, lat, coarse_dye(gx, gy), cell_rad);
    imageStore(tile_out, local, vec4(color, 1.0));
}
