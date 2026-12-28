#include "grading.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "matching.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Displacement_lattice {
    metal::texture2d<float, metal::access::sample> values;
    uint side;

    Displacement_lattice(const metal::texture2d<float, metal::access::sample> stored)
        : values(stored), side(stored.get_height()) {}

    static auto node(const uint2 texel, const uint count) -> uint3 { return uint3(texel.x % count, texel.y, texel.x / count); }

    auto at(const int3 cell) const -> float3 { return values.read(uint2(cell.xy) + uint2(uint(cell.z) * side, 0U)).rgb; }

    auto operator()(const float3 rgb) const -> float3 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float3 place = metal::powr(metal::saturate(rgb), 1.0F / 3.0F) * float(side - 1U);
        const float slice = metal::min(metal::floor(place.z), float(side - 2U));
        const auto sliced = [&](const float layer) { return values.sample(linear, place.xy + 0.5F + float2(layer * float(side), 0.0F)).rgb; };
        return metal::mix(sliced(slice), sliced(slice + 1.0F), place.z - slice);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto direction(const uint round, const uint seed) -> float3 { return sample_sequence(uint2(0U), round, seed)(0U).sphere(); }

template <typename Cumulative>
static inline auto correction(const uint bin, const uint bins, const Cumulative cumulative) -> float {
    const float2 totals = cumulative(bins - 1U);
    const auto moved = [&](const uint held) {
        const float place = (float(held) + 0.5F) / float(bins);
        const float before = held > 0U ? cumulative(held - 1U).x : 0.0F;
        const float target = metal::min(0.5F * (before + cumulative(held).x) * (totals.y / totals.x), totals.y);
        const uint found = partition_point(0U, bins - 1U, [&](const uint at) { return cumulative(at).y < target; });
        const float through = cumulative(found).y;
        const auto interpolated = [&] {
            const float below = found > 0U ? cumulative(found - 1U).y : 0.0F;
            return (float(found) + (target - below) / (through - below)) / float(bins);
        };
        const auto gap = [&] {
            const uint end = partition_point(found + 1U, bins, [&](const uint at) { return cumulative(at).y <= target; });
            return metal::clamp(place, target > 0.0F ? float(found + 1U) / float(bins) : 0.0F, float(end) / float(bins));
        };
        return (through > target ? interpolated() : gap()) - place;
    };
    const auto between = [&] {
        const float through = cumulative(bin).x;
        const uint below = partition_point(0U, bin, [&](const uint at) { return cumulative(at).x < through; });
        const uint above = partition_point(bin, bins, [&](const uint at) { return cumulative(at).x <= through; });
        const uint2 held(through > 0.0F ? below : above, above < bins ? above : below);
        return metal::mix(moved(held.x), moved(held.y), safe_div(float(bin) - float(held.x), float(held.y - held.x)));
    };
    return metal::all(totals > 0.0F) ? between() : 0.0F;
}

static inline auto limited(const float3 lab, const float3 displacement, const imaging_color_match settings) -> float3 {
    const float chroma = metal::length(lab.yz) / settings.neutral_reach;
    const float gray = settings.neutral_protection / (1.0F + chroma * chroma);
    const float held = settings.protection * gaussian_weight(metal::distance_squared(lab, float3(settings.protected_color)), settings.protected_reach);
    const float3 change = displacement * (settings.strength * (1.0F - held)) * float2(settings.tone, settings.color * (1.0F - gray)).xyy;
    const float excess = metal::length(change) / settings.limit;
    return change / metal::sqrt(1.0F + excess * excess);
}

