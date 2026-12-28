#include <metal_stdlib>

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
    constant float& caliper [[buffer(0)]],
    constant float& hanging [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    const device uint* lanes [[buffer(3)]],
    device float* values [[buffer(4)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply(reflectance.read(position));
    const float4 shape = relief.read(position);
    const float4 mirror = specular.read(position);
    const float4 behind = transmission.read(position);
    const auto largest = [](const float3 light) { return metal::max3(light.r, light.g, light.b); };

    const material_texel bare = material_texel_unformed();
    const float plated = metal::saturate(behind.a);
    const float binder = metal::powr((bare.surface.ior - 1.0F) / (bare.surface.ior + 1.0F), 2.0F);
    const float3 returned = metal::saturate(safe_div(color.rgb, float3(1.0F - plated)));
    const float3 passed = metal::saturate(behind.rgb * hanging);
    const float back = largest(returned);
    const float through = largest(passed);
    const float whole = metal::min(back + through, 1.0F);
    const auto surface = with<&metal_surface_properties::base,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::conductor,
        &metal_surface_properties::roughness,
        &metal_surface_properties::opacity,
        &metal_surface_properties::thin_wall,
        &metal_surface_properties::thickness>(bare.surface,
        float4(returned * safe_div(whole, back), 1.0F),
        float4(passed * safe_div(whole, through), safe_div(through, back + through)),
        float4(bare.surface.subsurface_radius.rgb, 1.0F),
        float4(safe_div(mirror.rgb - (1.0F - plated) * binder, float3(plated)), plated),
        mirror.a,
        color.a,
        1.0F,
        caliper);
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
