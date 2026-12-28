#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "normals.h"
#include "view.h"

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

[[kernel]] void viewport_normals_fitted(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(3)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(4)]],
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
