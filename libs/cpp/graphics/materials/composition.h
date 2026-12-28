#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/primitives.h"
#include "stage.h"
#include "texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_contribution {
    material_property property MEANING("Stored property the second surface gives. A slope comes with its height, and a distance or an identity is taken as it is");
    field_operation operation MEANING("How it meets what the first surface holds");
    float detail PARAMETER(parameter_unit_meter,
        0.0F,
        1.0F,
        "Width under which the first surface keeps its own departures, as the figure of a board under the tone of another. The widest a join states serves all of it, and 0 takes the second whole")
        USUAL(0.0F, 0.05F);
#ifdef __METAL_VERSION__
    MEANING("Meters of relief it wants evened out in both surfaces") auto spanned() const -> float { return detail; }

    auto lanes() const -> bool4;
    auto broad(const Surface_state& held, const Surface_state& second, const Surface_state& held_level, const Surface_state& second_level) const -> Surface_state;
    auto joined(const Surface_state& held, const Surface_state& second, const Dual<2> share, const Dual<2> lift) const -> Surface_state;
#endif
} material_contribution;

ROWS(material_contribution);

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_adjustment {
    material_property property MEANING("Stored property it states. An age of 0 is a face laid or cleaned just now");
    field_operation operation MEANING("How the value meets what the surface holds");
    packed_float4 value PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Value in the unit of that property, one number for each of its lanes");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area it holds on");
    STAGE
} material_adjustment;

typedef struct ROLE(join, 1.0F) SUBJECT(pattern) material_mixture {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material takes");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border, from a gradual blend at 0 to a cut at 1");
    float relief PARAMETER(parameter_unit_per_meter, 0.0F, 100000.0F, "Share the higher surface gains per meter it stands above the other") USUAL(0.0F, 1000.0F);
    uint32_t reserved;
    material_contribution_rows gives MEANING("What the second surface gives, so a smudge can change the gloss alone and an emboss the relief alone. Without any it gives all it holds");
#ifdef __METAL_VERSION__
    auto sets_overburden() const -> bool { return gives.count == 0U; }
#endif
    JOIN
} material_mixture;

typedef struct ROLE(join, 1.0F) SUBJECT(form) material_layer {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material covers");
    float thickness PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height of the second material over what it lies on") USUAL(-0.02F, 0.02F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the second material fills the relief below, from following it at 0 to a level surface at 1");
    float blend PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    float clearance PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Air between the support and the second material. Above 0 it stands as a sheet of the given thickness with open edges");
    packed_float3 backing TINT("Tint of the sheet on its underside and edges, black for the same color as the face");
    material_contribution_rows gives MEANING("What the second surface gives. Without any it gives all it holds");
    JOIN
} material_layer;

typedef struct ROLE(substance, 1.0F) SUBJECT(light) material_texture {
    float height PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height over the surface below") USUAL(-0.05F, 0.05F);
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is bare metal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction where it is no metal");
    simd_float4 color COLOR("Color in linear Rec.709 and coverage, each control taking a value or the picture that varies it");
    simd_float4 emission PARAMETER(parameter_unit_one, 0.0F, 10000000.0F, "Color of the light it gives off, linear Rec.709, and its luminance in cd/m2") USUAL(0.0F, 1000.0F);
    packed_float3 normal PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Direction the face looks, right, down and out, as a normal map between -1 and 1 states it, 0 in all three taking the slope of the height");
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of a clear film over it, 0 for none") USUAL(0.0F, 0.8F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the film");
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light entering the body that passes through it");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Way through the body on which light takes the color of its clear part, 0 for a thin sheet with the color of its face") USUAL(0.0F, 0.1F);
    float coat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under a clear varnish");
    simd_float4 specular PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tint of the highlight where it is no metal, linear Rec.709, and its strength");
    simd_float4 fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the fibers standing on it, linear Rec.709, and their share");
    packed_float3 clear COLOR("Color light has after that way through the clear part, linear Rec.709");
    float fuzz_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fibers");
    float coat_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the varnish");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky a picture of shade leaves, before the relief takes its own");
    STAGE
