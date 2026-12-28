#include <metal_stdlib>

#include "burn.h"
#include "emulsions.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float burn_unopened = 4.0F * float(imaging_film_burn_cells);

// --- [TYPES] ---------------------------------------------------------------------------

struct Burnt_film {
    float heat;
    float cooked;
    float gelatin;
    float edge;

    static auto of(const float4 held) -> Burnt_film { return {held.x, held.y, held.z, held.w}; }

    auto stored() const -> float4 { return {heat, cooked, gelatin, edge}; }

    auto browned() const -> float { return metal::saturate(gelatin); }

    auto charred() const -> float { return metal::saturate(gelatin - 1.0F); }
};

struct Burn_grid {
    float side;

    static auto of(const Film_frame frame) -> Burn_grid {
        constexpr float margin = 1.25F;
        return {margin * metal::max(frame.gauge.picture[0], frame.gauge.picture[1])};
    }

    auto pitch() const -> float { return side / float(imaging_film_burn_cells); }

    auto point(const float2 cell) const -> float2 { return cell * pitch() - 0.5F * side; }

    auto cell(const float2 point) const -> float2 { return (point + 0.5F * side) / pitch(); }

    auto holds(const float2 point) const -> bool { return metal::all(metal::abs(point) < 0.5F * side); }

    auto pixels(const Film_frame frame) const -> float { return pitch() / frame.pixel; }
};

struct Burn_state {
    metal::texture2d<float, metal::access::sample> held;

    auto operator()(const float2 cell, const uint plane = 0U) const -> float4 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
        const float2 inside = metal::clamp(cell, 0.5F, float(imaging_film_burn_cells) - 0.5F);
        return held.sample(linear, inside + float2(0.0F, float(plane * uint(imaging_film_burn_cells))));
    }

    auto smooth(const float2 cell) const -> float4 {
        return cubic_bspline_taps([&](const float2 at, const float weight) { return weight * (*this)(at); }, cell - 0.5F, bool2(true));
    }

    auto rise(const float2 cell) const -> metal::float2x4 {
        const float2 half_cell(0.5F, 0.0F);
        return {smooth(cell + half_cell) - smooth(cell - half_cell), smooth(cell + half_cell.yx) - smooth(cell - half_cell.yx)};
    }
};

struct Blister {
    float2 apart;
    float radius;
    float power;
    float cooked;
    float bond;
};

struct Blister_layer {
    float covered;
    float walls;
    float cores;
    float2 lift;
};

