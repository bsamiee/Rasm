#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_hair_sections = 4, material_fur_tops = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_hair_section {
    packed_float3 color COLOR("Color of this length of the hair, linear Rec.709");
    float end PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place along the hair where the next color takes over, 0 for one that runs on to the tip");
} material_hair_section;

typedef struct material_pelage {
    material_fiber fiber;
    material_hair_section sections MEANING("Colors along a hair from root to tip")[material_hair_sections];
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Length over which one color gives way to the next, over the length of the hair") USUAL(0.03F, 0.3F);
    packed_float3 pale COLOR("Color of a hair that grew without pigment, linear Rec.709");
    float paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that grew without pigment, as in a silver fox");
    float shade PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between hairs") USUAL(0.05F, 0.4F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost by hair that lies beneath the rest") USUAL(0.3F, 0.9F);
#ifdef __METAL_VERSION__
    template <typename Beyond>
    auto dyed(const material_hair_section (&along)[material_hair_sections], const Beyond beyond) const -> float3;

    auto reached(const float place, const float end) const -> float { return metal::smoothstep(-0.5F, 0.5F, (place - end) / softness); }

    auto grown(const float3 body, const uint name, const float seen) const -> float3;
#endif
} material_pelage;

typedef struct material_fur_lie {
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the hairs run in from root to tip");
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region the hairs run alike in, 0 for one direction") USUAL(0.05F, 0.5F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their direction between regions") USUAL(0.0F, 0.6F);
    float whorls PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between places the hairs turn about, 0 for none") USUAL(0.1F, 1.0F);
    float whorl PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from such a place over which it turns them") USUAL(0.01F, 0.1F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle they leave its middle at, 0 straight out and 1.57 around it") USUAL(-1.4F, 1.4F);
#ifdef __METAL_VERSION__
    auto operator()(const float2 root, const uint field) const -> float2;
#endif
} material_fur_lie;

typedef struct material_fur_locks {
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the longest hairs, 0 for none") USUAL(0.005F, 0.1F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Shortening of the smallest lock against the largest") USUAL(0.1F, 0.6F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the largest lock where it opens widest") USUAL(0.002F, 0.03F);
    float layers PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Mean number of locks over a point") USUAL(2.0F, 6.0F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle of the hairs from upright") USUAL(0.6F, 1.5F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a lock away from the lie around it") USUAL(0.05F, 0.6F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the hairs of a lock draw together at its tip, 0 leaving it as wide and 1 bringing it to a point") USUAL(0.3F, 1.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a lock over which its hairs come to an end, the short ones first") USUAL(0.1F, 0.6F);
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a lock over its half width") USUAL(0.1F, 0.6F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Swing of a lock to either side over its half width, 0 for straight hair");
    float turns PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Waves along a lock") USUAL(0.5F, 4.0F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min3(length, width, layers) > 0.0F; }

    auto extent() const -> float { return metal::length(float2(length * metal::sin(lean), width)); }

    auto fullness() const -> float { return 1.0F - 0.375F * gathering; }

    auto soaked(const float wetness) const -> material_fur_locks;

    auto placed(const Surface_location at, const struct Fur_lock lock) const -> struct Lock_place;

    auto beneath(const float place) const -> float;
#endif
} material_fur_locks;

typedef struct material_fur_markings {
    material_hair_section sections MEANING("Colors along a marked hair from root to tip")[material_hair_sections];
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from mark to mark, 0 for an animal without them") USUAL(0.02F, 0.6F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that are marked") USUAL(0.1F, 0.6F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the marks are drawn out in");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stripes at 0, broken stripes between, spots and patches at 1");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a mark its middle takes, colored as the rest of the coat, as in a rosette");
    float border PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance over which marked hairs grow among the others") USUAL(0.0005F, 0.02F);
#ifdef __METAL_VERSION__
    [[gnu::noinline]] auto operator()(const float2 root, const float pixel, const uint field) const -> float;
#endif
} material_fur_markings;

typedef struct ROLE(substance, 0.15F) material_fur {
    material_strands wool MEANING("Lie of the fine hairs next to the skin");
    material_pelage undercoat MEANING("Hairs of that wool");
    material_fur_locks locks MEANING("Locks the long hairs stand in, each lying over the roots of the next");
    material_pelage guard MEANING("Hairs of those locks");
    material_fur_lie lie MEANING("How the locks turn over the animal");
    material_fur_markings markings MEANING("Pattern the hairs carry from their roots");
    packed_float3 skin COLOR("Color of the skin, linear Rec.709");
    float wetness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water held between the hairs, which draws them into points, lays them flat and darkens them");
    uint32_t seed MEANING("Draw of the locks");
    STAGE
} material_fur;

