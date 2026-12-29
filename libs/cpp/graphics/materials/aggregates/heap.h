#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/tooling/impressions.h"
#include "graphics/shading/primitives.h"
#include "marks.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/fibers/blades.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_heap_blades = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_piece {
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the longest piece") USUAL(0.005F, 0.5F);
    float width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Greatest width over the length, 0 where the outline below takes the place of the four values here") USUAL(0.02F, 0.9F);
    float widest PARAMETER(parameter_unit_one, 0.05F, 0.95F, "Place of that width over the length") USUAL(0.2F, 0.6F);
    float slimness PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Blunt ends near 0, round ones below 1, drawn-out ones above") USUAL(0.05F, 1.5F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest sideways bend over the length") USUAL(0.0F, 0.4F);
    material_silhouette outline MEANING("Outline drawn as bars, as needles in one sheath");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Thickness of the longest piece at its middle") USUAL(0.0005F, 0.3F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Section across it, 1 for a ridge, 2 for a round one and higher for a flat face with square edges") USUAL(2.0F, 16.0F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Largest lean of a stiff piece out of the level") USUAL(0.0F, 0.6F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a broken outline over half the width") USUAL(0.0F, 0.2F);
#ifdef __METAL_VERSION__
    auto reach(const float beyond) const -> struct Heap_reach;

    auto section(const struct Heaped& piece, const Dual<2> along, const Dual<2> across) const -> struct Heaped_section;

    auto broken(const struct Heaped piece, const Surface_location& own) const -> Dual<2>;
#endif
} material_piece;

typedef struct SUBJECT(pattern) material_heap {
    float share PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area the pieces would take side by side over that of the ground, those that overlap leaving some of it bare") USUAL(0.05F, 6.0F);
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Length of the shortest over that of the longest") USUAL(0.3F, 0.8F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Depth of the heap they lie in, those that came last on top") USUAL(0.001F, 0.06F);
    float standoff PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance their stalks hold them off what is beneath, as ivy stands off its wall") USUAL(0.0F, 0.5F);
    float draping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief beneath that a piece bends to follow");
    uint32_t blades PARAMETER(parameter_unit_one, 1, material_heap_blades, "Pieces that spring from one foot, 1 for loose ones");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the pieces point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a piece from it");
    material_guide stature PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length a piece keeps, read at its middle, all of it where it follows no field");
    material_guide clearance PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of that stand-off it keeps, read at its middle, as it grows with the years of a stem, all of it where it follows no field");
    material_guide lay PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn from that direction, read at the middle of a piece, as where feet, a mower or wind laid it");
    material_clustering clustering MEANING("Crowded places where wind, a kerb or the crown of a tree gathered them");
    uint32_t seed SEED("Draw of the pieces");
#ifdef __METAL_VERSION__
    MEANING("Area pieces too small to tell apart would take side by side were they strewn evenly, to leave as much bare as crowded ones do") auto unseen(
        const Surface_location& at, const struct Heap_reach reach, float retained = 1.0F) const -> float;

    auto typical(const Surface_location& at, const struct Heap_reach reach, const uint kind) const -> struct Heaped;

    template <typename Section>
    auto laid(const struct Heap heap, const Surface_location at, const struct Heap_reach reach, const uint kind, const Section section) const -> struct Heap;

private:
    auto model(const struct Heap_reach reach) const -> Boolean_model;
    auto area(const Surface_location& at) const -> float;
#endif
} material_heap;

#ifdef __METAL_VERSION__

struct Heap_reach {
    float length;
    float width;
    float area;
    float stray;
    float beyond;

    struct Grain {
        float count;
        Dual<2> stray;
    };

