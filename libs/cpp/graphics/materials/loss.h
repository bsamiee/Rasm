#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_history_slot = 8, material_readings_limit = 4096, material_evenness = 50 };

enum { material_reading_second = 1U << 0U, material_reading_fresh = 1U << 1U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Material_loss : uint32_t {
    material_loss_none,
    material_loss_worn MEANING("Takes matter off where it stands"),
    material_loss_broken MEANING("Takes matter off and moves what is left")
} Material_loss;

typedef struct Stored_loss {
    packed_float3 depth MEANING("Meters taken, then their change a texel to the right and down");
    packed_float3 slopes MEANING("Covariance of the slope a texel hides, right, down and between the two");
    float variance;
#ifdef __METAL_VERSION__
    static auto of(const Dual<2> loss) -> Stored_loss {
        return {packed_float3(loss.value, loss.slope), packed_float3(loss.slope_covariance[0].x, loss.slope_covariance[1].y, loss.slope_covariance[0].y), loss.variance};
    }

    auto field() const -> Dual<2> { return {depth.x, float2(depth.y, depth.z), metal::float2x2(0.0F), variance, metal::float2x2(float2(slopes.x, slopes.z), float2(slopes.z, slopes.y))}; }
#endif
} Stored_loss;

typedef struct Material_history {
#ifdef __METAL_VERSION__
    device Differential* kept;
    const device Differential* top;
    const device Differential* base;
    const device Differential* worn;
    const device Stored_loss* taken;
    const device Surface_state* found;
    const device uchar* reached;
    device float* risen;
    const device Surface_state* level;
#else
    uint64_t kept MEANING("GPU address this step keeps the height it leaves at, 0 where nobody asks");
    uint64_t top MEANING("Of the height the stage left before, 0 in the first forming");
    uint64_t base MEANING("Of the height the surface before it left there, 0 for the start");
    uint64_t worn MEANING("Of the depth later events take below it, 0 in the first forming");
    uint64_t taken MEANING("Of the depth this event takes, 0 for any other stage");
    uint64_t found MEANING("Of the surface a break was found on");
    uint64_t reached MEANING("Of 1 for each texel an event took something from");
    uint64_t risen MEANING("Of how far its height at that depth strays from the one before, 0 where nobody asks");
    uint64_t level MEANING("Of the surface under it, formed at a footprint that evens it out, 0 where nothing flows over it");
#endif
    float sunk MEANING("Depth the first forming takes the stage at, where every texel is known to lose about that");
    float spanned MEANING("Meters of relief that surface evens out");
} Material_history;

typedef struct Material_reading {
    uint32_t reader MEANING("Reading of the surface made from this one, counted from 1, 0 for the surface the program ends on");
    uint32_t top MEANING("Entry of the height this surface left");
    uint32_t loss MEANING("Entry of the depth its reader takes, counted from 1, 0 where the reader takes none");
    uint32_t flags MEANING("material_reading_second where its reader lays it on another surface, material_reading_fresh where no forming shows the loss yet");
} Material_reading;

typedef struct Sampled_depth {
    float least MEANING("Least depth later events took below a surface");
    float risen MEANING("Most its height strayed when it was formed at that depth");
} Sampled_depth;

static_assert(sizeof(Sampled_depth) == 8U && sizeof(Stored_loss) == 28U && alignof(Stored_loss) == 4U);
static_assert(sizeof(Material_history) == 80U && alignof(Material_history) == 8U);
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
    const Dual<2> cut = -loss;
    const float bare = 1.0F - held.surface.coat.a;
    const auto body = with<&Dual<2>::variance, &Dual<2>::slope_covariance>(cut, cut.variance * bare, cut.slope_covariance * bare);
    return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pieces, &Surface_state::taken>(
        held.height + body, held.coat + cut, held.pieces.lowered(loss.value), held.taken.field() + loss);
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

static inline auto bury(const Dual<2> ground, const Dual<2> loose, device Surface_state& after) -> void {
    const Dual<2> face = after.coat;
    const bool covers = loose.value > 0.0F && after.surroundings.loose.value == loose.value;
    covers ? void(after.surroundings.loose = max(loose - max(face - ground, 0.0F), 0.0F)) : void();
}

// --- [PLACES]

static inline auto sunk(const Surface_location at, const Dual<2> depth) -> Surface_location { return at.moved(-at.normal(), depth); }

static inline auto carried(const Surface_location at, const Surface_location from, const Surface_location into) -> Surface_location {
    const auto turned = [&] {
        const metal::float3x3 turn = surface_axes(into) * metal::transpose(surface_axes(from));
        return (turn * at.shifted(-from.point)).shifted(into.point);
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

    auto taken() const -> Dual<2> { return entry.taken != nullptr ? entry.taken[texel].field() : Dual<2>(); }

    [[gnu::always_inline]] auto found() const -> Surface_state { return entry.found[texel]; }

    auto evened(const Surface_location site) const -> Differential {
        const Surface_location wide = entry.level[texel].site;
        const Dual<2> coat = entry.level[texel].coat;
        return coat.without_unresolved_variance().pulled_back(metal::float2x2(safe_div(site.footprint(), wide.footprint(), 1.0F)));
    }

    [[gnu::always_inline]] auto given(const device Surface_state& before) const -> Surface_state {
        const Surface_state held = before;
        const Dual<2> worn = entry.worn != nullptr ? depth(entry.worn) : Dual<2>(entry.sunk);
        const Surface_state opened = entry.taken != nullptr ? lowered(held, taken()) : held;
        const auto around = with<&Surface_surroundings::worn, &Surface_surroundings::level, &Surface_surroundings::spanned>(
            held.surroundings, worn, entry.level != nullptr ? evened(held.site) : Differential(), entry.level != nullptr ? entry.spanned : 0.0F);
        return opened.with<&Surface_state::surroundings, &Surface_state::stock>(around, worn.value > 0.0F ? sunk(held.stock, worn) : held.stock);
    }

    [[gnu::always_inline]] auto settle(const Surface_location stock, const Dual<2> ground, const Surface_location given, device Surface_state& after) const -> void {
        const Dual<2> coat = after.coat;
        const auto leveled = [&] {
            const Dual<2> height = after.height;
            const Dual<2> level = depth(entry.top) + (entry.base != nullptr ? ground.without_unresolved_variance() - depth(entry.base) : Dual<2>());
            const Dual<2> rise(level.value - coat.value, level.slope - coat.slope);
            after.height = height + rise;
            after.coat = coat + rise;
            entry.risen != nullptr ? void(entry.risen[texel] = metal::abs(rise.value)) : void();
        };
        const bool finished = entry.taken != nullptr && depth(entry.worn).value <= 0.0F;
        entry.worn != nullptr && !finished ? leveled() : void();
        entry.worn != nullptr || entry.sunk > 0.0F ? void(after.stock = carried(stock, given, after.stock)) : void();
        entry.kept != nullptr ? void(entry.kept[texel] = Differential(after.coat)) : void();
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
