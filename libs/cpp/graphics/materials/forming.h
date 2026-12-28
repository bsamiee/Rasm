#pragma once

#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "baking/region.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "loss.h"
#include "sampling/pages.h"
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
    constant material_following& following;
    uint texel;

    auto sampled(const uint entry) const -> Field_sample {
        const material_followed followed = following.followed.first[entry];
        return followed.samples[followed.each * texel];
    }

    auto level(const uint entry) const -> Dual<2> { return sampled(entry).lane(following.followed.first[entry].lane); }

    static auto change(const Dual<2> level) -> float { return metal::sqrt(metal::length_squared(level.slope) + level.slope_variance()); }

    static auto step(const Dual<2> level) -> float {
        constexpr float least_change = 0x1p-10F;
        return metal::max(change(level), least_change * metal::abs(level.value));
    }

    auto carried() const -> uint { return material_is_carried ? following.followed.count : 0U; }

    auto hidden_share() const -> float {
        return fold(Steps<field_controls_limit>(following.controls.count), 0.0F, [&](const uint index, const float held) {
            const field_control control = following.controls.first[index];
            const auto found = [&] { return control.hidden(sampled(control.field - 1U), [&](const uint knot) { return control.response.knots.first[knot]; }); };
            return control.offset == __builtin_offsetof(Stage, share) && control.rows == 0U ? found() : held;
        });
    }

    [[gnu::always_inline]] auto at(const uint moved, const float step) const -> Stage {
        Stage own = record;
        thread uchar* const bytes = reinterpret_cast<thread uchar*>(&own);
        each(Steps<field_controls_limit>(following.controls.count), [&](const uint index) {
            const field_control control = following.controls.first[index];
            const uint entry = control.field - 1U;
            const Field_sample sample = sampled(entry);
            const auto knots = [&](const uint knot) { return control.response.knots.first[knot]; };
            const bool moves = entry == moved && (control.scalar == parameter_scalar_float32 || control.scalar == parameter_scalar_float16);
            control.store(control(sample, knots, moves ? step : 0.0F), bytes);
        });
        return own;
    }
};

struct Surface_places {
    Surface_location site;
    Surface_location stock;
    Surface_location within;

    MEANING("Where a surface is read: at its texel, or in the middle of the piece there or of the whole, by steps as wide as either. The whole of an object is read at its origin")
    [[gnu::always_inline]] static auto
    of(const thread Surface_state& held, const field_reach reach, const constant material_region& region) -> Surface_places {
        const Surface_location within = held.unit.within;
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const auto piece = [&]() __attribute__((always_inline)) -> Surface_places {
            const metal::float2x3 rates = reciprocal_steps(within);
            const float2 back = within.point * rates;
            const float2 along = 2.0F * half_extent.x * float2(rates[0].x, rates[1].x);
            const float2 up = 2.0F * half_extent.y * float2(rates[0].y, rates[1].y);
            const float2 down = metal::determinant(metal::float2x2(along, up)) < 0.0F ? -up : up;
            const auto over = [&](const Surface_location at) __attribute__((always_inline)) {
                const metal::float2x3 steps(at.dx, at.dy);
                return with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(at, at.point - steps * back, steps * along, steps * down);
            };
            return {over(held.site), over(held.stock), over(within)};
        };
        const auto surface = [&]() __attribute__((always_inline)) -> Surface_places {
            const bool solid = region.solid != 0U || held.surroundings.rightward * held.site.outward < 0.0F;
            const float2 size = solid ? float2(0.0F) : size_of(region);
            const Surface_location whole = tiled(placed(planar(float3(0.5F * size, 0.0F), size), region), region);
            return {whole, whole, whole * float3(1.0F, -1.0F, 1.0F)};
        };
        switch (reach) {
        case field_reach_piece:
            return present(half_extent) ? piece() : surface();
        case field_reach_surface:
            return surface();
        case field_reach_texel:
        case field_reach_element:
        case field_reach_strand:
            return {held.site, held.stock, within};
        }
    }
};

template <typename Pages>
struct Material_host {
    const thread Surface_state& held;
    const device material_held_surface* surfaces;
    constant material_region& region;
    Field_textures textures;
    Bake_pixel texel;
    Pages pages;
    constant material_supply_row* supplies;
    field_reach reach MEANING("field_reach_piece or field_reach_surface where a field is read once for either");

