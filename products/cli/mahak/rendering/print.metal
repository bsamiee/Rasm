#include <metal_stdlib>

#include "graphics/imaging/print/sheet_light.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void print_texels(metal::texture2d<float, metal::access::read> reflectance [[texture(0)]],
    metal::texture2d<float, metal::access::read> relief [[texture(1)]],
    metal::texture2d<float, metal::access::read> specular [[texture(2)]],
    metal::texture2d<float, metal::access::read> transmission [[texture(3)]],
    metal::texture2d<float, metal::access::read> emission [[texture(4)]],
    constant float& caliper [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const device uint* lanes [[buffer(2)]],
    device float* values [[buffer(3)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply(reflectance.read(position));
    const float4 light = emission.read(position);
    const float4 shape = relief.read(position);
    const material_texel bare = material_texel_unformed();
    const auto surface = with<&shading_surface_properties::opacity, &shading_surface_properties::thin_wall, &shading_surface_properties::thickness>(
        printed_surface(color.rgb, specular.read(position), transmission.read(position), float4(safe_div(light.rgb, float3(color.a)), light.a)), color.a, 1.0F, caliper);
    const float height = shape.x - caliper;
    const auto texel =
        with<&material_texel::surface, &material_texel::height, &material_texel::slope, &material_texel::coat_height, &material_texel::coat_slope>(bare, surface, height, shape.yz, height, shape.yz);

    const auto row = [&](const uint index) { return reinterpret_cast<const float4*>(&texel)[index]; };
    const uint first = (position.y * texture_extent(reflectance).x + position.x) * count;
    each(Steps<material_property_joined_direction + 2U>(count), [&](const uint index) {
        const uint lane = lanes[index];
        const uint offset = fold(Steps<4U>(), 0U, [&](const uint step, const uint held) { return material_property_lanes(lane - (3U - step)) > 3U - step ? 3U - step : held; });
        values[first + index] = property_value(row, lane - offset)[offset];
    });
}