[[gnu::always_inline]] static inline auto part_at(const metal::texture2d<float> matte, const float2 uv) -> float { return metal::saturate(matte.sample(picture_uv, uv).r); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_match_curve(metal::texture2d<float, metal::access::write> curve [[texture(0)]],
    const metal::array<metal::texture2d<float>, 2> pictures [[texture(1)]],
    const metal::array<metal::texture2d<float>, 2> mattes [[texture(3)]],
    metal::texture2d<float> changes [[texture(5)]],
    constant imaging_match_round& round [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint stride [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[imaging_match_bins];
    threadgroup uint before[imaging_match_bins];
    threadgroup uint after[imaging_match_bins];
    const Worker worker{index, stride};
    constexpr uint across = 96U;
    constexpr uint across_part = 256U;
    constexpr float whole = 255.0F;
    const imaging_match_fit fit = round.fit;
    const float3 along = direction(round.round, fit.seed);
    const auto counted = [&](threadgroup uint(&cumulative)[imaging_match_bins], const metal::texture2d<float> picture, const metal::texture2d<float> matte, const bool displaced) {
        const uint side = metal::is_null_texture(matte) ? across : across_part;
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return each_share<across_part * across_part>(side * side, worker, [&](const uint tap) {
                const uint2 cell(tap % side, tap / side);
                const float2 uv = (float2(cell) + sample_sequence(cell, 0U, fit.seed).triple(0U).xy) / float(side);
                const float4 color = unpremultiply(picture.sample(picture_uv, uv));
                const float3 lab = rgb_to_oklab(color.rgb) + (displaced ? Displacement_lattice(changes)(color.rgb / fit.peak) : float3(0.0F));
                const float place = metal::saturate(0.5F + 0.5F * metal::dot(lab, along) / fit.span);
                const float share = metal::saturate(color.a) * (metal::is_null_texture(matte) ? 1.0F : part_at(matte, uv));
                const bool recorded = metal::max3(color.r, color.g, color.b) < fit.clipping;
                return vote(metal::min(uint(place * float(imaging_match_bins)), imaging_match_bins - 1U), recorded ? uint(metal::rint(whole * share)) : 0U);
            });
        });
    };
    counted(before, pictures[0], mattes[0], !metal::is_null_texture(changes));
    counted(after, pictures[1], mattes[1], false);
    each_share<imaging_match_bins>(imaging_match_bins, worker, [&](const uint bin) {
        const float change = correction(bin, imaging_match_bins, [&](const uint at) { return float2(before[at], after[at]); });
        curve.write(float4(2.0F * fit.span * fit.adaptation * change), uint2(bin, 0U));
    });
}

[[kernel]] void imaging_match_changed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> changes [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant imaging_match_round& round [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint side = output.get_height();
    const float3 root = float3(Displacement_lattice::node(position, side)) / float(side - 1U);
    const float3 held = metal::is_null_texture(changes) ? float3(0.0F) : changes.read(position).rgb;
    const float3 along = direction(round.round, round.fit.seed);
    const float place = 0.5F + 0.5F * metal::dot(rgb_to_oklab(round.fit.peak * root * root * root) + held, along) / round.fit.span;
    output.write(float4(held + curve.sample(picture_uv, float2(place, 0.5F)).r * along, 1.0F), position);
}

[[kernel]] void imaging_match_smoothed(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> changes [[texture(1)]]) {
    const uint2 position = grid_position();
    const Displacement_lattice displacement(changes);
    const int last = int(displacement.side) - 1;
    const int3 node = int3(Displacement_lattice::node(position, displacement.side));
    const auto pair = [&](const int3 step) { return displacement.at(metal::min(node + step, last)) + displacement.at(metal::max(node - step, 0)); };
    output.write(float4(0.5F * displacement.at(node) + (pair(int3(1, 0, 0)) + pair(int3(0, 1, 0)) + pair(int3(0, 0, 1))) / 12.0F, 1.0F), position);
}

[[kernel]] void imaging_match_anchored(device imaging_color_move* const moves [[buffer(0)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> changes [[texture(0)]],
    constant imaging_match_pass& pass [[buffer(1)]],
    constant imaging_color_move* const anchors [[buffer(2)]]) {
    const uint at = grid_position().x;
    constant imaging_match_row* const rows = reinterpret_cast<constant imaging_match_row*>(&pass + 1);
    const uint region = fold(Steps<imaging_match_regions>(pass.regions), 0U, [&](const uint row, const uint held) { return at >= rows[row].first_anchor ? row : held; });
    const imaging_color_match change = rows[region].change;
    const imaging_color_move anchor = anchors[at];
    const float3 from(anchor.from);
    const float3 displacement = Displacement_lattice(changes[region])(oklab_to_rgb(from) / pass.peak);
    moves[at] = {packed_float3(from + limited(from, displacement, change)), packed_float3(metal::mix(from, float3(anchor.to), change.strength)), anchor.reach};
}

[[kernel]] void imaging_match_applied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float> kept [[texture(2)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> mattes [[texture(3)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> changes [[texture(3 + imaging_match_regions)]],
    const device imaging_color_move* const moves [[buffer(0)]],
    constant imaging_match_pass& pass [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float4 color = scene.read(position);
    const float2 uv = shading::sample_position(position) / float2(texture_extent(scene));
    constant imaging_match_row* const rows = reinterpret_cast<constant imaging_match_row*>(&pass + 1);
    const Steps<imaging_match_regions> regions(pass.regions);
    const auto matted = [&](const uint at) { return !metal::is_null_texture(mattes[at]); };
    const float2 taken = fold(regions, float2(0.0F), [&](const uint at, const float2 held) { return held + (matted(at) ? float2(part_at(mattes[at], uv), 0.0F) : float2(0.0F, 1.0F)); });
    const float2 shares(1.0F / metal::max(taken.x, 1.0F), metal::max(1.0F - taken.x, 0.0F) / metal::max(taken.y, 1.0F));
    const auto applied = [&] {
        const float free = metal::is_null_texture(kept) ? 1.0F : 1.0F - part_at(kept, uv);
        return map_unpremultiplied(color, [&](const float3 rgb) {
            const float3 lab = rgb_to_oklab(rgb);
            const auto changed = [&](const uint at) {
                const imaging_match_row row = rows[at];
                const float3 place = lab + limited(lab, Displacement_lattice(changes[at])(rgb / pass.peak), row.change);
                return color_carried(place, {row.anchors, 1.0F}, moves + row.first_anchor) - lab;
            };
            const float3 change = fold(regions, float3(0.0F), [&](const uint at, const float3 held) {
                const float share = matted(at) ? shares.x * part_at(mattes[at], uv) : shares.y;
                return share > 0.0F ? held + share * changed(at) : held;
            });
            return oklab_to_rgb(lab + free * change);
        });
    };
    output.write(color.a > 0.0F ? applied() : color, position);
}
