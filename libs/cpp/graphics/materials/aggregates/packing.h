#pragma once

#include "clustering.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "matrix.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_packing_grades = 8, material_particle_kinds = 1 << 12 };

#ifdef __METAL_VERSION__
constexpr constant uint particle_faces = 12U;
constexpr constant float particle_minor = 0.525731112F;
constexpr constant float particle_major = 0.850650808F;
constexpr constant metal::float3x3 particle_rising(float3(particle_minor, 0.0F, particle_major), float3(particle_major, particle_minor, 0.0F), float3(0.0F, particle_major, particle_minor));
constexpr constant metal::float3x3 particle_falling(float3(-particle_minor, 0.0F, particle_major), float3(particle_major, -particle_minor, 0.0F), float3(0.0F, particle_major, -particle_minor));
constexpr constant uint particle_span = 16U;
constexpr constant uint particle_visits = 384U;
constexpr constant uint particle_halvings = 7U;
constexpr constant uint particle_refinements = 6U;
constexpr constant float particle_seating = 0.15F;
constexpr constant float particle_crowding = 0.9F;
constexpr constant float particle_blocking = 0.98F;
constexpr constant float particle_parting = 5.0F;
constexpr constant float particle_yielding = 0.3F;
constexpr constant float particle_coating = 6.0F;
constexpr constant float particle_displaced = 1.2F;
constexpr constant float particle_squeezed = 2.3F;
constexpr constant float particle_least = 0.01F;
constexpr constant float particle_slenderest = 0.2F;
constexpr constant float particle_thinnest = 0.05F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(variation) material_sieve {
    float opening PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Width of its holes");
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles' volume that falls through, all of it at the coarsest");
} material_sieve;

ROWS(material_sieve);

typedef struct material_grading {
    material_sieve_rows sieves MEANING("From coarse to fine, any number of them, the sizes between two spread evenly over their ratio. What still falls through the last is up to half as fine");
#ifdef __METAL_VERSION__
    auto coarsest() const -> float { return sieves.count > 0U ? sieves.first[0].opening : 0.0F; }

    auto finest() const -> float { return coarsest() * metal::exp2(-halvings()); }

    auto halvings() const -> float;

    auto halvings(const uint index) const -> float { return halvings() * float(index) / float(metal::max(steps(), 1U)); }

    auto steps() const -> uint { return uint(metal::clamp(metal::rint(halvings()), float(halvings() > 0.0F), float(material_packing_grades))); }

    auto step(const uint index) const -> struct Particle_sizes;

    auto diameter() const -> float;
#endif
} material_grading;

typedef struct SUBJECT(form) material_particle_shape {
    float flatness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean thickness over breadth") USUAL(0.5F, 0.9F);
    float flatness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float elongation PARAMETER(parameter_unit_one, 0.2F, 1.0F, "Mean breadth over length") USUAL(0.6F, 0.9F);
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
    float rib_depth PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the ribs over half the breadth") USUAL(0.0F, 0.1F);
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 96, "Ribs radiating on the outer wall");
#ifdef __METAL_VERSION__
    auto solidity() const -> float;

    auto worn(const Surface_location body, const float3 origin, const float radius, const uint element) const -> Dual<2>;
#endif
} material_particle_shape;

typedef struct SUBJECT(relief) material_exposure {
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
    float proud PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How far the tops of the particles stand at heights of their own, as in a bed nothing pressed. 0 where a form, a roller or feet set them in one plane");
#ifdef __METAL_VERSION__
    auto section(const Surface_location form) const -> Surface_location { return form.moved(form.normal(), -cut); }
#endif
} material_exposure;

#ifdef __METAL_VERSION__
struct Particle_exposure {
    material_exposure settings;
    Dual<2> depth = settings.recess;
    Dual<2> hold = settings.hold;
    Dual<2> level = 0.0F;
    Dual<2> clearance = FLT_MAX;

    auto losing() const -> Dual<2> { return settings.debonding > 0.0F ? mix(hold, max(hold, 0.5F), Dual<2>(settings.debonding)) : hold; }
};

struct Particle_setting {
    float level MEANING("Meters the face stands over its plane, as Particle_exposure::level, averaged over one particle");
    float depth MEANING("Meters of binder washed out there");
    float hold MEANING("Buried share of its height it needs there");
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
    auto rate(const float halvings) const -> float { return metal::exp2(sizing * halvings) / reach; }

    auto fading(const float depth, const float halvings) const -> float { return reach > 0.0F ? metal::exp(-metal::max(depth, 0.0F) * rate(halvings)) : 0.0F; }
#endif
} material_rolled_face;

typedef enum material_placing : uint32_t {
    material_placing_mixed MEANING("Held apart by the binder, as many as the volume says"),
    material_placing_poured MEANING("Poured and left, each resting on others"),
    material_placing_vibrated MEANING("Vibrated in a wet binder, where large ones sink from the top"),
    material_placing_shaken MEANING("Shaken dry, where large ones work their way up"),
    material_placing_rolled MEANING("Rolled or rammed, flat ones turning flat at the top")
} material_placing;

typedef struct SUBJECT(pattern) material_packing {
    material_grading grading;
    material_particle_shape shape;
    material_clustering clustering MEANING("Where they crowd, the volume staying the mean over all places, and how far neighbors lean alike");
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
    template <typename Rich, typename... Around>
    auto met(const Surface_location at, const Particle_exposure wash, const Rich rich, const float richest, const Around... around) const -> struct Packed;

    auto met(const Surface_location at, const Particle_exposure wash) const -> struct Packed;

    auto met(const Surface_location at) const -> struct Packed;

    auto pores(const Surface_location at) const -> struct Packed;

    auto coat() const -> float;

    auto air() const -> float;

    auto laid() const -> material_packing;

    auto drift(const float halvings) const -> float;

private:
    auto closed() const -> float;

    template <typename Rich, typename... Around>
    auto settled(const Surface_location at, const Particle_exposure wash, const Rich rich, const float richest, const Around... around) const -> struct Packed;
#endif
} material_packing;

typedef enum material_grain_color : uint32_t {
    material_grain_color_own MEANING("The color its substance states"),
    material_grain_color_host MEANING("That of the matter it lies in, tinted")
} material_grain_color;

typedef struct SUBJECT(form) material_particle_kind {
    material_constituent body MEANING("Substance of the particle, light passing through half its width where the substance lets it");
    material_constituent figure MEANING("Substance of the clouds and veins inside it");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it stands above the binder worn with it, below 0 for a soft one") USUAL(-0.001F, 0.001F);
    material_grain_color coloring MEANING("Where the color of its body comes from. Its figure keeps its own");
    packed_float3 pale TINT("Color of its palest grain over that of the host, where it takes that");
    packed_float3 dark TINT("Color of its darkest grain over that of the host");
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between particles") USUAL(0.05F, 0.5F);
    float roughness_variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of roughness between particles, as one takes a polish its neighbor does not")
        USUAL(0.0F, 0.6F);
    float hardness_variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of hardness between particles") USUAL(0.0F, 0.15F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share the figure takes as clouds");
    float veining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a vein over the distance between veins");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between clouds and between veins, 0 for a particle of one tone") USUAL(0.002F, 0.05F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of the figure along the particle over its width") USUAL(1.0F, 6.0F);
    float nacre PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Mean thickness of the plates that color its reflection, 0 for none") USUAL(0.3F, 0.6F);
#ifdef __METAL_VERSION__
    auto lying(const float3 host, const float place) const -> material_constituent;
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
    auto operator()(const struct Particle_bed bed, const Particle_exposure exposure, const Finish finish, const Around... around) const -> Surface_state;

    auto operator()(const struct Particle_bed bed, const Particle_exposure exposure) const -> Surface_state;

    auto surface(const struct Aggregate_sample& found, const material_particle_kind& stone, const float3 host = 0.0F) const -> struct Particle_mineral;

    auto mean(const struct Particle_fines& fines, const float3 host) const -> struct Particle_mineral;

    auto hardness(const float matrix) const -> float;

    auto mineral(const uint element, const float halvings = 0.0F) const -> uint;

private:
    auto kinds() const -> Steps<material_particle_kinds> { return Steps<material_particle_kinds>(parts.count); }

    auto weight(const uint index, const float halvings) const -> float { return parts.first[index].share * metal::exp(parts.first[index].fining * halvings); }

    auto weight(const float halvings) const -> float {
        return fold(kinds(), 0.0F, [&](const uint index, const float sum) { return sum + weight(index, halvings); });
    }
#endif
} material_aggregate;

typedef struct ROLE(substance, 0.1F) material_mix {
    material_matrix matrix MEANING("Fines and binder, whose color its grains take unless they state one");
    material_aggregate aggregate MEANING("Sand, grit, grog or gravel in them, none for fines alone");
    material_exposure exposure MEANING("How deep the face was cut, and the fines brushed, washed or blasted from between the grains past the thickness of the skin");
#ifdef __METAL_VERSION__
    auto crest() const -> float { return metal::max(matrix.crest() - exposure.recess, 0.0F); }

    auto cast(const Surface_state held, const Matrix_face face = {}) const -> Surface_state;

    auto formed(const Surface_state held, const Matrix_face face = {}) const -> Surface_state;
#endif
    STAGE
} material_mix;

#ifdef __METAL_VERSION__

struct Particle_sizes {
    float share MEANING("Share of the particles' volume in this step of the curve");
    float coarse MEANING("Width of the largest of them");
    float fine MEANING("Width of the smallest");
    float halvings MEANING("Halvings from the coarsest sieve to the top of the step");

    auto diameter() const -> float {
        const float ratio = metal::max(safe_div(coarse, fine, 1.0F), 1.0F);
        return fine * safe_div(metal::log(ratio), 1.0F - 1.0F / ratio, 1.0F);
    }
};

struct Particle_site {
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

struct Particle_level {
    float3 slope;
    float value;
    float gain;

    auto distance() const -> float { return (value - 1.0F) * metal::rsqrt(metal::length_squared(slope) + FLT_MIN); }
};

struct Particle_profile {
    metal::float3x3 slope;
    float radial;
    float sum;
    float peak;
};

struct Particle_contact {
    Dual<3> skin;
    Dual<3> edge;
    Dual<3> tangent;
    Dual<3> magnitude;
};

struct Particle {
    metal::float3x3 shape;
    float3 center;
    metal::float4x3 facets;
    float exponent;
    float extent;
    float steepest;

    auto profile(const metal::float3x3 along) const -> Particle_profile;

    auto section(const float3 normal) const;

    template <bool Bent = false>
    auto gauge(const float3 at, const float3 normal = 0.0F) const;
};

struct Particle_shape {
    metal::float3x3 frame;
    float3 radii;
    float exponent;
    float swell;
    float extent;
    float height;
    float3 turn;
    uint3 chances;

