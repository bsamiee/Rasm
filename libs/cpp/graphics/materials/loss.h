#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_history_slot = 8, material_readings_limit = 4096, material_evenness = 50, material_mark_depths = 2 };

enum { material_loss_reading_second = 1U << 0U, material_loss_reading_fresh = 1U << 1U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_loss : uint32_t {
    material_loss_none,
    material_loss_worn MEANING("Takes matter off where it stands"),
    material_loss_broken MEANING("Takes matter off and moves what is left")
} material_loss;

typedef struct material_stored_loss {
    packed_float3 depth MEANING("Meters taken, then their change a texel to the right and down");
    packed_float3 slopes MEANING("Covariance of the slope a texel hides, right, down and between the two");
    float variance;
    float coverage MEANING("Share of the texel the event touched");
    float narrowed MEANING("Span of the depths it left within the texel over the span it met");
#ifdef __METAL_VERSION__
    static auto of(const Dual<2> loss, const float share, const float left) -> material_stored_loss {
        return {
            packed_float3(loss.value, loss.slope),
            packed_float3(loss.slope_covariance[0].x, loss.slope_covariance[1].y, loss.slope_covariance[0].y),
            loss.variance,
            share > 0.0F ? metal::min(share, 1.0F) : 1.0F,
            left
        };
    }

    auto field() const -> Dual<2> { return {depth.x, float2(depth.y, depth.z), metal::float2x2(0.0F), variance, metal::float2x2(float2(slopes.x, slopes.z), float2(slopes.z, slopes.y))}; }

    MEANING("Whether it left matter standing between its marks") auto marks() const -> bool { return depth.x > 0.0F && coverage < 1.0F - 1.0F / float(material_evenness); }

    MEANING("Meters gone under the marks") auto deep() const -> float { return depth.x / coverage; }

    MEANING("Which of the formings of a texel shows its marks: 1 up to that depth and 2 beyond, 0 where it left none") auto place(const float border) const -> uint {
        return !marks() ? 0U : deep() > border ? 2U : 1U;
    }
#endif
} material_stored_loss;

typedef struct material_worn_depth {
    packed_float3 depth MEANING("Meters later events take below a surface, then their change a texel to the right and down");
    float narrowed MEANING("What they leave of the span of depths within the texel, those alone counted that reach the surface");
#ifdef __METAL_VERSION__
    static auto of(const Dual<2> gone, const float left) -> material_worn_depth { return {packed_float3(gone.value, gone.slope), left}; }

    auto field() const -> Dual<2> { return {depth.x, float2(depth.y, depth.z)}; }
#endif
} material_worn_depth;

typedef struct material_history {
#ifdef __METAL_VERSION__
    device Differential* kept;
    const device Differential* top;
    const device Differential* base;
    const device material_worn_depth* worn;
    const device material_stored_loss* taken;
    const device Surface_state* found;
    const device float* reached;
    device float* risen;
    const device Surface_state* level;
    const device Surface_state* second_level;
    const device float* border;
#else
    uint64_t kept MEANING("GPU address this step keeps the height it leaves at, 0 where nobody asks");
    uint64_t top MEANING("Of the height the stage left before, 0 in the first forming");
    uint64_t base MEANING("Of the height the surface before it left there, 0 for the start");
    uint64_t worn MEANING("Of the depth later events take below it, 0 in the first forming");
    uint64_t taken MEANING("Of the depth this event takes, 0 for any other stage");
    uint64_t found MEANING("Of the surface a break was found on");
    uint64_t reached MEANING("Of the share of each texel this forming stands for, 0 where it has nothing to show");
    uint64_t risen MEANING("Of how far its height at that depth strays from the one before, 0 where nobody asks");
    uint64_t level MEANING("Of the surface under it, formed at a footprint that evens it out, 0 where nothing asks for that");
    uint64_t second_level MEANING("Of the second surface of a join, formed at the same footprint");
    uint64_t border MEANING("Of the depth of each texel that parts its shallow marks from its deep ones, 0 in the first forming");
#endif
    float sunk MEANING("Depth the first forming takes the stage at, where every texel is known to lose about that");
    float spanned MEANING("Meters of relief that surface evens out");
    uint32_t place MEANING("Which marks this forming shows, as material_stored_loss.place counts them, 0 for the face between them");
    uint32_t inactive MEANING("A general pipeline reads this empty history for a surface formed without losses or spans");
} material_history;

typedef struct material_loss_reading {
    uint32_t reader MEANING("Reading of the surface made from this one, counted from 1, 0 for the surface the program ends on");
    uint32_t top MEANING("Entry of the height this surface left");
    uint32_t loss MEANING("Entry of the depth this surface takes, counted from 1, 0 where it takes none");
    uint32_t flags MEANING("material_loss_reading_second where its reader lays it on another surface, material_loss_reading_fresh where no forming shows the loss yet");
    uint32_t node MEANING("Stage that made this surface, whose depth the first forming may already take");
} material_loss_reading;

typedef struct material_sampled_depth {
    float least MEANING("Least depth later events took below a surface");
    float risen MEANING("Most its height strayed when it was formed at that depth");
} material_sampled_depth;

static_assert(sizeof(material_sampled_depth) == 8U && sizeof(material_stored_loss) == 36U && alignof(material_stored_loss) == 4U && sizeof(material_worn_depth) == 16U);
static_assert(sizeof(material_history) == 104U && alignof(material_history) == 8U);
static_assert(sizeof(material_loss_reading) == 20U && alignof(material_loss_reading) == 4U);

#ifdef __METAL_VERSION__

static_assert(sizeof(Differential) == 12U);

constant bool material_has_losses [[function_constant(3)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACES]

[[gnu::always_inline]] static inline auto lowered(const Surface_state& held, const Dual<2> loss) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> cut = -loss;
        const float bare = 1.0F - held.surface.coat.a;
        const auto body = with<&Dual<2>::variance, &Dual<2>::slope_covariance>(cut, cut.variance * bare, cut.slope_covariance * bare);
        return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pieces, &Surface_state::taken>(
            held.height + body, held.coat + cut, held.pieces.raised(-metal::max(loss.value, 0.0F)), held.taken.field() + loss);
    });
}

