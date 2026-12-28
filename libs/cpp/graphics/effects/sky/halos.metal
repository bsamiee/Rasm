#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "halos.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Amplitudes {
    metal::float2x3 perpendicular;
    metal::float2x3 parallel;
    float3 whole;

    auto intensity() const -> float3 { return perpendicular[0] * perpendicular[0] + perpendicular[1] * perpendicular[1] + parallel[0] * parallel[0] + parallel[1] * parallel[1]; }
};

struct Sphere_waves {
    float3 before;
    float3 regular;
    float3 behind;
    float3 irregular;
    float3 logarithmic;
    float2 angular;
    Amplitudes summed;
};

struct Prism {
    float half_length;

    static constexpr constant uint faces = 8U;
    static constexpr constant float side = 1.15470054F;
    static constexpr constant float base_area = 3.46410162F;

    auto normal(const uint face) const -> float3 { return face < 6U ? float3(bearing(float(face) * (M_PI_F / 3.0F)), 0.0F) : float3(0.0F, 0.0F, face == 6U ? 1.0F : -1.0F); }

    auto reach(const uint face) const -> float { return face < 6U ? 1.0F : half_length; }

    auto area(const uint face) const -> float { return face < 6U ? 2.0F * side * half_length : base_area; }

    auto point(const uint face, const float2 draw) const -> float3 {
        const auto rim = [](const float turn, const float share) {
            const float2 out = bearing(turn * (M_PI_F / 3.0F));
            return out + side * (share - 0.5F) * float2(-out.y, out.x);
        };
        const float sector = 6.0F * draw.x;
        return face < 6U ? float3(rim(float(face), draw.x), half_length * (2.0F * draw.y - 1.0F))
                         : float3(metal::sqrt(draw.y) * rim(metal::floor(sector), metal::fract(sector)), normal(face).z * half_length);
    }
};

struct Crystal_ray {
    float3 point;
    float3 direction;
    uint face;
    bool inside;
    bool escaped;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] auto advanced(const Sphere_waves held, const float order, const float3 size, const float3 index, const float cosine) -> Sphere_waves {
    const float3 last = size + 4.0F * metal::powr(size, 1.0F / 3.0F) + 2.0F;
    const auto live = order <= last;
    const float3 inner = order / (index * size);
    const float3 regular = (2.0F * order - 1.0F) / size * held.regular - held.before;
    const float3 irregular = (2.0F * order - 1.0F) / size * held.irregular - held.behind;
    const float3 logarithmic = 1.0F / (inner - held.logarithmic) - inner;
    const auto coefficient = [&](const float3 slope) {
        const float3 joined = slope + order / size;
        const float3 above = joined * regular - held.regular;
        const float3 beside = joined * irregular - held.irregular;
        const float3 whole = above * above + beside * beside;
        return metal::float2x3(metal::select(float3(0.0F), above * above / whole, live), metal::select(float3(0.0F), above * beside / whole, live));
    };
    const metal::float2x3 electric = coefficient(logarithmic / index);
    const metal::float2x3 magnetic = coefficient(logarithmic * index);
    const float bent = order * cosine * held.angular.y - (order + 1.0F) * held.angular.x;
    const float weight = (2.0F * order + 1.0F) / (order * (order + 1.0F));
    const float next = ((2.0F * order + 1.0F) * cosine * held.angular.y - (order + 1.0F) * held.angular.x) / order;
    const Amplitudes sum{
        held.summed.perpendicular + weight * (held.angular.y * electric + bent * magnetic),
        held.summed.parallel + weight * (bent * electric + held.angular.y * magnetic),
        held.summed.whole + (2.0F * order + 1.0F) * (electric[0] + magnetic[0])
    };
    return {
        metal::select(held.before, held.regular, live),
        metal::select(held.regular, regular, live),
        metal::select(held.behind, held.irregular, live),
        metal::select(held.irregular, irregular, live),
        metal::select(held.logarithmic, logarithmic, live),
        float2(held.angular.y, next),
        sum
    };
}

