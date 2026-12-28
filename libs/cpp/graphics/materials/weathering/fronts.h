#pragma once

#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/nucleation.h"
#include "graphics/shading/parameter.h"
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

typedef struct material_line_source {
    material_guide distance PARAMETER(parameter_unit_meter,
        0.0F,
        1000.0F,
        "Distance from a crack, a stroke or the edge of a place that was scraped, from which it spreads at the speed of its sites. No line where it follows nothing");
    material_guide arrival PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Dose at which the line opens, or at which a solver says a place is reached. From the start where it follows nothing");
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return distance.stated() || arrival.stated(); }

    auto entry(const Surface_state held, const Dual<2> rate, const float speed) const -> Front_entry;
#endif
} material_line_source;

typedef struct material_fronts {
    material_preference preference MEANING("Where growth starts first and runs fastest");
    nucleation_sites sites MEANING("Where it starts and how it spreads from there");
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing. A front from a line alone needs it, as it has no spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed MEANING("Draw of the sites");
    float scoring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest starting cut over the site spacing along the drift, 0 for point sources");
    material_guide starts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sites that start, read where each one stands, as under a brush. All of them where it follows nothing");
    material_line_source line MEANING("A line it also spreads from");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return line.stated() || metal::min(sites.spacing, sites.speed) > 0.0F; }

    auto operator()(const Surface_state held, const Dual<2> dose, const Front_entry entry) const -> Front;
    auto operator()(const Surface_state held, const Dual<2> dose, const float edge_delay = 0.0F) const -> Front;
    auto within(const nucleation_sites others, const uint index) const -> material_fronts;
    auto drawn(const Surface_state held) const -> struct Front_ground;
#endif
} material_fronts;