struct Hole {
    float edge;
    float share;
    float skin;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_of(const Imaging_film_burn_pass pass) -> uint {
    constexpr uint stream = 0x6275726EU;
    return branch(pass.frame.draws(stream), uint(pass.stopped));
}

inline auto creep_of(const Imaging_film_burn_pass pass) -> float2 { return metal::transpose(rotation(pass.frame.gauge.travel)) * float2(0.0F, pass.crawled); }

inline auto neutral_density(const float4 dye) -> float { return metal::dot(dye.xyz, float3(1.0F / 3.0F)) + dye.w; }

// --- [CHEMISTRY]

[[gnu::always_inline]] inline auto dyes_left(const Imaging_film_burn burn, const float cooked) -> float3 {
    constexpr float spent = 8.0F;
    const float3 failing = float3(burn.dyes.failing) / burn.lamp.soaking;
    const float3 dose = metal::exp(metal::min(cooked / burn.lamp.soaking - failing, spent)) - metal::exp(-failing);
    return metal::mix(float3(burn.dyes.residue), float3(1.0F), metal::exp2(-metal::max(dose, 0.0F)));
}

[[gnu::always_inline]] inline auto melted_share(const Imaging_film_burn burn, const float cooked) -> float {
    return metal::smoothstep(burn.emulsion.melting, burn.emulsion.melting + burn.lamp.soaking, cooked);
}

template <typename Show>
[[gnu::always_inline]] inline auto light_through(const Show show, const float4 dye, const float3 left, const float kept, const float3 stain) -> float3 {
    return show(kept * float4(left * dye.xyz, dye.w)) * metal::exp10(-stain);
}

[[gnu::always_inline]] inline auto cooked_gelatin(const Imaging_film_burn burn, const Burnt_film before, const float cooked, const float heat, const float duration) -> float {
    constexpr float leaving = 0.75F;
    const auto running = [&](const float at) { return burn.emulsion.clearing * melted_share(burn, at); };
    const float2 limits(burn.dyes.cooking);
    const float browns = smootherstep(limits.x, 2.0F * limits.x, heat) * (1.0F - smootherstep(leaving * limits.y, limits.y, heat));
    const float chars = melted_share(burn, cooked) * metal::smoothstep(0.5F * burn.emulsion.melting, burn.emulsion.melting, heat);
    const float left = before.gelatin * safe_div(1.0F - running(cooked), 1.0F - running(before.cooked), 1.0F);
    const float raw = 1.0F - metal::saturate(left);
    const float brown = left > 1.0F ? left : 1.0F - raw * metal::exp(-burn.dyes.browning_rate * duration * browns);
    return 2.0F - (2.0F - brown) * metal::exp(-burn.emulsion.charring * duration * chars);
}

// --- [HEAT]

template <typename Show>
[[gnu::always_inline]] inline auto heated(const Imaging_film_burn_pass pass, const uint2 cell, const Burn_state state, const Show show) -> Burnt_film {
    constexpr float coldest = 1e-6F;
    constexpr uint searched = 25U;
    constexpr float most = 40.0F;
    const Imaging_film_burn burn = pass.burn;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float pitch = grid.pitch();
    const float2 place = shading::sample_position(cell);
    const float2 at = grid.point(place);
    const Burnt_film before = Burnt_film::of(state(place));
    const uint field = field_of(pass);
    const auto around = [](const uint index) { return float2(float(index % 3U), float(index / 3U)) - 1.0F; };

    const float reach = burn.lamp.spreading / pitch;
    const float variance = reach * reach * pass.duration;
    const float stride = metal::max(metal::sqrt(3.0F * variance), 1.0F);
    const bool wide = stride > 1.0F;
    const float outer = variance / (2.0F * (stride * stride + (wide ? 1.0F / 6.0F : 0.0F)));
    const auto turn = stride * rotation(wide ? math_golden_angle * float(pass.step) : 0.0F);
    const float conducted = fold(Steps<9U>(), 0.0F, [&](const uint index, const float sum) {
        const float2 offset = around(index);
        const float2 weight = metal::select(float2(outer), float2(1.0F - 2.0F * outer), offset == 0.0F);
        return sum + weight.x * weight.y * state(place + turn * offset).x;
    });

    struct Neighbors {
        float nearest;
        float hottest;
        float2 rise;
    };

    const Neighbors near = fold(Steps<9U>(), Neighbors{before.edge, before.heat, float2(0.0F)}, [&](const uint index, const Neighbors held) {
        const float2 offset = around(index);
        const Burnt_film beside = Burnt_film::of(state(place + offset));
        return Neighbors{metal::min(held.nearest, beside.edge + metal::length(offset)), metal::max(held.hottest, beside.heat), held.rise + offset * beside.heat / 6.0F};
    });

    const float dark = burn.emulsion.clearing * melted_share(burn, before.cooked);
    const float3 stain = float3(burn.dyes.browning) * before.browned() + float3(burn.emulsion.soot) * (burn.emulsion.opacity * before.charred() * (1.0F - dark));
    const float passed = metal::dot(metal::saturate(light_through(show, state(place + creep_of(pass) / pitch, 1U), dyes_left(burn, before.cooked), 1.0F - dark, stain)), float3(1.0F / 3.0F));
    const auto drawn = [&](const float finer, const uint stream) { return gradient_noise(finer * at / burn.lamp.unevenness_size, branch(field, stream)); };
    const float strays = (drawn(1.0F, 0U) + 0.5F * drawn(2.3F, 1U)) / metal::sqrt(1.25F);
    const float uneven = metal::max(1.0F + burn.lamp.unevenness * strays, 0.0F);
    const float film = metal::saturate(0.5F + before.edge);
    const float taken = burn.lamp.heating * gaussian_weight(metal::length_squared(at - float2(burn.lamp.center)), burn.lamp.beam) * (1.0F - burn.lamp.absorption * passed) * uneven * film;

    const float lost = burn.lamp.cooling * pass.duration;
    const float heat = conducted * metal::exp(-lost) + taken * pass.duration * exprel(-lost);
    const float middle = 0.5F * (conducted + heat);
    const float soaking = burn.lamp.soaking;
    const float dose = metal::exp(metal::min((middle - before.cooked) / soaking, most)) - metal::exp(-before.cooked / soaking);
    const float cooked = before.cooked + soaking * metal::log(1.0F + metal::max(burn.lamp.heating * pass.duration / soaking * dose, 0.0F));

    const auto hole_beside = [&] {
        return fold(Steps<searched * searched>(), near.nearest, [&](const uint index, const float nearest) {
            const float2 offset = float2(float(index % searched), float(index / searched)) - float(searched / 2U);
            return metal::min(nearest, state(place + offset).w + metal::length(offset));
        });
    };
    const float beside = middle > 0.5F * burn.support.tearing ? hole_beside() : near.nearest;
    const float drawn_back = burn.support.retreat * pass.duration / pitch * smootherstep(burn.support.tearing, burn.support.tearing + burn.lamp.soaking, middle);
    const float nearest = beside < float(imaging_film_burn_cells) ? beside - drawn_back : burn_unopened;
    const float torn = metal::max(heat, near.hottest) >= 1.0F ? metal::clamp((1.0F - heat) / metal::max(metal::length(near.rise), coldest), -1.0F, 1.0F) : burn_unopened;
    return {heat, cooked, cooked_gelatin(burn, before, cooked, middle, pass.duration), metal::max(metal::min(nearest, torn), -burn_unopened)};
}

template <typename Dyes>
[[gnu::always_inline]] inline auto averaged_dyes(const Imaging_film_burn_pass pass, const uint2 cell, const Dyes dyes) -> float4 {
    constexpr uint most = 16U;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float width = grid.pixels(pass.frame);
    const float2 middle = pass.frame.texel(grid.point(shading::sample_position(cell)));
    const uint across = metal::max(Steps<most>(metal::ceil(0.5F * width)).count, 1U);
    return fold(Steps<most * most>(across * across), float4(0.0F), [&](const uint index, const float4 sum) {
        const float2 share = (float2(uint2(index % across, index / across)) + 0.5F) / float(across) - 0.5F;
        return sum + dyes(middle + width * share);
    }) / float(across * across);
}

// --- [BLISTERS]

template <typename Cooked, typename Thick>
[[gnu::always_inline]] inline auto blistered(const Imaging_film_burn burn, const uint field, const float2 at, const float2 rise, const float window, const Cooked cooked, const Thick thick)
    -> Blister_layer {
    constexpr uint scales = 3U;
    constexpr uint across = 4U;
    constexpr uint near = across * across;
    constexpr float widest = 1.5F;
    const Imaging_film_burn_blisters blisters = burn.blisters;
    const float melting = burn.emulsion.melting;
    const float level = cooked(at);
    const auto loosened = [&](const float felt) { return smootherstep(burn.emulsion.loosening, burn.emulsion.loosening + burn.lamp.soaking, felt); };
    const float loose = loosened(level);
    const float lengthened = blisters.stretch * smootherstep(metal::mix(blisters.boiling, melting, 0.6F), melting + burn.lamp.soaking, level);
    const float2 pull = safe_normalize(rise) * metal::sqrt(lengthened / (1.0F + lengthened));
    return fold(Steps<scales>(), Blister_layer{0.0F, 0.0F, 0.0F, float2(0.0F)}, [&](const uint scale, const Blister_layer held) {
        const float size = blisters.size * metal::powr(blisters.fineness, float(scale));
        const float pitch = size / blisters.crowding;
        const float bound = 1.4F * pitch * (1.0F - metal::length_squared(pull));
        const float begins = metal::mix(blisters.boiling, melting, 0.15F * float(scales - 1U - scale));
        const float full = 0.6F * metal::max(melting - begins, burn.lamp.soaking);
        const float resolved = metal::smoothstep(1.0F, 3.0F, size / window);
        const int2 first = int2(metal::floor(at / pitch - 0.5F)) - 1;
        const bool rises = resolved > 0.0F && level + 2.5F * pitch * metal::length(rise) > begins;
        metal::array<Blister, near> sites{};
        each(Steps<near>(rises ? near : 0U), [&](const uint index) {
            const int2 cell = first + int2(uint2(index % across, index / across));
            const float4 draw = unit_draws(int4(cell, int(scale), 0), field);
            const float2 site = (float2(cell) + 0.1F + 0.8F * draw.xy) * pitch;
            const float felt = cooked(site);
            const float grown = metal::saturate((felt - metal::mix(begins, melting, draw.w)) / full);
            const float mature = 0.5F * size * metal::exp(blisters.size_spread * metal::clamp(normal_quantile(draw.z), -widest, widest));
            const float pressed = 0.75F + 0.85F * loosened(felt);
            const float radius = metal::min(mature * metal::sqrt(grown * thick(site)) * pressed, bound);
            const float2 offset = at - site;
            const float2 apart = offset - pull * metal::dot(offset, pull);
            sites[index] = {apart, radius, radius > 0.0F ? metal::length_squared(apart) - radius * radius : INFINITY, felt, metal::fract(61.0F * draw.z + 37.0F * draw.w)};
        });
        const uint owner = fold(Steps<near>(rises ? near : 0U), 0U, [&](const uint index, const uint best) { return sites[index].power < sites[best].power ? index : best; });
        const Blister own = sites[owner];

        struct Outline {
            float depth;
            float wall;
        };

        const Outline outline = fold(Steps<near>(rises && own.radius > 0.0F ? near : 0U), Outline{own.radius - metal::length(own.apart), INFINITY}, [&](const uint index, const Outline sofar) {
            const Blister other = sites[index];
            const auto joined = [&] {
                const float between = metal::max(metal::length(other.apart - own.apart), FLT_MIN);
                const float breaks = metal::mix(melting, blisters.bursting, metal::fract(own.bond + other.bond));
                const float broken = metal::smoothstep(breaks, breaks + 0.5F * burn.lamp.soaking, 0.5F * (own.cooked + other.cooked));
                const float reach = other.radius - metal::length(other.apart) - 2.0F * (1.0F - broken) * (own.radius + other.radius);
                const float fillet = metal::max(0.3F * own.radius * broken, FLT_MIN);
                const float blend = metal::max(fillet - metal::abs(sofar.depth - reach), 0.0F);
                return Outline{metal::max(sofar.depth, reach) + 0.25F * blend * blend / fillet, metal::min(sofar.wall, 0.5F * (other.power - own.power) / between + 4.0F * broken * size)};
            };
            return index != owner && other.radius > 0.0F ? joined() : sofar;
        });
        const float inside = own.radius > 0.0F ? metal::min(outline.depth, outline.wall) : -INFINITY;
        const float share = metal::saturate((level - begins) / (metal::max(melting - begins, 0.0F) + full));
        const float mean = -expm1(-0.25F * M_PI_F * blisters.crowding * blisters.crowding * metal::exp(2.0F * blisters.size_spread * blisters.size_spread) * share * thick(at));
        const float covered = metal::mix(mean, own.radius > 0.0F ? shape_coverage(-inside, window) : 0.0F, resolved) * (1.0F - held.covered);
        const float rim = metal::mix(0.24F, 0.42F, loose) * metal::min(own.radius, 0.6F * size);
        const float steep = metal::mix(0.6F, 1.0F - metal::smoothstep(0.5F * rim - 0.5F * window, rim + 0.5F * window, inside), resolved);
        return Blister_layer{
            held.covered + covered,
            held.walls + covered * steep * metal::mix(0.6F, 1.0F, loose),
            held.cores + covered * (1.0F - steep),
            held.lift + covered * resolved * steep * 0.2F * size * safe_normalize(own.apart)
        };
    });
}

// --- [OPENING]

[[gnu::always_inline]] inline auto opened(
    const Imaging_film_burn_support support, const uint field, const float2 at, const float smooth, const float window, const Burn_grid grid, const Burn_state state) -> Hole {
    const auto torn = [&] {
        const int2 cell = int2(metal::floor(at / support.shards));
        const float2 pieces = fold(Steps<9U>(support.facets > 0.0F ? 9U : 0U), float2(0.0F, FLT_MIN), [&](const uint index, const float2 held) {
            const int2 beside = cell + int2(uint2(index % 3U, index / 3U)) - 1;
            const float2 site = (float2(beside) + unit_draws(int4(beside, 0, 7), field).xy) * support.shards;
            const float apart = metal::length(at - site);
            const float weight = metal::exp(-24.0F * apart / support.shards);
            return held + weight * float2(metal::min(grid.pitch() * state(grid.cell(site)).w, smooth + apart), 1.0F);
        });
        return metal::mix(smooth, pieces.x / pieces.y, support.facets) + 0.02F * support.shards * perlin_noise(at / (0.2F * support.shards), branch(field, 21U));
    };
    const float edge = smooth < 2.0F * support.shards + support.roll ? torn() : smooth;
    const float hanging = support.lip * (0.1F + 2.6F * metal::max(perlin_noise(0.7F * at / support.shards, branch(field, 15U)), 0.0F));
    return {edge, shape_coverage(edge, window), metal::exp(metal::min(edge, 0.0F) / hanging)};
}

// --- [PICTURE]

template <typename Dyes, typename Show>
[[gnu::always_inline]] inline auto burned(const Imaging_film_burn_pass pass, const float2 place, const Dyes dyes, const Burn_state state, const Show show) -> float4 {
    constexpr uint taps = 12U;
    const Imaging_film_burn burn = pass.burn;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float pixel = pass.frame.pixel;
    const float2 at = metal::transpose(rotation(pass.frame.gauge.travel)) * pass.frame.after(pass.stopped, pass.frame.point(place)) - (pass.creeps != 0U ? float2(0.0F) : creep_of(pass));
    const float2 cell = grid.cell(at);
    const Burnt_film film = Burnt_film::of(grid.holds(at) ? state.smooth(cell) : float4(0.0F, 0.0F, 0.0F, burn_unopened));

    const auto shown = [&]() __attribute__((always_inline)) {
        constexpr float flattest = 0.25F;
        const uint field = field_of(pass);
        const auto noise = [&](const float size, const uint stream) { return perlin_noise(branch(field, stream))(at / size, pixel / size).value; };
        const float level = film.cooked;
        const float size = burn.blisters.size;
        const float shards = burn.support.shards;
        const metal::float2x4 slopes = state.rise(cell);
        const float2 rise = float2(slopes[0].y, slopes[1].y) / grid.pitch();
        const float edge = grid.pitch() * film.edge / metal::max(metal::length(float2(slopes[0].w, slopes[1].w)), flattest);
        const float soft = metal::smoothstep(0.5F * burn.support.softening, 1.5F * burn.support.softening, level);
        const auto buckled = [&](const uint stream) { return noise(0.9F * shards, stream) + 0.45F * noise(0.38F * shards, stream + 2U); };
        const float2 buckle(buckled(16U), buckled(17U));
        const float settled = metal::saturate((level - 0.5F * burn.support.softening) / (burn.blisters.boiling - 0.5F * burn.support.softening));
        const float focus = 4.0F * settled * (1.0F - settled) * burn.support.swelling * burn.support.defocus * (0.8F + 0.4F * noise(3.0F * shards, 20U));
        const float window = pixel + focus;
        const Hole hole = opened(burn.support, field, at, edge, window, grid, state);
        const Blister_layer blisters = blistered(
            burn,
            field,
            at,
            rise,
            window,
            [&](const float2 point) { return state(grid.cell(point)).y; },
            [&](const float2 point) {
                const float formed = metal::saturate(neutral_density(state(grid.cell(point + creep_of(pass)), 1U)) / metal::max(burn.blisters.thickness, FLT_MIN));
                return formed * formed;
            });

        const float2 moved = place - (burn.support.buckling * soft * buckle + blisters.lift) / pixel;
        const auto unsharp = [&] {
            return fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 sum) { return sum + dyes(moved + 0.5F * focus / pixel * fibonacci_point(tap, taps).disc()); }) / float(taps);
        };
        const float4 dye = focus > 0.5F * pixel ? unsharp() : dyes(moved);