auto scattered_by(const float diameter, const float3 index, const float angle) -> Amplitudes {
    const float3 size = M_PI_F * 1.0e6F * diameter / rgb_wavelengths;
    const float widest = metal::max3(size.x, size.y, size.z);
    const float3 inner = index * size;
    const float cosine = metal::cos(angle);
    const Sphere_waves first{
        metal::cos(size), metal::sin(size), -metal::sin(size), metal::cos(size), metal::cos(inner) / metal::sin(inner), float2(0.0F, 1.0F), {metal::float2x3(0.0F), metal::float2x3(0.0F), float3(0.0F)}
    };
    const Steps<effect_halo_most_terms> terms(widest + 4.0F * metal::powr(widest, 1.0F / 3.0F) + 2.0F);
    return fold(terms, first, [&](const uint term, const Sphere_waves& held) { return advanced(held, float(term + 1U), size, index, cosine); }).summed;
}

auto node_weight(const uint node, const uint last) -> float {
    const float pitch = M_PI_F / float(last);
    const float half_chord = metal::sin(0.5F * pitch);
    const float end = pitch * pitch * (1.0F / 6.0F - pitch * pitch / 120.0F);
    const float inside = 4.0F * half_chord * half_chord / pitch * metal::sinpi(float(node) / float(last));
    return math_tau * (node == 0U || node == last ? end : inside);
}

auto gathered(const metal::texture2d<float, metal::access::read> raw, const uint node, const uint last, const float radius) -> float3 {
    constexpr uint most = 65U;
    const float reach = radius * M_1_PI_F * float(last);
    const int span = metal::min(int(metal::ceil(reach)), int(most / 2U));
    const metal::float2x4 sum = fold(Steps<most>(uint(2 * span + 1)), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
        const float offset = float(int(tap) - span);
        const float away = offset / metal::max(reach, 1.0F);
        const int place = metal::abs(int(node) + int(tap) - span);
        const uint at = uint(place > int(last) ? 2 * int(last) - place : place);
        const float share = metal::sqrt(metal::max(1.0F - away * away, 0.0F));
        return at == 0U ? held : held + metal::float2x4(share * raw.read(uint2(at, 0U)), float4(share));
    });
    return safe_div(sum[0].rgb, sum[1].rgb);
}

auto crossed(const Prism prism, const Crystal_ray ray, const float index, const float draw) -> Crystal_ray {
    struct Exit {
        float distance;
        uint face;
    };

    const Exit met = fold(Steps<Prism::faces>(), Exit{FLT_MAX, 0U}, [&](const uint face, const Exit held) {
        const float3 normal = prism.normal(face);
        const float slope = metal::dot(normal, ray.direction);
        const float distance = (prism.reach(face) - metal::dot(normal, ray.point)) / slope;
        return face != ray.face && slope > 0.0F && distance < held.distance ? Exit{metal::max(distance, 0.0F), face} : held;
    });
    const float3 normal = prism.normal(met.face);
    const float3 point = ray.point + met.distance * ray.direction;
    const float cosine = metal::dot(normal, ray.direction);
    const bool leaves = draw >= dielectric_fresnel(cosine, 1.0F, index);
    const float3 direction = leaves ? metal::refract(ray.direction, -normal, index) : metal::reflect(ray.direction, normal);
    return {point, direction, met.face, !leaves, leaves};
}

auto turned_crystal(const effect_halo_population kind, const float2 strayed, const float3 draw) -> metal::float3x3 {
    const float rise = 2.0F * draw.z - 1.0F;
    const float2 lean = kind.tilt > M_PI_2_F ? float2(rise, metal::sqrt(1.0F - rise * rise)) : bearing(kind.axis + kind.tilt * strayed.x);
    const float2 heading = bearing(math_tau * draw.x);
    const float3 axis(lean.y * heading.x, lean.x, lean.y * heading.y);
    const float3 level = metal::abs(lean.y) > 1e-4F ? metal::normalize(metal::cross(axis, float3(0.0F, 1.0F, 0.0F))) : float3(heading.y, 0.0F, -heading.x);
    const float3 rising = metal::cross(level, axis);
    const float2 rolled = bearing(kind.roll > M_PI_2_F ? math_tau * draw.y : kind.roll * strayed.y);
    return metal::float3x3(rolled.x * rising + rolled.y * level, rolled.x * level - rolled.y * rising, axis);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DROPLETS]

