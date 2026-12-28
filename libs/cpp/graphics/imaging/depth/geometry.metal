#include "geometry.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto placed = [&] {
        const auto parameters = parameters_of<World_position_parameters>(step);
        const float3 point = world_point(parameters.camera, shading::sample_position(position), color.r);
        const float3 world = (transform(parameters.axes) * float4(point, 1.0F)).xyz;
        return present(world) ? float4(world, 1.0F) : float4(0.0F);
    };
    return is_surface(color.r) ? placed() : float4(0.0F);
}

[[kernel]] void depth_meters(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> depth [[texture(1)]], constant shading_camera_depth& coding [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(shading_camera_depth(coding)(depth.read(position).r)), 1.0F), position);
}

[[kernel]] void unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]]) {
    const uint2 position = grid_position();
    const float3 sum = sums.read(position).rgb;
    const float3 magnitude = metal::abs(sum);
    output.write(float4(safe_normalize(sum / metal::max3(magnitude.x, magnitude.y, magnitude.z)), 1.0F), position);
}
