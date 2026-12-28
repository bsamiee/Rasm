#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_history_slot = 8, material_readings_limit = 4096 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Material_loss : uint32_t {
    material_loss_none,
    material_loss_worn MEANING("Takes matter off where it stands"),
    material_loss_broken MEANING("Takes matter off and moves what is left")
} Material_loss;

typedef struct Material_history {
#ifdef __METAL_VERSION__
    device Differential* top;
    const device Differential* worn;
    const device Differential* taken;
    const device Surface_state* found;
    const device uchar* reached;
#else
    uint64_t top MEANING("GPU address of the height this stage left in the first forming, 0 where nobody asks");
    uint64_t worn MEANING("Of the depth later events take below it, 0 in the first forming");
    uint64_t taken MEANING("Of the depth this event takes, 0 for any other stage");
    uint64_t found MEANING("Of the surface a break was found on");
    uint64_t reached MEANING("Of 1 for each texel an event took something from");
#endif
} Material_history;

typedef struct Material_reading {
    uint32_t reader MEANING("Reading of the surface made from this one, counted from 1, 0 for the surface the program ends on");
    uint32_t top MEANING("Entry of the height this surface left");
    uint32_t loss MEANING("Entry of the depth its reader takes, counted from 1, 0 where the reader takes none");
    uint32_t second MEANING("1 where its reader lays it on another surface");
} Material_reading;

static_assert(sizeof(Material_history) == 40U && alignof(Material_history) == 8U);
static_assert(sizeof(Material_reading) == 16U && alignof(Material_reading) == 4U);

#ifdef __METAL_VERSION__

static_assert(sizeof(Differential) == 12U);

constant bool material_has_losses [[function_constant(3)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEPTHS]

static inline auto depth_below(const Dual<2> worn, const Dual<2> rise) -> Dual<2> { return max(min(worn - rise, worn), 0.0F); }

static inline auto depth_through(const Dual<2> worn, const Dual<2> laid, const Dual<2> taken) -> Dual<2> { return taken + depth_below(worn, laid); }

[[gnu::always_inline]] static inline auto depth_in(const Dual<2> loss) -> Dual<2> { return loss; }

[[gnu::always_inline]] static inline auto depth_in(const Surface_loss loss) -> Dual<2> { return loss.depth; }

// --- [SURFACES]

[[gnu::always_inline]] static inline auto lowered(const Surface_state held, const Dual<2> loss) -> Surface_state {
    const float depth = metal::max(held.recess_extent.x - loss.value, 0.0F);
    return held.raised(-loss).with<&Surface_state::pieces, &Surface_state::taken, &Surface_state::recess, &Surface_state::recess_extent>(
        held.pieces.lowered(loss.value), held.taken + loss.value, max(held.recess - loss, 0.0F), depth > 0.0F ? float2(depth, held.recess_extent.y) : float2(0.0F));
}

template <typename Event>
[[gnu::always_inline]] static inline auto finished(const Event event, const Surface_state found, const Dual<2> taken) -> Surface_state {
    return event(lowered(found, taken), taken);
}

template <typename Event>
[[gnu::always_inline]] static inline auto finished(const Event event, const Surface_state found, const Surface_loss loss) -> Surface_state {
    return event(lowered(found, loss.depth), found);
}

template <typename Event>
[[gnu::always_inline]] static inline auto worn_by(const Surface_state held, const Event event) -> Surface_state {
    return finished(event, held, event.lost(held));
}

// --- [PLACES]

static inline auto sunk(const Surface_location at, const Dual<2> depth) -> Surface_location {
    const float3 outward = at.normal();
    return with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(at, at.point - outward * depth.value, at.dx - outward * depth.slope.x, at.dy - outward * depth.slope.y);
}

static inline auto carried(const Surface_location at, const Surface_location from, const Surface_location into) -> Surface_location {
    const auto turned = [&] {
        const metal::float3x3 turn = surface_axes(into) * metal::transpose(surface_axes(from));
        return with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(into, into.point + turn * (at.point - from.point), turn * at.dx, turn * at.dy);
    };
    const bool kept = metal::all(from.point == into.point) && metal::all(from.dx == into.dx) && metal::all(from.dy == into.dy);
    return kept ? at : turned();
}

static inline auto keep_place(const Dual<2>, device Surface_location* const, const uint) -> void {}

static inline auto keep_place(const Surface_loss loss, device Surface_location* const places, const uint texel) -> void { places[texel] = loss.site; }

// --- [HISTORY]

struct Stage_history {
    constant Material_history& entry;
    uint texel;

    auto skipped() const -> bool { return entry.worn != nullptr && entry.reached[texel] == 0U; }

    auto depth(const device Differential* const held) const -> Dual<2> { return held != nullptr ? held[texel].field() : Dual<2>(); }

    auto taken() const -> Dual<2> { return depth(entry.taken); }

    [[gnu::always_inline]] auto found() const -> Surface_state { return entry.found[texel]; }

    [[gnu::always_inline]] auto given(const device Surface_state& before) const -> Surface_state {
        const Surface_state held = before;
        const Dual<2> worn = depth(entry.worn);
        const Surface_state opened = entry.taken != nullptr ? lowered(held, taken()) : held;
        return opened.with<&Surface_state::surroundings, &Surface_state::stock>(with<&Surface_surroundings::worn>(held.surroundings, worn), worn.value > 0.0F ? sunk(held.stock, worn) : held.stock);
    }

    [[gnu::always_inline]] auto settle(const Surface_location stock, const Surface_location given, device Surface_state& after) const -> void {
        const Dual<2> coat = after.coat;
        const auto settled = [&] {
            const Dual<2> height = after.height;
            const Dual<2> level = depth(entry.top);
            const Dual<2> rise(level.value - coat.value, level.slope - coat.slope);
            after.height = height + rise;
            after.coat = coat + rise;
            after.stock = carried(stock, given, after.stock);
        };
        entry.worn != nullptr ? settled() : entry.top != nullptr ? void(entry.top[texel] = Differential(coat)) : void();
    }
};

template <typename Event, typename Past>
[[gnu::always_inline]] static inline auto finished_after(const Event& event, const Surface_state held, const Past past, const thread Dual<2>* const) -> Surface_state {
    return event(held, past().taken());
}

template <typename Event, typename Past>
[[gnu::always_inline]] static inline auto finished_after(const Event& event, const Surface_state held, const Past past, const thread Surface_loss* const) -> Surface_state {
    return event(held, past().found());
}

template <bool Loses, typename Stage, typename Past, typename... Second>
[[gnu::always_inline]] static inline auto formed_after(const Stage& stage, const Surface_state held, const Past past, const Second... second) -> Surface_state {
    if constexpr (Loses) {
        return finished_after(stage, held, past, static_cast<const thread decltype(stage.lost(held))*>(nullptr));
    } else {
        return stage(held, second...);
    }
}

#endif