    MEANING("Scatter at the breadth of a piece, counting only the length of a blade that crosses one pixel") auto grain(
        const Surface_location& at, const material_heap& heap, const float resolved) const -> Grain {
        const float scale = metal::sqrt(Boolean_model{.least = heap.least}.moments().x);
        const float breadth = scale * safe_div(area, metal::max(length, metal::sqrt(area)));
        const float within = metal::min(area * scale * scale, breadth * metal::max(breadth, at.footprint()));
        const float count = grain_population(at, metal::sqrt(within));
        const Dual<2> scatter = grain_deviation(at, breadth, resolved, 0.0F, branch(heap.seed, 2U));
        return {count, scatter * metal::sqrt(grain_population(at, breadth) / count)};
    }

    auto seen(const Surface_location at) const -> float { return width > 0.0F ? frequency_clamp(at.footprint() / width) : 0.0F; }
};

struct Heaped_section {
    Dual<2> edge MEANING("Meters outside its outline");
    Dual<2> rise MEANING("Meters its face stands over its foot");
    bool lies = true;
    bool whole MEANING("Hides what is beneath all over its outline and is too thin to be lifted by it") = true;
    float2 drawn MEANING("Meters its face lies aside of the place it is drawn at, as on the flank of a curled margin") = 0.0F;
    Dual<2> support MEANING("Broad rise carried into a layer draped over this one") = {};
};

struct Heaped {
    float2 point;
    float2 heading;
    float size;
    float foot;
    float standoff;
    float order;
    uint name;
    uint kind;
    bool closed;

    auto drawn(const uint stream) const -> float4 { return unit_draws(name, stream); }

    auto along(const Surface_location at) const -> Dual<2> { return with<&Dual<2>::value>(at.along(float3(heading, 0.0F)), point.x); }

    auto across(const Surface_location at) const -> Dual<2> { return with<&Dual<2>::value>(at.along(float3(-heading.y, heading.x, 0.0F)), point.y); }

    auto over(const Surface_state& beneath,
        const Surface_state& top,
        const material_heap heap,
        const Heaped_section lying,
        const Dual<2> area,
        const float limpness = 0.0F,
        const float body = 0.0F,
        const Dual<2> ground = 0.0F) const -> Surface_state;
};

struct Heap {
    static constexpr constant uint layers = 4U;
    static constexpr constant uint visits = 1536U;

    metal::array<Heaped, layers> pieces = {};
    float edge = INFINITY;
    Dual<2> piled MEANING("Height of all pieces resting on one another, including those too far down to show") = {};

    auto holds(const uint place) const -> bool { return pieces[place].size > 0.0F; }

    template <typename T, typename Earlier>
    [[gnu::always_inline]] static auto laid(const metal::array<T, layers> before, const T next, const Earlier earlier) -> metal::array<T, layers> {
        return collected<layers>([&](const uint rank) {
            const auto shifted = [&] { return rank == 0U || earlier(before[rank - 1U]) ? next : before[rank - 1U]; };
            return earlier(before[rank]) ? before[rank] : shifted();
        });
    }

    [[gnu::always_inline]] auto laid(const Heaped next) const -> Heap {
        return {laid(pieces, next, [&](const Heaped piece) { return piece.size > 0.0F && piece.order >= next.order; }), edge, piled};
    }

    [[gnu::always_inline]] auto joined(const Heap other) const -> Heap {
        const Heap whole = fold(Steps<layers>(), *this, [&](const uint place, const Heap& held) __attribute__((always_inline)) { return other.holds(place) ? held.laid(other.pieces[place]) : held; });
        return {whole.pieces, metal::min(edge, other.edge), piled + other.piled};
    }

    auto shown() const -> uint {
        return fold(Steps<layers>(), 0U, [](const uint place, const uint) { return place + 1U; }, [&](const uint count) { return holds(count) && (count == 0U || !pieces[count - 1U].closed); });
    }

