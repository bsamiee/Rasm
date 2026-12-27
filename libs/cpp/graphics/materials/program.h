#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "texel.h"
#ifdef __METAL_VERSION__
#include "bake.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_field_lane_each = 4, material_field_lane_luminance = 5, material_curve_knots = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

#define MATERIAL_SCALARS(APPLY) \
    APPLY(float32, float) \
    APPLY(uint32, uint32_t) \
    APPLY(int32, int32_t) \
    APPLY(uint16, uint16_t) \
    APPLY(uint8, uint8_t)

#define MATERIAL_SCALAR(name, type) material_scalar_##name ANNOTATED("scalar", #type),

typedef enum material_scalar : uint32_t { MATERIAL_SCALARS(MATERIAL_SCALAR) } material_scalar;

#undef MATERIAL_SCALAR

typedef enum material_field_kind : uint32_t {
    material_field_kind_image,
    material_field_kind_noise,
    material_field_kind_property,
    material_field_kind_cavity,
    material_field_kind_curvature MEANING("At the chosen radius, lanes 0 and 1 give effective convexities from largest to smallest. Lanes 2 and 3 give the relief's principal direction"),
    material_field_kind_identity
} material_field_kind;

typedef enum material_field_space : uint32_t { material_field_space_automatic, material_field_space_site, material_field_space_stock, material_field_space_raster } material_field_space;

typedef struct material_knot {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the field gives");
    float taken PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the control takes there");
} material_knot;

typedef struct material_curve {
    material_knot knots MEANING("Points of the curve by rising share. Two at one share make a step, or a corner where they are one point")[material_curve_knots];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_curve_knots, "Points in use, below 2 for a straight line");
#ifdef __METAL_VERSION__
    auto operator()(const float share) const -> float3;
#endif
} material_curve;

typedef struct material_field {
#ifdef __METAL_VERSION__
    metal_table_texture image;
#else
    void* _Nullable image;
#endif
    material_field_kind kind;
    material_property property MEANING("Property to read, or element, constituent, part, or region for one seeded draw per identity");
    uint32_t lane MEANING("Channel read, 0 to 3. In an image, 4 gives each lane of the control its own channel and 5 reads the Rec.709 luminance of the first 3");
    float radius;
    float scale;
    packed_float3 offset;
    uint32_t octaves;
    uint32_t seed;
    float least;
    float most;
    material_curve curve MEANING("Way the control follows the field between its ends");
    material_field_space space MEANING("Metric site or stock coordinates, or a raster fitted to the entire domain. Automatic uses the scale to distinguish them");
} material_field;

typedef struct material_varying {
    packed_float4 least;
    packed_float4 most;
    uint32_t offset;
    uint32_t lanes;
    material_scalar scalar;
    uint32_t reserved;
    material_field field;
} material_varying;

static_assert(sizeof(material_curve) == 68U && sizeof(material_field) == 128U && sizeof(material_varying) == 176U);

#ifdef __cplusplus

enum { material_reduction_texels = 1024 };

struct Material_area {
    material_texel mean;
    float largest;
};

#endif

#ifdef __METAL_VERSION__

struct Bake_pixel {
    uint2 pixel;
    uint index;
    uint2 stored;

    explicit Bake_pixel(const constant Material_region& region)
        : pixel{grid_position()}, index{(pixel.y - region.first.y) * region.stride + pixel.x - region.first.x}, stored{region.whole != 0U ? pixel : pixel - uint2(region.first.x, region.first.y)} {}
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALARS]

static inline uint32_t material_scalar_size(const material_scalar scalar) {
    switch (scalar) {
#define MATERIAL_SIZE(name, type) \
    case material_scalar_##name: \
        return sizeof(type);
        MATERIAL_SCALARS(MATERIAL_SIZE)
#undef MATERIAL_SIZE
    }
}

#ifdef __METAL_VERSION__

// --- [CURVES]