#ifdef __METAL_VERSION__
    auto supplies_slope() const -> bool { return metal::any(float3(normal) != 0.0F); }
#endif
} material_texture;

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_displacement {
    float height PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height added to the surface, which a field may vary by a picture, a noise or the distance to an edge") USUAL(-0.05F, 0.05F);
    STAGE
} material_displacement;

static_assert(sizeof(material_contribution) == 12U && sizeof(material_adjustment) == 28U && sizeof(material_mixture) == 32U && sizeof(material_layer) == 48U);

#ifdef __METAL_VERSION__

#include "graphics/materials/fields/reading.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/properties.h"

struct Sample_meeting {
    const Field_sample& first;
    const Field_sample& second;
    const Field_sample& share;

    auto before(const uint index) const -> const Field_sample& { return index == 1U ? first : index == 2U ? second : share; }

    auto linked() const -> bool { return false; }

    [[gnu::noinline]] auto combined(const Surface_location& site, const field_operation operation) const -> Field_sample {
        const field_combination met{
            .operation = operation, .first = 1U, .second = 2U, .mask = 3U, .first_lane = field_lane_each, .second_lane = field_lane_each, .mask_lane = field_lane_each, .share = 1.0F
        };
        return met(Field_site(site), *this);
    }
};

struct Surface_rows {
    metal::array<float4, sizeof(shading_surface_properties) / sizeof(float4)> held;
};

struct Departure {
    float rate MEANING("Step of a texel over that of the surfaces formed wide");
    bool relief MEANING("A height, which has no least and no most");

    auto operator()(const float own, const float level, const float second) const -> float {
        const float bounded = metal::clamp(own + second - level, metal::min(metal::min3(own, level, second), 0.0F), metal::max(metal::max3(own, level, second), 1.0F));
        return present(second - level) ? relief ? own + second - level : bounded : second;
    }

    auto operator()(const float2 own, const float2 level, const float2 second) const -> float2 { return float2((*this)(own.x, level.x, second.x), (*this)(own.y, level.y, second.y)); }

    auto operator()(const float3 own, const float3 level, const float3 second) const -> float3 {
        return float3((*this)(float2(own.xy), float2(level.xy), float2(second.xy)), (*this)(own.z, level.z, second.z));
    }

    auto operator()(const Dual<2>& own, const Dual<2> level, const Dual<2> second) const -> Dual<2> {
        const Dual<2> step = (second.without_unresolved_variance() - level.without_unresolved_variance()).pulled_back(metal::float2x2(rate));
        return present(step.value) ? with<&Dual<2>::value>(own + step, (*this)(own.value, level.value, second.value)) : second;
    }

