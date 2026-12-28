#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_nucleation_generations = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_nucleation_sites {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the starting sites of the largest colonies, one standing in each square of it, 0 for none");
    float delay PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Mean wait of a site before it starts, in the unit of the dose");
    float speed PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a front covers in one unit of dose, 0 for none");
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median speed to the fastest and slowest site") USUAL(0.0F, 2.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of a front from a smooth outline one spacing from its site, over the spacing") USUAL(0.0F, 1.0F);
    uint32_t generations PARAMETER(parameter_unit_one, 0U, 8U, "Sizes of colony, each half as wide and 4 times as many as the one before, 1 at 0");
#ifdef __METAL_VERSION__
    auto speed_moment(const float power) const -> float {
        const float span = power * M_LN2_F * speed_spread;
        return safe_div(metal::sinh(span), span, 1.0F);
    }
#endif
} material_nucleation_sites;

typedef struct SUBJECT(age) material_preference {
    packed_float3 facing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Direction a face must look to take most, out of the wall in the third axis, its length the logarithm of the rate gained")
        USUAL(-3.0F, 3.0F);
    float edge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of raised edges, as the logarithm of the rate, negative for what avoids them");
    float seam PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of the border of a unit and of the cracks through it");
    float pit PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of hollows and of inside corners, where water, soil and cold air stay");
    float shade PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places that see no sky, negative for what needs light");
    float moisture PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of soaked, flooded and splashed places");
    float runoff PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places water runs over and open rain falls on, negative for what rain washes off");
    float soil PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places under loose or settled matter, as sediment, grease or what an earlier cover left") USUAL(-1.0F, 3.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from which an edge, a border, a crack or a hollow is felt, and depth of water or loose matter that counts as full")
        USUAL(0.0005F, 0.05F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the rate between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between rich places") USUAL(0.02F, 2.0F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Rate a place has to beat before anything grows there, over that of an ordinary one, as mold needs a damp wall. 0 grows everywhere")
        USUAL(0.0F, 4.0F);
#ifdef __METAL_VERSION__
    MEANING("Rate of a place over that of an ordinary one") auto operator()(const Surface_state& held, const uint seed, const Dual<2> vigor = 1.0F) const -> Dual<2>;
#endif
} material_preference;

typedef struct SUBJECT(age) material_line_source {
    material_guide distance PARAMETER(parameter_unit_meter,
        0.0F,
        1000.0F,
        "Distance from a crack, a stroke or the edge of a place that was scraped, from which it spreads at the speed of its sites. No line where it follows nothing");
    material_guide arrival PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Dose at which the line opens, or at which a solver says a place is reached. From the start where it follows nothing");
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return distance.stated() || arrival.stated(); }
#endif
} material_line_source;

typedef struct SUBJECT(age) material_fronts {
    material_preference preference MEANING("Where growth starts first and runs fastest");
    material_nucleation_sites sites MEANING("Where it starts and how it spreads from there");
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing. A front from a line alone needs it, as it has no spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed SEED("Draw of the sites");
    float scoring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest starting cut over the site spacing along the drift, 0 for point sources");
    material_guide starts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sites that start, read where each one stands, as under a brush. All of them where it follows nothing");
    material_line_source line MEANING("A line it also spreads from");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return line.stated() || metal::min(sites.spacing, sites.speed) > 0.0F; }

    auto operator()(const Surface_state& held, const Dual<2> dose, const float edge_delay = 0.0F, const Dual<2> vigor = 1.0F) const -> struct Front;
    auto within(const material_nucleation_sites others, const uint index) const -> material_fronts;
    auto drawn(const Surface_state& held, const Dual<2> vigor = 1.0F) const -> struct Front_ground;
#endif
} material_fronts;

typedef struct SUBJECT(form) material_round_body {
    packed_float3 axis PARAMETER(parameter_unit_meter, -1000000.0F, 1000000.0F, "Any point on the upright axis of a round body, as a column, a trunk or a pot, in the coordinates of the object");
    float girth PARAMETER(parameter_unit_meter,
        0.0F,
        1000.0F,
        "Distance around it where what grows is laid out, which closes there and spreads or crowds where the body widens or narrows. 0 for a wall and any body with flat sides") USUAL(0.3F, 6.0F);
#ifdef __METAL_VERSION__
    struct Around {
        Dual<2> place MEANING("Meters around the girth, to the right for someone who faces the body");
        float scale MEANING("Meters around the body here for each of those");
    };

    auto around(const Surface_state& held) const -> Around;
#endif
} material_round_body;

