#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "marks.h"
#include "matrix.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_packing_grades = 8, material_particle_kinds = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Aggregate_sample {
    Dual<2> edge MEANING("Meters to its outline, below 0 inside, and to the nearer face of its wall where it is hollow");
    Dual<2> share MEANING("Area it takes in view");
    Dual<2> vacancy MEANING("Area of the socket or empty body it leaves");
    Dual<2> relief MEANING("Height of the face there, with its sockets, the host between bodies and those too fine to see");
    Dual<2> crown MEANING("Height of its own face, or of the bottom of its socket");
    Dual<2> hollow MEANING("Depth of that socket or empty body below the host around it");
    Dual<2> visible MEANING("Share of it the pixel resolves");
    Surface_location stock MEANING("Place in the frame of the body, its length along x and its thickness along z");
    float3 center MEANING("Its middle from the point met, along the axes of the stock");
    float3 origin MEANING("Step that gives the body a noise of its own");
    float breadth = INFINITY;
    uint grade;
    uint element;

    auto lining(const float thickness) const -> Dual<2> {
        const Dual<2> moved = edge - thickness;
        return (shape_coverage(min(edge, moved)) - shape_coverage(max(edge, moved))) * visible;
    }

    auto textured(const material_roughness& face) const -> Dual<2> { return share.value > 0.0F ? face(stock.shifted(origin), element) : Dual<2>(); }
};

struct Packed {
    struct Fines {
        metal::array<Differential, material_packing_grades> shares MEANING("Area of each size of particle too fine for the pixel, over the face");
        float breadth MEANING("Mean width of them, the many small ones counting for more") = INFINITY;
        float deviation MEANING("Departure of this pixel from the mean of these grains in standard deviations") = 0.0F;

        auto holding(const uint size, const Dual<2> area) const -> Fines {
            Fines next = *this;
            next.shares[size] = area;
            return next;
        }
    };

    Aggregate_sample front MEANING("The body met first, or the one whose outline is nearest");
    Aggregate_sample behind MEANING("The body its rim half covers");
    Dual<2> overlap MEANING("Share of the pixel that one takes past the rim");
    Dual<2> fines MEANING("Area of bodies too fine for the pixel, over what the front one leaves");
    Fines unresolved MEANING("The same area by size");
    float shade MEANING("Share of the sky they hide from one another and from the host between them") = 0.0F;

    auto occupied_share() const -> Dual<2> { return mix(fines, 1.0F, front.share + front.vacancy); }
};

struct Particle_mineral {
    shading_surface_properties surface;
    Dual<2> relief;
    Dual<2> hardness MEANING("Mohs over 10, 0 where its substance states none");
    float wear MEANING("Share of its face worn bare") = 0.0F;
    float lumps MEANING("Share of it that is lumps of its host, which keep the pores and the hardness of that") = 0.0F;
};
#endif

typedef struct SUBJECT(variation) material_sieve {
    float opening PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Width of its holes");
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles' volume that falls through, all of it at the coarsest");
} material_sieve;

ROWS(material_sieve);

typedef struct material_grading {
    material_sieve_rows sieves MEANING("From coarse to fine, any number of them, the sizes between two spread evenly over their ratio. What still falls through the last is up to half as fine");
#ifdef __METAL_VERSION__
    struct Sizes {
        float share MEANING("Share of the particles' volume in this step of the curve");
        float coarse MEANING("Width of the largest of them");
        float fine MEANING("Width of the smallest");
        float halvings MEANING("Halvings from the coarsest sieve to the top of the step");

        auto diameter() const -> float {
            const float ratio = metal::max(safe_div(coarse, fine, 1.0F), 1.0F);
            return fine * safe_div(metal::log(ratio), 1.0F - 1.0F / ratio, 1.0F);
        }
    };

    auto coarsest() const -> float { return sieves.count > 0U && sieves.first[0].passing > 0.0F ? sieves.first[0].opening : 0.0F; }

    auto halvings() const -> float {
        const float top = coarsest();
        const auto spanned = [&] {
            const material_sieve last = sieves.first[sieves.count - 1U];
            return metal::log2(safe_div(top, last.opening, 1.0F)) + float(last.passing > 0.0F);
        };
        return top > 0.0F ? spanned() : 0.0F;
    }

    auto halvings(const uint index) const -> float { return halvings() * float(index) / float(metal::max(steps().count, 1U)); }

    auto steps() const -> Steps<material_packing_grades> {
        const float span = halvings();
        return Steps<material_packing_grades>(metal::max(metal::rint(span), float(span > 0.0F)));
    }

    auto step(const uint index) const -> Sizes {
        struct Held {
            float volume = 0.0F;
            float2 range = float2(INFINITY, -INFINITY);
        };

        const float whole = coarsest();
        const float2 wanted(halvings(index), halvings(index + 1U));
        const auto depth = [&](const material_sieve sieve) { return metal::log2(whole / sieve.opening); };
        const Held held = fold(Steps<field_rows_limit>(sieves.count), Held{}, [&](const uint row, const Held before) {
            const material_sieve sieve = sieves.first[row];
            const float from = depth(sieve);
            const material_sieve next = row + 1U == sieves.count ? material_sieve{0.5F * sieve.opening, 0.0F} : sieves.first[row + 1U];
            const float2 range(metal::max(from, wanted.x), metal::min(depth(next), wanted.y));
            const float volume = metal::fdim(sieve.passing, next.passing) * safe_div(metal::fdim(range.y, range.x), depth(next) - from);
            return volume > 0.0F ? Held{before.volume + volume, float2(metal::min(before.range.x, range.x), metal::max(before.range.y, range.y))} : before;
        });
        const auto filled = [&] { return Sizes{held.volume / sieves.first[0].passing, whole * metal::exp2(-held.range.x), whole * metal::exp2(-held.range.y), wanted.x}; };
        return held.volume > 0.0F ? filled() : Sizes{};
    }

    auto diameter() const -> float {
        const float2 total = fold(steps(), float2(0.0F), [&](const uint index, const float2 sum) {
            const Sizes sizes = step(index);
            return sum + sizes.share * float2(1.0F, safe_div(1.0F, sizes.diameter()));
        });
        return safe_div(total.x, total.y);
    }
#endif
} material_grading;

typedef struct SUBJECT(form) material_particle_shape {
    float flatness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean thickness over breadth") USUAL(0.5F, 0.9F);
    float flatness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float elongation PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean breadth over length, 0.1 for a rod or a stem ten times as long as it is wide") USUAL(0.6F, 0.9F);
    float elongation_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float roundness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean radius of a corner over that of the inscribed circle") USUAL(0.1F, 0.9F);
    float roundness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float facets PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Mean depth of a broken face over the radius") USUAL(0.1F, 0.4F);
    float facets_spread PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Largest departure of a face from it");
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a particle's faces that are broken") USUAL(0.0F, 0.9F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the outline over half the breadth, worn inward") USUAL(0.0F, 0.2F);
    float fraying PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of it each halving of the distance between two bends keeps, smooth sweeps at 0") USUAL(0.5F, 0.7F);
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half the breadth over which the border fades into the host, 0 for a sharp one") USUAL(0.0F, 0.8F);
    float wall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness of a hollow body's wall over half its breadth, the host filling it, 0 for a solid one") USUAL(0.0F, 0.4F);
    float broken PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness broken off, half of a shell leaving a valve");
    float rib_depth PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the ribs and rings over half the breadth") USUAL(0.0F, 0.1F);
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 96, "Ribs radiating on the outer wall");
    float rings PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Distance over half the breadth between rings around its length, as discs of a stem, growth of a horn or a thread, 0 for none")
        USUAL(0.2F, 0.6F);
#ifdef __METAL_VERSION__
    MEANING("Breadth over length, thickness over breadth and roundness of one drawn at these ranks") auto proportions(const float3 draw) const -> float3 {
        const float3 spread(elongation_spread, flatness_spread, roundness_spread);
        return metal::clamp(float3(elongation, flatness, roundness) + spread * (2.0F * draw - 1.0F), float3(0.05F), float3(1.0F));
    }

    MEANING("Share of the whole body that wear, ribs, rings, a hollow and a break leave") auto solidity() const -> float {
        constexpr float worn_back = 1.0833155F;
        const float3 usual = proportions(0.5F);
        const auto within = [&](const float depth) {
            const float3 left = metal::saturate(1.0F - depth / float3(1.0F / usual.x, 1.0F, usual.y));
            return left.x * left.y * left.z;
        };
        const float lost = worn_back * raggedness + (float(ribs > 0U) + float(rings > 0.0F)) * rib_depth / 3.0F;
        return (within(lost) - (wall > 0.0F ? within(lost + wall) : 0.0F)) * (1.0F - metal::smoothstep(0.0F, 1.0F, broken));
    }

    auto worn(const Surface_location& body, const float3 origin, const float radius, const uint element) const -> Dual<2> {
        const auto ragged = [&] { return max(rough(body.shifted(origin), 2.0F * radius, -metal::log2(metal::max(fraying, 0x1p-8F)), element) + 1.0F, 0.0F) * raggedness; };
        const auto cut = [&]() __attribute__((always_inline)) {
            const auto at = body.coordinates();
            const auto grooved = [&](const Dual<2>& from, const Dual<2>& turns, const float rate)
                                     __attribute__((always_inline)) { return squared(saturate(from / radius)) * (0.5F + 0.5F * frequency_clamp(body.footprint() * rate) * cospi(turns * 2.0F)); };
            const auto ringed = [&](const float rate) { return grooved(length(at[1], at[2]), at[0] * rate, rate); };
            return ((ribs > 0U ? grooved(length(at[0], at[1]), turn(at[0], at[1]) * float(ribs), float(ribs) / radius) : Dual<2>()) + (rings > 0.0F ? ringed(1.0F / (rings * radius)) : Dual<2>()))
                   * rib_depth;
        };
        return ((raggedness > 0.0F ? ragged() : Dual<2>()) + (rib_depth > 0.0F ? cut() : Dual<2>())) * radius;
    }
#endif
} material_particle_shape;

typedef struct SUBJECT(relief) material_exposure {
    material_guide pullout PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Buried share needed to stay in place instead of hold, read at the middle of each particle");
    float cut PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of this face below the form, behind which the particles lie whole. A deeper one cuts the same particles further in");
    float recess PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of binder washed from between the particles");
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height and reach of the binder climbing a held particle, half its size at most");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the crack around a particle that has come loose");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean buried share of its height below which a particle falls out");
    float hold_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float loosening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further buried share over which a particle is kept but loose");
    float debonding PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the particles a break runs around, each whole on the side that holds its middle and a socket on the other. 0 cuts all of them, as a saw, a grind and strong paste do")
        USUAL(0.0F, 0.9F);
    float residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a particle that keeps a film of the binder where water or a break bared it, which wear clears") USUAL(0.0F, 0.9F);
    float proud PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "How far the tops of the particles stand at heights of their own, as in a bed nothing pressed, the finer ones down in the gaps the recess leaves open. 0 where a form, a roller or feet set "
        "them in one plane");
#ifdef __METAL_VERSION__
    auto section(const Surface_location& form) const -> Surface_location { return form.moved(form.normal(), -cut); }
#endif
} material_exposure;

#ifdef __METAL_VERSION__
struct Particle_exposure {
    material_exposure settings;
    Dual<2> depth = settings.recess;
    Dual<2> hold = settings.hold;
    Dual<2> level = 0.0F;
    Dual<2> clearance = FLT_MAX;

    auto losing(const Surface_location& at) const -> Dual<2> {
        const Dual<2> needed = settings.pullout.stated() ? saturate(settings.pullout(at)) : hold;
        return settings.debonding > 0.0F ? mix(needed, max(needed, 0.5F), Dual<2>(settings.debonding)) : needed;
    }
};
#endif

typedef struct SUBJECT(relief) material_rolled_face {
    float content PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Volume the particles fill at the face over that inside, above 1 where more were sown on and rolled in") USUAL(0.7F, 1.5F);
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of their thin axes toward the depth of the stock there, in place of the one inside");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth over which both pass into the body, 0 where the face is like the rest") USUAL(0.0F, 0.02F);
    float sizing PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "How far that depth follows the width of a particle, 0 the same for all and 1 in proportion from the coarsest down, as beside a form, which keeps the middle of each its own radius away");
#ifdef __METAL_VERSION__
    template <typename Depth>
    auto fading(const Depth depth, const float halvings) const -> Depth {
        using metal::exp, metal::max;
        return reach > 0.0F ? exp(max(depth, 0.0F) * (-metal::exp2(sizing * halvings) / reach)) : Depth(0.0F);
    }
#endif
} material_rolled_face;

