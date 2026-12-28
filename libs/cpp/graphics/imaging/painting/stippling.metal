#include <metal_stdlib>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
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
