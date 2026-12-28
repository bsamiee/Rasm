#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "repair.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr constant float reduced_shares[]{1.0334F, 0.6836F, 0.1507F};
constexpr constant float reduced_axis = reduced_shares[0] + 2.0F * (reduced_shares[1] + reduced_shares[2]);
constexpr constant float reduced_whole = reduced_axis * reduced_axis;
constexpr constant float raised_share = 0.027F * reduced_whole;
constexpr constant float kept_shares[]{0.7753F, 0.0312F};
constexpr constant float whole = 0.99F;
constexpr constant float grain_answers[]{0.012F, 0.30F, 0.75F, 0.365F};
constexpr constant float grain_fall = 0.30F;
constexpr constant float finest_drawn = 1.12F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Donated {
    float4 color;
    float trust;
    imaging_repair_evidence evidence;
};

struct Donors {
    imaging_repair repair;
    metal::texture2d<float, metal::access::read> holes;
    const thread metal::array<metal::texture2d<float>, imaging_repair_most_donors>& pictures;
    const thread metal::array<metal::texture2d<float>, imaging_repair_most_donors>& motions;

    auto operator()(const uint2 position) const -> Donated {
        const float2 at = graphics::shading::sample_position(position);
        const float2 extent = float2(texture_extent(holes));
        const Donated none{float4(0.0F), 0.0F, imaging_repair_evidence_copied};
        return fold(Steps<imaging_repair_most_donors>(repair.donors), none, [&](const uint index, const Donated held) {
            const imaging_repair_donor donor = repair.donor[index];
            const metal::texture2d<float> picture = pictures[index];
            const graphics::shading::Motion moved = graphics::shading::Motion_reader::over(motions[index], donor.motion, extent)(at, donor.seconds);
            const float2 place = at + moved.offset + float2(donor.offset);
            const bool reaches = !metal::is_null_texture(picture) && graphics::shading::inside_extent(place, texture_extent(picture));
            const auto seen = [&] {
                const float4 color = sampled(picture, place, Texture_filter{repair.sampling, 3, shading_texture_wrap_clamp, shading_texture_wrap_clamp});
                const bool copied = donor.evidence == imaging_repair_evidence_copied && graphics::shading::inside_extent(place, texture_extent(holes));
                const float open = copied ? 1.0F - metal::saturate(holes.read(uint2(place)).a) : 1.0F;
                return Donated{color, present(color) && color.a > 0.0F ? moved.confidence * open : 0.0F, donor.evidence};
            };
            const Donated found = reaches ? seen() : none;
            return found.trust > held.trust ? found : held;
        });
    }
};

struct Place {
    float2 offset;
    float missed;
};

struct Grain {
    metal::texture2d<float, metal::access::read> sizes;
    imaging_repair_grain_pass pass;

