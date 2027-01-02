#include <metal_stdlib>

#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "motion.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant int patch_radius = 2;
constexpr constant int candidate_step = 2;
constexpr constant int patch_side = 2 * patch_radius + 1;
constexpr constant int patch_texels = patch_side * patch_side;
constexpr constant int window_side = patch_side + 2;
constexpr constant float settled_step = 1.0F / 64.0F;
constexpr constant float rival_distance = 1.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Patch {
    metal::array<half3, uint(window_side* window_side)> window;

    static constexpr auto count(const int stride) -> uint { return uint((patch_texels + stride - 1) / stride); }

    static auto spot(const int tap) -> int2 { return int2(tap % patch_side, tap / patch_side) - patch_radius; }

    static auto tap(const int2 spot) -> uint { return uint((spot.y + patch_radius) * patch_side + spot.x + patch_radius); }

    template <int Stride = 1, typename Value>
    static auto mean(const Value value) {
        return [&]<uint... Tap>(metal::integer_sequence<uint, Tap...>)
                   __attribute__((always_inline)) { return (... + value(spot(int(Tap) * Stride))) * (1.0F / float(sizeof...(Tap))); }(metal::make_integer_sequence<uint, count(Stride)>{});
    }

    auto lightness(const int2 spot) const -> float3 { return float3(window[uint((spot.y + patch_radius + 1) * window_side + spot.x + patch_radius + 1)]); }

    auto slope(const int2 spot) const -> metal::float2x3 {
        const int2 x(1, 0);
        return 0.5F * metal::float2x3(lightness(spot + x) - lightness(spot - x), lightness(spot + x.yx) - lightness(spot - x.yx));
    }
};

struct Drift {
    float3 offset;
    float gain;
};

struct Relighting {
    Patch patch;
    float3 mean;
    float share;
    float contrast;

    [[gnu::always_inline]] static auto over(const thread Patch& patch, const float noise, const float steepness) -> Relighting {
        const float3 mean = Patch::mean([&](const int2 spot) { return patch.lightness(spot); });
        const float contrast = Patch::mean([&](const int2 spot) { return metal::length_squared(patch.lightness(spot) - mean); });
        return {patch, mean, steepness / (steepness + noise), contrast + noise};
    }

    static auto squared(const metal::float2x3 change) -> float { return metal::length_squared(change[0]) + metal::length_squared(change[1]); }

    template <int Stride = 1, typename Change>
    [[gnu::always_inline]] auto drift(const Change change) const -> Drift {
        const float3 offset = share * Patch::mean<Stride>(change);
        return {offset, share * Patch::mean<Stride>([&](const int2 spot) __attribute__((always_inline)) { return metal::dot(patch.lightness(spot) - mean, change(spot) - offset); }) / contrast};
    }

    auto light(const Drift drift, const int2 spot) const -> float3 { return drift.offset + drift.gain * (patch.lightness(spot) - mean); }
};

struct Matcher {
    metal::texture2d<float> target;
    Relighting relighting;
    float2 at;
    Drift across;
    Drift down;
    float doubt;
    float noise;

    [[gnu::always_inline]] static auto over(const metal::texture2d<float> target, const thread Patch& patch, const float2 at, const imaging_flow settings) -> Matcher {
        const float noise = settings.contrast * settings.contrast;
        const float whole = Patch::mean([&](const int2 spot) { return Relighting::squared(patch.slope(spot)); });
        const Relighting relighting = Relighting::over(patch, noise, whole);
        const Drift across = relighting.drift([&](const int2 spot) { return patch.slope(spot)[0]; });
        const Drift down = relighting.drift([&](const int2 spot) { return patch.slope(spot)[1]; });
        const Matcher matcher{target, relighting, at, across, down, 1.0F / (settings.outlier * settings.outlier), noise};
        const float left = Patch::mean([&](const int2 spot) { return Relighting::squared(matcher.slope(spot)); });
        return {target, relighting, at, across, down, matcher.doubt, noise * safe_div(left, whole, 1.0F)};
    }