typedef enum __attribute__((enum_extensibility(closed))) material_placing : uint32_t {
    material_placing_mixed MEANING("Held apart by the binder, as many as the volume says"),
    material_placing_poured MEANING("Poured and left, each resting on others"),
    material_placing_vibrated MEANING("Vibrated in a wet binder, where large ones sink from the top"),
    material_placing_shaken MEANING("Shaken dry, where large ones work their way up"),
    material_placing_rolled MEANING("Rolled or rammed, flat ones turning flat at the top")
} material_placing;

typedef struct SUBJECT(pattern) material_packing {
    material_grading grading;
    material_guide sorting PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of log content per halving of size, read at each middle with total volume held. Positive favors fines");
    material_clustering clustering MEANING("Where they crowd, the volume staying the mean over all places, and how far neighbors lean alike");
    material_particle_shape shape;
    float volume PARAMETER(parameter_unit_one,
        0.0F,
        0.9F,
        "Share of particles in the mix, which is their share of any cut face, a hollow one counting by its wall. Of those that rest on each other no more than fit, and a binder that cannot fill the "
        "rest leaves air") USUAL(0.1F, 0.75F);
    material_placing placing MEANING("What was done to them before the binder set or the bed was left, its top being the cast face");
    float effort PARAMETER(parameter_unit_one, 0.0F, 3600.0F, "Seconds they were vibrated or shaken, 30 moving each by its own width, or passes of a roller or blows of a rammer on each place")
        USUAL(0.0F, 60.0F);
    float layer PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of the course they lie in, the width of the coarsest for a single one, 0 for a body without end");
    float film PARAMETER(parameter_unit_meter,
        0.0F,
        0.1F,
        "Least binder between two of the coarsest particles and over them at a cast face, their own size at most and finer ones holding less by theirs. 0 in a mix takes the thickness of its skin");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the thin axes toward the depth of the stock, flakes lying flat at 1");
    material_rolled_face rolled MEANING("What a form, sowing or rolling did to the particles near the cast face");
    uint32_t seed SEED("Draw of the stock");
#ifdef __METAL_VERSION__
    auto coat() const -> float { return metal::min(safe_div(film, grading.coarsest()), 1.0F); }

    MEANING("Farthest one of them reaches along a way over the farthest any reaches, less where thin ones lie flat across it") auto standing(const float3 way) const -> float {
        const float thin = metal::min(shape.proportions(1.0F).y * shape.proportions(0.0F).x, 1.0F);
        const float lying = rolled.reach > 0.0F ? metal::min(alignment, rolled.alignment) : alignment;
        const float upright = metal::min(metal::abs(way.z), 1.0F);
        const float cosine = metal::max(lying * upright - metal::sqrt((1.0F - lying * lying) * (1.0F - upright * upright)), 0.0F);
        return metal::sqrt(metal::mix(1.0F, thin * thin, cosine * cosine));
    }

    MEANING("As close as what was done to them leaves them, flat at the top where they were rolled") [[gnu::always_inline]] auto laid() const -> material_packing {
        return by_reference([&]() __attribute__((always_inline)) -> material_packing {
            const float closed = 1.0F - 1.0F / (1.0F + 0.9F * metal::log(1.0F + effort));
            const float2 ratio = float2(0.554F, 0.359F) + float2(0.154F, 0.082F) / metal::max(shape.roundness, 0.2F);
            const float2 voids = ratio / (1.0F + ratio) * metal::exp2(-0.2F * grading.halvings());
            const bool flattened = placing == material_placing_rolled && rolled.reach == 0.0F;
            const material_rolled_face face{.content = 1.0F, .alignment = metal::mix(alignment, 1.0F, closed), .reach = grading.coarsest()};
            return with<&material_packing::volume, &material_packing::rolled>(
                *this, metal::min(volume, placing == material_placing_mixed ? 1.0F : 1.0F - metal::mix(voids.x, voids.y, closed)), flattened ? face : rolled);
        });
    }

    template <bool Clear = false, typename Rich = Even_content, typename... Around>
    [[gnu::always_inline]] auto met(const Surface_location& at, const Particle_exposure& wash, const Rich rich = {}, const float richest = 1.0F, const Around... around) const
        -> metal::conditional_t<Clear, Embedded_body, Packed>;

    [[gnu::always_inline]] auto pores(const Surface_location at) const -> Packed { return met(at, {.settings = {.cut = grading.coarsest(), .hold = 1.0F}}); }

private:
    struct Site;
    struct Level;
    struct Profile;
    struct Contact;
    struct Particle;
    struct Shape;
    struct Grade;
    struct Window;

    template <typename Value>
    struct Cover;

    static constexpr constant uint faces MEANING("Flat faces a particle can be broken to") = 12U;
    static constexpr constant metal::float3x3 rising = metal::float3x3(float3(0.525731112F, 0.0F, 0.850650808F), float3(0.850650808F, 0.525731112F, 0.0F), float3(0.0F, 0.850650808F, 0.525731112F));
    static constexpr constant metal::float3x3 falling =
        metal::float3x3(float3(-0.525731112F, 0.0F, 0.850650808F), float3(0.850650808F, -0.525731112F, 0.0F), float3(0.0F, 0.850650808F, -0.525731112F));
    static constexpr constant uint most_visits
        MEANING("Steps after which the search of one size ends whatever it met, past what any mix asks for. It goes from the top down, so the deepest are left out") = 2048U;
    static constexpr constant float seat_depth MEANING("Depth over half its width a particle beds into the one that holds it") = 0.15F;
    static constexpr constant float crowding MEANING("Most of a volume particles fill") = 0.9F;

    static constexpr constant float edge_radius
        MEANING("Radius of the edge two neighboring faces meet in, times the exponent less one, over their distance from the middle, each turned 63.4 degrees from the next") = 3.0776835F;

    static auto corner_exponent(const float roundness) -> float { return 1.0F + edge_radius / roundness; }

    static auto facet_swell(const float exponent) -> float { return metal::powr(1.0F + 0.5F * float(faces) / (exponent + 1.0F), 1.0F / exponent); }

    static constexpr constant float corner_facing MEANING("Cosine between a corner of the body and each of the three faces that meet in it") = 0.7946545F;

    static auto facet_extent(const float exponent) -> float { return metal::powr(1.0F + 3.0F * metal::powr(corner_facing, exponent), -1.0F / exponent); }

    MEANING("Farthest a corner is taken to stand over the whole body where every face broke, the three around it halfway between the least cut and the usual one, 1 while some stay whole") auto
    corners_left() const -> float {
        return shape.breakage < 1.0F ? 1.0F : metal::saturate((1.0F - metal::max(shape.facets - 0.5F * shape.facets_spread, 0.0F)) / corner_facing);
    }

    MEANING("Growth of the body its faces are cut from, so that what they leave falls through the same hole and fills as much as the whole one") auto facet_growth() const -> float {
        const float cap = (shape.facets * shape.facets + shape.facets_spread * shape.facets_spread / 3.0F) * (3.0F - shape.facets) / 4.0F;
        return metal::exp(float(faces) * shape.breakage * cap / 3.0F);
    }

    auto shaped(const Site site, const float3 normal) const -> Shape;

    auto graded(const float richest) const -> metal::array<Grade, material_packing_grades>;
#endif
} material_packing;

typedef enum __attribute__((enum_extensibility(closed))) material_grain_color : uint32_t {
    material_grain_color_own MEANING("The color its substance states"),
    material_grain_color_host MEANING("That of the matter it lies in, tinted. One whose body states no hardness is a lump of that matter and keeps its pores and its hardness")
} material_grain_color;

typedef struct SUBJECT(form) material_particle_kind {
    material_constituent body MEANING("Substance of the particle, light passing through half its width where the substance lets it");
    material_constituent figure MEANING("Substance of the clouds and veins inside it");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it stands above the binder worn with it, below 0 for a soft one") USUAL(-0.001F, 0.001F);
    material_grain_color coloring MEANING("Where the color of its body comes from. Its figure keeps its own");
    packed_float3 pale TINT("Color of its palest grain over that of the host, where it takes that");
    packed_float3 dark TINT("Color of its darkest grain over that of the host");
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between particles") USUAL(0.05F, 0.5F) COLOR_SPREAD;
    float roughness_variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of roughness between particles, as one takes a polish its neighbor does not")
        USUAL(0.0F, 0.6F);
    float hardness_variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of hardness between particles") USUAL(0.0F, 0.15F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share the figure takes as clouds");
    float veining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a vein over the distance between veins");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between clouds and between veins, 0 for a particle of one tone") USUAL(0.002F, 0.05F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of the figure along the particle over its width") USUAL(1.0F, 6.0F);
    float nacre PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Mean thickness of the plates that color its reflection, 0 for none") USUAL(0.3F, 0.6F);
#ifdef __METAL_VERSION__
    auto lying(const float3 host, const float place) const -> material_constituent {
        const auto colored = [&] { return with<&material_constituent::color>(body, packed_float3(tinted(host, metal::mix(float3(dark), float3(pale), place)))); };
        return coloring == material_grain_color_host ? colored() : body;
    }

    MEANING("Whether it is a lump of the matter it lies in, which takes that color and states no hardness of its own") auto lump() const -> bool {
        return coloring == material_grain_color_host && body.hardness <= 0.0F;
    }
#endif
} material_particle_kind;

typedef struct SUBJECT(form) material_aggregate_part {
    uint32_t name WORD("Name of the kind, by which a particle keeps it whatever else joins the list");
    material_particle_kind kind;
    float share SHARE("Particles of the coarsest size that are of this kind");
    float fining PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Change of the logarithm of that share with each halving of the size") USUAL(-1.0F, 1.0F);
} material_aggregate_part;

ROWS(material_aggregate_part);

