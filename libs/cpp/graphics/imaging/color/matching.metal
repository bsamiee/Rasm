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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto part_at(const metal::texture2d<float> matte, const float2 uv) -> float { return metal::saturate(matte.sample(picture_uv, uv).r); }

[[gnu::always_inline]] static inline auto matching_curve(threadgroup metal::atomic_uint (&counts)[match_bins],
    threadgroup uint (&before)[match_bins],
    threadgroup uint (&after)[match_bins],
    const Worker worker,
    const uint wave,
    const metal::texture2d<float, metal::access::write> curve,
    const metal::array<metal::texture2d<float>, 2> pictures,
    const metal::array<metal::texture2d<float>, 2> mattes,
    const metal::texture2d<float> changes,
    const imaging_match_round settings) -> void {
    constexpr uint across = 96U;
    constexpr uint across_part = 256U;
    constexpr float whole = 255.0F;
    const imaging_match_fit fit = settings.fit;
    const float3 along = color_matching::direction(settings.round, fit.seed);
    const auto counted = [&](threadgroup uint(&cumulative)[match_bins], const metal::texture2d<float> picture, const metal::texture2d<float> matte, const bool displaced) {
        const uint side = metal::is_null_texture(matte) ? across : across_part;
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return each_share<across_part * across_part>(side * side, worker, [&](const uint tap) {
                const uint2 cell(tap % side, tap / side);
                const float2 uv = (float2(cell) + sample_sequence(cell, 0U, fit.seed).triple(0U).xy) / float(side);
                const float4 color = unpremultiply(picture.sample(picture_uv, uv));
                const float3 lab = rgb_to_oklab(color.rgb) + (displaced ? color_matching::Displacement_lattice(changes)(color.rgb / fit.peak) : float3(0.0F));
                const float place = metal::saturate(0.5F + 0.5F * metal::dot(lab, along) / fit.span);
                const float share = metal::saturate(color.a) * (metal::is_null_texture(matte) ? 1.0F : part_at(matte, uv));
                const bool recorded = metal::max3(color.r, color.g, color.b) < fit.clipping;
                return vote(metal::min(uint(place * float(match_bins)), match_bins - 1U), recorded ? uint(metal::rint(whole * share)) : 0U);
            });
        });
    };
    counted(before, pictures[0], mattes[0], !metal::is_null_texture(changes));
    counted(after, pictures[1], mattes[1], false);
    each_share<match_bins>(match_bins, worker, [&](const uint bin) {
        const float change = color_matching::correction(bin, match_bins, [&](const uint at) { return float2(before[at], after[at]); });
        curve.write(float4(2.0F * fit.span * fit.adaptation * change), uint2(bin, 0U));
    });
}

[[gnu::always_inline]] static inline auto matching_change(
    const uint2 position, const uint side, const metal::texture2d<float> changes, const metal::texture2d<float> curve, const imaging_match_round settings) -> float3 {
    const float3 root = float3(color_matching::Displacement_lattice::node(position, side)) / float(side - 1U);
    const float3 held = metal::is_null_texture(changes) ? float3(0.0F) : changes.read(position).rgb;
    const float3 along = color_matching::direction(settings.round, settings.fit.seed);
    const float place = 0.5F + 0.5F * metal::dot(rgb_to_oklab(settings.fit.peak * root * root * root) + held, along) / settings.fit.span;
    return held + curve.sample(picture_uv, float2(place, 0.5F)).r * along;
}

static inline auto smoothed_change(const uint2 position, const color_matching::Displacement_lattice changes) -> float3 {
    const int last = int(changes.side) - 1;
    const int3 node = int3(color_matching::Displacement_lattice::node(position, changes.side));
    const auto pair = [&](const int3 step) { return changes.at(metal::min(node + step, last)) + changes.at(metal::max(node - step, 0)); };
    return 0.5F * changes.at(node) + (pair(int3(1, 0, 0)) + pair(int3(0, 1, 0)) + pair(int3(0, 0, 1))) / 12.0F;
}

