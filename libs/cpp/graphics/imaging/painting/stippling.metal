#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "stippling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto darkness(const Stippling record, const float4 color) -> float {
    const float tone = 1.0F - metal::saturate(metal::dot(unpremultiply_translucent(color).rgb, float3(record.luminance)));
    return metal::saturate(color.a) * metal::powr(tone, record.power);
}

inline auto deposited(device metal::atomic_uint* const words, const uint term) -> uint {
    const uint previous = metal::atomic_fetch_add_explicit(words, term, metal::memory_order_relaxed);
    return previous > UINT_MAX - term ? metal::atomic_fetch_add_explicit(words + 1U, 1U, metal::memory_order_relaxed) : 0U;
}

inline auto split(const float share, const float2 masses) -> float2 {
    const float whole = masses.x + masses.y;
    const float first = whole > 0.0F ? masses.x / whole : 0.5F;
    return share < first ? float2(0.0F, share / first) : float2(1.0F, metal::min((share - first) / metal::max(1.0F - first, FLT_MIN), 1.0F - FLT_EPSILON));
}

inline auto total(const device uint* const words) -> float { return float(words[0]) + 0x1p32F * float(words[1]); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEEDS]

[[kernel]] void stipple_seeds(metal::texture2d<float, metal::access::write> seeds [[texture(0)]], const constant Stippling& settings [[buffer(0)]]) {
    const Stippling record = settings;
    const uint2 cell = grid_position();
    const uint2 grid = texture_extent(seeds);
    const float2 first = float2(cell * record.image() / grid);
    const float2 last = float2((cell + 1U) * record.image() / grid);
    const float2 draws = unit_draws(int2(cell), record.seed).xy;
    seeds.write(float4(metal::mix(first, last, metal::mix(float2(0.5F), draws, record.jitter)), 0.0F, 1.0F), cell);
}

[[kernel]] void stipple_stamp(
    metal::texture2d<float, metal::access::read> seeds [[texture(0)]], const constant Stippling& settings [[buffer(0)]], device metal::atomic_uint* const state [[buffer(2)]]) {
    const Stippling record = settings;
    const uint2 cell = grid_position();
    const uint dot = record.dot(cell);
    const uint2 pixel = metal::min(uint2(seeds.read(cell).xy), record.image() - 1U);
    static_cast<void>(dot < record.dots ? metal::atomic_fetch_max_explicit(state + record.pixel(pixel), record.claim(dot), metal::memory_order_relaxed) : 0U);
}

[[kernel]] void stipple_labels(metal::texture2d<float, metal::access::write> labels [[texture(0)]], const constant Stippling& settings [[buffer(0)]], const device uint* const state [[buffer(2)]]) {
    const Stippling record = settings;
    const uint2 id = grid_position();
    labels.write(site_label(int4(state[record.pixel(id)] == 0U ? int2(-1) : int2(id), -1, -1)), id);
}

// --- [RELAXATION]

[[kernel]] void stipple_measure(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    const constant Stippling& settings [[buffer(0)]],
    device metal::atomic_uint* const state [[buffer(2)]]) {
    const Stippling record = settings;
    const uint2 id = grid_position();
    const int2 nearest = labeled_sites(labels.read(id)).xy;
    const uint weight = nearest.x >= 0 ? uint(metal::rint(darkness(record, source.read(id)) * float(UCHAR_MAX))) : 0U;
    const uint owner = weight != 0U ? record.claim(metal::atomic_load_explicit(state + record.pixel(uint2(nearest)), metal::memory_order_relaxed)) : 0U;
    const auto deposit = [&](const uint dot, const uint3 moments) {
        device metal::atomic_uint* const sums = state + record.sums(dot);
        return deposited(sums, moments.x) | deposited(sums + 2U, moments.y) | deposited(sums + 4U, moments.z);
    };
    const uint3 moments = weight * uint3(id, 1U);
    const uint heard = metal::simd_max(weight != 0U ? owner : 0U);
    const bool uniform = metal::simd_all(weight == 0U || owner == heard);
    const uint3 together = metal::simd_sum(moments);
    static_cast<void>(uniform ? (metal::simd_is_first() && together.z != 0U ? deposit(heard, together) : 0U) : weight != 0U ? deposit(owner, moments) : 0U);
}