static_assert(sizeof(material_round_body) == 16U);
static_assert(sizeof(material_nucleation_sites) == 24U && alignof(material_nucleation_sites) == 4U);
static_assert(sizeof(material_preference) == 56U && sizeof(material_line_source) == 144U && sizeof(material_fronts) == 320U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

struct Ground_frame {
    metal::float3x3 axes MEANING("Right, down and out for someone who faces the surface upright, the same on every chart of an object, and those of the material where it lies in its plane");
    metal::float2x2 pull MEANING("That right and down along the first two, shorter the flatter the face lies");
    bool flat;

    static auto of(const Surface_state& held) -> Ground_frame {
        const auto& around = held.surroundings;
        const metal::float3x3 raster = surface_axes(held.site);
        const float3 right = raster * float3(around.along_gravity(float2(1.0F, 0.0F)), 0.0F);
        const float3 down = raster * float3(around.along_gravity(float2(0.0F, 1.0F)), 0.0F);
        const float3 slant(metal::length(down));
        const bool drawn = around.rightward * held.site.outward > 0.0F;
        return !spatial_guides() && drawn && metal::all(float2(held.site.dx.z, held.site.dy.z) == 0.0F)
                   ? Ground_frame{metal::float3x3(1.0F), metal::float2x2(right.xy, down.xy), true}
                   : Ground_frame{metal::float3x3(safe_div(right, slant, raster[0] * around.rightward), safe_div(down, slant, raster[1]), raster[2]), metal::float2x2(slant.x), false};
    }
};

struct Front {
    struct Draws {
        Dual<2> x;
        Dual<2> y;
        float z;
        float w;
    };

    Dual<2> age;
    Dual<2> depth = -1.0F / FLT_EPSILON;
    Dual<2> seam;
    Dual<2> radius;
    Dual<2> covered;
    Dual_vector<2, 2> offset;
    Draws draws;
    uint parent;
    float size;
    float since;
    bool from_line = false;

    auto beyond(const float reach) const -> Dual<2> { return reach > 0.0F ? exp(min(depth, 0.0F) * (1.0F / reach)) : Dual<2>(); }
};

struct Front_entry {
    Dual<2> arrival;
    Dual<2> path;
    float wait;
    uint name;
    bool open = false;
};

struct Front_border {
    float2 extent MEANING("Half the sides of the piece it borders");
    float delay;
    float unseen MEANING("Share of that border a texel no longer shows") = 0.0F;
};

struct Front_outline {
    Dual<2> away;
    Dual<2> offset;

    Front_outline(const Dual<2> cells, const Dual<2> deviation)
        : away(cells), offset(deviation * powr(cells, 1.0F / 3.0F)) {}

    template <typename T>
    static auto distance(const T path, const T deviation) -> T {
        return primal(deviation) >= 0.0F ? path + deviation : path * path / (path - deviation);
    }

    auto distance(const Dual<2> path) const -> Dual<2> { return distance(path, offset); }

    auto radius(const Dual<2> travel) const -> Dual<2> { return offset.value >= 0.0F ? max(travel - offset, 0.0F) : 0.5F * (travel + sqrt(travel * (travel - 4.0F * offset))); }
};

struct Colony {
    float2 origin;
    float wait;
    float pace;
    float2 cut;
    float outlet;
    float near MEANING("Share of it this face takes, 0 where it never starts and less than 1 where its site lies over a third of a cell above or below a bent face");
};

struct Front_ground {
    material_nucleation_sites sites;
    uint seed;
    material_guide starts;
    Surface_location at;
    Dual<2> rate;
    float3 waves MEANING("Longest wavelength of the outline, right, down and out");
    float span MEANING("Meters over which an outline strays by its whole deviation");
    float scoring;
    float carry MEANING("Way the drift goes over that of a front");
    float2 axis;
    float2 cell;
    Repeating_lattice lattice;
    bool flat MEANING("Sites stand in the plane of the material. On a bent body they fill it, one to each cube, and those beside the face count");
    metal::float3x3 axes MEANING("Along the drift, across it and out of the face");
    float3 point;
    Dual<2> along;
    Dual<2> across;

    auto counted() const -> metal::float2x2 { return lattice.inverse * rotation(axis); }

    auto cells(const float3 way) const -> float3 { return float3(lattice.inverse * way.xy, flat ? 0.0F : way.z / sites.spacing); }

    auto place(const int size) const -> float3 { return metal::ldexp(cells(point), int3(size)); }

    auto corner(const float3 seat) const -> int3 { return metal::select(int3(metal::floor(seat)), int3(0), bool3(false, false, flat)); }

    auto away(const Dual<2> x, const Dual<2> y, const int size) const -> Dual<2> { return max(length(counted() * Dual_vector<2, 2>{{{x, y}}}) * metal::ldexp(1.0F, size), FLT_EPSILON); }

    auto footprint() const -> Dual<2> {
        const auto steps = counted() * Dual_vector<2, 2>{{{along.without_unresolved_variance(), across.without_unresolved_variance()}}};
        return max(length(gradient(steps[0])), length(gradient(steps[1])));
    }

    auto named(const int4 site) const -> int4 { return int4(lattice.wrapped(site.xy, site.w), site.zw); }

    auto started() const -> float { return starts.stated() ? metal::saturate(starts(at).value) : 1.0F; }

    auto strayed(const int size) const -> Dual<2> {
        const float scale = metal::ldexp(1.0F, -size);
        const auto noise = [&] { return rough(at, waves * scale, brownian, branch(seed, 18U + uint(size))).without_unresolved_variance(); };
        return sites.raggedness > 0.0F ? noise() * (sites.raggedness * span * scale) : Dual<2>();
    }

    auto colony(const int4 site) const -> Colony {
        const int4 name = named(site);
        const float4 draws = unit_draws(name, seed);
        const float4 later = flat && !starts.stated() ? float4(0.0F) : unit_draws(name, seed + 2U);
        const float3 scar = scoring > 0.0F ? unit_draws(name, seed + 1U).xyz : float3(0.0F);
        const float side = metal::ldexp(sites.spacing, -site.w);
        const float3 center(lattice.cell * metal::ldexp(float2(site.xy) + draws.xy, int2(-site.w)), flat ? 0.0F : (float(site.z) + later.z) * side);
        const float3 own = center * axes;
        const float3 middle = spatial_guides() ? center : float3(rotation(axis) * own.xy, 0.0F);
        const bool opens = !starts.stated() || later.w < starts.mean(middle, metal::float2x2(0.0F));
        return {
            own.xy,
            -sites.delay * metal::log(draws.z),
            sites.speed * metal::ldexp(metal::exp2(sites.speed_spread * (2.0F * draws.w - 1.0F)), -site.w),
            scar.xy * metal::ldexp(scoring * cell.x, -site.w - 1),
            scar.z,
            !opens ? 0.0F
            : flat ? 1.0F
                   : 1.0F - metal::smoothstep(0.35F, 0.65F, metal::abs(metal::dot(point, axes[2]) - own.z) / side)
        };
    }

    template <typename T>
    MEANING("Way growth covers to a place from its site while the drift carries it on, along the drift and across it") auto reached(const T ahead_of, const T beside) const -> T {
        const bool carried = carry >= 1.0F;
        const float widening = carried ? metal::rsqrt(metal::max((carry - 1.0F) * (carry + 1.0F), FLT_MIN)) : 0.0F;
        const T ahead = carried ? max(ahead_of, 0.0F) : ahead_of;
        const T inside = carried ? min(max(beside, -ahead * widening), ahead * widening) : beside;
        const T bent = inside * carry;
        const T squared = ahead * ahead + inside * inside;
        const T root = sqrt(max(squared - bent * bent, 0.0F));
        const T swept = ahead * carry + root;
        const T travelled = primal(ahead) < 0.0F ? (root - ahead * carry) * (1.0F / ((1.0F - carry) * (1.0F + carry))) : primal(swept) > 0.0F ? squared / swept : T();
        return carried ? travelled + length(ahead_of - ahead, beside - inside) : travelled;
    }

    template <typename T>
    struct Arrival {
        T arrival;
        T along;
        T across;
        T path;
        float pace;
        float wait;

        auto depth(const T exposure) const -> T { return (exposure - arrival) * pace; }
    };

    template <typename T>
    [[gnu::always_inline]] auto arrived(const Colony from, const T beside, const T y, const T offset, const T closed, const T exposure) const -> Arrival<T> {
        const T x = beside - min(max(beside, -from.cut.x), from.cut.y);
        const T path = max(reached(x, y), FLT_EPSILON * sites.spacing);
        const T bent = Front_outline::distance(path, offset);
        const T arrival = bent * (1.0F / from.pace) + from.wait;
        return {arrival + closed * (arrival + exposure), x, y, bent, from.pace, from.wait};
    }

    auto front(const Dual<2> dose, const Front_entry entry, const Front_border border) const -> Front;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACE]

static inline auto height_over(const Surface_state& held, const float foot) -> Dual<2> {
    const auto& around = held.surroundings;
    const float3 gravity = surface_axes(held.site) * (around.facing * float3(1.0F, 1.0F, -1.0F));
    return {around.contact_height < FLT_MAX ? around.contact_height : foot - metal::dot(held.site.point, gravity), -held.site.differential(gravity)};
}

inline auto material_round_body::around(const Surface_state& held) const -> Around {
    const float3 up = surface_axes(held.site) * (held.surroundings.facing * float3(-1.0F, -1.0F, 1.0F));
    const float3 out = held.site.point - float3(axis);
    const float3 level = out - up * metal::dot(out, up);
    const float3 first = graphics::shading::orthogonal_tangent(up);
    const float3 onward = metal::cross(up, level);
    const float turned = metal::precise::atan2(metal::dot(level, metal::cross(up, first)), metal::dot(level, first));
    const float rate = safe_div(girth, math_tau * metal::length_squared(level));
    return {Dual<2>(girth / math_tau * turned, held.site.differential(onward * rate)), safe_div(math_tau * metal::length(level), girth)};
}

// --- [PREFERENCE]

static inline auto slope_field(const Surface_location& at, const Dual<2> relief) -> Dual_vector<2, 2> {
    const Dual<2> metric = metric_relief(at, relief);
    const metal::float3x3 frame = surface_axes(at);
    return Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(metric.slope[axis], at.differential(frame * float3(metric.curvature[axis], 0.0F))); });
}

