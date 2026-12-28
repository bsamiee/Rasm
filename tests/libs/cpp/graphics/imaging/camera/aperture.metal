#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void iris_mass_probe(device float* output [[buffer(0)]],
    const device metal_iris_parameters* irises [[buffer(1)]],
    const device float* radii [[buffer(2)]],
    const device packed_float4* boxes [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    metal_table_texture rule [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    output[index] = iris_mass(irises[index / count], radii[index / count], 0.0F, float4(boxes[index % count]), rule);
}

[[kernel]] void iris_area_probe(device float* output [[buffer(0)]], const device metal_iris_parameters* irises [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    output[index] = iris_area(irises[index]);
}

[[kernel]] void iris_point_probe(
    device packed_float2* output [[buffer(0)]], const device metal_iris_parameters* irises [[buffer(1)]], constant uint& side [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const uint cell = index % (side * side);
    output[index] = packed_float2(iris_point(irises[index / (side * side)], (float2(cell % side, cell / side) + 0.5F) / float(side)));
}
