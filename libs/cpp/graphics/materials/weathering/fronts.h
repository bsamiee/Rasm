#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/nucleation.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float growth_hurst = 0.5F;

#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_preference {
    packed_float3 facing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Direction a face must look to grow fast, out of the wall in the third axis, its length the logarithm of the rate gained")
        USUAL(-3.0F, 3.0F);
    float edge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of raised edges, as the logarithm of the rate, negative where growth avoids them");
    float seam PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of the border of a unit");
    float pit PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of hollows");
    float shade PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places that see no sky, negative for growth that needs light");
    float moisture PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of soaked and flooded places");
    float runoff PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places water runs over, negative for what rain washes off");
    float soil PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places under loose or settled matter, as dust, sediment or what an earlier cover left") USUAL(-1.0F, 3.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from which an edge, a border or a hollow is felt, and depth of water or loose matter that counts as full") USUAL(0.0005F, 0.05F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the rate between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between rich places") USUAL(0.02F, 2.0F);
} material_preference;

typedef struct material_fronts {
    material_preference preference MEANING("Where growth starts first and runs fastest");
    nucleation_sites sites MEANING("Where it starts and how it spreads from there");
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed MEANING("Draw of the sites");
    float scoring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest starting cut over the site spacing along the drift, 0 for point sources");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> dose, const Front_entry entry) const -> Front;
    auto operator()(const Surface_state held, const Dual<2> dose, const float edge_delay = 0.0F) const -> Front;
    auto within(const nucleation_sites others, const uint index) const -> material_fronts;
    auto drawn(const Surface_state held) const -> struct Front_ground;
#endif
} material_fronts;

static_assert(sizeof(material_preference) == 52U && sizeof(material_fronts) == 104U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"

struct Unit_fields {
    Wander field;
    Surface_location at;
    float scale;

    auto operator[](const int lane) const -> Dual<2> { return along(field.relief(lane), at) * scale; }
};

struct Front_ground {
    Nucleation field;
    Dual<2> rate;
    Unit_fields bends;
    float grain;

    auto strayed(const int size) const -> Dual<2> {
        const auto& sites = field.sites;
        const auto smoothed = [&] {
            return Unit_fields{wander(bends.at.point, grain, growth_hurst, 1.0F, metal::max(bends.at.footprint(), metal::ldexp(grain, -size)), branch(field.seed, 2U)), bends.at, bends.scale}[2];
        };
        return sites.raggedness > 0.0F ? (size > 0 ? bends[2] - smoothed() : bends[2]) * (sites.raggedness * sites.spacing * metal::exp2(-growth_hurst * float(size))) : Dual<2>();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NORMALIZED_NOISE]

template <uint Octaves = wander_octaves>
static inline auto unit_fields(const Surface_location at, const float reach, const float hurst, const uint seed) -> Unit_fields {
    constexpr metal::float3x3 oblique(float3(2.0F, -2.0F, 1.0F) / 3.0F, float3(1.0F, 2.0F, 2.0F) / 3.0F, float3(-2.0F, -1.0F, 2.0F) / 3.0F);
    const Surface_location turned = oblique * at;
    const Wander field = wander<Octaves>(turned.point, reach, hurst, 1.0F, at.footprint(), seed);
    return {field, turned, 1.0F / field.deviation};
}

// --- [GROWTH_RATE]

static inline auto saturated_share(const Dual<2> dose) -> Dual<2> { return -expm1(-dose); }

static inline auto slope_field(const Surface_location at, const Dual<2> relief) -> Dual_vector<2, 2> {
    const Dual<2> metric = metric_relief(at, relief);
    const metal::float3x3 frame = surface_axes(at);
    return Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(metric.slope[axis], at.differential(frame * float3(metric.curvature[axis], 0.0F))); });
}