    template <typename T>
    auto operator()(const T own, const T level, const T second) const -> Dual<2> {
        return (*this)(own.field(), level.field(), second.field());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTRIBUTIONS]

[[gnu::noinline]] static inline auto mixed_by(const Dual<2>& first, const Dual<2>& second, const Dual<2>& share) -> Dual<2> { return mix(first, second, share); }

static inline auto mixed_by(const Differential first, const Differential second, const Dual<2>& share) -> Differential { return mixed_by(first.field(), second.field(), share); }

static inline auto mixed_by(const Filtered first, const Filtered second, const Dual<2>& share) -> Filtered { return mixed_by(first.field(), second.field(), share); }

template <typename T>
static inline auto mixed_by(const T first, const T second, const Dual<2>& share) -> T {
    return metal::mix(first, second, share.value);
}

static inline auto restored(const Field_sample sample, const float) -> float { return sample.value.x; }

static inline auto restored(const Field_sample sample, const float2) -> float2 { return sample.value.xy; }

static inline auto restored(const Field_sample sample, const float3) -> float3 { return sample.value.xyz; }

template <typename T>
static inline auto restored(const Field_sample sample, const T) -> T {
    return sample.lane(field_lane_x);
}

static inline auto spread_of(const float4 first, const float4 second, const float4 step, const float4 share, const float4 occupied) -> float4 {
    return ((1.0F - share) * (1.0F - share) + occupied) * first + (share * share + occupied) * second + occupied * step * step;
}

#define HELD_POINTER(name, number, lanes, start, weight, type, member, ...) , &Surface_state::member
#define HELD_BROAD(name, number, lanes, start, weight, type, member, ...) \
    , uint(property) == uint(material_property_##name) ? type(departed(held.member, held_level.member, second_level.member)) : taken.member
#define AROUND_POINTER(name, ...) , &Surface_surroundings::name
#define AROUND_BROAD(name, number, lanes, start, weight, type, ...) \
    , uint(property) == uint(material_property_##name) ? type(departed(held.surroundings.name, held_level.surroundings.name, second_level.surroundings.name)) : taken.surroundings.name

inline auto material_contribution::lanes() const -> bool4 {
    const uint first = uint(property) % 4U;
    const uint4 lane(0U, 1U, 2U, 3U);
    return lane >= first && lane < first + material_property_lanes(uint(property));
}

[[gnu::always_inline]] inline auto material_contribution::broad(const Surface_state& held, const Surface_state& second, const Surface_state& held_level, const Surface_state& second_level) const
    -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const uint named = uint(property);
        const bool relief = named == uint(material_property_height);
        const Departure departed{safe_div(held.site.footprint(), held_level.site.footprint(), 1.0F), relief || named == uint(material_property_coat_height)};
        const auto faced = [&]() __attribute__((always_inline)) {
            const auto rows_of = [](const Surface_state& state) { return *reinterpret_cast<const thread Surface_rows*>(&state.surface); };
            const uint row = named / 4U;
            const float4 own = rows_of(held).held[row];
            const float4 level = rows_of(held_level).held[row];
            const float4 other = rows_of(second_level).held[row];
            const float4 toned = metal::min(own * safe_div(other, level), metal::max(other, 1.0F));
            const float4 shifted(departed(float2(own.xy), float2(level.xy), float2(other.xy)), departed(float2(own.zw), float2(level.zw), float2(other.zw)));
            Surface_rows rows = rows_of(second);
            rows.held[row] = metal::select(rows.held[row], material_property_lanes(named) > 2U ? metal::select(other, toned, level > 0.0F) : shifted, lanes());
            return second.with<&Surface_state::surface, &Surface_state::conductor>(
                *reinterpret_cast<const thread shading_surface_properties*>(&rows), named == uint(material_property_conductor) ? Band_spectrum() : second.conductor);
        };
        const auto stated = [&]() __attribute__((always_inline)) {
            const Surface_state taken = relief ? second.with<&Surface_state::recess, &Surface_state::recess_extent>(held.recess, held.recess_extent) : second;
            const auto around =
                with<&Surface_surroundings::sky MATERIAL_PROPERTIES(NOTHING, AROUND_POINTER, NOTHING)>(taken.surroundings, taken.surroundings.sky MATERIAL_PROPERTIES(NOTHING, AROUND_BROAD, NOTHING));
            return taken.with<&Surface_state::surroundings MATERIAL_PROPERTIES(HELD_POINTER, NOTHING, NOTHING)>(around MATERIAL_PROPERTIES(HELD_BROAD, NOTHING, NOTHING));
        };
        return named < uint(material_property_height) ? faced() : stated();
    });
}

struct Property_change {
    material_contribution rule;
    const Surface_location& site;
    const Dual<2>& share;
    const thread Field_sample* supplied = nullptr;
    uint name = 0U;

    auto replaces() const -> bool { return rule.operation == field_operation_over; }

    auto counted() const -> bool { return rule.operation == field_operation_sum || rule.operation == field_operation_difference; }

    template <typename T>
    auto given(const T& other) const -> T {
        return supplied ? restored(*supplied, other) : other;
    }

    template <material_property Key, typename T>
    auto placed(const T& other, const Dual<2>& lift) const -> T {
        if constexpr (Key == material_property_coat_height) {
            return other + (counted() ? Dual<2>() : lift);
        } else {
            return other;
        }
    }