static inline auto soaked_share(const Surface_state& held, const float reach) -> Dual<2> {
    const auto& around = held.surroundings;
    return max(max(-expm1(around.water * -safe_div(1.0F, reach)), held.moisture.field()), metal::min(around.splash, 1.0F));
}

MEANING("Rain that reaches a face over what one like it takes upright and free, less the farther it looks down, as a host states what stands around it and not that no rain meets a "
        "soffit") static inline auto
rain_met(const Surface_state& held) -> float {
    const auto& around = held.surroundings;
    return around.rain * metal::saturate(metal::length(around.facing.xy) + metal::min(around.facing.z, 0.0F) + float(around.facing.z >= 0.0F));
}

MEANING("Share of the rain a stage states for the face as it stands that arrives there, none on one that looks straight down, whatever was stated") static inline auto rain_left(
    const Surface_state& held) -> float {
    constexpr float level = 0.1F;
    const auto& around = held.surroundings;
    return around.rain * metal::saturate((1.0F + around.facing.z) / level);
}

inline auto material_preference::operator()(const Surface_state& held, const uint seed, const Dual<2> vigor) const -> Dual<2> {
    constexpr float strongest = 0.25F * float(FLT_MAX_EXP) * M_LN2_F;
    const auto around = held.surroundings;
    const float closeness = safe_div(1.0F, reach);
    const Surface_shape shape = held.shape(reach);
    const auto faced = [&] {
        const float3 up = around.facing * float3(-1.0F, -1.0F, 1.0F);
        const float3 outward = safe_normalize(float3(0.0F, 0.0F, 1.0F) - up * up.z);
        const float3 toward = metal::cross(outward, up) * (around.rightward * facing.x) - up * facing.y + outward * facing.z;
        const auto tilt = around.finest > 0.0F ? Dual_vector<2, 2>{{{shape.slope.x, shape.slope.y}}} : slope_field(held.site, held.height);
        return (toward.z - dot(tilt, toward.xy)) / sqrt(1.0F + length_squared(tilt));
    };
    const float2 bend = metal::saturate(float2(shape.convexity.x, -shape.convexity.y) * reach);
    const Dual<2> border = min(max(held.edge, -held.pieces.wall().distance.field()), 0.0F);
    const Dual<2> near = bordering(held, -border, reach, held.gap.value);
    const Dual<2> flowing = length(around.runoff[0].field(), around.runoff[1].field());
    const Dual<2> hidden = 1.0F - around.visibility.field() * held.local_visibility;
    const float cornered = metal::exp(-safe_div(held.corner_distance, reach, INFINITY));
    const Dual<2> exposure =
        metal::dot(float2(bend.x, metal::max(bend.y, cornered)), float2(edge, pit)) + shade * hidden + runoff * (metal::min(rain_met(held), 2.0F) - 1.0F - expm1(flowing * -closeness));
    const Dual<2> fed = max(-expm1(around.loose * -closeness), held.deposit);
    const Dual<2> pull = near * seam + soaked_share(held, reach) * moisture + fed * soil + exposure + (metal::any(float3(facing) != 0.0F) ? faced() : Dual<2>());
    const Dual<2> thriving = exp(max(min(pull, strongest), -strongest)) * vigor;
    const Dual<2> rate = least > 0.0F ? max(thriving - least, thriving * FLT_EPSILON) : thriving;
    const auto clustered = [&] { return exp(rough(held.site, patch_wavelength * cluster, brownian, seed).without_unresolved_variance() * clustering); };
    return clustering * cluster > 0.0F ? rate * clustered() : rate;
}

