#pragma once

#include "anatomy.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_grain_pattern_sets = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_grain_pattern {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the pits the creases run between, along the lie of the skin and across it, at the spine") USUAL(0.0005F, 0.01F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of pits over the one before, in pits");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a pit from its place, over the distance to the next") USUAL(0.3F, 0.8F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the creases against the lie of the skin");
    float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of a crease between two pits, over the distance between them") USUAL(0.0F, 0.3F);
    packed_float3 share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the creases that opened along the lie, across it and between the two, more leaving smaller cells");
    float run PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Pits a crease along the lie passes before it can end") USUAL(1.0F, 12.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width of a crease at half its depth, over the distance between pits") USUAL(0.1F, 0.6F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a crease over half that width") USUAL(0.05F, 0.8F);
    float fullness PARAMETER(parameter_unit_one, 0.5F, 8.0F, "Section of a cell, a dome with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 2.5F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of depth between pits") USUAL(0.1F, 0.7F);
    float pitting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth a crease gains at a pit, over its own") USUAL(0.0F, 1.5F);
    uint32_t sets PARAMETER(parameter_unit_one, 0, material_grain_pattern_sets, "Nets within each other, each finer one lost inside the creases of the last, 0 for smooth skin");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Distance between pits of each net over the one before") USUAL(0.25F, 0.6F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Steepness of each net over the one before") USUAL(0.3F, 1.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a patch of tight or loose skin, 0 for skin alike all over") USUAL(0.01F, 0.2F);
    float patching PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of depth between those patches, finer nets fading first where the skin lies tight") USUAL(0.0F, 0.8F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far milling or bending opened the skin along these creases");
    material_regions regions MEANING("Depth of the creases on the belly and the neck");
    uint32_t seed MEANING("Draw of the pits");
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return sets > 0U && metal::min3(steepness, width, metal::min(pitch.x, pitch.y)) > 0.0F; }
#endif
} material_grain_pattern;

typedef struct material_creases {
    material_fracture_network lines MEANING("Order the creases formed in, each ending on an older one, their opening being the width of a crease");
    float steepness PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Depth of a crease over half its width, none at 0 and a ridge below it") USUAL(0.1F, 1.5F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 3.0F);
    float ending PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Slope at which a crease runs out toward an older one that stayed shut") USUAL(0.02F, 0.5F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return steepness != 0.0F && fullness > 0.0F; }
#endif
} material_creases;

#ifdef __METAL_VERSION__

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge = -FLT_MAX;
    Dual<2> openness = 0.0F;
    float seen = 1.0F;
    uint element = 0U;
};

struct Crease_boundary {
    Dual<2> edge = -FLT_MAX;
    metal::array<Differential, 3> normal{};

    static auto facing(const Dual<2>& level, const Dual_vector<3, 2>& direction) -> Crease_boundary { return {level, {{direction[0], direction[1], direction[2]}}}; }

    auto joined(const Fracture& found, const Dual<2>& next, const float radius) const -> struct Crease_junction;
};

struct Crease_junction {
    Crease_boundary boundary;
    Dual<2> portion;
};

struct Groove_section {
    float cover;
    float power;

    static auto of(const float fullness) -> Groove_section {
        constexpr float sharpest = 0.6F;
        const float exponent = metal::max(fullness, sharpest);
        const float inverse = 1.0F / exponent;
        const float scale = metal::powr(M_LN2_F, inverse);
        return {2.0F * metal::exp(log_gamma(1.0F + inverse)) / scale, 2.0F * exponent * metal::exp2(inverse - 2.0F) * metal::exp(log_gamma(2.0F - inverse)) * scale};
    }
};

struct Grain_net {
    static constexpr constant uint side = 4U;
    static constexpr constant uint kinds = 3U;
    static constexpr constant uint creases = side * side * kinds;

    struct Row {
        float index;
        float shift;
        float first;
    };

    struct Pit {
        float2 away;
        float depth;
        uint4 words;
    };

    struct Crease {
        float2 from;
        float2 span;
        float2 depth;
    };

    metal::array<Row, side> rows;
    metal::array<Pit, side * side> pits;
    float3 share;
    float run;
    uint lines;