        const float melted = melted_share(burn, level);
        const float cleared = burn.emulsion.clearing * melted;
        const float crust = noise(0.62F * size, 8U) + 0.7F * noise(0.24F * size, 9U) + 0.6F * noise(0.09F * size, 10U);
        const float3 left = dyes_left(burn, level * (1.0F + burn.dyes.crusting * crust));
        const float stretched = 1.0F - burn.emulsion.thinning * blisters.cores;

        const float formed = metal::saturate(neutral_density(dye) / metal::max(burn.blisters.thickness, FLT_MIN));
        const float net = 1.0F - metal::smoothstep(0.0F, 0.25F, metal::abs(noise(0.3F * size, 30U) + 0.5F * noise(0.13F * size, 31U)));
        const float crumbled = burn.blisters.crumbling * net * (1.0F - formed) * smootherstep(burn.blisters.boiling, burn.emulsion.loosening, level);
        const float2 outward = at - float2(burn.lamp.center);
        const float reach = metal::max(metal::length(outward), FLT_MIN);
        const float streak = gradient_noise(float3(burn.lamp.beam / size * outward / reach, reach / (6.0F * size)), branch(field, 32U));
        const float streaked = metal::max(1.0F + burn.dyes.streaks * streak, 0.0F);

        const float line = (level - burn.emulsion.loosening) / metal::max(metal::length(rise), FLT_MIN) / (0.35F * size * (0.6F + metal::saturate(0.5F + noise(1.4F * size, 28U))));
        const float4 fold_line = perlin_noise<float4>(at / (3.5F * shards) + 0.12F * buckle, branch(field, 5U));
        const float across = 3.5F * shards * metal::abs(fold_line.w) / metal::max(metal::length(fold_line.xy), 0.05F) / burn.support.crease_width;
        const float creased = smootherstep(burn.support.softening, burn.blisters.boiling + 0.3F * burn.support.softening, level) * metal::smoothstep(0.0F, 0.15F, noise(2.2F * shards, 6U))
                              * (1.0F - film.charred()) * metal::exp(-across * across);
        const float rolled = metal::saturate(hole.edge / burn.support.roll);
        const float beaded = 2.0F * metal::sqrt(rolled * (1.0F - rolled));