#ifdef __METAL_VERSION__

struct Fur_lock {
    float2 center = 0.0F;
    float2 heading = 0.0F;
    float order = -INFINITY;
    float size = 0.0F;
    uint name = 0U;
};

struct Lock_place {
    Dual<2> along;
    Dual<2> across;
    Dual<2> run;
    Dual<2> half_width;
    Dual<2> beside;

    auto rounded(const float roundness) const -> Dual<2> {
        const Dual<2> open = max(1.0F - squared(beside), 0.0F);
        return half_width * squared(open) * (max(run * (1.0F - run), 0.0F) * (4.0F * roundness));
    }

    auto area() const -> Dual<2> { return band_coverage(across, half_width) * band_coverage(run - 0.5F, 0.5F); }

    auto direction(const Surface_location at) const -> float2 {
        const float2 aside = metric_relief(at, beside).slope;
        const float2 way = safe_normalize(float2(aside.y, -aside.x));
        return metal::copysign(1.0F, metal::dot(way, metric_relief(at, along).slope)) * way;
    }
};

struct Lock_pile {
    metal::array<Fur_lock, material_fur_tops> tops;
    Dual<2> height;

    auto met(const Fur_lock found) const -> Lock_pile {
        struct Placing {
            Lock_pile pile;
            Fur_lock carried;
        };

        return fold(Steps<material_fur_tops>(), Placing{*this, found}, [](const uint index, Placing held) {
            const Fur_lock resident = held.pile.tops[index];
            const bool above = held.carried.order > resident.order;
            held.pile.tops[index] = above ? held.carried : resident;
            held.carried = above ? resident : held.carried;
            return held;
        }).pile;
    }

    auto joined(const Lock_pile other) const -> Lock_pile {
        const Lock_pile piled = with<&Lock_pile::height>(*this, height + other.height);
        return fold(Steps<material_fur_tops>(), piled, [&](const uint index, const Lock_pile held) { return other.tops[index].order > -INFINITY ? held.met(other.tops[index]) : held; });
    }
};

struct Coat_sample {
    Dual<2> clear = 1.0F;
    Dual<2> rise = 0.0F;
    float3 spread = 0.0F;
    float3 color = 0.0F;
    float2 tangent = 0.0F;
    float open = 0.0F;
    float lead = 0.0F;
    uint element = 0U;

