#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "measures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Moments {
    float weight;
    float3 mean;
    float3 spread;
    float2 rise;

    auto with(const float3 place, const float share) const -> Moments { return {weight + share, mean + share * place, spread + share * place.xxy * place.xyy, rise + share * place.z * place.xy}; }

    auto slope() const -> float2 {
        constexpr float least = 1e-4F;
        const float3 middle = mean / weight;
        const float3 centered = spread / weight - middle.xxy * middle.xyy;
        const float loosened = least * (centered.x + centered.z);
        const metal::float2x2 inverted(float2(centered.z + loosened, -centered.y), float2(-centered.y, centered.x + loosened));
        return safe_div(inverted * (rise / weight - middle.z * middle.xy), float2(metal::determinant(inverted)));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_measured(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(5)]],
    const constant viewport_measure& settings [[buffer(0)]],
    constant metal_light* const lamps [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport_measure measure = settings;
    const viewport::View view = viewport::View::from(measure.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, measure.camera.depth};
    const viewport::Surface surface = surfaces.at(pixel, view);
    const float3 axis(measure.axis);
    const auto behind = [&] {
        const auto front = [&] {
            const float4 stored = scene.read(pixel);
            return metal::is_null_texture(positions) ? measure.camera.depth(stored.r) : view.distance(stored);
        };
        const float gap = metal::is_null_texture(scene) ? 0.0F : view.distance(surface.position) - front();
        return present(gap, gap > measure.tolerance);
    };
    const auto lit = [&] {
        const auto light = [&](const float3 normal, const float aspect) { return measure.ambient + viewport::received(lamps, measure.lamps, surface.position, normal, axis, aspect); };
        const float held = light(surface.normal, measure.aspect);
        return metal::any(axis != 0.0F) ? safe_div(held, light(axis, 1.0F), float(NAN)) : held;
    };
    const auto read = [&] {
        switch (measure.reading) {
        case viewport_reading_angle:
            return viewport::angle_between(surface.normal, axis);
        case viewport_reading_heading:
            return viewport::turn_about(surface.normal, axis, float3(measure.north));
        case viewport_reading_reflection:
            return viewport::angle_between(metal::reflect(-surface.eye, surface.normal), axis);
        case viewport_reading_height:
            return metal::dot(surface.position - float3(measure.origin), axis);
        case viewport_reading_depth:
            return view.distance(surface.position);
        case viewport_reading_hidden:
            return behind();
        case viewport_reading_curvature:
            return viewport::curvature(surfaces, pixel, surface, view, measure.reach);
        case viewport_reading_light:
            return lit();
        }
    };
    output.write(surface.coverage > 0.0F ? float4(read(), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
}

[[kernel]] void viewport_normals_fitted(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const constant viewport_normal_fit& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, settings.camera.depth};
    const auto place = surfaces.placed(view);
    const float4 center = place(int2(pixel));
    const float3 stored = sampled_normal(normals, pixel);
    const auto fitted = [&] {
        constexpr float least = 1.5F;
        const float2 here = shading::sample_position(pixel);
        const auto named = [&](const uint2 at) { return read_or(identities, at, uint4(0U)).xy; };
        const uint2 name = named(pixel);
        const metal::float3x3 frame = shading::basis(-view.ray(here).direction, view.right);
        const float texel = view.texel(center.xyz);
        const float radius = metal::max(settings.reach / texel, least);
        const float reach = radius * texel;
        const Steps<viewport_normal_most_samples> samples(settings.samples);
        const Moments around = fold(samples, Moments{1.0F, float3(0.0F), float3(0.0F), float2(0.0F)}, [&](const uint index, const Moments held) {
            const float2 offset = radius * fibonacci_point(index, samples.count).disc();
            const int2 at = int2(metal::floor(here + offset));
            const float4 found = place(at);
            const float3 way = found.xyz - center.xyz;
            const float near = metal::max(1.0F - metal::length_squared(way) / (reach * reach), 0.0F);
            const bool same = shading::covered(found) && metal::all(named(uint2(at)) == name);
            return same ? held.with(way * frame, near * metal::saturate(found.w)) : held;
        });
        return frame * safe_normalize(float3(-around.slope(), 1.0F));
    };
    const float3 normal = metal::any(stored != 0.0F) ? stored : shading::covered(center) ? fitted() : float3(0.0F);
    output.write(float4(normal, 0.0F), pixel);
}