    static auto around(const material_grain_pattern& grain, const float2 at, const float2 pitch, const float width, const uint seed) -> Grain_net {
        constexpr float deviation = 2.4494897F;
        const auto axes = rotation(grain.turn);
        const float top = metal::floor(at.x - 0.5F) - 1.0F;
        const auto rows = collected<side>([&](const uint index) {
            const float row = top + float(index);
            const float shift = metal::fract(grain.stagger * row);
            return Row{row, shift, metal::floor(at.y - shift - 0.5F) - 1.0F};
        });
        const auto pits = collected<side * side>([&](const uint index) {
            const Row row = rows[index / side];
            const float column = row.first + float(index % side);
            const uint4 words = hashed(int2(int(row.index), int(column)), seed);
            const float4 draw = unit_draws(words);
            const float2 center = float2(row.index, column + row.shift) + 0.5F + grain.irregularity * (draw.xy - 0.5F);
            const float2 away = axes * ((center - at) * pitch);
            return Pit{float2(away.x, away.y * width), metal::exp(grain.spread * deviation * (draw.z + draw.w - 1.0F)), words};
        });
        return {rows, pits, float3(grain.share), metal::max(grain.run, 1.0F), branch(seed, 1U)};
    }

    auto crease(const uint index) const -> Crease {
        const uint from = index / kinds;
        const uint kind = index % kinds;
        const uint row = from / side;
        const uint below = metal::min(row + 1U, side - 1U);
        const float line = rows[row].first + float(from % side);
        const float turned = line + metal::floor(rows[row].shift - rows[below].shift) + float(kind == 2U) - rows[below].first;
        const int next = kind == 1U ? int(from % side) + 1 : int(turned);
        const uint to = (kind == 1U ? row : below) * side + uint(metal::clamp(next, 0, int(side) - 1));
        const bool met = next >= 0 && next < int(side) && (kind == 1U || row + 1U < side);
        const auto lasting = [&] {
            const float stretch = metal::floor(rows[row].index / run + metal::fract(line * M_SQRT2_F));
            return hashed(int2(int(stretch), int(line)), lines).x;
        };
        const float draw = unit_draws(uint2(kind == 0U ? lasting() : mixed_word(pits[from].words[int(kind)]))).x;
        return {pits[from].away, pits[to].away - pits[from].away, float2(pits[from].depth, pits[to].depth) * float(met && draw < share[int(kind)])};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SECTION]

static inline auto crease_profile(const Dual<2> distance, const Dual<2> reach, const float fullness, const Dual<2> pixel, const float decay = 1.0F) -> Dual<2> {
    constexpr float faded = 32.0F;
    const auto fallen = [&] {
        const Dual<2> span = length(distance, 0.5F * pixel);
        const auto profile = [&] {
            const Dual<2> power = fullness * (log(span) - log(reach));
            return exp(-decay * exp(min(power, metal::log(faded / decay))));
        };
        return span.value > 0.0F ? profile() : Dual<2>(1.0F);
    };
    return metal::min(reach.value, fullness) > 0.0F ? fallen() : Dual<2>();
}

// --- [NETWORK]

inline auto Crease_boundary::joined(const Fracture& found, const Dual<2>& next, const float radius) const -> Crease_junction {
    const auto second = found.direction();
    const Crease_junction straight = next.value > edge.value ? Crease_junction{facing(next, second), 1.0F} : Crease_junction{*this, 0.0F};
    const auto corner = [&] {
        const Dual_vector<3, 2> first{{{normal[0].field(), normal[1].field(), normal[2].field()}}};
        const Dual<2> cosine = dot(first, second);
        const Dual<2> square = (1.0F - cosine) * (1.0F + cosine);
        const Dual<2> x = radius + edge;
        const Dual<2> y = radius + next;
        const Dual<2> along = y - cosine * x;
        const Dual<2> across = x - cosine * y;
        const auto arc = [&] {
            const Dual<2> near = max(x, y);
            const Dual<2> side = min(along, across) / sqrt(square);
            const Dual<2> lift = side * (side / (length(near, side) + near));
            const auto radial = first * across + second * along;
            const auto boundary = facing(straight.boundary.edge + lift, radial * safe_div(1.0F, length(radial)));
            return Crease_junction{boundary, smoothstep(0.0F, 1.0F, along / (along + across))};
        };
        return square.value > FLT_EPSILON && metal::min(along.value, across.value) > 0.0F ? arc() : straight;
    };
    return radius > 0.0F && edge.value + next.value > -2.0F * radius ? corner() : straight;
}

static inline auto crease_frame(const material_fracture_network& lines, const Surface_location at, const Dual<2> coarseness, const float footprint) -> Fracture_frame {
    const Fracture_frame frame = framed(material_fractures{.network = lines}, at, 0.0F, footprint);
    return with<&Fracture_frame::least>(frame, frame.least * coarseness);
}

static inline auto crease_reach(const material_fracture_network& lines, const Fracture_frame& frame, const Fracture& found) -> Dual<2> {
    const Dual<2> width = found.opening * frame.opening_factor(lines, found.name) * mix(1.0F, squared(found.direction()[0]), lines.bias);
    return max(min(0.5F * width, found.limit), 0.0F);
}

static inline auto sample_creases(const material_creases& set, const Surface_location at, const Dual<2> coarseness = 1.0F) -> Crease_relief {
    struct Profile {
        Dual<2> reach;
        Dual<2> peak;
        Dual<2> opening;
    };

    struct Trace {
        Dual<2> depth;
        Dual<2> most = INFINITY;
        Dual<2> openness;
        Crease_boundary boundary;
        Profile nearest;
    };

    const auto& lines = set.lines;
    const Dual<2> pixel = max(at.footprint(metal::float3x3(0.0F)), FLT_MIN);
    const Fracture_frame frame = crease_frame(lines, at, coarseness, 0.5F * lines.finest);
    const auto met = [&](const Fracture_approach near, const Fracture& found, const Trace& held, const float radius) {
        const Dual<2> open = near.open;
        const Dual<2> reach = crease_reach(lines, frame, found);
        const Dual<2> distance = frame.measured(found);
        const Dual<2> peak = min(open * metal::abs(set.steepness) * reach, held.most);
        const Profile current{reach, peak, open};
        const auto joint = open.value > 0.5F ? held.boundary.joined(found, -distance, radius) : Crease_junction{held.boundary, 0.0F};
        const Dual<2> limit = min(held.most, peak + distance * set.ending);
        const auto pressed = [&](const Profile& profile, const Dual<2>& away, const Trace& previous) {
            const Dual<2> depth = profile.peak * crease_profile(away, profile.reach, set.fullness, pixel);
            const Dual<2> breadth = length(profile.reach, 0.5F * pixel);
            const Dual<2> exposed = profile.opening * safe_div(profile.reach, breadth) * crease_profile(away, breadth, set.fullness, 0.0F);
            return Trace{max(previous.depth, depth), limit, max(previous.openness, exposed), joint.boundary, joint.portion.value > 0.0F ? profile : held.nearest};
        };
        const Trace straight = pressed(current, distance, held);
        const auto rounded = [&] {
            const Profile corner{mix(held.nearest.reach, reach, joint.portion), mix(held.nearest.peak, peak, joint.portion), mix(held.nearest.opening, open, joint.portion)};
            return pressed(corner, max(-joint.boundary.edge, 0.0F), straight);
        };
        return joint.portion.value > 0.0F && joint.portion.value < 1.0F ? rounded() : straight;
    };
    const auto grown = network(lines, frame, Trace{}, [&](const Fracture_approach near, const auto resolved, const Trace& held) { return met(near, resolved(), held, lines.rounding * near.span); });
    const auto crossed = [&](const Fracture_approach near, const auto resolved, const Trace& held) { return met(near, resolved(), held, 0.0F); };
    const Trace whole = fold(Steps<material_fracture_sheets>(lines.sheets), grown.state, [&](const uint generation, const Trace& held) {
        return sheets(lines, frame, generation, with<&Trace::most>(held, INFINITY), crossed);
    });
    const float youngest = lines.divides() ? lines.aperture * metal::powr(lines.finest / metal::sqrt(lines.across * lines.along), lines.scaling) : 0.0F;
    const float lost =
        frame.gathered.value * lines.share * set.steepness * set.steepness * metal::min(safe_div(youngest, lines.finest), 1.0F) * (1.0F - frequency_clamp(safe_div(pixel.value, youngest, 1.0F)));
    return {
        whole.depth * metal::copysign(1.0F, set.steepness) + at.hidden(lost), whole.boundary.edge, whole.openness, frequency_clamp(safe_div(pixel.value, lines.finest, 1.0F)), grown.piece.identity
    };
}

// --- [GRAIN]

static inline auto sample_grain_pattern(const material_grain_pattern& grain, const Skin_place& skin, const Surface_location at) -> Crease_relief {
    constexpr uint kept = 4U;

    struct Trace {
        Dual<2> power = 0.0F;
        Dual<2> clear = 1.0F;
        Dual<2> edge = -FLT_MAX;
    };

    const Dual<2> along = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> counted = skin.counted + (plane_axis(at, float2(0.0F, 1.0F)) - skin.across) / skin.width;
    const Dual<2> pixel = max(at.footprint(metal::float3x3(0.0F)), FLT_MIN);
    const auto axes = rotation(grain.turn);
    const Dual<2> patched = grain.patch * grain.patching > 0.0F
                                ? wander<3U>(skin.at.point, grain.patch, brownian, 1.0F, pixel.value, branch(grain.seed, material_grain_pattern_sets)).uneven(0, skin.at).standard * grain.patching
                                : Dual<2>();
    const Dual<2> loosened = patched.without_unresolved_variance() + M_LN2_F * (grain.regions.belly * skin.belly + grain.regions.neck * skin.neck);
    return fold(Steps<material_grain_pattern_sets>(grain.sets), Crease_relief{}, [&](const uint order, const Crease_relief held) {
        const float scale = metal::powr(grain.ratio, float(order));
        const float2 pitch = scale * float2(grain.pitch);
        const float narrow = metal::min(pitch.x, pitch.y);
        const float reach = 0.5F * grain.width * narrow;
        const float peak = grain.steepness * metal::powr(grain.persistence, float(order)) * reach;
        const uint seed = branch(grain.seed, order);
        const Dual<2> gain = exp(loosened * (1.0F + float(order)));
        const Dual<2> seen = frequency_clamp(pixel / narrow);
        const auto drawn_between = [&] {
            const auto bowed = [&](const Dual<2>& place, const uint axis) {
                return grain.bend > 0.0F ? place + undulation(skin.at, float3(2.0F * narrow), branch(seed, 2U + axis)) * (grain.bend * narrow) : place;
            };
            const Dual_vector<2, 2> place{{{bowed(along, 0U), bowed(counted, 1U)}}};
            const Grain_net net = Grain_net::around(grain, (place.value() * axes) / pitch, pitch, skin.width.value, seed);
            const Ranking<kept> nearest = fold(Steps<Grain_net::creases>(), Ranking<kept>{}, [&](const uint index, const Ranking<kept> before) {
                const auto crease = net.crease(index);
                const float t = metal::saturate(-safe_div(metal::dot(crease.from, crease.span), metal::length_squared(crease.span)));
                const float depth = metal::mix(crease.depth.x, crease.depth.y, t);
                const auto ranked = [&] { return before.met(M_LN2_F * metal::powr(metal::length(crease.from + t * crease.span) / reach, grain.fullness) - metal::log(depth), index); };
                return depth > 0.0F ? ranked() : before;
            });
            return fold(Steps<kept>(), Trace{}, [&](const uint rank, const Trace before) {
                const auto pressed = [&] {
                    const auto crease = net.crease(nearest.visit(rank));
                    const float length_between = metal::length(crease.span);
                    const Dual_vector<2, 2> from{{{place[0].mapped(crease.from.x, -1.0F), place[1].mapped(crease.from.y / skin.width.value, -1.0F) * skin.width}}};
                    const Dual<2> t = saturate(dot(from, crease.span) * (-1.0F / (length_between * length_between)));
                    const Dual<2> distance = length(from[0] + t * crease.span.x, from[1] + t * crease.span.y);
                    const Dual<2> profile = crease_profile(distance, reach, grain.fullness, pixel, M_LN2_F);
                    const Dual<2> end = min(t, 1.0F - t) * (0.5F * length_between / reach);
                    const Dual<2> depth = profile * mix(crease.depth.x, crease.depth.y, t) * (1.0F + grain.pitting * exp(-squared(end)));
                    return Trace{before.power + squared(squared(depth)), before.clear * (1.0F - min(profile * min(depth, 1.0F), 1.0F)), max(before.edge, -distance)};
                };
                return metal::isfinite(nearest.order(rank)) ? pressed() : before;
            });
        };
        const auto averaged = [&] {
            const float2 cell(pitch.x, pitch.y * skin.width.value);
            const Groove_section section = Groove_section::of(grain.fullness);
            const float crowd = metal::dot(float3(grain.share), float3(cell, metal::length(cell))) / (cell.x * cell.y);
            return float2(metal::min(crowd * reach * section.cover, 1.0F), crowd * peak * peak * section.power / reach);
        };
        const Trace found = seen.value > 0.0F ? drawn_between() : Trace{};
        const float2 mean = seen.value < 1.0F ? averaged() : float2(0.0F);
        const Dual<2> depth = mix(Dual<2>(mean.x), sqrt(sqrt(found.power)), seen) * gain * peak;
        const Dual<2> exposed = mix(Dual<2>(mean.x), 1.0F - found.clear, seen) * min(gain, 1.0F);
        const Dual<2> left = 1.0F - held.openness;
        return Crease_relief{
            held.depth + depth * left + skin.at.hidden(mean.y * gain.value * gain.value, seen.value),
            max(held.edge, found.edge),
            1.0F - left * (1.0F - exposed),
            metal::min(held.seen, seen.value),
            held.element
        };
    });
}

#endif