    template <typename T>
    [[gnu::noinline]] auto met(const T& own, const T& other) const -> T {
        const auto combined = [&] { return Sample_meeting{sample_of(own), sample_of(other), Field_sample(share)}.combined(site, rule.operation); };
        return replaces() ? mixed_by(own, other, share) : restored(combined(), own);
    }

    [[gnu::noinline]] auto facing(thread shading_surface_properties& face, const shading_surface_properties& other) const -> void {
        const uint row = uint(rule.property) / 4U;
        const uint first = uint(rule.property) % 4U;
        const auto shifted = [&] {
            const float4 lanes = supplied->value;
            return float4(lanes[(4U - first) % 4U], lanes[(5U - first) % 4U], lanes[(6U - first) % 4U], lanes[(7U - first) % 4U]);
        };
        Surface_rows rows = *reinterpret_cast<const thread Surface_rows*>(&face);
        const float4 own = rows.held[row];
        const float4 next = supplied ? shifted() : reinterpret_cast<const thread Surface_rows*>(&other)->held[row];
        const auto combined = [&] { return Sample_meeting{Field_sample(own), Field_sample(next), Field_sample(float4(1.0F))}.combined(site, rule.operation).value; };
        rows.held[row] = metal::select(own, replaces() ? next : combined(), rule.lanes());
        face = phase_mixed(face, *reinterpret_cast<const thread shading_surface_properties*>(&rows), share.value);
    }

    [[gnu::noinline]] auto coating(const Dual<2>& coat, const Dual<2>& height, const Dual<2>& raised, const Dual<2>& next) const -> Dual<2> {
        return counted() ? met(coat, raised) : next + (coat - height).without_unresolved_variance();
    }

    [[gnu::noinline]] auto sky(const float3 own, const float3 other) const -> float3 { return safe_normalize(rule.property == material_property_sky ? met(own, given(other)) : own); }

    [[gnu::noinline]] auto curvature(thread Surface_surroundings& around, const Surface_surroundings& other) const -> void {
        around.shapes = collected<material_shape_scales>([&](const uint scale) {
            const auto& shape = around.shapes[scale];
            return Surface_shape{shape.slope, met(shape.convexity, given(other.shapes[scale].convexity))};
        });
    }

    [[gnu::noinline]] auto runoff(thread Surface_surroundings& around, const Surface_surroundings& other) const -> void {
        around.runoff = collected<2>([&](const uint way) {
            const Differential incoming = supplied ? Differential(supplied->lane(way == 0U ? field_lane_x : field_lane_y)) : other.runoff[way];
            return met(around.runoff[way], incoming);
        });
    }

    [[gnu::noinline]] auto glints(const graphics::shading::Flakes& own, const graphics::shading::Flakes& other) const -> graphics::shading::Flakes {
        const auto changed = [&](const material_property lane, const float a, const float b) { return rule.property == lane ? met(a, given(b)) : a; };
        return {
            float2(changed(material_property_glint_density, own.density.x, other.density.x), changed(material_property_coarse_glint_density, own.density.y, other.density.y)),
            float2(changed(material_property_glint_roughness, own.roughness.x, other.roughness.x), changed(material_property_coarse_glint_roughness, own.roughness.y, other.roughness.y)),
            changed(material_property_coarse_glint_share, own.coarse, other.coarse)
        };
    }