inline auto material_curve::operator()(const float share) const -> float3 {
    const uint last = metal::min(count, uint(material_curve_knots)) - 1U;
    const auto knot = [&](const uint index) { return float2(knots[index].share, knots[index].taken); };
    const auto drawn = [&] {
        const uint from = fold(Steps<material_curve_knots - 2>(last - 1U), 0U, [&](const uint index, const uint held) { return knots[index + 1U].share <= share ? index + 1U : held; });
        const float2 start = knot(from);
        const float2 span = knot(from + 1U) - start;
        const float2 before = start - knot(metal::max(from, 1U) - 1U);
        const float2 after = knot(metal::min(from + 2U, last)) - knot(from + 1U);
        const float steepness = safe_div(span.y, span.x);
        const auto joined = [&](const float2 beside) {
            const float other = beside.y / beside.x;
            const float parabola = (steepness * beside.x + other * span.x) / (beside.x + span.x);
            return beside.x > 0.0F ? (metal::sign(steepness) + metal::sign(other)) * metal::min3(metal::abs(steepness), metal::abs(other), 0.5F * metal::abs(parabola)) : steepness;
        };
        const float2 rates(joined(before), joined(after));
        const float t = metal::saturate(safe_div(share - start.x, span.x, 1.0F));
        const float2 excess(rates.x - steepness, rates.x + rates.y - 2.0F * steepness);
        const bool inside = share >= start.x && share < start.x + span.x;
        const float rate = rates.x + t * (3.0F * t * excess.y - 2.0F * (excess.x + excess.y));
        const float bend = safe_div(6.0F * t * excess.y - 2.0F * (excess.x + excess.y), span.x);
        return float3(start.y + span.x * t * (rates.x + t * (t * excess.y - excess.x - excess.y)) + (span.x > 0.0F ? 0.0F : t * span.y), float2(rate, bend) * float(inside));
    };
    return count > 1U ? drawn() : float3(share, 1.0F, 0.0F);
}

// --- [TEXELS]

[[gnu::always_inline]] static inline auto texel_of(const Surface_state held, const float coverage) -> material_texel {
    const auto& around = held.surroundings;
    const auto base = metric_relief(held.site, held.height);
    const auto coat = metric_relief(held.site, held.coat);
    const auto directional = [](const metal::float2x2 covariance) { return float2(covariance[0].x - covariance[1].y, covariance[0].y + covariance[1].x); };
    const bool visible = coverage * held.surface.opacity > 0.0F;
    const uint element = visible ? held.element : 0U;
    const float3 spread(held.surface.subsurface_radius.rgb);
    const float reach = held.surface.subsurface.a > 0.0F ? metal::max3(spread.x, spread.y, spread.z) : 0.0F;
    return {
        .surface = held.surface,
        .height = held.height.value,
        .slope = base.slope,
        .slope_variance = base.slope_variance(),
        .coat_height = held.coat.value,
        .coat_slope = coat.slope,
        .coat_slope_variance = coat.slope_variance(),
        .pores = held.pores.value,
        .moisture = held.moisture.value,
        .oxide = held.oxide,
        .deposit = held.deposit,
        .wear = held.wear,
        .edge_distance = held.edge.value,
        .worn = around.worn.value,
        .coverage = coverage,
        .sky = around.sky,
        .visibility = around.visibility.value * held.local_visibility,
        .convexity = around.shapes[0].convexity,
        .loose = around.loose.value,
        .water = around.water.value,
        .element = float2(uint2(element, element >> 16U) & 0xFFFFU),
        .constituent = visible ? float(held.constituent) : 0.0F,
        .region = float(around.region),
        .runoff = float2(around.runoff[0].value, around.runoff[1].value),
        .washed = around.washed,
        .part = visible ? float(held.part) : 0.0F,
        .glint_density = held.glint_density,
        .glint_roughness = held.glint_roughness,
        .spread_slope = reach > 0.0F ? held.shape(reach).slope : base.slope,
        .slope_covariance = directional(base.slope_covariance),
        .coat_slope_covariance = directional(coat.slope_covariance),
    };
}