// --- [PROPAGATION]

[[gnu::always_inline]] inline auto Front_ground::front(const Dual<2> dose, const Front_entry entry, const Front_border border) const -> Front {
    return by_reference([&]() __attribute__((always_inline)) -> Front {
        struct Nearest_arrivals {
            float2 arrival;
            int4 winner;
            int4 second;
            float depth;
            int4 deepest;
        };

        struct Mean_front {
            Dual<2> age;
            Dual<2> share;

            auto beside(const Mean_front other) const -> Mean_front {
                const Dual<2> both = share + other.share;
                return both.value > 0.0F ? Mean_front{(age * share + other.age * other.share) / both, both - share * other.share} : Mean_front{};
            }
        };

        const Dual<2> exposure = (dose * rate).without_unresolved_variance();
        const auto closing = [&]() -> Mean_front {
            const float sides = border.extent.x + border.extent.y;
            const Dual<2> ran = max(exposure - border.delay, 0.0F) * sites.speed;
            const Dual<2> met = min(ran, metal::min(border.extent.x, border.extent.y));
            const Dual<2> mean = ran - met * (0.5F * sides - 2.0F / 3.0F * met) / (sides - met);
            return {mean * (1.0F / sites.speed), met * (sides - met) * (border.unseen / (border.extent.x * border.extent.y))};
        };
        const Mean_front closed_in = border.unseen > 0.0F ? closing() : Mean_front{};
        const auto entered = [&]() __attribute__((always_inline)) -> Front {
            const Dual<2> passed = exposure - entry.arrival;
            const Dual<2> reached = shape_coverage(-passed);
            const Dual<2> spotted = (1.0F - reached) * closed_in.share;
            const Dual<2> covered = reached + spotted;
            const Dual<2> behind = spotted.value > 0.0F ? (passed * reached + closed_in.age * spotted) / covered : passed;
            const Dual<2> depth = mix(passed, closed_in.age, spotted) * sites.speed;
            return {
                .age = behind / rate, .depth = depth, .seam = depth, .radius = entry.path, .covered = covered, .parent = entry.name, .since = dose.value - entry.wait / rate.value, .from_line = true
            };
        };
        const auto spread = [&]() __attribute__((always_inline)) -> Front {
            const Steps<material_nucleation_generations> sizes(metal::max(sites.generations, 1U));
            const Dual<2> pixel = footprint();
            const auto resolved = [&](const int generation) { return frequency_clamp(pixel * metal::ldexp(1.0F, generation)); };

            const auto center = [](const int size) { return size == 0 ? 1.25F : 0.75F; };
            constexpr float band = 0.5F;
            const auto again = [&](const int4 site) __attribute__((always_inline)) {
                const Colony from = colony(site);
                const Dual<2> beside = along - from.origin.x;
                const Dual<2> y = across - from.origin.y;
                const Front_outline rim(away(beside, y, site.w), strayed(site.w));
                const Dual<2> closed = 1.0F - shape_coverage(rim.away - center(site.w), band) * (resolved(site.w) * from.near);
                return arrived(from, beside, y, rim.offset, closed, exposure);
            };
            const metal::float2x2 grid = counted();
            const metal::float2x2 steps = grid * metal::transpose(metal::float2x2(along.slope, across.slope));
            const Nearest_arrivals race = fold(sizes, Nearest_arrivals{float2(INFINITY), int4(0), int4(0), -INFINITY, int4(0)}, [&](const uint generation, const Nearest_arrivals before) {
                const int size = int(generation);
                const int side = size == 0 ? 4 : 3;
                const float scale = metal::ldexp(1.0F, size);
                const float outline = strayed(size).value;
                const float shown = resolved(size).value;
                const int3 base = corner(place(size) - 0.5F * float(size == 0) - 1.0F);
                return fold(Steps<64U>(uint(side * side * (flat ? 1 : side))), before, [&](const uint index, const Nearest_arrivals best) {
                    const int4 site(base + int3(int(index) % side, int(index) / side % side, int(index) / (side * side)), size);
                    const Colony own = colony(site);
                    const auto ranked = [&] {
                        const float2 delta = float2(along.value, across.value) - own.origin;
                        const float2 cells = grid * delta;
                        const float radius = metal::length(cells);
                        const float distance = metal::max(radius * scale, FLT_EPSILON);
                        const float2 slope = (safe_div(1.0F, radius) * cells) * steps * scale;
                        const float width = metal::length(float3(slope, band));
                        const float open = metal::smoothstep(-0.5F, 0.5F, (center(size) - distance) / width);
                        const float offset = outline * metal::powr(distance, 1.0F / 3.0F);
                        const auto found = arrived(own, delta.x, delta.y, offset, 1.0F - open * (shown * own.near), exposure.value);
                        const float arrival = found.arrival;
                        const float depth = found.depth(exposure.value);
                        const auto raced = arrival < best.arrival.x
                                               ? with<&Nearest_arrivals::arrival, &Nearest_arrivals::winner, &Nearest_arrivals::second>(best, float2(arrival, best.arrival.x), site, best.winner)
                                           : arrival < best.arrival.y ? with<&Nearest_arrivals::arrival, &Nearest_arrivals::second>(best, float2(best.arrival.x, arrival), site)
                                                                      : best;
                        return depth > best.depth ? with<&Nearest_arrivals::depth, &Nearest_arrivals::deepest>(raced, depth, site) : raced;
                    };
                    return own.near > 0.0F ? ranked() : best;
                });
            });
            const Arrival<Dual<2>> nearest = again(race.winner);
            const bool from_entry = entry.open && entry.arrival.value < nearest.arrival.value;
            const Arrival<Dual<2>> first = from_entry ? Arrival<Dual<2>>{entry.arrival, {}, {}, entry.path, sites.speed, entry.wait} : nearest;
            const Arrival<Dual<2>> deepest = metal::all(race.deepest == race.winner) ? nearest : again(race.deepest);
            const Dual<2> interior = deepest.depth(exposure);
            const Dual<2> depth = entry.open ? max(interior, (exposure - entry.arrival) * sites.speed) : interior;
            const Dual<2> following = from_entry ? nearest.arrival : again(race.second).arrival;
            const Dual<2> second = entry.open && !from_entry ? min(entry.arrival, following) : following;

            const Dual<2> lost = fold(sizes, Dual<2>(), [&](const uint generation, const Dual<2> sum) { return sum + (1.0F - resolved(int(generation))); });
            const auto averaged = [&]() -> Mean_front {
                constexpr metal::array<float2, 4> gauss_legendre{{{0.0694318442F, 0.1739274226F}, {0.3300094782F, 0.3260725774F}, {0.6699905218F, 0.3260725774F}, {0.9305681558F, 0.1739274226F}}};
                constexpr float series_reach = 0.5F;
                const float passing = exposure.value;
                const float wedge = metal::max(carry, 1.0F);
                const float swept = M_PI_F - metal::acos(1.0F / wedge) + metal::sqrt((wedge - 1.0F) * (wedge + 1.0F));
                const float wait = metal::max(sites.delay, FLT_EPSILON * passing);
                const float reach = sites.speed * wait / sites.spacing;
                const float kept = started();
                const float crowding = kept * swept * sites.speed_moment(2.0F) * reach * reach;
                const float scored = kept * scoring * (cell.x / sites.spacing) * sites.speed_moment(1.0F) * reach;
                const auto filled = [&](const float fraction) {
                    const float waits = fraction * passing / wait;
                    const float series = waits * waits * waits * (1.0F / 3.0F - waits * (1.0F / 12.0F - waits * (1.0F / 60.0F - waits / 360.0F)));
                    const float started = -expm1(-waits);
                    const float area = metal::select(waits * (waits - 2.0F) + 2.0F * started, series, waits < series_reach);
                    const float initial_distance = waits * waits * (0.5F - waits * (1.0F / 6.0F - waits * (1.0F / 24.0F - waits / 120.0F)));
                    const float distance = metal::select(waits - started, initial_distance, waits < series_reach);
                    const float density = crowding * area + scored * distance;
                    const float load = lost.value * density;
                    const float open = metal::exp(-load);
                    const float growing = wait > sites.delay ? (crowding * area + density) / passing : (2.0F * crowding * distance + scored * started) * (fraction / wait);
                    return float3(-expm1(-load, open), open * lost.value * growing, open * density);
                };
                const auto moment = [&](const float2 node) {
                    const float3 share = filled(1.0F - node.x);
                    return node.y * float4(share, 2.0F * node.x * share.x);
                };
                const auto moments = [&](const auto... node) { return (... + moment(gauss_legendre[node])); };
                const float3 share = filled(1.0F);
                const float4 mean = safe_div(moments(0U, 1U, 2U, 3U), float4(share.x));
                const float2 change = passing * (mean.yz - mean.x * safe_div(share.yz, float2(share.x)));
                const auto adjusted = [&](const float level, const float2 rates) { return exposure.mapped(level, rates.x) + lost.mapped(0.0F, rates.y); };
                const float variance = passing * passing * metal::max(mean.w - mean.x * mean.x, 0.0F);
                return {with<&Dual<2>::variance>(adjusted(passing * mean.x, change + float2(mean.x, 0.0F)), variance), adjusted(share.x, share.yz)};
            };
            const Mean_front mean = (metal::min(lost.value, exposure.value) > FLT_EPSILON ? averaged() : Mean_front{}).beside(closed_in);
            const Dual<2> passed = exposure - first.arrival;
            const Dual<2> reached = shape_coverage(-passed);
            const Dual<2> spotted = (1.0F - reached) * mean.share;
            const Dual<2> covered = reached + spotted;
            const Dual<2> smaller = safe_div(min(reached, spotted), covered);
            const bool nearer = reached.value >= spotted.value;
            const Dual<2> seen = nearer ? 1.0F - smaller : smaller;
            const Dual<2> unresolved = nearer ? smaller : 1.0F - smaller;
            const uint4 words = hashed(named(race.winner), seed + 3U);
            const float4 draws = unit_draws(words) - 0.5F;
            return {
                (passed * seen + mean.age * unresolved) / rate,
                mix(depth, mean.age.without_unresolved_variance() * sites.speed, spotted),
                (second - first.arrival) * (0.5F * first.pace * seen) + 0.5F * sites.spacing * unresolved,
                first.path * seen,
                covered,
                rotation(axis) * Dual_vector<2, 2>{{{first.along, first.across}}},
                {0.5F + draws.x * seen, 0.5F + draws.y * seen, 0.5F + draws.z * seen.value, 0.5F + draws.w * seen.value},
                words.x,
                metal::ldexp(sites.spacing, -race.winner.w),
                metal::mix(mean.age.value, exposure.value - first.wait, seen.value) / rate.value,
                from_entry
            };
        };
        return metal::min(sites.spacing, sites.speed) > 0.0F ? spread() : entry.open ? entered() : Front{};
    });
}