    [[gnu::always_inline]] auto applied(const Surface_state& held, const Surface_state& second, const Dual<2>& lift) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            Surface_state result = held;
            const uint named = uint(rule.property);
            const auto faced = [&]() __attribute__((always_inline)) {
                const auto alloy = [&] {
                    const auto bands = [&] { return supplied ? Band_spectrum::reflecting(supplied->value.rgb) : second.metal_bands(); };
                    const bool measured = held.conductor.total() + (supplied ? 0.0F : second.conductor.total()) > 0.0F;
                    return replaces() && measured ? mix(held.metal_bands(), bands(), share.value) : Band_spectrum();
                };
                result.conductor = named == material_property_conductor ? alloy() : held.conductor;
                result.color_ior = replaces() && named == material_property_base ? held.color_ior_beside(second.color_ior, given(second.pores).value, share.value) : held.color_ior;
                facing(result.surface, second.surface);
            };
            const auto relieved = [&]() __attribute__((always_inline)) {
                const Dual<2> raised = given(second.height) + (counted() ? Dual<2>() : lift);
                result.height = met(held.height, raised);
                result.coat = coating(held.coat, held.height, raised, result.height);
                result.pore_light = replaces() || counted() ? met(held.pore_light, supplied ? Dual<2>() : second.pore_light) : held.pore_light;
                result.recess = replaces() ? mixed_by(held.recess, given(second.recess), share) : held.recess;
                result.recess_extent = replaces() && share.value > 0.5F ? given(second.recess_extent) : held.recess_extent;
            };
            const auto stated = [&]() __attribute__((always_inline)) {
                const auto area = [&](const auto& a, const auto& b) { return met(a, given(b)); };
                const auto front = [&](const auto& a, const auto& b) { return share.value > 0.5F ? given(b) : a; };
                const auto own = front;
                const auto solid = area;
                const auto open = area;
                const auto porous = area;
                const auto fired = area;
                const auto deeper = area;
                const auto gathered = area;
                const auto identity = [&](const uint a, const uint b) { return share.value > 0.5F ? supplied ? name : b : a; };
                const auto& a = held.surroundings;
                const auto& b = second.surroundings;
                auto& around = result.surroundings;
                around.sky = sky(a.sky, b.sky);
                const bool4 changed = uint4(material_property_oxide, material_property_deposit, material_property_wear, material_property_heat) == named;
                const auto spreading = [&] {
                    const float4 step = (supplied ? float4(supplied->value.x) : second.spreading()) - held.spreading();
                    return spread_of(held.spread, supplied ? float4(0.0F) : second.spread, step, share.value * float4(changed), share.variance * float4(changed));
                };
                result.spread = replaces() && metal::any(changed) ? spreading() : held.spread;
#define HELD_CHANGE(key, number, lanes, start, weight, type, member, ...) \
    case material_property_##key: \
        return void(result.member = weight(held.member, placed<material_property_##key>(second.member, lift)));
#define AROUND_CHANGE(key, number, lanes, start, weight, ...) \
    case material_property_##key: \
        return void(around.key = weight(a.key, b.key));
                const auto change = [&]() __attribute__((always_inline)) -> void {
                    switch (named) {
                        MATERIAL_PROPERTIES(HELD_CHANGE, AROUND_CHANGE, NOTHING)
                    case material_property_convexity:
                        return curvature(around, b);
                    case material_property_runoff:
                        return runoff(around, b);
                    case material_property_visibility:
                        return void(around.visibility = area(a.visibility, b.visibility));
                    case material_property_region:
                        return void(around.region = identity(a.region, b.region));
                    case material_property_element:
                        return void(result.element = identity(held.element, second.element));
                    case material_property_part:
                        return void(result.part = identity(held.part, second.part));
                    case material_property_constituent:
                        return void(result.constituent = identity(held.constituent, second.constituent));
                    case material_property_lot:
                        return void(result.lot = identity(held.lot, second.lot));
                    }
                    result.flakes = glints(held.flakes, second.flakes);
                };
                change();
                result.cells = named == material_property_pores ? met(held.cells, supplied ? Filtered() : second.cells) : held.cells;
                result.moisture_ior = named == material_property_moisture && share.value > 0.5F ? second.moisture_ior : held.moisture_ior;
                result.coat = named == material_property_loose ? held.coat + (around.loose - a.loose).without_unresolved_variance() : result.coat;
            };
            named < material_property_height ? faced() : named == material_property_height ? relieved() : stated();
            return result;
        });
    }
};

[[gnu::always_inline]] inline auto material_contribution::joined(const Surface_state& held, const Surface_state& second, const Dual<2> share, const Dual<2> lift) const -> Surface_state {
    return Property_change{*this, held.site, share}.applied(held, second, lift);
}

