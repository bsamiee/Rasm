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

typedef struct SUBJECT(age) material_preference {
    packed_float3 facing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Direction a face must look to grow fast, out of the wall in the third axis, its length the logarithm of the rate gained")
        USUAL(-3.0F, 3.0F);
    float edge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of raised edges, as the logarithm of the rate, negative where growth avoids them");
    float seam PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of the border of a unit and of the cracks through it");
    float pit PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of hollows and of inside corners, where water, soil and cold air stay");
    float shade PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places that see no sky, negative for growth that needs light");
    float moisture PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of soaked, flooded and splashed places");
    float runoff PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places water runs over and open rain falls on, negative for what rain washes off");
    float soil PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places under loose or settled matter, as dust, sediment or what an earlier cover left") USUAL(-1.0F, 3.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from which an edge, a border, a crack or a hollow is felt, and depth of water or loose matter that counts as full")
        USUAL(0.0005F, 0.05F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the rate between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between rich places") USUAL(0.02F, 2.0F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Rate a place has to beat before anything grows there, over that of an ordinary one, as mold needs a damp wall. 0 grows everywhere")
        USUAL(0.0F, 4.0F);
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
    nucleation_sites sites MEANING("Where it starts and how it spreads from there");
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing. A front from a line alone needs it, as it has no spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed SEED("Draw of the sites");
    float scoring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest starting cut over the site spacing along the drift, 0 for point sources");
    material_guide starts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sites that start, read where each one stands, as under a brush. All of them where it follows nothing");
    material_line_source line MEANING("A line it also spreads from");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return line.stated() || metal::min(sites.spacing, sites.speed) > 0.0F; }

    auto operator()(const Surface_state held, const Dual<2> dose, const float edge_delay = 0.0F, const Dual<2> vigor = 1.0F) const -> Front;
    auto within(const nucleation_sites others, const uint index) const -> material_fronts;
    auto drawn(const Surface_state held, const Dual<2> vigor = 1.0F) const -> struct Front_ground;
#endif
} material_fronts;