    auto sealed(const uint count) const -> bool { return count > 0U && pieces[count - 1U].closed; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto guided(const material_guide guide, const float3 middle, const float breadth, const float otherwise) -> float {
    return guide.stated() ? guide.mean(middle, metal::float2x2(breadth)) : otherwise;
}

// --- [PIECE]

inline auto material_piece::reach(const float beyond) const -> Heap_reach {
    constexpr float farthest = farthest_deviation;
    const bool barred = width <= 0.0F;
    const auto measured = [&] {
        const Outline_measure whole = outline.measured(length);
        return Heap_reach{length, 2.0F * whole.reach, whole.area, 0.0F, beyond};
    };
    const float breadth = width * length;
    return barred ? measured() : Heap_reach{length, breadth + 2.0F * bow * length, Blade_profile{widest, slimness}.mean_width() * breadth * length, 0.5F * farthest * raggedness * breadth, beyond};
}

[[gnu::always_inline]] inline auto material_piece::section(const Heaped& piece, const Dual<2> along, const Dual<2> across) const -> Heaped_section {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Heaped_section {
        constexpr float steepest = 0.995F;
        const float extent = piece.size * length;
        const float4 draw = piece.drawn(1U);
        const auto barred = [&]() __attribute__((always_inline)) { return outline(Dual_vector<2, 2>{{{across, along - 0.5F * extent}}}, extent); };
        const auto bladed = [&]() __attribute__((always_inline)) {
            const float half_width = 0.5F * width * extent;
            const Blade_shape blade = Blade_profile{widest, slimness}(along, across, extent, bow * extent * (2.0F * draw.x - 1.0F));
            return Outline_sample{blade.margin(half_width), blade.fullness, blade.fullness * half_width};
        };
        const Outline_sample found = width > 0.0F ? bladed() : barred();
        const Dual<2> beside = min(max(1.0F + safe_div(found.edge, found.radius), 0.0F), steepest);
        const Dual<2> crown = powr(max(1.0F - powr(beside, fullness), 0.0F), 1.0F / fullness) * found.load * (thickness * piece.size);
        const float2 lean = metal::tan(tilt * (2.0F * draw.yz - 1.0F));
        return {.edge = found.edge, .rise = crown + (along - 0.5F * extent) * lean.x + across * lean.y, .whole = false};
    });
}

inline auto material_piece::broken(const Heaped piece, const Surface_location& own) const -> Dual<2> {
    const float breadth = width * length * piece.size;
    return raggedness > 0.0F ? rough(own, breadth, brownian, piece.name) * (0.5F * raggedness * breadth) : Dual<2>();
}

[[gnu::always_inline]] inline auto Heaped::over(
    const Surface_state& beneath, const Surface_state& top, const material_heap heap, const Heaped_section lying, const Dual<2> area, const float limpness, const float body, const Dual<2> ground)
    const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float overhang = 0.004F;
        const Surface_location at = beneath.stock;
        const Dual<2> resting = mix(ground, beneath.coat, metal::mix(heap.draping, 1.0F, limpness)) + standoff + foot * (1.0F - limpness) + lying.rise;
        const float gap = metal::max(resting.value - beneath.coat.value, 0.0F);
        const float lip = metal::min(0.5F * gap, overhang);
        const float2 moved = lying.drawn + planar_normal(at, lying.edge) * (lip * metal::exp(metal::min(safe_div(lying.edge.value, lip), 0.0F)));
        const float2 displaced(metal::dot(moved, safe_normalize(at.dx.xy)), metal::dot(moved, safe_normalize(at.dy.xy)));
        const Dual<2> height = max(resting, beneath.coat + body) + top.height;
        const auto piled = [&]() __attribute__((always_inline)) {
            return top.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::displacement, &Surface_state::contact, &Surface_state::element>(
                at, height, height, lying.edge, displaced, gap, name);
        };
        return area.value > 0.0F ? covered(beneath, piled(), area) : beneath;
    });
}

// --- [HEAP]

inline auto material_heap::model(const Heap_reach reach) const -> Boolean_model {
    const bool sprung = blades > 1U;
    const float radius = sprung ? reach.length : 0.5F * reach.length;
    const float pieces = sprung ? float(blades) * Boolean_model{.least = least}.moments().x : 1.0F;
    const float farthest = metal::length(float2(radius, 0.5F * reach.width)) + reach.stray + reach.beyond;
    return {.share = safe_div(share * clustering.ceiling() * M_PI_F * radius * radius, pieces * reach.area), .size = 2.0F * radius, .least = sprung ? 1.0F : least, .stray = farthest / radius - 1.0F};
}