[[gnu::always_inline]] static inline auto contributed(const material_contribution_rows gives, const Surface_state& held, const Surface_state& second, const Dual<2> share, const Dual<2> lift = 0.0F)
    -> Surface_state {
    return fold(Steps<field_rows_limit>(gives.count), held, [&](const uint index, const Surface_state& before) __attribute__((always_inline)) {
        const material_contribution own = gives.first[index];
        return own.joined(before, second, share, lift);
    });
}

template <typename Join, typename = decltype(Join::gives)>
[[gnu::always_inline]] static inline auto broadened(const Join& join, const Surface_state held, const Surface_state second, const Surface_state held_level, const Surface_state second_level, const int)
    -> Surface_state {
    return fold(Steps<field_rows_limit>(join.gives.count), second, [&](const uint index, const Surface_state& before) __attribute__((always_inline)) {
        const material_contribution own = join.gives.first[index];
        return own.detail > 0.0F ? own.broad(held, before, held_level, second_level) : before;
    });
}

MEANING("One property stated without a second surface, an identity by its name") [[gnu::always_inline]] static inline auto adjusted(
    const Surface_state& held, const material_property property, const field_operation operation, const Field_sample value, const uint name, const Dual<2> share) -> Surface_state {
    return Property_change{{property, operation, 0.0F}, held.site, share, &value, name}.applied(held, held, Dual<2>());
}

[[gnu::always_inline]] inline auto material_adjustment::operator()(const Surface_state held) const -> Surface_state {
    return adjusted(held, property, operation, Field_sample(float4(value)), uint(value.x), Dual<2>(share, float2(0.0F), metal::float2x2(0.0F), share * (1.0F - share)));
}

// --- [JOINS]

#define AROUND_MIXED(name, number, lanes, start, weight, ...) , weight(a.name, b.name)
#define HELD_MIXED(name, number, lanes, start, weight, type, member, ...) , weight(first.member, second.member)