    auto once() const -> bool { return reach == field_reach_piece || reach == field_reach_surface; }

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    [[gnu::always_inline]] auto places() const -> Surface_places { return Surface_places::of(held, reach, region); }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        switch (basis) {
        case field_basis_site:
            return at;
        case field_basis_stock:
            return Field_site(places().stock, at.time, at.shutter);
        case field_basis_piece:
            return Field_site(places().within, at.time, at.shutter);
        case field_basis_frame:
        case field_basis_side:
            return textures.placed(Field_site(within(at.location(), region), at.time, at.shutter), basis);
        }
    }

    [[gnu::always_inline]] auto surface(const uint number) const -> Surface_state {
        const Surface_state own = number != 0U ? surfaces[number - 1U].texels[texel.index] : held;
        const auto whole = [&]() __attribute__((always_inline)) {
            const Surface_places there = Surface_places::of(own, reach, region);
            return own.with<&Surface_state::site, &Surface_state::stock, &Surface_state::unit>(there.site, there.stock, with<&Surface_unit::within>(own.unit, there.within));
        };
        return once() ? whole() : own;
    }

    MEANING("A property its relief was measured for within a radius, with what is known of the object there. The sky holds the share open in its fourth lane. Once for a piece it is the mean over it")
    [[gnu::always_inline]] auto
    measured(const shading_texture_table map, const shading_texture_table pieces, const uint property, const float radius) const -> Field_sample {
        const bool opens = property == uint(material_property_sky);
        const bool counted = once() && !metal::is_null_texture(pieces);
        const Supplied whole = counted ? Piece_means{pieces}.of(reach == field_reach_piece && present(float3(held.unit.half_extent).xy) ? held.element : 0U) : Supplied{{}, 0.0F};
        const auto read = [&]() __attribute__((always_inline)) {
            const Surface_location site = places().site;
            const Surface_location there = within(site, region);
            const bool middle = once() && region.solid == 0U;
            const Raster_place seat = middle ? Raster_place::of(there, region) : raster_place(texel.pixel, site, region);
            const auto beside = [&] {
                const auto found = image_duals(map, region.windowed != 0U ? region.measured : region.domain, seat.at + float2(region.windowed != 0U ? window_origin(region) : int2(0)));
                return collected<4>([&](const uint lane) { return seat.seen(found[lane]); });
            };
            const auto over = [&] {
                const auto found = middle ? spanning_duals(map, seat, region) : beside();
                return collected<4>([&](const uint lane) { return found[lane] * (opens && lane == 1U ? -1.0F : 1.0F); });
            };
            const auto paged = [&] {
                const uint side = once() ? 4U : 1U;
                return mean_over(side, [&](const float2 apart) { return pages().seen(map, there.shifted(there.dx * apart.x + there.dy * apart.y).widened(1.0F / float(side))); });
            };
            const auto relief = metal::is_null_texture(map) ? held_lanes(flat_relief(property)) : material_has_points() ? paged() : over();
            return Supplies{supplies, seat, region}.measured(property, radius, relief);
        };
        const auto lanes = whole.share.value > 0.0F ? whole.lanes : read();
        return {lanes[0], lanes[1], lanes[2], lanes[3]};
    }
};

template <typename Pages>
Material_host(const thread Surface_state&, const device material_held_surface*, constant material_region&, Field_textures, Bake_pixel, Pages, constant material_supply_row*, field_reach)
    -> Material_host<Pages>;