static_assert(sizeof(material_preference) == 56U && sizeof(material_line_source) == 144U && sizeof(material_fronts) == 320U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"

static inline auto along_gravity(const float2 gravity, const float2 way) -> float2 { return metal::float2x2(float2(gravity.y, -gravity.x), gravity) * way; }

static inline auto lies_flat(const Surface_location at) -> bool { return metal::all(float2(at.dx.z, at.dy.z) == 0.0F); }

struct Ground_frame {
    metal::float3x3 axes MEANING("Across, down and out of the face, the same on every chart of an object, and those of the material where it lies in its plane");
    float2 gravity MEANING("Its pull along the first two, shorter the flatter the face lies");
    bool flat;

    static auto of(const Surface_state held) -> Ground_frame {
        const float2 pull = held.surroundings.facing.xy;
        const auto bent = [&]() -> Ground_frame {
            const metal::float3x3 raster = surface_axes(held.site);
            const float slant = metal::length(pull);
            const float3 down = raster * float3(safe_div(pull, float2(slant), float2(0.0F, 1.0F)), 0.0F);
            return {metal::float3x3(metal::cross(down, raster[2]), down, raster[2]), float2(0.0F, slant), false};
        };
        return lies_flat(held.site) ? Ground_frame{metal::float3x3(1.0F), pull, true} : bent();
    }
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

    auto colony(const int4 site) const -> Colony {
        const Colony drawn = field.colony(site);
        const auto open = [&] { return unit_draws(field.named(site), field.seed + 2U).w < starts.mean(rotation(field.axis) * drawn.origin, metal::float2x2(0.0F)); };
        return !starts.stated() || open() ? drawn : with<&Colony::near>(drawn, 0.0F);
    }

    auto strayed(const int size) const -> Dual<2>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACE]

static inline auto height_over(const Surface_state held, const float foot) -> Dual<2> {
    const auto& around = held.surroundings;
    const float3 gravity = surface_axes(held.site) * (around.facing * float3(1.0F, 1.0F, -1.0F));
    return {around.contact_height < FLT_MAX ? around.contact_height : foot - metal::dot(held.site.point, gravity), -held.site.differential(gravity)};
}

[[gnu::always_inline]] static inline auto ground_noise(const Surface_location at, const float2 period, const float2 wavelength, const float hurst, const uint seed, const float octaves = 12.0F)
    -> Dual<2> {
    const float2 longest = metal::max(wavelength, finest_relief);
    const float shortest = metal::max(metal::min(longest.x, longest.y) * metal::exp2(1.0F - octaves), finest_relief);
    const auto level = [&] {
        const float keep = metal::exp2(-hurst);
        const float detail = metal::log2(metal::min(longest.x, longest.y) / shortest);
        const metal::float2x2 pixel(at.dx.xy, at.dy.xy);
        const Lattice_repeat grid = Lattice_repeat::fitted(period, longest);
        const auto wave = fbm(seed, metal_octaves_parameters{.detail = detail, .roughness = keep, .lacunarity = 2.0F}).tiled(int2(grid.count)).scaled(1.0F / grid.pitch);
        return wave(at.point.xy, pixel).pulled_back(pixel);
    };
    const auto solid = [&] { return self_affine(at, float3(metal::sqrt(longest.x * longest.y)), hurst, seed, shortest).height; };
    return lies_flat(at) ? level() : solid();
}

inline auto Front_ground::strayed(const int size) const -> Dual<2> {
    const float scale = metal::ldexp(1.0F, -size);
    const auto noise = [&] { return ground_noise(at, period, waves * scale, growth_hurst, branch(field.seed, 18U + uint(size))).without_unresolved_variance(); };
    return field.sites.raggedness > 0.0F ? noise() * (field.sites.raggedness * span * scale) : Dual<2>();
}

// --- [GROWTH_RATE]

static inline auto slope_field(const Surface_location at, const Dual<2> relief) -> Dual_vector<2, 2> {
    const Dual<2> metric = metric_relief(at, relief);
    const metal::float3x3 frame = surface_axes(at);
    return Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(metric.slope[axis], at.differential(frame * float3(metric.curvature[axis], 0.0F))); });
}

[[gnu::always_inline]] static inline auto soaked_share(const Surface_state held, const float reach) -> Dual<2> {
    const auto& around = held.surroundings;
    return max(max(-expm1(around.water * -safe_div(1.0F, reach)), held.moisture.field()), metal::min(around.splash, 1.0F));
}

[[gnu::always_inline]] static inline auto growth_rate(const material_preference preference, const Surface_state held, const uint seed, const Dual<2> vigor = 1.0F) -> Dual<2> {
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
    const Dual<2> border = min(max(held.edge, -held.pieces.wall().distance.field()), 0.0F);
    const float near = preference.seam * metal::exp(safe_div(border.value, preference.reach, -INFINITY));
    const Dual<2> runoff = length(around.runoff[0].field(), around.runoff[1].field());
    const Dual<2> shade = 1.0F - around.visibility.field() * held.local_visibility;
    const float cornered = metal::exp(-safe_div(held.corner_distance, preference.reach, INFINITY));
    const Dual<2> exposure = metal::dot(float2(bend.x, metal::max(bend.y, cornered)), float2(preference.edge, preference.pit)) + preference.shade * shade
                             + preference.runoff * (metal::min(around.rain, 2.0F) - 1.0F - expm1(runoff * -closeness));
    const Dual<2> fed = max(-expm1(around.loose * -closeness), held.deposit);
    const Dual<2> pull = border.mapped(near, near * closeness, near * closeness * closeness) + soaked_share(held, preference.reach) * preference.moisture + fed * preference.soil + exposure
                         + (metal::any(float3(preference.facing) != 0.0F) ? facing() : Dual<2>());
    const Dual<2> thriving = exp(max(min(pull, strongest), -strongest)) * vigor;
    const Dual<2> rate = preference.least > 0.0F ? max(thriving - preference.least, thriving * FLT_EPSILON) : thriving;
    const auto clustered = [&] { return exp(ground_noise(held.site, held.period.length, preference.cluster, growth_hurst, seed).without_unresolved_variance() * preference.clustering); };
    return preference.clustering * preference.cluster > 0.0F ? rate * clustered() : rate;
}

