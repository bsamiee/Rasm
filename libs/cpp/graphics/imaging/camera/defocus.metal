#include <metal_stdlib>

#include "defocus.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "lens.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint level_count = uint(imaging_defocus_level_limit);
constexpr constant uint tile_side = uint(imaging_defocus_tile);
constexpr constant uint widest_reach = uint(imaging_defocus_detail_limit);
constexpr constant float faintest_shape = 0x1p-5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Blurred_texel {
    float radius;
    float share;
};

struct Passing {
    float octave;
    float4 even;
    float4 own;
};

struct Blur_level {
    metal::texture2d<float, metal::access::read> light;
    metal::texture2d<float, metal::access::read> blur;
    imaging_defocus_level level;
    float4 scale;
    float2 support;
    float2 detail;
    float stops;
    metal_wrap_mode_code border;

    static auto of(
        const metal::texture2d<float, metal::access::read> light, const metal::texture2d<float, metal::access::read> blur, constant imaging_defocus& record, const imaging_defocus_level level)
        -> Blur_level {
        const Lens_pupil pupil = record.lens.pupil;
        const float2 stretch(1.0F / pupil.iris.squeeze, 1.0F);
        const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
        return {
            light,
            blur,
            level,
            float4(record.channel_scale) / widest_of(float4(record.channel_scale)),
            axes * (level.spread * metal::min(pupil.iris.squeeze, 1.0F)),
            float2(record.detail, metal::max(record.detail, record.highlight_detail)),
            record.highlights,
            record.border
        };
    }

    // --- [TEXELS]

    static auto widest_of(const float4 channels) -> float { return metal::max(metal::max3(channels.r, channels.g, channels.b), channels.a); }

    auto at(const int2 place) const -> Blurred_texel {
        const auto edge = border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : border;
        const float4 stored = metal::is_null_texture(blur) ? float4(level.radius, 0.0F, 0.0F, 1.0F) : texel(blur, place, edge, edge);
        const float radius = metal::isfinite(stored.r) ? stored.r : 0.0F;
        const bool counted = (radius < 0.0F) == (level.side < 0.0F);
        return {metal::min(metal::abs(radius), level.limit), !counted ? 0.0F : level.level == 0.0F ? 1.0F : stored.g};
    }

    auto lit(const int2 place, const Blurred_texel found) const -> Pupil_light {
        const float4 color = texel(light, place, border, border);
        const auto passed = [&] {
            const float4 held = arrived(octaves(found.radius, detail.x), level.level);
            return Pupil_light{color, found.share * held / widest_of(held)};
        };
        return level.level == 0.0F ? Pupil_light{highlights_raised(color, stops), float4(level.layered != 0U ? color.a : 1.0F)} : passed();
    }

    // --- [LEVELS]

    auto octaves(const float radius, const float texels) const -> float4 {
        const float4 finer = metal::max(metal::log2(level.spread * radius * scale / texels) + 2.0F / 3.0F, 0.0F);
        const float4 whole = metal::floor(finer);
        return metal::min(whole + metal::saturate(3.0F * (finer - whole) - 1.0F), level.last);
    }

    auto arrived(const float4 octave, const float at) const -> float4 { return metal::clamp(octave - at + 1.0F, metal::max(level.hidden, FLT_MIN), 1.0F); }

    auto passing(const float radius, const float4 color) const -> Passing {
        const float4 octave = octaves(radius, detail.x);
        const float4 goes = arrived(octave, level.level + 1.0F) / arrived(octave, level.level);
        const auto shaped = [&] {
            const float across = radius * level.texels;
            const float shown = metal::max3(color.r, color.g, color.b) / (M_PI_F * across * across);
            const float4 finer = metal::clamp(octaves(radius, detail.y) - level.level, level.hidden, 1.0F);
            return metal::min(metal::mix(goes, finer, metal::saturate(0.5F * metal::log2(shown / faintest_shape))), goes);
        };
        return {widest_of(octave), goes, metal::any(goes > level.hidden + FLT_EPSILON) ? shaped() : goes};
    }

    // --- [REACH]

    auto widest() const -> float { return metal::min(level.limit * level.texels, detail.x / level.spread); }

