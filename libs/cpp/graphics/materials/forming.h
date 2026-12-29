#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/baking/region.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "loss.h"
#include "stage.h"
#include "texel.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_followed {
#ifdef __METAL_VERSION__
    const device Field_sample* samples;
#else
    uint64_t samples MEANING("GPU address of one Field_sample for each texel of the tile");
#endif
    field_lane lane;
    uint32_t each MEANING("Samples from one texel to the next, 0 where one serves the whole surface");
} material_followed;

ROWS(field_control);
ROWS(material_followed);

typedef struct material_following {
    field_control_rows controls MEANING("Controls of the stage, each naming the entry of followed it answers, counted from 1");
    material_followed_rows followed MEANING("One entry for each field, lane and reach the controls answer");
} material_following;

typedef struct material_held_surface {
#ifdef __METAL_VERSION__
    const device Surface_state* texels;
#else
    uint64_t texels MEANING("GPU address of one Surface_state for each texel of the tile, 0 where no field reads it");
#endif
} material_held_surface;

static_assert(sizeof(material_followed) == 16U && sizeof(material_following) == 32U && sizeof(material_held_surface) == 8U);

#ifdef __METAL_VERSION__

constant bool material_is_varied [[function_constant(0)]];
constant bool material_is_carried [[function_constant(1)]];
constant uint material_absent [[function_constant(2)]];

template <typename Stage>
struct Stage_controls {
    const device Stage& record;
    constant material_following* following MEANING("Null where no control follows a field, as its buffer is not bound then");
    uint texel;

    auto controls() const -> Steps<field_controls_limit> { return Steps<field_controls_limit>(material_is_varied ? following->controls.count : 0U); }

    auto carried() const -> uint { return material_is_varied && material_is_carried ? following->followed.count : 0U; }

    auto sampled(const uint entry) const -> Field_sample {
        const material_followed followed = following->followed.first[entry];
        return followed.samples[followed.each * texel];
    }

    auto level(const uint entry) const -> Dual<2> { return sampled(entry).lane(following->followed.first[entry].lane); }

    static auto change(const Dual<2> level) -> float { return metal::sqrt(metal::length_squared(level.slope) + level.slope_variance()); }

    static auto step(const Dual<2> level) -> float {
        constexpr float least_change = 0x1p-10F;
        return metal::max(change(level), least_change * metal::abs(level.value));
    }

    [[gnu::noinline]] auto hidden_share() const -> float {
        return fold(controls(), 0.0F, [&](const uint index, const float held) {
            const field_control control = following->controls.first[index];
            const auto found = [&] { return control.hidden(sampled(control.field - 1U), [&](const uint knot) { return control.response.knots.first[knot]; }); };
            return control.offset == __builtin_offsetof(Stage, share) && control.rows == 0U ? found() : held;
        });
    }

    MEANING("Writes what its fields say here into a copy of the record, the controls of one of them moved on by a step of it") auto apply(thread Stage& own, const uint moved, const float step) const
        -> void {
        thread uchar* const bytes = reinterpret_cast<thread uchar*>(&own);
        each(controls(), [&](const uint index) {
            const field_control control = following->controls.first[index];
            const uint entry = control.field - 1U;
            const Field_sample sample = sampled(entry);
            const auto knots = [&](const uint knot) { return control.response.knots.first[knot]; };
            const bool moves = entry == moved && (control.scalar == parameter_scalar_float32 || control.scalar == parameter_scalar_float16);
            control.store(control(sample, knots, moves ? step : 0.0F), bytes);
        });
    }
};