[[kernel]] void effect_droplet_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_halo_droplets& drops [[buffer(0)]]) {
    constexpr float widest = 2.5e-3F;
    const uint2 pixel = grid_position();
    const Steps<effect_halo_most_sizes> sizes(metal::max(drops.sizes, 1U));
    const float3 index(drops.index);
    const metal::float2x3 sum = fold(sizes, metal::float2x3(0.0F), [&](const uint size, const metal::float2x3 held) {
        const float rank = (float(size) + 0.5F) / float(sizes.count);
        const float width = metal::min(drops.diameter * metal::max(1.0F + drops.spread * normal_quantile(rank), 0.1F), widest);
        const float angle = M_PI_F * (float(pixel.x) + (pixel.x == 0U ? 0.0F : metal::fract(rank * 7.0F) - 0.5F)) / float(output.get_width() - 1U);
        const Amplitudes found = scattered_by(width, index, metal::clamp(angle, 0.0F, M_PI_F));
        return held + metal::float2x3(found.intensity(), found.whole);
    });
    output.write(float4(sum[0] / (2.0F * math_tau * sum[1]), 0.0F), pixel);
}

[[kernel]] void effect_phase_table(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> raw [[texture(1)]], constant float& source [[buffer(0)]]) {
    struct Summed {
        float3 whole;
        float3 lean;
        float3 before;
    };

    const uint2 pixel = grid_position();
    const uint last = output.get_width() - 1U;
    const Summed rest = fold(Steps<shading_grid_longest_side>(last), Summed{float3(0.0F), float3(0.0F), float3(0.0F)}, [&](const uint index, const Summed held) {
        const uint node = index + 1U;
        const float3 level = gathered(raw, node, last, source) * node_weight(node, last);
        return Summed{held.whole + level, held.lean + metal::cospi(float(node) / float(last)) * level, held.before + (node <= pixel.x ? level * (node == pixel.x ? 0.5F : 1.0F) : float3(0.0F))};
    });
    const float3 excess = metal::max(rest.whole, 1.0F);
    const float3 forward = metal::max(1.0F - rest.whole, 0.0F);
    const float3 phase = pixel.x == 0U ? forward / node_weight(0U, last) : gathered(raw, pixel.x, last, source) / excess;
    const float cumulative = pixel.x == 0U ? 0.0F : pixel.x == last ? 1.0F : graphics::shading::channel_mean(forward + rest.before / excess);
    output.write(pixel.y == 0U ? float4(phase, cumulative) : float4(forward + rest.lean / excess, 0.0F), pixel);
}

// --- [CRYSTALS]