[[gnu::always_inline]] inline auto material_fronts::within(const material_nucleation_sites others, const uint index) const -> material_fronts {
    return {.sites = others, .grain = grain, .wander = wander, .seed = branch(seed, index)};
}

[[gnu::always_inline]] inline auto material_fronts::drawn(const Surface_state& held, const Dual<2> vigor) const -> Front_ground {
    return by_reference([&]() __attribute__((always_inline)) -> Front_ground {
        const Ground_frame frame = Ground_frame::of(held);
        const float2 pulled = frame.pull * drift;
        const float carried = metal::length(pulled);
        const float carry = safe_div(carried, sites.speed);
        const float2 axis = safe_div(pulled, float2(carried), float2(1.0F, 0.0F));
        const metal::float2x2 turned = rotation(axis);
        const float2 trailing(1.0F + carry, 1.0F / (1.0F + carry));
        const float2 cell = sites.spacing * (frame.flat ? metal::sqrt(trailing) : float2(1.0F));
        const float longest = grain > 0.0F ? grain : sites.spacing;
        const float2 stretched = longest * metal::sqrt(turned[0] * turned[0] * trailing.x + turned[1] * turned[1] * trailing.y);
        const float even = metal::sqrt(stretched.x * stretched.y);
        const float3 waves = patch_wavelength * (frame.flat ? float3(stretched, even) : float3(even));
        const metal::float3x3 axes(frame.axes * float3(turned[0], 0.0F), frame.axes * float3(turned[1], 0.0F), frame.axes[2]);
        const auto bent = [&](const uint lane)
                              __attribute__((always_inline)) { return wander > 0.0F ? rough(held.site, waves, brownian, branch(seed, 16U + lane)).without_unresolved_variance() * wander : Dual<2>(); };
        const Dual<2> along = bent(0U);
        const Dual<2> across = bent(1U);
        return {
            .sites = sites,
            .seed = seed,
            .starts = starts,
            .at = held.site,
            .rate = preference(held, branch(seed, 1U), vigor),
            .waves = waves,
            .span = sites.spacing > 0.0F ? sites.spacing : longest,
            .scoring = scoring,
            .carry = carry,
            .axis = axis,
            .cell = cell,
            .lattice = repeating(metal::float2x2(turned[0] * cell.x, turned[1] * cell.y), held.period.on(held.site).length),
            .flat = frame.flat,
            .axes = axes,
            .point = held.site.point + axes[0] * along.value + axes[1] * across.value,
            .along = held.site.along(axes[0]) + along,
            .across = held.site.along(axes[1]) + across
        };
    });
}

