#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "slots.h"
#include "texel.h"
#ifdef __METAL_VERSION__
#include "bake.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "loss.h"
#include "stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_field_lane_each = 4, material_field_lane_luminance = 5 };

// --- [TYPES] ---------------------------------------------------------------------------

#define MATERIAL_SCALARS(APPLY) \
    APPLY(float32, float) \
    APPLY(uint32, uint32_t) \
    APPLY(int32, int32_t) \
    APPLY(uint16, uint16_t) \
    APPLY(uint8, uint8_t)

#define MATERIAL_SCALAR(name, type) material_scalar_##name ANNOTATED("scalar", #type),

typedef enum __attribute__((enum_extensibility(closed))) material_scalar : uint32_t { MATERIAL_SCALARS(MATERIAL_SCALAR) } material_scalar;

#undef MATERIAL_SCALAR

typedef enum __attribute__((enum_extensibility(closed))) material_field_kind : uint32_t {
    material_field_kind_image,
    material_field_kind_noise,
    material_field_kind_property,
    material_field_kind_cavity,
    material_field_kind_curvature MEANING("At the chosen radius, lanes 0 and 1 give effective convexities from largest to smallest. Lanes 2 and 3 give the relief's principal direction"),
    material_field_kind_identity
} material_field_kind;

typedef enum __attribute__((enum_extensibility(closed))) material_field_space : uint32_t {
    material_field_space_automatic,
    material_field_space_site,
    material_field_space_stock,
    material_field_space_raster
} material_field_space;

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

static_assert(sizeof(material_field) == 128U && sizeof(material_varying) == 176U);

#ifdef __cplusplus

enum { material_reduction_texels = 1024 };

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

template <typename Stage, uint Loss = material_loss_none>
[[kernel]] void material_formed(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1), function_constant(material_is_varied)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device uint* values [[buffer(7), function_constant(material_is_varied)]],
    constant Material_history& history [[buffer(material_history_slot), function_constant(material_has_losses)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage own = material_is_varied ? Stage_parameters<Stage>{record, controls, values}.at(region, index) : Stage{};
    const Stage* const active = material_is_varied ? static_cast<const Stage*>(&own) : static_cast<const Stage*>(&record);
    const auto past = [&] { return Stage_history{history, index}; };
    const auto form = [&]() __attribute__((always_inline)) {
        const Surface_location stock = before[index].stock;
        const Surface_state held = material_has_losses ? past().given(before[index]) : before[index];
        after[index] = formed_after<Loss>(*active, held, past);
        material_has_losses ? past().settle(stock, held.stock, after[index]) : void();
    };
    const bool skips = material_has_losses ? past().skipped() : false;
    skips ? void() : form();
}

template <typename Stage, auto Own, uint... Second>
[[kernel]] void material_led(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1), function_constant(material_is_varied)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* after [[buffer(4)]],
    const device Surface_state* second [[buffer(5)]],
    const device Dual<2>* shares [[buffer(6), function_constant(material_is_varied)]],
    const device uint* values [[buffer(7), function_constant(material_is_varied)]],
    constant Material_history& history [[buffer(material_history_slot), function_constant(material_has_losses)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage own = material_is_varied ? Stage_parameters<Stage>{record, controls, values}.at(region, index) : Stage{};
    const Stage* const active = material_is_varied ? static_cast<const Stage*>(&own) : static_cast<const Stage*>(&record);
    const auto past = [&] { return Stage_history{history, index}; };
    const auto form = [&]() __attribute__((always_inline)) {
        const Surface_location stock = before[index].stock;
        const Surface_state held = material_has_losses ? past().given(before[index]) : before[index];
        after[index] = (*active)(held, second[index + Second]..., material_is_varied && region.led != 0U ? shares[index] : Dual<2>(record.*Own));
        material_has_losses ? past().settle(stock, held.stock, after[index]) : void();
    };
    const bool skips = material_has_losses ? past().skipped() : false;
    skips ? void() : form();
}

template <typename Stage>
[[kernel]] void material_lost(const device Stage& record [[buffer(0)]],
    const device material_varying* controls [[buffer(1), function_constant(material_is_varied)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Differential* losses [[buffer(4)]],
    device Surface_location* places [[buffer(5)]],
    const device uint* values [[buffer(7), function_constant(material_is_varied)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage own = material_is_varied ? Stage_parameters<Stage>{record, controls, values}.at(region, index) : Stage{};
    const Stage* const active = material_is_varied ? static_cast<const Stage*>(&own) : static_cast<const Stage*>(&record);
    const auto loss = active->lost(before[index]);
    losses[index] = depth_in(loss);
    keep_place(loss, places, index);
}

#define MATERIAL_STAGE(stage) INSTANTIATE_KERNEL(#stage, material_formed, stage)

#define MATERIAL_FIELD_STAGE(stage) INSTANTIATE_KERNEL(#stage, material_led, stage, &stage::height)

#define MATERIAL_JOIN(stage) INSTANTIATE_KERNEL(#stage, material_led, stage, &stage::share, 0U)

#define MATERIAL_WEAR(stage) \
    INSTANTIATE_KERNEL(#stage, material_formed, stage, material_loss_worn); \
    INSTANTIATE_KERNEL(#stage "_worn", material_lost, stage)

#define MATERIAL_BREAK(stage) \
    INSTANTIATE_KERNEL(#stage, material_formed, stage, material_loss_broken); \
    INSTANTIATE_KERNEL(#stage "_broken", material_lost, stage)

#else

#define MATERIAL_STAGE(stage) typedef stage material_formed_##stage

#define MATERIAL_FIELD_STAGE(stage) MATERIAL_STAGE(stage)

#define MATERIAL_JOIN(stage) typedef stage material_joined_##stage

#define MATERIAL_WEAR(stage) typedef stage material_worn_##stage

#define MATERIAL_BREAK(stage) typedef stage material_broken_##stage

#endif
