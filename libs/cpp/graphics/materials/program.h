#pragma once

#include "../shading/parameter.h"
#include "../shading/primitives.h"
#include "bake.h"
#include "texel.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_field_lane_each = 4, material_field_lane_luminance = 5 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_scalar : uint32_t { material_scalar_float32, material_scalar_uint32, material_scalar_int32, material_scalar_uint16, material_scalar_uint8 } material_scalar;

typedef enum material_field_kind : uint32_t {
    material_field_kind_image,
    material_field_kind_noise,
    material_field_kind_property,
    material_field_kind_cavity,
    material_field_kind_curvature
} material_field_kind;

typedef struct material_field {
#ifdef __METAL_VERSION__
    metal_table_texture image;
#else
    void* _Nullable image;
#endif
    material_field_kind kind;
    material_property property;
    uint32_t lane MEANING("Channel read, 0 to 3. In an image, 4 gives each lane of the control its own channel and 5 reads the Rec.709 luminance of the first 3");
    float radius;
    float scale;
    packed_float3 offset;
    uint32_t octaves;
    uint32_t seed;
    float least;
    float most;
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

static_assert(sizeof(material_field) == 56U && sizeof(material_varying) == 104U);

#ifdef __METAL_VERSION__

#include "../imaging/relief/domain.h"
#include "../shading/grid.h"
#include "../shading/instantiation.h"
#include "../shading/noise.h"
#include "stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel {
    uint2 pixel;
    uint index;
    uint2 stored;

    explicit Texel(const constant Material_region& region)
        : pixel{grid_position()}, index{(pixel.y - region.first.y) * region.stride + pixel.x - region.first.x}, stored{region.whole != 0U ? pixel : pixel - uint2(region.first.x, region.first.y)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXELS]

static inline auto metric_slope(const Surface_location at, const Dual<2> relief) -> float3 {
    const metal::float3x3 axes = surface_axes(at);
    const float across = safe_div(relief.slope.x, metal::length(at.dx));
    const float down = safe_div(relief.slope.y - across * metal::dot(at.dy, axes[0]), metal::dot(at.dy, axes[1]));
    return float3(across, down, safe_div(relief.slope_variance, 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy))));
}

static inline auto texel_of(const Surface_state held, const float coverage) -> material_texel {
    const auto around = held.surroundings;
    const float3 slope = metric_slope(held.site, held.height);
    const float3 coat_slope = metric_slope(held.site, held.coat);
    return {
        .surface = held.surface,
        .height = held.height.value,
        .slope = slope.xy,
        .slope_variance = slope.z,
        .coat_height = held.coat.value,
        .coat_slope = coat_slope.xy,
        .coat_slope_variance = coat_slope.z,
        .pores = held.pores,
        .moisture = held.moisture,
        .oxide = held.oxide,
        .deposit = held.deposit,
        .wear = held.wear,
        .edge_distance = held.edge.value,
        .worn = around.worn.value,
        .coverage = coverage,
        .sky = around.sky.xyz,
        .visibility = around.sky.w,
        .convexity = around.convexity,
        .loose = around.loose.value,
        .water = around.water.value,
        .element = float2(uint2(held.element, held.element >> 16U) & 0xFFFFU),
        .constituent = float(held.constituent),
        .region = float(around.region),
        .runoff = around.runoff,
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
    const auto color = [&] {
        const float4 base = held(material_property_base);
        const float4 conductor = held(material_property_conductor);
        return float4(metal::mix(base.rgb * base.a, conductor.rgb, conductor.a), held(material_property_opacity).x);
    };
    const auto direction = [&] {
        const float2 moment = held(material_property_anisotropy).xy;
        const float strength = metal::saturate(metal::length(moment));
        return float4(1.0F - metal::sqrt((1.0F - strength) / (1.0F + strength)), strength > 0.0F ? -0.5F * metal::precise::atan2(moment.y, moment.x) : 0.0F, 0.0F, 0.0F);
    };
    return property == material_property_color                     ? color()
           : property == material_property_normal                  ? normal(material_property_slope)
           : property == material_property_coat_normal             ? normal(material_property_coat_slope)
           : property == material_property_resolved_roughness      ? resolved(material_property_roughness, material_property_slope_variance)
           : property == material_property_coat_resolved_roughness ? resolved(material_property_coat_roughness, material_property_coat_slope_variance)
           : property == material_property_direction               ? direction()
                                                                   : held(property);
}

template <typename Step, uint... Row>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step, metal::integer_sequence<uint, Row...>) {
    return (... + step(Row, reinterpret_cast<const float4*>(&texel)[Row]));
}

template <typename Step>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step) {
    return each_row(texel, step, metal::make_integer_sequence<uint, material_texel_rows>{});
}

// --- [STAGES]

template <typename Stage, bool Varied>
struct Stage_records {
    const device Stage& record;
    const device material_varying* controls;
    const device uint* values;

    auto at(const constant Material_region& region, const uint index) const -> Stage {
        Stage own = record;
        thread uint* const words = reinterpret_cast<thread uint*>(&own);
        fold(Steps<material_most_controls>(region.controls), index * region.words, [&](const uint control, const uint from) {
            const uint first = controls[control].offset / sizeof(uint);
            const Steps<4U> lanes(controls[control].lanes);
            each(lanes, [&](const uint lane) { first + lane < sizeof(Stage) / sizeof(uint) ? void(words[first + lane] = values[from + lane]) : void(); });
            return from + lanes.count;
        });
        return own;
    }
};

template <typename Stage>
struct Stage_records<Stage, false> {
    const device Stage& record;
    const device material_varying* controls;
    const device uint* values;

    auto at(const constant Material_region&, const uint) const -> const device Stage& { return record; }
};

template <typename Stage, bool Varied>
[[kernel]] void material_formed(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device uint* values [[buffer(7)]]) {
    const uint index = Texel{region}.index;
    after[index] = Stage_records<Stage, Varied>{record, controls, values}.at(region, index)(before[index]);
}

template <typename Stage, bool Varied>
[[kernel]] void material_led(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Dual<2>* shares [[buffer(6)]],
    const device uint* values [[buffer(7)]]) {
    const uint index = Texel{region}.index;
    after[index] = Stage_records<Stage, Varied>{record, controls, values}.at(region, index)(before[index], region.led != 0U ? shares[index] : Dual<2>(record.height));
}

template <typename Stage, bool Varied>
[[kernel]] void material_joined(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Surface_state* second [[buffer(5)]],
    const device Dual<2>* shares [[buffer(6)]],
    const device uint* values [[buffer(7)]]) {
    const uint index = Texel{region}.index;
    after[index] = Stage_records<Stage, Varied>{record, controls, values}.at(region, index)(before[index], second[index], region.led != 0U ? shares[index] : Dual<2>(record.share));
}

#define MATERIAL_FORM(stage, form) \
    INSTANTIATE_KERNEL(#stage, form, stage, false); \
    INSTANTIATE_KERNEL(#stage "_varied", form, stage, true)

#define MATERIAL_STAGE(stage) MATERIAL_FORM(stage, material_formed)

#define MATERIAL_FIELD_STAGE(stage) MATERIAL_FORM(stage, material_led)

#define MATERIAL_JOIN(stage) MATERIAL_FORM(stage, material_joined)

#else

#define MATERIAL_STAGE(stage) typedef stage material_formed_##stage

#define MATERIAL_FIELD_STAGE(stage) MATERIAL_STAGE(stage)

#define MATERIAL_JOIN(stage) typedef stage material_joined_##stage

#endif