[[kernel]] void effect_crystal_rays(device metal::atomic_uint* const bins [[buffer(0)]], constant effect_halo_crystals& ice [[buffer(1)]], constant packed_uint2& extent [[buffer(2)]]) {
    const uint3 ray = grid_index();
    const uint key = branch(branch(ice.seed, ray.y), ray.x);
    const auto drawn = [&](const uint event) { return unit_draws(int2(int(event), 0), key); };
    const Steps<effect_halo_most_populations> kinds(ice.count);
    const float whole = fold(kinds, 0.0F, [&](const uint kind, const float held) { return held + ice.populations[kind].share; });
    const float4 chance = drawn(0U);
    const float4 place = drawn(1U);
    const float4 turn = normal_draws(int2(2, 0), key);
    const effect_halo_population kind = ice.populations[weighted_index(kinds, chance.x, whole, [&](const uint index) { return ice.populations[index].share; })];
    const Prism prism{kind.aspect};
    const metal::float3x3 frame = turned_crystal(kind, turn.xy, float3(chance.yz, place.w));
    const float2 height = bearing(ice.elevation);
    const float3 sun(height.x, height.y, 0.0F);
    const float3 incident = -sun * frame;
    const auto struck = [&](const uint face) __attribute__((always_inline)) { return prism.area(face) * metal::max(-metal::dot(prism.normal(face), incident), 0.0F); };
    const float section = fold(Steps<Prism::faces>(), 0.0F, [&](const uint face, const float held) { return held + struck(face); });
    const uint entry = weighted_index(Steps<Prism::faces>(), chance.w, section, struck);
    const float3 normal = prism.normal(entry);
    const float3 point = prism.point(entry, place.xy);
    const uint cells = extent.x * extent.y;
    each(Steps<3U>(), [&](const uint lane) {
        const float index = ice.index[lane];
        const bool enters = place.z >= dielectric_fresnel(-metal::dot(normal, incident), index);
        const Crystal_ray first{point, enters ? metal::refract(incident, normal, 1.0F / index) : metal::reflect(incident, normal), entry, enters, !enters};
        const Crystal_ray last = fold(
            Steps<effect_halo_most_bounces>(),
            first,
            [&](const uint bounce, const Crystal_ray held) { return crossed(prism, held, index, drawn(3U + bounce).x); },
            [](const Crystal_ray held) { return held.inside; });
        const bool bent = metal::dot(last.direction, incident) < 1.0F - 4.0F * FLT_EPSILON;
        const auto counted = [&] {
            const float3 toward = metal::normalize(-(frame * last.direction));
            const uint2 cell = metal::min(uint2(metal::saturate(Halo_map::place(toward, sun)) * float2(extent)), uint2(extent) - 1U);
            metal::atomic_fetch_add_explicit(&bins[3U * (cell.y * extent.x + cell.x) + lane], 1U, metal::memory_order_relaxed);
            metal::atomic_fetch_add_explicit(&bins[3U * cells + lane], 1U, metal::memory_order_relaxed);
        };
        (bent && last.escaped) ? counted() : void();
    });
}

[[kernel]] void effect_crystal_scattering(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uint* const bins [[buffer(0)]], constant effect_halo_crystals& ice [[buffer(1)]]) {
    constexpr int most = 7;
    const uint2 pixel = grid_position();
    const uint2 extent(output.get_width(), output.get_height());
    const Halo_map map{float2(extent)};
    const float2 reach = metal::max(map.reach((float2(pixel) + 0.5F) / map.extent, ice.source), 0.5F);
    const int2 span = metal::min(int2(metal::ceil(reach)), most);
    const uint2 taps = uint2(2 * span + 1);
    const float4 sum = fold(Steps<uint((2 * most + 1) * (2 * most + 1))>(taps.x * taps.y), float4(0.0F), [&](const uint tap, const float4 held) {
        const int2 offset = int2(int(tap % taps.x), int(tap / taps.x)) - span;
        const int2 near = metal::abs(int2(pixel) + offset);
        const int2 at(near.x < int(extent.x) ? near.x : 2 * int(extent.x) - 1 - near.x, metal::min(near.y, int(extent.y) - 1));
        const float share = metal::saturate(1.5F - metal::length(float2(offset) / reach));
        const uint cell = 3U * (uint(at.y) * extent.x + uint(at.x));
        return held + share * float4(float(bins[cell]), float(bins[cell + 1U]), float(bins[cell + 2U]), 1.0F);
    });
    const uint totals = 3U * extent.x * extent.y;
    const float3 rays = float3(float(bins[totals]), float(bins[totals + 1U]), float(bins[totals + 2U]));
    output.write(float4(sum.rgb / (sum.a * metal::max(rays, 1.0F) * map.solid_angle()), 1.0F), pixel);
}