inline auto material_heap::area(const Surface_location& at) const -> float {
    const Dual<2> kept = stature.stated() ? saturate(stature(at)) : Dual<2>(1.0F);
    return kept.value * kept.value + kept.variance;
}

[[gnu::noinline]] inline auto material_heap::unseen(const Surface_location& at, const Heap_reach reach, const float retained) const -> float {
    const auto bare = [&] {
        const Crowd around = clustering.crowd(at, branch(seed, 1U));
        const Boolean_model wanted = with<&Boolean_model::kept>(model(reach), around.content.value / clustering.ceiling());
        const Boolean_model drawn = wanted.within(Heap::visits, at);
        const float2 one = wanted.element();
        const float seen = reach.seen(at);
        const float kept = safe_div(drawn.share, wanted.share);
        const float left = 1.0F - seen * kept;
        const float lying = share * retained * area(at) * left;
        const float variance = one.y / wanted.share * safe_div(1.0F - seen * seen * kept, left * left);
        const auto grain = reach.grain(at, *this, 0.0F);
        const float power = metal::min(variance / grain.count, 4.0F);
        const float number = lognormal(lognormal_deviation(metal::sqrt(power)), grain.stray.value * metal::sqrt(grain.count));
        return around.missed(lying * number * (1.0F + 0.5F * lying * around.content.value * power)).none;
    };
    return share * retained > 0.0F && reach.area > 0.0F ? -metal::log(metal::max(bare(), FLT_MIN)) : 0.0F;
}

inline auto material_heap::typical(const Surface_location& at, const Heap_reach reach, const uint kind) const -> Heaped {
    constexpr float2 inside(0.45F, 0.15F);
    const auto here = [&](const material_guide guide, const float otherwise) { return guided(guide, at.point, at.footprint(), otherwise); };
    const float2 moments = Boolean_model{.least = least}.moments();
    const float size = moments.y / moments.x * metal::sqrt(area(at));
    return {
        .point = inside * size * float2(reach.length, reach.width),
        .heading = bearing(direction + here(lay, 0.0F)),
        .size = size,
        .foot = 0.5F * depth,
        .standoff = standoff * metal::saturate(here(clearance, 1.0F)),
        .name = branch(seed, kind),
        .kind = kind
    };
}