typedef struct material_aggregate {
    material_packing packing;
    material_aggregate_part_rows parts MEANING("Rocks, minerals or glasses the particles are made of, any number of them");
#ifdef __METAL_VERSION__
    template <typename Finish, typename... Around>
    [[gnu::always_inline]] auto operator()(const thread Particle_bed& bed, const Particle_exposure& exposure, const Finish finish, const Around... around) const -> Surface_state;

    [[gnu::always_inline]] auto operator()(const thread Particle_bed& bed, const Particle_exposure& exposure) const -> Surface_state {
        return (*this)(bed, exposure, [](const thread Particle_mineral& stone, const thread Aggregate_sample&) __attribute__((always_inline)) { return stone; });
    }

    auto surface(const Aggregate_sample& found, const material_particle_kind& stone, const shading_surface_properties& bed, const float3 host = 0.0F) const -> Particle_mineral;

    auto mean(const Packed::Fines& fines, const float3 host) const -> Particle_mineral;

    auto hardness(const float matrix) const -> float {
        const auto sizes = packing.grading.steps();
        const Packed::Fines whole = fold(sizes, Packed::Fines{}, [&](const uint index, const Packed::Fines held) { return held.holding(index, packing.grading.step(index).share); });
        const float2 total = by_kind(whole, float2(0.0F), [&](const float2 sum, const thread material_particle_kind& kind, const Dual<2> area) {
            return sum + area.value * float2(kind.body.hardness > 0.0F ? kind.body.hardness : matrix, 1.0F);
        });
        return sizes.count > 0U ? metal::mix(matrix, safe_div(total.x, total.y, matrix), packing.volume) : matrix;
    }

    auto mineral(const uint element, const float halvings = 0.0F) const -> uint {
        const float peak = greatest_fining();
        const auto sooner = [&](const uint index, const float2 held) {
            const uint name = parts.first[index].name;
            const float wait = -metal::log(unit_draws(element, packing.seed, 4U, name != 0U ? name : index + 1U).x) / weight(index, halvings, peak);
            return wait < held.x ? float2(wait, float(index)) : held;
        };
        return uint(fold(kinds(), float2(INFINITY, 0.0F), sooner).y);
    }

private:
    auto kinds() const -> Steps<material_particle_kinds> { return Steps<material_particle_kinds>(parts.count); }

    auto greatest_fining() const -> float {
        return fold(kinds(), -INFINITY, [&](const uint index, const float peak) {
            const auto& part = parts.first[index];
            return part.share > 0.0F ? metal::max(peak, part.fining) : peak;
        });
    }

    auto weight(const uint index, const float halvings, const float peak) const -> float {
        const auto& part = parts.first[index];
        return part.share > 0.0F ? part.share * metal::exp((part.fining - peak) * halvings) : 0.0F;
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto by_kind(const Packed::Fines areas, const State start, const Step step) const -> State {
        return by_reference([&]() __attribute__((always_inline)) -> State {
            const auto sizes = packing.grading.steps();
            const float apart = packing.grading.halvings(1U);
            const float peak = greatest_fining();
            const auto totals = fold(sizes, metal::array<float, material_packing_grades>{}, [&](const uint size, auto sums) {
                sums[size] = fold(kinds(), 0.0F, [&](const uint index, const float sum) { return sum + weight(index, apart * float(size), peak); });
                return sums;
            });
            return fold(kinds(), start, [&](const uint index, const thread State& held) __attribute__((always_inline)) {
                const Dual<2> area =
                    fold(sizes, Dual<2>(), [&](const uint size, const Dual<2> sum) { return sum + areas.shares[size].field() * safe_div(weight(index, apart * float(size), peak), totals[size]); });
                const material_particle_kind kind = parts.first[index].kind;
                return step(held, kind, area);
            });
        });
    }
#endif
} material_aggregate;

typedef struct ROLE(substance, 0.1F) material_mix {
    material_matrix matrix MEANING("Fines and binder, whose color its grains take unless they state one");
    material_aggregate aggregate MEANING("Sand, grit, grog or gravel in them, none for fines alone");
    material_exposure exposure MEANING("How deep the face was cut, and the fines brushed, washed or blasted from between the grains past the thickness of the skin");
#ifdef __METAL_VERSION__
    auto crest() const -> float { return metal::max(matrix.crest() - exposure.recess, 0.0F); }

    auto cast(const Surface_state& held, const Matrix_face& face = {}) const -> Surface_state;

    auto formed(const Surface_state& held, const Matrix_face& face = {}) const -> Surface_state;
#endif
    STAGE
} material_mix;

#ifdef __METAL_VERSION__

struct material_packing::Site {
    uint4 depths;
    float3 center;
    float breadth;
    uint grade;
    float alignment;
    float3 lean MEANING("Draws of its pole, its bearing and its turn around the pole");
    float setback = 0.0F;
    float pressed = 0.0F;

    auto mass() const -> float { return breadth * breadth * breadth; }
};

struct material_packing::Level {
    float3 slope = 0.0F;
    float value = INFINITY;
    float gain = 0.0F;
    float seat MEANING("Depth below the face it was asked at") = 0.0F;

    auto steepness() const -> float { return metal::sqrt(metal::length_squared(slope) + FLT_MIN); }

    auto distance() const -> float { return (value - 1.0F) / steepness(); }
};

struct material_packing::Profile {
    metal::float3x3 slope;
    float radial;
    float sum;
    float peak;
};

struct material_packing::Contact {
    Dual<3> skin;
    Dual<3> edge;
    Dual<3> tangent;
    Dual<3> magnitude;
};

struct material_packing::Particle {
    metal::float3x3 shape;
    float3 center;
    metal::float4x3 facets;
    float exponent;
    float extent;
    float steepest;

    static auto components(const float3 local) -> metal::float3x3 { return metal::float3x3(local, rising * local, falling * local); }

    auto profile(const metal::float3x3 along) const -> Profile {
#pragma METAL fp math_mode(fast)
        const float3 up = metal::select(-facets[0], facets[1], along[1] > 0.0F);
        const float3 down = metal::select(-facets[2], facets[3], along[2] > 0.0F);
        const float round = metal::sqrt(metal::length_squared(along[0]) + FLT_EPSILON * FLT_EPSILON);
        const float4 rise(up * along[1], round);
        const float3 fall = down * along[2];
        const float peak = metal::max3(round, metal::max3(rise.x, rise.y, rise.z), metal::max3(fall.x, fall.y, fall.z));
        const float inverse = 1.0F / peak;
        const float4 high = metal::fast::powr(rise * inverse, exponent - 1.0F);
        const float3 low = metal::fast::powr(fall * inverse, exponent - 1.0F);
        const float sum = (metal::dot(high, rise) + metal::dot(low, fall)) * inverse;
        const float radial = high.w / round;
        return {metal::float3x3(along[0] * radial, up * high.xyz, down * low), radial, sum, peak};
    }

    auto section(const float3 normal) const {
        const metal::float3x3 start = components(shape * -center);
        const metal::float3x3 axis = components(shape * normal);
        return [this, start, axis](const float depth) {
            const Profile point = profile(start - axis * depth);
            const float rate = metal::dot(point.slope[0], axis[0]) + metal::dot(point.slope[1], axis[1]) + metal::dot(point.slope[2], axis[2]);
            const float scale = metal::fast::powr(point.sum, 1.0F / exponent);
            return float3(point.peak * scale - 1.0F, rate * (scale / point.sum), rate);
        };
    }

    template <bool Bent = false>
    [[gnu::always_inline]] auto gauge(const float3 normal, const float depth) const {
#pragma METAL fp math_mode(fast)
        const metal::float3x3 along = components(shape * (-normal * depth - center));
        const Profile point = profile(along);
        const float scale = metal::fast::powr(point.sum, 1.0F / exponent);
        const float level = point.peak * scale;
        const float3 slope = point.slope[0] + point.slope[1] * rising + point.slope[2] * falling;
        const float gain = scale / point.sum;
        const float3 gradient = (slope * shape) * gain;
        if constexpr (Bent) {
            const auto squared = [](const metal::float3x3 axes, const float3 weight) { return metal::transpose(axes) * metal::float3x3(axes[0] * weight, axes[1] * weight, axes[2] * weight); };
            const auto flats_of = [&](const float3 a, const float3 b) { return squared(rising, a) + squared(falling, b); };
            const auto symmetric = [](const metal::float3x3 base, const float3 a, const float3 b, const float self) { return base + Dual<3>::outer(a, b) + Dual<3>::outer(b, a + b * self); };
            const float3 up = safe_div(point.slope[1], along[1]);
            const float3 down = safe_div(point.slope[2], along[2]);
            const float inverse = metal::rsqrt(metal::length_squared(along[0]) + FLT_EPSILON * FLT_EPSILON);
            const float3 radial = along[0] * inverse;
            const metal::float3x3 bulge = metal::float3x3(1.0F) * point.radial + Dual<3>::outer(radial, radial * (point.radial * (exponent - 2.0F)));
            const auto bend = flats_of(up, down) * (exponent - 1.0F) + bulge + Dual<3>::outer(slope, slope * ((1.0F - exponent) / (point.peak * point.sum)));
            const metal::float3x3 curvature = metal::transpose(shape) * bend * shape * gain;
            const auto directional = [&](const float3 direction) {
                const metal::float3x3 step = components(shape * direction);
                const float3 drift = step[0] * inverse;
                const float turn = metal::dot(radial, drift);
                const auto rounded = symmetric(metal::float3x3(turn), drift, radial, (exponent - 4.0F) * turn);
                const auto change = (rounded * point.radial + flats_of(up * safe_div(step[1], along[1]), down * safe_div(step[2], along[2])) * (exponent - 1.0F)) * ((exponent - 2.0F) * gain);
                const float rate = metal::dot(gradient, direction);
                const float3 tilted = curvature * direction;
                const auto product = symmetric(curvature * rate, tilted, gradient, (exponent - 2.0F) * rate / level);
                return Dual<3>{rate, tilted, metal::transpose(shape) * change * shape - product * ((exponent - 1.0F) / level)};
            };
            const Dual<3> skin(level, gradient, curvature);
            const float magnitude = metal::sqrt(metal::length_squared(gradient) + FLT_MIN);
            const Dual<3> outward = directional(gradient / magnitude);
            const auto turning = curvature * curvature - Dual<3>::outer(outward.slope, outward.slope);
            const Dual<3> scale_at_face(magnitude, outward.slope, outward.curvature + turning * (1.0F / magnitude));
            return Contact{skin, (skin - 1.0F) / scale_at_face, directional(normal), scale_at_face};
        } else {
            return Level{gradient, level, gain, depth};
        }
    }

    auto closest(const float3 normal, const float depth, const float margin) const -> Level {
        const float3 start = shape * -center;
        const float3 axis = shape * normal;
        const float middle = depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, axis), metal::length_squared(axis)), 0.0F, depth) : 0.0F;
        const float threshold = 1.0F + margin * steepest;
        const float reach = threshold * extent;
        const Level clear{.seat = middle};
        const auto projected = [&] {
            const Level initial = gauge(normal, middle);
            const float rate = metal::dot(initial.slope, normal);
            const float lower = -metal::dot(initial.slope, center) - metal::max(rate * depth, 0.0F);
            const float limit = rate > 0.0F ? depth : 0.0F;
            const auto refined = [&]() __attribute__((always_inline)) {
                const auto across = section(normal);
                const float2 end(limit, across(limit).z);
                const float2 first(middle, rate / initial.gain);
                const float4 span = fold(
                    Steps<7U>(),
                    rate > 0.0F ? float4(first, end) : float4(end, first),
                    [&](const uint, const float4 held) {
                        const float between = 0.5F * (held.x + held.z);
                        const float2 point(between, across(between).z);
                        return point.y > 0.0F ? float4(point, held.zw) : float4(held.xy, point);
                    },
                    [](const float4 held) { return held.y > 0.0F && held.w < 0.0F; });
                return gauge(normal, span.y <= 0.0F ? span.x : span.w >= 0.0F ? span.z : metal::mix(span.x, span.z, span.y / (span.y - span.w)));
            };
            return limit == middle || rate == 0.0F ? initial : lower > threshold ? clear : refined();
        };
        return metal::length_squared(start - middle * axis) > reach * reach ? clear : projected();
    }

    auto crossing(const float3 normal, const float from, const float until, const float inset) const -> float {
        const auto across = section(normal);
        const auto refined = [&](const uint, const float2 held) {
            const float2 level = across(held.x).xy;
            return float2(metal::clamp(held.x + safe_div(level.x - inset, level.y), metal::min(from, until), metal::max(from, until)), held.x);
        };
        return fold(Steps<6U>(), float2(from, INFINITY), refined, [](const float2 held) { return held.x != held.y; }).x;
    }
};

struct material_packing::Shape {
    metal::float3x3 frame;
    metal::float3x3 turned MEANING("Axes its faces are cut along, in that frame");
    metal::float4x3 facets MEANING("How much nearer the middle each face was cut");
    float3 radii;
    float exponent;
    float swell;
    float extent;
    float height MEANING("Of its highest point over its middle, along the normal it was shaped for");

    static auto oriented(const float3 draw, const float alignment) -> metal::float3x3 {
        const float side = 2.0F * draw.x - 1.0F;
        const float cosine = metal::copysign(metal::mix(metal::abs(side), 1.0F, alignment), side);
        const float3 pole = graphics::shading::cap_direction(bearing(math_tau * draw.y), 1.0F - cosine);
        const float3 aside = graphics::shading::orthogonal_tangent(pole);
        const float3 across = metal::cross(pole, aside);
        const float2 turn = bearing(math_tau * draw.z);
        return metal::float3x3(aside * turn.x + across * turn.y, across * turn.x - aside * turn.y, pole);
    }

    MEANING("Farthest its whole body reaches along a way, none of its faces cut") auto reach(const float3 way) const -> float { return extent * metal::length(radii * (way * frame)); }

    [[gnu::always_inline]] auto formed(const Site site) const -> Particle {
        const float3 scale = 1.0F / (radii * swell);
        const metal::float3x3 axes(frame[0] * scale.x, frame[1] * scale.y, frame[2] * scale.z);
        const float3 high = metal::max(metal::max(facets[0], facets[1]), metal::max(facets[2], facets[3]));
        const float steepest = scale.z * metal::powr(3.0F, 1.0F / exponent) * metal::max3(high.x, high.y, high.z);
        return {metal::transpose(axes * turned), site.center, facets, exponent, extent / swell, steepest};
    }
};

template <typename Value>
struct material_packing::Cover {
    Value share;
    Value climb;
    Value groove;

    static auto offset(const Value& edge, const float width) -> Value {
        const float distance = primal(edge);
        return metal::abs(distance) < 0.5F * width ? edge / width : Value(0.5F * metal::sign(distance));
    }

    static auto area(const Value& edge, const float width, const Value& retained) -> Value {
        using metal::smoothstep;
        return smoothstep(-0.5F, 0.5F, -offset(edge, width)) * retained;
    }

    static auto centroid(const Value& edge, const float width) -> Value {
        const Value outside = 0.5F + offset(edge, width);
        return 1.5F * width * outside * outside / (1.0F + 2.0F * outside);
    }

    auto prominence(const Value& height, const Value& host, const float kept) const -> Value {
        using metal::mix;
        return kept * (mix(climb, height - host, share) - groove);
    }

    [[gnu::always_inline]] static auto over(const Value& edge, const float width, const Value& retained, const Value& loose, const Value& crack, const float fillet, const Value& depth) -> Cover {
        using metal::max, metal::min, metal::saturate;
        const Value rise = saturate(1.0F - max(edge, 0.0F) * safe_div(1.0F, fillet));
        const Value bead = min(rise * (fillet * rise) * (1.0F - loose), depth);
        return {area(edge, width, retained), bead * retained, 2.0F * max(min(edge, crack - edge), 0.0F) * retained};
    }
};