[[gnu::always_inline]] static inline auto blended(const Surface_state& first, const Surface_state& second, const Dual<2> share, const float carried = 0.0F) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto weighed = [&](const float x, const float y) { return Mixture::of(share.value, {first.surface.opacity * x, second.surface.opacity * y}); };
        const auto held_by = [&](const float x, const float y) {
            const float whole = (1.0F - share.value) * x + share.value * y;
            const auto carried_share = [&] {
                const float rate = (x / whole) * (y / whole);
                return share.mapped(y * share.value / whole, rate, 2.0F * rate * (x - y) / whole);
            };
            return [weight = whole > FLT_MIN ? carried_share() : share](const auto a, const auto b) { return mixed_by(a, b, weight); };
        };
        const Mixture heated = weighed(float(first.heat > 0.0F), float(second.heat > 0.0F));
        const auto area = [&](const auto x, const auto y) { return mixed_by(x, y, share); };
        const auto solid = held_by(first.surface.opacity, second.surface.opacity);
        const float2 openings(first.opened().value, second.opened().value);
        const auto open = held_by(openings.x, openings.y);
        const auto porous = held_by(first.pores.value, second.pores.value);
        const auto front = [later = first.dominated_by(second.surface, share.value)](const auto x, const auto y) { return later ? y : x; };
        const auto own = front;
        const auto fired = [&](const float x, const float y) { return heated.mean(x, y); };
        const auto gathered = [&](const float3 x, const float3 y) { return weighed(first.surroundings.loose.value, second.surroundings.loose.value).mean(x, y); };
        const auto deeper = [&](const float2 x, const float2 y) { return (1.0F - share.value) * x.x < share.value * y.x ? y : x * float(share.value < 1.0F); };
        const Surface_state& seen = first.dominated_by(second.surface, share.value) ? second : first;
        const auto borne = [](const Surface_state& held) { return held.body_hardness > 0.0F ? held.body_hardness : held.hardness.value; };
        const auto alloyed = [&] { return mix(first.metal_bands(), second.metal_bands(), weighed(first.surface.conductor.a, second.surface.conductor.a).weights.y); };
        const auto& a = first.surroundings;
        const auto& b = second.surroundings;
        const metal::array<Differential, 2> runoff{{area(a.runoff[0], b.runoff[0]), area(a.runoff[1], b.runoff[1])}};
        const auto around = with<&Surface_surroundings::sky, &Surface_surroundings::visibility, &Surface_surroundings::runoff MATERIAL_PROPERTIES(NOTHING, AROUND_POINTER, NOTHING)>(
            seen.surroundings, area(a.sky, b.sky), area(a.visibility, b.visibility), runoff MATERIAL_PROPERTIES(NOTHING, AROUND_MIXED, NOTHING));
        const auto together = seen.with<&Surface_state::surface,
            &Surface_state::surroundings,
            &Surface_state::conductor,
            &Surface_state::cells,
            &Surface_state::pore_light,
            &Surface_state::color_ior,
            &Surface_state::moisture_ior,
            &Surface_state::body_hardness,
            &Surface_state::rind,
            &Surface_state::spread,
            &Surface_state::local_visibility,
            &Surface_state::fold,
            &Surface_state::sheet,
            &Surface_state::flakes MATERIAL_PROPERTIES(HELD_POINTER, NOTHING, NOTHING),
            &Surface_state::coat>(phase_mixed(first.surface, second.surface, share.value),
            around,
            first.surface.conductor.a + second.surface.conductor.a > 0.0F ? alloyed() : seen.conductor,
            held_by(1.0F - openings.x, 1.0F - openings.y)(first.cells, second.cells),
            area(first.pore_light, second.pore_light),
            first.color_ior_beside(second.color_ior, second.pores.value, share.value),
            Mixture::of(share.value, {first.pores.value * first.moisture.value, second.pores.value * second.moisture.value}).mean(first.moisture_ior, second.moisture_ior),
            first.body_hardness + second.body_hardness > 0.0F ? solid(borne(first), borne(second)) : 0.0F,
            seen.rind.counted(area(first.taken, second.taken).field() - seen.taken.field()),
            spread_of(first.spread,
                second.spread,
                second.spreading() - first.spreading(),
                float4(float3(share.value), heated.weights.y),
                float4(float3(share.variance), heated.weights.x * heated.weights.y)),
            area(first.local_visibility, second.local_visibility),
            seen.fold.stated() ? seen.fold : first.fold,
            first.sheet.mixed(second.sheet, share.value),
            first.flakes.mixed(second.flakes, share.value) MATERIAL_PROPERTIES(HELD_MIXED, NOTHING, NOTHING),
            mix(first.coat, second.coat, share, carried));
        return together.with<&Surface_state::soaked>(first.soaked_beside(second.surface, second.soaked, second.water(), share.value, together));
    });
}

[[gnu::always_inline]] static inline auto covered(const Surface_state& first, const Surface_state& second, const Dual<2> area, const float carried = 0.0F) -> Surface_state {
    return blended(first, second, with<&Dual<2>::variance>(area, area.value * (1.0F - area.value)), carried);
}

[[gnu::always_inline]] inline auto material_mixture::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Dual<2> offset = area - 0.5F;
    const auto raised = [&] {
        const Dual<2> rise = (second.coat - held.coat) * (4.0F * relief);
        const Dual<2> shifted = offset + rise * (0.25F - squared(offset));
        const float shared = 4.0F * rise.value * offset.value;
        const auto crossing = Dual<2>::outer(offset.slope, rise.slope * offset.variance);
        return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(
            shifted, metal::fdim(shifted.variance, shared * offset.variance), shifted.slope_covariance + shared * (crossing + metal::transpose(crossing) - offset.slope_covariance));
    };
    const Dual<2> centered = relief > 0.0F ? raised() : offset;
    const float width = metal::max(metal::length(float3(1.0F - contrast, metal::length(centered.slope), metal::sqrt(12.0F * area.variance))), metal::sqrt(FLT_MIN));
    const Dual<2> taken = saturate(centered * (1.0F / width) + 0.5F);
    const float occupancy = taken.value * (1.0F - taken.value);
    const auto shared = with<&Dual<2>::variance>(taken, metal::mix(taken.variance, occupancy, contrast));
    return gives.count > 0U ? contributed(gives, held, second, shared) : blended(held, second, shared);
}