template <typename Section>
[[gnu::always_inline]] inline auto material_heap::laid(const Heap heap, const Surface_location at, const Heap_reach reach, const uint kind, const Section section) const -> Heap {
    return by_reference([&]() __attribute__((always_inline)) -> Heap {
        struct Fan {
            Heap heap;
            uint mask;
        };

        const bool sprung = blades > 1U;
        const float pixel = at.footprint();
        const float margin = pixel + reach.stray + reach.beyond;
        const bool opaque = reach.seen(at) >= 1.0F;
        const auto placed = [&](const Heap held, const Boolean_element<2> plant) __attribute__((always_inline)) {
            const uint4 words = pcg(plant.words + 1U);
            const float2 offset = plant.local.value() * plant.radius;
            const float3 middle = at.point - float3(offset, 0.0F);
            const float breadth = 2.0F * plant.radius;
            const auto standing = [&]() __attribute__((always_inline)) {
                const float kept = metal::saturate(guided(stature, middle, breadth, 1.0F));
                const float longest = sprung ? kept : kept * breadth / reach.length;
                const float way = direction + guided(lay, middle, breadth, 0.0F);
                const float raised = standoff * metal::saturate(guided(clearance, middle, breadth, 1.0F));
                const auto lying = [&](const Heap so, const float3 chance, const uint name) __attribute__((always_inline)) {
                    return by_reference([&]() __attribute__((always_inline)) {
                        const float2 heading = bearing(way + disorder * (2.0F * chance.x - 1.0F));
                        const float size = longest * chance.y;
                        const float foot = depth * chance.z;
                        const float2 point = offset * rotation(heading) + float2(sprung ? 0.0F : 0.5F * size * reach.length, 0.0F);
                        const float outside = metal::max(metal::abs(point.y) - 0.5F * size * reach.width, metal::max(-point.x, point.x - size * reach.length));
                        const auto met = [&]() __attribute__((always_inline)) {
                            const float order = raised + foot;
                            const Heaped piece{point, heading, size, foot, raised, order, name, kind, false};
                            const Heaped_section seen = section(piece, Dual<2>(point.x), Dual<2>(point.y));
                            const float edge = seen.edge.value;
                            const Heap near{so.pieces, metal::min(so.edge, edge), seen.lies ? so.piled + seen.support : so.piled};
                            const Heaped ranked = with<&Heaped::order, &Heaped::closed>(piece, sprung ? order + seen.rise.value : order, opaque && seen.whole && edge < -pixel - reach.stray);
                            return seen.lies && edge < pixel + reach.stray ? near.laid(ranked) : near;
                        };
                        return outside < margin ? met() : so;
                    });
                };
                const auto rooted = [&]() __attribute__((always_inline)) {
                    const uint count = Steps<material_heap_blades>(blades).count;
                    const float step = 2.0F * disorder / float(count);
                    const float distance = metal::length(offset);
                    const auto reached = [&] {
                        const float side = 0.5F * reach.width + margin;
                        const float arc = distance * distance > side * side + margin * margin ? metal::asin(side / distance) : metal::acos(-margin / distance);
                        const float2 local = offset * rotation(way);
                        const float3 axis = metal::precise::atan2(local.y, local.x) + disorder + float3(-math_tau, 0.0F, math_tau);
                        const auto before = [&](const float3 limits) __attribute__((always_inline)) {
                            const uint3 ends = uint3(metal::clamp(limits, 0.0F, float(count)));
                            return metal::select(uint3(0U), uint3(~0U) >> (uint(material_heap_blades) - metal::max(ends, 1U)), ends > 0U);
                        };
                        const uint3 spans = before(metal::floor((axis + arc) / step) + 1.0F) & ~before(metal::ceil((axis - arc) / step) - 1.0F);
                        return spans.x | spans.y | spans.z;
                    };
                    const uint active = step > FLT_EPSILON && distance > margin ? reached() : ~0U >> (uint(material_heap_blades) - count);
                    const auto next = [&](const uint, const Fan so) __attribute__((always_inline)) -> Fan {
                        const uint index = metal::ctz(so.mask);
                        const uint4 own = pcg(uint4(words.w, index, 3U, 0U));
                        const float4 chance = unit_draws(own);
                        return {lying(so.heap, float3((float(index) + chance.x) / float(count), metal::mix(least, 1.0F, chance.y), chance.z), own.w), so.mask & (so.mask - 1U)};
                    };
                    return fold(Steps<material_heap_blades>(metal::popcount(active)), Fan{held, active}, next).heap;
                };
                const float4 draw = unit_draws(words);
                const auto scattered = [&]() __attribute__((always_inline)) { return sprung ? rooted() : lying(held, float3(draw.y, 1.0F, draw.z), words.w); };
                return kept > 0.0F ? scattered() : held;
            };
            return plant.draw.y < clustering.accepted(at.shifted(float3(-offset, 0.0F)).widened(0.0F), breadth, branch(seed, 1U)) ? standing() : held;
        };
        const auto joined = [](const Heap& held, const Heap& drawn, const Boolean_level) __attribute__((always_inline)) { return held.joined(drawn); };
        return share > 0.0F && reach.area > 0.0F && reach.seen(at) > 0.0F ? heap.joined(boolean_fold<2, Heap::visits>(model(reach).within(Heap::visits, at), at, seed, Heap{}, placed, joined)) : heap;
    });
}

#endif