static inline auto growth_rate(const material_preference preference, const Surface_state held, const uint seed) -> Dual<2> {
    constexpr float strongest = 0.25F * float(FLT_MAX_EXP) * M_LN2_F;
    const auto around = held.surroundings;
    const float closeness = safe_div(1.0F, preference.reach);
    const Surface_shape shape = held.shape(preference.reach);
    const auto facing = [&] {
        const auto tilt = around.finest > 0.0F ? Dual_vector<2, 2>{{{shape.slope.x, shape.slope.y}}} : slope_field(held.site, held.height);
        return (preference.facing.z - dot(tilt, float3(preference.facing).xy)) / sqrt(1.0F + length_squared(tilt));
    };
    const float2 bend = metal::saturate(float2(shape.convexity.x, -shape.convexity.y) * preference.reach);
    const float near = preference.seam * metal::exp(safe_div(metal::min(held.edge.value, 0.0F), preference.reach, -INFINITY));
    const Dual<2> runoff = length(around.runoff[0].field(), around.runoff[1].field());
    const Dual<2> shade = 1.0F - around.visibility.field() * held.local_visibility;
    const Dual<2> exposure = metal::dot(bend, float2(preference.edge, preference.pit)) + preference.shade * shade + preference.runoff * saturated_share(runoff * closeness);
    const Dual<2> soaked = max(saturated_share(around.water * closeness), held.moisture.field());
    const Dual<2> fed = max(saturated_share(around.loose * closeness), held.deposit);
    const Dual<2> pull = min(held.edge, 0.0F).mapped(near, near * closeness, near * closeness * closeness) + soaked * preference.moisture + fed * preference.soil + exposure
                         + (metal::any(float3(preference.facing) != 0.0F) ? facing() : Dual<2>());
    const Dual<2> placed = preference.clustering * preference.cluster > 0.0F ? pull + unit_fields(held.site, preference.cluster, growth_hurst, seed)[0] * preference.clustering : pull;
    return exp(max(min(placed, strongest), -strongest));
}

// --- [PROPAGATION]

inline auto material_fronts::within(const nucleation_sites others, const uint index) const -> material_fronts {
    return {.sites = others, .grain = grain, .wander = wander, .seed = branch(seed, index)};
}

inline auto material_fronts::drawn(const Surface_state held) const -> Front_ground {
    const Nucleation field = Nucleation::laid(sites, seed, drift, scoring, held.period.length);
    const float stretch = metal::sqrt(1.0F + field.carry);
    const float2 axis = field.axis;
    const float2 side(-axis.y, axis.x);
    const metal::float3x3 turned(float3(axis.x / stretch, side.x * stretch, 0.0F), float3(axis.y / stretch, side.y * stretch, 0.0F), float3(0.0F));
    const Surface_location at = turned * held.site;
    const float longest = grain > 0.0F ? grain : sites.spacing;
    const Unit_fields bends = sites.raggedness + wander > 0.0F ? unit_fields(at, longest, growth_hurst, branch(seed, 2U)) : Unit_fields{};
    return {
        with<&Nucleation::along, &Nucleation::across>(field, plane_axis(held.site, axis) + bends[0] * wander, plane_axis(held.site, side) + bends[1] * wander),
        growth_rate(preference, held, branch(seed, 1U)),
        bends,
        longest
    };
}

inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const Front_entry entry) const -> Front {
    const auto spread = [&] {
        const Front_ground ground = drawn(held);
        return ground.field.front(dose, ground.rate, [&](const int3 site) { return ground.field.colony(site); }, [&](const int size) { return ground.strayed(size); }, 1.0F, entry);
    };
    return entry.open || metal::min(sites.spacing, sites.speed) > 0.0F ? spread() : Front{};
}

inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const float edge_delay) const -> Front {
    const Dual<2> inside = max(-held.edge, 0.0F);
    const bool bordered = edge_delay > 0.0F && sites.speed > 0.0F && held.edge.value > -FLT_MAX;
    return (*this)(held, dose, bordered ? Front_entry{inside * (1.0F / sites.speed) + edge_delay, inside, edge_delay, held.element, true} : Front_entry{});
}

#endif