    auto formed(const Particle_site site, const material_particle_shape shape) const -> Particle;
};

struct Particle_fines {
    metal::array<Differential, material_packing_grades> shares MEANING("Area of each size of particle too fine for the pixel, over the face");
    float breadth MEANING("Mean width of them, the many small ones counting for more") = INFINITY;
};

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
    float loosened;
    uint grade;
    uint element;

    auto lining(const float thickness) const -> Dual<2>;

    auto textured(const material_roughness& face) const -> Dual<2>;
};

struct Packed {
    Aggregate_sample front MEANING("The body met first, or the one whose outline is nearest");
    Aggregate_sample behind MEANING("The body its rim half covers");
    Dual<2> overlap MEANING("Share of the pixel that one takes past the rim");
    Dual<2> fines MEANING("Area of bodies too fine for the pixel, over what the front one leaves");
    Particle_fines unresolved MEANING("The same area by size");

    auto occupied_share() const -> Dual<2> { return mix(fines, 1.0F, front.share + front.vacancy); }
};

struct Particle_finish {
    metal_surface_properties surface;
    Dual<2> relief;
    float wear = 0.0F;
};

struct Particle_mineral {
    metal_surface_properties surface;
    Dual<2> relief;
    Dual<2> hardness MEANING("Mohs over 10, 0 where its substance states none");
};

struct Symmetric_variation {
    float mean;
    float departure;

    auto operator()(const float draw) const -> float { return mean + departure * (2.0F * draw - 1.0F); }

    auto within(const float least, const float draw) const -> float { return metal::clamp((*this)(draw), least, 1.0F); }
};

struct Particle_section {
    float seat;
    float distance;
    float3 direction = 0.0F;
    float magnitude = 0.0F;

    static auto at(const float depth, const Particle_level& skin) -> Particle_section {
        const float inverse = metal::rsqrt(metal::length_squared(skin.slope) + FLT_MIN);
        return {depth, (skin.value - 1.0F) * inverse, skin.slope * inverse, 1.0F / inverse};
    }
};

template <typename Value>
struct Particle_cover {
    Value share;
    Value climb;
    Value groove;

    static auto offset(const Value& edge, const Value& width) -> Value {
        const float distance = primal(edge);
        return metal::abs(distance) < 0.5F * primal(width) ? edge / width : Value(0.5F * metal::sign(distance));
    }

    static auto centroid(const Value& edge, const Value& width) -> Value {
        const Value outside = 0.5F + offset(edge, width);
        return 1.5F * width * outside * outside / (1.0F + 2.0F * outside);
    }

    static auto over(const Value& edge, const Value& width, const Value& retained, const Value& loose, const Value& crack, const float fillet, const Value& depth) -> Particle_cover {
        using metal::max;
        using metal::min;
        using metal::saturate;
        using metal::smoothstep;
        const Value area = smoothstep(-0.5F, 0.5F, -offset(edge, width)) * retained;
        const Value rise = saturate(1.0F - max(edge, 0.0F) * safe_div(1.0F, fillet));
        const Value bead = min(rise * (fillet * rise) * (1.0F - loose), depth);
        return {area, bead * retained, 2.0F * max(min(edge, crack - edge), 0.0F) * retained};
    }
};

struct Surface_column {
    float3 normal;
    float depth;

    auto below(const float level) const -> float3 { return -normal * level; }

    auto offset(const float3 center, const float lift = 0.0F) const -> float3 {
        const float along = metal::clamp(-metal::dot(center, normal), -lift, depth);
        return center - below(along);
    }

    auto closest(const Particle& body, const float margin) const -> Particle_section;

    auto crossing(const Particle& body, const float from, const float until, const float inset = 0.0F) const -> float;
};

struct Particle_grade {
    Particle_sizes sizes;
    float2 inverse_cubes;
    float opening;
    float pitch;
    float occupancy;
    float rise;
    float girth;
    float longest;
    float film;
    float strayed MEANING("Farthest one of them moves to make room for those beside it, 0 where they stay as they fell");
    uint index;
    uint field;

    auto half_length(const float size) const -> float { return 0.5F * size * longest; }

    auto resolved(const Dual<2> depth, const Dual<2> margin) const -> Dual<2> {
        const Dual<2> radius = (half_length(opening) + strayed + margin) / pitch;
        const Dual<2> travel = radius + (depth + film) / pitch;
        const Dual<2> reach = radius + M_SQRT1_2_F;
        const Dual<2> rows = squared(2.0F * radius + 2.0F + M_SQRT1_2_F * travel);
        const Dual<2> visits = 2.0F * rows + M_PI_F * squared(reach) * (travel + 4.0F / 3.0F * reach);
        return frequency_clamp((2.0F * radius + travel) / float(particle_span - 1U)) * frequency_clamp(visits / float(particle_visits));
    }

    auto size(const float draw, const float limit) const -> float { return draw < limit ? metal::powr(metal::mix(inverse_cubes.x, inverse_cubes.y, draw / limit), -1.0F / 3.0F) : 0.0F; }
};

struct Particle_grades {
    struct Filled {
        Particle_sizes sizes;
        float pitch;
        float occupancy;
        float rise;
        float strayed MEANING("Over the pitch");
    };

    metal::array<Filled, material_packing_grades> steps;
    uint count;
    float coat;
    float girth;
    float longest;
    uint seed;

    auto rounds() const -> Steps<material_packing_grades> { return Steps<material_packing_grades>(count); }

    auto operator()(const uint index) const -> Particle_grade {
        const Filled held = steps[index];
        const float2 ends(held.sizes.fine, held.sizes.coarse);
        return {
            held.sizes,
            safe_div(float2(1.0F), ends * ends * ends),
            held.sizes.coarse,
            held.pitch,
            held.occupancy,
            held.rise,
            girth,
            longest,
            coat * held.sizes.coarse,
            held.strayed * held.pitch,
            index,
            branch(seed, index)
        };
    }
};

struct Particle_window {
    Particle_grade grade;
    Surface_column column;
    Lattice<3> origin;
    Surface_location at;
    float behind;
    float raised MEANING("Height over that plane from which those that came up to it were gathered");
    float margin;
    float proud;

    auto words(const int3 cell, const uint field) const -> uint4 { return pcg(uint4(as_type<uint3>(origin.neighbor(cell)), field)); }

    auto relative(const float3 place) const -> float3 { return (place - origin.local) * grade.pitch; }

    template <typename Rich>
    auto chance(const material_packing& stock, const float3 center, const Rich rich) const -> float {
        const float depth = behind - metal::dot(center, column.normal);
        const auto gathered = [&] {
            const Surface_location middle = at.shifted(center).widened(0.0F);
            return grade.occupancy * stock.clustering.accepted(middle, grade.opening, stock.seed) * rich(middle).value
                   * (1.0F + (grade.rise - 1.0F) * stock.rolled.fading(depth, grade.sizes.halvings));
        };
        return depth > -raised && (stock.layer <= 0.0F || depth < stock.layer) ? gathered() : 0.0F;
    }

    auto yielded(const int3 cell, const float3 center, const float size, const float limit) const -> float3;

    template <typename State, typename Step>
    auto placed(const material_packing& stock, const Particle_site drawn, const State& held, const Step step) const -> State;

    template <typename State, typename Rich, typename Step>
    auto through(const material_packing& stock, const State initial, const Rich rich, const Step step) const -> State;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPE]

static inline auto sample_orientation(const float3 draw, const float alignment) -> metal::float3x3 {
    const float side = 2.0F * draw.x - 1.0F;
    const float cosine = metal::copysign(metal::mix(metal::abs(side), 1.0F, alignment), side);
    const float3 pole(metal::sqrt(1.0F - cosine * cosine) * bearing(math_tau * draw.y), cosine);
    const float3 aside = metal::normalize(metal::cross(metal::abs(pole.z) < M_SQRT1_2_F ? float3(0.0F, 0.0F, 1.0F) : float3(1.0F, 0.0F, 0.0F), pole));
    const float2 turn = bearing(math_tau * draw.z);
    const float3 across = metal::cross(pole, aside);
    return metal::float3x3(aside * turn.x + across * turn.y, across * turn.x - aside * turn.y, pole);
}

static inline auto particle_exponent(const float roundness) -> float { return 1.0F + metal::mix(M_SQRT2_F, 1.0F, roundness) / roundness; }

static inline auto particle_radius_scale(const float exponent) -> float { return metal::powr(1.0F + 0.5F * float(particle_faces) / (exponent + 1.0F), 1.0F / exponent); }

static inline auto particle_extent(const float exponent) -> float { return metal::powr(1.0F + 0.5F * float(particle_faces) * metal::powr(1.0F / 3.0F, 0.5F * exponent), -1.0F / exponent); }

static inline auto particle_shape(const material_packing& stock, const Particle_site site, const float3 normal) -> Particle_shape {
    const material_particle_shape shape = stock.shape;
    const uint4 chances = pcg(site.depths + 1U);
    const float4 form = unit_draws(pcg(site.depths));
    const float length = Symmetric_variation{shape.elongation, shape.elongation_spread}.within(particle_slenderest, form.x);
    const float thickness = Symmetric_variation{shape.flatness, shape.flatness_spread}.within(particle_thinnest, form.y);
    const float round = Symmetric_variation{shape.roundness, shape.roundness_spread}.within(particle_thinnest, unit_draws(chances).w);
    const float3 radii = site.breadth * float3(1.0F / length, 1.0F, thickness);
    const metal::float3x3 frame = sample_orientation(site.lean, site.alignment);
    const float exponent = particle_exponent(round);
    const float swell = particle_radius_scale(exponent);
    const float extent = swell * particle_extent(exponent);
    return {frame, radii, exponent, swell, extent, extent * metal::length(radii * (normal * frame)), form.zwx, chances.xyz};
}

inline auto Particle_shape::formed(const Particle_site site, const material_particle_shape shape) const -> Particle {
    const auto span = [&](const uint depths, const uint draws) {
        const float4 cut = shape.facets + shape.facets_spread * (2.0F * metal::unpack_unorm4x8_to_float(depths) - 1.0F);
        const float4 chosen = metal::select(float4(0.0F), cut, metal::unpack_unorm4x8_to_float(draws) < shape.breakage);
        return 1.0F / metal::clamp(1.0F - chosen, particle_least, 1.0F);
    };
    const auto cuts = [&] { return metal::float3x4(span(site.depths.x, chances.x), span(site.depths.y, chances.y), span(site.depths.z, chances.z)); };
    const metal::float3x4 facets = shape.breakage > 0.0F ? cuts() : metal::float3x4(float4(1.0F), float4(1.0F), float4(1.0F));
    const float3 scale = 1.0F / (radii * swell);
    const metal::float3x3 axes(frame[0] * scale.x, frame[1] * scale.y, frame[2] * scale.z);
    const float4 high = metal::max3(facets[0], facets[1], facets[2]);
    const float steepest = scale.z * metal::powr(3.0F, 1.0F / exponent) * metal::max(metal::max(high.x, high.y), metal::max(high.z, high.w));
    return {metal::transpose(axes * sample_orientation(turn, 0.0F)), site.center, metal::transpose(facets), exponent, extent / swell, steepest};
}