struct material_packing::Grade {
    material_grading::Sizes sizes;
    float2 inverse_cubes;
    float pitch;
    float occupancy;
    float rise;
    float girth;
    float longest;
    float film;
    float strayed MEANING("Farthest one of them moves to make room for those beside it, 0 where they stay as they fell");
    uint index;
    uint field;
    float load MEANING("Volume they would fill in the room coarser ones leave, were none to lie inside another");
    float filling MEANING("Volume they do fill there");

    auto half_length(const float size) const -> float { return 0.5F * size * longest; }

    MEANING("Width of the one drawn at this rank, the lowest the largest, so a lower limit makes none larger") auto size(const float draw, const float limit) const -> float {
        return draw < limit ? metal::powr(metal::mix(inverse_cubes.y, inverse_cubes.x, draw / limit), -1.0F / 3.0F) : 0.0F;
    }
};

struct material_packing::Window {
    Grade grade;
    float3 normal;
    float depth;
    Lattice<3> origin;
    Surface_location at;
    float behind;
    float raised MEANING("Height over that plane from which those that came up to it were gathered");
    float margin;
    float proud;

    auto words(const int3 cell, const uint field) const -> uint4 { return pcg(uint4(as_type<uint3>(origin.neighbor(cell)), field)); }

    auto relative(const float3 place) const -> float3 { return (place - origin.local) * grade.pitch; }

    MEANING("Way to a middle from the nearest place of a column between a height and a depth") auto offset(const float3 center, const float lift, const float open) const -> float3 {
        return center + normal * metal::clamp(-metal::dot(center, normal), -lift, open);
    }

    template <typename T>
    static auto cycled(const metal::vec<T, 3> held, const int by) -> metal::vec<T, 3> {
        return lanes_of<3, T>([&](const int lane) { return held[(lane + by) % 3]; });
    }

    template <typename Rich>
    auto chance(const material_packing& stock, const float3 center, const Rich rich) const -> float {
        const float buried = behind - metal::dot(center, normal);
        const auto gathered = [&] {
            const Surface_location middle = at.shifted(center).widened(0.0F);
            return grade.occupancy * stock.clustering.accepted(middle, grade.sizes.coarse, stock.seed) * rich(middle).value
                   * (1.0F + (grade.rise - 1.0F) * stock.rolled.fading(buried, grade.sizes.halvings));
        };
        return buried > -raised && (stock.layer <= 0.0F || buried < stock.layer) ? gathered() : 0.0F;
    }

    auto yielded(const int3 cell, const float3 center, const float size, const float limit) const -> float3 {
        const auto cubed = [](const float width) { return width * width * width; };
        const float3 push = neighborhood<3>(float3(0.0F), [&](const float3 sum, const int3 step) {
            const int3 beside = cell + step;
            const float4 draw = unit_draws(words(beside, grade.field));
            const float other = grade.size(draw.w, limit);
            const float3 apart = center - relative(float3(beside) + draw.xyz);
            const float distance = metal::length(apart);
            const float overlap = 0.5F * grade.girth * (size + other) + grade.film - distance;
            return other * distance > 0.0F && overlap > 0.0F ? sum + apart * (overlap / distance * cubed(other) / (cubed(size) + cubed(other))) : sum;
        });
        return center + push * metal::min(safe_div(grade.strayed, metal::length(push), 1.0F), 1.0F);
    }

    template <typename State, typename Rich, typename Sight, typename Step>
    MEANING("Those a column meets, one layer of cells after another from the top down to the depth still in sight past what was met") auto through(
        const material_packing& stock, const State initial, const Rich rich, const Sight sight, const Step step) const -> State;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPE]

[[gnu::always_inline]] inline auto material_packing::shaped(const Site site, const float3 normal) const -> Shape {
    return by_reference([&]() __attribute__((always_inline)) -> Shape {
        constexpr float beside = 0.4472136F;
        const uint4 chances = pcg(site.depths + 1U);
        const float4 form = unit_draws(pcg(site.depths));
        const float3 drawn = shape.proportions(float3(form.xy, unit_draws(chances).w));
        const auto span = [&](const uint depths, const uint draws) {
            const float4 cut = shape.facets + shape.facets_spread * (2.0F * metal::unpack_unorm4x8_to_float(depths) - 1.0F);
            const float4 chosen = metal::select(float4(0.0F), cut, metal::unpack_unorm4x8_to_float(draws) < shape.breakage);
            return 1.0F / metal::clamp(1.0F - chosen, 0.01F, 1.0F);
        };
        const auto cuts = [&] { return metal::transpose(metal::float3x4(span(site.depths.x, chances.x), span(site.depths.y, chances.y), span(site.depths.z, chances.z))); };
        const float exponent = corner_exponent(drawn.z);
        const float swell = facet_growth() * facet_swell(exponent);
        const float extent = swell * facet_extent(exponent);
        const metal::float3x3 frame = Shape::oriented(site.lean, site.alignment);
        const metal::float3x3 turned = Shape::oriented(form.zwx, 0.0F);
        const metal::float4x3 facets = shape.breakage > 0.0F ? cuts() : metal::float4x3(float3(1.0F), float3(1.0F), float3(1.0F), float3(1.0F));
        const float3 radii = site.breadth * float3(1.0F / drawn.x, 1.0F, drawn.y);
        const float3 axis = normal * frame;
        const metal::float3x3 facing = Particle::components((radii * swell * axis) * turned);
        const float3 rises = metal::abs(facing[1]);
        const float3 falls = metal::abs(facing[2]);
        const auto total = [](const float3 held) { return held.x + held.y + held.z; };
        const auto pair = [&](const float3 held) { return total(held) - metal::min3(held.x, held.y, held.z); };
        const float nearest =
            metal::max(metal::max(total(rises), total(falls)), metal::max(pair(rises) + metal::max3(falls.x, falls.y, falls.z), metal::max3(rises.x, rises.y, rises.z) + pair(falls)));
        const float shared = nearest * beside / (1.0F + 2.0F * beside);
        const auto face = [&](const int group, const float3 magnitude, const float3 side) {
            return total(metal::max(magnitude - shared, 0.0F) / metal::select(facets[2 * group], facets[2 * group + 1], side > 0.0F));
        };
        return {frame, turned, facets, radii, exponent, swell, extent, metal::min(extent * metal::length(radii * axis), (face(0, rises, facing[1]) + face(1, falls, facing[2])) / (1.0F - beside))};
    });
}

// --- [GRADES]

[[gnu::always_inline]] inline auto material_packing::graded(const float richest) const -> metal::array<Grade, material_packing_grades> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<Grade, material_packing_grades> {
        struct Loaded {
            metal::array<Grade, material_packing_grades> grades;
            float2 volume = 0.0F;
            float2 surface = 0.0F;
        };

        constexpr float parting = 5.0F;
        constexpr float most_swollen = 1.018F;
        const float3 usual = shape.proportions(0.5F);
        const float3 least = shape.proportions(0.0F);
        const float coated = coat();
        const float slenderness = usual.y / usual.x;
        const float girth = metal::powr(slenderness, 1.0F / 3.0F);
        const float parted = 0.5F + 1.7F * metal::saturate(1.0F - slenderness);
        const float thinned = metal::log(1.0F + safe_div(1.0F, 2.0F * parting * coated, FLT_MAX));
        const float fullest = thinned * (1.0F - metal::log(1.0F + thinned) / (2.0F + thinned));
        const float whole = metal::min(safe_div(volume, shape.solidity()), crowding);
        const float2 poured = whole * float2(1.0F, rolled.reach > 0.0F ? metal::min(rolled.content, safe_div(crowding, whole, 1.0F)) : 1.0F);
        const float body = M_PI_F / 6.0F * slenderness;
        const float even = safe_div(1.0F, clustering.ceiling() * richest);
        const float longest = facet_growth() * most_swollen * corners_left() / least.x;
        const auto loaded = [&](const uint index, const Loaded& held) __attribute__((always_inline)) {
            const material_grading::Sizes sizes = grading.step(index);
            const float2 share = poured * sizes.share;
            const float2 open = metal::max(1.0F - held.volume - 2.0F * coated * sizes.coarse * held.surface, 1.0F - crowding);
            const float2 wanted = share / open;
            const bool yields = wanted.x > 0.3F;
            const float2 loads = fold(Steps<3U>(), float2(0.0F), [&](const uint, const float2 load) {
                const float2 filled = metal::min(wanted + (yields ? 0.5F : 1.0F) * parting * coated * load * load, crowding);
                return yields ? filled * (1.0F + parted * filled * filled * filled) : metal::min(safe_div(-log1p(-filled * filled), filled), fullest);
            });
            const float rise = safe_div(loads.y, loads.x, 1.0F);
            const float occupancy = 1.0F / metal::max(rise, 1.0F);
            const float2 ends(sizes.fine, sizes.coarse);
            const float2 cubes = ends * ends * ends;
            const float2 inverse = safe_div(float2(1.0F), cubes);
            const float solid = body * safe_div(3.0F * metal::log(metal::max(safe_div(ends.y, ends.x, 1.0F), 1.0F)), inverse.x - inverse.y, cubes.y);
            const float pitch = metal::powr(solid * occupancy * even / metal::max(loads.x, 0x1p-40F), 1.0F / 3.0F);
            auto next = held.grades;
            next[index] = {sizes, inverse, pitch, occupancy, rise, girth, longest, coated * sizes.coarse, yields ? 0.3F * pitch : 0.0F, index, branch(seed, index), loads.x, wanted.x};
            return Loaded{next, held.volume + share, held.surface + safe_div(share, float2(sizes.coarse))};
        };
        return fold(grading.steps(), Loaded{}, loaded).grades;
    });
}

// --- [PLACEMENT]

