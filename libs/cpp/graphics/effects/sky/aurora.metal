#include <metal_stdlib>

#include "air.h"
#include "aurora.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Aurora {
    static constexpr constant float reference = 1.0e+5F;
    static constexpr constant float2 energies = float2(0.1F, 100.0F);

    effect_aurora_drawing record;

    // --- [FOOTPRINT]

    struct Cell {
        float2 offset;
        float2 outward;
        float2 texel;

        auto across(const float2 direction) const -> float {
            const float leaning = metal::dot(direction, outward);
            return metal::length(texel * float2(metal::sqrt(metal::saturate(1.0F - leaning * leaning)), leaning));
        }
    };

    static auto footprint_uv(const float2 offset) -> float2 {
        const float away = metal::length(float3(offset, reference));
        return 0.5F + 0.5F * offset / metal::sqrt(away * (away + reference));
    }

    static auto cell_at(const float2 uv, const float side) -> Cell {
        const float2 place = 2.0F * uv - 1.0F;
        const float sunk = metal::min(metal::length_squared(place), 1.0F - 2.0F / side);
        const float level = 1.0F - sunk;
        const float root = metal::sqrt(2.0F - sunk);
        const float2 steps(root / level, root / level + sunk * (3.0F - sunk) / (root * level * level));
        return {reference * steps.x * place, safe_normalize(place), 2.0F * reference / side * steps};
    }

    auto swayed(const float2 point, const effect_aurora_sway sway, const float phase, const float texel, const uint field) const -> float2 {
        const float4 noise = perlin_noise<float4>(float3(point / sway.length, phase), field);
        return point + sway.depth * sway.length * frequency_clamp(2.0F * texel / sway.length) * float2(-noise.y, noise.x);
    }

    auto hung(const float2 point, const Cell cell, const Path_tree way) const -> float4 {
        constexpr float half_light = 1.17741F;
        constexpr float dark = 3.5F;
        const effect_aurora_curtains curtains = record.curtains;
        const float3 phases(record.phases);
        const uint field = seeded(record.seed);
        const float texel = metal::sqrt(cell.texel.x * cell.texel.y);
        const float2 folded = swayed(point, curtains.folds, phases.x, texel, branch(field, 0U));
        const float2 sheet = swayed(folded, curtains.curls, phases.y, texel, branch(field, 1U));
        const float3 asked(sheet.x, 0.0F, sheet.y);
        const field_nearest found = way.answer(asked, way.nearest(asked, Path_search{}, Path_place::beyond(INFINITY)));
        const float2 heading = float3(found.heading).xz;
        const float length = way.extents()[found.source].length;
        const bool ends = found.along <= 0.0F || found.along >= length * (1.0F - 0x1p-20F);
        const float past = ends ? found.distance * metal::dot(float3(found.direction).xz, heading) : 0.0F;
        const float beside = metal::copysign(metal::sqrt(metal::max(found.distance * found.distance - past * past, 0.0F)), found.distance);
        const float thin = found.width / half_light;
        const float breadth = metal::length(float2(thin, 0.5F * cell.across(float2(-heading.y, heading.x))));
        const float parted = frequency_clamp(2.0F * cell.across(heading) / curtains.ray_length);
        const float2 seen = fold(Steps<effect_aurora_curtain_limit>(curtains.count), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
            const float away = metal::length(float2(beside - curtains.spacing * (float(index) - 0.5F * float(curtains.count - 1U)), past));
            const float gap = 0.5F + parted * perlin_noise(float2(found.along / curtains.ray_length + phases.z, phases.y), branch(field, 2U + index));
            const float light = metal::exp(-0.5F * away * away / (breadth * breadth)) * (1.0F - curtains.ray_depth * metal::saturate(gap));
            return float2(held.x + light, metal::min(held.y, away));
        });
        const float stretched = 1.0F + 6.0F * (curtains.folds.depth + curtains.curls.depth);
        return float4(seen.x * found.pressure * thin / breadth, 1.0F, 1e-3F * metal::max(seen.y - dark * breadth, 0.0F) / stretched, 1e-3F * breadth);
    }

    // --- [HEIGHTS]

    static auto height_uv(const float energy, const float altitude) -> float2 {
        constexpr float lowest = effect_aurora_lowest;
        constexpr float highest = effect_aurora_highest;
        return metal::saturate(float2(metal::log(energy / energies.x) / metal::log(energies.y / energies.x), metal::sqrt(metal::saturate((altitude - lowest) / (highest - lowest)))));
    }

    // --- [RAY]

    template <typename Footprint, typename Heights>
    auto light(const Ray ray, const Footprint footprint, const Heights heights) const -> float4 {
        struct Walk {
            float at;
            float3 light;
        };

        constexpr float finest = 250.0F;
        constexpr float slowest = 0x1p-20F;
        const float3 eye(0.0F, ray.origin.y, 0.0F);
        const Air_level seen = Air_level::of(eye, ray.direction, record.radius);
        const float2 lean(record.lean);
        const auto above = [&](const float along) { return over_ground(eye + along * ray.direction, record.radius); };
        const float first = metal::max(seen.crossing(float(effect_aurora_lowest), record.radius).last, 0.0F);
        const float last = seen.crossing(float(effect_aurora_highest), record.radius).last;
        const float rate = metal::max(metal::length(ray.direction.xz) + metal::length(lean), slowest);
        const Steps<effect_aurora_sample_limit> steps(record.samples);
        const auto ground = [&](const float along) {
            const float3 level = above(along);
            return footprint(footprint_uv(level.xz - lean * (level.y - reference)));
        };
        const auto step = [&](const uint index, const Walk held) {
            const float left = last - held.at;
            const float4 here = ground(held.at);
            const float clear = 1e+3F * here.z;
            const float even = 4U * index > 3U * steps.count ? left / float(steps.count - index) : 0.0F;
            const float half_breadth = 500.0F * here.w;
            const float run = metal::min(metal::max(metal::max(clear, half_breadth) / rate, even), left);
            const auto lit = [&] {
                const Steps<effect_aurora_reading_limit> readings(metal::max(metal::ceil(run * rate / half_breadth - 0.01F), 1.0F));
                const float4 middle = fold(readings, float4(0.0F), [&](const uint reading, const float4 sum) { return sum + ground(held.at + run * (float(reading) + 0.5F) / float(readings.count)); })
                                      / float(readings.count);
                const float2 ends(above(held.at).y, above(held.at + run).y);
                const float low = metal::min(ends.x, 0.5F * (ends.x + ends.y) - finest);
                const float high = metal::max(ends.y, low + 2.0F * finest);
                const auto sent = [&](const effect_aurora_electrons electrons) {
                    const float energy = metal::clamp(electrons.energy * middle.y, energies.x, energies.y);
                    return electrons.flux * (heights(height_uv(energy, high)) - heights(height_uv(energy, low)));
                };
                return (run * middle.x / (high - low)) * (sent(record.curtains.fast) + sent(record.curtains.slow));
            };
            return Walk{held.at + run, run * rate > clear ? held.light + lit() : held.light};
        };
        const auto traced = [&] {
            const float3 lines = fold(steps, Walk{first, float3(0.0F)}, step, [&](const Walk held) { return held.at < last; }).light;
            return lines.x * float4(record.light[0]) + lines.y * float4(record.light[1]) + lines.z * float4(record.light[2]);
        };
        return metal::isinf(seen.landing()) ? traced() : float4(0.0F);
    }
};