// --- [PROPAGATION]

inline auto material_fronts::within(const nucleation_sites others, const uint index) const -> material_fronts {
    return {.sites = others, .grain = grain, .wander = wander, .seed = branch(seed, index)};
}

[[gnu::always_inline]] inline auto material_fronts::drawn(const Surface_state held, const Dual<2> vigor) const -> Front_ground {
    const float2 period = held.period.length;
    const Ground_frame frame = Ground_frame::of(held);
    const Nucleation field = Nucleation::laid(sites, seed, along_gravity(frame.gravity, drift), scoring, period, frame.flat);
    const float stretch = metal::sqrt(1.0F + field.carry);
    const metal::float2x2 turned = rotation(field.axis);
    const float longest = grain > 0.0F ? grain : sites.spacing;
    const float2 waves = longest * metal::sqrt(turned[0] * turned[0] * (stretch * stretch) + turned[1] * turned[1] / (stretch * stretch));
    const metal::float3x3 axes(frame.axes * float3(turned[0], 0.0F), frame.axes * float3(turned[1], 0.0F), frame.axes[2]);
    const auto bent = [&](const uint lane) {
        return wander > 0.0F ? ground_noise(held.site, period, waves, growth_hurst, branch(seed, 16U + lane)).without_unresolved_variance() * wander : Dual<2>();
    };
    const Dual<2> along = bent(0U);
    const Dual<2> across = bent(1U);
    return {
        with<&Nucleation::axes, &Nucleation::point, &Nucleation::along, &Nucleation::across>(
            field, axes, held.site.point + axes[0] * along.value + axes[1] * across.value, held.site.along(axes[0]) + along, held.site.along(axes[1]) + across),
        growth_rate(preference, held, branch(seed, 1U), vigor),
        starts,
        held.site,
        waves,
        period,
        sites.spacing > 0.0F ? sites.spacing : longest
    };
}

[[gnu::always_inline]] inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const float edge_delay, const Dual<2> vigor) const -> Front {
    const bool bordered = edge_delay > 0.0F && sites.speed > 0.0F && held.edge.value > -FLT_MAX;
    const auto spread = [&] {
        const Front_ground ground = drawn(held, vigor);
        const auto entered = [&](const bool open, const Dual<2> path, const Dual<2> opened) {
            return open ? Front_entry{path * safe_div(1.0F, sites.speed) + opened, path, opened.value, held.element, true} : Front_entry{};
        };
        const auto read = [&](const material_guide& guide) { return guide.stated() ? max(guide(held.site).without_unresolved_variance(), 0.0F) : Dual<2>(); };
        const Front_entry border = entered(bordered, max(-held.edge, 0.0F), edge_delay);
        const Front_entry stroke = entered(line.stated() && (sites.speed > 0.0F || !line.distance.stated()), read(line.distance), read(line.arrival) * ground.rate);
        const Front_entry first = stroke.open && (!border.open || stroke.arrival.value < border.arrival.value) ? stroke : border;
        const auto strayed = [&] {
            const Dual<2> way = Front_outline(first.path * (1.0F / ground.span), ground.strayed(0)).distance(first.path);
            return with<&Front_entry::arrival, &Front_entry::path>(first, first.arrival + (way - first.path) * (1.0F / sites.speed), way);
        };
        return ground.field.front(
            dose,
            ground.rate,
            [&](const int4 site) { return ground.colony(site); },
            [&](const int size) { return ground.strayed(size); },
            ground.started(),
            first.open && metal::min3(first.path.value, sites.speed, ground.span) > 0.0F ? strayed() : first);
    };
    return metal::min(dose.value, vigor.value) > 0.0F && (bordered || active()) ? spread() : Front{};
}

#endif