        const float charred = burn.emulsion.opacity * film.charred() * metal::mix(1.0F, film.charred(), blisters.cores);
        const float scorched = burn.emulsion.scorch * smootherstep(burn.blisters.boiling, burn.emulsion.melting, level) * (1.0F - melted);
        const float speckled = burn.emulsion.grain * soft * (noise(0.09F * size, 26U) + 0.8F * noise(0.05F * size, 25U));
        const float blocking = (1.0F - 0.85F * cleared) * (burn.blisters.scattering * blisters.walls + speckled + crumbled) + (1.0F - cleared) * (charred + scorched)
                               + burn.emulsion.ridge * metal::exp(-line * line) + burn.support.crease * creased + burn.support.bead * beaded;
        const float3 stain = float3(burn.dyes.browning) * (film.browned() * streaked * metal::mix(stretched, 1.0F, cleared)) + float3(burn.emulsion.soot) * metal::max(blocking, 0.0F);
        const float3 light = light_through(show, dye, left, stretched * (1.0F - cleared), stain);

        const float3 hanging = metal::exp10(-0.5F * float3(burn.dyes.browning) - 0.08F);
        const float3 through = metal::mix(float3(1.0F), hanging, hole.skin);
        return float4(metal::mix(light, through, hole.share), 1.0F - hole.share * (1.0F - hole.skin));
    };
    return film.cooked > 0.0F || film.edge <= 0.0F ? shown() : float4(show(dyes(place)), 1.0F);
}