    auto reach(const float radius) const -> int2 { return int2(metal::clamp(metal::ceil(radius * support + 0.5F) - 1.0F, 0.0F, float(widest_reach))); }

    auto separation(const float2 gap) const -> float { return metal::length_squared(metal::max(gap - 0.5F, 0.0F) / support); }
};

struct Arrived {
    metal::float4x4 light;
    metal::float4x4 share;
    float3 shapes;
    Pupil_light hidden;

    auto band(const int at) const -> Pupil_light { return {light[at], share[at]}; }
};

struct Level_light {
    Pupil_light own;
    float3 shapes;
};

struct Blurred_levels {
    const thread metal::array<metal::texture2d<float, metal::access::read>, level_count>& reaches;
    const thread metal::array<metal::texture2d<float, metal::access::sample>, level_count>& light;
    const thread metal::array<metal::texture2d<float, metal::access::sample>, level_count>& share;
    float2 place;

    auto reached(const uint level) const -> bool {
        const auto touched = [&] { return reaches[level].read(uint2(place * float2(texture_extent(share[level]))) / tile_side).r > 0.0F; };
        return !metal::is_null_texture(share[level]) && touched();
    }

    auto behind(const Pupil_light nearer, const uint level) const -> Pupil_light {
        const auto joined = [&] { return nearer.over({enlarged(light[level], place), enlarged(share[level], place)}); };
        return metal::any(nearer.share < 1.0F) && reached(level) ? joined() : nearer;
    }