struct Carried_relief {
    Dual<2> height;
    Dual<2> coat;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pages>
[[gnu::always_inline]] static inline auto sited_once(const thread Material_host<Pages>& host, const Field_site at, const field_reach reach) -> Sited_host<Material_host<Pages>> {
    const auto own = with<&Material_host<Pages>::reach>(host, field_reach(metal::max(uint(host.reach), uint(reach))));
    return {own, Field_site(own.places().site, at.time, at.shutter)};
}

template <auto... Part, typename Stage>
[[gnu::always_inline]] static inline auto stated(Stage own) -> Stage {
    [[maybe_unused]] uint left = is_function_constant_defined(material_absent) ? material_absent : 0U;
    ((void((left & 1U) != 0U ? void(own.*Part = {}) : void()), left >>= 1U), ...);
    return own;
}

template <typename Own>
[[gnu::always_inline]] static inline auto leaning(const Own own, const int) -> decltype(own().leans()) {
    return own().leans();
}

template <typename Own>
[[gnu::always_inline]] static inline auto leaning(const Own, const long) -> bool {
    return false;
}

MEANING("Whether a stage states itself what lies on the ground after it") template <typename Own>
[[gnu::always_inline]] static inline auto counting(const Own own, const int) -> decltype(own().counts()) {
    return own().counts();
}

template <typename Own>
[[gnu::always_inline]] static inline auto counting(const Own, const long) -> bool {
    return false;
}

template <typename Stage, typename Form>
[[gnu::always_inline]] static inline auto formed_following(const Stage_controls<Stage> controls, device Surface_state& after, const Form form) -> void {
    const bool leans = leaning([&] { return controls.at(~0U, 0.0F); }, 0);
    const uint moves = leans ? 0U : controls.carried();
    const Carried_relief carried = fold(Steps<field_controls_limit + 1U>(moves + 1U), Carried_relief{}, [&](const uint round, const Carried_relief held) __attribute__((always_inline)) {
        const uint entry = round - 1U;
        const Dual<2> level = round > 0U ? controls.level(entry) : Dual<2>();
        const float step = controls.step(level);
        const auto moved = [&]() __attribute__((always_inline)) -> Carried_relief {
            const Surface_state found = form(controls.at(entry, step));
            const auto settled = [&]() -> Carried_relief {
                const Dual<2> height = after.height;
                const Dual<2> coat = after.coat;
                const bool same = found.element == after.element && found.constituent == after.constituent;
                const float2 rate = float(same) * float2(found.height.value - height.value, found.coat.value - coat.value) / step;
                return {held.height + level.mapped(0.0F, rate.x), held.coat + level.mapped(0.0F, rate.y)};
            };
            const auto kept = [&]() -> Carried_relief {
                after = found;
                return held;
            };
            return round > 0U ? settled() : kept();
        };
        return round == 0U || controls.change(level) > 0.0F ? moved() : held;
    });
    const auto carry = [&] {
        const Dual<2> height = after.height;
        const Dual<2> coat = after.coat;
        after.height = height + carried.height;
        after.coat = coat + carried.coat;
    };
    moves > 0U ? carry() : void();
}

template <auto... Part, typename Stage>
[[gnu::always_inline]] static inline auto depth_following(const Stage_controls<Stage> controls, const Surface_state held, const Dual<2> depth) -> Dual<2> {
    return fold(Steps<field_controls_limit>(controls.carried()), depth, [&](const uint entry, const Dual<2> sum) __attribute__((always_inline)) {
        const Dual<2> level = controls.level(entry);
        const float step = controls.step(level);
        const auto moved = [&]() __attribute__((always_inline)) { return sum + level.mapped(0.0F, (stated<Part...>(controls.at(entry, step)).lost(held).depth.value - depth.value) / step); };
        return controls.change(level) > 0.0F ? moved() : sum;
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <bool Loses, typename Stage, auto... Part>
[[kernel]] void material_formed(const device Stage& record [[buffer(0)]],
    constant material_following& following [[buffer(1), function_constant(material_is_varied)]],
    constant material_region& region [[buffer(2)]],
    device Surface_state* state [[buffer(4)]],
    const device Surface_state* second [[buffer(5)]],
    constant material_history& history [[buffer(material_history_slot), function_constant(material_has_losses)]]) {
    const uint index = Bake_pixel{region}.index;
    const auto past = [&] { return Stage_history{history, index}; };
    const auto run = [&]() __attribute__((always_inline)) {
        const Surface_location stock = state[index].stock;
        const Dual<2> ground = state[index].coat;
        const Dual<2> bed = state[index].bed;
        const Surface_state held = material_has_losses ? past().given(state[index]) : state[index];
        const auto form = [&](const Stage& own) __attribute__((always_inline)) {
            const Stage whole = stated<Part...>(own);
            if constexpr (Loses) {
                return finished(whole, held, past());
            } else if constexpr (Stage::surfaces == 2U) {
                const float hidden = material_is_varied ? Stage_controls<Stage>{record, following, index}.hidden_share() : 0.0F;
                const bool spans = material_has_losses ? history.second_level != nullptr : false;
                const auto evened = [&]() __attribute__((always_inline)) { return broadened(whole, held, second[index], history.level[index], history.second_level[index], 0); };
                return whole(held, spans ? evened() : second[index], with<&Dual<2>::variance>(Dual<2>(whole.share), hidden));
            } else {
                return whole(held);
            }
        };
        material_is_varied ? formed_following(Stage_controls<Stage>{record, following, index}, state[index], form) : void(state[index] = form(record));
        const auto followed = [&]() -> Stage { return material_is_varied ? Stage_controls<Stage>{record, following, index}.at(~0U, 0.0F) : Stage(record); };
        Loses || counting(followed, 0) ? void() : bury(ground, bed, held.surroundings.loose, state[index]);
        material_has_losses ? past().settle(stock, ground, held.stock, state[index]) : void();
    };
    const bool skips = material_has_losses ? past().skipped() : false;
    skips ? void() : run();
}

template <typename Stage, auto... Part>
[[kernel]] void material_lost(const device Stage& record [[buffer(0)]],
    constant material_following& following [[buffer(1), function_constant(material_is_varied)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device material_stored_loss* losses [[buffer(4)]],
    device Surface_location* places [[buffer(5)]]) {
    const uint index = Bake_pixel{region}.index;
    const Surface_state held = before[index];
    const auto controls = [&] { return Stage_controls<Stage>{record, following, index}; };
    const Surface_loss loss = material_is_varied ? stated<Part...>(controls().at(~0U, 0.0F)).lost(held) : stated<Part...>(Stage(record)).lost(held);
    losses[index] = material_stored_loss::of(material_is_varied ? depth_following<Part...>(controls(), held, loss.depth) : loss.depth, loss.struck);
    Stage::moves ? void(places[index] = loss.site) : void();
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
    const auto past = [&] { return Stage_history{history, texel.index}; };
    const auto run = [&]() __attribute__((always_inline)) {
        const Surface_state held = material_has_losses ? past().given(before[texel.index]) : before[texel.index];
        const Material_host host{held, surfaces, region, Field_textures::behind(chain, size_of(region)), texel, pages, supplies, reach};
        fields_taken(chain, Field_types<Type...>{}, Field_site(host.places().site), host, [&](const uint index, const Field_sample found) {
            const uint samples = reach == field_reach_surface ? 1U : region.stride * region.stride;
            after[index * samples + texel.index] = host.once() ? Field_sample(found.value) : found;
        });
    };
    const bool skips = material_has_losses ? past().skipped() : false;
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
#define MATERIAL_STAGE(...) INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ), kernel, material_formed, false, __VA_ARGS__)

#if __has_include(<metal_kernels>)
template <typename Stage>
[[kernel]] void material_loss_kind(device material_loss& kind [[buffer(0)]]) {
    kind = Stage::moves ? material_loss_broken : material_loss_worn;
}

#define MATERIAL_LOSS_KIND(stage, ...) \
    ; \
    INSTANTIATE(#stage "_loss", kernel, material_loss_kind, stage)
#else
#define MATERIAL_LOSS_KIND(...)
#endif

#define MATERIAL_LOSS(...) \
    INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ), kernel, material_formed, true, __VA_ARGS__); \
    INSTANTIATE(MATERIAL_STAGE_NAME(__VA_ARGS__, ) "_lost", kernel, material_lost, __VA_ARGS__) \
    MATERIAL_LOSS_KIND(__VA_ARGS__, )

#else

#define MATERIAL_STAGE(stage, ...) typedef stage material_formed_##stage __VA_OPT__(ANNOTATED("parts", #__VA_ARGS__))

#define MATERIAL_LOSS(stage, ...) typedef stage material_lost_##stage __VA_OPT__(ANNOTATED("parts", #__VA_ARGS__))

#define MATERIAL_SPACINGS(record)

#define MATERIAL_SPAN(record)

#endif