[[kernel]] void stipple_centroid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> seeds [[texture(1)]],
    const constant Stippling& settings [[buffer(0)]],
    const device uint* const state [[buffer(2)]]) {
    const Stippling record = settings;
    const uint2 cell = grid_position();
    const uint dot = record.dot(cell);
    const float2 previous = seeds.read(cell).xy;
    const uint2 pixel = metal::min(uint2(previous), record.image() - 1U);
    const auto moved = [&] {
        const device uint* const sums = state + record.sums(dot);
        const float weight = total(sums + 4U);
        const auto displaced = [&] {
            const uint phase = pcg(uint3(cell, record.seed)).x % 8U;
            return fold(
                Steps<8U>(),
                previous,
                [&](const uint step, const float2 held) {
                    const uint ring = (phase + step) % 8U;
                    const int place = int(ring + ring / 4U);
                    const uint2 next = uint2(int2(pixel) + int2(place % 3 - 1, place / 3 - 1));
                    return metal::all(next < record.image()) && state[record.pixel(next)] == 0U ? shading::sample_position(next) : held;
                },
                [&](const float2 held) { return metal::all(held == previous); });
        };
        return weight > 0.0F                                     ? metal::mix(previous, float2(total(sums), total(sums + 2U)) / weight + 0.5F, record.relaxation)
               : state[record.pixel(pixel)] != record.claim(dot) ? displaced()
                                                                 : previous;
    };
    output.write(float4(dot < record.dots ? moved() : previous, 0.0F, 1.0F), cell);
}

// --- [DOTS]

[[kernel]] void stipple_dots(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> seeds [[texture(3)]],
    const constant Stippling& settings [[buffer(0)]],
    const device uint* const state [[buffer(2)]]) {
    const Stippling record = settings;
    const uint2 id = grid_position();
    const int reach = metal::max(1, int(metal::ceil(record.greatest_radius)));
    const auto covered = [&](const int2 offset) {
        const int2 nearest = labeled_sites(clamped(labels, int2(id) + reach * offset)).xy;
        const auto dot = [&] {
            const uint2 pixel = uint2(nearest);
            const float2 center = seeds.read(record.cell(record.claim(state[record.pixel(pixel)]))).xy;
            const float size = metal::sqrt(darkness(record, source.read(pixel)));
            const float radius = metal::mix(record.least_radius, record.greatest_radius, size);
            const float opacity = record.faint > 0.0F ? metal::smoothstep(0.0F, record.faint, size) : float(size > 0.0F);
            return opacity * metal::saturate(radius + 0.5F - metal::distance(shading::sample_position(id), center));
        };
        return nearest.x >= 0 ? dot() : 0.0F;
    };
    const float coverage = fold(Steps<4U>(), covered(int2(0)), [&](const uint side, const float held) {
        const int ahead = int(side & 2U) - 1;
        return metal::max(held, covered((side & 1U) != 0U ? int2(ahead, 0) : int2(0, ahead)));
    });
    output.write(metal::mix(float4(record.paper), float4(record.ink), coverage) * source.read(id).a, id);
}

// --- [TOTALS]