static inline auto bury(const Dual<2>& ground, const Dual<2> bed, const Dual<2> loose, device Surface_state& after) -> void {
    const Dual<2> face = after.coat;
    const Dual<2> foot = after.bed;
    const Differential overburden = after.overburden;
    const bool lifted = after.ice.value != 0.0F && metal::isfinite(bed.value);
    const Dual<2> rise = max(face - ground - (lifted ? foot - bed : Dual<2>()), 0.0F);
    const auto lie = [&] {
        after.surroundings.loose = max(loose - rise, 0.0F);
        after.overburden = Differential(overburden.field() + rise);
    };
    (after.surroundings.loose.value == loose.value && (lifted || loose.value + overburden.value > 0.0F)) ? lie() : void();
}

// --- [PLACES]

static inline auto sunk(const Surface_location& at, const Dual<2> depth) -> Surface_location { return at.moved(-at.normal(), depth); }

static inline auto carried(const Surface_location& at, const Surface_location& from, const Surface_location& into) -> Surface_location {
    const auto turned = [&] {
        const metal::float3x3 turn = surface_axes(into) * metal::transpose(surface_axes(from));
        return (turn * at.shifted(-from.point)).shifted(into.point);
    };
    const bool kept = metal::all(from.point == into.point) && metal::all(from.dx == into.dx) && metal::all(from.dy == into.dy);
    return kept ? at : turned();
}

// --- [HISTORY]

struct Stage_history {
    constant material_history& entry;
    uint texel;

    auto skipped() const -> bool { return entry.worn != nullptr && entry.reached[texel] <= 0.0F; }