[[gnu::always_inline]] inline auto material_layer::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float carried = 1.0F - leveling;
        const Surface_state whole = second.with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(second.surface, 1.0F));
        const auto lying = [&]() __attribute__((always_inline)) {
            const auto around = with<&Surface_surroundings::loose, &Surface_surroundings::matter>(second.surroundings, held.surroundings.loose, held.surroundings.matter);
            return whole.with<&Surface_state::surroundings, &Surface_state::bed, &Surface_state::ice, &Surface_state::overburden, &Surface_state::lying>(
                around, held.ice.value != 0.0F ? held.bed : second.bed, held.ice, held.overburden, held.lying);
        };
        const Surface_state over = second.surroundings.loose.value > 0.0F ? whole : lying();
        const auto suspended = [&]() __attribute__((always_inline)) {
            const auto& face = over.surface;
            const float4 tint(metal::any(float3(backing) > 0.0F) ? float3(backing) : float3(1.0F), 1.0F);
            const auto back = with<&shading_surface_properties::base, &shading_surface_properties::conductor>(face, face.base * tint, face.conductor * tint);
            const float underside = clearance + held.coat.value * carried;
            return held.supporting(face, back, underside, thickness + over.coat.value - held.surroundings.worn.value, area.value * second.surface.opacity);
        };
        const auto bonded = [&]() __attribute__((always_inline)) {
            const Dual<2> covering = area * (1.0F - held.surroundings.pierced(second.coat + thickness - held.coat * leveling, blend)) * second.surface.opacity;
            const Dual<2> lift = held.coat * carried + thickness - held.surroundings.worn;
            return gives.count > 0U ? contributed(gives, held, over, with<&Dual<2>::variance>(covering, covering.value * (1.0F - covering.value)), lift)
                                    : covered(held, over.raised(lift), covering, carried);
        };
        return clearance > 0.0F ? suspended() : bonded();
    });
}

[[gnu::always_inline]] inline auto material_texture::operator()(const Surface_state held) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        auto surface = dielectric_surface(color.rgb, roughness);
        surface.conductor = float4(color.rgb, metalness);
        surface.emission = emission;
        surface.ior = ior;
        surface.film_weight = float(film > 0.0F);
        surface.film_thickness = film;
        surface.film_ior = film_ior;
        surface.specular = specular;
        surface.transmission = float4(depth > 0.0F ? float3(clear) : color.rgb, transmission);
        surface.transmission_depth = depth;
        surface.thin_wall = float(transmission > 0.0F && depth <= 0.0F);
        surface.coat.a = coat;
        surface.coat_roughness = coat_roughness;
        surface.fuzz = fuzz;
        surface.fuzz_roughness = fuzz_roughness;
        const float3 facing(normal);
        const auto leaning = [&]() -> Dual<2> {
            constexpr float stored_rounding = 0x1p-7F;
            const float outward = metal::max(facing.z, FLT_EPSILON);
            const float scattered = metal::max(1.0F - metal::length_squared(facing) - stored_rounding, 0.0F) / (outward * outward);
            const float step = 0.5F * (metal::length_squared(held.site.dx) + metal::length_squared(held.site.dy));
            return {height, held.site.differential(float3(-facing.xy / outward, 0.0F)), metal::float2x2(0.0F), 0.0F, scattered * step};
        };
        return held.with<&Surface_state::local_visibility>(held.local_visibility * metal::mix(1.0F, occlusion, color.a))
            .replaced(surface, color.a, held.constituent, held.pores)
            .raised((supplies_slope() ? leaning() : Dual<2>(height)) * color.a);
    });
}

[[gnu::always_inline]] inline auto material_displacement::operator()(const Surface_state held) const -> Surface_state {
    return held.raised(height).with<&Surface_state::bed>(held.ice.value != 0.0F ? held.bed + height : held.bed);
}

#endif
