#include <metal_stdlib>

#include "defocus.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/surfaces/location.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float depth_tolerance = 1e-4F;
constexpr constant float2 coarse_blend_radii(1.5F, 2.5F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_accumulators {
    metal::float3x4 front;
    metal::float3x4 back;
};

struct Defocus_reduction {
    float4 image;
    float radius;
    float2 weighted_inverse_depth;
};

struct Defocus_layers {
    float4 image;
    float4 foreground;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto finite_radius(const float value) -> float { return metal::isfinite(value) ? value : 0.0F; }

// --- [LEVELS]

struct Blurred_texel {
    float radius;
    float share;
};

struct Blurred_plane {
    metal::texture2d<float, metal::access::read> light;
    metal::texture2d<float, metal::access::read> blur;
    imaging_defocus_level level;
    float even;
    float spread;
    float detail;
    float stops;
    metal_wrap_mode_code border;

    [[gnu::always_inline]] static auto of(
        const metal::texture2d<float, metal::access::read> light, const metal::texture2d<float, metal::access::read> blur, constant imaging_defocus& record, const imaging_defocus_level level)
        -> Blurred_plane {
        const float4 scale = float4(record.channel_scale);
        const float widest = metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w);
        return {light, blur, level, record.radius * float(light.get_height()), widest * lens_reach(record.lens.pupil), record.detail, record.highlights, record.border};
    }

    auto finest() const -> bool { return level.level == 0.0F; }

    auto at(const int2 place) const -> Blurred_texel {
        const auto edge = border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : border;
        const float4 stored = metal::is_null_texture(blur) ? float4(even, 0.0F, 0.0F, 1.0F) : texel(blur, place, edge, edge);
        const float radius = finite_radius(stored.r);
        const bool counted = (radius < 0.0F) == (level.side < 0.0F);
        return {metal::min(metal::abs(radius), level.limit), !counted ? 0.0F : finest() ? 1.0F : stored.g};
    }

    auto lit(const int2 place, const float share) const -> Pupil_light {
        const float4 color = texel(light, place, border, border);
        return finest() ? Pupil_light{highlights_raised(color, stops), float4(level.layered != 0U ? color.a : 1.0F)} : Pupil_light{color, float4(share)};
    }

    auto passed(const float radius) const -> float { return imaging_defocus_passed(imaging_defocus_octave(spread * radius, detail, level.last), level.level, level.hidden); }
};

struct Level_light {
    Pupil_light own;
    Pupil_light behind;
};

struct Radius_bands {
    metal::float4x4 light;
    metal::float4x4 share;
    Pupil_light behind;
};

struct Blur_window {
    float2 support;
    float widest;

    [[gnu::always_inline]] static auto of(const Lens_pupil pupil, const Blurred_plane plane) -> Blur_window {
        const float2 stretch = float2(1.0F / pupil.iris.squeeze, 1.0F);
        const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
        return {axes * (plane.spread * metal::min(pupil.iris.squeeze, 1.0F)), metal::min(plane.level.limit * plane.level.texels, plane.detail / plane.spread)};
    }

    auto reach(const float radius) const -> int2 { return int2(metal::clamp(metal::ceil(radius * support + 0.5F) - 1.0F, 0.0F, float(defocus_reach_limit))); }

    auto separation(const float2 gap) const -> float { return metal::length_squared(metal::max(gap - 0.5F, 0.0F) / support); }
};

[[gnu::always_inline]] static inline auto arriving_radius(
    const Blurred_plane plane, const Blur_window window, const uint2 low, const uint2 size, const Worker worker, threadgroup metal::atomic_uint& widest) -> float {
    constexpr uint side = 2U * uint(defocus_reach_limit) + 64U;
    static_cast<void>(worker.lane == 0U ? metal::atomic_exchange_explicit(&widest, 0U, metal::memory_order_relaxed) : 0U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const int2 margin = window.reach(window.widest);
    const uint2 span = size + 2U * uint2(margin);
    const float2 first = float2(low);
    const float2 last = float2(low + size - 1U);
    const float own = fold_share<side * side>(span.x * span.y, worker, 0.0F, [&](const uint index, const float held) {
        const int2 place = int2(low) - margin + int2(uint2(index % span.x, index / span.x));
        const Blurred_texel found = plane.at(place);
        const float radius = found.radius * plane.level.texels;
        const float2 gap = metal::max(metal::max(first - float2(place), float2(place) - last), 0.0F);
        return radius > held && found.share > 0.0F && window.separation(gap) <= radius * radius && plane.passed(found.radius) < 1.0F ? radius : held;
    });
    metal::atomic_fetch_max_explicit(&widest, as_type<uint>(own), metal::memory_order_relaxed);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return as_type<float>(metal::atomic_load_explicit(&widest, metal::memory_order_relaxed));
}

template <typename Opening>
[[gnu::always_inline]] static inline auto level_light(const Blurred_plane plane, const Blur_window window, const float4 scale, const uint2 position, const float arriving, const Opening opening)
    -> Level_light {
    constexpr uint side = 2U * uint(defocus_reach_limit) + 1U;
    const bool standing = plane.level.hidden > 0.0F && plane.level.side > 0.0F && plane.level.level == plane.level.last;
    const int2 reach = window.reach(standing ? window.widest : arriving);
    const uint2 span = uint2(2 * reach + 1);
    const Pupil_light none{float4(0.0F), float4(0.0F)};
    const Radius_bands bands = fold(Steps<side * side>(span.x * span.y), Radius_bands{metal::float4x4(0.0F), metal::float4x4(0.0F), none}, [&](const uint index, const Radius_bands held) {
        const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
        const Blurred_texel found = plane.at(int2(position) + at);
        const float radius = found.radius * plane.level.texels;
        const float separation = window.separation(metal::abs(float2(at)));
        const float passed = found.share > 0.0F ? plane.passed(found.radius) : 0.0F;
        const float stays = standing ? passed * metal::max(1.0F - separation / (window.widest * window.widest), 0.0F) : 0.0F;
        const bool lands = passed < 1.0F && separation <= radius * radius;
        const auto arrived = [&]() __attribute__((always_inline)) {
            const Pupil_light light = plane.lit(int2(position) + at, found.share);
            const float4 share = lands ? (1.0F - passed) * opening(-float2(at), radius * scale, plane.level.side) : float4(0.0F);
            const float4 band = metal::saturate(1.0F - metal::abs(3.0F * metal::min(radius * plane.spread / plane.detail, 1.0F) - float4(0.0F, 1.0F, 2.0F, 3.0F)));
            const auto banded = [&](const float4 value) { return metal::float4x4(band.x * value, band.y * value, band.z * value, band.w * value); };
            return Radius_bands{held.light + banded(share * light.light), held.share + banded(share * light.share), held.behind + Pupil_light{stays * light.light, stays * light.share}};
        };
        return found.share > 0.0F && (lands || stays > 0.0F) ? arrived() : held;
    });
    const auto ordered = [&](const metal::float4x4 values) { return plane.level.side < 0.0F ? metal::float4x4(values[3], values[2], values[1], values[0]) : values; };
    const metal::float4x4 light = ordered(bands.light);
    const metal::float4x4 share = ordered(bands.share);
    const Pupil_light own = Pupil_light{light[0], share[0]}.over({light[1], share[1]}).over({light[2], share[2]}).over({light[3], share[3]});
    return {own, bands.behind};
}

[[gnu::always_inline]] static inline auto upsampled(
    const metal::texture2d<float, metal::access::sample> light, const metal::texture2d<float, metal::access::sample> share, const uint2 position, const uint2 extent) -> Pupil_light {
    const auto smooth = [&](const metal::texture2d<float, metal::access::sample> image) {
        const float2 scale = float2(texture_extent(image)) / float2(extent);
        return cubic_bspline(image, shading::sample_position(position) * scale, scale != 1.0F);
    };
    return metal::is_null_texture(light) ? Pupil_light{float4(0.0F), float4(0.0F)} : Pupil_light{smooth(light), smooth(share)};
}

[[gnu::always_inline]] static inline auto glass_of(const metal::texture2d<float, metal::access::sample> opening, const float circumradius) {
    return [=](const float2 point) __attribute__((always_inline)) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
        return metal::is_null_texture(opening) ? float4(1.0F) : opening.sample(linear, 0.5F * point / circumradius + 0.5F);
    };
}

template <typename Guide>
inline auto downsample_defocus(
    const uint2 position, const uint2 extent, const metal::texture2d<float, metal::access::read> source, const metal::texture2d<float, metal::access::read> radius, const Guide guide)
    -> Defocus_reduction {
    const uint2 size = texture_extent(source);
    const float2 scale = float2(size) / float2(extent);
    const Footprint covered((float2(position) + 0.5F) * scale, scale);
    const float sharpest = fold_footprint(covered, size, FLT_MAX, [&](const uint2 at, const float, const float held) {
        const float value = finite_radius(radius.read(at).r);
        return metal::abs(value) < metal::abs(held) || (value == -held && value < held) ? value : held;
    });
    const metal::float2x4 sum = fold_footprint(covered, size, metal::float2x4(0.0F), [&](const uint2 at, const float share, const metal::float2x4 held) {
        const float value = finite_radius(radius.read(at).r);
        const float weight = share / (1.0F + (value - sharpest) * (value - sharpest));
        const float inverse = guide(at);
        return held + weight * metal::float2x4(source.read(at), float4(value, 1.0F, metal::isfinite(inverse) ? float2(inverse, 1.0F) : float2(0.0F)));
    });
    const float4 weights = sum[1];
    return {sum[0] / weights.y, weights.x / (weights.y * scale.y), weights.zw};
}

static inline auto gather_defocus_layers(const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radii,
    const metal::texture2d<float, metal::access::read> extremes,
    constant Defocus_gather& record) -> Defocus_layers {
    const uint2 position = grid_position();
    const auto limited = [&](const float4 stored) { return metal::clamp(finite_radius(stored.r), -record.limit, record.limit); };
    const float own = limited(radii.read(position));
    const float4 scale = float4(record.channel_scale);
    const Lens_pupil pupil = record.pupil;
    const float2 stretch = float2(1.0F / pupil.iris.squeeze, 1.0F);
    const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
    const float2 support = axes * (metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w) * pupil.iris.circumradius);
    const auto radius_of = [&](const float radius) { return int2(metal::clamp(metal::ceil(radius * support + 0.5F) - 1.0F, 0.0F, float(defocus_reach_limit))); };
    const auto border = record.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : record.border;
    constexpr uint side = 2U * uint(defocus_reach_limit) + 1U;
    const auto nearest_foreground_radius = [&] {
        const int2 cells = int2(texture_extent(extremes));
        const float2 shrink = float2(cells) / float2(texture_extent(source));
        const float2 middle = shading::sample_position(position);
        const float2 reach = float2(radius_of(record.limit));
        const int2 first = int2(metal::floor((middle - reach) * shrink));
        const int2 last = int2(metal::floor((middle + reach) * shrink));
        const int2 low = border == metal_wrap_mode_code_clamp ? metal::max(first, 0) : first;
        const int2 high = border == metal_wrap_mode_code_clamp ? metal::min(last, cells - 1) : last;
        const uint2 count = uint2(high - low + 1);
        return fold(Steps<side * side>(count.x * count.y), 0.0F, [&](const uint index, const float held) {
            const int2 at = low + int2(uint2(index % count.x, index / count.x));
            return metal::min(held, limited(texel(extremes, at, border, border)));
        });
    };
    const float nearest = metal::is_null_texture(extremes) ? 0.0F : nearest_foreground_radius();
    const int2 reach = radius_of(metal::max(metal::abs(own), -nearest));
    const auto gather = [&] {
        const float2 frame = float2(texture_extent(source));
        const auto opening = lens_opening(pupil, field_offset(pixel_offset(position, frame), frame));
        const bool guided = !metal::is_null_texture(record.depth);
        const auto distance = [&](const int2 at) { return inverse_distance(texel(record.depth, at, border, border).r); };
        const float center_inverse_depth = guided ? distance(int2(position)) : NAN;
        const float2 inverse = safe_div(float2(1.0F), support);
        const float4 original = source.read(position);
        const uint2 span = uint2(2 * reach + 1);
        const Layer_accumulators total = fold(Steps<side * side>(span.x * span.y), Layer_accumulators{}, [&](const uint index, const Layer_accumulators held) {
            const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
            const int2 tapped = int2(position) + at;
            const float value = limited(texel(radii, tapped, border, border));
            const float separation = metal::length_squared(metal::max(metal::abs(float2(at)) - 0.5F, 0.0F) * inverse);
            const auto gathered = [&] {
                const bool is_center = metal::all(at == 0);
                const float diopter = is_center ? center_inverse_depth : guided ? distance(tapped) : NAN;
                const bool has_depth = present(float2(center_inverse_depth, diopter));
                const bool is_background = has_depth && diopter < center_inverse_depth * (1.0F - depth_tolerance);
                const bool is_occluded = value >= 0.0F && own <= 0.0F && (has_depth ? is_background : value > own);
                const float blur = metal::abs(value);
                const float spread = is_background ? metal::min(blur, metal::abs(own)) : blur;
                const float4 share = !is_occluded && separation <= spread * spread ? opening(-float2(at), spread * scale, metal::sign(value)) : float4(0.0F);
                const auto weighted_sample = [&] {
                    const float4 color = is_center ? original : texel(source, tapped, record.border, record.border);
                    const float4 weight = record.highlights == 0.0F ? share : share * highlight_weight(color, record.highlights);
                    return metal::float3x4(weight * color, weight, share);
                };
                return !metal::any(share > 0.0F) ? held : value < 0.0F ? Layer_accumulators{held.front + weighted_sample(), held.back} : Layer_accumulators{held.front, held.back + weighted_sample()};
            };
            return separation <= value * value ? gathered() : held;
        });
        const float4 front = safe_div(total.front[0], total.front[1], original);
        const float4 coverage = metal::saturate(total.front[2]);
        return Defocus_layers{metal::mix(safe_div(total.back[0], total.back[1], front), front, coverage), coverage.a * front};
    };
    return metal::any(reach > 0) ? gather() : Defocus_layers{source.read(position), float4(0.0F)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PASSES]

[[kernel]] void imaging_defocus_radii(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::sample> shares [[texture(3)]],
    constant imaging_defocus& record [[buffer(0)]],
    const device uchar* fields [[buffer(1)]],
    const device Texture_picture* pictures [[buffer(2)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float2 extent = float2(texture_extent(output));
    const imaging_defocus plain = record;
    const auto stated = [&] {
        const Field_site site(Surface_location{float3(at, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)}, plain.time, plain.lens.exposure.shutter.seconds);
        const imaging_defocus here = fields_followed(fields, shared_fields(), site, Field_textures{pictures, extent}, plain);
        const auto measured = [&] { return lens_blur(here.lens, float2(here.zone), float2(here.strength), inverse_distance(depth.read(position).r), at / extent); };
        return metal::is_null_texture(depth) ? here.radius : measured();
    };
    const auto kept = [&] {
        const float share = shares.sample(linear, at / extent).r;
        return metal::isfinite(share) ? metal::saturate(share) : 0.0F;
    };
    const float radius = finite_radius(metal::is_null_texture(radii) ? stated() : radii.read(position).r / extent.y);
    output.write(float4((metal::is_null_texture(shares) ? 1.0F : kept()) * metal::clamp(radius, -plain.limit, plain.limit) * extent.y), position);
}

[[kernel]] void imaging_defocus_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_blur [[texture(1)]],
    metal::texture2d<float, metal::access::read> light [[texture(2)]],
    metal::texture2d<float, metal::access::read> blur [[texture(3)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Blurred_plane plane = Blurred_plane::of(light, blur, record, level);
    const uint2 size = texture_extent(light);
    const float2 scale = float2(size) / float2(texture_extent(output));
    const metal::float2x4 sum =
        fold_footprint(Footprint(shading::sample_position(position) * scale, scale), size, metal::float2x4(0.0F), [&](const uint2 at, const float area, const metal::float2x4 held) {
            const Blurred_texel found = plane.at(int2(at));
            const auto kept = [&] {
                const float weight = area * plane.passed(found.radius);
                const Pupil_light lit = plane.lit(int2(at), found.share);
                const float share = weight * lit.share.a;
                return held + metal::float2x4(weight * lit.light, float4(share * found.radius, share, 0.0F, 0.0F));
            };
            return found.share > 0.0F ? kept() : held;
        });
    output.write(sum[0], position);
    output_blur.write(float4(plane.level.side * safe_div(sum[1].x, sum[1].y), sum[1].y, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_defocus_gathered(metal::texture2d<float, metal::access::write> own_light [[texture(0)]],
    metal::texture2d<float, metal::access::write> own_share [[texture(1)]],
    metal::texture2d<float, metal::access::write> behind_light [[texture(2)]],
    metal::texture2d<float, metal::access::write> behind_share [[texture(3)]],
    metal::texture2d<float, metal::access::read> light [[texture(4)]],
    metal::texture2d<float, metal::access::read> blur [[texture(5)]],
    metal::texture2d<float, metal::access::sample> coarse_light [[texture(6)]],
    metal::texture2d<float, metal::access::sample> coarse_share [[texture(7)]],
    metal::texture2d<float, metal::access::sample> farther_light [[texture(8)]],
    metal::texture2d<float, metal::access::sample> farther_share [[texture(9)]],
    metal::texture2d<float, metal::access::sample> glass [[texture(10)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint widest;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(light);
    const Lens lens = record.lens;
    const Lens_pupil pupil = lens.pupil;
    const Blurred_plane plane = Blurred_plane::of(light, blur, record, level);
    const Blur_window window = Blur_window::of(pupil, plane);
    const float arriving = arriving_radius(plane, window, position - local, group, {lane, group.x * group.y}, widest);
    const auto opening = lens_opening(pupil, lens.field(shading::sample_position(position), float2(extent)), glass_of(glass, pupil.iris.circumradius));
    const Level_light here = level_light(plane, window, float4(record.channel_scale), position, arriving, opening);
    const Pupil_light coarse = upsampled(coarse_light, coarse_share, position, extent);
    const Pupil_light joined = coarse.within(here.own.share);
    const Pupil_light behind = here.behind + joined + upsampled(farther_light, farther_share, position, extent).within(here.own.share + joined.share);
    const Pupil_light own = plane.level.side < 0.0F ? coarse.over(here.own) : here.own;
    own_light.write(own.light, position);
    own_share.write(own.share, position);
    write_bound(behind_light, behind.light, position);
    write_bound(behind_share, behind.share, position);
}

[[kernel]] void imaging_defocus_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> blur [[texture(2)]],
    metal::texture2d<float, metal::access::sample> front_light [[texture(3)]],
    metal::texture2d<float, metal::access::sample> front_share [[texture(4)]],
    metal::texture2d<float, metal::access::sample> coarse_light [[texture(5)]],
    metal::texture2d<float, metal::access::sample> coarse_share [[texture(6)]],
    metal::texture2d<float, metal::access::sample> farther_light [[texture(7)]],
    metal::texture2d<float, metal::access::sample> farther_share [[texture(8)]],
    metal::texture2d<float, metal::access::sample> glass [[texture(9)]],
    metal::texture2d<float, metal::access::read> hidden [[texture(10)]],
    metal::texture2d<float, metal::access::read> grain [[texture(11)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint widest[2];
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(scene);
    const Lens lens = record.lens;
    const Lens_pupil pupil = lens.pupil;
    const Worker worker{lane, group.x * group.y};
    const auto opening = lens_opening(pupil, lens.field(shading::sample_position(position), float2(extent)), glass_of(glass, pupil.iris.circumradius));
    const auto sided = [&](const float side, threadgroup metal::atomic_uint& arrived) __attribute__((always_inline)) {
        const Blurred_plane plane =
            Blurred_plane::of(scene, blur, record, with<&imaging_defocus_level::side, &imaging_defocus_level::hidden>(imaging_defocus_level(level), side, side < 0.0F ? 0.0F : level.hidden));
        const Blur_window window = Blur_window::of(pupil, plane);
        return level_light(plane, window, float4(record.channel_scale), position, arriving_radius(plane, window, position - local, group, worker, arrived), opening);
    };
    const Level_light front = sided(-1.0F, widest[0]);
    const Level_light back = sided(1.0F, widest[1]);
    const Pupil_light near_light = upsampled(front_light, front_share, position, extent).over(front.own);
    const Pupil_light far_light = back.own.over(upsampled(coarse_light, coarse_share, position, extent)).over(upsampled(farther_light, farther_share, position, extent) + back.behind);
    const bool stated = !metal::is_null_texture(hidden);
    const auto layered = [&] { return near_light.over(far_light).over({highlights_raised(hidden.read(position), record.highlights), float4(1.0F)}); };
    const Pupil_light whole = stated ? layered() : near_light.over(far_light.filling());
    const float4 light = highlights_lowered(safe_div(whole.light, whole.share), record.highlights);
    output.write(light + read_or(grain, position, float4(0.0F)), position);
}

[[host_name("imaging_defocus_shapes")]] [[kernel]] void defocus_shapes(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> glass [[texture(1)]], constant imaging_defocus_shapes& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Lens_pupil pupil = record.pupil;
    const uint2 cells(record.columns, record.rows);
    const uint2 side = texture_extent(output) / cells;
    const uint2 cell = position / side;
    const float2 share = float2(cell) / float2(metal::max(cells, 2U) - 1U);
    const float radius = metal::mix(record.radii.x, record.radii.y, share.y);
    const float2 field = metal::mix(float2(record.first), float2(record.last), share.x);
    const auto opening = lens_opening(pupil, field, glass_of(glass, pupil.iris.circumradius));
    const float2 landed = float2(int2(position - cell * side) - int2(side / 2U));
    output.write(metal::all(cell < cells) ? opening(landed, metal::abs(radius) * float4(record.channel_scale), radius < 0.0F ? -1.0F : 1.0F) : float4(0.0F), position);
}

// --- [RADIUS]

[[stitchable]] auto defocus_radius(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Defocus_radius record = parameters_of<Defocus_radius>(step);
    const float2 uv = shading::sample_position(position) / float2(extent);
    const float factor = varied(record.scale, uv);
    return float4(float3(factor != 0.0F ? record(inverse_distance(color.r), uv, float(extent.y), factor) : 0.0F), 1.0F);
}

[[kernel]] void defocus_magnitude(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> radius [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(metal::abs(radius.read(position)), position);
}

[[kernel]] void defocus_limited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> limit [[texture(2)]]) {
    const uint2 position = grid_position();
    const float signed_radius = finite_radius(radius.read(position).r);
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), limit.read(position).r), signed_radius)), position);
}

// --- [DOWNSAMPLING]

[[kernel]] void defocus_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radius [[texture(3)]]) {
    const uint2 position = grid_position();
    const Defocus_reduction sample = downsample_defocus(position, texture_extent(output), source, radius, [](const uint2) { return 0.0F; });
    output.write(sample.image, position);
    output_radius.write(float4(sample.radius), position);
}

[[kernel]] void defocus_reduce_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::write> output_depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]]) {
    const uint2 position = grid_position();
    const Defocus_reduction sample = downsample_defocus(position, texture_extent(output), source, radius, [&](const uint2 at) { return inverse_distance(depth.read(at).r); });
    const float2 inverse = sample.weighted_inverse_depth;
    output.write(sample.image, position);
    output_radius.write(float4(sample.radius), position);
    output_depth.write(float4(inverse.x > 0.0F ? inverse.y / inverse.x : inverse.y > 0.0F ? INFINITY : NAN), position);
}

// --- [GATHER]

[[kernel]] void defocus_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(3)]],
    constant Defocus_gather& record [[buffer(0)]]) {
    output.write(gather_defocus_layers(source, radii, extremes, record).image, grid_position());
}