template <typename State, typename Rich, typename Sight, typename Step>
[[gnu::always_inline]] inline auto material_packing::Window::through(const material_packing& stock, const State initial, const Rich rich, const Sight sight, const Step step) const -> State {
    return by_reference([&]() __attribute__((always_inline)) -> State {
        struct Row {
            int3 first;
            uint count;
            float top MEANING("Height of the highest place in its layer a middle can lie at") = INFINITY;
        };

        const float farthest = grade.half_length(grade.sizes.coarse);
        const float strays = grade.strayed + margin;
        const float reach = farthest + strays;
        const float standing = stock.standing(normal);
        const float under = (1.0F - proud) * standing * farthest + strays;
        const float gathered = behind + raised;
        const float lift = metal::clamp(gathered, 0.0F, behind < reach + farthest + grade.film ? reach + grade.film + raised : proud * farthest);
        const float highest = metal::min(gathered, lift + standing * farthest + strays);
        const auto seen = [&](const auto& held) { return metal::min(depth, sight(held)); };
        const float deepest = seen(initial);
        const float lowest = metal::max(-deepest - under, stock.layer > 0.0F ? behind - stock.layer : -INFINITY);

        const int axis = highest_lane(metal::abs(normal));
        const float3 way = cycled(normal, axis + 1);
        const float3 from = cycled(origin.local, axis + 1);
        const float3 top = from + way * (lift / grade.pitch);
        const float travel = (deepest + lift) / grade.pitch;
        const float rate = safe_div(1.0F, way.z);
        const float tilt = metal::sqrt(metal::fdim(1.0F, way.z * way.z));
        const float radius = reach / grade.pitch;
        const float extent = radius + M_SQRT1_2_F;
        const float squared = extent * extent;
        const float transverse = metal::length_squared(way.yz);
        const float inverse = safe_div(1.0F, transverse);
        const float2 ends(top.z, top.z - way.z * travel);
        const float2 caps = from.z + way.z * (float2(highest, lowest) / grade.pitch);
        const int first = int(metal::floor(metal::max(metal::min(ends.x, ends.y) - radius, metal::min(caps.x, caps.y) - radius * tilt)));
        const int last = int(metal::floor(metal::min(metal::max(ends.x, ends.y) + radius, metal::max(caps.x, caps.y) + radius * tilt)));
        const float aside = extent * metal::length(float2(1.0F, way.y * rate));
        const uint rows = uint(2.0F * aside) + 1U;
        const auto opened = [&](const uint index) {
            const int below = int(index / rows);
            const int slab = way.z > 0.0F ? last - below : first + below;
            const float passing = from.y + (float(slab) + 0.5F - from.z) * way.y * rate;
            const int2 row(int(metal::ceil(passing - aside - 0.5F)) + int(index % rows), slab);
            const float2 offset = float2(row) + 0.5F - top.yz;
            const float along = -metal::dot(offset, way.yz);
            const float nearest = metal::clamp(along * inverse, 0.0F, travel);
            const auto crossed = [&] {
                constexpr float2 side(-1.0F, 1.0F);
                const float across = wedge(offset, way.yz);
                const float root = metal::sqrt(metal::max(0.0F, transverse * squared - across * across));
                const float2 depths = metal::clamp((along - side * (way.x * root)) * inverse, 0.0F, travel);
                const float2 y = offset.x + way.y * depths;
                const float2 z = offset.y + way.z * depths;
                return int2(metal::floor(top.x - way.x * depths + side * metal::sqrt(metal::max(0.0F, squared - y * y - z * z))));
            };
            const int2 span = metal::length_squared(offset + way.yz * nearest) <= squared ? crossed() : int2(0, -1);
            const float height = (float(slab + int(way.z > 0.0F)) - from.z) * rate * grade.pitch + reach * tilt * metal::abs(rate);
            return Row{int3(span.x, row), uint(metal::max(span.y - span.x + 1, 0)), height};
        };
        const float diagonal = 0.5F * metal::length(float3(grade.pitch));
        const auto meets = [&](const float3 center, const float length, const float slack, const float open) {
            const float room = length + slack;
            const float height = metal::dot(center, normal);
            const float tall = standing * length;
            return height + (1.0F - proud) * tall + slack > -open && height - tall - slack < lift && metal::length_squared(offset(center, lift, open)) < room * room;
        };
        const auto visit = [&](const Row row, const uint index, const State& held) __attribute__((always_inline)) {
            const int3 cell = cycled(row.first + int3(int(index), 0, 0), 2 - axis);
            const float3 middle = relative(float3(cell) + 0.5F);
            const float open = seen(held);
            const auto sampled = [&]() __attribute__((always_inline)) {
                const float4 draw = unit_draws(words(cell, grade.field));
                const float3 center = relative(float3(cell) + draw.xyz);
                const auto sized = [&]() __attribute__((always_inline)) {
                    const float limit = chance(stock, center, rich);
                    const float size = grade.size(draw.w, limit);
                    const auto stood = [&]() __attribute__((always_inline)) {
                        const uint4 depths = words(cell, ~grade.field);
                        const float3 own = unit_draws(depths.w, 3U).xyz;
                        const float3 lean = lanes_of<3, float>([&](const int lane) { return stock.clustering.alike(own[lane], at.shifted(center), branch(stock.seed, 64U + uint(lane))); });
                        const float lie = metal::mix(stock.alignment, stock.rolled.alignment, stock.rolled.fading(behind - metal::dot(center, normal), grade.sizes.halvings));
                        const Site drawn{depths, center, 0.5F * size, grade.index, lie, lean};
                        const Shape form = stock.shaped(drawn, normal);
                        const auto rested = [&](const float3 place) {
                            const float beyond = metal::dot(place, normal) - behind + form.height + grade.film;
                            const float cover = metal::mix(metal::max(beyond, 0.0F), form.height, proud);
                            return with<&Site::center, &Site::setback, &Site::pressed>(drawn, place - normal * cover, cover, beyond > 0.0F ? 1.0F - proud : 0.0F);
                        };
                        const auto touching = [&](const Site site, const float slack) {
                            const float3 delta = offset(site.center, 0.0F, open);
                            const float distance = metal::length_squared(delta);
                            return distance <= form.reach(delta) + metal::sqrt(distance) * slack;
                        };
                        const Site base_site = rested(center);
                        const auto settled = [&]() __attribute__((always_inline)) {
                            const Site site = rested(yielded(cell, center, size, limit));
                            return touching(site, margin) ? step(held, site, form) : held;
                        };
                        return touching(base_site, strays) ? (grade.strayed > 0.0F ? settled() : step(held, base_site, form)) : held;
                    };
                    return size > 0.0F && meets(center, grade.half_length(size), strays, open) ? stood() : held;
                };
                return meets(center, grade.half_length(grade.size(draw.w, 1.0F)), strays, open) ? sized() : held;
            };
            return metal::dot(middle, normal) < highest + diagonal && meets(middle, farthest, strays + diagonal, open) ? sampled() : held;
        };
        const auto reaching = [&](const thread Row& row, const thread State& held) { return row.top > -seen(held) - under; };
        return fold_groups(Steps<most_visits>(), uint(metal::max(last - first + 1, 0)) * rows, initial, opened, visit, reaching);
    });
}

// --- [EXPOSURE]

