#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "restoration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler linear_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant uint noise_side = 32U;
constexpr constant uint noise_cells = noise_side * noise_side;
constexpr constant uint noise_window = 8U;
constexpr constant int noise_spacing = 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto by_place(const metal::texture2d<float> shares, const float2 share, const float everywhere) -> float {
    return metal::is_null_texture(shares) ? everywhere : metal::max(shares.sample(linear_uv, share).r, 0.0F);
}

auto profiled(const imaging_noise_reduction settings, const metal::texture2d<float, metal::access::read> measured) -> imaging_noise_profile {
    return noise_bounded(settings.measured != 0U ? measured.read(uint2(0U)).xy : float2(settings.noise.shot, settings.noise.read));
}

auto window_texel(const uint2 cell, const uint tap, const uint2 extent) -> int2 {
    constexpr uint covered = noise_window + 2U * uint(noise_spacing);
    return int2(cell * metal::subsat(extent, uint2(covered)) / (noise_side - 1U) + uint2(tap % noise_window, tap / noise_window)) + noise_spacing;
}

auto restored(const float3 level, const float kept, const imaging_noise_profile noise) -> float3 {
    constexpr float onset = 1.16F;
    constexpr float excess = 1.53F;
    constexpr float masking = 27.0F;
    const float3 light = unstabilized(level, noise);
    const float3 signal = metal::max(light, 0.0F);
    const float photon = noise.shot * noise.shot;
    const float3 few = excess * photon / (photon + signal * signal + masking * noise.read);
    return light + (1.0F - kept) * 0.25F * noise.shot * metal::precise::tanh(onset * signal / metal::sqrt(noise.shot * signal + noise.read)) * (1.0F + few);
}

