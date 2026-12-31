#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

#include "tones.h"
#include "view.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Relief {
    float bend;
    float drop;
};

struct Neighbor {
    float3 way;
    float rise;
    bool joined;

    auto over(const Neighbor other) const -> float { return metal::max(rise + metal::min(other.rise, 0.0F), 0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Bent>
inline auto relief_at(
    const Bent& bent, const thread graphics::viewport::Surfaces<graphics::viewport::View>& surfaces, const uint2 pixel, const float4 center, const float height, const float reach, const int radius)
    -> Relief {
    constexpr uint pairs = 4U;
    const thread graphics::viewport::View& view = surfaces.view;
    const float depth = view.distance(center);
    const auto beside = [&](const int2 offset) {
        const float4 point = surfaces.place(int2(pixel) + offset);
        const float distance = view.distance(point);
        const float rise = view.spread > 0.0F ? depth / distance - 1.0F : (depth - distance) / height;
        return Neighbor{safe_normalize(point.xyz - center.xyz), metal::isfinite(distance) ? rise : 0.0F, metal::abs(distance - depth) < reach};
    };
    const Relief sum = fold(Steps<pairs>(), Relief{0.0F, 0.0F}, [&](const uint index, const Relief held) {
        const int2 offset = radius * int2(int(index % 3U) - 1, int(index / 3U) - 1);
        const Neighbor first = beside(offset);
        const Neighbor second = beside(-offset);
        const float bend = first.joined && second.joined ? bent(offset, first.way, second.way) : 0.0F;
        return Relief{held.bend + bend, held.drop + metal::log2((1.0F + first.over(second)) * (1.0F + second.over(first)))};
    });
    return {sum.bend / float(pairs), sum.drop / float(2U * pairs)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_toned(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const graphics::viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::sample> table [[texture(5)]],
    const metal::texture2d<float, metal::access::read> object [[texture(6)]],
    const metal::texture2d<float, metal::access::read> measure [[texture(7)]],
    const metal::texture2d<float, metal::access::read> tint [[texture(8)]],
    const constant viewport_tone_table& settings [[buffer(0)]],
    constant packed_float4* const colors [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport_tone_table tones = settings;
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(tones.camera);
    const graphics::viewport::Surface surface = surfaces.at(pixel);
    const float3 light(tones.light);
    const auto leaning = [&] {
        const float3 right = safe_normalize(surfaces.view.right - surface.eye * metal::dot(surfaces.view.right, surface.eye));
        return rotation(-tones.turn) * float2(metal::dot(surface.normal, right), metal::dot(surface.normal, metal::cross(surface.eye, right)));
    };
    const auto value = [&](const viewport_tone tone) {
        switch (tone) {
        case viewport_tone_right:
            return leaning().x;
        case viewport_tone_up:
            return leaning().y;
        case viewport_tone_light:
            return metal::dot(surface.normal, light);
        case viewport_tone_facing:
            return metal::dot(surface.normal, surface.eye);
        case viewport_tone_depth:
            return surfaces.view.distance(surface.position);
        case viewport_tone_measure:
            return read_or(measure, pixel, float4(NAN)).r;
        }
    };
    const auto share = [&](const viewport_tone_axis axis) {
        const float held = value(axis.tone);
        return present(metal::saturate(safe_div(held - axis.range[0], axis.range[1] - axis.range[0], float(held >= axis.range[0]))), present(held));
    };
    const auto colored = [&](const float2 place) {
        const uint row = surface.identity.material;
        const float4 tone = metal::is_null_texture(table) ? float4(float3(place.x), 1.0F) : unpremultiply(table_sample(table, place));
        const bool bare = metal::is_null_texture(object) || !metal::is_null_texture(tint);
        const float4 own = read_or(tint, pixel, float4(1.0F)) * (row < tones.colors ? float4(colors[row]) : float4(float(bare)));
        const float4 material = unpremultiply(source_over(premultiply(own), read_or(object, pixel, float4(0.0F))));
        const float flare =
            tones.highlight > 0.0F ? tones.highlight * metal::powr(metal::saturate(metal::dot(surface.normal, safe_normalize(light + surface.eye))), metal::max(tones.shininess, 1.0F)) : 0.0F;
        return premultiply(float4(metal::mix(tone.rgb, tone.rgb * material.rgb, tones.material) + flare, tone.a * material.a), metal::saturate(surface.coverage));
    };
    const float2 place = surface.coverage > 0.0F ? float2(share(tones.across), share(tones.down)) : float2(NAN);
    output.write(present(place) ? colored(place) : float4(0.0F), pixel);
}

[[kernel]] void viewport_lit(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const graphics::viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::read> light [[texture(5)]],
    const metal::texture2d<float, metal::access::read> light_depths [[texture(6)]],
    const metal::texture2d<uint, metal::access::read> light_identities [[texture(7)]],
    const metal::texture2d<float, metal::access::read> tint [[texture(8)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(9)]],
    const constant viewport_lighting& settings [[buffer(0)]]) {
    struct Taken {
        float3 color;
        float weight;
    };

    constexpr uint taps = 4U;
    const uint2 pixel = grid_position();
    const viewport_lighting lighting = settings;
    const shading_camera_view seen = lighting.light;
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(lighting.camera);
    const graphics::viewport::Surface surface = surfaces.at(pixel);
    const bool covered = surface.coverage > 0.0F;
    const float2 at = camera_pixel(seen, covered ? float4(surface.position, 1.0F) : float4(-surface.eye, 0.0F)).point - 0.5F;
    const float2 last = float2(texture_extent(light)) - 1.0F;
    const float reach = lighting.tolerance * surfaces.view.distance(surface.position);
    const uint2 name = viewport_identity_packed(surface.identity);
    const auto shows = [&](const uint2 texel) {
        const float meters = seen.depth(light_depths.read(texel).r);
        const auto joins = [&] {
            const float3 place = world_point(seen, graphics::shading::sample_position(texel), meters);
            return metal::isfinite(meters) && metal::abs(metal::dot(place - surface.position, surface.normal)) <= reach && metal::all(read_or(light_identities, texel, uint4(name, 0U, 0U)).xy == name);
        };
        return covered ? joins() : !metal::isfinite(meters);
    };
    const Taken taken = fold(Steps<taps>(metal::all(at > -1.0F && at < last + 1.0F) ? taps : 0U), Taken{float3(0.0F), 0.0F}, [&](const uint tap, const Taken held) {
        const float2 corner = metal::floor(at) + float2(float(tap % 2U), float(tap / 2U));
        const float2 share = 1.0F - metal::abs(corner - at);
        const uint2 texel = uint2(metal::clamp(corner, 0.0F, last));
        const float weight = metal::all(corner >= 0.0F && corner <= last) && shows(texel) ? share.x * share.y : 0.0F;
        return weight > 0.0F ? Taken{held.color + weight * light.read(texel).rgb, held.weight + weight} : held;
    });
    const auto lit = [&] {
        const float4 own = read_or(tint, pixel, float4(1.0F));
        const float3 color = lighting.gain * taken.color / taken.weight;
        return covered ? surface.coverage * float4(color * own.rgb, 1.0F) : lighting.surroundings * float4(color, 1.0F);
    };
    output.write(taken.weight > 0.0F ? lit() : read_or(scene, pixel, float4(0.0F)), pixel);
}

[[kernel]] void viewport_relieved(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const graphics::viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::read> color [[texture(5)]],
    const constant viewport_relief& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport_relief relief = settings;
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(relief.camera);
    const float4 base = color.read(pixel);
    const float4 center = surfaces.place(int2(pixel));
    const auto shade = [&] {
        const float3 eye = -surfaces.view.ray(graphics::shading::sample_position(pixel)).direction;
        const auto normal = [&](const int2 offset) { return sampled_normal(given.normals, uint2(int2(pixel) + offset)); };
        const auto bent = [&](const int2 offset, const float3 first, const float3 second) {
            const float3 folded = first + second;
            const auto turned = [&] {
                const float3 own = normal(int2(0));
                return metal::dot(normal(offset) - own, first) + metal::dot(normal(-offset) - own, second);
            };
            return metal::is_null_texture(given.normals) ? -2.0F * metal::copysign(metal::length(folded), metal::dot(folded, eye)) : turned();
        };
        const auto read = [&](const int radius) { return relief_at(bent, surfaces, pixel, center, relief.whole.camera.lens.size.y, relief.reach, radius); };
        const int near = surfaces.view.pixels(relief.near_radius, relief.pixel);
        const int far = surfaces.view.pixels(relief.far_radius, relief.pixel);
        const Relief fine = relief.far_share < 1.0F || near == far ? read(near) : Relief{0.0F, 0.0F};
        const Relief wide = relief.far_share > 0.0F && near != far ? read(far) : fine;
        const float bend = metal::mix(fine.bend, wide.bend, relief.far_share);
        const float drop = metal::mix(fine.drop, wide.drop, relief.far_share);
        const float dark = (1.0F - metal::saturate(-bend * relief.valley)) * metal::exp2(-relief.edge * drop);
        return float4(metal::mix(dark * base.rgb, float3(base.a), metal::saturate(bend * relief.ridge)), base.a);
    };
    output.write(graphics::shading::covered(center) ? shade() : base, pixel);
}
