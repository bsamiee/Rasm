#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "splats.h"
#include "sprites.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ellipse {
    float2 heading;
    float2 deviations;
    float share;

    static auto of(const metal::float3x2 shown, const float least) -> Ellipse {
        const float scale = metal::max3(metal::length(shown[0]), metal::length(shown[1]), metal::max(metal::length(shown[2]), FLT_MIN));
        const float3 across = float3(shown[0].x, shown[1].x, shown[2].x) / scale;
        const float3 down = float3(shown[0].y, shown[1].y, shown[2].y) / scale;
        const float2 variances(metal::length_squared(across), metal::length_squared(down));
        const float covariance = metal::dot(across, down);
        const float skew = 0.5F * (variances.x - variances.y);
        const float spread = metal::length(float2(skew, covariance));
        const float turn = spread > 0.0F ? skew / spread : 1.0F;
        const float2 heading = metal::sqrt(metal::saturate(0.5F + 0.5F * float2(turn, -turn))) * float2(1.0F, covariance < 0.0F ? -1.0F : 1.0F);
        const float major = metal::sqrt(0.5F * (variances.x + variances.y) + spread);
        const float2 held = scale * float2(major, metal::length(metal::cross(across, down)) / metal::max(major, FLT_MIN));
        const float2 deviations = metal::sqrt(held * held + least);
        const float2 kept = held / metal::max(deviations, FLT_MIN);
        return {heading, deviations, kept.x * kept.y};
    }

    auto major() const -> float2 { return deviations.x * heading; }

    auto minor() const -> float2 { return deviations.y * float2(-heading.y, heading.x); }

    auto slope(const float2 together) const -> float2 {
        const float2 along = float2(metal::dot(together, major()), metal::dot(together, minor())) / metal::max(deviations * deviations * deviations * deviations, FLT_MIN);
        return along.x * major() + along.y * minor();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto harmonic_light(const device packed_half3* const coefficients, const float3 direction, const uint degree) -> float3 {
    const auto at = [&](const uint index, const float weight) { return 0.5F * metal::sqrt(weight * M_1_PI_F) * float3(coefficients[index]); };
    const float x = direction.x;
    const float y = direction.y;
    const float z = direction.z;
    const float3 squares = direction * direction;
    const float around = squares.x - squares.y;
    const auto first = [&] { return -y * at(1U, 3.0F) + z * at(2U, 3.0F) - x * at(3U, 3.0F); };
    const auto second = [&] { return x * y * at(4U, 15.0F) - y * z * at(5U, 15.0F) + (3.0F * squares.z - 1.0F) * at(6U, 5.0F / 4.0F) - x * z * at(7U, 15.0F) + around * at(8U, 15.0F / 4.0F); };
    const auto third = [&] {
        const float ringed = 5.0F * squares.z - 1.0F;
        return -y * (3.0F * squares.x - squares.y) * at(9U, 35.0F / 8.0F) + x * y * z * at(10U, 105.0F) - y * ringed * at(11U, 21.0F / 8.0F) + z * (ringed - 2.0F) * at(12U, 7.0F / 4.0F)
               - x * ringed * at(13U, 21.0F / 8.0F) + z * around * at(14U, 105.0F / 4.0F) - x * (squares.x - 3.0F * squares.y) * at(15U, 35.0F / 8.0F);
    };
    return metal::max(0.0F, 0.5F + at(0U, 1.0F) + (degree >= 1U ? first() : float3(0.0F)) + (degree >= 2U ? second() : float3(0.0F)) + (degree >= 3U ? third() : float3(0.0F)));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_splat_sprites(device effect_sprite* const sprites [[buffer(0)]],
    const device effect_splat* const splats [[buffer(1)]],
    const device packed_half3* const harmonics [[buffer(2)]],
    constant effect_splats& drawing [[buffer(3)]]) {
    constexpr float probe = 0.25F;
    constexpr float pixel_variance = 0.2025F;
    constexpr float stated_deviations = 3.0F;
    const uint index = grid_index().x;
    const effect_splat splat = splats[index];
    const float3 center(splat.center);
    const auto seen = [&](const float3 place) { return camera_pixel(drawing.view, float4(place, 1.0F)); };
    const Projected middle = seen(center);
    const bool held = splat.opacity > 0.0F && metal::all(center >= float3(drawing.lower)) && metal::all(center <= float3(drawing.upper)) && graphics::viewport::kept(drawing.cut, center)
                      && middle.depth > 0.0F && present(middle.point);
    const auto shown = [&] {
        const auto along = [&](const uint axis) {
            const float3 step = probe * float3(splat.axes[axis]);
            const Projected after = seen(center + step);
            const Projected before = seen(center - step);
            return float3(after.point - before.point, after.depth - before.depth) / (2.0F * probe);
        };
        const metal::float3x3 moved(along(0U), along(1U), along(2U));
        const metal::float3x2 flat(moved[0].xy, moved[1].xy, moved[2].xy);
        const Ellipse ellipse = Ellipse::of(flat, metal::max(drawing.variance - pixel_variance, 0.0F));
        const float2 together = moved[0].z * flat[0] + moved[1].z * flat[1] + moved[2].z * flat[2];
        const uint bands = drawing.degree + 1U;
        const float3 light = harmonic_light(harmonics + ulong(index) * bands * bands, world_ray(drawing.view, middle.point).direction, drawing.degree);
        const float strength = splat.opacity * ellipse.share;
        const bool drawn = present(ellipse.deviations) && present(light) && present(strength);
        return effect_sprite{
            .place = middle.point,
            .depth = middle.depth,
            .number = index,
            .axes = stated_deviations * float4(ellipse.major(), ellipse.minor()),
            .slope = ellipse.slope(together),
            .blur = 0.0F,
            .softness = 0.0F,
            .travel = float3(0.0F),
            .shape = effect_sprite_shape_gaussian,
            .picture = 0U,
            .light = drawn ? strength * light : float3(0.0F),
            .opacity = drawn ? strength : 0.0F
        };
    };
    sprites[index] = held ? shown() : effect_sprite{.shape = effect_sprite_shape_gaussian};
}