// --- [DYES]

inline auto dyes_of(const Imaging_film_burn_pass pass, const metal::texture2d<float, metal::access::sample> film) {
    return [=](const float2 texel) {
        constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
        constexpr float darkest = 1e-4F;
        const float4 held = film.sample(linear, texel);
        return pass.pictured != 0U ? float4(-metal::log10(metal::max(held.rgb + 1.0F - metal::saturate(held.a), darkest)), 0.0F) : held;
    };
}

inline auto shown_by(const metal::texture2d<float, metal::access::read> table, const film_stage_code stage) {
    return [=](const float4 dye) { return metal::is_null_texture(table) ? metal::exp10(-dye.xyz - dye.w) : Film_table{table}.transmitted(stage, dye); };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_film_burn_heat(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> before [[texture(1)]],
    metal::texture2d<float, metal::access::sample> dyes [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    constant Imaging_film_burn_pass& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const uint2 cell(at.x, at.y % uint(imaging_film_burn_cells));
    const bool holds_dyes = at.y >= uint(imaging_film_burn_cells);
    const Imaging_film_burn_pass pass = settings;
    const auto started = [&] { return holds_dyes ? averaged_dyes(pass, cell, dyes_of(pass, dyes)) : float4(0.0F, 0.0F, 0.0F, burn_unopened); };
    const auto advanced = [&] {
        const Burn_state state{before};
        return !holds_dyes && pass.duration > 0.0F ? heated(pass, cell, state, shown_by(table, pass.frame.stage)).stored() : state(shading::sample_position(cell), uint(holds_dyes));
    };
    output.write(metal::is_null_texture(before) ? started() : advanced(), at);
}

[[kernel]] void imaging_film_burn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::sample> state [[texture(3)]],
    constant Imaging_film_burn_pass& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Imaging_film_burn_pass pass = settings;
    const auto held = dyes_of(pass, dyes);
    const auto crept = [&](const float2 place) {
        constexpr float frame_line = 4.0F;
        const Film_picture found = pass.frame.picture(rotation(pass.frame.gauge.travel) * pass.frame.point(place) + float2(0.0F, pass.crawled));
        return metal::mix(float4(float3(0.0F), frame_line), held(found.texel), found.share);
    };
    const auto under = [&](const float2 place) { return pass.creeps != 0U ? crept(place) : held(place); };
    output.write(burned(pass, shading::sample_position(at), under, Burn_state{state}, shown_by(table, pass.frame.stage)), at);
}