template <typename Light>
auto curvature(const Light light) {
    const auto sides = light(int2(-noise_spacing, 0)) + light(int2(noise_spacing, 0)) + light(int2(0, -noise_spacing)) + light(int2(0, noise_spacing));
    const auto corners = light(int2(-noise_spacing)) + light(int2(noise_spacing, -noise_spacing)) + light(int2(-noise_spacing, noise_spacing)) + light(int2(noise_spacing));
    return (4.0F * light(int2(0)) - 2.0F * sides + corners) / 6.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [NOISE]

[[host_name("imaging_noise_measurement")]] [[kernel, required_threads_per_threadgroup(noise_side, noise_side, 1U)]] void noise_measurement(metal::texture2d<float, metal::access::write> output
    [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant imaging_noise_measurement& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint partners = 8U;
    threadgroup float2 seen[noise_cells];
    threadgroup float losses[noise_cells];
    const uint2 extent = texture_extent(source);
    const float3 sum = fold(Steps<noise_window * noise_window>(), float3(0.0F), [&](const uint tap, const float3 held) {
        const int2 at = window_texel(cell, tap, extent);
        const float4 center = unpremultiply(clamped(source, at));
        const float3 response = curvature([&](const int2 offset) { return unpremultiply(clamped(source, at, offset)).rgb; });
        const bool whole = center.a > 0.0F && metal::max3(center.r, center.g, center.b) < parameters.clipping;
        return held + (whole ? float3(center.r + center.g + center.b, metal::length_squared(response), 3.0F) / 3.0F : float3(0.0F));
    });
    const float2 own = sum.z > 0.5F * float(noise_window * noise_window) && sum.y > 0.0F ? sum.xy / sum.z : float2(-1.0F);
    seen[index] = own;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto misfit = [&](const float2 line) {
        return fold(Steps<noise_cells>(), 0.0F, [&](const uint other, const float held) {
            const float2 at = seen[other];
            const auto residual = [&] {
                const float ratio = metal::log2(at.y / metal::fma(line.x, at.x, line.y));
                return ratio > 0.0F ? parameters.share * ratio : (parameters.share - 1.0F) * ratio;
            };
            return held + (at.y > 0.0F ? residual() : 0.0F);
        });
    };
    const float3 best = fold(Steps<partners>(), float3(0.0F, 0.0F, INFINITY), [&](const uint partner, const float3 held) {
        const float2 other = seen[(index + 1U + partner * (noise_cells / partners + 1U)) % noise_cells];
        const float slope = metal::max(safe_div(other.y - own.y, other.x - own.x), 0.0F);
        const float2 line = metal::max(float2(slope, own.y - slope * own.x), FLT_MIN);
        const float loss = own.y > 0.0F && other.y > 0.0F ? misfit(line) : INFINITY;
        return loss < held.z ? float3(line, loss) : held;
    });
    losses[index] = best.z;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto leads = [&](const uint other, const bool) { return best.z < losses[other] || (best.z == losses[other] && index <= other); };
    const bool chosen = fold(Steps<noise_cells>(), true, leads, [](const bool held) { return held; });
    const Steps<1U + imaging_noise_most_sizes> row(chosen ? output.get_width() : 0U);
    each(row, [&](const uint texel) { output.write(float4(texel == 0U ? best.xy : float2(0.0F), 0.0F, 1.0F), uint2(texel, 0U)); });
}

[[kernel]] void imaging_noise_stabilized(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    constant imaging_noise_reduction& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply(source.read(position));
    output.write(float4(rgb_to_opponent * stabilized(color.rgb, profiled(parameters, measured)), 1.0F), position);
}

[[kernel, required_threads_per_threadgroup(noise_side, noise_side, 1U)]] void imaging_noise_deviations(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant imaging_noise_measurement& parameters [[buffer(0)]],
    constant uint& grain [[buffer(1)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    threadgroup float2 seen[noise_cells];
    threadgroup float powers[2];
    const uint2 extent = texture_extent(source);
    const float2 own = fold(Steps<noise_window * noise_window>(), float2(0.0F), [&](const uint tap, const float2 held) {
        const int2 at = window_texel(cell, tap, extent);
        const float3 response = curvature([&](const int2 offset) { return clamped(source, at, offset).rgb; });
        const float3 power = response * response / opponent_variance;
        return held + float2(power.x, 0.5F * (power.y + power.z)) / float(noise_window * noise_window);
    });
    seen[index] = own;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto preceding = [&](const uint other, const uint2 held) { return held + uint2(seen[other] < own || (seen[other] == own && other < index)); };
    const uint2 below = fold(Steps<noise_cells>(), uint2(0U), preceding);
    const uint wanted = uint(metal::saturate(parameters.share) * float(noise_cells - 1U));
    each(Steps<1U>(uint(below.x == wanted)), [&](const uint) { powers[0] = own.x; });
    each(Steps<1U>(uint(below.y == wanted)), [&](const uint) { powers[1] = own.y; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<1U>(uint(index == 0U)), [&](const uint) { output.write(float4(powers[0], powers[1], 0.0F, 1.0F), uint2(1U + grain, 0U)); });
}

[[kernel, max_total_threads_per_threadgroup(512)]] void imaging_noise_filtered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    metal::texture2d<float> strengths [[texture(3)]],
    constant imaging_noise_reduction& parameters [[buffer(0)]],
    constant uint& grain [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint patch = 1U;
    constexpr uint reach = 2U;
    constexpr uint border = reach + patch;
    constexpr uint shifts = 2U * reach + 1U;
    constexpr uint cells = 2U * patch + 1U;
    constexpr uint capacity = 1024U;
    constexpr float likeness = 2.0F;
    threadgroup metal::packed_float3 tile[capacity];
    const uint2 position = grid_position();
    const imaging_noise_reduction settings = parameters;
    const float2 strength = by_place(strengths, graphics::shading::sample_position(position) / float2(texture_extent(source)), 1.0F) * float2(settings.luminance, settings.chroma);
    const float2 power = strength * strength * measured.read(uint2(1U + grain, 0U)).rg;
    const float3 closeness = 1.0F / (float(cells * cells) * metal::max(opponent_variance * power.xyy, FLT_MIN));
    const bool3 wanted(settings.luminance > 0.0F, bool2(settings.chroma > 0.0F));
    const auto seen = [&](const uint2 origin) {
        return [&, first = int2(origin) - int(border)](const uint2 at) {
            const float4 level = clamped(source, first + int2(at));
            return present(level) ? level.rgb : float3(0.0F);
        };
    };
    const auto filtered = [&](const auto level) {
        const float3 center = level(uint2(border));
        const metal::float3x3 mean = fold(Steps<shifts * shifts>(), metal::float3x3(0.0F), [&](const uint tap, const metal::float3x3 held) {
            const uint2 shift(tap % shifts, tap / shifts);
            const float3 total = fold(Steps<cells * cells>(), float3(0.0F), [&](const uint pixel, const float3 sum) {
                const uint2 offset(pixel % cells, pixel / cells);
                const float3 change = level(reach + offset) - level(shift + offset);
                return metal::fma(change, change, sum);
            });
            const float3 distance = total * closeness;
            const float3 weight = metal::exp(-metal::max(float2(distance.x, 0.5F * (distance.y + distance.z)) - likeness, 0.0F)).xyy;
            return held + metal::float3x3(weight * (level(shift + patch) - center), weight, weight * weight);
        });
        const float3 kept = metal::select(float3(1.0F), mean[2] / (mean[1] * mean[1]), wanted);
        return float4(center + metal::select(float3(0.0F), mean[0] / mean[1], wanted), metal::dot(kept, float3(1.0F / 3.0F)));
    };
    output.write(windowed(tile, size + 2U * border, position, local, size, seen, filtered), position);
}

[[kernel]] void imaging_noise_merged(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> filtered [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    metal::texture2d<float, metal::access::sample> replaced [[texture(3)]]) {
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position) / float2(texture_extent(filtered));
    const float4 fine = filtered.read(position);
    const float4 quieter = coarse.sample(linear_uv, at);
    constexpr float carried = 0.25F * 0.75F * 0.75F;
    output.write(float4(fine.rgb + quieter.rgb - replaced.sample(linear_uv, at).rgb, metal::mix(fine.a, quieter.a, carried)), position);
}

[[kernel]] void imaging_noise_restored(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> quiet [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float> strengths [[texture(4)]],
    constant imaging_noise_reduction& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = quiet.read(position);
    const float4 color = source.read(position);
    const bool wanted = by_place(strengths, graphics::shading::sample_position(position) / float2(texture_extent(source)), 1.0F) > 0.0F;
    output.write(wanted ? associated(float4(restored(opponent_to_rgb * level.rgb, level.a, profiled(parameters, measured)), color.a)) : color, position);
}

// --- [DEFECTS]

[[kernel]] void imaging_defects_moved(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> frame [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::read> still [[texture(3)]]) {
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const graphics::shading::Motion moved = graphics::shading::Motion_reader::over(motion, shading_motion_field_displacement(1.0F), float2(texture_extent(still)))(at, 1.0F);
    const float4 seen = frame.sample(edge_linear, at + moved.offset);
    const bool shows = graphics::shading::inside_extent(at + moved.offset, texture_extent(frame)) && present(seen);
    const float4 alone = still.read(position);
    output.write(shows ? metal::mix(alone, seen, moved.confidence) : alone, position);
}

[[kernel]] void imaging_defects_found(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> first [[texture(2)]],
    metal::texture2d<float, metal::access::read> second [[texture(3)]],
    metal::texture2d<float> kept [[texture(4)]],
    constant imaging_defect_search& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_defect_search settings = parameters;
    const auto stops = [&](const float4 color) { return settings.light.stops(color); };
    const auto beyond = [](const float level, const float2 bounds) { return float2(metal::min(bounds.x, bounds.y) - level, level - metal::max(bounds.x, bounds.y)); };
    const float2 bounds(stops(first.read(position)), stops(second.read(position)));
    const float2 excess = beyond(stops(source.read(position)), bounds) - settings.threshold;
    const auto isolated = [&] {
        constexpr uint axes = 4U;
        constexpr uint rings = 4U;
        const float2 texture = fold(Steps<axes>(), float2(0.0F), [&](const uint axis, const float2 held) {
            const float along = fold(Steps<2U * rings>(), 0.0F, [&](const uint tap, const float sum) {
                const float reach = settings.reach * float(1U + tap / 2U) / float(rings);
                const float turn = (float(axis) + 0.5F * float(tap / 2U % 2U)) / float(axes) + float(tap % 2U);
                const int2 at = int2(position) + int2(metal::rint(reach * bearing(M_PI_F * turn)));
                const float2 change = beyond(stops(clamped(source, at)), float2(stops(clamped(first, at)), stops(clamped(second, at))));
                return sum + metal::max3(change.x, change.y, 0.0F) / float(2U * rings);
            });
            return float2(held.x + along, metal::max(held.y, along));
        });
        const float busy = (texture.x - texture.y) / float(axes - 1U);
        return float2(settings.dark, settings.bright) * metal::smoothstep(0.0F, metal::max(settings.softness, FLT_EPSILON), excess - settings.isolation * busy);
    };
    const float open = metal::saturate(1.0F - by_place(kept, graphics::shading::sample_position(position) / float2(texture_extent(source)), 0.0F));
    const float2 found = open > 0.0F && metal::any(excess > 0.0F && float2(settings.dark, settings.bright) > 0.0F) ? open * isolated() : float2(0.0F);
    output.write(float4(found, 0.0F, metal::max(found.x, found.y)), position);
}

[[kernel]] void imaging_defects_kept(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> marks [[texture(1)]], metal::texture2d<float> kept [[texture(2)]]) {
    const uint2 position = grid_position();
    output.write(metal::saturate(1.0F - by_place(kept, graphics::shading::sample_position(position) / float2(texture_extent(marks)), 0.0F)) * marks.read(position), position);
}

[[kernel]] void imaging_fringes_removed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    constant imaging_fringe_removal& parameters [[buffer(0)]]) {
    constexpr uint directions = 8U;
    constexpr uint rings = 2U;
    constexpr float red = 1.0F / 6.0F;
    constexpr float feather = 0.5F;
    const uint2 position = grid_position();
    const imaging_fringe_removal settings = parameters;
    const float4 color = source.read(position);
    const float3 light = unpremultiply(color).rgb;
    const float level = metal::max(settings.light(light), FLT_MIN);
    const float3 tint = light / level;
    const auto fringed = [&](const float3 rgb) __attribute__((always_inline)) {
        const float offset = hexcone_hue(rgb) - red - settings.hue;
        return 1.0F - metal::smoothstep(settings.width, (1.0F + feather) * settings.width, metal::abs(offset - metal::rint(offset)));
    };
    const auto cleaned = [&] {
        struct Surround {
            float4 tint;
            float2 stops;
        };
        const Surround around = fold(Steps<directions * rings>(), Surround{float4(FLT_EPSILON), float2(INFINITY, -INFINITY)}, [&](const uint tap, const Surround held) {
            const float2 offset = settings.radius * float(1U + tap / directions) / float(rings) * bearing(math_tau * (float(tap) + 0.5F * float(tap / directions)) / float(directions));
            const float4 sample = unpremultiply(source.sample(half_step, graphics::shading::sample_position(position) + offset));
            const float near = metal::max(settings.light(sample.rgb), FLT_MIN);
            const float stop = metal::log2(near);
            const float3 relative = sample.rgb / near;
            const float strength = metal::max3(relative.r, relative.g, relative.b) - metal::min3(relative.r, relative.g, relative.b);
            const float weight = near > FLT_MIN ? sample.a * (1.0F - metal::saturate(strength) * fringed(sample.rgb)) / (1.0F + strength * strength) : 0.0F;
            return sample.a > 0.0F ? Surround{held.tint + weight * float4(relative, 1.0F), float2(metal::min(held.stops.x, stop), metal::max(held.stops.y, stop))} : held;
        });
        const float edge = metal::saturate((around.stops.y - around.stops.x) / settings.contrast);
        const float3 calm = around.tint.rgb / around.tint.a;
        const float excess = metal::saturate(1.0F - safe_div(metal::distance(calm, float3(1.0F)), metal::distance(tint, float3(1.0F)), 1.0F));
        const float3 clean = level * metal::mix(tint, calm, settings.amount * edge * edge * excess * fringed(light));
        return float4(clean * association(color.a), color.a);
    };
    output.write(color.a > 0.0F && level > FLT_MIN && settings.amount > 0.0F ? cleaned() : color, position);
}

[[kernel]] void imaging_flicker_removed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> levels [[texture(2)]],
    metal::texture2d<float, metal::access::sample> steady [[texture(3)]],
    constant imaging_flicker_removal& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 whole = metal::max(uint2(parameters.whole.x, parameters.whole.y), texture_extent(source));
    const float2 uv = (float2(uint2(parameters.origin.x, parameters.origin.y)) + graphics::shading::sample_position(position)) / float2(whole);
    const auto stops = [&](const metal::texture2d<float, metal::access::sample> exposure) { return cubic_bspline(exposure, uv * float2(texture_extent(exposure))).r; };
    const float change = metal::clamp(stops(steady) - stops(levels), -parameters.limit, parameters.limit);
    const float4 color = source.read(position);
    output.write(float4(color.rgb * metal::exp2(parameters.amount * change), color.a), position);
}

// --- [ALIASING]

[[kernel]] void imaging_antialias_signal(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant imaging_antialias& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    output.write(float4(edge_signal(source.read(pixel), settings), 0.0F, 1.0F), pixel);
}

[[host_name("imaging_antialias_picture")]] [[kernel]] void antialias(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> signal [[texture(2)]],
    metal::texture2d<float> protection [[texture(3)]],
    constant imaging_antialias& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(output));
    const auto texels = [](const auto picture) { return [=](const float2 point) { return clamped(picture, int2(metal::floor(point))); }; };
    const auto held = [&](const float2 point) { return metal::is_null_texture(protection) ? 0.0F : protection.sample(linear_uv, point * texel).r; };
    output.write(antialiased([&](const float2 point) { return texels(signal)(point).xy; }, texels(source), held, graphics::shading::sample_position(pixel), 1.0F, settings), pixel);
}

// --- [BANDING]

[[host_name("imaging_deband_picture")]] [[kernel]] void deband(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], constant imaging_debanding& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto tap = [&](const float2 point) { return transfer_encoded(source.sample(half_step, point), settings.output); };
    output.write(
        transfer_decoded(debanded(tap, graphics::shading::sample_position(pixel), int2(pixel) + int2(int(settings.origin.x), int(settings.origin.y)), settings.deband), settings.output), pixel);
}