    auto depth(const device Differential* const held) const -> Dual<2> { return held != nullptr ? held[texel].field() : Dual<2>(); }

    MEANING("What this event took. The first forming of a surface that is formed again for its marks shows the face between them") auto taken() const -> Local_loss {
        const auto met = [&]() -> Local_loss {
            const material_stored_loss loss = entry.taken[texel];
            const bool again = entry.worn != nullptr;
            const auto covering = [&] {
                const uint own = loss.place(entry.border[texel]);
                return own > entry.place ? 0.0F : own < entry.place ? loss.coverage : metal::min(safe_div(loss.coverage, entry.reached[texel]), 1.0F);
            };
            return loss.marks() && (again || entry.kept != nullptr) ? Local_loss{loss.field(), loss.coverage, again ? covering() : 0.0F} : Local_loss{loss.field()};
        };
        return entry.taken != nullptr ? met() : Local_loss{};
    }

    [[gnu::always_inline]] auto found() const -> Surface_state { return entry.found[texel]; }

    auto evened(const Surface_location site) const -> Differential {
        const Surface_location wide = entry.level[texel].site;
        const Dual<2> coat = entry.level[texel].coat;
        return coat.without_unresolved_variance().pulled_back(metal::float2x2(safe_div(site.footprint(), wide.footprint(), 1.0F)));
    }

    [[gnu::always_inline]] auto given(const device Surface_state& before) const -> Surface_state {
        const Surface_state held = before;
        const auto below = [&]() -> material_worn_depth { return entry.worn[texel]; };
        const material_worn_depth shown = entry.worn != nullptr ? below() : material_worn_depth::of(entry.sunk, 1.0F);
        const Dual<2> later = shown.field();
        const Surface_state opened = entry.taken != nullptr ? lowered(held, taken()) : held;
        const auto around = with<&Surface_surroundings::worn, &Surface_surroundings::narrowed, &Surface_surroundings::level, &Surface_surroundings::spanned>(
            held.surroundings, later, shown.narrowed, entry.level != nullptr ? evened(held.site) : Differential(), entry.level != nullptr ? entry.spanned : 0.0F);
        return opened.with<&Surface_state::surroundings, &Surface_state::stock>(around, later.value > 0.0F ? sunk(held.stock, later) : held.stock);
    }

    auto settle(const Surface_location& stock, const Dual<2> ground, const Surface_location& given, device Surface_state& after) const -> void {
        const Dual<2> coat = after.coat;
        const auto leveled = [&] {
            const Dual<2> height = after.height;
            const Dual<2> level = depth(entry.top) + (entry.base != nullptr ? ground.without_unresolved_variance() - depth(entry.base) : Dual<2>());
            const Dual<2> rise(level.value - coat.value, level.slope - coat.slope);
            after.height = height + rise;
            after.coat = coat + rise;
            entry.risen != nullptr ? void(entry.risen[texel] = metal::abs(rise.value)) : void();
        };
        const bool lies = entry.worn != nullptr ? entry.taken == nullptr || entry.worn[texel].depth.x > 0.0F : false;
        lies ? leveled() : void();
        entry.worn != nullptr || entry.sunk > 0.0F ? void(after.stock = carried(stock, given, after.stock)) : void();
        entry.kept != nullptr ? void(entry.kept[texel] = Differential(after.coat)) : void();
    }
};

template <typename Event>
[[gnu::always_inline]] static inline auto finished(const Event& event, const Surface_state& held, const Stage_history past) -> Surface_state {
    if constexpr (Event::moves) {
        return event(held, past.found(), past.taken());
    } else {
        return event(held, past.taken());
    }
}

template <typename Join>
[[gnu::always_inline]] static inline auto broadened(const Join&, const Surface_state, const Surface_state second, const Surface_state, const Surface_state, const long) -> Surface_state {
    return second;
}

#endif