static inline auto round_of(const Color_match_round round) -> imaging_match_round {
    return {{.rounds = 0U, .side = 0U, .smoothing = 0U, .seed = round.seed, .adaptation = round.adaptation, .span = round.span, .clipping = round.clipping, .peak = 1.0F}, round.round};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [REGIONS]

[[kernel]] void imaging_match_curve(metal::texture2d<float, metal::access::write> curve [[texture(0)]],
    const metal::array<metal::texture2d<float>, 2> pictures [[texture(1)]],
    const metal::array<metal::texture2d<float>, 2> mattes [[texture(3)]],
    metal::texture2d<float> changes [[texture(5)]],
    constant imaging_match_round& round [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint stride [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[match_bins];
    threadgroup uint before[match_bins];
    threadgroup uint after[match_bins];
    matching_curve(counts, before, after, {index, stride}, wave, curve, pictures, mattes, changes, round);
}

[[kernel]] void imaging_match_changed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> changes [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant imaging_match_round& round [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(float4(matching_change(position, output.get_height(), changes, curve, round), 1.0F), position);
}

[[kernel]] void imaging_match_smoothed(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> changes [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(smoothed_change(position, changes), 1.0F), position);
}

[[kernel]] void imaging_match_anchored(device Imaging_color_move* const moves [[buffer(0)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> changes [[texture(0)]],
    constant imaging_match_pass& pass [[buffer(1)]],
    constant Imaging_color_move* const anchors [[buffer(2)]]) {
    const uint at = grid_position().x;
    constant imaging_match_row* const rows = reinterpret_cast<constant imaging_match_row*>(&pass + 1);
    const uint region = fold(Steps<imaging_match_regions>(pass.regions), 0U, [&](const uint row, const uint held) { return at >= rows[row].first_anchor ? row : held; });
    const Color_match change = rows[region].change;
    const Imaging_color_move anchor = anchors[at];
    const float3 from(anchor.from);
    const float3 displacement = color_matching::Displacement_lattice(changes[region])(oklab_to_rgb(from) / pass.peak);
    moves[at] = {packed_float3(from + color_matching::limited(from, displacement, change)), packed_float3(metal::mix(from, float3(anchor.to), change.strength)), anchor.reach};
}

[[kernel]] void imaging_match_applied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float> kept [[texture(2)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> mattes [[texture(3)]],
    const metal::array<metal::texture2d<float>, imaging_match_regions> changes [[texture(3 + imaging_match_regions)]],
    const device Imaging_color_move* const moves [[buffer(0)]],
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
                const float3 place = lab + color_matching::limited(lab, color_matching::Displacement_lattice(changes[at])(rgb / pass.peak), row.change);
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

// --- [ONE_REFERENCE]

[[kernel]] void color_match_curve(metal::texture2d<float, metal::access::write> curve [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(3)]],
    constant Color_match_round& parameters [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint stride [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[match_bins];
    threadgroup uint before[match_bins];
    threadgroup uint after[match_bins];
    matching_curve(counts, before, after, {index, stride}, wave, curve, {{source, reference}}, {}, parameters.round > 0U ? lattice : metal::texture2d<float>(), round_of(parameters));
}

[[kernel]] void color_match_displaced(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(1)]],
    metal::texture2d<float, metal::access::sample> curve [[texture(2)]],
    constant Color_match_round& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(float4(matching_change(position, output.get_height(), parameters.round > 0U ? lattice : metal::texture2d<float>(), curve, round_of(parameters)), 1.0F), position);
}

[[kernel]] void color_match_smoothed(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> lattice [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(smoothed_change(position, lattice), 1.0F), position);
}

[[kernel]] void color_match_applied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(2)]],
    metal::texture2d<float, metal::access::sample> protection [[texture(3)]],
    constant Color_match& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const auto applied = [&] {
        const float2 uv = shading::sample_position(position) / float2(texture_extent(source));
        const float kept = metal::is_null_texture(protection) ? 0.0F : metal::saturate(protection.sample(picture_uv, uv).r);
        return map_unpremultiplied(color, [&](const float3 rgb) {
            const float3 change = (1.0F - kept) * color_matching::Displacement_lattice(lattice)(rgb);
            const float3 lab = rgb_to_oklab(rgb);
            return oklab_to_rgb(lab + color_matching::limited(lab, change, parameters));
        });
    };
    output.write(color.a > 0.0F && parameters.strength > 0.0F ? applied() : color, position);
}