template <bool Clear, typename Rich, typename... Around>
[[gnu::always_inline]] inline auto material_packing::met(const Surface_location& at, const Particle_exposure& wash, const Rich rich, const float richest, const Around... around) const
    -> metal::conditional_t<Clear, Embedded_body, Packed> {
    return by_reference<!Clear>([&]() __attribute__((always_inline)) -> metal::conditional_t<Clear, Embedded_body, Packed> {
        struct Hit {
            Site site;
            float distance = INFINITY;
            float order = INFINITY;
            float seat = 0.0F;
            float top = 0.0F;
            bool attached = true;
            bool filtered = false;
        };

        struct Seen {
            Hit first;
            Hit runner_up;
            Hit coarser;
            Dual<2> support = FLT_MAX;
        };

        constexpr float standing_height = 0.1875F;
        constexpr float deepest_shade = 0.4F;
        constexpr uint sight_layers = 8U;
        constexpr float jutting = 0.75F;
        constexpr float standing_out = 1.8F;
        const material_packing bed = laid();
        const material_exposure exposure = wash.settings;
        const float debonding = exposure.debonding;
        const float coarsest = grading.coarsest();
        const float stand = debonding > 0.0F ? 0.5F * coarsest : 0.0F;
        const Dual<2> level = wash.level + stand;
        const Dual<2> depth = wash.depth + stand;
        const float3 normal = at.normal();
        const Dual<2> pixel = at.pixel();
        const Dual<2> half_pixel = 0.5F * pixel;
        const auto location = [&](const Dual<2>& elevation) { return at.moved(normal, elevation); };
        const Surface_location cut = location(level);
        const Dual<2> losing = wash.losing(at);
        const Dual<2> opened = max(depth, 0.0F);
        const Dual<2> washed = opened.value > metal::min(film, coarsest) ? opened : Dual<2>();
        const float base = washed.value;
        const bool flat = base == 0.0F;
        const Dual<2> removed = exposure.cut - level;
        const Dual<2> entered = removed + opened;
        const auto grades = bed.graded(richest);
        const auto fillet = [&](const Grade& grains) { return metal::min(exposure.fillet, 0.5F * grains.sizes.coarse); };
        const auto resolved = [&](const Grade& grains) { return frequency_clamp(pixel / grains.sizes.coarse); };
        const auto each_grade = [&](const auto start, const auto step, const auto... continuing) __attribute__((always_inline)) {
            return fold(
                grading.steps(),
                start,
                [&](const uint index, const auto& held) __attribute__((always_inline)) { return grades[index].pitch > 0.0F && bed.volume > 0.0F ? step(grades[index], held) : held; },
                continuing...);
        };

        // --- [UNSEEN]

        struct Sightline {
            metal::array<float3, sight_layers> depths MEANING("Mean depth of the outlines a line of sight ends on in each layer");
            metal::array<float3, sight_layers> ended MEANING("Share of the lines that end there, over the outlines in a meter");
            float3 clear MEANING("Share that comes down to the binder") = 1.0F;
        };

        struct Reached {
            float3 area;
            float3 depth;
        };

        struct Revealed {
            Packed::Fines fines;
            float3 area;
            float3 relief;
            float narrow = 0.0F;
            float section = 0.0F;
            float power = 0.0F;
            float shade = 0.0F;
        };

        const auto neighboring = [](const Dual<2>& held) { return held.value + float3(0.0F, held.slope); };
        const auto differenced = [](const float3 held) { return Dual<2>(held.x, held.yz - held.x); };
        const Dual<2> content = min(clustering.crowd(cut, seed).enriched(rich(cut)).content, safe_div(crowding, bed.volume, 1.0F));
        const bool sorted = sorting.stated();
        const auto enrichment = [&](const auto rate, const auto zero) {
            const auto total = each_grade(zero, [&](const Grade& grains, const auto sum) { return sum + grains.sizes.share * metal::exp(rate * grains.sizes.halvings); });
            return safe_div(zero + 1.0F, total);
        };
        const float3 bias = sorted ? metal::clamp(neighboring(sorting(cut)), -1.0F, 1.0F) : float3(0.0F);
        const float3 amount = neighboring(content) * (sorted ? enrichment(bias, float3(0.0F)) : float3(1.0F));
        const float3 under = neighboring(removed);
        const float3 drop = metal::max(neighboring(depth), 0.0F);
        const float3 bare = metal::max(neighboring(wash.depth), 0.0F);

        const float3 usual = shape.proportions(0.5F);
        const float lying = metal::mix(bed.alignment, bed.rolled.alignment, bed.rolled.fading(removed.value, 0.0F));
        const float facing = normal.z * normal.z;
        const float polar = (1.0F + lying * (1.0F + lying)) / 3.0F;
        const float poles = (1.0F + lying * (1.0F + lying * (1.0F + lying * (1.0F + lying)))) / 5.0F;
        const float upright = metal::mix(0.5F * (1.0F - polar), polar, facing);
        const float steep = facing * facing * poles + (1.0F - facing) * (3.0F * facing * (polar - poles) + 0.375F * (1.0F - facing) * (1.0F - 2.0F * polar + poles));
        const float thin = usual.y * usual.y;
        const float slender = 1.0F / (usual.x * usual.x);
        const float broad = 0.5F * (1.0F + slender);
        const float tall = metal::sqrt(metal::mix(broad, thin, upright));
        const float shadow = metal::sqrt(metal::mix(thin * broad, slender, upright));
        const float leaning = tall * tall / shadow;
        const auto unlike = [](const float ratio) { return ratio * ratio + 1.0F / (ratio * ratio) - 2.0F; };
        const float askew = metal::sqrt(1.0F + 0.5F * (upright - steep) * (unlike(usual.x * usual.y) + unlike(usual.y)) + 0.125F * (1.0F - 2.0F * upright + steep) * unlike(usual.x));
        const float chipped = shape.breakage * shape.facets * shape.facets * (1.0F - usual.z);
        const float outlined = 1.5F * shadow * usual.x / usual.y * (1.0F + jutting * chipped);
        const float slowness = (3.0F * askew * (1.0F + standing_out * chipped) - 2.0F) * 1.5F / (tall * outlined);

        const float spread = metal::max(exposure.proud, 0.01F);
        const float recess = metal::min(exposure.recess, coarsest);
        const float settling = metal::select(0.0F, effort, placing == material_placing_vibrated) - metal::select(0.0F, effort, placing == material_placing_shaken);
        const auto sinking = [&](const material_grading::Sizes& sizes) {
            const float size = coarsest * metal::exp2(-sizes.halvings);
            return metal::max(size * settling / 30.0F, -size) + exposure.proud * metal::fdim(recess, sizes.coarse);
        };
        const auto portion = [&](const Grade& grains, const float3 below) {
            const float covered = metal::max(sinking(grains.sizes), 0.0F) + (1.0F - exposure.proud) * grains.film;
            return (under + below - covered) / (tall * grains.sizes.diameter());
        };
        const float3 thickness = drop / float(sight_layers);
        const auto staggered = [&](const Grade& grains, const auto law, const float3 share) {
            const float pressed = grains.film / (tall * grains.sizes.diameter());
            const float3 within = law(share - (0.5F + pressed) * spread);
            return within + (law(share) - within) / spread;
        };
        const auto sectioned = [](const float3 share) { return metal::smoothstep(float3(0.0F), float3(1.0F), share); };
        const auto rimmed = [&](const float3 middle, const float3 span) {
            const float3 lower = (middle - 0.5F * span) / slowness;
            const float3 upper = (middle + 0.5F * span) / slowness;
            const float3 first = metal::clamp(lower, 0.0F, 0.5F);
            const float3 last = metal::clamp(upper, 0.0F, 0.5F);
            const float3 mean = 2.0F * (first + last) - (4.0F / 3.0F) * (first * first + first * last + last * last);
            const float3 inside = metal::saturate(safe_div(middle, span) + 0.5F);
            const float3 tail = metal::saturate(safe_div(middle - 0.5F * slowness, span) + 0.5F);
            return metal::select(mean, mean * (inside - tail) + tail, span > 0.0F);
        };
        const auto number = [&](const material_grading::Sizes& sizes, const float3 below) {
            const float inverse = 1.0F / sizes.diameter();
            const float3 deep = under + below;
            const float3 gathered = 1.0F - metal::exp(metal::max(deep, 0.0F) * -inverse) * (metal::min(sinking(sizes), 0.0F) * inverse);
            const float3 bedded = layer > 0.0F ? metal::saturate((layer - deep) * inverse + 0.5F) : float3(1.0F);
            const float3 local = sorted ? amount * metal::exp(bias * sizes.halvings) : amount;
            return local * bedded * gathered * (1.0F + bed.rolled.fading(deep, sizes.halvings) * (bed.rolled.content - 1.0F));
        };
        const auto entering = [&](const Grade& grains, const float3 below) {
            const float3 share = portion(grains, below);
            const float3 filled = number(grains.sizes, below) * (grains.strayed > 0.0F ? metal::mix(grains.load, grains.filling, exposure.proud) : grains.load);
            const float3 crowded = filled / metal::max(1.0F - filled * sectioned(share), 1.0F - crowding);
            const float3 span = thickness / (tall * grains.sizes.diameter());
            return staggered(grains, [&](const float3 middle) { return rimmed(middle, span); }, share) * crowded * (outlined / grains.sizes.diameter());
        };
        const auto opening = [&](const Grade& grains) { return staggered(grains, sectioned, portion(grains, float3(0.0F))) * number(grains.sizes, float3(0.0F)) * (bed.volume * grains.sizes.share); };

        const bool blurred = each_grade(false, [&](const Grade& grains, const bool held) { return held || resolved(grains).value < 1.0F; });
        const Steps<sight_layers> layers(blurred && !flat ? sight_layers : 0U);
        const auto descended = [&](const uint index, const Sightline& held) __attribute__((always_inline)) {
            const float3 below = thickness * (float(index) + 0.5F);
            const float3 run = each_grade(float3(0.0F), [&](const Grade& grains, const float3 so) { return so + entering(grains, below); }) * thickness;
            const float3 left = metal::exp(-run);
            const float3 mean = exprel(-run, left);
            Sightline next = held;
            next.depths[index] = thickness * (float(index) + metal::select(safe_div(mean - left, run * mean), float3(0.5F), run < 0.001F));
            next.ended[index] = held.clear * thickness * mean;
            next.clear = held.clear * left;
            return next;
        };
        const float3 started = blurred ? each_grade(float3(0.0F), [&](const Grade& grains, const float3 held) { return held + opening(grains); }) : float3(0.0F);
        const Sightline line = fold(layers, Sightline{.clear = metal::max(1.0F - started, 1.0F - crowding)}, descended);
        const auto bulging = [](const float rise) {
            const float left = 1.0F - metal::min(rise, 1.0F);
            return (1.0F - left * left) / (1.0F + left * left);
        };
        const auto unseen = [&](const Grade& grains, const Revealed& held) __attribute__((always_inline)) {
            const float size = grains.sizes.diameter();
            const float3 level_cut = opening(grains);
            const Reached reached = fold(layers, Reached{level_cut, float3(0.0F)}, [&](const uint index, const Reached so) {
                const float3 ended = entering(grains, thickness * (float(index) + 0.5F)) * line.ended[index];
                return Reached{so.area + ended, so.depth + ended * line.depths[index]};
            });
            const Dual<2> seen = resolved(grains);
            const float3 fine = reached.area * (1.0F - neighboring(seen));
            const float3 standing = metal::min(drop - reached.depth / metal::max(reached.area, FLT_MIN), bare);
            const float3 kept = metal::mix(standing, float3(size * standing_height), debonding);
            const float3 rise = metal::mix(kept, float3(-size * metal::mix(1.0F / 3.0F, standing_height, debonding)), neighboring(losing));
            const float uncovered = metal::clamp(entered.value - metal::max(sinking(grains.sizes), 0.0F), 0.0F, bare.x);
            const float bared = metal::mix((2.0F - exposure.proud) * uncovered / (tall * size), 2.0F * standing_height, debonding);
            const float domed = reached.area.x - level_cut.x * (1.0F - debonding);
            return Revealed{
                held.fines.holding(grains.index, differenced(fine)),
                held.area + fine,
                held.relief + fine * rise,
                held.narrow + fine.x / size,
                held.section + fine.x * size * size,
                held.power + leaning * (1.0F - seen.value * seen.value) * (domed * bulging(bared) + reached.area.x * losing.value * bulging(losing.value)),
                held.shade - (1.0F - seen.value) * domed * expm1(-3.0F * bared)
            };
        };
        const Revealed revealed = blurred ? each_grade(Revealed{}, unseen) : Revealed{};
        const float3 available = metal::max(line.clear + revealed.area, FLT_MIN);
        const bool veiled = revealed.area.x > 0.0F;
        const float diameter = metal::sqrt((M_PI_F / 5.0F) * safe_div(revealed.section, revealed.area.x));
        const Dual<2> scatter = grain_deviation(cut, diameter, 0.0F, 0.0F, branch(seed, material_packing_grades));
        const auto porosity = [&] {
            const float3 filled = metal::max(1.0F + metal::sqrt(safe_div(1.0F - bed.volume, bed.volume)) * neighboring(scatter), 0.0F);
            return differenced(metal::min(filled, available / metal::max(revealed.area, FLT_MIN)));
        };
        const Dual<2> density = veiled ? porosity() : Dual<2>(1.0F);
        const float power = revealed.power * density.value;
        const Dual<2> granular = scatter * (diameter * metal::sqrt(metal::max(power, 0.0F) / 12.0F));
        const Dual<2> binder = grain_height(at, granular, power) + (veiled ? density * differenced(revealed.relief / available) : Dual<2>()) - depth;
        const Dual<2> fines = veiled ? saturate(density * differenced(revealed.area / available)) : Dual<2>();

        // --- [BODIES]

        struct Placement {
            Dual<2> plane;
            Dual<2> center;
        };

        struct Grip {
            float kept = 1.0F;
            float loose = 0.0F;
            bool split = false;
        };

        const bool loosening = exposure.pullout.stated() || wash.hold.value + exposure.hold_spread + exposure.loosening + debonding > 0.0F;
        const metal::float2x3 pixels = reciprocal_steps(at);
        const auto middle = [&](const Dual<2>& field, const float3 center) { return field.value + metal::dot(field.slope, center * pixels); };
        const auto setting = [&](const Site site) __attribute__((always_inline)) -> Particle_exposure {
            if constexpr (!Clear && sizeof...(Around) > 0U) {
                const Surface_location beside = at.shifted(site.center - normal * metal::dot(site.center, normal));
                return (..., around(beside.widened(metal::max(safe_div(2.0F * site.breadth, at.footprint()), 1.0F))));
            } else {
                return {exposure, middle(wash.depth, site.center), middle(wash.hold, site.center), wash.level.value};
            }
        };
        const auto seating = [&](const Site site) { return seat_depth * site.breadth * grades[site.grade].girth + grades[site.grade].film; };
        const auto summit = [&](const Site site, const Shape& form) { return metal::min(0.0F, metal::dot(site.center, normal) + form.height); };
        const auto placement = [&](const Site site) {
            const float above = metal::dot(site.center, normal);
            const Dual<2> offset = with<&Dual<2>::value>(at.along(-normal), above);
            const Dual<2> plane = site.setback > 0.0F ? level + offset.mapped(site.setback, site.pressed) : level;
            return Placement{plane, (offset - plane).mapped(above, 1.0F)};
        };
        const auto on_face = [&](const Dual<3>& field, const Dual<2>& elevation) { return along(field, location(elevation)); };
        const auto edge_at = [&](const Particle& grain, const float below, const Dual<2>& elevation) __attribute__((noinline)) { return on_face(grain.gauge<true>(normal, below).edge, elevation); };
        const auto crossing = [&](const Dual<3>& skin, const Dual<2>& plane, const float below, const Dual<2> inset) {
            const float rate = safe_div(-1.0F, metal::dot(skin.slope, normal));
            const float2 rise = (location(plane - below).differential(skin.slope) - inset.slope) * rate;
            const auto bend = on_face(skin, plane + Dual<2>(-below, rise)).curvature;
            return Dual<2>(-below, rise, (bend - inset.curvature) * rate);
        };
        const auto resting = [&](const Contact& section, const Dual<2>& plane, const float below) {
            return below == 0.0F ? Dual<2>() : below == base ? -washed : crossing(section.tangent, plane, below, 0.0F);
        };
        const auto projected = [&](const Contact& section, const Dual<2>& rise) { return metal::length(on_face(section.skin, rise).slope) / section.magnitude.value; };
        const auto centroid_shift = [&](const Contact& section, const Dual<2>& rise, const float width) {
            return Cover<Dual<2>>::centroid(on_face(section.edge, rise), width) * on_face(section.magnitude, rise);
        };
        const auto crest = [&](const Hit& hit, const Shape& form, const Particle& body) __attribute__((noinline)) {
            const Placement place = placement(hit.site);
            const auto shift = [&] {
                const Contact section = body.gauge<true>(normal, hit.seat);
                const Dual<2> rise = place.plane + resting(section, place.plane, hit.seat);
                return centroid_shift(section, rise, projected(section, rise));
            };
            return hit.top == -summit(hit.site, form) ? place.center + form.height : crossing(body.gauge<true>(normal, hit.top).skin, place.plane, hit.top, hit.filtered ? shift() : Dual<2>());
        };
        const auto grip = [&](const Site& site, const Placement& place, const float height, const Dual<2> support) {
            const float3 draw = unit_draws(site.depths.w, 1U).xyz;
            const bool split = debonding > 0.0F && draw.y >= debonding;
            const Particle_exposure own = setting(site);
            const float above = place.center.value + wash.level.value - own.level.value;
            const float propped = metal::min(metal::max(own.depth.value + stand, 0.0F), metal::max(middle(support, site.center) - seating(site), 0.0F));
            const float reach = safe_div(0.5F, height);
            const float threshold = exposure.pullout.stated() ? metal::saturate(exposure.pullout.mean(cut.point + site.center, metal::float2x2(0.0F))) : own.hold.value;
            const float needed = metal::max(threshold + exposure.hold_spread * (2.0F * draw.x - 1.0F), debonding > 0.0F ? 0.5F : -INFINITY);
            const float reserve = metal::saturate(0.5F - (above + propped) * reach) - needed;
            const float hidden_spread = sizeof...(Around) > 0U || exposure.pullout.stated() ? 0.0F : metal::sqrt(wash.hold.variance + (level.variance + opened.variance) * reach * reach);
            const bool held = hidden_spread > 0.0F ? draw.z < normal_survival(-reserve / hidden_spread) : reserve >= 0.0F;
            return Grip{float(split || held), split || exposure.loosening <= 0.0F ? 0.0F : metal::saturate(1.0F - reserve / exposure.loosening), split};
        };

        const auto touched = [&](const Site& site, const Shape& form, const Particle& body, const Level& section, const float width, const bool unbroken) {
            const float distance = section.distance();
            const float peak = -summit(site, form);
            const bool standing = unbroken && section.seat > peak && distance < 0.5F * width;
            const float inset = standing ? Cover<float>::centroid(distance, width) * section.steepness() : 0.0F;
            const float top = standing ? body.crossing(normal, peak, section.seat, inset) : section.seat;
            return Hit{site, distance, -top, section.seat, top, true, inset > 0.0F};
        };

        // --- [SEARCH]

        const auto through = [&](const Grade& grains, const float beside, const auto& initial, const auto sight, const auto visit) __attribute__((always_inline)) {
            const float sunk = sinking(grains.sizes);
            const Window window{grains, normal, base, lattice_at(cut.point, 1.0F / grains.pitch), cut, removed.value - metal::max(sunk, 0.0F), metal::max(-sunk, 0.0F), beside, exposure.proud};
            const auto selected = [&](const Surface_location there) {
                const auto limited = [&] {
                    const float rate = metal::clamp(sorting.mean(there.point, metal::float2x2(grains.sizes.coarse)), -1.0F, 1.0F);
                    return enrichment(rate, 0.0F) * metal::exp(rate * grains.sizes.halvings);
                };
                return rich(there) * ((sorted ? limited() : 1.0F) / richest);
            };
            return window.through(bed, initial, selected, sight, visit);
        };
        const auto stocked = [&](const Grade& grains) {
            const float least = each_grade(0.0F, [&](const Grade& other, const float sum) { return sum + other.sizes.share * metal::exp(-metal::abs(other.sizes.halvings - grains.sizes.halvings)); });
            const float spacing = metal::powr(least, 1.0F / 3.0F);
            return with<&Grade::occupancy, &Grade::pitch, &Grade::strayed>(grains, grains.occupancy * least, grains.pitch * spacing, grains.strayed * spacing);
        };
        const auto each_visible = [&](const auto start, const auto step, const auto... continuing) __attribute__((always_inline)) {
            return each_grade(
                start,
                [&](const Grade& grains, const auto& held) __attribute__((always_inline)) {
                    const float visibility = resolved(grains).value;
                    return visibility > 0.0F ? step(sorted ? stocked(grains) : grains, visibility, held) : held;
                },
                continuing...);
        };

        // --- [FACES]

        struct Drawn {
            Aggregate_sample body;
            Dual<2> prominence MEANING("Height its rim reaches in view over the host");
        };

        const auto sampled = [&](const Seen& seen, const bool prominent) __attribute__((always_inline)) -> Drawn {
            const Site site = seen.first.site;
            const Shape form = bed.shaped(site, normal);
            const Particle body = form.formed(site);
            const Grade grains = grades[site.grade];
            const float climb = fillet(grains);
            const float seat = seen.first.seat;
            const float touch = seen.first.top;
            const Contact nearest = body.gauge<true>(normal, seat);
            const Placement place = placement(site);
            const Grip bond = loosening ? grip(site, place, form.height, seen.support) : Grip{};
            const bool lost = bond.kept == 0.0F;
            const float crack = lost ? 0.0F : bond.loose * exposure.gap;
            const Dual<2> rest = resting(nearest, place.plane, seat);
            const Dual<2> contact_level = place.plane + rest;
            const Dual<2> outline = on_face(nearest.edge, contact_level);
            const float span_at_face = flat || lost ? 0.0F : projected(nearest, contact_level);
            const Dual<2> face = touch == seat ? rest : touch == 0.0F ? Dual<2>() : crest(seen.first, form, body);
            const auto own_edge = [&] { return touch == seat ? outline : touch > 0.0F ? Dual<2>() : edge_at(body, touch, place.plane + face); };
            const auto parted = [&](const Hit& other, const float part) {
                const auto adjacent = [&] {
                    const Particle grain = bed.shaped(other.site, normal).formed(other.site);
                    return edge_at(grain, touch, placement(other.site).plane + face);
                };
                return other.distance < INFINITY ? (part < 1.0F ? own_edge() * (1.0F - part) : Dual<2>()) - adjacent() * part + grains.film * part : Dual<2>(-FLT_MAX);
            };
            const float other_mass = seen.runner_up.site.mass();
            const bool cut_through = flat || lost || bond.split || (touch == 0.0F && seen.runner_up.top == 0.0F);
            const float3 apart = (unit_draws(site.depths.w, 2U).xyz - 0.5F) * (site.breadth * grains.girth * float(1U << 10U)) * form.frame;
            const auto framed = [&](const Dual<2>& height) {
                return metal::transpose(form.frame) * with<&Surface_location::point>(location(place.plane + height), normal * height.value - site.center);
            };
            const Surface_location foot = framed(rest);
            const auto cleaved = [&](const Dual<2>& skin) { return shape.broken > 0.0F ? max(skin, foot.along(float3(0.0F, 0.0F, 1.0F)) - form.radii.z * (1.0F - 2.0F * shape.broken)) : skin; };
            const Dual<2> worn = outline + shape.worn(foot, apart, site.breadth, site.depths.w);
            const Dual<2> rim = cleaved(worn);
            const Dual<2> gap = parted(seen.coarser, 1.0F);
            const Dual<2> bounds = max(cut_through ? max(rim, parted(seen.runner_up, other_mass / (site.mass() + other_mass))) : rim, gap);
            const float rounding = 4.0F * seating(site);
            const Dual<2> wall = max(grains.film - wash.clearance, bounds - rounding);
            const Dual<2> meeting = max(1.0F - abs(bounds - wall) * (1.0F / rounding), 0.0F);
            const Dual<2> edge = max(bounds, wall) + squared(meeting) * (0.25F * rounding) + crack;
            const float width = flat || lost ? metal::length(edge.slope) : span_at_face;
            const Dual<2> visible = resolved(grains);
            const float blend = shape.fading * site.breadth;
            const float span = metal::length(float2(width, blend));
            const Dual<2> cavity = shape.wall > 0.0F ? cleaved(worn + shape.wall * site.breadth) : Dual<2>(FLT_MAX);
            const auto filled = Cover<Dual<2>>::over(edge + 0.5F * blend, span, visible, bond.loose, crack, climb, opened);
            const auto cover = shape.wall > 0.0F ? with<&Cover<Dual<2>>::share>(filled, max(filled.share - Cover<Dual<2>>::area(cavity + 0.5F * blend, span, visible), 0.0F)) : filled;
            const Dual<2> vacancy = lost ? cover.share : Dual<2>();
            const auto bottom = [&] {
                const Dual<2> shift = centroid_shift(nearest, place.plane - washed, metal::length(outline.slope));
                const float reach = form.reach(normal);
                const float limit = metal::max(base, reach - metal::dot(site.center, normal));
                const float below = body.crossing(normal, limit, base, shift.value);
                const auto dome = [&] { return below == limit ? place.center - reach : crossing(body.gauge<true>(normal, below).skin, place.plane, below, shift); };
                return below == base ? -washed : dome();
            };
            const Dual<2> top = !lost ? face : vacancy.value > 0.0F ? bottom() : binder;
            const Dual<2> sill = binder + cover.climb;
            const Dual<2> solid = cover.share.value > 0.5F ? mix(face, sill, 1.0F - cover.share) : mix(sill, face, cover.share);
            const auto raised = [&]() __attribute__((always_inline)) {
                const auto rim_cover = Cover<Dual<2>>::over(max(rim, gap) + crack, span_at_face, visible, bond.loose, crack, climb, opened);
                return rim_cover.prominence(face, binder, bond.kept).without_unresolved_variance();
            };
            return {
                .body =
                    {.edge = shape.wall > 0.0F ? max(edge, -cavity) : edge,
                        .share = cover.share * bond.kept,
                        .vacancy = vacancy,
                        .relief = (lost ? vacancy * top + (1.0F - vacancy) * binder : solid - cover.groove) + stand,
                        .crown = top + stand,
                        .hollow = !Clear && vacancy.value > 0.0F ? max(binder - top, 0.0F) : Dual<2>(),
                        .visible = visible,
                        .stock = Clear ? Surface_location{} : framed(top),
                        .center = site.center,
                        .origin = apart,
                        .breadth = 2.0F * site.breadth,
                        .grade = site.grade,
                        .element = site.depths.w},
                .prominence = prominent && !lost ? raised() : Dual<2>()
            };
        };
        if constexpr (Clear) {
            const Embedded_body seen = each_visible(Embedded_body{}, [&](const Grade& grains, const float visible, const Embedded_body& before) __attribute__((always_inline)) {
                const auto visit = [&](const Embedded_body& so, const Site site, const Shape& form) __attribute__((always_inline)) {
                    const Particle body = form.formed(site);
                    const Level section = body.closest(normal, base, pixel.value);
                    const auto intersected = [&]() __attribute__((always_inline)) {
                        const float width = metal::length(cut.differential(section.slope)) / section.steepness();
                        const Aggregate_sample found = sampled(Seen{.first = touched(site, form, body, section, width, true)}, false).body;
                        return (..., around(so, found.edge, found.breadth, -found.crown.value, visible, found.share.value));
                    };
                    return section.distance() < pixel.value ? intersected() : so;
                };
                return through(grains, pixel.value, before, [](const Embedded_body&) { return INFINITY; }, visit);
            });
            return (..., around(seen, Dual<2>(), 0.0F, 0.5F * base, 0.0F, fines.value));
        } else {
            struct Pair {
                Hit first;
                Hit runner_up;
            };

            struct Contacts {
                Seen front;
                Seen back;
            };

            const auto graded = [&](const Grade& grains, const float visibility, const Contacts& previous) __attribute__((always_inline)) {
                const Seen& held = previous.front;
                const float cutoff = flat ? held.first.order : metal::min(previous.back.first.order, held.first.order + half_pixel.value);
                const float climb = fillet(grains);
                const float beside = metal::max(grains.film, climb) + pixel.value;
                const bool constrained = held.first.distance < INFINITY;
                const auto pressure = [&](const Hit& hit) { return hit.site.mass() * (hit.distance - 0.5F * grains.film); };
                const auto before = [&](const Hit& found, const Hit& other) {
                    const float difference = pressure(found) - pressure(other);
                    return found.order != other.order ? found.order < other.order : difference != 0.0F ? difference < 0.0F : found.site.depths.w < other.site.depths.w;
                };
                const auto offered = [&](const Pair& so, const Hit& found) __attribute__((always_inline)) {
                    const bool visible = found.distance < beside && found.order < cutoff && before(found, so.runner_up);
                    return visible ? before(found, so.first) ? Pair{found, so.first} : Pair{so.first, found} : so;
                };
                const Shape foundation = constrained ? bed.shaped(held.first.site, normal) : Shape{};
                const Particle coarser = constrained ? foundation.formed(held.first.site) : Particle{};
                const float clearance = constrained && flat ? grains.film - coarser.gauge(normal, 0.0F).distance() : -INFINITY;
                const bool supported = !flat && loosening && held.first.distance < 0.0F && held.first.attached;
                const float closest = grains.film + 0.5F * seat_depth * grains.sizes.fine * grains.girth;
                const Dual<2> support = !supported                                   ? Dual<2>(FLT_MAX)
                                        : held.first.top <= closest                  ? Dual<2>()
                                        : debonding > 0.0F && held.first.top == base ? washed
                                                                                     : -crest(held.first, foundation, coarser);
                const auto intersected = [&](const Pair& so, const Site site, const Shape& form) __attribute__((always_inline)) {
                    const Particle body = form.formed(site);
                    const Placement place = placement(site);
                    const Grip bond = loosening && !flat ? grip(site, place, form.height, support) : Grip{};
                    const bool unbroken = bond.kept > 0.0F && !bond.split;
                    const Level section = unbroken ? body.closest(normal, base, beside) : body.gauge(normal, base);
                    const auto weighed = [&]() __attribute__((always_inline)) {
                        const float2 sloping =
                            location(place.plane - section.seat).differential(section.slope) - (section.seat == base ? washed.slope * metal::dot(normal, section.slope) : float2(0.0F));
                        const float width = metal::length(sloping) / section.steepness();
                        const Hit base_hit = touched(site, form, body, section, width, unbroken);
                        const float distance = metal::max(base_hit.distance, constrained && !flat ? grains.film - coarser.gauge(normal, base_hit.top).distance() : clearance);
                        const float crack = bond.loose * exposure.gap;
                        const auto cover = Cover<float>::over(distance + crack, width, visibility, bond.loose, crack, climb, opened.value);
                        const float rise = flat ? 0.0F : cover.prominence(-base_hit.top, binder.value, bond.kept);
                        return offered(so, with<&Hit::distance, &Hit::order, &Hit::attached>(base_hit, distance, rise > 0.0F ? -rise : metal::max(distance, 0.0F), bond.kept > 0.0F));
                    };
                    return section.distance() < beside ? weighed() : so;
                };
                const auto sight = [&](const auto& so) {
                    const float needed = metal::min3(cutoff, so.runner_up.order, so.first.order + half_pixel.value);
                    return needed < -climb * visibility ? metal::max(needed / visibility + climb - binder.value, 0.0F) : INFINITY;
                };
                const auto ranked = [&](const Pair& so, const Site site, const Shape& form)
                                        __attribute__((always_inline)) { return summit(site, form) < -sight(so) ? so : intersected(so, site, form); };
                const auto searched = [&]() __attribute__((always_inline)) {
                    const Pair made = through(grains, beside, Pair{}, sight, ranked);
                    const Seen candidate{made.first, made.runner_up, held.first, support};
                    const Seen adjacent{made.runner_up, made.first, held.first, support};
                    return made.first.order >= cutoff            ? previous
                           : made.first.order < held.first.order ? Contacts{candidate, made.runner_up.order < held.first.order ? adjacent : held}
                                                                 : Contacts{held, candidate};
                };
                return clearance >= metal::min(beside, held.first.order) ? previous : searched();
            };
            const auto open = [&](const Contacts& pair) { return pair.front.first.order > (flat ? 0.0F : metal::min(0.0F, binder.value)); };
            const Contacts contacts = removed.value > 0.0F || !flat ? each_visible(Contacts{}, graded, open) : Contacts{};
            const Hit nearest_hit = contacts.front.first;
            const Hit next_hit = contacts.back.first;
            const bool crossing_faces = next_hit.order < metal::min(0.0F, nearest_hit.order + half_pixel.value) && (nearest_hit.top > 0.0F || next_hit.top > 0.0F);
            const auto answered = [&](const Seen& seen) __attribute__((always_inline)) {
                const auto drawn = [&]() __attribute__((always_inline)) { return sampled(seen, crossing_faces); };
                return seen.first.distance < INFINITY ? by_reference<true>(drawn) : Drawn{.body = {.edge = FLT_MAX, .relief = binder + stand, .stock = location(wash.level)}};
            };
            const Drawn front = answered(contacts.front);
            const Drawn behind = crossing_faces ? answered(contacts.back) : Drawn{};
            const auto overlapped = [&]() __attribute__((always_inline)) {
                const Dual<2> difference = behind.prominence - front.prominence;
                const Dual<2> extent = min(half_pixel, front.prominence + behind.prominence);
                return extent.value > 0.0F ? smoothstep(-1.0F, 1.0F, difference / extent) : Dual<2>(float(difference.value > 0.0F));
            };
            return {
                front.body,
                behind.body,
                crossing_faces ? overlapped() : Dual<2>(),
                fines,
                with<&Packed::Fines::breadth, &Packed::Fines::deviation>(revealed.fines, safe_div(revealed.area.x, revealed.narrow, INFINITY), scatter.value),
                safe_div(revealed.shade * deepest_shade * metal::sqrt(leaning), available.x)
            };
        }
    });
}