static_assert(sizeof(material_preference) == 52U && sizeof(material_line_source) == 144U && sizeof(material_fronts) == 320U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"

struct Unit_fields {
    Wander field;
    Surface_location at;
    float scale;

    auto operator[](const int lane) const -> Dual<2> { return along(field.relief(lane), at) * scale; }
};

struct Ground_noise {
    float2 point;
    metal::float2x2 pixel;
    Lattice_repeat grid;
    metal_octaves_parameters spectrum;
    float gain;
    uint seed;

    static auto over(const Surface_location at, const float2 wavelength, const float hurst, const uint seed, const float2 period, const float octaves = 12.0F) -> Ground_noise {
        const float keep = metal::exp2(-hurst);
        const float2 longest = metal::max(wavelength, finest_relief);
        const float detail = metal::min(metal::log2(metal::min(longest.x, longest.y) / finest_relief), octaves - 1.0F);
        const float gain = summed_octaves(keep, detail + 1.0F) / (noise_deviation * metal::sqrt(summed_octaves(keep * keep, detail + 1.0F)));
        return {at.point.xy, metal::float2x2(at.dx.xy, at.dy.xy), Lattice_repeat::fitted(period, longest), {.detail = detail, .roughness = keep, .lacunarity = 2.0F}, gain, seed};
    }

    auto whole(const int lane) const -> Dual<2> {
        const auto wave = fbm(branch(seed, uint(lane)), spectrum).tiled(int2(grid.count)).scaled(1.0F / grid.pitch);
        return wave(point, pixel).pulled_back(pixel) * gain;
    }

    auto operator[](const int lane) const -> Dual<2> { return with<&Dual<2>::variance>(whole(lane), 0.0F); }
};

struct Front_ground {
    Nucleation field;
    Dual<2> rate;
    material_guide starts;
    Surface_location at;
    float2 waves;
    float2 period;
    float span;

    auto started() const -> float { return starts.stated() ? metal::saturate(starts(at).value) : 1.0F; }

    auto colony(const int3 site) const -> Colony {
        const Colony drawn = field.colony(site);
        const auto closed = [&] { return field.rank(site) >= starts.mean(field.standing(drawn), metal::float2x2(0.0F)); };
        return starts.stated() && closed() ? with<&Colony::wait>(drawn, nucleation_never) : drawn;
    }

    auto strayed(const int size) const -> Dual<2> {
        const float scale = metal::ldexp(1.0F, -size);
        const auto noise = [&] { return Ground_noise::over(at, waves * scale, growth_hurst, branch(field.seed, 2U), period)[2 + size]; };
        return field.sites.raggedness > 0.0F ? noise() * (field.sites.raggedness * span * scale) : Dual<2>();
    }

    auto traveled(const Dual<2> path) const -> Dual<2> {
        const auto bent = [&] { return Front_outline(max(path * (1.0F / span), FLT_EPSILON), strayed(0)).distance(max(path, FLT_EPSILON * span)); };
        return field.sites.raggedness * span > 0.0F ? bent() : path;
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

[[gnu::always_inline]] static inline auto growth_rate(const material_preference preference, const Surface_state held, const uint seed) -> Dual<2> {
    constexpr float strongest = 0.25F * float(FLT_MAX_EXP) * M_LN2_F;
    const auto around = held.surroundings;
    const float closeness = safe_div(1.0F, preference.reach);
    const Surface_shape shape = held.shape(preference.reach);
    const auto facing = [&] {
        const float3 up = around.facing * float3(-1.0F, -1.0F, 1.0F);
        const float3 outward = safe_normalize(float3(0.0F, 0.0F, 1.0F) - up * up.z);
        const float3 toward = metal::cross(outward, up) * preference.facing.x - up * preference.facing.y + outward * preference.facing.z;
        const auto tilt = around.finest > 0.0F ? Dual_vector<2, 2>{{{shape.slope.x, shape.slope.y}}} : slope_field(held.site, held.height);
        return (toward.z - dot(tilt, toward.xy)) / sqrt(1.0F + length_squared(tilt));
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
    const auto clustered = [&] { return Ground_noise::over(held.site, preference.cluster, growth_hurst, seed, held.period.length)[0] * preference.clustering; };
    const Dual<2> placed = preference.clustering * preference.cluster > 0.0F ? pull + clustered() : pull;
    return exp(max(min(placed, strongest), -strongest));
}

// --- [PROPAGATION]

inline auto material_fronts::within(const nucleation_sites others, const uint index) const -> material_fronts {
    return {.sites = others, .grain = grain, .wander = wander, .seed = branch(seed, index)};
}

[[gnu::always_inline]] inline auto material_line_source::entry(const Surface_state held, const Dual<2> rate, const float speed) const -> Front_entry {
    const bool traced = distance.stated();
    const Dual<2> path = traced ? max(distance(held.site).without_unresolved_variance(), 0.0F) : Dual<2>();
    const Dual<2> opened = arrival.stated() ? max(arrival(held.site).without_unresolved_variance(), 0.0F) * rate : Dual<2>();
    return {path * safe_div(1.0F, speed) + opened, path, opened.value, held.element, traced ? speed > 0.0F : arrival.stated()};
}

[[gnu::always_inline]] inline auto material_fronts::drawn(const Surface_state held) const -> Front_ground {
    const float2 period = held.period.length;
    const Nucleation field = Nucleation::laid(sites, seed, drift, scoring, period);
    const float stretch = metal::sqrt(1.0F + field.carry);
    const float2 axis = field.axis;
    const float2 side(-axis.y, axis.x);
    const float longest = grain > 0.0F ? grain : sites.spacing;
    const float2 waves = longest * metal::sqrt(axis * axis * (stretch * stretch) + side * side / (stretch * stretch));
    const auto bent = [&](const int lane) { return wander > 0.0F ? Ground_noise::over(held.site, waves, growth_hurst, branch(seed, 2U), period)[lane] * wander : Dual<2>(); };
    return {
        with<&Nucleation::along, &Nucleation::across>(field, plane_axis(held.site, axis) + bent(0), plane_axis(held.site, side) + bent(1)),
        growth_rate(preference, held, branch(seed, 1U)),
        starts,
        held.site,
        waves,
        period,
        sites.spacing > 0.0F ? sites.spacing : longest
    };
}

[[gnu::always_inline]] inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const Front_entry entry) const -> Front {
    const auto spread = [&] {
        const Front_ground ground = drawn(held);
        const Front_entry drawn_line = line.stated() ? line.entry(held, ground.rate, sites.speed) : Front_entry{};
        const bool sooner = drawn_line.open && (!entry.open || drawn_line.arrival.value < entry.arrival.value);
        const Front_entry first = sooner ? drawn_line : entry;
        const auto strayed = [&] {
            const Dual<2> way = ground.traveled(first.path);
            return with<&Front_entry::arrival, &Front_entry::path>(first, first.arrival + (way - first.path) * (1.0F / sites.speed), way);
        };
        return ground.field.front(
            dose,
            ground.rate,
            [&](const int3 site) { return ground.colony(site); },
            [&](const int size) { return ground.strayed(size); },
            ground.started(),
            first.open && metal::min(first.path.value, sites.speed) > 0.0F ? strayed() : first);
    };
    return entry.open || active() ? spread() : Front{};
}

[[gnu::always_inline]] inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const float edge_delay) const -> Front {
    const Dual<2> inside = max(-held.edge, 0.0F);
    const bool bordered = edge_delay > 0.0F && sites.speed > 0.0F && held.edge.value > -FLT_MAX;
    return (*this)(held, dose, bordered ? Front_entry{inside * (1.0F / sites.speed) + edge_delay, inside, edge_delay, held.element, true} : Front_entry{});
}

#endif