    static auto enlarged(const metal::texture2d<float, metal::access::sample> image, const float2 place) -> float4 {
        return metal::is_null_texture(image) ? float4(0.0F) : cubic_bspline(image, place * float2(texture_extent(image)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPENING]

[[gnu::always_inline]] inline auto glass_of(const metal::texture2d<float, metal::access::sample> opening, const float circumradius) {
    return [=](const float2 point, const float spacing) __attribute__((always_inline)) {
        constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        const float across = 0.5F / circumradius;
        const float deviation = metal::rsqrt(12.0F) * across * spacing * float(uint(lens_opening_side));
        return metal::is_null_texture(opening) ? float4(1.0F) : opening.sample(trilinear, across * point + 0.5F, metal::level(imaging_downsample_level(deviation)));
    };
}

[[gnu::always_inline]] inline auto opening_at(constant imaging_defocus& record, const metal::texture2d<float, metal::access::sample> glass, const float2 place, const float2 extent) {
    const Lens lens = record.lens;
    return lens_opening(lens.pupil, lens.field(place * extent, extent), glass_of(glass, lens.pupil.iris.circumradius));
}

// --- [RADIUS]

[[gnu::always_inline]] inline auto lens_blur(const Lens lens, const float2 zone, const float2 strength, const float inverse, const float2 uv) -> float {
    const float sharp = lens.sharp(uv * extent_of(lens.projection));
    const float2 kept = zone * sharp;
    const float nearer = kept.x < 1.0F ? sharp / (1.0F - kept.x) : INFINITY;
    const float farther = sharp / (1.0F + kept.y);
    const float apart = inverse < farther ? farther - inverse : inverse > nearer ? nearer - inverse : 0.0F;
    return lens_spread(lens.focus) * (apart < 0.0F ? strength.x : strength.y) * apart;
}

// --- [GATHERING]

inline auto left_open(const float3 taken) -> float3 { return metal::saturate(1.0F - (1.0F + 0x1p-5F) * taken); }

template <typename Opening>
[[gnu::always_inline]] inline auto arriving_light(const Blur_level plane,
    const uint2 position,
    const float2 place,
    const float arriving,
    const float4 scale,
    const thread metal::array<metal::texture2d<float, metal::access::sample>, level_count>& coarser,
    const Opening opening) -> Level_light {
    constexpr uint side = 2U * widest_reach + 1U;
    const float wide = plane.widest();
    const bool stands = plane.level.hidden > 0.0F && plane.level.side > 0.0F && plane.level.level == plane.level.last;
    const int2 reach = plane.reach(stands ? metal::max(arriving, wide) : arriving);
    const uint2 span = uint2(2 * reach + 1);
    const auto shares = collected<level_count>([&](const uint at) { return arriving > wide ? Blur_level::widest_of(Blurred_levels::enlarged(coarser[at], place)) : 0.0F; });
    const auto taken_before = [&](const float octave) {
        return fold(Steps<level_count>(), 0.0F, [&](const uint at, const float held) { return held + shares[at] * metal::saturate(plane.level.side * (octave - float(at))); });
    };
    const Pupil_light none{float4(0.0F), float4(0.0F)};
    const Arrived arrived =
        fold(Steps<side * side>(span.x * span.y), Arrived{metal::float4x4(0.0F), metal::float4x4(0.0F), float3(0.0F), none}, [&](const uint index, const Arrived held) __attribute__((always_inline)) {
            const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
            const Blurred_texel found = plane.at(int2(position) + at);
            const float radius = found.radius * plane.level.texels;
            const float separation = plane.separation(metal::abs(float2(at)));
            const float near = stands ? metal::max(1.0F - separation / (wide * wide), 0.0F) : 0.0F;
            const bool lands = separation <= radius * radius;
            const auto added = [&]() __attribute__((always_inline)) {
                const Pupil_light lit = plane.lit(int2(position) + at, found);
                const Passing passing = plane.passing(found.radius, lit.light);
                const float4 share = lands && metal::any(passing.own < 1.0F) ? opening(-float2(at), radius * scale, plane.level.side) : float4(0.0F);
                const float4 kept = (1.0F - passing.even) * share;
                const float4 shaped = passing.even - passing.own;
                const float4 band = metal::saturate(1.0F - metal::abs(3.0F * metal::min(radius * plane.level.spread / plane.detail.x, 1.0F) - float4(0.0F, 1.0F, 2.0F, 3.0F)));
                const auto banded = [&](const float4 value) { return metal::float4x4(band.x * value, band.y * value, band.z * value, band.w * value); };
                return Arrived{
                    held.light + banded(kept * lit.light),
                    held.share + banded(kept * lit.share),
                    held.shapes + (metal::any(shaped > 0.0F) ? left_open(float3(taken_before(passing.octave))) * (shaped * share * lit.light).rgb : float3(0.0F)),
                    held.hidden + Pupil_light{near * passing.even * lit.light, near * passing.even * lit.share}
                };
            };
            return found.share > 0.0F && (lands || near > 0.0F) ? added() : held;
        });
    const auto front = [&] { return Level_light{arrived.band(3).over(arrived.band(2)).over(arrived.band(1)).over(arrived.band(0)), arrived.shapes}; };
    const auto back = [&] {
        const Pupil_light own = arrived.band(0).over(arrived.band(1)).over(arrived.band(2)).over(arrived.band(3));
        return Level_light{own.over(arrived.hidden), arrived.shapes * left_open(own.share.rgb)};
    };
    return plane.level.side < 0.0F ? front() : back();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [LEVELS]

[[kernel]] void imaging_defocus_radii(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::sample> shares [[texture(3)]],
    constant imaging_defocus& record [[buffer(0)]],
    const device uchar* fields [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float2 extent = float2(texture_extent(output));
    const imaging_defocus plain = record;
    const auto stated = [&] {
        const Field_site site(Surface_location{float3(at, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)}, plain.time, plain.lens.exposure.shutter.seconds);
        const imaging_defocus here = fields_followed(fields, shared_fields(fields_form), site, Field_textures::behind(fields, extent), plain);
        const auto measured = [&] { return lens_blur(here.lens, float2(here.zone), float2(here.strength), inverse_distance(depth.read(position).r), at / extent); };
        return metal::is_null_texture(depth) ? here.radius : measured();
    };
    const auto finite = [](const float value) { return metal::isfinite(value) ? value : 0.0F; };
    const float share = metal::is_null_texture(shares) ? 1.0F : metal::saturate(finite(shares.sample(linear, at / extent).r));
    const float radius = finite(metal::is_null_texture(radii) ? stated() : radii.read(position).r / extent.y);
    output.write(float4(share * metal::clamp(radius, -plain.limit, plain.limit) * extent.y), position);
}

[[kernel]] void imaging_defocus_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_blur [[texture(1)]],
    metal::texture2d<float, metal::access::read> light [[texture(2)]],
    metal::texture2d<float, metal::access::read> blur [[texture(3)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Blur_level plane = Blur_level::of(light, blur, record, level);
    const uint2 size = texture_extent(light);
    const float2 scale = float2(size) / float2(texture_extent(output));
    const metal::float2x4 sum =
        fold_footprint(Footprint(shading::sample_position(position) * scale, scale), size, metal::float2x4(0.0F), [&](const uint2 at, const float area, const metal::float2x4 held) {
            const Blurred_texel found = plane.at(int2(at));
            const auto passed = [&] {
                const Pupil_light lit = plane.lit(int2(at), found);
                const float4 weight = area * plane.passing(found.radius, lit.light).own;
                const float share = Blur_level::widest_of(weight * lit.share);
                return held + metal::float2x4(weight * lit.light, float4(share * found.radius, share, 0.0F, 0.0F));
            };
            return found.share > 0.0F ? passed() : held;
        });
    output.write(sum[0], position);
    output_blur.write(float4(plane.level.side * safe_div(sum[1].x, sum[1].y), sum[1].y, 0.0F, 1.0F), position);
}

// --- [REACH]

[[kernel]] void imaging_defocus_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> blur [[texture(2)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Blur_level plane = Blur_level::of(light, blur, record, level);
    const uint2 first = tile_side * position;
    const uint2 span = metal::min(texture_extent(light) - first, tile_side);
    const float widest = fold(Steps<tile_side * tile_side>(span.x * span.y), 0.0F, [&](const uint index, const float held) {
        const int2 at = int2(first + uint2(index % span.x, index / span.x));
        const Blurred_texel found = plane.at(at);
        const float radius = found.radius * plane.level.texels;
        const auto stays = [&] { return Blur_level::widest_of(metal::select(float4(0.0F), radius * plane.scale, plane.passing(found.radius, plane.lit(at, found).light).own < 1.0F)); };
        return radius > held && found.share > 0.0F ? metal::max(held, stays()) : held;
    });
    output.write(float4(widest), position);
}

[[kernel]] void imaging_defocus_reach(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> tiles [[texture(1)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    constexpr uint most = widest_reach / tile_side + 2U;
    constexpr uint side = 2U * most + 1U;
    constexpr float smoothing = 2.0F;
    const uint2 position = grid_position();
    const Blur_level plane = Blur_level::of(tiles, tiles, record, level);
    const float past = smoothing + (plane.border == metal_wrap_mode_code_periodic ? float(tile_side) : 0.0F);
    const float widest = fold(Steps<side * side>(), 0.0F, [&](const uint index, const float held) {
        const int2 at = int2(uint2(index % side, index / side)) - int(most);
        const float radius = texel(tiles, int2(position) + at, plane.border, plane.border).r;
        const float2 gap = metal::max(float2(metal::max(metal::abs(at) * int(tile_side) - int(tile_side) + 1, 0)) - past, 0.0F);
        return radius > held && plane.separation(gap) <= radius * radius ? radius : held;
    });
    output.write(float4(widest), position);
}

// --- [LIGHT]

[[kernel]] void imaging_defocus_gather(metal::texture2d<float, metal::access::write> own_light [[texture(0)]],
    metal::texture2d<float, metal::access::write> own_share [[texture(1)]],
    metal::texture2d<float, metal::access::write> shapes [[texture(2)]],
    metal::texture2d<float, metal::access::read> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> blur [[texture(4)]],
    metal::texture2d<float, metal::access::sample> glass [[texture(5)]],
    metal::texture2d<float, metal::access::read> reaches [[texture(6)]],
    metal::texture2d<float, metal::access::sample> coarser_shapes [[texture(7)]],
    const metal::array<metal::texture2d<float, metal::access::sample>, level_count> coarser [[texture(8)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(light));
    const float2 place = shading::sample_position(position) / extent;
    const Blur_level plane = Blur_level::of(light, blur, record, level);
    const Level_light arrived = arriving_light(plane, position, place, reaches.read(position / tile_side).r, float4(record.channel_scale), coarser, opening_at(record, glass, place, extent));
    const float3 open = plane.level.side < 0.0F ? float3(1.0F) : left_open(arrived.own.share.rgb);
    own_light.write(arrived.own.light, position);
    own_share.write(arrived.own.share, position);
    write_bound(shapes, float4(arrived.shapes + open * Blurred_levels::enlarged(coarser_shapes, place).rgb, 0.0F), position);
}

[[kernel]] void imaging_defocus_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> blur [[texture(2)]],
    metal::texture2d<float, metal::access::sample> glass [[texture(3)]],
    metal::texture2d<float, metal::access::read> hidden [[texture(4)]],
    metal::texture2d<float, metal::access::read> grain [[texture(5)]],
    metal::texture2d<float, metal::access::sample> front_shapes [[texture(6)]],
    metal::texture2d<float, metal::access::sample> back_shapes [[texture(7)]],
    const metal::array<metal::texture2d<float, metal::access::read>, level_count> front_reaches [[texture(8)]],
    const metal::array<metal::texture2d<float, metal::access::sample>, level_count> front_light [[texture(8 + imaging_defocus_level_limit)]],
    const metal::array<metal::texture2d<float, metal::access::sample>, level_count> front_share [[texture(8 + 2 * imaging_defocus_level_limit)]],
    const metal::array<metal::texture2d<float, metal::access::read>, level_count> back_reaches [[texture(8 + 3 * imaging_defocus_level_limit)]],
    const metal::array<metal::texture2d<float, metal::access::sample>, level_count> back_light [[texture(8 + 4 * imaging_defocus_level_limit)]],
    const metal::array<metal::texture2d<float, metal::access::sample>, level_count> back_share [[texture(8 + 5 * imaging_defocus_level_limit)]],
    constant imaging_defocus& record [[buffer(0)]],
    constant imaging_defocus_level& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(scene));
    const float2 place = shading::sample_position(position) / extent;
    const auto opening = opening_at(record, glass, place, extent);
    const Blurred_levels front{front_reaches, front_light, front_share, place};
    const Blurred_levels back{back_reaches, back_light, back_share, place};
    const auto finest = [&](const float side, const Blurred_levels levels) __attribute__((always_inline)) {
        const Blur_level plane =
            Blur_level::of(scene, blur, record, with<&imaging_defocus_level::side, &imaging_defocus_level::hidden>(imaging_defocus_level(level), side, side < 0.0F ? 0.0F : level.hidden));
        const float arriving = read_or(levels.reaches[0U], position / tile_side, float4(0.0F)).r;
        return arriving_light(plane, position, place, arriving, float4(record.channel_scale), levels.share, opening);
    };
    const Level_light front_finest = finest(-1.0F, front);
    const Level_light back_finest = finest(1.0F, back);
    const Steps<level_count> coarser(uint(level.last));
    const Pupil_light none{float4(0.0F), float4(0.0F)};
    const Pupil_light front_light_joined = fold(coarser, none, [&](const uint step, const Pupil_light held) { return front.behind(held, coarser.count - step); }).over(front_finest.own);
    const Pupil_light back_light_joined = fold(coarser, back_finest.own, [&](const uint step, const Pupil_light held) { return back.behind(held, step + 1U); });
    const auto layered = [&] { return front_light_joined.over(back_light_joined).over({highlights_raised(hidden.read(position), record.highlights), float4(1.0F)}); };
    const Pupil_light whole = metal::is_null_texture(hidden) ? front_light_joined.over(back_light_joined.filling()) : layered();
    const float3 behind_shapes = back_finest.shapes + left_open(back_finest.own.share.rgb) * Blurred_levels::enlarged(back_shapes, place).rgb;
    const float3 shapes = front_finest.shapes + Blurred_levels::enlarged(front_shapes, place).rgb + left_open(front_light_joined.share.rgb) * behind_shapes;
    const float4 light = highlights_lowered(safe_div(whole.light, whole.share) + float4(shapes, 0.0F), record.highlights);
    output.write(light + read_or(grain, position, float4(0.0F)), position);
}

// --- [SHAPES]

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