// --- [MINERAL_COMPOSITION]

[[gnu::always_inline]] inline auto material_aggregate::surface(const Aggregate_sample& found, const material_particle_kind& stone, const shading_surface_properties& bed, const float3 host) const
    -> Particle_mineral {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Particle_mineral {
        const uint4 words = pcg(uint4(found.element, 5U, 6U, 7U));
        const float4 draw = unit_draws(words);
        const float4 own = unit_draws(pcg(words));
        const auto varied = [](const float spread, const float rank) { return spread > 0.0F ? lognormal(spread, normal_quantile(rank)) : 1.0F; };
        const auto figured = [&]() __attribute__((always_inline)) {
            const float3 frequency = 1.0F / (stone.pitch * float3(metal::max(stone.stretch, 1.0F), 1.0F, 1.0F));
            const auto field = [&](const uint lane) { return rough(found.stock.shifted(found.origin) * frequency, patch_wavelength, 0.7F, branch(words.y, lane)); };
            const float width = stone.veining * draw.y;
            const Dual<2> vein = width > 0.0F ? outline_coverage(field(0U), 2.0F * width * max(1.0F + field(2U), 0.0F)) : Dual<2>();
            return max(saturate(2.0F * stone.clouding * draw.z + metal::sqrt(stone.clouding * (1.0F - stone.clouding)) * field(1U)), vein);
        };
        const Dual<2> share = stone.pitch > 0.0F ? figured() : Dual<2>();
        const material_constituent drawn = mixed(stone.lying(host, own.z), stone.figure, share.value).toned(float3(varied(stone.variety, draw.w)));
        const auto bedded = [&] {
            const auto light = laid_over(drawn.matter().sheet(0.5F * found.breadth), drawn.bare(graphics::shading::sheet_light(bed)));
            return drawn.matching(light, bed.thickness, float3(drawn.free_path), drawn.kept());
        };
        const bool embedded = found.breadth < INFINITY;
        const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::film_weight, &shading_surface_properties::film_thickness>(
            (embedded ? bedded() : drawn).filling(dielectric_surface(), embedded ? bed.thickness : 0.0F),
            metal::saturate(drawn.roughness * varied(stone.roughness_variety, own.x)),
            float(stone.nacre > 0.0F),
            stone.nacre * metal::mix(0.6F, 1.4F, draw.y));
        const float firm = stone.body.hardness;
        const auto hard = [&] { return min(mix(firm, stone.figure.hardness > 0.0F ? stone.figure.hardness : firm, share) * varied(stone.hardness_variety, own.y), 1.0F); };
        return {.surface = face, .relief = stone.rise, .hardness = firm > 0.0F ? hard() : Dual<2>(), .lumps = float(stone.lump())};
    });
}