template <typename Row>
static inline auto property_value(const Row row, const uint property) -> float4 {
    constexpr uint lanes = sizeof(float4) / sizeof(float);
    const auto held = [&](const uint named) {
        const float4 stored = row(named / lanes);
        const auto lane = [&](const uint next) { return named % lanes + next < lanes ? stored[named % lanes + next] : 0.0F; };
        return float4(lane(0U), lane(1U), lane(2U), lane(3U));
    };
    const auto normal = [&](const uint slope) { return float4(raster_up(slope_normal(held(slope).xy)), 0.0F); };
    const auto resolved = [&](const uint roughness, const uint variance) {
        return float4(metal::sqrt(metal::sqrt(metal::saturate(metal::powr(held(roughness).x, 4.0F) + held(variance).x))), 0.0F, 0.0F, 0.0F);
    };
    const auto direction = [&] {
        const float2 moment = held(material_property_anisotropy).xy;
        const float strength = metal::saturate(metal::length(moment));
        return float4(1.0F - metal::sqrt((1.0F - strength) / (1.0F + strength)), strength > 0.0F ? -0.5F * metal::precise::atan2(moment.y, moment.x) : 0.0F, 0.0F, 0.0F);
    };
    switch (property) {
    case material_property_color:
        return float4(surface_color(held(material_property_base), held(material_property_conductor), held(material_property_conductor_weight).x), held(material_property_opacity).x);
    case material_property_normal:
        return normal(material_property_slope);
    case material_property_coat_normal:
        return normal(material_property_coat_slope);
    case material_property_resolved_roughness:
        return resolved(material_property_roughness, material_property_slope_variance);
    case material_property_coat_resolved_roughness:
        return resolved(material_property_coat_roughness, material_property_coat_slope_variance);
    case material_property_direction:
        return direction();
    }
    return held(property);
}

template <typename Step, uint... Row>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step, metal::integer_sequence<uint, Row...>) {
    return (... + step(Row, reinterpret_cast<const float4*>(&texel)[Row]));
}

template <typename Step>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step) {
    return each_row(texel, step, metal::make_integer_sequence<uint, material_texel_rows>{});
}

// --- [STAGE_PARAMETERS]

constant bool material_is_varied [[function_constant(0)]];

template <typename Stage>
struct Stage_parameters {
    const device Stage& record;
    const device material_varying* controls;
    const device uint* values;

    [[gnu::always_inline]] auto at(const constant Material_region& region, const uint index) const -> Stage {
        Stage own = record;
        thread uchar* const bytes = reinterpret_cast<thread uchar*>(&own);
        fold(Steps<material_most_controls>(region.controls), index * region.words, [&](const uint control, const uint from) {
            const uint first = controls[control].offset;
            const uint size = material_scalar_size(controls[control].scalar);
            const Steps<4U> lanes(controls[control].lanes);
            each(lanes, [&](const uint lane) {
                const auto word = as_type<uchar4>(values[from + lane]);
                each(Steps<sizeof(uint)>(size), [&](const uint part) { bytes[first + lane * size + part] = word[part]; });
            });
            return from + lanes.count;
        });
        return own;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Stage>
[[kernel]] void material_formed(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1), function_constant(material_is_varied)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device uint* values [[buffer(7), function_constant(material_is_varied)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage own = material_is_varied ? Stage_parameters<Stage>{record, controls, values}.at(region, index) : Stage{};
    const Stage* const active = material_is_varied ? static_cast<const Stage*>(&own) : static_cast<const Stage*>(&record);
    after[index] = (*active)(before[index]);
}

template <typename Stage, auto Own, uint... Second>
[[kernel]] void material_led(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1), function_constant(material_is_varied)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Surface_state* second [[buffer(5)]],
    const device Dual<2>* shares [[buffer(6), function_constant(material_is_varied)]],
    const device uint* values [[buffer(7), function_constant(material_is_varied)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage own = material_is_varied ? Stage_parameters<Stage>{record, controls, values}.at(region, index) : Stage{};
    const Stage* const active = material_is_varied ? static_cast<const Stage*>(&own) : static_cast<const Stage*>(&record);
    after[index] = (*active)(before[index], second[index + Second]..., material_is_varied && region.led != 0U ? shares[index] : Dual<2>(record.*Own));
}

#define MATERIAL_STAGE(stage) INSTANTIATE_KERNEL(#stage, material_formed, stage)

#define MATERIAL_FIELD_STAGE(stage) INSTANTIATE_KERNEL(#stage, material_led, stage, &stage::height)

#define MATERIAL_JOIN(stage) INSTANTIATE_KERNEL(#stage, material_led, stage, &stage::share, 0U)

#else

#define MATERIAL_STAGE(stage) typedef stage material_formed_##stage

#define MATERIAL_FIELD_STAGE(stage) MATERIAL_STAGE(stage)

#define MATERIAL_JOIN(stage) typedef stage material_joined_##stage

#endif