inline auto material_particle_shape::solidity() const -> float {
    constexpr float worn_back = 1.0833155F;
    const float3 radii(1.0F / metal::max(elongation, particle_slenderest), 1.0F, metal::max(flatness, particle_thinnest));
    const auto within = [&](const float depth) {
        const float3 left = metal::saturate(1.0F - depth / radii);
        return left.x * left.y * left.z;
    };
    const float lost = worn_back * raggedness + (ribs > 0U ? rib_depth / 3.0F : 0.0F);
    return (within(lost) - (wall > 0.0F ? within(lost + wall) : 0.0F)) * (1.0F - broken * broken * (3.0F - 2.0F * broken));
}

inline auto material_particle_shape::worn(const Surface_location body, const float3 origin, const float radius, const uint element) const -> Dual<2> {
    constexpr float smoothest = 0x1p-8F;
    const auto ragged = [&] { return max(rough(body.shifted(origin), 2.0F * radius, -metal::log2(metal::max(fraying, smoothest)), element) + 1.0F, 0.0F) * raggedness; };
    const auto ribbed = [&] {
        const Dual<2> x = body.along(float3(1.0F, 0.0F, 0.0F));
        const Dual<2> y = body.along(float3(0.0F, 1.0F, 0.0F));
        const float seen = frequency_clamp(body.footprint() * float(ribs) / radius);
        return squared(saturate(length(x, y) / radius)) * (0.5F + 0.5F * seen * cospi(turn(x, y) * float(2U * ribs))) * rib_depth;
    };
    return ((raggedness > 0.0F ? ragged() : Dual<2>()) + (ribs > 0U ? ribbed() : Dual<2>())) * radius;
}

static inline auto particle_components(const float3 local) -> metal::float3x3 { return metal::float3x3(local, particle_rising * local, particle_falling * local); }

inline auto Particle::profile(const metal::float3x3 along) const -> Particle_profile {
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

inline auto Particle::section(const float3 normal) const {
    const metal::float3x3 start = particle_components(shape * -center);
    const metal::float3x3 axis = particle_components(shape * normal);
    return [this, start, axis](const float depth) {
        const Particle_profile point = profile(start - axis * depth);
        const float rate = metal::dot(point.slope[0], axis[0]) + metal::dot(point.slope[1], axis[1]) + metal::dot(point.slope[2], axis[2]);
        const float scale = metal::fast::powr(point.sum, 1.0F / exponent);
        return float3(point.peak * scale - 1.0F, rate * (scale / point.sum), rate);
    };
}

template <bool Bent>
inline auto Particle::gauge(const float3 at, const float3 normal) const {
#pragma METAL fp math_mode(fast)
    const metal::float3x3 along = particle_components(shape * (at - center));
    const Particle_profile point = profile(along);
    const float scale = metal::fast::powr(point.sum, 1.0F / exponent);
    const float level = point.peak * scale;
    const float3 slope = point.slope[0] + point.slope[1] * particle_rising + point.slope[2] * particle_falling;
    const float gain = scale / point.sum;
    const float3 gradient = (slope * shape) * gain;
    if constexpr (Bent) {
        const auto squared = [](const metal::float3x3 axes, const float3 weight) { return metal::transpose(axes) * metal::float3x3(axes[0] * weight, axes[1] * weight, axes[2] * weight); };
        const float3 up = safe_div(point.slope[1], along[1]);
        const float3 down = safe_div(point.slope[2], along[2]);
        const metal::float3x3 flats = squared(particle_rising, up) + squared(particle_falling, down);
        const float inverse = metal::rsqrt(metal::length_squared(along[0]) + FLT_EPSILON * FLT_EPSILON);
        const float3 radial = along[0] * inverse;
        const metal::float3x3 bulge = metal::float3x3(1.0F) * point.radial + Dual<3>::outer(radial, radial * (point.radial * (exponent - 2.0F)));
        const auto bend = flats * (exponent - 1.0F) + bulge + Dual<3>::outer(slope, slope * ((1.0F - exponent) / (point.peak * point.sum)));
        const metal::float3x3 curvature = metal::transpose(shape) * bend * shape * gain;
        const auto directional = [&](const float3 direction) {
            const metal::float3x3 step = particle_components(shape * direction);
            const float3 drift = step[0] * inverse;
            const float turn = metal::dot(radial, drift);
            const auto rounded = metal::float3x3(turn) + Dual<3>::outer(drift, radial) + Dual<3>::outer(radial, drift + radial * ((exponent - 4.0F) * turn));
            const auto planes = squared(particle_rising, up * safe_div(step[1], along[1])) + squared(particle_falling, down * safe_div(step[2], along[2]));
            const auto change = (rounded * point.radial + planes * (exponent - 1.0F)) * ((exponent - 2.0F) * gain);
            const float rate = metal::dot(gradient, direction);
            const float3 tilted = curvature * direction;
            const auto product = curvature * rate + Dual<3>::outer(tilted, gradient) + Dual<3>::outer(gradient, tilted + gradient * ((exponent - 2.0F) * rate / level));
            return Dual<3>{rate, tilted, metal::transpose(shape) * change * shape - product * ((exponent - 1.0F) / level)};
        };
        const Dual<3> skin(level, gradient, curvature);
        const float magnitude = metal::sqrt(metal::length_squared(gradient) + FLT_MIN);
        const Dual<3> outward = directional(gradient / magnitude);
        const auto turning = curvature * curvature - Dual<3>::outer(outward.slope, outward.slope);
        const Dual<3> scale_at_face(magnitude, outward.slope, outward.curvature + turning * (1.0F / magnitude));
        return Particle_contact{skin, (skin - 1.0F) / scale_at_face, directional(normal), scale_at_face};
    } else {
        return Particle_level{gradient, level, gain};
    }
}

inline auto Surface_column::closest(const Particle& body, const float margin) const -> Particle_section {
    const float3 start = body.shape * -body.center;
    const float3 axis = body.shape * normal;
    const float seed = depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, axis), metal::length_squared(axis)), 0.0F, depth) : 0.0F;
    const float threshold = 1.0F + margin * body.steepest;
    const float reach = threshold * body.extent;
    const Particle_section clear{seed, INFINITY};
    const auto projected = [&] {
        const Particle_level initial = body.gauge(below(seed));
        const float rate = metal::dot(initial.slope, normal);
        const float lower = -metal::dot(initial.slope, body.center) - metal::max(rate * depth, 0.0F);
        const float limit = rate > 0.0F ? depth : 0.0F;
        const auto refined = [&] {
            const auto section = body.section(normal);
            const float2 end(limit, section(limit).z);
            const float2 first(seed, rate / initial.gain);
            const float4 bracket = rate > 0.0F ? float4(first, end) : float4(end, first);
            const float4 span = fold(
                Steps<particle_halvings>(),
                bracket,
                [&](const uint, const float4 held) {
                    const float middle = 0.5F * (held.x + held.z);
                    const float2 point(middle, section(middle).z);
                    return point.y > 0.0F ? float4(point, held.zw) : float4(held.xy, point);
                },
                [](const float4 held) { return held.y > 0.0F && held.w < 0.0F; });
            const float seat = span.y <= 0.0F ? span.x : span.w >= 0.0F ? span.z : metal::mix(span.x, span.z, span.y / (span.y - span.w));
            return Particle_section::at(seat, body.gauge(below(seat)));
        };
        return limit == seed || rate == 0.0F ? Particle_section::at(seed, initial) : lower > threshold ? clear : refined();
    };
    return metal::length_squared(start - seed * axis) > reach * reach ? clear : projected();
}

inline auto Surface_column::crossing(const Particle& body, const float from, const float until, const float inset) const -> float {
    const auto section = body.section(normal);
    const auto refined = [&](const uint, const float2 held) {
        const float2 level = section(held.x).xy;
        const float next = held.x + safe_div(level.x - inset, level.y);
        return float2(metal::clamp(next, metal::min(from, until), metal::max(from, until)), held.x);
    };
    return fold(Steps<particle_refinements>(), float2(from, INFINITY), refined, [](const float2 held) { return held.x != held.y; }).x;
}

// --- [GRADES]

inline auto material_grading::halvings() const -> float {
    const auto spanned = [&] {
        const material_sieve last = sieves.first[sieves.count - 1U];
        return metal::log2(safe_div(coarsest(), last.opening, 1.0F)) + float(last.passing > 0.0F);
    };
    return sieves.count > 0U ? spanned() : 0.0F;
}

inline auto material_grading::step(const uint index) const -> Particle_sizes {
    struct Held {
        float volume = 0.0F;
        float2 range = float2(INFINITY, -INFINITY);
    };

    const float whole = coarsest();
    const float2 wanted(halvings(index), halvings(index + 1U));
    const auto depth = [&](const material_sieve sieve) { return metal::log2(whole / sieve.opening); };
    const auto shared = [&](const uint row, const Held before) {
        const material_sieve sieve = sieves.first[row];
        const float from = depth(sieve);
        const bool last = row + 1U == sieves.count;
        const material_sieve next = last ? material_sieve{0.5F * sieve.opening, 0.0F} : sieves.first[row + 1U];
        const float2 range(metal::max(from, wanted.x), metal::min(depth(next), wanted.y));
        const float volume = metal::fdim(sieve.passing, next.passing) * safe_div(metal::fdim(range.y, range.x), depth(next) - from);
        return volume > 0.0F ? Held{before.volume + volume, float2(metal::min(before.range.x, range.x), metal::max(before.range.y, range.y))} : before;
    };
    const Held held = fold(Steps<field_rows_limit>(sieves.count), Held{}, shared);
    const auto filled = [&] { return Particle_sizes{held.volume / sieves.first[0].passing, whole * metal::exp2(-held.range.x), whole * metal::exp2(-held.range.y), wanted.x}; };
    return held.volume > 0.0F ? filled() : Particle_sizes{};
}

inline auto material_grading::diameter() const -> float {
    const float2 total = fold(Steps<material_packing_grades>(steps()), float2(0.0F), [&](const uint index, const float2 sum) {
        const Particle_sizes sizes = step(index);
        return sum + sizes.share * float2(1.0F, safe_div(1.0F, sizes.diameter()));
    });
    return safe_div(total.x, total.y);
}

inline auto material_packing::closed() const -> float {
    constexpr float gain = 0.9F;
    return 1.0F - 1.0F / (1.0F + gain * metal::log(1.0F + effort));
}