    auto slope(const int2 spot) const -> metal::float2x3 { return relighting.patch.slope(spot) - metal::float2x3(relighting.light(across, spot), relighting.light(down, spot)); }

    template <int Stride, typename Value>
    [[gnu::always_inline]] auto errors(const float2 motion, const Value value) const;

    auto cost(const float2 motion) const -> float;

    auto measured(const float2 motion) const -> metal::float2x3;

    auto refined(const float2 start, const float2 prior, const uint steps) const -> float3;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto root_light(const float4 light) -> float3 { return metal::sqrt(metal::clamp(light.rgb, 0.0F, float(HALF_MAX))); }

template <int Stride, typename Value>
[[gnu::always_inline]] auto Matcher::errors(const float2 motion, const Value value) const {
    const auto raw = collected<Patch::count(Stride)>([&](const uint tap) {
        const int2 spot = Patch::spot(int(tap) * Stride);
        return root_light(target.sample(edge_linear, at + float2(spot) + motion)) - relighting.patch.lightness(spot);
    });
    const auto change = [&](const int2 spot) { return raw[Patch::tap(spot) / uint(Stride)]; };
    const Drift drift = relighting.drift<Stride>(change);
    return Patch::mean<Stride>([&](const int2 spot) {
        const float3 missed = change(spot) - relighting.light(drift, spot);
        return value(spot, missed) * (1.0F / (1.0F + metal::length_squared(missed) * doubt));
    });
}

auto Matcher::cost(const float2 motion) const -> float {
    return errors<2>(motion, [](const int2, const float3 missed) { return metal::length_squared(missed); });
}

auto Matcher::measured(const float2 motion) const -> metal::float2x3 {
    return errors<1>(motion, [&](const int2 spot, const float3 missed) {
        const metal::float2x3 change = slope(spot);
        const float3 information(metal::length_squared(change[0]), metal::dot(change[0], change[1]), metal::length_squared(change[1]));
        return metal::float2x3(information, float3(missed * change, 1.0F));
    });
}

auto Matcher::refined(const float2 start, const float2 prior, const uint steps) const -> float3 {
    const float3 motion = fold(
        Steps<imaging_flow_most_steps>(steps),
        float3(start, MAXFLOAT),
        [&](const uint, const float3 held) {
            const metal::float2x3 normal = measured(held.xy);
            const float2 diagonal = normal[0].xz + noise;
            const float2 wanted = noise * (prior - held.xy) - normal[1].xy;
            const float2 step = (diagonal.yx * wanted - normal[0].y * wanted.yx) / metal::max(diagonal.x * diagonal.y - normal[0].y * normal[0].y, FLT_MIN);
            const float2 taken = step * metal::min(1.0F, float(patch_radius) / metal::max(metal::length(step), FLT_MIN));
            return float3(held.xy + taken, metal::length(taken));
        },
        [](const float3 held) { return held.z > settled_step; });
    const metal::float2x3 normal = measured(motion.xy);
    const float2 spread = 0.5F * float2(normal[0].x + normal[0].z, normal[0].x - normal[0].z);
    const float least = metal::max(spread.x - metal::length(float2(spread.y, normal[0].y)), 0.0F);
    return float3(motion.xy, normal[1].z * least / metal::max(least + noise, FLT_MIN));
}

auto matched(const metal::texture2d<float> reference, const metal::texture2d<float> target, const metal::texture2d<float> coarse, const imaging_flow settings, const uint2 id) -> float4 {
    struct Choice {
        float2 motion;
        float cost;
        float rival;
    };

    const Patch patch{collected<uint(window_side * window_side)>(
        [&](const uint tap) { return half3(root_light(reference.read(edge_texels, int2(id), int2(int(tap) % window_side, int(tap) / window_side) - patch_radius - 1))); })};
    const Matcher matcher = Matcher::over(target, patch, graphics::shading::sample_position(id), settings);
    const float guide = metal::dot(patch.lightness(int2(0)), 1.0F / 3.0F);
    const bool coarsest = metal::is_null_texture(coarse);
    const float2 scale = coarsest ? float2(1.0F) : float2(texture_extent(reference)) / float2(texture_extent(coarse));
    const float2 above = matcher.at / scale;
    const float3 mean = fold(Steps<9U>(coarsest ? 0U : 9U), float3(0.0F), [&](const uint tap, const float3 sum) {
        const int2 texel = int2(above) + int2(int(tap % 3U), int(tap / 3U)) - 1;
        const float4 held = coarse.read(edge_texels, texel);
        const float likeness = (held.w - guide) / settings.outlier;
        const float weight = metal::exp(-metal::length_squared(float2(texel) + 0.5F - above)) * (held.z + FLT_EPSILON) / (1.0F + likeness * likeness);
        return sum + float3(held.xy * scale, 1.0F) * weight;
    });
    const float2 prior = mean.xy / metal::max(mean.z, FLT_MIN);
    const Choice best = fold(Steps<4U>(coarsest ? 0U : 4U), Choice{prior, matcher.cost(prior), INFINITY}, [&](const uint index, const Choice held) {
        const int2 heading(int(index == 0U) - int(index == 1U), int(index == 2U) - int(index == 3U));
        const float2 candidate = coarse.read(edge_texels, int2(above) + heading * candidate_step).xy * scale;
        const auto compared = [&] {
            const float cost = matcher.cost(candidate) + matcher.noise * metal::length_squared(candidate - prior);
            const bool apart = metal::distance(candidate, held.motion) > rival_distance;
            return cost < held.cost ? Choice{candidate, cost, apart ? held.cost : held.rival} : Choice{held.motion, held.cost, apart ? metal::min(held.rival, cost) : held.rival};
        };
        return metal::all(candidate == held.motion) ? held : compared();
    });
    const float likeness = (best.cost + matcher.noise) / (best.rival + matcher.noise);
    const float3 refined = matcher.refined(best.motion, prior, settings.steps);
    return float4(refined.xy, refined.z * (1.0F - likeness * likeness), guide);
}

auto agreement(const metal::texture2d<float> forward, const metal::texture2d<float> backward, const imaging_flow settings, const uint2 id) -> float {
    const float2 motion = forward.read(id).xy;
    const float2 landed = graphics::shading::sample_position(id) + motion;
    const float2 returned = backward.sample(edge_linear, landed).xy;
    const float limit = metal::max(settings.tolerance + settings.relative * (metal::length(motion) + metal::length(returned)), FLT_MIN);
    return graphics::shading::inside_extent(landed, texture_extent(forward)) ? 1.0F - metal::smoothstep(limit, 2.0F * limit, metal::length(motion + returned)) : 0.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FLOW]

[[kernel]] void imaging_flow_match(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> reference [[texture(1)]],
    metal::texture2d<float> target [[texture(2)]],
    metal::texture2d<float> coarse [[texture(3)]],
    constant imaging_flow& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(matched(reference, target, coarse, settings, position), position);
}

[[kernel]] void imaging_flow_cut(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> forward [[texture(1)]],
    metal::texture2d<float> backward [[texture(2)]],
    metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    constant imaging_flow& settings [[buffer(0)]]) {
    constexpr uint most_side = 64U;
    constexpr float least_textured = 1.0F / 64.0F;
    const uint2 extent = texture_extent(picture);
    const uint2 points = metal::min(extent, most_side);
    const uint count = points.x * points.y;
    const float2 sums = metal::simd_sum(fold_share<most_side * most_side>(count, Worker::active(), float2(0.0F), [&](const uint index, const float2 held) {
        const uint2 at = (2U * uint2(index % points.x, index / points.x) + 1U) * extent / (2U * points);
        const auto light = [&](const int2 offset) { return root_light(clamped(picture, int2(at), offset)); };
        const int2 right(1, 0);
        const float steepness = 0.25F * (metal::length_squared(light(right) - light(-right)) + metal::length_squared(light(right.yx) - light(-right.yx)));
        const float textured = steepness / (steepness + settings.contrast * settings.contrast);
        return held + textured * float2(agreement(forward, backward, settings, at), 1.0F);
    }));
    const bool cut = sums.y > least_textured * float(count) && sums.x < settings.cut * sums.y;
    metal::simd_is_first() ? output.write(float4(float(cut)), uint2(0U)) : void();
}

[[kernel]] void imaging_flow_agreement(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> forward [[texture(1)]],
    metal::texture2d<float> backward [[texture(2)]],
    metal::texture2d<float, metal::access::read> cut [[texture(3)]],
    constant imaging_flow& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float confidence = read_or(cut, uint2(0U), float4(0.0F)).r > 0.0F ? -1.0F : agreement(forward, backward, settings, position);
    output.write(float4(forward.read(position).xy, confidence, 0.0F), position);
}

// --- [FRAMES]

[[host_name("imaging_frame_between")]] [[kernel]] void frame_between(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> first [[texture(1)]],
    metal::texture2d<float> second [[texture(2)]],
    metal::texture2d<float> forward [[texture(3)]],
    metal::texture2d<float> backward [[texture(4)]],
    metal::texture2d<float, metal::access::read> first_choices [[texture(5)]],
    metal::texture2d<float, metal::access::read> second_choices [[texture(6)]],
    constant imaging_frame_between& between [[buffer(0)]],
    constant imaging_motion_tiles* const tiles [[buffer(1)]]) {
    constexpr float least_share = float(HALF_EPSILON);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 at = graphics::shading::sample_position(position);
    const imaging_frame_between record = between;
    const Moving_picture<Flat_depth> before{first, graphics::shading::Motion_reader::over(forward, record.forward, extent), first_choices, {}, tiles[0], 0.0F};
    const Moving_picture<Flat_depth> after{second, graphics::shading::Motion_reader::over(backward, record.backward, extent), second_choices, {}, tiles[1], 0.0F};
    const bool cut = before.motion.cut(at, record.interval) || after.motion.cut(at, -record.interval);
    const float moment = cut ? metal::round(record.moment) : record.moment;
    const auto joined = [&] {
        const float2 shares(1.0F - moment, moment);
        const float2 seconds = record.interval * float2(moment, moment - 1.0F);
        const float2 ahead = before.velocity(at).offset;
        const float2 behind = after.velocity(at).offset;
        const Moved_light earlier = before.seen(at, ahead, seconds.x);
        const Moved_light later = after.seen(at, behind, seconds.y);
        const float4 dissolved = shares.x * before.uncovered(at, ahead, seconds.x) + shares.y * after.uncovered(at, behind, seconds.y);
        const float known = metal::dot(shares, float2(earlier.share, later.share));
        return (shares.x * earlier.light + shares.y * later.light + least_share * dissolved) / (known + least_share);
    };
    output.write(moment <= 0.0F ? first.read(position) : moment >= 1.0F ? second.read(position) : joined(), position);
}

// --- [LAYERS]

[[kernel]] void imaging_motion_layers(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float>, imaging_motion_layer_limit> pictures [[texture(1)]],
    constant imaging_motion_layer* const layers [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant float& seconds [[buffer(2)]]) {
    struct Joined {
        float3 way;
        float confidence;
        bool cut;
    };

    const uint2 position = grid_position();
    const float2 frame = float2(texture_extent(output));
    const Joined joined = fold(Steps<imaging_motion_layer_limit>(count), Joined{float3(0.0F), 0.0F, false}, [&](const uint index, const Joined held) {
        const imaging_motion_layer layer = layers[index];
        const float2 at = graphics::shading::sample_position(position) - frame * float2(layer.corner);
        const auto reader = graphics::shading::Motion_reader::over(pictures[index], layer.field, frame * float2(layer.extent));
        const float interval = layer.share * seconds;
        const graphics::shading::Motion found = reader(at, interval);
        const float3 own = found.confidence * float3(found.offset, found.recession);
        const float below = (1.0F - found.confidence) * held.confidence;
        const float known = found.confidence + below;
        const float3 way = layer.join == imaging_motion_join_added ? held.way + own : safe_div(own + below * held.way, float3(known));
        return Joined{way, known, held.cut || reader.cut(at, interval)};
    });
    output.write(float4(joined.way.xy, joined.confidence > 0.0F ? joined.confidence : -float(joined.cut), joined.way.z), position);
}