[[kernel]] void defocus_layers(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> foreground [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radii [[texture(3)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(4)]],
    constant Defocus_gather& record [[buffer(0)]]) {
    const Defocus_layers layers = gather_defocus_layers(source, radii, extremes, record);
    output.write(layers.image, grid_position());
    foreground.write(layers.foreground, grid_position());
}

// --- [RESOLUTION]

[[kernel]] void defocus_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radius [[texture(2)]],
    metal::texture2d<float, metal::access::sample> fine [[texture(3)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(4)]],
    metal::texture2d<float, metal::access::sample> foreground [[texture(5)]],
    constant float4& channel_scale [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 size = float2(texture_extent(output));
    const float2 uv = shading::sample_position(position) / size;
    const float own = finite_radius(radius.read(position).r);
    const float4 spread = metal::abs(own) * channel_scale / size.y;
    const float4 half_texels = 2.0F * spread * float(fine.get_height());
    const float4 sharp = metal::exp2(-half_texels * half_texels);
    const auto enlarged = [&](const metal::texture2d<float, metal::access::sample> level) { return cubic_bspline(level, uv * float2(texture_extent(level))); };
    const auto focused = [&] {
        const float4 front = own >= 0.0F && !metal::is_null_texture(foreground) ? enlarged(foreground) : float4(0.0F);
        return front + (1.0F - front.a) * source.read(position);
    };
    const auto blurred = [&] {
        const float4 broad = fine.get_height() == wide.get_height() ? float4(1.0F) : metal::smoothstep(float4(coarse_blend_radii.x), float4(coarse_blend_radii.y), spread * float(wide.get_height()));
        const float4 near_level = metal::any(broad < 1.0F) ? enlarged(fine) : float4(0.0F);
        const float4 far_level = metal::any(broad > 0.0F) ? enlarged(wide) : float4(0.0F);
        return metal::mix(near_level, far_level, broad);
    };
    const float4 detail = metal::any(sharp > 0.0F) ? focused() : float4(0.0F);
    output.write(metal::any(sharp < 1.0F) ? metal::mix(blurred(), detail, sharp) : detail, position);
}