    auto over(const Dual<2> area, const float3 shown, const float2 way, const float light, const uint name, const Strand_texture texture = {}) const -> Coat_sample {
        const Dual<2> share = clear * area;
        return {
            clear * (1.0F - area),
            rise + share * texture.rise.field(),
            spread + share.value * texture.spread,
            color + share.value * shown,
            tangent + share.value * way,
            open + share.value * light,
            metal::max(lead, share.value),
            share.value > lead ? name : element
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HAIR]

template <typename Beyond>
inline auto material_pelage::dyed(const material_hair_section (&along)[material_hair_sections], const Beyond beyond) const -> float3 {
    struct Walk {
        float3 color;
        float end;
    };

    return unrolled<1, material_hair_sections>(Walk{float3(along[0].color), along[0].end}, [&](const int index, const Walk held) {
        const float3 change = float3(along[index].color) - float3(along[index - 1].color);
        return held.end > 0.0F ? Walk{held.color + change * beyond(held.end), along[index].end} : held;
    }).color;
}

inline auto material_pelage::grown(const float3 body, const uint name, const float seen) const -> float3 {
    const float4 draw = unit_draws(pcg(uint4(name, 0U, 0U, 1U)));
    const float unpigmented = metal::mix(paling, float(draw.y < paling), seen);
    return metal::mix(body, float3(pale), unpigmented) * metal::mix(1.0F, lognormal(shade, normal_quantile(draw.x)), seen);
}

// --- [LIE]

inline auto material_fur_lie::operator()(const float2 root, const uint field) const -> float2 {
    const float swayed = flow * sway > 0.0F ? sway / noise_deviation * gradient_noise(root / flow, branch(field, 1U)) : 0.0F;
    const float2 combed = bearing(direction + swayed);
    const auto whorled = [&] {
        const Lattice<2> lattice = lattice_at(root / whorls);
        const auto turn = rotation(winding);
        return neighborhood<2>(combed, [&](const float2 held, const int2 corner) {
            const float2 offset = (lattice.local - float2(corner) - unit_draws(lattice.neighbor(corner), branch(field, 2U)).xy) * whorls;
            const float distance = metal::length(offset);
            return metal::mix(turn * safe_div(offset, float2(distance)), held, metal::smoothstep(0.5F, 1.0F, distance / whorl));
        });
    };
    const float2 turned = whorls * whorl > 0.0F ? whorled() : combed;
    return metal::length_squared(turned) > FLT_EPSILON ? metal::normalize(turned) : combed;
}

// --- [LOCKS]

inline auto material_fur_locks::soaked(const float wetness) const -> material_fur_locks {
    constexpr float flattest = 1.4F;
    const float dry = 1.0F - wetness;
    return with<&material_fur_locks::lean, &material_fur_locks::gathering, &material_fur_locks::raggedness, &material_fur_locks::disorder>(
        *this, metal::mix(lean, metal::max(lean, flattest), wetness), metal::mix(gathering, 1.0F, wetness), raggedness * dry, disorder * metal::mix(1.0F, dry, 0.5F));
}

inline auto material_fur_locks::placed(const Surface_location at, const Fur_lock lock) const -> Lock_place {
    constexpr float finest = 0x1p-6F;
    const float2 aside(-lock.heading.y, lock.heading.x);
    const float open = 0.5F * width * lock.size;
    const Dual<2> along = plane_axis(at, lock.heading) - metal::dot(lock.center, lock.heading);
    const Dual<2> run = along * (1.0F / (extent() * lock.size)) + 0.5F;
    const Dual<2> phase = 2.0F * turns * run + 2.0F * unit_draws(pcg(uint3(lock.name, 3U, 0U))).x;
    const float sine = metal::sinpi(phase.value);
    const Dual<2> swing = phase.mapped(sine, M_PI_F * metal::cospi(phase.value), -M_PI_F * M_PI_F * sine) * run * (curl * open);
    const Dual<2> across = plane_axis(at, aside) - metal::dot(lock.center, aside) - swing;
    const Dual<2> half_width = max(1.0F - gathering * smoothstep(0.25F, 1.0F, run), finest) * open;
    return {along, across, run, half_width, across / half_width};
}

inline auto material_fur_locks::beneath(const float place) const -> float {
    const float late = metal::saturate((place - 0.25F) / 0.75F);
    const float cubed = late * late * late;
    const float over = 1.0F - place - gathering * 0.75F * (0.5F - cubed * (1.0F - 0.5F * late));
    return metal::exp(-layers * over / fullness());
}

// --- [MARKINGS]

inline auto material_fur_markings::operator()(const float2 root, const float pixel, const uint field) const -> float {
    constexpr float repeats = 2.0F;
    const float scale = 1.0F / (repeats * pitch);
    const Wavelets<Steady_heading, 3U> waves{.frequency = repeats, .spread = disorder, .impulses = 3U, .heading = {direction + M_PI_2_F}};
    const float level = gabor_noise(waves, field)(root * scale, pixel * scale).value / noise_deviation;
    const float softness = metal::max(M_PI_F * border / pitch, FLT_EPSILON);
    const auto beyond = [&](const float part) { return normal_survival((-normal_quantile(metal::clamp(part, FLT_EPSILON, 1.0F - FLT_EPSILON)) - level) / softness); };
    return metal::saturate(beyond(share) - beyond(share * opening));
}

// --- [COAT]

inline auto material_fur::operator()(const Surface_state held) const -> Surface_state {
    constexpr float water = 1.333F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const Surface_state bare = held.with<&Surface_state::surface>(dielectric_surface(float3(skin), 0.6F));

    const auto wooled = [&] {
        const Strand_sample found = wool.drawn<material_strand_tooled>(straight_guide(at, lie.direction), undercoat.fiber);
        const float seen = found.order > 0.0F ? noise_visibility(pixel / wool.width) : 0.0F;
        const float place = 0.5F + 0.5F * found.place.x;
        const float3 body = undercoat.dyed(undercoat.sections, [&](const float end) { return metal::mix(1.0F - end, undercoat.reached(place, end), seen); });
        const float light = 1.0F - undercoat.hollow * (1.0F - found.coverage() * metal::mix(0.5F, found.order, seen));
        const float2 guide = metric_relief(at, plane_axis(at, bearing(lie.direction))).slope;
        const float2 way = found.direction(at);
        return laid_fibers(bare, found, undercoat.fiber, undercoat.grown(body, found.element, seen), metal::mix(guide, metal::copysign(1.0F, metal::dot(guide, way)) * way, seen), light)
            .with<&Surface_state::element>(found.coverage() > 0.5F ? found.element : bare.element);
    };
    const Surface_state beneath = wool.active() ? wooled() : bare;

    const material_fur_locks coat = locks.soaked(wetness);
    const auto covered = [&] {
        const uint lying = branch(seed, 1U);
        const uint marks = branch(seed, 2U);
        const float extent = coat.extent();
        const float least = 1.0F - coat.variety;
        const float squares = (1.0F + least + least * least) / 3.0F;
        const float resolution = noise_visibility(pixel / coat.width);
        const float reach = metal::length(float2(1.0F, (1.0F + coat.curl) * coat.width / extent));
        const float share = coat.layers * M_PI_4_F * extent / (coat.width * coat.fullness());
        const float crowd = share / (Strewing::disc * squares);
        const uint side = 2U + uint(reach / Strewing::cell_width);
        const uint most = metal::max((strewn_visits - 1U) / (side * side * strewn_members + 1U), 1U);
        const uint levels = metal::clamp(Steps<Strewing::most_levels>(metal::ceil(crowd / float(strewn_members))).count, 1U, most);
        const float standing = metal::min(1.0F, float(levels * strewn_members) / crowd);
        const auto marked = [&](const float2 root) { return markings.pitch > 0.0F ? markings(root, pixel, marks) : 0.0F; };

        const auto rooted = [&](const Lock_pile pile, const Strewn<2> mark) {
            const float2 offset = mark.local.value() * mark.radius;
            const float4 draw = unit_draws(pcg(mark.words + 1U));
            const float2 center = at.point.xy - offset;
            const float2 heading = rotation(coat.disorder * (2.0F * draw.x - 1.0F)) * lie(center, lying);
            const float size = 2.0F * mark.radius / extent;
            const float2 place = offset * rotation(heading);
            const float run = 0.5F + 0.5F * place.x / mark.radius;
            const float farthest = 0.5F * coat.width * size * (1.0F + coat.curl) + pixel;
            const auto laid = [&] {
                const Fur_lock lock{center, heading, run + 0.3F * draw.y, size, mark.words.w};
                const Lock_pile grown = pile.met(lock);
                return with<&Lock_pile::height>(grown, grown.height + coat.placed(at, lock).rounded(coat.roundness));
            };
            return metal::abs(place.x) < mark.radius + pixel && metal::abs(place.y) < farthest ? laid() : pile;
        };
        const Strewing law{.share = share * standing, .size = extent, .least = least, .ratio = 1.0F, .levels = levels, .stray = reach - 1.0F};
        const Lock_pile pile =
            resolution > 0.0F ? strewn<2>(law, at, branch(seed, 3U), Lock_pile{}, rooted, [](const Lock_pile held_pile, const Lock_pile level, const Strewn_level) { return held_pile.joined(level); })
                              : Lock_pile{};

        const auto topped = [&](const uint index, const Coat_sample over) {
            const Fur_lock lock = pile.tops[index];
            const auto combed = [&] {
                const Lock_place place = coat.placed(at, lock);
                const float open = 0.5F * coat.width * lock.size;
                const float beside = metal::clamp(place.beside.value, -1.0F, 1.0F);
                const float run = metal::saturate(place.run.value);
                const Dual<2> row = place.beside * (open / (guard.fiber.diameter * guard.fiber.tuft));
                const float seen = noise_visibility(metal::length(row.slope));
                const uint hair = pcg(uint3(lock.name, as_type<uint>(int(metal::floor(row.value))), 0U)).x;
                const float2 draw = unit_draws(pcg(uint3(hair, 1U, 0U))).xy;
                const float end = 1.0F - 0.5F * coat.raggedness * (draw.x * draw.x + beside * beside);
                const float left = coat.raggedness > 0.0F ? metal::sqrt(metal::saturate(2.0F * (1.0F - run) / coat.raggedness - beside * beside)) : 1.0F;
                const Dual<2> area = place.area() * mix(Dual<2>(left), coverage(place.run - end), seen);
                const float grown = metal::mix(run, metal::saturate(run / end), seen);
                const float2 root = lock.center + rotation(lock.heading) * float2(-0.5F * extent * lock.size, beside * open);
                const float marking = marked(root);
                const auto reached = [&](const float place_end) { return guard.reached(grown, place_end); };
                const float3 body = metal::mix(guard.dyed(guard.sections, reached), guard.dyed(markings.sections, reached), metal::mix(marking, float(draw.y < marking), seen));
                const float tone = lognormal(0.5F * guard.shade, normal_quantile(unit_draws(pcg(uint3(lock.name, 4U, 0U))).x));
                const Strand_texture finish = guard.fiber(place.beside * open, place.along, 2.0F * open, lock.name);
                const float3 shown = guard.grown(body, hair, seen) * (tone * metal::exp(finish.tone));
                return over.over(area, shown, place.direction(at), 1.0F - guard.hollow * (1.0F - run) * (1.0F - run), lock.name, finish);
            };
            return lock.order > -INFINITY && over.clear.value > 0.0F ? combed() : over;
        };
        const Coat_sample tops = fold(Steps<material_fur_tops>(), Coat_sample{}, topped);

        const float hidden_share = coat.beneath(0.0F);
        const auto distant = [&](const Coat_sample over, const float density) {
            const float2 heading = lie(at.point.xy, lying);
            const auto reached = [&](const float end) { return safe_div(1.0F - coat.beneath(end), 1.0F - hidden_share); };
            const float3 body = metal::mix(guard.dyed(guard.sections, reached), guard.dyed(markings.sections, reached), marked(at.point.xy - 0.4F * extent * heading));
            return over.over(1.0F - metal::exp(-density), guard.grown(body, 0U, 0.0F), metric_relief(at, plane_axis(at, heading)).slope, 1.0F - 0.25F * guard.hollow, 0U);
        };
        const float missing = coat.layers * (1.0F - standing);
        const Coat_sample near = resolution > 0.0F && missing > 0.0F ? distant(tops, missing) : tops;
        const Coat_sample far = resolution < 1.0F ? distant(Coat_sample{}, coat.layers) : near;
        const auto seen = [&](const auto part) { return metal::mix(far.*part, near.*part, resolution); };
        const Dual<2> clear = mix(far.clear, near.clear, resolution);
        const float cover = 1.0F - clear.value;

        const float gathered = coat.gathering;
        const float volume = 0.75F * (1.0F + least) * (1.0F + least * least) / (1.0F + least + least * least);
        const float mounded = coat.layers * coat.roundness * coat.width * volume * (4.0F / 15.0F) * (2.0F / 3.0F - gathered * (0.45F - 0.14196F * gathered)) / coat.fullness();
        const float steepness = 1.219F * coat.layers * coat.roundness * coat.roundness * (0.53333F - 0.16975F * gathered) / coat.fullness();
        const float2 heading = resolution < 1.0F ? lie(at.point.xy, lying) : float2(1.0F, 0.0F);
        const Dual<2> aside = plane_axis(at, float2(-heading.y, heading.x));
        const Dual<2> heaped = pile.height * resolution + mounded * (1.0F - resolution * standing) + hidden(aside, steepness, resolution);
        const float stand = 0.5F * (1.0F - hidden_share) * coat.length * metal::cos(coat.lean);

        const Strand_sample sample{.height = heaped + near.rise * resolution + stand, .spread = seen(&Coat_sample::spread), .clear = clear.value, .element = near.element, .edge = -clear.slope};
        const float3 shown = safe_div(seen(&Coat_sample::color), float3(cover));
        const float shaded = beneath.local_visibility * (1.0F - guard.hollow * cover) * (1.0F - cover);
        return laid_fibers(beneath, sample, guard.fiber, shown, safe_normalize(seen(&Coat_sample::tangent)), 1.0F)
            .with<&Surface_state::element, &Surface_state::local_visibility>(cover > 0.5F ? near.element : beneath.element, shaded + bare.local_visibility * seen(&Coat_sample::open));
    };
    const Surface_state furred = coat.active() ? covered() : beneath;
    const auto soaked = [&] {
        const auto surface = wetted(furred.surface, 1.0F, wetness, water);
        return furred.with<&Surface_state::surface, &Surface_state::moisture>(with<&metal_surface_properties::coat_roughness>(surface, 0.5F * guard.fiber.roughness), Dual<2>(wetness));
    };
    return wetness > 0.0F ? soaked() : furred;
}

#endif