[[gnu::always_inline]] inline auto material_fronts::operator()(const Surface_state& held, const Dual<2> dose, const float edge_delay, const Dual<2> vigor) const -> Front {
    const bool bordered = edge_delay > 0.0F && sites.speed > 0.0F && held.edge.value > -FLT_MAX;
    const auto spread = [&]() __attribute__((always_inline)) {
        const Front_ground ground = drawn(held, vigor);
        const auto entered = [&](const bool open, const Dual<2> path, const Dual<2> opened) {
            return open ? Front_entry{path * safe_div(1.0F, sites.speed) + opened, path, opened.value, held.element, true} : Front_entry{};
        };
        const auto read = [&](const material_guide& guide) __attribute__((always_inline)) { return guide.stated() ? max(guide(held.site).without_unresolved_variance(), 0.0F) : Dual<2>(); };
        const Front_entry border = entered(bordered, max(-held.edge, 0.0F), edge_delay);
        const Front_entry stroke = entered(line.stated() && (sites.speed > 0.0F || !line.distance.stated()), read(line.distance), read(line.arrival) * ground.rate);
        const Front_entry first = stroke.open && (!border.open || stroke.arrival.value < border.arrival.value) ? stroke : border;
        const auto strayed = [&] {
            const Dual<2> way = Front_outline(first.path * (1.0F / ground.span), ground.strayed(0)).distance(first.path);
            return with<&Front_entry::arrival, &Front_entry::path>(first, first.arrival + (way - first.path) * (1.0F / sites.speed), way);
        };
        return ground.front(dose,
            first.open && metal::min3(first.path.value, sites.speed, ground.span) > 0.0F ? strayed() : first,
            {.extent = float3(held.unit.half_extent).xy, .delay = edge_delay, .unseen = bordered ? 1.0F - outline_seen(held) : 0.0F});
    };
    return metal::min(dose.value, vigor.value) > 0.0F && (bordered || active()) ? spread() : Front{};
}

#endif
