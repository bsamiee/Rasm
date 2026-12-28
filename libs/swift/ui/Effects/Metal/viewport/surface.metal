#include "graphics/effects/viewport.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/textures.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool labeled_isolines [[function_constant(0)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_isoline_band(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(2)]],
    const metal::texture2d<float, metal::access::read> label_mask [[texture(3), function_constant(labeled_isolines)]],
    const constant shader_isoline_band& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const int2 extent = int2(texture_extent(scalar));
    const auto scalar_at = [&](const int2 offset) {
        const int2 point = int2(p) + offset;
        return metal::all(point >= 0 && point < extent) ? float2(scalar.read(uint2(point))[settings.channel], 1.0F) : float2(0.0F);
    };
    const auto gap = [&] { return labeled_isolines ? label_mask.read(p).r : 0.0F; };
    output.write(shading::isoline_band(scalar_at, ramp, settings.lines, gap), p);
}

[[kernel]] void viewport_angle_bands(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> angles [[texture(1)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(2)]],
    const constant shader_angle_bands& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 center = angles.read(p).xy;
    const auto adjacent = [&](const int2 offset) {
        const float2 neighbor = clamped(angles, int2(p), offset).xy;
        const float turn = metal::abs(neighbor.x - center.x);
        return metal::select(0.0F, metal::min(turn, settings.period - turn), neighbor.y > 0.0F);
    };
    const float bands = metal::max(settings.bands, 2.0F);
    const float scale = bands / metal::max(settings.upper - settings.lower, 1e-6F);
    const float level = metal::clamp((center.x - settings.lower) * scale, 0.0F, bands);
    const float edge = metal::clamp((adjacent(int2(1, 0)) + adjacent(int2(0, 1))) * scale, 1e-5F, 0.5F);
    const float nearest = metal::floor(level + 0.5F);
    const float band = metal::clamp(nearest - 1.0F + metal::smoothstep(-edge, edge, level - nearest), 0.0F, bands - 1.0F);
    output.write(center.y > 0.0F ? shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, band / (bands - 1.0F)), center.y * settings.opacity) : float4(0.0F), p);
}

[[kernel]] void viewport_reflection_lines(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_reflection_lines& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto stripe = [&]() {
        const auto phase = [&](const uint2 pixel) {
            const float3 ray = view.ray(shading::sample_position(pixel)).direction;
            const float3 direction = metal::reflect(ray, safe_normalize(normals.read(pixel).xyz));
            return metal::dot(direction, settings.axis) * settings.cycles;
        };
        const float center = phase(p);
        const auto adjacent = [&](const int2 direction) {
            const int2 next = int2(p) + direction;
            const int2 previous = int2(p) - direction;
            const auto covered = [&](const int2 at) { return metal::all(at >= 0 && at < int2(size)) && positions.read(uint2(at)).w > 0.0F; };
            return covered(next) ? phase(uint2(next)) : covered(previous) ? phase(uint2(previous)) : center;
        };
        const float footprint = metal::abs(adjacent(int2(1, 0)) - center) + metal::abs(adjacent(int2(0, 1)) - center);
        const float mark = shading::strip_coverage(center - 0.5F, metal::max(2.0F * settings.softness, footprint), 0.5F);
        return shading::with_coverage(float4(metal::mix(settings.dark, settings.light, mark), settings.opacity), world.w);
    };
    output.write(world.w > 0.0F ? stripe() : float4(0.0F), p);
}