inline auto material_packing::laid() const -> material_packing {
    constexpr float sharpest = 0.2F;
    const float sharpness = 1.0F / metal::max(shape.roundness, sharpest);
    const float2 ratio(0.554F + 0.154F * sharpness, 0.359F + 0.082F * sharpness);
    const float2 voids = ratio / (1.0F + ratio) * metal::exp2(-0.2F * grading.halvings());
    const float fitting = placing == material_placing_mixed ? 1.0F : 1.0F - metal::mix(voids.x, voids.y, closed());
    const bool flattened = placing == material_placing_rolled && rolled.reach == 0.0F;
    const material_rolled_face face{.content = 1.0F, .alignment = metal::mix(alignment, 1.0F, closed()), .reach = grading.coarsest()};
    return with<&material_packing::volume, &material_packing::rolled>(*this, metal::min(volume, fitting), flattened ? face : rolled);
}

inline auto material_packing::air() const -> float { return volume > 0.0F ? 1.0F - laid().volume / volume : 0.0F; }

inline auto material_packing::drift(const float halvings) const -> float {
    constexpr float seconds = 30.0F;
    const float size = grading.coarsest() * metal::exp2(-halvings);
    switch (placing) {
    case material_placing_vibrated:
        return size * effort / seconds;
    case material_placing_shaken:
        return -size * metal::min(effort / seconds, 1.0F);
    case material_placing_mixed:
    case material_placing_poured:
    case material_placing_rolled:
        return 0.0F;
    }
}

inline auto material_packing::coat() const -> float { return metal::min(safe_div(film, grading.coarsest()), 1.0F); }

[[gnu::always_inline]] static inline auto particle_grades(const material_packing& stock, const float richest) -> Particle_grades {
    struct Loaded {
        Particle_grades grades;
        float2 volume = 0.0F;
        float2 surface = 0.0F;
        float2 displaced = 0.0F;
    };

    const material_particle_shape form = stock.shape;
    const float coat = stock.coat();
    const float slenderness = metal::max(form.flatness, particle_thinnest) / metal::max(form.elongation, particle_slenderest);
    const float shell = particle_blocking * (1.0F + particle_coating * coat) / (slenderness * slenderness);
    const float thinned = metal::log(1.0F + safe_div(1.0F, 2.0F * particle_parting * coat, FLT_MAX));
    const float fullest = thinned * (1.0F - metal::log(1.0F + thinned) / (2.0F + thinned));
    const bool uneven_face = stock.rolled.reach > 0.0F && stock.rolled.content != 1.0F;
    const float whole = metal::min(safe_div(stock.volume, form.solidity()), particle_crowding);
    const float2 poured = whole * float2(1.0F, uneven_face ? metal::min(stock.rolled.content, safe_div(particle_crowding, whole, 1.0F)) : 1.0F);
    const float cap = (form.facets * form.facets + form.facets_spread * form.facets_spread / 3.0F) * (3.0F - form.facets) / 4.0F;
    const float body = M_PI_F / 6.0F * slenderness * metal::exp(-float(particle_faces) * form.breakage * cap);
    const float even = safe_div(1.0F, stock.clustering.ceiling() * richest);
    const Symmetric_variation round{form.roundness, form.roundness_spread};
    const float outer = particle_radius_scale(particle_exponent(round.within(particle_thinnest, 1.0F))) * particle_extent(particle_exponent(round.within(particle_thinnest, 0.0F)));
    const Particle_grades none{
        .count = stock.grading.steps(),
        .coat = coat,
        .girth = metal::powr(slenderness, 1.0F / 3.0F),
        .longest = outer / Symmetric_variation{form.elongation, form.elongation_spread}.within(particle_slenderest, 0.0F),
        .seed = stock.seed
    };
    const auto loaded = [&](const uint index, const Loaded& held) __attribute__((always_inline)) {
        const Particle_sizes sizes = stock.grading.step(index);
        const float2 share = poured * sizes.share;
        const float2 across = sizes.coarse * held.surface;
        const float2 open = metal::max(1.0F - held.volume - 2.0F * coat * across, 1.0F - particle_crowding);
        const float2 wanted = share / open;
        const bool yields = wanted.x > particle_yielding;
        const float2 crowded = fold(Steps<3U>(), float2(0.0F), [&](const uint, const float2 load) {
            const float2 filled = metal::min(wanted + (yields ? 0.5F : 1.0F) * particle_parting * coat * load * load, particle_crowding);
            return yields ? filled * (1.0F + 0.5F * filled * filled * filled) : metal::min(safe_div(-metal::log(1.0F - filled * filled), filled), fullest);
        });
        const float2 blocked = metal::exp(metal::min((shell * across + particle_displaced * held.displaced) / open, particle_squeezed));
        const float2 loads = crowded * blocked;
        const float rise = safe_div(loads.y, loads.x, 1.0F);
        const float occupancy = 1.0F / metal::max(rise, 1.0F);
        const float2 ends(sizes.fine, sizes.coarse);
        const float2 inverse = safe_div(float2(1.0F), ends * ends * ends);
        const float solid = body * safe_div(3.0F * metal::log(metal::max(safe_div(ends.y, ends.x, 1.0F), 1.0F)), inverse.x - inverse.y, ends.y * ends.y * ends.y);
        const auto entered = [&] {
            Particle_grades next = held.grades;
            next.steps[index] = {
                with<&Particle_sizes::share>(sizes, stock.volume * sizes.share),
                metal::powr(solid * occupancy * even / metal::max(loads.x, FLT_EPSILON), 1.0F / 3.0F),
                occupancy,
                rise,
                yields ? 0.3F : 0.0F
            };
            return next;
        };
        return Loaded{entered(), held.volume + share, held.surface + safe_div(share, float2(sizes.coarse)), held.displaced + share * (blocked - 1.0F)};
    };
    return fold(none.rounds(), Loaded{none}, loaded).grades;
}

// --- [PLACEMENT]

template <typename State, typename Step>
inline auto Particle_window::placed(const material_packing& stock, const Particle_site drawn, const State& held, const Step step) const -> State {
    const Particle_shape shape = particle_shape(stock, drawn, column.normal);
    const float beyond = metal::dot(drawn.center, column.normal) - behind + shape.height + grade.film;
    const float cover = metal::mix(metal::max(beyond, 0.0F), shape.height, proud);
    const float3 center = drawn.center - column.normal * cover;
    const float3 delta = column.offset(center);
    const float distance = metal::length_squared(delta);
    const float reach = shape.radii.x * shape.extent + margin;
    const auto touches = [&] {
        const float support = shape.extent * metal::length(shape.radii * (delta * shape.frame));
        return distance <= support + metal::sqrt(distance) * margin;
    };
    return distance <= reach * reach && touches()
               ? step(held, with<&Particle_site::center, &Particle_site::setback, &Particle_site::pressed>(drawn, center, cover, beyond > 0.0F ? 1.0F - proud : 0.0F), shape)
               : held;
}

inline auto Particle_window::yielded(const int3 cell, const float3 center, const float size, const float limit) const -> float3 {
    constexpr uint side = 3U;
    const auto cubed = [](const float width) { return width * width * width; };
    const float3 push = fold(Steps<side * side * side>(), float3(0.0F), [&](const uint index, const float3 sum) {
        const int3 beside = cell + int3(uint3(index, index / side, index / (side * side)) % side) - 1;
        const float4 draw = unit_draws(words(beside, grade.field));
        const float other = grade.size(draw.w, limit);
        const float3 apart = center - relative(float3(beside) + draw.xyz);
        const float distance = metal::length(apart);
        const float overlap = 0.5F * grade.girth * (size + other) + grade.film - distance;
        return other * distance > 0.0F && overlap > 0.0F ? sum + apart * (overlap / distance * cubed(other) / (cubed(size) + cubed(other))) : sum;
    });
    return center + push * metal::min(safe_div(grade.strayed, metal::length(push), 1.0F), 1.0F);
}

template <typename State, typename Rich, typename Step>
inline auto Particle_window::through(const material_packing& stock, const State initial, const Rich rich, const Step step) const -> State {
    struct Row {
        int3 first;
        uint count;
    };

    const float farthest = grade.half_length(grade.opening);
    const float reach = farthest + grade.strayed + margin;
    const float highest = behind + raised;
    const float lift = metal::clamp(highest, 0.0F, behind < reach + farthest + grade.film ? reach + grade.film + raised : proud * farthest);
    const float3 normal = column.normal;
    const float3 top = origin.local + normal * (lift / grade.pitch);
    const float3 bottom = origin.local - normal * (column.depth / grade.pitch);
    const float radius = reach / grade.pitch;
    const float3 rim = radius * metal::sqrt(normal.yzx * normal.yzx + normal.zxy * normal.zxy);
    const float3 cap = origin.local + normal * (highest / grade.pitch);
    const float3 low = metal::max(metal::min(top, bottom) - radius, metal::select(float3(-INFINITY), cap - rim, normal < 0.0F));
    const float3 high = metal::min(metal::max(top, bottom) + radius, metal::select(float3(INFINITY), cap + rim, normal > 0.0F));
    const Cell_window<2> rows = Cell_window<2>::between(int2(metal::floor(low.yz)), int2(metal::floor(high.yz)), particle_span);
    const float travel = (column.depth + lift) / grade.pitch;
    const float extent = radius + M_SQRT1_2_F;
    const float squared = extent * extent;
    const float transverse = metal::length_squared(normal.yz);
    const float across_rate = safe_div(normal.x, metal::length(normal));
    const float inverse = safe_div(1.0F, transverse);
    const auto opened = [&](const uint index) {
        const int2 row = rows[index];
        const float2 offset = float2(row) + 0.5F - top.yz;
        const float along = -metal::dot(offset, normal.yz);
        const float nearest = metal::clamp(along * inverse, 0.0F, travel);
        const auto crossed = [&] {
            constexpr float2 side(-1.0F, 1.0F);
            const float across = offset.x * normal.z - offset.y * normal.y;
            const float root = metal::sqrt(metal::max(0.0F, transverse * squared - across * across));
            const float2 depths = transverse > 0.0F ? metal::clamp((along - side * (across_rate * root)) * inverse, 0.0F, travel) : float2(side * normal.x < 0.0F) * travel;
            const float2 y = offset.x + normal.y * depths;
            const float2 z = offset.y + normal.z * depths;
            const float2 ends = top.x - normal.x * depths + side * metal::sqrt(metal::max(0.0F, squared - y * y - z * z));
            const int first = int(metal::floor(metal::max(low.x, ends.x)));
            const int last = int(metal::floor(metal::min(high.x, ends.y)));
            return Row{int3(first, row), uint(metal::max(last - first + 1, 0))};
        };
        return metal::length_squared(offset + normal.yz * nearest) <= squared ? crossed() : Row{};
    };
    const float diagonal = 0.5F * metal::length(float3(grade.pitch));
    const float outer = reach + diagonal;
    const auto visit = [&](const Row row, const uint index, const State& held) {
        const int3 cell = row.first + int3(int(index), 0, 0);
        const float3 middle = relative(float3(cell) + 0.5F);
        const auto sampled = [&] {
            const float4 draw = unit_draws(words(cell, grade.field));
            const float3 center = relative(float3(cell) + draw.xyz);
            const float distance = metal::length_squared(column.offset(center, lift));
            const auto sized = [&] {
                const float limit = chance(stock, center, rich);
                const float size = grade.size(draw.w, limit);
                const float3 place = size * grade.strayed > 0.0F ? yielded(cell, center, size, limit) : center;
                const float room = grade.half_length(size) + margin;
                const float lie = metal::mix(stock.alignment, stock.rolled.alignment, stock.rolled.fading(behind - metal::dot(place, column.normal), grade.sizes.halvings));
                const auto stood = [&] {
                    constexpr uint leans = 64U;
                    const uint4 depths = words(cell, ~grade.field);
                    const float3 own = unit_draws(depths.w, 3U).xyz;
                    const float3 lean = lanes_of<3, float>([&](const int lane) { return stock.clustering.alike(own[lane], at.shifted(place), branch(stock.seed, leans + uint(lane))); });
                    return placed(stock, {depths, place, 0.5F * size, grade.index, lie, lean}, held, step);
                };
                return size > 0.0F && metal::length_squared(column.offset(place, lift)) < room * room ? stood() : held;
            };
            return distance < reach * reach ? sized() : held;
        };
        return metal::dot(middle, normal) < highest + diagonal && metal::length_squared(column.offset(middle, lift)) <= outer * outer ? sampled() : held;
    };
    return fold_groups(Steps<particle_visits>(rows.count() * (particle_span + 1U)), rows.count(), initial, opened, visit);
}

