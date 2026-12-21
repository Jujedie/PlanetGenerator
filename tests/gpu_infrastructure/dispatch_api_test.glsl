#[compute]
#version 450

// Shader de test de l'API de dispatch du lot L5 : deux passes dans la même
// compute list, séparées par une barrière, paramétrées par push constants.
// Passe 0 : value = scale * x + offset. Passe 1 : value = value * scale + offset.

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(set = 0, binding = 0, r32f) uniform image2D value_image;

layout(push_constant, std430) uniform Params {
	float scale;
	float offset;
	uint pass_index;
	uint width;
} pc;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(value_image);
	if (cell.x >= size.x || cell.y >= size.y) {
		return;
	}
	float value;
	if (pc.pass_index == 0u) {
		value = pc.scale * float(cell.x) + pc.offset;
	} else {
		value = imageLoad(value_image, cell).r * pc.scale + pc.offset;
	}
	imageStore(value_image, cell, vec4(value, 0.0, 0.0, 0.0));
}