[[kernel]] void imaging_stipple_darkness(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const constant imaging_stipple& stipple [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    const float tone = 1.0F - metal::saturate(metal::dot(unpremultiply_translucent(color).rgb, float3(stipple.luminance)));
    output.write(float4(metal::saturate(color.a) * metal::powr(tone, stipple.power)), at);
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
    metal::array<metal::texture2d<float, metal::access::read>, imaging_stipple_levels> totals [[texture(1)]],
    const constant imaging_stipple& stipple [[buffer(0)]],
    const constant imaging_stipple_cells& layout [[buffer(1)]]) {
    struct Descent {
        uint2 cell;
        float2 share;
    };

    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    const uint dot = cells.dot(at);
    const uint levels = sequence_depth(metal::max(cells.width, cells.height));
    const float2 even = sample_sequence(uint2(0U), 0U, stipple.seed, stipple.dots)(dot).square;
    const float2 share = metal::fract(even + stipple.jitter * unit_draws(int2(at), stipple.seed).xy);
    const float whole = totals[levels].read(uint2(0U)).r;
    const Descent found = fold(Steps<imaging_stipple_levels>(levels), Descent{uint2(0U), share}, [&](const uint step, const Descent held) {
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
    sites.write(dot < stipple.dots && whole > 0.0F ? float4(float2(found.cell) + found.share, 0.0F, 1.0F) : float4(-1.0F, -1.0F, 0.0F, 0.0F), at);
}

[[kernel]] void imaging_stipple_claim(
    metal::texture2d<float, metal::access::read> sites [[texture(0)]], device metal::atomic_uint* const owners [[buffer(0)]], const constant imaging_stipple_cells& layout [[buffer(1)]]) {
    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    const float2 place = sites.read(at).xy;
    const uint2 pixel = metal::min(uint2(metal::max(place, 0.0F)), cells.image() - 1U);
    static_cast<void>(place.x >= 0.0F ? metal::atomic_fetch_max_explicit(owners + cells.pixel(pixel), cells.claim(cells.dot(at)), metal::memory_order_relaxed) : 0U);
}

[[kernel]] void imaging_stipple_mask(
    metal::texture2d<float, metal::access::write> mask [[texture(0)]], const device uint* const owners [[buffer(0)]], const constant imaging_stipple_cells& layout [[buffer(1)]]) {
    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    mask.write(float4(owners[cells.pixel(at)] != 0U), at);
}

[[kernel]] void imaging_stipple_measure(metal::texture2d<float, metal::access::read> darkness [[texture(0)]],
    metal::texture2d<float, metal::access::read> nearest [[texture(1)]],
    device metal::atomic_uint* const sums [[buffer(0)]],
    const device uint* const owners [[buffer(1)]],
    const constant imaging_stipple_cells& layout [[buffer(2)]]) {
    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    const int2 site = labeled_sites(nearest.read(at)).xy;
    const uint weight = site.x >= 0 ? uint(metal::rint(darkness.read(at).r * float(UCHAR_MAX))) : 0U;
    const uint owner = weight != 0U ? cells.claim(owners[cells.pixel(uint2(site))]) : 0U;
    const auto deposit = [&](const uint dot, const uint3 moments) {
        device metal::atomic_uint* const words = sums + cells.sums(dot);
        return deposited(words, moments.x) | deposited(words + 2U, moments.y) | deposited(words + 4U, moments.z);
    };
    const uint3 moments = weight * uint3(at, 1U);
    const uint heard = metal::simd_max(owner);
    const bool uniform = metal::simd_all(weight == 0U || owner == heard);
    const uint3 together = metal::simd_sum(moments);
    static_cast<void>(uniform ? (metal::simd_is_first() && together.z != 0U ? deposit(heard, together) : 0U) : weight != 0U ? deposit(owner, moments) : 0U);
}

[[kernel]] void imaging_stipple_move(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    const device uint* const owners [[buffer(0)]],
    const device uint* const sums [[buffer(1)]],
    const constant imaging_stipple& stipple [[buffer(2)]],
    const constant imaging_stipple_cells& layout [[buffer(3)]]) {
    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    const uint dot = cells.dot(at);
    const float4 held = sites.read(at);
    const auto moved = [&] {
        const uint2 pixel = metal::min(uint2(held.xy), cells.image() - 1U);
        const device uint* const words = sums + cells.sums(dot);
        const float weight = total(words + 4U);
        const auto displaced = [&] {
            const uint phase = pcg(uint3(at, stipple.seed)).x % 8U;
            return fold(
                Steps<8U>(),
                held.xy,
                [&](const uint step, const float2 place) {
                    const uint ring = (phase + step) % 8U;
                    const int cell = int(ring + ring / 4U);
                    const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
                    return metal::all(next < cells.image()) && owners[cells.pixel(next)] == 0U ? shading::sample_position(next) : place;
                },
                [&](const float2 place) { return metal::all(place == held.xy); });
        };
        const auto centered = [&] {
            const float2 middle = float2(total(words), total(words + 2U)) / weight + 0.5F;
            return metal::clamp(metal::mix(held.xy, middle, stipple.relaxation), 0.5F, float2(cells.image()) - 0.5F);
        };
        const float2 place = weight > 0.0F ? centered() : owners[cells.pixel(pixel)] != cells.claim(dot) ? displaced() : held.xy;
        return float4(place, weight / float(UCHAR_MAX), 1.0F);
    };
    output.write(held.x >= 0.0F ? moved() : held, at);
}

// --- [DRAWING]

[[kernel]] void imaging_stipple_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> darkness [[texture(2)]],
    metal::texture2d<float, metal::access::read> nearest [[texture(3)]],
    metal::texture2d<float, metal::access::read> sites [[texture(4)]],
    metal::texture2d<float> form [[texture(5)]],
    metal::texture2d<float> stamp [[texture(6)]],
    const device uint* const owners [[buffer(0)]],
    const device uint* const sums [[buffer(1)]],
    const constant imaging_stipple& stipple [[buffer(2)]],
    const constant imaging_stipple_cells& layout [[buffer(3)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const imaging_stipple_cells cells = layout;
    const float2 image = float2(cells.image());
    const float side = metal::min(image.x, image.y);
    const float2 limits = side * float2(stipple.least_radius, stipple.greatest_radius);
    const float2 middle = shading::sample_position(at);
    const int reach = metal::max(1, int(metal::ceil(limits.y * metal::sqrt(stipple.stretch))));
    const auto covered = [&](const int2 offset) {
        const int2 site = labeled_sites(clamped(nearest, int2(at) + reach * offset)).xy;
        const auto drawn = [&] {
            const uint2 pixel = uint2(site);
            const uint dot = cells.claim(owners[cells.pixel(pixel)]);
            const float2 center = sites.read(cells.cell(dot)).xy;
            const float tone = darkness.read(pixel).r;
            const float carried = metal::sqrt(total(sums + cells.sums(dot) + 4U) / (M_PI_F * float(UCHAR_MAX)));
            const float radius = metal::clamp(metal::mix(metal::mix(limits.x, limits.y, metal::sqrt(tone)), carried, stipple.carrying), limits.x, limits.y);
            const float opacity = stipple.faint > 0.0F ? metal::smoothstep(0.0F, stipple.faint, tone) : float(tone > 0.0F);
            const Orientation along = metal::is_null_texture(form) ? Orientation{float2(1.0F, 0.0F), 0.0F} : Orientation::of(form.sample(smooth, center / image).xyz);
            const float drawn_out = metal::sqrt(metal::mix(1.0F, stipple.stretch, along.coherence));
            const float2 local = (middle - center) * rotation(along.along) * float2(1.0F / drawn_out, drawn_out);
            const float inside = metal::saturate((radius - metal::length(local)) / drawn_out + 0.5F);
            const auto stamped = [&] {
                const float2 place = 0.5F + 0.5F * local / metal::max(radius, FLT_MIN);
                return metal::all(place >= 0.0F && place <= 1.0F) ? stamp.sample(smooth, place).r : 0.0F;
            };
            return opacity * (metal::is_null_texture(stamp) ? inside : stamped());
        };
        return site.x >= 0 ? drawn() : 0.0F;
    };
    const float coverage = fold(Steps<4U>(), covered(int2(0)), [&](const uint side_of, const float held) {
        const int ahead = int(side_of & 2U) - 1;
        return metal::max(held, covered((side_of & 1U) != 0U ? int2(ahead, 0) : int2(0, ahead)));
    });
    output.write(metal::mix(float4(stipple.paper), float4(stipple.ink), coverage) * picture.read(at).a, at);
}