MEANING("Where a surface is read: at its texel, or in the middle of the piece there or of the whole, by steps as wide as either. The whole of an object is read at its origin") struct
    Sampled_location {
    const Surface_state& held;
    constant material_region& region;
    field_reach reach;

    auto once() const -> bool { return reach == field_reach_piece || reach == field_reach_surface; }

    auto site() const -> Surface_location { return over(held.site); }

    auto stock() const -> Surface_location { return over(held.stock); }

    auto within() const -> Surface_location { return once() && !pieced() ? whole() * float3(1.0F, -1.0F, 1.0F) : over(held.unit.within); }

private:
    auto pieced() const -> bool { return reach == field_reach_piece && present(float3(held.unit.half_extent).xy); }

    auto over(const Surface_location& at) const -> Surface_location { return pieced() ? middle(at) : once() ? whole() : at; }

    auto middle(const Surface_location& at) const -> Surface_location {
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const metal::float2x3 rates = reciprocal_steps(held.unit.within);
        const float2 back = held.unit.within.point * rates;
        const float2 along = 2.0F * half_extent.x * float2(rates[0].x, rates[1].x);
        const float2 up = 2.0F * half_extent.y * float2(rates[0].y, rates[1].y);
        const float2 down = metal::determinant(metal::float2x2(along, up)) < 0.0F ? -up : up;
        const metal::float2x3 steps(at.dx, at.dy);
        return with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(at, at.point - steps * back, steps * along, steps * down);
    }

    auto whole() const -> Surface_location {
        const bool solid = region.solid != 0U || held.surroundings.rightward * held.site.outward < 0.0F;
        const float2 size = solid ? float2(0.0F) : size_of(region);
        return tiled(placed(planar(float3(0.5F * size, 0.0F), size), region), region);
    }
};

template <typename Pages>
struct Material_host {
    const Surface_state& held;
    const device material_held_surface* surfaces;
    constant material_region& region;
    Field_textures textures;
    Bake_pixel texel;
    Pages pages;
    constant material_supply_row* supplies;
    field_reach reach MEANING("field_reach_piece or field_reach_surface where a field is read once for either");

    auto location() const -> Sampled_location { return {held, region, reach}; }

    auto once() const -> bool { return location().once(); }

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    [[gnu::always_inline]] auto placed(const Field_site& at, const field_basis basis) const -> Field_site {
        switch (basis) {
        case field_basis_site:
            return at;
        case field_basis_stock:
            return Field_site(location().stock(), at.time, at.shutter);
        case field_basis_piece:
            return Field_site(location().within(), at.time, at.shutter);
        case field_basis_frame:
        case field_basis_side:
            return textures.placed(Field_site(within(at.location(), region), at.time, at.shutter), basis);
        }
    }

    [[gnu::always_inline]] auto surface(const uint number) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            Surface_state own = number != 0U ? surfaces[number - 1U].texels[texel.index] : held;
            once() ? center(own) : void();
            return own;
        });
    }

    MEANING("A property its relief was measured for within a radius, with what is known of the object there. The sky holds the share open in its fourth lane. Once for a piece it is the mean over "
            "it") auto
    measured(const shading_texture_table map, const shading_texture_table pieces, const uint property, const float radius) const -> Field_sample {
        const bool opens = property == uint(material_property_sky);
        const bool counted = once() && !metal::is_null_texture(pieces);
        const Supplied whole = counted ? Piece_means{pieces}.of(reach == field_reach_piece && present(float3(held.unit.half_extent).xy) ? held.element : 0U) : Supplied{{}, 0.0F};
        const auto read = [&]() __attribute__((always_inline)) {
            const Surface_location site = location().site();
            const Surface_location there = within(site, region);
            const bool middle = once() && region.solid == 0U;
            const Raster_place seat = middle ? Raster_place::of(there, region) : raster_place(texel.pixel, site, region);
            const auto beside = [&]() __attribute__((always_inline)) {
                const auto found = image_duals(map, region.windowed != 0U ? region.measured : region.domain, seat.at + float2(region.windowed != 0U ? window_origin(region) : int2(0)));
                return collected<4>([&](const uint lane) { return seat.seen(found[lane]); });
            };
            const auto over = [&]() __attribute__((always_inline)) {
                const auto found = middle ? spanning_duals(map, seat, region) : beside();
                return collected<4>([&](const uint lane) { return found[lane] * (opens && lane == 1U ? -1.0F : 1.0F); });
            };
            const auto paged = [&]() __attribute__((always_inline)) {
                const uint side = once() ? 4U : 1U;
                return mean_over(
                    side, [&](const float2 apart) __attribute__((always_inline)) { return pages().seen(map, there.shifted(there.dx * apart.x + there.dy * apart.y).widened(1.0F / float(side))); });
            };
            const auto relief = metal::is_null_texture(map) ? held_lanes(flat_relief(property)) : material_has_points() ? paged() : over();
            return Supplies{supplies, seat, region}.measured(property, radius, relief);
        };
        const auto lanes = whole.share.value > 0.0F ? whole.lanes : read();
        return {lanes[0], lanes[1], lanes[2], lanes[3]};
    }