// --- [EXPOSURE]

template <typename Rich, typename... Around>
[[gnu::always_inline]] inline auto material_packing::settled(const Surface_location at, const Particle_exposure wash, const Rich rich, const float richest, const Around... around) const -> Packed {
    struct Hit {
        Particle_site site;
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

    struct Contacts {
        Seen front;
        Seen back;
    };

    constexpr float standing_height = 0.1875F;
    constexpr float socket_height = 1.0F / 3.0F;
    const material_exposure exposure = wash.settings;
    const float debonding = exposure.debonding;
    const float stand = debonding > 0.0F ? 0.5F * grading.coarsest() : 0.0F;
    const Dual<2> level = wash.level + stand;
    const Dual<2> depth = wash.depth + stand;
    const Dual<2> losing = wash.losing();
    const float3 normal = at.normal();
    const float3 area = metal::cross(at.dx, at.dy);
    const Dual<2> pixel = at.pixel();
    const Dual<2> half_pixel = 0.5F * pixel;
    const auto location = [&](const Dual<2>& elevation) { return at.moved(normal, elevation); };
    const Surface_location cut = location(level);
    const Dual<2> opened = max(depth, 0.0F);
    const Dual<2> washed = opened.value > metal::min(film, grading.coarsest()) ? opened : Dual<2>();
    const Surface_column column{normal, washed.value};
    const Dual<2> removed = exposure.cut - level;
    const Particle_grades grades = particle_grades(*this, richest);
    const Dual<2> content = min(clustering.crowd(cut, seed).enriched(rich(cut)).content, safe_div(particle_crowding, volume, 1.0F));
    const auto fillet = [&](const Particle_grade& grains) { return metal::min(exposure.fillet, 0.5F * grains.opening); };
    const auto margin = [&](const Particle_grade& grains) { return metal::max(grains.film, fillet(grains)); };
    const auto clarity = [&](const Particle_grade& grains) { return frequency_clamp(pixel / grains.sizes.fine); };
    const auto counted = [&](const Particle_grade& grains) { return grains.resolved(washed, margin(grains) + pixel); };
    const Dual<2> entered = removed + opened;
    const auto covered_by = [&](const Dual<2>& fraction) {
        constexpr float flattest = 0.01F;
        const float spread = metal::max(exposure.proud, flattest);
        const auto grown = [](const Dual<2>& reached) { return smoothstep(0.0F, 1.0F, reached); };
        const Dual<2> within = grown(fraction - 0.5F * spread);
        return within + (grown(fraction) - within) / spread;
    };
    const auto enriched = [&](const float halvings) { return rolled.reach > 0.0F ? 1.0F + exp(max(entered, 0.0F) * -rolled.rate(halvings)) * (rolled.content - 1.0F) : Dual<2>(1.0F); };

    struct Crossed {
        Dual<2> area;
        Dual<2> chords;
    };

    const auto crossed = [&](const Particle_sizes& sizes) {
        const float inverse = 1.0F / sizes.diameter();
        const float sunk = drift(sizes.halvings);
        const Dual<2> gathered = sunk < 0.0F ? 1.0F - exp(max(entered, 0.0F) * -inverse) * (sunk * inverse) : Dual<2>(1.0F);
        const Dual<2> bedded = layer > 0.0F ? saturate((layer - removed) * inverse + 0.5F) : Dual<2>(1.0F);
        const Dual<2> behind = content * bedded * gathered * enriched(sizes.halvings) * covered_by((entered - metal::max(sunk, 0.0F)) * inverse) * sizes.share;
        return Crossed{behind, behind * inverse};
    };
    const auto each_grade = [&](const auto start, const auto step) {
        return fold(grades.rounds(), start, [&](const uint index, const auto& held) __attribute__((always_inline)) { return grades.steps[index].sizes.share > 0.0F ? step(index, held) : held; });
    };
    const Crossed whole = each_grade(Crossed{}, [&](const uint index, const Crossed held) {
        const Crossed own = crossed(grades.steps[index].sizes);
        return Crossed{held.area + own.area, held.chords + own.chords};
    });
    const Dual<2> path_length = opened * 1.5F;
    const Dual<2> paths = whole.chords * path_length;
    const Dual<2> remaining = saturate(1.0F - whole.area);
    const float clear = metal::exp(-paths.value);
    const float mean = exprel(-paths.value, clear);
    const auto shallow = [&] {
        constexpr int terms = 7;
        return unrolled<0, terms>(0.0F, [&](const int term, const float higher) { return metal::fma(paths.value, higher, clear) / float(terms + 2 - term); });
    };
    const float second_moment = paths.value < 0.5F ? shallow() : (2.0F * (mean - clear) / paths.value - clear) / paths.value;
    const float first_moment = 0.5F * metal::fma(paths.value, second_moment, clear);
    const Dual<2> visible_depth = path_length * paths.mapped(mean, -first_moment, second_moment);
    const auto domed = [](const float rise) {
        const float left = metal::max(1.0F - rise, particle_least);
        return metal::max(-2.0F * metal::log(left) / (1.0F - metal::min(left * left, 1.0F - FLT_EPSILON)) - 1.0F, 0.0F);
    };

    struct Revealed {
        metal::array<float, material_packing_grades> drawn MEANING("Share of the particles' outline the search and the pixel resolve") = {};
        Particle_fines fines;
        Dual<2> resolved;
        Dual<2> area;
        Dual<2> relief;
        float narrow = 0.0F;
        float section = 0.0F;
        float power = 0.0F;
    };

    const Revealed revealed = each_grade(Revealed{}, [&](const uint index, const Revealed& held) __attribute__((always_inline)) {
        const Particle_grade grains = grades(index);
        const Crossed own = crossed(grains.sizes);
        const Dual<2> shown = own.area + own.chords * (remaining * visible_depth);
        const Dual<2> clear_share = clarity(grains);
        const Dual<2> seen = clear_share.value > 0.0F ? counted(grains) * clear_share : Dual<2>();
        const float size = grains.sizes.diameter();
        const Dual<2> stands = min(max(wash.depth, 0.0F), 0.5F * size) * (1.0F - debonding) + size * standing_height * debonding;
        const Dual<2> rise = mix(stands, -size * metal::mix(socket_height, standing_height, debonding), losing);
        const Dual<2> fine = shown * (1.0F - seen);
        const float dome = domed(metal::mix(max(wash.depth, 0.0F).value / size, standing_height, debonding)) + losing.value * domed(losing.value);
        const auto entered_with = [&] {
            Revealed next = held;
            next.drawn[index] = seen.value;
            next.fines.shares[index] = fine;
            return next;
        };
        return with<&Revealed::resolved, &Revealed::area, &Revealed::relief, &Revealed::narrow, &Revealed::section, &Revealed::power>(entered_with(),
            held.resolved + shown * seen,
            held.area + fine,
            held.relief + fine * rise,
            held.narrow + fine.value / size,
            held.section + grains.sizes.share * size * size,
            held.power + shown.value * (1.0F - seen.value * seen.value) * dome);
    });
    const Dual<2> fine_area = revealed.area;
    const auto fines = with<&Particle_fines::breadth>(revealed.fines, safe_div(fine_area.value, revealed.narrow, INFINITY));
    const Dual<2> available = (1.0F - revealed.resolved).mapped(metal::fma(remaining.value, clear, fine_area.value), 1.0F);
    const auto porosity = [&] {
        const float section = (M_PI_F / 5.0F) * revealed.section / volume;
        const float spacing = metal::sqrt(section / volume);
        const float scatter = (1.0F - volume) * section / (volume * (section + metal::length(area)));
        const Dual<2> crowd = undulation(cut, spacing, branch(seed, material_packing_grades));
        const Dual<2> count = Unevenness<Dual<2>>{crowd, metal::saturate(1.0F - crowd.variance)}(metal::sqrt(metal::log(1.0F + scatter)));
        return min(count, available / fine_area);
    };
    const Dual<2> density = exposure.hold >= 1.0F && fine_area.value > 0.0F ? porosity() : Dual<2>(1.0F);
    const Dual<2> fraction = fine_area.value > 0.0F ? saturate(density * fine_area / available) : Dual<2>();
    const Dual<2> hidden = at.hidden(revealed.power * density.value) + (fine_area.value > 0.0F ? density * revealed.relief / available : Dual<2>());
    const Dual<2> binder = hidden - depth;
    const bool flat = column.depth == 0.0F;
    const bool loosening = wash.hold.value + exposure.hold_spread + exposure.loosening + debonding > 0.0F;
    const float2 squares(metal::length_squared(at.dx), metal::length_squared(at.dy));
    const float skew = metal::dot(at.dx, at.dy);
    const float3 determinant(metal::length_squared(area));
    const metal::float2x3 pixels(safe_div(squares.y * at.dx - skew * at.dy, determinant), safe_div(squares.x * at.dy - skew * at.dx, determinant));
    const auto middle = [&](const Dual<2>& field, const float3 center) { return field.value + metal::dot(field.slope, center * pixels); };
    const auto setting = [&](const Particle_site site) -> Particle_setting {
        if constexpr (sizeof...(Around) > 0U) {
            const float width = 2.0F * site.breadth;
            const Surface_location place{
                at.point + site.center - normal * metal::dot(site.center, normal),
                safe_normalize(at.dx) * metal::max(width, metal::length(at.dx)),
                safe_normalize(at.dy) * metal::max(width, metal::length(at.dy))
            };
            return (..., around(place));
        } else {
            return {wash.level.value, middle(wash.depth, site.center), middle(wash.hold, site.center)};
        }
    };

    const auto seating = [&](const Particle_site site) { return particle_seating * site.breadth * grades.girth + grades(site.grade).film; };
    const auto summit = [&](const Particle_site site, const Particle_shape& form) { return metal::min(0.0F, metal::dot(site.center, normal) + form.height); };

    struct Placement {
        Dual<2> plane;
        Dual<2> center;
        Dual<2> height;
    };

    const auto placement = [&](const Particle_site site, const Particle_shape& form) {
        const float above = metal::dot(site.center, normal);
        const Dual<2> offset = with<&Dual<2>::value>(at.along(-normal), above);
        const Dual<2> plane = site.setback > 0.0F ? level + offset.mapped(site.setback, site.pressed) : level;
        return Placement{plane, (offset - plane).mapped(above, 1.0F), form.height};
    };
    const auto on_face = [&](const Dual<3>& field, const Dual<2>& elevation) { return along(field, location(elevation)); };
    const auto crossing = [&](const Dual<3>& skin, const Dual<2>& plane, const float below, const Dual<2> inset) {
        const float rate = safe_div(-1.0F, metal::dot(skin.slope, normal));
        const float2 rise = (location(plane - below).differential(skin.slope) - inset.slope) * rate;
        const auto bend = on_face(skin, plane + Dual<2>(-below, rise)).curvature;
        return Dual<2>(-below, rise, (bend - inset.curvature) * rate);
    };
    const auto resting = [&](const Particle_contact& section, const Dual<2>& plane, const float below) {
        return below == 0.0F ? Dual<2>() : below == column.depth ? -washed : crossing(section.tangent, plane, below, 0.0F);
    };
    const auto projected = [&](const Particle_contact& section, const Dual<2>& rise) {
        const Dual<2> skin = on_face(section.skin, rise);
        return length(gradient(skin.without_unresolved_variance())) / on_face(section.magnitude, rise);
    };
    const auto centroid_shift = [&](const Particle_contact& section, const Dual<2>& rise, const Dual<2>& width) {
        return Particle_cover<Dual<2>>::centroid(on_face(section.edge, rise), width) * on_face(section.magnitude, rise);
    };
    const auto crest = [&](const Hit& hit, const Particle_shape& form, const Particle& body, const Placement& place, const auto shift) {
        return hit.top == -summit(hit.site, form) ? place.center + place.height : crossing(body.gauge<true>(column.below(hit.top)).skin, place.plane, hit.top, hit.filtered ? shift() : Dual<2>());
    };

    struct Grip {
        float kept = 1.0F;
        float loose = 0.0F;
        bool split = false;
    };

    const auto grip = [&](const Particle_site site, const Placement& place, const Dual<2> support) {
        const float3 draw = unit_draws(site.depths.w, 1U).xyz;
        const bool split = debonding > 0.0F && draw.y >= debonding;
        const Particle_setting own = setting(site);
        const float above = place.center.value + wash.level.value - own.level;
        const float propped = metal::min(metal::max(own.depth + stand, 0.0F), metal::max(middle(support, site.center) - seating(site), 0.0F));
        const float reach = safe_div(0.5F, place.height.value);
        const float buried = metal::saturate(0.5F - (above + propped) * reach);
        const float needed = metal::max(own.hold + exposure.hold_spread * (2.0F * draw.x - 1.0F), debonding > 0.0F ? 0.5F : -INFINITY);
        const float reserve = buried - needed;
        const float hidden_spread = sizeof...(Around) > 0U ? 0.0F : metal::sqrt(wash.hold.variance + (level.variance + opened.variance) * reach * reach);
        const bool held = hidden_spread > 0.0F ? draw.z < normal_survival(-reserve / hidden_spread) : reserve >= 0.0F;
        return Grip{float(split || held), split || exposure.loosening <= 0.0F ? 0.0F : metal::saturate(1.0F - reserve / exposure.loosening), split};
    };
    const auto graded = [&](const uint index, const Contacts& previous) __attribute__((always_inline)) {
        const Seen& held = previous.front;
        const float cutoff = flat ? held.first.order : metal::min(previous.back.first.order, held.first.order + half_pixel.value);
        struct Pair {
            Hit first;
            Hit runner_up;
        };

        const Particle_grade grains = grades(index);
        const float visibility = revealed.drawn[index];
        const float beside = margin(grains) + pixel.value;
        const float climb = fillet(grains);
        const bool constrained = held.first.distance < INFINITY;
        const bool supported = !flat && loosening && held.first.distance < 0.0F && held.first.attached;
        const auto pressure = [&](const Hit& hit) { return hit.site.mass() * (hit.distance - 0.5F * grains.film); };
        const auto offered = [&](const Pair& so, const Hit& found) {
            const auto before = [&](const Hit& other) {
                const auto closer = [&] {
                    const float difference = pressure(found) - pressure(other);
                    return difference != 0.0F ? difference < 0.0F : found.site.depths.w < other.site.depths.w;
                };
                return found.order != other.order ? found.order < other.order : closer();
            };
            const bool visible = found.distance < beside && found.order < cutoff && before(so.runner_up);
            return visible ? before(so.first) ? Pair{found, so.first} : Pair{so.first, found} : so;
        };
        const Particle_shape foundation = constrained ? particle_shape(*this, held.first.site, normal) : Particle_shape{};
        const Particle coarser = constrained ? foundation.formed(held.first.site, shape) : Particle{};
        const auto supporting_depth = [&] {
            const Hit other = held.first;
            const Placement place = placement(other.site, foundation);
            const auto shift = [&] {
                const Particle_contact section = coarser.gauge<true>(column.below(other.seat), normal);
                const Dual<2> rise = place.plane + resting(section, place.plane, other.seat);
                return centroid_shift(section, rise, projected(section, rise));
            };
            return debonding > 0.0F && other.top == column.depth ? washed : -crest(other, foundation, coarser, place, shift);
        };
        const float closest = grains.film + 0.5F * particle_seating * grains.sizes.fine * grains.girth;
        const Dual<2> support = !supported ? Dual<2>(FLT_MAX) : held.first.top <= closest ? Dual<2>() : supporting_depth();
        const float clearance = constrained && flat ? grains.film - coarser.gauge(float3(0.0F)).distance() : -INFINITY;
        const auto intersected = [&](const Pair& so, const Particle_site site, const Particle_shape& form) {
            const Particle body = form.formed(site, shape);
            const Placement place = placement(site, form);
            const Grip bond = loosening ? grip(site, place, support) : Grip{};
            const float loose = bond.loose;
            const float kept = bond.kept;
            const auto lost = [&] { return Particle_section{column.depth, body.gauge(column.below(column.depth)).distance()}; };
            const Particle_section section = kept == 0.0F || bond.split ? lost() : column.closest(body, beside);
            const auto weighed = [&] {
                const float2 floor = section.seat == column.depth ? washed.slope * metal::dot(normal, section.direction) : float2(0.0F);
                const float width = metal::length(location(place.plane - section.seat).differential(section.direction) - floor);
                const float peak = -summit(site, form);
                const bool standing = !bond.split && section.seat > peak && kept > 0.0F && section.distance < 0.5F * width;
                const float inset = standing ? Particle_cover<float>::centroid(section.distance, width) * section.magnitude : 0.0F;
                const float top = standing ? column.crossing(body, peak, section.seat, inset) : section.seat;
                const float gap = constrained ? grains.film - coarser.gauge(column.below(top)).distance() : -INFINITY;
                const float distance = metal::max(section.distance, gap);
                const auto elevation = [&] {
                    const float crack = loose * exposure.gap;
                    const auto cover = Particle_cover<float>::over(distance + crack, width, visibility, loose, crack, climb, opened.value);
                    return metal::mix(cover.climb, -top - binder.value, cover.share) - cover.groove;
                };
                const float rise = kept > 0.0F ? kept * elevation() : 0.0F;
                const float order = rise > 0.0F ? -rise : metal::max(distance, 0.0F);
                return offered(so, Hit{site, distance, order, section.seat, top, kept > 0.0F, inset > 0.0F});
            };
            return section.distance < beside ? weighed() : so;
        };
        const auto ranked = [&](const Pair& so, const Particle_site site, const Particle_shape& form) {
            const auto sliced = [&] {
                const float distance = metal::max(form.formed(site, shape).gauge(float3(0.0F)).distance(), clearance);
                return offered(so, Hit{site, distance, metal::max(distance, 0.0F)});
            };
            const auto raised = [&] {
                const float ceiling = metal::min(cutoff, so.runner_up.order);
                const float lift = visibility * (metal::max(summit(site, form) - binder.value, 0.0F) + climb);
                return lift < -ceiling ? so : intersected(so, site, form);
            };
            return flat ? sliced() : raised();
        };
        const auto searched = [&] {
            const float horizon = cutoff < -climb ? metal::max(0.0F, cutoff + climb - binder.value) : column.depth;
            const Surface_column path{normal, metal::min(column.depth, horizon)};
            const float sunk = drift(grains.sizes.halvings);
            const float held_behind = removed.value - metal::max(sunk, 0.0F);
            const Particle_window window{grains, path, lattice_at(cut.point, 1.0F / grains.pitch), cut, held_behind, metal::max(-sunk, 0.0F), beside, exposure.proud};
            const Pair made = window.through(*this, Pair{}, [&](const Surface_location there) { return rich(there) * (1.0F / richest); }, ranked);
            const Seen candidate{made.first, made.runner_up, held.first, support};
            const Seen adjacent{made.runner_up, made.first, held.first, support};
            return made.first.order >= cutoff            ? previous
                   : made.first.order < held.first.order ? Contacts{candidate, made.runner_up.order < held.first.order ? adjacent : held}
                                                         : Contacts{held, candidate};
        };
        const bool blocked = flat && constrained && (clearance >= beside || metal::max(clearance, 0.0F) >= held.first.order);
        return blocked ? previous : searched();
    };
    const bool exposed = removed.value > 0.0F || column.depth > 0.0F;
    const auto open = [&](const Contacts& pair) { return pair.front.first.order > (flat ? 0.0F : metal::min(0.0F, binder.value)); };
    const Contacts contacts = fold(grades.rounds(), Contacts{}, [&](const uint index, const Contacts& pair) { return exposed && revealed.drawn[index] > 0.0F ? graded(index, pair) : pair; }, open);

    const bool crossing_faces = contacts.back.first.order < metal::min(0.0F, contacts.front.first.order + half_pixel.value) && (contacts.front.first.top > 0.0F || contacts.back.first.top > 0.0F);

    struct Drawn {
        Aggregate_sample body;
        Dual<2> prominence MEANING("Height its rim reaches in view over the host");
    };

    const auto sampled = [&](const Seen& seen) -> Drawn {
        const Particle_site site = seen.first.site;
        const Particle_shape form = particle_shape(*this, site, normal);
        const Particle body = form.formed(site, shape);
        const Particle_grade grains = grades(site.grade);
        const float climb = fillet(grains);
        const float radius = site.breadth * grains.girth;
        const float seat = seen.first.seat;
        const Particle_contact nearest = body.gauge<true>(column.below(seat), normal);
        const Placement place = placement(site, form);
        const Grip bond = loosening ? grip(site, place, seen.support) : Grip{};
        const bool lost = bond.kept == 0.0F;
        const float crack = lost ? 0.0F : bond.loose * exposure.gap;
        const Dual<2> rest = resting(nearest, place.plane, seat);
        const Dual<2> contact_level = place.plane + rest;
        const Dual<2> outline = on_face(nearest.edge, contact_level);
        const Dual<2> span_at_face = flat || lost ? Dual<2>() : projected(nearest, contact_level);
        const float3 touch = column.below(seen.first.top);
        const bool seated = seen.first.top == seat;
        const auto inset = [&] { return centroid_shift(nearest, contact_level, span_at_face); };
        const Dual<2> face = seated ? rest : seen.first.top == 0.0F ? Dual<2>() : crest(seen.first, form, body, place, inset);
        const Dual<2> own = seated ? outline : seen.first.top > 0.0F ? Dual<2>() : on_face(body.gauge<true>(touch).edge, place.plane + face);
        const auto parted = [&](const Hit& other, const float part) {
            const auto adjacent = [&] {
                const Particle_shape neighbor = particle_shape(*this, other.site, normal);
                const Particle grain = neighbor.formed(other.site, shape);
                const Dual<2> plane = placement(other.site, neighbor).plane;
                return on_face(grain.gauge<true>(touch).edge, plane + face);
            };
            return other.distance < INFINITY ? own * (1.0F - part) - adjacent() * part + grains.film * part : Dual<2>(-FLT_MAX);
        };
        const float other_mass = seen.runner_up.site.mass();
        const float part = other_mass / (site.mass() + other_mass);
        const bool cut_through = flat || lost || bond.split || (seen.first.top == 0.0F && seen.runner_up.top == 0.0F);
        const float3 apart = (unit_draws(site.depths.w, 2U).xyz - 0.5F) * (radius * float(1U << 10U)) * form.frame;
        const auto framed = [&](const Dual<2>& height) { return metal::transpose(form.frame) * with<&Surface_location::point>(location(place.plane + height), normal * height.value - site.center); };
        const Surface_location foot = framed(rest);
        const auto cleaved = [&](const Dual<2>& skin) { return shape.broken > 0.0F ? max(skin, foot.along(float3(0.0F, 0.0F, 1.0F)) - form.radii.z * (1.0F - 2.0F * shape.broken)) : skin; };
        const Dual<2> worn = outline + shape.worn(foot, apart, site.breadth, site.depths.w);
        const Dual<2> rim = cleaved(worn);
        const Dual<2> boundary = cut_through ? max(rim, parted(seen.runner_up, part)) : rim;
        const Dual<2> gap = parted(seen.coarser, 1.0F);
        const Dual<2> bounds = max(boundary, gap);
        const float rounding = 4.0F * seating(site);
        const Dual<2> wall = max(grains.film - wash.clearance, bounds - rounding);
        const Dual<2> meeting = max(1.0F - abs(bounds - wall) * (1.0F / rounding), 0.0F);
        const Dual<2> edge = max(bounds, wall) + squared(meeting) * (0.25F * rounding) + crack;
        const Dual<2> width = flat || lost ? length(gradient(edge.without_unresolved_variance())) : span_at_face;
        const Dual<2> visible = counted(grains) * clarity(grains);
        const float blend = shape.fading * site.breadth;
        const auto covered = [&](const Dual<2>& reached) {
            return Particle_cover<Dual<2>>::over(reached + 0.5F * blend, blend > 0.0F ? length(width, Dual<2>(blend)) : width, visible, bond.loose, crack, climb, opened);
        };
        const Dual<2> cavity = shape.wall > 0.0F ? cleaved(worn + shape.wall * site.breadth) : Dual<2>(FLT_MAX);
        const auto filled = covered(edge);
        const auto cover = shape.wall > 0.0F ? with<&Particle_cover<Dual<2>>::share>(filled, max(filled.share - covered(cavity).share, 0.0F)) : filled;

        struct Socket {
            Dual<2> vacancy;
            Dual<2> bottom;
        };
        const auto hollow = [&] {
            const auto floor = [&] {
                const Dual<2> shift = centroid_shift(nearest, place.plane - washed, length(gradient(outline.without_unresolved_variance())));
                const float limit = metal::max(column.depth, -metal::dot(site.center, normal) + form.height);
                const float below = column.crossing(body, limit, column.depth, shift.value);
                return below == column.depth ? -washed : below == limit ? place.center - place.height : crossing(body.gauge<true>(column.below(below)).skin, place.plane, below, shift);
            };
            return Socket{cover.share, cover.share.value > 0.0F ? floor() : binder};
        };
        const auto [vacancy, bottom] = lost ? hollow() : Socket{};
        const Dual<2> top = lost ? bottom : face;
        const Dual<2> sill = binder + cover.climb;
        const Dual<2> solid = cover.share.value > 0.5F ? mix(face, sill, 1.0F - cover.share) : mix(sill, face, cover.share);
        const Dual<2> relief_at_face = bond.kept * (solid - cover.groove) + vacancy * bottom + (1.0F - bond.kept - vacancy) * binder;
        const auto raised = [&] {
            const auto rise = Particle_cover<Dual<2>>::over(max(rim, gap) + crack, span_at_face, visible, bond.loose, crack, climb, opened);
            return (bond.kept * (mix(rise.climb, face - binder, rise.share) - rise.groove)).without_unresolved_variance();
        };
        return {
            .body =
                {.edge = shape.wall > 0.0F ? max(edge, -cavity) : edge,
                    .share = cover.share * bond.kept,
                    .vacancy = vacancy,
                    .relief = relief_at_face + stand,
                    .crown = top + stand,
                    .hollow = vacancy.value > 0.0F ? max(binder - bottom, 0.0F) : Dual<2>(),
                    .visible = visible,
                    .stock = framed(top),
                    .center = site.center,
                    .origin = apart,
                    .breadth = 2.0F * site.breadth,
                    .loosened = bond.loose,
                    .grade = site.grade,
                    .element = site.depths.w},
            .prominence = crossing_faces ? raised() : Dual<2>()
        };
    };
    const auto answered = [&](const Seen& seen) { return seen.first.distance < INFINITY ? sampled(seen) : Drawn{.body = {.edge = FLT_MAX, .relief = binder + stand, .stock = location(wash.level)}}; };
    const Drawn front = answered(contacts.front);
    const Drawn behind = crossing_faces ? answered(contacts.back) : Drawn{};
    const auto overlapped = [&] {
        const Dual<2> difference = behind.prominence - front.prominence;
        const Dual<2> extent = min(half_pixel, front.prominence + behind.prominence);
        const auto relative = [&] {
            const float height = difference.value / extent.value;
            const float2 rate = (difference.slope - height * extent.slope) / extent.value;
            const auto change = Dual<2>::outer(rate, extent.slope);
            const auto bend = (difference.curvature - height * extent.curvature - change - metal::transpose(change)) / extent.value;
            return smoothstep(-1.0F, 1.0F, Dual<2>(height, rate, bend));
        };
        return extent.value > 0.0F ? relative() : Dual<2>(float(difference.value > 0.0F));
    };
    return {front.body, behind.body, crossing_faces ? overlapped() : Dual<2>(), fraction, fines};
}

template <typename Rich, typename... Around>
[[gnu::always_inline]] inline auto material_packing::met(const Surface_location at, const Particle_exposure wash, const Rich rich, const float richest, const Around... around) const -> Packed {
    return laid().settled(at, wash, rich, richest, around...);
}

[[gnu::always_inline]] inline auto material_packing::met(const Surface_location at, const Particle_exposure wash) const -> Packed {
    return met(at, wash, [](const Surface_location) { return Dual<2>(1.0F); }, 1.0F);
}

[[gnu::always_inline]] inline auto material_packing::met(const Surface_location at) const -> Packed { return met(at, {.settings = {.cut = grading.coarsest()}}); }

[[gnu::always_inline]] inline auto material_packing::pores(const Surface_location at) const -> Packed { return met(at, {.settings = {.cut = grading.coarsest(), .hold = 1.0F}}); }

// --- [MINERAL_COMPOSITION]

inline auto Aggregate_sample::lining(const float thickness) const -> Dual<2> {
    const Dual<2> moved = edge - thickness;
    return (shape_coverage(min(edge, moved)) - shape_coverage(max(edge, moved))) * visible;
}

inline auto Aggregate_sample::textured(const material_roughness& face) const -> Dual<2> { return share.value > 0.0F ? face(stock.shifted(origin), element) : Dual<2>(); }

inline auto material_particle_kind::lying(const float3 host, const float place) const -> material_constituent {
    const auto colored = [&] { return with<&material_constituent::color>(body, packed_float3(tinted(host, metal::mix(float3(dark), float3(pale), place)))); };
    return coloring == material_grain_color_host ? colored() : body;
}

inline auto material_aggregate::hardness(const float matrix) const -> float {
    const auto met = [&](const float halvings) {
        const float2 total = fold(kinds(), float2(0.0F), [&](const uint index, const float2 sum) {
            const float firm = parts.first[index].kind.body.hardness;
            return sum + weight(index, halvings) * float2(firm > 0.0F ? firm : matrix, 1.0F);
        });
        return safe_div(total.x, total.y, matrix);
    };
    const float stone = fold(Steps<material_packing_grades>(packing.grading.steps()), 0.0F, [&](const uint index, const float sum) {
        const Particle_sizes sizes = packing.grading.step(index);
        return sum + sizes.share * met(sizes.halvings);
    });
    return packing.grading.steps() > 0U ? metal::mix(matrix, stone, packing.volume) : matrix;
}

inline auto material_aggregate::mineral(const uint element, const float halvings) const -> uint {
    struct Nearest {
        float wait = INFINITY;
        uint index = 0U;
    };

    const auto sooner = [&](const uint index, const Nearest held) {
        const uint name = parts.first[index].name;
        const float share = weight(index, halvings);
        const float wait = -metal::log(unit_draws(element, packing.seed, 4U, name != 0U ? name : index + 1U).x) / share;
        return share > 0.0F && wait < held.wait ? Nearest{wait, index} : held;
    };
    return fold(kinds(), Nearest{}, sooner).index;
}

[[gnu::always_inline]] inline auto material_aggregate::surface(const Aggregate_sample& found, const material_particle_kind& stone, const float3 host) const -> Particle_mineral {
    constexpr float2 plates(0.6F, 1.4F);
    const uint4 words = pcg(uint4(found.element, 5U, 6U, 7U));
    const float4 draw = unit_draws(words);
    const float4 own = unit_draws(pcg(words));
    const float2 standard = normal_quantile(own.xy);
    const auto figured = [&] {
        const float3 frequency = 1.0F / (stone.pitch * float3(metal::max(stone.stretch, 1.0F), 1.0F, 1.0F));
        const auto field = [&](const uint lane) { return rough(found.stock.shifted(found.origin) * frequency, 1.0F, 0.7F, branch(words.y, lane)); };
        const float width = stone.veining * draw.y;
        const Dual<2> vein = width > 0.0F ? outline_coverage(field(0U), 2.0F * width * max(1.0F + field(2U), 0.0F)) : Dual<2>();
        return max(saturate(2.0F * stone.clouding * draw.z + metal::sqrt(stone.clouding * (1.0F - stone.clouding)) * field(1U)), vein);
    };
    const Dual<2> share = stone.pitch > 0.0F ? figured() : Dual<2>();
    const material_constituent drawn = mixed<Mixing::intimate>(stone.lying(host, own.z), stone.figure, share.value).toned(float3(lognormal(stone.variety, normal_quantile(draw.w))));
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness>(
        drawn.filling(dielectric_surface(), found.breadth < INFINITY ? 0.5F * found.breadth : 0.0F),
        metal::saturate(drawn.roughness * lognormal(stone.roughness_variety, standard.x)),
        float(stone.nacre > 0.0F),
        stone.nacre * metal::mix(plates.x, plates.y, draw.y));
    const float firm = stone.body.hardness;
    const Dual<2> hardness = min(mix(firm, stone.figure.hardness > 0.0F ? stone.figure.hardness : firm, share) * lognormal(stone.hardness_variety, standard.y), 1.0F);
    return {face, stone.rise, firm > 0.0F ? hardness : Dual<2>()};
}

[[gnu::always_inline]] inline auto material_aggregate::mean(const Particle_fines& fines, const float3 host) const -> Particle_mineral {
    struct Sum {
        Constituent_mixture body;
        Dual<2> rise;
        Dual<2> area;
        float square = 0.0F;
    };

    struct Split {
        metal::array<float2, material_packing_grades> rates MEANING("Halvings below the coarsest particle, and one over the weight of all kinds there");
    };

    const Steps<material_packing_grades> sizes(packing.grading.steps());
    const Split split = fold(sizes, Split{}, [&](const uint index, const Split& held) {
        const float halvings = packing.grading.halvings(index);
        Split next = held;
        next.rates[index] = float2(halvings, safe_div(1.0F, weight(halvings)));
        return next;
    });
    const Sum total = fold(kinds(), Sum{}, [&](const uint index, const thread Sum& held) {
        const material_particle_kind stone = parts.first[index].kind;
        const Dual<2> part = fold(sizes, Dual<2>(), [&](const uint size, const Dual<2> sum) { return sum + fines.shares[size].field() * (weight(index, split.rates[size].x) * split.rates[size].y); });
        const float figured = part.value * (stone.pitch > 0.0F ? stone.clouding : 0.0F);
        const Constituent_mixture plain = held.body.joined(stone.lying(host, 0.5F), part.value - figured);
        const float square = (part.value - figured) * stone.body.hardness * stone.body.hardness + figured * stone.figure.hardness * stone.figure.hardness;
        return Sum{figured > 0.0F ? plain.joined(stone.figure, figured) : plain, held.rise + part * stone.rise, held.area + part, held.square + square};
    });
    const material_constituent body = total.body.settled(1.0F);
    const Dual<2> hardness(body.hardness, float2(0.0F), metal::float2x2(0.0F), metal::fdim(safe_div(total.square, total.body.firm.y), body.hardness * body.hardness));
    return {body.surface(), safe_div(total.rise, total.area), hardness};
}

// --- [AGGREGATE_SURFACE]

template <typename Finish, typename... Around>
[[gnu::always_inline]] inline auto material_aggregate::operator()(const Particle_bed bed, const Particle_exposure exposure, const Finish finish, const Around... around) const -> Surface_state {
    constexpr float breadth = 2.0F;
    constexpr float fullest = 0.98F;
    constexpr uint pocket = 72U;
    const thread Surface_state& binder = bed.state;
    const Dual<2> worn = max(binder.surroundings.worn, 0.0F);
    const float open = metal::min(safe_div(packing.air(), 1.0F - packing.laid().volume), fullest);
    const auto pockets = [&] {
        const float width = packing.grading.coarsest();
        return positive_share(undulation(binder.stock, breadth * width, branch(packing.seed, pocket)) + normal_quantile(open)) * (0.5F * width);
    };
    const auto faced = with<&Particle_exposure::settings, &Particle_exposure::depth, &Particle_exposure::level>(exposure,
        with<&material_exposure::cut>(exposure.settings, exposure.settings.cut + worn.value),
        open > 0.0F ? exposure.depth + pockets() : exposure.depth,
        exposure.level + (worn.value - worn).without_unresolved_variance());
    const material_packing poured = with<&material_packing::volume>(packing, weight(0.0F) > 0.0F ? packing.volume : 0.0F);
    const Dual<2> losing = exposure.losing();
    const float body_hardness = poured.volume > 0.0F ? hardness(binder.body_hardness > 0.0F ? binder.body_hardness : binder.hardness.value) : binder.body_hardness;

    struct Laid {
        Surface_state state;
        Dual<2> grains;
    };

    const auto finished = [&](const thread Surface_state& host, const thread Particle_mineral& stone, const thread Aggregate_sample& place, const Dual<2> share, const uint constituent) {
        const Particle_finish work = finish(stone, place);
        const bool named = place.share.value > 0.0F && host.dominated_by(work.surface, share.value);
        const Dual<2> area = with<&Dual<2>::variance>(share, share.value * (1.0F - share.value));
        const Surface_state face = host.replaced(work.surface, share, constituent, host.pores)
                                       .with<&Surface_state::wear, &Surface_state::hardness>(
                                           metal::max(host.wear, work.wear * share.value), stone.hardness.value > 0.0F ? mix(host.hardness, stone.hardness, area) : host.hardness);
        const uint element = host.element != 0U && place.element != 0U ? branch(host.element, place.element) : place.element;
        const Surface_state shown = named ? face.with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent_edge, &Surface_state::constituent_breadth>(
                                                place.stock, element, place.edge, place.edge, place.breadth)
                                          : face;
        return Laid{shown, (work.relief + stone.relief) * share};
    };
    const Packed packed = poured.met(faced.settings.section(binder.stock.moved(binder.stock.normal(), worn)), faced, [](const Surface_location) { return Dual<2>(1.0F); }, 1.0F, around...);
    const auto rendered = [&](const thread Aggregate_sample& found) {
        const auto sanded = [&] {
            const Laid laid = finished(binder, mean(packed.unresolved, bed.host), Aggregate_sample{.stock = binder.stock}, packed.fines * (1.0F - losing), 1U);
            const Surface_state state =
                laid.state.constituent == 1U ? with<&Surface_state::constituent_edge, &Surface_state::constituent_breadth>(laid.state, Dual<2>(), packed.unresolved.breadth) : laid.state;
            return Laid{state, laid.grains};
        };
        const Laid filled = packed.fines.value > 0.0F ? sanded() : Laid{binder, Dual<2>()};
        const auto stony = [&] {
            const uint index = mineral(found.element, packing.grading.halvings(found.grade));
            const material_particle_kind stone = parts.first[index].kind;
            return finished(filled.state, surface(found, stone, bed.host), found, found.share, 2U + index);
        };
        const auto bordered = [&] { return Laid{with<&Surface_state::constituent_edge>(filled.state, max(filled.state.constituent_edge, -found.edge)), Dual<2>()}; };
        const Laid face = found.share.value > 0.0F ? stony() : found.edge.value < FLT_MAX ? bordered() : Laid{filled.state, Dual<2>()};
        const Dual<2> paste = bed.grains * (1.0F - packed.fines) + filled.grains;
        const Dual<2> exposed = 1.0F - (found.share + found.vacancy);
        const Dual<2> pores = mix(binder.pores, losing, packed.fines) * exposed + found.vacancy;
        const Dual<2> pore_depth = found.vacancy.value > 0.0F ? safe_div(binder.pore_depth * (pores - found.vacancy) + found.hollow * found.vacancy, pores) : binder.pore_depth;
        return with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::body_hardness>(face.state, pores, pore_depth, body_hardness)
            .raised(found.relief + paste * exposed + face.grains);
    };
    const Surface_state nearest = rendered(packed.front);
    return packed.overlap.value > 0.0F ? blended(nearest, rendered(packed.behind), packed.overlap) : nearest;
}

[[gnu::always_inline]] inline auto material_aggregate::operator()(const Particle_bed bed, const Particle_exposure exposure) const -> Surface_state {
    const float left = exposure.settings.residue * metal::saturate(1.0F - metal::max(bed.state.surroundings.worn.value, 0.0F) / finest_relief);
    return (*this)(bed, exposure, [&](const thread Particle_mineral& stone, const thread Aggregate_sample& found) {
        const auto patchy = [&] { return positive_share(undulation(found.stock, 0.5F * found.breadth, branch(found.element, 1U)) + normal_quantile(left)).value; };
        const auto filmed = [&] { return phase_mixed(stone.surface, bed.state.surface, left < 1.0F && found.share.value > 0.0F ? patchy() : left); };
        return Particle_finish{.surface = left > 0.0F ? filmed() : stone.surface};
    });
}

// --- [MIX]

[[gnu::always_inline]] inline auto material_mix::cast(const Surface_state held, const Matrix_face face) const -> Surface_state {
    const material_packing sown = aggregate.packing;
    const float coarsest = sown.volume > 0.0F ? sown.grading.coarsest() : 0.0F;
    const Particle_bed bed = matrix.formed(held, with<&Matrix_face::diameter, &Matrix_face::lost>(face, coarsest > 0.0F ? sown.grading.diameter() : 0.0F, face.lost + exposure.recess));
    const Dual<2> lost = face.lost + held.unit.break_depth.field();
    const Dual<2> bare = 1.0F - bed.covered;
    const float open = matrix.skin.thickness > 0.0F ? 1.0F - face.pressed.value : 1.0F;
    const auto grained = [&] {
        const auto grains = with<&material_aggregate::packing>(aggregate, with<&material_packing::film>(sown, sown.film > 0.0F ? sown.film : matrix.skin.thickness));
        return grains(bed,
            {.settings = with<&material_exposure::cut>(exposure, exposure.cut + open * coarsest + lost.value),
                .depth = bare * exposure.recess,
                .level = (lost.value - lost).without_unresolved_variance()});
    };
    return coarsest * (exposure.cut + open + metal::max(held.surroundings.worn.value, 0.0F) + lost.value + bare.value * exposure.recess) > 0.0F ? grained() : bed.surface();
}

[[gnu::always_inline]] inline auto material_mix::formed(const Surface_state held, const Matrix_face face) const -> Surface_state {
    return cast(held, face).with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(held.stock, held.element, held.edge, held.constituent);
}

[[gnu::always_inline]] inline auto material_mix::operator()(const Surface_state held) const -> Surface_state { return formed(held); }

#endif