struct Air_row {
    float altitude;
    float warmth;
    packed_float3 particles;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint air_rows = 24U;
constexpr constant metal::array<Air_row, air_rows> upper_air{
    {Air_row{80.0F, 198.6F, packed_float3(3.0e14F, 5.0e10F, 8.1e13F)},
        Air_row{86.0F, 186.9F, packed_float3(1.130e14F, 8.600e10F, 3.031e13F)},
        Air_row{90.0F, 186.9F, packed_float3(5.547e13F, 2.443e11F, 1.479e13F)},
        Air_row{95.0F, 188.4F, packed_float3(2.268e13F, 4.365e11F, 5.830e12F)},
        Air_row{100.0F, 195.1F, packed_float3(9.210e12F, 4.298e11F, 2.151e12F)},
        Air_row{105.0F, 208.8F, packed_float3(3.883e12F, 3.406e11F, 7.645e11F)},
        Air_row{110.0F, 240.0F, packed_float3(1.641e12F, 2.303e11F, 2.621e11F)},
        Air_row{115.0F, 300.0F, packed_float3(7.254e11F, 1.428e11F, 9.646e10F)},
        Air_row{120.0F, 360.0F, packed_float3(3.726e11F, 9.275e10F, 4.395e10F)},
        Air_row{130.0F, 469.3F, packed_float3(1.326e11F, 4.625e10F, 1.375e10F)},
        Air_row{140.0F, 559.6F, packed_float3(6.009e10F, 2.729e10F, 5.702e9F)},
        Air_row{150.0F, 634.4F, packed_float3(3.124e10F, 1.780e10F, 2.750e9F)},
        Air_row{160.0F, 696.3F, packed_float3(1.774e10F, 1.238e10F, 1.460e9F)},
        Air_row{180.0F, 790.1F, packed_float3(6.740e9F, 6.747e9F, 4.921e8F)},
        Air_row{200.0F, 854.6F, packed_float3(2.925e9F, 4.050e9F, 1.918e8F)},
        Air_row{220.0F, 899.0F, packed_float3(1.373e9F, 2.573e9F, 8.145e7F)},
        Air_row{240.0F, 929.7F, packed_float3(6.778e8F, 1.695e9F, 3.653e7F)},
        Air_row{260.0F, 951.0F, packed_float3(3.459e8F, 1.143e9F, 1.700e7F)},
        Air_row{300.0F, 976.0F, packed_float3(9.593e7F, 5.433e8F, 3.942e6F)},
        Air_row{350.0F, 990.1F, packed_float3(2.069e7F, 2.249e8F, 6.850e5F)},
        Air_row{400.0F, 995.8F, packed_float3(4.669e6F, 9.584e7F, 1.252e5F)},
        Air_row{450.0F, 998.2F, packed_float3(1.086e6F, 4.164e7F, 2.368e4F)},
        Air_row{500.0F, 999.2F, packed_float3(2.592e5F, 1.836e7F, 4.607e3F)},
        Air_row{600.0F, 999.9F, packed_float3(1.575e4F, 3.707e6F, 1.880e2F)}}
};
constexpr constant metal::array<float4, 8> dissipation{
    {float4(1.24616F, 1.45903F, -2.42269e-1F, 5.95459e-2F),
        float4(2.23976F, -4.22918e-7F, 1.36458e-2F, 2.53332e-3F),
        float4(1.41754F, 1.44597e-1F, 1.70433e-2F, 6.39717e-4F),
        float4(2.48775e-1F, -1.50890e-1F, 6.30894e-9F, 1.23707e-3F),
        float4(-4.65119e-1F, -1.05081e-1F, -8.95701e-2F, 1.22450e-2F),
        float4(3.86019e-1F, 1.75430e-3F, -7.42960e-4F, 4.60881e-4F),
        float4(-6.45454e-1F, 8.49555e-4F, -4.28581e-2F, -2.99302e-3F),
        float4(9.48930e-1F, 1.97385e-1F, -2.50660e-3F, -2.06938e-3F)}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto dissipated(const float energy, const float column) -> float {
    const float logarithm = metal::log(energy);
    const float4 powers(1.0F, logarithm, logarithm * logarithm, logarithm * logarithm * logarithm);
    const auto shape = [&](const uint index) { return metal::exp(metal::dot(dissipation[index], powers)); };
    const auto lobe = [&](const uint index)
                          __attribute__((always_inline)) { return shape(index) * metal::powr(column, shape(index + 1U)) * metal::exp(-shape(index + 2U) * metal::powr(column, shape(index + 3U))); };
    return lobe(0U) + lobe(4U);
}

auto emitted(const float energy, const float kilometers) -> float3 {
    constexpr float3 weights(28.0134F, 15.9994F, 31.9988F);
    constexpr float gas = 8.314463e+7F;
    constexpr float avogadro = 6.02214e+23F;
    constexpr float pair_energy = 0.035F;
    constexpr float kilorayleighs = 0.62415F;
    const uint row = partition_point(1U, air_rows - 1U, [&](const uint index) { return upper_air[index].altitude <= kilometers; });
    const Air_row below = upper_air[row - 1U];
    const Air_row above = upper_air[row];
    const float share = metal::saturate((kilometers - below.altitude) / (above.altitude - below.altitude));
    const float warmth = metal::mix(below.warmth, above.warmth, share);
    const float3 particles = metal::exp(metal::mix(metal::log(float3(below.particles)), metal::log(float3(above.particles)), share));
    const float number = metal::dot(particles, float3(1.0F));
    const float weight = metal::dot(particles, weights) / number;
    const float globe = 6356.8F / (6356.8F + kilometers);
    const float rise = gas * warmth / (weight * 980.665F * globe * globe);
    const float column = 2.0F / energy * metal::powr(number / avogadro * weight * rise / 6.0e-6F, 0.7F);
    const float rate = kilorayleighs * dissipated(energy, column) / (pair_energy * rise);

    const float nitrogen = particles.x;
    const float oxygen = particles.y;
    const float molecules = particles.z;
    const float3 struck = float3(0.92F, 0.56F, 1.0F) * particles;
    const float3 shares = struck / metal::dot(struck, float3(1.0F));
    const float handed = 2.8e-11F * oxygen / (2.8e-11F * oxygen + 4.0e-12F * molecules + 0.38F);
    const float quick = 1.28F / (1.28F + 4.0e-12F * metal::exp(-865.0F / warmth) * molecules + 2.0e-14F * oxygen);
    const float slow = 0.0071F / (0.0093F + 2.0e-11F * metal::exp(107.8F / warmth) * nitrogen + 2.9e-11F * metal::exp(67.5F / warmth) * molecules + 5.0e-12F * oxygen);
    return rate * float3(0.1F * handed * quick, 0.9F * (shares.y + shares.z) * slow, 0.0145F * shares.x);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_aurora_heights(metal::texture2d<float, metal::access::write> output [[texture(0)]]) {
    constexpr uint most_rows = 512U;
    constexpr uint pieces = 4U;
    const uint2 position = grid_position();
    const float2 last = float2(texture_extent(output) - 1U);
    const float energy = Aurora::energies.x * metal::powr(Aurora::energies.y / Aurora::energies.x, float(position.x) / last.x);
    const auto altitude = [&](const float row) {
        constexpr float lowest = 1e-3F * float(effect_aurora_lowest);
        constexpr float highest = 1e-3F * float(effect_aurora_highest);
        return lowest + (highest - lowest) * (row / last.y) * (row / last.y);
    };
    const float3 below = fold(Steps<pieces * most_rows>(pieces * position.y), float3(0.0F), [&](const uint piece, const float3 held) {
        const float low = altitude(float(piece) / float(pieces));
        const float high = altitude(float(piece + 1U) / float(pieces));
        return held + 1e+5F * (high - low) * emitted(energy, 0.5F * (low + high));
    });
    output.write(float4(below, 1.0F), position);
}

[[kernel]] void effect_aurora_footprint(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> current [[texture(1)]],
    metal::texture2d<float> energy [[texture(2)]],
    const device uchar* const block [[buffer(0)]]) {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    constexpr metal::sampler edge(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Aurora aurora{*reinterpret_cast<const device effect_aurora_drawing*>(block)};
    const Path_tree way{reinterpret_cast<const device field_tree*>(block + sizeof(effect_aurora_drawing))};
    const float side = float(output.get_width());
    const Aurora::Cell cell = Aurora::cell_at(graphics::shading::sample_position(position) / side, side);
    const float2 point = cell.offset + transform(aurora.record.view.camera.view_to_world)[3].xz;
    const float4 area(aurora.record.area);
    const float2 uv = 0.5F + 0.5F * safe_div(point - area.xy, area.zw);
    const auto even = [&] {
        const float2 painted = 2.0F * area.zw / float2(metal::max(texture_extent(current), 1U));
        return float4(1.0F, 1.0F, 0.0F, 1e-3F * metal::max(metal::max(painted.x, painted.y), cell.texel.y));
    };
    const bool follows = way.held->leaf_count > 0U;
    const float4 hung = follows ? aurora.hung(point, cell, way) : even();
    const float share = metal::is_null_texture(current) ? float(follows) : metal::max(current.sample(bounded, uv).r, 0.0F);
    const float deeper = metal::is_null_texture(energy) ? 1.0F : metal::max(energy.sample(edge, uv).r, 0.0F);
    output.write(hung * float4(share, deeper, 1.0F, 1.0F), position);
}

[[host_name("effect_aurora")]] [[kernel]] void aurora(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> light [[texture(1)]],
    metal::texture2d<float, metal::access::write> sphere [[texture(2)]],
    metal::texture2d<float> footprint [[texture(3)]],
    metal::texture2d<float> heights [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]],
    metal::texture2d<float, metal::access::read> scene [[texture(6)]],
    constant effect_aurora_drawing& drawing [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Aurora aurora{drawing};
    const auto below = [&](const float2 uv) { return table_sample(heights, uv).xyz; };
    const auto seen = [&](const Ray ray) { return aurora.light(ray, [&](const float2 uv) { return footprint.sample(linear, uv); }, below); };
    const float2 at = graphics::shading::sample_position(position);
    const auto all_sky = [&] {
        const float3 way = graphics::shading::octahedral_direction(at / float2(texture_extent(sphere)));
        return seen(Ray{transform(drawing.view.camera.view_to_world)[3].xyz, way});
    };
    const auto picture = [&] {
        const Ray ray = world_ray(drawing.view, at);
        const bool open = present(ray.direction) && !metal::isfinite(graphics::shading::surface_distance(drawing.view, ray, depth, position));
        return open ? seen(ray) : float4(0.0F);
    };
    const float4 shone = metal::is_null_texture(output) && metal::is_null_texture(light) ? float4(0.0F) : picture();
    const float4 base = display_decoded(read_or(scene, position, float4(0.0F)), drawing.source);
    write_bound(sphere, metal::is_null_texture(sphere) ? float4(0.0F) : all_sky(), position);
    write_bound(light, shone, position);
    write_bound(output, display_encoded(lit_over(base, metal::max(air_seen(shone), 0.0F)), drawing.destination), position);
}