private:
    MEANING("Moves a surface to the middle it is read at") auto center(thread Surface_state& own) const -> void {
        const Sampled_location there{own, region, reach};
        const Surface_location site = there.site();
        const Surface_location stock = there.stock();
        own.unit.within = there.within();
        own.site = site;
        own.stock = stock;
    }
};

template <typename Pages>
Material_host(const Surface_state&, const device material_held_surface*, constant material_region&, Field_textures, Bake_pixel, Pages, constant material_supply_row*, field_reach)
    -> Material_host<Pages>;

struct Followed_relief {
    Dual<2> height MEANING("What the fields that change here add to the height of the body");
    Dual<2> coat;
    bool supplies_slope MEANING("Whether the stage states its slope itself, so that no field adds to it") = false;
    bool sets_overburden MEANING("Whether it states itself what lies on the ground after it") = false;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pages>
[[gnu::always_inline]] static inline auto sited_once(const thread Material_host<Pages>& host, const Field_site at, const field_reach reach) -> Sited_host<Material_host<Pages>> {
    const auto own = with<&Material_host<Pages>::reach>(host, field_reach(metal::max(uint(host.reach), uint(reach))));
    return {own, Field_site(own.location().site(), at.time, at.shutter)};
}

// --- [STAGES]

template <typename Stage>
static inline auto supplies_slope(const Stage& own, const int) -> decltype(own.supplies_slope()) {
    return own.supplies_slope();
}

template <typename Stage>
static inline auto supplies_slope(const Stage&, const long) -> bool {
    return false;
}

template <typename Stage>
static inline auto sets_overburden(const Stage& own, const int) -> decltype(own.sets_overburden()) {
    return own.sets_overburden();
}

template <typename Stage>
static inline auto sets_overburden(const Stage&, const long) -> bool {
    return false;
}

template <auto Part, typename Stage>
static inline auto clear_absent_part(thread Stage& own) -> decltype(void(own.*Part = {})) {
    own.*Part = {};
}

template <auto Part, typename Stage>
static inline auto past_absent_part(thread Stage& own, const uint left) -> uint {
    (left & 1U) != 0U ? clear_absent_part<Part>(own) : void();
    return left >> 1U;
}

MEANING("Clears the parts of a record that do nothing, beside the text that runs it, so that the compiler drops them there") template <auto... Part, typename Stage>
static inline auto clear_absent_parts([[maybe_unused]] thread Stage& own) -> void {
    [[maybe_unused]] uint left = is_function_constant_defined(material_absent) ? material_absent : 0U;
    (void(left = past_absent_part<Part>(own, left)), ...);
}

MEANING("Runs a stage once by the record its fields state here, then once more for each field that changes here, with that field moved on by a step. Every round has a record of its own to "
        "change") template <typename Stage, typename State, typename Round, typename... Continue>
static inline auto fold_followed(const Stage_controls<Stage>& controls, const thread State& start, const Round& run, const Continue... continuing) -> State {
    return fold(
        Steps<field_controls_limit + 1U>(controls.carried() + 1U),
        start,
        [&](const uint round, const thread State& held) {
            const uint entry = round - 1U;
            const Dual<2> level = round > 0U ? controls.level(entry) : Dual<2>();
            const float step = controls.step(level);
            const auto moved = [&] {
                Stage own = controls.record;
                material_is_varied ? controls.apply(own, entry, step) : void();
                return run(own, round, level, step, held);
            };
            return round == 0U || controls.change(level) > 0.0F ? moved() : held;
        },
        continuing...);
}

MEANING("Forms a stage into its texel, and tells whether it states itself what lies on the ground after it") template <auto... Part, typename Stage, typename Form>
static inline auto formed_following(const Stage_controls<Stage> controls, device Surface_state& after, const Form form) -> bool {
    const auto formed = [&](thread Stage& own, const uint round, const Dual<2> level, const float step, const Followed_relief& held) -> Followed_relief {
        clear_absent_parts<Part...>(own);
        const Surface_state found = by_reference<separate_formation<Stage>>([&]() __attribute__((always_inline)) { return form(own); });
        const auto settled = [&]() -> Followed_relief {
            const Dual<2> height = after.height;
            const Dual<2> coat = after.coat;
            const bool same = found.element == after.element && found.constituent == after.constituent;
            const float2 rate = float(same) * float2(found.height.value - height.value, found.coat.value - coat.value) / step;
            return {held.height + level.mapped(0.0F, rate.x), held.coat + level.mapped(0.0F, rate.y), held.supplies_slope, held.sets_overburden};
        };
        const auto kept = [&]() -> Followed_relief {
            after = found;
            return {Dual<2>(), Dual<2>(), supplies_slope(own, 0), sets_overburden(own, 0)};
        };
        return round > 0U ? settled() : kept();
    };
    const Followed_relief carried = fold_followed(controls, Followed_relief{}, formed, [](const Followed_relief held) { return !held.supplies_slope; });
    const auto carry = [&] {
        const Dual<2> height = after.height;
        const Dual<2> coat = after.coat;
        after.height = height + carried.height;
        after.coat = coat + carried.coat;
    };
    controls.carried() > 0U && !carried.supplies_slope ? carry() : void();
    return carried.sets_overburden;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <material_loss Loss, typename Stage, auto... Part>
[[kernel]] void material_formed(const device Stage& record [[buffer(0)]],
    constant material_following& following [[buffer(1), function_constant(material_is_varied)]],
    constant material_region& region [[buffer(2)]],
    device Surface_state* state [[buffer(4)]],
    const device Surface_state* second [[buffer(5)]],
    constant material_history& history [[buffer(material_history_slot)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage_controls<Stage> controls{record, material_is_varied ? &following : nullptr, index};
    const bool remembers = Loss != material_loss_none || (material_has_losses && history.inactive == 0U);
    const auto past = [&] { return Stage_history{history, index}; };
    const auto run = [&] {
        const Surface_location stock = state[index].stock;
        const Dual<2> ground = state[index].coat;
        const Dual<2> bed = state[index].bed;
        const Surface_state held = remembers ? past().given(state[index]) : state[index];
        const auto form = [&](const Stage& own) __attribute__((always_inline)) {
            if constexpr (Loss == material_loss_broken) {
                return own(held, past().found(), past().taken());
            } else if constexpr (Loss == material_loss_worn) {
                return own(held, past().taken());
            } else if constexpr (Stage::surfaces == 2U) {
                const bool spans = remembers ? history.second_level != nullptr : false;
                const auto evened = [&]() __attribute__((always_inline)) { return broadened(own, held, second[index], history.level[index], history.second_level[index], 0); };
                return own(held, spans ? evened() : second[index], with<&Dual<2>::variance>(Dual<2>(own.share), controls.hidden_share()));
            } else {
                return own(held);
            }
        };
        const bool sets_overburden = formed_following<Part...>(controls, state[index], form);
        const auto identify = [&] {
            constexpr uint rows = sizeof(shading_surface_properties) / sizeof(float4);
            const auto& before = *reinterpret_cast<const thread metal::array<float4, rows>*>(&held.surface);
            const auto& after = *reinterpret_cast<const device metal::array<float4, rows>*>(&state[index].surface);
            const bool changed = fold(Steps<rows>(), held.constituent != state[index].constituent, [&](const uint row, const bool different) {
                return different || metal::any(metal::abs(before[row] - after[row]) > 0.0F);
            });
            state[index].formed_by = changed ? region.node : held.formed_by;
        };
        region.node != 0U && Stage::surfaces == 1U ? identify() : void();
        Loss != material_loss_none || sets_overburden ? void() : bury(ground, bed, held.surroundings.loose, state[index]);
        remembers ? past().settle(stock, ground, held.stock, state[index]) : void();
    };
    const bool skips = remembers ? past().skipped() : false;
    skips ? void() : run();
}

template <material_loss Loss, typename Stage, auto... Part>
[[kernel]] void material_lost(const device Stage& record [[buffer(0)]],
    constant material_following& following [[buffer(1), function_constant(material_is_varied)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device material_stored_loss* losses [[buffer(4)]],
    device Surface_location* places [[buffer(5)]]) {
    const uint index = Bake_pixel{region}.index;
    const Stage_controls<Stage> controls{record, material_is_varied ? &following : nullptr, index};
    const Surface_state held = before[index];
    losses[index] =
        fold_followed(controls, material_stored_loss{}, [&](thread Stage& own, const uint round, const Dual<2> level, const float step, const material_stored_loss taken) -> material_stored_loss {
            clear_absent_parts<Part...>(own);
            const Surface_loss loss = own.lost(held);
            const auto begun = [&] {
                Loss == material_loss_broken ? void(places[index] = loss.site) : void();
                return material_stored_loss::of(loss.depth, loss.coverage, loss.narrowed);
            };
            return round > 0U ? material_stored_loss::of(taken.field() + level.mapped(0.0F, (loss.depth.value - taken.depth.x) / step), taken.coverage, taken.narrowed) : begun();
        });
}

template <typename... Type>
[[kernel]] void material_fields(const device uchar* chain [[buffer(0)]],
    constant field_reach& reach [[buffer(1)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Field_sample* after [[buffer(4)]],
    const device material_held_surface* surfaces [[buffer(5)]],
    constant material_history& history [[buffer(material_history_slot), function_constant(material_has_losses)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]],
    constant material_pages& table [[buffer(material_pages_buffer), function_constant(material_points_stated)]],
    const device material_listed* listed [[buffer(material_listed_buffer), function_constant(material_points_stated)]],
    const device uint* slots [[buffer(material_slots_buffer), function_constant(material_points_stated)]],
    constant material_supply_row* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const Bake_pixel texel{region};
    const auto pages = [&] { return Prepared_pages{table, listed, slots, points[texel.index].entry}; };
    const bool remembers = material_has_losses && history.inactive == 0U;
    const auto past = [&] { return Stage_history{history, texel.index}; };
    const auto run = [&] {
        const Surface_state held = remembers ? past().given(before[texel.index]) : before[texel.index];
        const Material_host host{held, surfaces, region, Field_textures::behind(chain, size_of(region)), texel, pages, supplies, reach};
        fields_taken(chain, Field_types<Type...>{}, Field_site(host.location().site()), host, [&](const uint index, const Field_sample found) {
            const uint samples = reach == field_reach_surface ? 1U : region.stride * region.stride;
            after[index * samples + texel.index] = host.once() ? Field_sample(found.value) : found;
        });
    };
    const bool skips = remembers ? past().skipped() : false;
    skips ? void() : run();
}

template <typename Record>
[[kernel]] void material_stated_steps(const device Record& record [[buffer(0)]], device shading_pattern_steps* steps [[buffer(1)]]) {
    const Record own = record;
    const auto stated = own.spacings();
    static_assert(sizeof(stated) <= material_stated_steps_limit * sizeof(shading_pattern_steps));
    each(Steps<material_stated_steps_limit>(), [&](const uint index) { steps[index] = index < uint(stated.size()) ? stated[index] : shading_pattern_steps{}; });
}

#define MATERIAL_SPACINGS(record) INSTANTIATE(#record "_spacings", kernel, material_stated_steps, record)

template <typename Record>
[[kernel]] void material_stated_span(const device Record& record [[buffer(0)]], device float& span [[buffer(1)]]) {
    const Record own = record;
    span = own.spanned();
}

#define MATERIAL_SPAN(record) INSTANTIATE(#record "_span", kernel, material_stated_span, record)

#define MATERIAL_STAGE_NAME(stage, ...) #stage
#define MATERIAL_STAGE(...) INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ), kernel, material_formed, material_loss_none, __VA_ARGS__)

#define MATERIAL_EVENT(kind, suffix, ...) \
    INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ), kernel, material_formed, kind, __VA_ARGS__); \
    INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ) suffix, kernel, material_lost, kind, __VA_ARGS__)

#else

#define MATERIAL_STAGE(stage, ...) typedef stage material_formed_##stage __VA_OPT__(ANNOTATED("parts", #__VA_ARGS__))

#define MATERIAL_EVENT(kind, suffix, stage, ...) typedef stage material_lost_##stage __VA_OPT__(ANNOTATED("parts", #__VA_ARGS__))

#define MATERIAL_SPACINGS(record)

#define MATERIAL_SPAN(record)

#endif

#define MATERIAL_LOSS(...) MATERIAL_EVENT(material_loss_worn, "_lost", __VA_ARGS__)
#define MATERIAL_BREAK(...) MATERIAL_EVENT(material_loss_broken, "_moved", __VA_ARGS__)