[[gnu::always_inline]] inline auto material_aggregate::mean(const Packed::Fines& fines, const float3 host) const -> Particle_mineral {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Particle_mineral {
        struct Sum {
            Constituent_mixture body;
            Dual<2> rise;
            Dual<2> area;
            float square = 0.0F;
            float lumps = 0.0F;
        };

        const Sum total = by_kind(fines, Sum{}, [&](const thread Sum& held, const thread material_particle_kind& stone, const Dual<2> part) __attribute__((always_inline)) {
            const float figured = part.value * (stone.pitch > 0.0F ? stone.clouding : 0.0F);
            const float tone = metal::exp(stone.variety * fines.deviation);
            const Constituent_mixture plain = held.body.joined(stone.lying(host, 0.5F).toned(float3(tone)), part.value - figured);
            const float square = (part.value - figured) * stone.body.hardness * stone.body.hardness + figured * stone.figure.hardness * stone.figure.hardness;
            return Sum{
                figured > 0.0F ? plain.joined(stone.figure, figured) : plain, held.rise + part * stone.rise, held.area + part, held.square + square, held.lumps + part.value * float(stone.lump())
            };
        });
        const material_constituent body = total.body.settled(1.0F);
        const Dual<2> hardness(body.hardness, float2(0.0F), metal::float2x2(0.0F), metal::fdim(safe_div(total.square, total.body.firm.y), body.hardness * body.hardness));
        return {.surface = body.surface(), .relief = safe_div(total.rise, total.area), .hardness = hardness, .lumps = safe_div(total.lumps, total.area.value)};
    });
}

// --- [AGGREGATE_SURFACE]

template <typename Finish, typename... Around>
[[gnu::always_inline]] inline auto material_aggregate::operator()(const thread Particle_bed& bed, const Particle_exposure& exposure, const Finish finish, const Around... around) const
    -> Surface_state {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Surface_state {
        const Surface_state& binder = bed.state;
        const Dual<2> worn = max(binder.surroundings.worn, 0.0F);
        const float volume = packing.laid().volume;
        const float open = packing.volume > 0.0F ? metal::min(safe_div(1.0F - volume / packing.volume, 1.0F - volume), 0.98F) : 0.0F;
        const auto pockets = [&] {
            const float width = packing.grading.coarsest();
            return positive_share(undulation(binder.stock, 2.0F * width, branch(packing.seed, 72U)) + normal_quantile(open)) * (0.5F * width);
        };
        const auto faced = with<&Particle_exposure::settings, &Particle_exposure::depth, &Particle_exposure::level>(exposure,
            with<&material_exposure::cut>(exposure.settings, exposure.settings.cut + worn.value),
            open > 0.0F ? exposure.depth + pockets() : exposure.depth,
            exposure.level + (worn.value - worn).without_unresolved_variance());
        const material_packing poured = with<&material_packing::volume>(packing, metal::isfinite(greatest_fining()) ? packing.volume : 0.0F);
        const Surface_location section = faced.settings.section(binder.stock.moved(binder.stock.normal(), worn));
        const Dual<2> losing = faced.losing(section);
        const float left = exposure.settings.residue * metal::saturate(1.0F - worn.value / finest_relief);
        const float body_hardness = poured.volume > 0.0F ? hardness(binder.body_hardness > 0.0F ? binder.body_hardness : binder.hardness.value) : binder.body_hardness;

        const auto finished = [&](const Surface_state& host, const thread Particle_mineral& stone, const thread Aggregate_sample& place, const Dual<2> share, const uint constituent)
                                  __attribute__((always_inline)) -> Particle_bed {
            return by_reference([&]() __attribute__((always_inline)) -> Particle_bed {
                const Particle_mineral work = finish(stone, place);
                const auto patchy = [&] { return positive_share(undulation(place.stock, 0.5F * place.breadth, branch(place.element, 1U)) + normal_quantile(left)).value; };
                const shading_surface_properties filmed = left > 0.0F ? phase_mixed(work.surface, binder.surface, left < 1.0F && place.share.value > 0.0F ? patchy() : left) : work.surface;
                const bool named = place.share.value > 0.0F && host.dominated_by(filmed, share.value);
                const Dual<2> area = binary_coverage(share * (1.0F - work.lumps));
                const Surface_state face = host.replaced(filmed, share, constituent, binder.pores * work.lumps)
                                               .with<&Surface_state::wear, &Surface_state::hardness>(
                                                   metal::max(host.wear, work.wear * share.value), work.hardness.value > 0.0F ? mix(host.hardness, work.hardness, area) : host.hardness);
                const uint element = host.element != 0U && place.element != 0U ? branch(host.element, place.element) : place.element;
                return {
                    .state = named ? face.with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent_edge, &Surface_state::constituent_breadth>(
                                         place.stock, element, place.edge, place.edge, place.breadth)
                                   : face,
                    .grains = work.relief * share,
                    .covered = bed.covered,
                    .host = bed.host
                };
            });
        };
        const Packed packed = poured.met(section, faced, Even_content{}, 1.0F, around...);
        const auto sanded = [&]() __attribute__((always_inline)) -> Particle_bed {
            const Dual<2> lost = packed.fines * losing;
            const Dual<2> kept = packed.fines - lost;
            const auto gaping = [&]() __attribute__((always_inline)) { return binder.with<&Surface_state::pores>(mix(binder.pores, 1.0F, safe_div(lost, max(1.0F - kept, FLT_EPSILON)))); };
            const Particle_bed laid = finished(lost.value > 0.0F ? gaping() : binder, mean(packed.unresolved, bed.host), Aggregate_sample{.stock = binder.stock}, kept, 1U);
            const auto face = laid.state.with<&Surface_state::constituent_edge, &Surface_state::constituent_breadth>(Dual<2>(), packed.unresolved.breadth);
            return laid.state.constituent == 1U ? with<&Particle_bed::state>(laid, face) : laid;
        };
        const Particle_bed filled = packed.fines.value > 0.0F ? sanded() : with<&Particle_bed::grains>(bed, Dual<2>());
        const auto rendered = [&](const thread Aggregate_sample& found) __attribute__((always_inline)) {
            const auto stony = [&]() __attribute__((always_inline)) {
                const uint index = mineral(found.element, packing.grading.halvings(found.grade));
                const material_particle_kind stone = parts.first[index].kind;
                return finished(filled.state, surface(found, stone, filled.state.surface, bed.host), found, found.share, 2U + index);
            };
            const auto bare = [&]() __attribute__((always_inline)) {
                return with<&Particle_bed::state, &Particle_bed::grains>(filled, filled.state.with<&Surface_state::constituent_edge>(max(filled.state.constituent_edge, -found.edge)), Dual<2>());
            };
            const Particle_bed face = found.share.value > 0.0F ? stony() : bare();
            const Dual<2> occupied = found.share + found.vacancy;
            const float lit = binder.local_visibility * (1.0F - packed.shade * metal::saturate(1.0F - occupied.value));
            const Surface_state open_between = face.state.with<&Surface_state::pore_depth, &Surface_state::body_hardness, &Surface_state::local_visibility>(binder.pore_depth, body_hardness, lit);
            const Dual<2> paste = (bed.grains * (1.0F - packed.fines) + filled.grains) * (1.0F - occupied);
            return hollowed(open_between, found.vacancy, found.hollow * found.vacancy).raised(found.relief + paste + face.grains);
        };
        const Surface_state nearest = rendered(packed.front);
        return packed.overlap.value > 0.0F ? blended(nearest, rendered(packed.behind), packed.overlap) : nearest;
    });
}

// --- [MIX]

[[gnu::always_inline]] inline auto material_mix::cast(const Surface_state& held, const Matrix_face& face) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const material_packing sown = aggregate.packing;
        const float coarsest = sown.volume > 0.0F ? sown.grading.coarsest() : 0.0F;
        const Dual<2> washed = max(exposure.recess - max(held.surroundings.worn, 0.0F), 0.0F);
        const Dual<2> pressed = exposure.cut > 0.0F ? Dual<2>() : face.pressed;
        const Particle_bed bed =
            matrix.formed(held, with<&Matrix_face::diameter, &Matrix_face::lost, &Matrix_face::pressed>(face, coarsest > 0.0F ? sown.grading.diameter() : 0.0F, face.lost + washed, pressed));
        const Dual<2> lost = face.lost + held.unit.break_depth.field();
        const Dual<2> bare = 1.0F - bed.covered;
        const float open = matrix.skin.thickness > 0.0F ? 1.0F - pressed.value : 1.0F;
        const auto grained = [&]() __attribute__((always_inline)) {
            const auto grains = with<&material_aggregate::packing>(aggregate, with<&material_packing::film>(sown, sown.film > 0.0F ? sown.film : matrix.skin.thickness));
            return grains(bed,
                {.settings = with<&material_exposure::cut, &material_exposure::residue>(
                     exposure, exposure.cut + open * coarsest * (1.0F - exposure.proud) + lost.value, exposure.cut > 0.0F ? 0.0F : exposure.residue),
                    .depth = bare * washed,
                    .hold = exposure.hold,
                    .level = (lost.value - lost).without_unresolved_variance(),
                    .clearance = face.clearance});
        };
        return coarsest * (exposure.cut + open + metal::max(held.surroundings.worn.value, 0.0F) + lost.value + bare.value * washed.value) > 0.0F ? grained() : bed.surface();
    });
}

[[gnu::always_inline]] inline auto material_mix::formed(const Surface_state& held, const Matrix_face& face) const -> Surface_state {
    return cast(held, face).with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(held.stock, held.element, held.edge, held.constituent);
}

[[gnu::always_inline]] inline auto material_mix::operator()(const Surface_state held) const -> Surface_state { return formed(held); }

#endif
