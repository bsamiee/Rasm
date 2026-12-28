#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "sites.hpp"
#include "stippling.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_levels = 15U;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto split(const float share, const float2 masses) -> float2 {
    const float whole = masses.x + masses.y;
    const float first = whole > 0.0F ? masses.x / whole : 0.5F;
    return share < first ? float2(0.0F, share / first) : float2(1.0F, metal::min((share - first) / metal::max(1.0F - first, FLT_MIN), 1.0F - FLT_EPSILON));
}

inline auto dot_number(const uint2 cell, const uint columns) -> uint { return 1U + cell.x + columns * cell.y; }

inline auto dot_cell(const uint number, const uint columns) -> uint2 { return uint2((number - 1U) % columns, (number - 1U) / columns); }

inline auto pixel_under(const float2 place, const uint2 extent) -> uint2 { return metal::min(uint2(metal::max(place, 0.0F)), extent - 1U); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TOTALS]

[[kernel]] void imaging_stipple_darkness(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const constant imaging_stipple& stipple [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    const float tone = metal::saturate(color.a) * (1.0F - metal::saturate(luminance(color, float3(stipple.luminance))));
    output.write(tone > stipple.faint ? float4(metal::powr(tone, stipple.power), tone, 0.0F, 0.0F) : float4(0.0F), at);
}

[[kernel]] void imaging_stipple_total(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(finer);
    const float sum = fold(Steps<4U>(), 0.0F, [&](const uint index, const float held) {
        const uint2 child = 2U * at + uint2(index % 2U, index / 2U);
        return metal::all(child < extent) ? held + finer.read(child).r : held;
    });
    output.write(float4(sum), at);
}

// --- [SITES]

[[kernel]] void imaging_stipple_start(metal::texture2d<float, metal::access::write> sites [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, most_levels> totals [[texture(3)]],
    const constant imaging_stipple& stipple [[buffer(0)]]) {
    struct Descent {
        uint2 cell;
        float2 share;
    };

    const uint2 at = grid_position();
    const uint dot = dot_number(at, sites.get_width()) - 1U;
    const uint2 extent = texture_extent(totals[0]);
    const auto started = [&] {
        const uint levels = sequence_depth(metal::max(extent.x, extent.y));
        const float2 even = sample_sequence(uint2(0U), 0U, stipple.seed, stipple.dots)(dot).square;
        const float2 share = metal::fract(even + stipple.jitter * unit_draws(int2(at), stipple.seed).xy);
        const float whole = totals[levels].read(uint2(0U)).r;
        const Descent found = fold(Steps<most_levels>(levels), Descent{uint2(0U), share}, [&](const uint step, const Descent held) {
            const uint level = levels - 1U - step;
            const uint2 corner = 2U * held.cell;
            const auto mass = [&](const uint2 offset) {
                const uint2 child = corner + offset;
                return metal::all(child < texture_extent(totals[level])) ? totals[level].read(child).r : 0.0F;
            };
            const float4 masses(mass(uint2(0U)), mass(uint2(1U, 0U)), mass(uint2(0U, 1U)), mass(uint2(1U)));
            const float2 across = split(held.share.x, masses.xy + masses.zw);
            const float2 down = split(held.share.y, across.x > 0.0F ? masses.yw : masses.xz);
            return Descent{corner + uint2(float2(across.x, down.x)), float2(across.y, down.y)};
        });
        return dot < stipple.dots && whole > 0.0F ? float4(float2(found.cell) + found.share, 0.0F, 1.0F) : float4(-1.0F, -1.0F, 0.0F, 0.0F);
    };
    const auto carried = [&] {
        const float4 held = before.read(at);
        const motion_field field = stipple.motion;
        const auto movement = shading::Motion_reader::over(motion, field, float2(extent));
        const float elapsed = field.span < 0.0F ? -field.span : stipple.interval;
        const shading::Motion moved = movement(held.xy, elapsed, -elapsed);
        const float2 place = held.xy + moved.offset;
        const bool stays = held.x >= 0.0F && moved.confidence > 0.5F && shading::inside_extent(place, extent) && !movement.cut(place, -elapsed);
        return stays ? float4(place, held.zw) : started();
    };
    sites.write(metal::is_null_texture(before) ? started() : carried(), at);
}

[[kernel]] void imaging_stipple_claim(
    metal::texture2d<float, metal::access::read> sites [[texture(0)]], metal::texture2d<float, metal::access::read> darkness [[texture(1)]], device metal::atomic_uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 place = sites.read(at).xy;
    const uint2 pixel = pixel_under(place, texture_extent(darkness));
    static_cast<void>(place.x >= 0.0F ? metal::atomic_fetch_max_explicit(owners + pixel.x + darkness.get_width() * pixel.y, dot_number(at, sites.get_width()), metal::memory_order_relaxed) : 0U);
}

[[kernel]] void imaging_stipple_mask(metal::texture2d<float, metal::access::write> mask [[texture(0)]], const device uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    mask.write(float4(owners[at.x + mask.get_width() * at.y] != 0U), at);
}

[[kernel]] void imaging_stipple_ground(
    metal::texture2d<uint, metal::access::write> numbers [[texture(0)]], metal::texture2d<float, metal::access::read> nearest [[texture(1)]], const device uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    const int2 site = labeled_sites(nearest.read(at)).xy;
    numbers.write(uint4(site.x >= 0 ? owners[uint(site.x) + numbers.get_width() * uint(site.y)] : 0U), at);
}

[[kernel]] void imaging_stipple_move(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(2)]],
    metal::texture2d<float, metal::access::read> mask [[texture(3)]],
    const device Numbered_sum* const sums [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint number = dot_number(at, sites.get_width());
    const uint2 extent = texture_extent(numbers);
    const float4 held = sites.read(at);
    const auto moved = [&] {
        const uint2 pixel = pixel_under(held.xy, extent);
        const float4 total = sums[number - 1U].total();
        const auto displaced = [&] {
            const uint phase = pcg(uint3(at, stipple.seed)).x % 8U;
            return fold(
                Steps<8U>(),
                held.xy,
                [&](const uint step, const float2 place) {
                    const uint ring = (phase + step) % 8U;
                    const int cell = int(ring + ring / 4U);
                    const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
                    return metal::all(next < extent) && mask.read(next).r == 0.0F ? shading::sample_position(next) : place;
                },
                [&](const float2 place) { return metal::all(place == held.xy); });
        };
        const auto centered = [&] { return metal::clamp(metal::mix(held.xy, total.xy / total.z, stipple.relaxation), float2(0.5F), float2(extent) - 0.5F); };
        return float4(total.z > 0.0F ? centered() : numbers.read(pixel).x != number ? displaced() : held.xy, total.w, 1.0F);
    };
    output.write(held.x >= 0.0F ? moved() : held, at);
}

// --- [DRAWING]

[[kernel]] void imaging_stipple_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> darkness [[texture(2)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(3)]],
    metal::texture2d<float, metal::access::read> sites [[texture(4)]],
    metal::texture2d<float> form [[texture(5)]],
    metal::texture2d<float> stamp [[texture(6)]],
    const device Numbered_sum* const sums [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(numbers);
    const float2 image = float2(extent);
    const float2 limits = metal::min(image.x, image.y) * float2(stipple.least_radius, stipple.greatest_radius);
    const float2 middle = shading::sample_position(at);
    const int reach = metal::max(1, int(metal::ceil(limits.y * metal::sqrt(stipple.stretch))));
    const auto covered = [&](const int2 offset) {
        const uint number = clamped(numbers, int2(at) + reach * offset).x;
        const auto drawn = [&] {
            const float2 center = sites.read(dot_cell(number, sites.get_width())).xy;
            const float carried = sums[number - 1U].total().w;
            const float stated = metal::mix(limits.x, limits.y, metal::sqrt(darkness.read(pixel_under(center, extent)).g));
            const float radius = metal::clamp(metal::mix(stated, metal::sqrt(carried * M_1_PI_F), stipple.carrying), limits.x, limits.y);
            const Orientation along = metal::is_null_texture(form) ? Orientation{float2(1.0F, 0.0F), 0.0F} : Orientation::of(form.sample(smooth, center / image).xyz);
            const float drawn_out = metal::sqrt(metal::mix(1.0F, stipple.stretch, along.coherence));
            const float2 local = (middle - center) * rotation(along.along) * float2(1.0F / drawn_out, drawn_out);
            const auto stamped = [&] {
                const float2 place = 0.5F + 0.5F * local / metal::max(radius, FLT_MIN);
                return metal::all(place >= 0.0F && place <= 1.0F) ? stamp.sample(smooth, place).r : 0.0F;
            };
            const float inside = metal::is_null_texture(stamp) ? metal::saturate((radius - metal::length(local)) / drawn_out + 0.5F) : stamped();
            return carried > 0.0F ? inside : 0.0F;
        };
        return number != 0U ? drawn() : 0.0F;
    };
    const float coverage = fold(Steps<4U>(), covered(int2(0)), [&](const uint side_of, const float held) {
        const int ahead = int(side_of & 2U) - 1;
        return metal::max(held, covered((side_of & 1U) != 0U ? int2(ahead, 0) : int2(0, ahead)));
    });
    output.write(metal::mix(associated(float4(float3(stipple.paper), stipple.covering)), associated(float4(float3(stipple.ink), stipple.inking)), coverage) * picture.read(at).a, at);
}