    auto laid(const float3 light, const uint2 position, const float share) const -> float3 {
        struct Sum {
            float3 level;
            float2 variance;
        };

        const imaging_noise_profile noise = noise_bounded(sizes.read(uint2(0U)).xy);
        const float2 at = graphics::shading::sample_position(position + uint2(pass.origin.x, pass.origin.y));
        const Sum sum = fold(Steps<imaging_noise_most_sizes>(), Sum{float3(0.0F), float2(0.0F)}, [&](const uint size, const Sum held) {
            const float2 variance = sizes.read(uint2(1U + size, 0U)).rg;
            const auto added = [&] { return Sum{held.level + metal::sqrt(variance).xyy * drawn(at, size), held.variance + variance}; };
            return metal::any(variance > 0.0F) ? added() : held;
        });
        const float strength = pass.amount * pass.amount * share * (2.0F - share);
        const float3 grain = opponent_to_rgb * (metal::sqrt(strength * opponent_variance) * sum.level);
        return unstabilized(stabilized(light, noise) + grain, noise) - 0.25F * noise.shot * strength * (sum.variance.x + 2.0F * sum.variance.y) / 3.0F;
    }

private:
    auto drawn(const float2 at, const uint size) const -> float3 {
        const float2 place = at / float(1U << size) - 0.5F;
        const float2 cell = metal::floor(place);
        const float2 beside = place - cell;
        const metal::float2x2 shares(1.0F - beside, beside);
        const float3 sum = fold(Steps<4U>(), float3(0.0F), [&](const uint corner, const float3 held) {
            const uint2 step(corner % 2U, corner / 2U);
            const float weight = shares[step.x].x * shares[step.y].y;
            return weight > 0.0F ? held + weight * normal_draws(int2(cell) + int2(step), branch(pass.seed, size)).xyz : held;
        });
        const float2 power = shares[0] * shares[0] + shares[1] * shares[1];
        return sum / metal::sqrt(power.x * power.y);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto known_texel(const metal::texture2d<float, metal::access::read> level, const int2 at) -> float4 {
    return texel(level, at, shading_texture_wrap_transparent_black, shading_texture_wrap_transparent_black);
}

inline auto straight(const float4 weighed) -> float3 { return weighed.rgb / metal::max(weighed.a, FLT_MIN); }

[[gnu::always_inline]] inline auto staged(const float3 light, const imaging_repair repair) -> float3 {
    const float3 amount = metal::abs(light);
    switch (repair.stage) {
    case imaging_repair_stage_light:
        return light;
    case imaging_repair_stage_photons:
        return metal::copysign(metal::sqrt(amount + repair.black) - metal::sqrt(repair.black), light);
    case imaging_repair_stage_density:
        return metal::copysign(metal::log2(1.0F + amount / repair.black), light);
    }
}

[[gnu::always_inline]] inline auto unstaged(const float3 level, const imaging_repair repair) -> float3 {
    const float3 amount = metal::abs(level);
    switch (repair.stage) {
    case imaging_repair_stage_light:
        return level;
    case imaging_repair_stage_photons:
        return metal::copysign(amount * (amount + 2.0F * metal::sqrt(repair.black)), level);
    case imaging_repair_stage_density:
        return metal::copysign(repair.black * (metal::exp2(amount) - 1.0F), level);
    }
}

inline auto grain_answer(const uint seen, const uint size) -> float {
    const int coarser = int(seen) - int(size);
    const float lattice = coarser < -2 ? 0.0F : coarser <= 1 ? grain_answers[coarser + 2] : grain_answers[3] * metal::powr(grain_fall, float(coarser - 1));
    return size == 0U ? metal::exp2(-2.0F * float(seen)) : size == 1U ? finest_drawn * lattice : lattice;
}

template <int Reach, typename Share>
inline auto gathered(const Share share) -> float4 {
    constexpr uint side = 2U * uint(Reach) + 1U;
    return fold(Steps<side * side>(), float4(0.0F), [&](const uint tap, const float4 held) { return held + share(int2(uint2(tap % side, tap / side)) - Reach); });
}

inline auto reduced_share(const int2 offset) -> float {
    const int2 away = metal::abs(offset);
    return metal::all(away <= 2) ? reduced_shares[away.x] * reduced_shares[away.y] : 0.0F;
}

struct Patch {
    static constexpr constant uint most = (2U * imaging_repair_most_radius + 1U) * (2U * imaging_repair_most_radius + 1U);

    int radius;

    explicit Patch(const uint wanted)
        : radius(int(metal::clamp(wanted, 1U, uint(imaging_repair_most_radius)))) {}

    auto side() const -> uint { return 2U * uint(radius) + 1U; }

    auto taps() const -> Steps<most> { return Steps<most>(side() * side()); }

    auto spot(const uint tap) const -> int2 { return int2(uint2(tap % side(), tap / side())) - radius; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SPREAD]

[[kernel]] void imaging_repair_differences(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> holes [[texture(2)]],
    const metal::array<metal::texture2d<float>, imaging_repair_most_donors> pictures [[texture(3)]],
    const metal::array<metal::texture2d<float>, imaging_repair_most_donors> motions [[texture(5)]],
    constant imaging_repair& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_repair repair = parameters;
    const float4 color = source.read(position);
    const float kept = present(color) ? metal::max(color.a, 0.0F) * (1.0F - metal::saturate(holes.read(position).a)) : 0.0F;
    const float3 level = staged(unpremultiply(color).rgb, repair);
    const auto compared = [&] {
        const Donated donor = Donors{repair, holes, pictures, motions}(position);
        const float weight = kept * donor.trust;
        return weight > 0.0F ? float4(weight * (level - staged(unpremultiply(donor.color).rgb, repair)), weight) : float4(0.0F);
    };
    output.write(kept > 0.0F ? (repair.donors > 0U ? compared() : float4(kept * level, kept)) : float4(0.0F), position);
}

[[kernel]] void imaging_spread_reduced(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(gathered<2>([&](const int2 offset) { return reduced_share(offset) * known_texel(finer, 2 * int2(position) + offset); }) / reduced_whole, position);
}

[[kernel]] void imaging_spread_joined(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const auto raised = [&](const int2 offset) {
        const int2 place = at / 2 + offset;
        const float share = reduced_share(at - 2 * place);
        return share > 0.0F ? share * known_texel(coarse, place) : float4(0.0F);
    };
    const auto kept = [&](const int2 offset) { return kept_shares[metal::abs(offset.x)] * kept_shares[metal::abs(offset.y)] * known_texel(fine, at + offset); };
    output.write(raised_share * gathered<1>(raised) + gathered<1>(kept), position);
}

// --- [PATCHES]

[[kernel]] void imaging_patch_places(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> known [[texture(1)]],
    metal::texture2d<float, metal::access::read> filled [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    metal::texture2d<float> allowed [[texture(4)]],
    constant imaging_patch_pass& parameters [[buffer(0)]]) {
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge);
    constexpr uint seeds = 24U;
    constexpr uint nearby = 4U;
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const int2 extent = int2(texture_extent(known));
    const imaging_patch_pass pass = parameters;
    const imaging_patch_search search = pass.search;
    const Patch patch(search.radius);
    const float scale = metal::exp2(-float(pass.level));
    const float2 along = float2(search.along);
    const float2 across(-along.y, along.x);
    const bool starts = pass.step == 0U;
    const auto touches_hole = [&] {
        return fold(patch.taps(), false, [&](const uint tap, const bool) { return clamped(known, at, patch.spot(tap)).a < whole; }, [](const bool held) { return !held; });
    };
    const float4 own = starts ? float4(0.0F) : prior.read(position);
    const bool active = starts ? touches_hole() : own.z > 0.0F;
    const auto mismatch = [&](const float2 offset) {
        const int2 donor = at + int2(metal::rint(offset));
        const bool near = metal::abs(metal::dot(across, offset)) <= metal::fma(search.aside, scale, 0.5F) && metal::abs(metal::dot(along, offset)) <= metal::fma(search.reach, scale, 0.5F);
        const bool fits = near && metal::all(donor >= patch.radius && donor < extent - patch.radius)
                          && (metal::is_null_texture(allowed) || allowed.sample(nearest, (float2(donor) + 0.5F) / float2(extent)).r > 0.5F);
        const auto compared = [&] {
            return fold(
                patch.taps(),
                float2(0.0F),
                [&](const uint tap, const float2 held) {
                    const int2 spot = patch.spot(tap);
                    const float4 there = known.read(uint2(donor + spot));
                    const float weight = metal::mix(search.faith, 1.0F, metal::saturate(clamped(known, at, spot).a));
                    const float3 apart = straight(clamped(filled, at, spot)) - straight(there);
                    return there.a < whole ? float2(INFINITY, 1.0F) : held + weight * float2(metal::length_squared(apart), 1.0F);
                },
                [](const float2 held) { return held.x < INFINITY; });
        };
        const float2 sum = fits ? compared() : float2(INFINITY, 1.0F);
        return sum.x < INFINITY ? sum.x / metal::max(sum.y, FLT_MIN) : INFINITY;
    };
    const auto better = [&](const Place held, const float2 offset) {
        const float missed = mismatch(offset);
        return missed < held.missed ? Place{metal::rint(offset), missed} : held;
    };
    const auto drawn = [&](const uint index, const float share) {
        const float2 draw = 2.0F * unit_draws(at + int2(pass.origin.x, pass.origin.y), branch(search.seed + pass.draw, index)).xy - 1.0F;
        return scale * share * (draw.x * search.reach * along + draw.y * metal::min(search.aside, search.reach) * across);
    };
    const auto started = [&] {
        const auto seeded = [&] { return fold(Steps<seeds>(), Place{float2(0.0F), INFINITY}, [&](const uint index, const Place held) { return better(held, drawn(index, 1.0F)); }); };
        const auto raised = [&] {
            const float4 coarser = clamped(prior, at / 2);
            return Place{2.0F * coarser.xy, coarser.z > 0.0F && coarser.w < INFINITY ? 0.0F : INFINITY};
        };
        return metal::is_null_texture(prior) ? seeded() : raised();
    };
    const auto searched = [&] {
        const Place kept{own.xy, mismatch(own.xy)};
        const Place spread = fold(Steps<8U>(), kept, [&](const uint tap, const Place held) {
            const int cell = int(tap + tap / 4U);
            const int2 beside = at + int(pass.step) * int2(cell % 3 - 1, cell / 3 - 1);
            const float4 other = metal::all(beside >= 0 && beside < extent) ? prior.read(uint2(beside)) : float4(0.0F);
            return other.z > 0.0F && other.w < INFINITY ? better(held, other.xy) : held;
        });
        return fold(Steps<nearby>(), spread, [&](const uint index, const Place held) { return better(held, held.offset + drawn(index, metal::exp2(-float(2U * index + 1U)))); });
    };
    const Place found = active ? (starts ? started() : searched()) : Place{float2(0.0F), INFINITY};
    output.write(float4(found.offset, float(active), found.missed), position);
}

[[kernel]] void imaging_patches_joined(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> known [[texture(1)]],
    metal::texture2d<float, metal::access::read> filled [[texture(2)]],
    metal::texture2d<float, metal::access::read> places [[texture(3)]],
    constant imaging_patch_pass& parameters [[buffer(0)]]) {
    constexpr float level_with = 1e-4F;
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const int2 extent = int2(texture_extent(known));
    const Patch patch(parameters.search.radius);
    const float spread = parameters.search.spread;
    const float4 own = known.read(position);
    const auto proposed = [&](const uint tap, const auto use, const auto none) {
        const float4 place = clamped(places, at, patch.spot(tap));
        const int2 donor = at + int2(place.xy);
        const bool stands = place.z > 0.0F && place.w < INFINITY && metal::all(donor >= 0 && donor < extent);
        const float4 seen = stands ? known.read(uint2(donor)) : float4(0.0F);
        return seen.a >= whole ? use(place.w, straight(seen)) : none;
    };
    const auto joined = [&] {
        const float least =
            fold(patch.taps(), INFINITY, [&](const uint tap, const float held) { return proposed(tap, [&](const float missed, const float3) { return metal::min(held, missed); }, held); });
        const float4 sum = fold(patch.taps(), float4(0.0F), [&](const uint tap, const float4 held) {
            const auto weighed = [&](const float missed, const float3 level) { return held + metal::exp((least - missed) / metal::fma(spread, least, level_with)) * float4(level, 1.0F); };
            return proposed(tap, weighed, held);
        });
        const float3 level = sum.a > 0.0F ? sum.rgb / sum.a : straight(filled.read(position));
        return own.rgb + (1.0F - own.a) * level;
    };
    output.write(float4(own.a >= whole ? straight(own) : joined(), 1.0F), position);
}

// --- [GRAIN]

[[kernel]] void imaging_grain_sizes(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> measured [[texture(1)]]) {
    constexpr uint rounds = 4U;
    float2 found[imaging_noise_most_sizes]{};
    const Steps<imaging_noise_most_sizes> sizes(measured.get_width() - 1U);
    each(Steps<rounds * imaging_noise_most_sizes>(rounds * sizes.count), [&](const uint step) {
        const uint seen = step % sizes.count;
        const float2 others = fold(sizes, float2(0.0F), [&](const uint size, const float2 held) { return size == seen ? held : held + grain_answer(seen, size) * found[size]; });
        found[seen] = metal::max((measured.read(uint2(1U + seen, 0U)).rg - others) / grain_answer(seen, seen), 0.0F);
    });
    output.write(measured.read(uint2(0U)), uint2(0U));
    each(Steps<imaging_noise_most_sizes>(), [&](const uint size) { output.write(float4(found[size], 0.0F, 1.0F), uint2(1U + size, 0U)); });
}

// --- [PICTURE]

[[kernel]] void imaging_repaired(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> evidence [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> holes [[texture(3)]],
    const metal::array<metal::texture2d<float>, imaging_repair_most_donors> pictures [[texture(4)]],
    const metal::array<metal::texture2d<float>, imaging_repair_most_donors> motions [[texture(6)]],
    metal::texture2d<float, metal::access::read> spread [[texture(8)]],
    metal::texture2d<float, metal::access::read> before [[texture(9)]],
    metal::texture2d<float, metal::access::read> grain [[texture(10)]],
    constant imaging_repair& parameters [[buffer(0)]],
    constant imaging_repair_grain_pass& pass [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_repair repair = parameters;
    const float4 color = source.read(position);
    const float share = metal::saturate(holes.read(position).a);

    struct Filling {
        float4 color;
        float4 evidence;
    };

    const float4 own = metal::is_null_texture(before) ? float4(1.0F - share, 0.0F, 0.0F, 0.0F) : float4(before.read(position).rgb, 0.0F);
    const auto repaired = [&] {
        const Donated donor = Donors{repair, holes, pictures, motions}(position);
        const float4 around = spread.read(position);
        const float3 carried = around.a > 0.0F ? straight(around) : float3(0.0F);
        const bool given = donor.trust > 0.0F;
        const auto filled = [&] {
            const float3 level = given ? staged(unpremultiply(donor.color).rgb, repair) + carried : carried;
            const float4 seen = present(color) ? color : float4(0.0F, 0.0F, 0.0F, 1.0F);
            const float4 joined = metal::mix(seen, float4(unstaged(level, repair) * seen.a, seen.a), share);
            const auto grained = [&] { return map_unpremultiplied(joined, [&](const float3 light) { return Grain{grain, pass}.laid(light, position, share); }); };
            return given || metal::is_null_texture(grain) ? joined : grained();
        };
        const float2 kinds(float(donor.evidence == imaging_repair_evidence_recorded), float(donor.evidence == imaging_repair_evidence_copied));
        return Filling{given || (repair.donors == 0U && around.a > 0.0F) ? filled() : color, own + share * (given ? float4(0.0F, kinds, 0.0F) : float4(0.0F, 0.0F, 0.0F, 1.0F))};
    };
    const Filling result = share > 0.0F ? repaired() : Filling{color, own};
    output.write(result.color, position);
    write_bound(evidence, result.evidence, position);
}
