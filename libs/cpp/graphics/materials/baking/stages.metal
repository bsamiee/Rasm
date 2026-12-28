#include "graphics/materials/composition.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "region.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_copied(
    constant material_region& region [[buffer(2)]], const device Surface_state* before [[buffer(3)]], device Surface_state* state [[buffer(4)]], const device float* reached [[buffer(5)]]) {
    const uint index = Bake_pixel{region}.index;
    const auto copy = [&] { state[index] = before[index]; };
    (reached != nullptr && reached[index] <= 0.0F) ? void() : copy();
}

[[kernel]] void material_merged(constant material_region& region [[buffer(2)]],
    const device Surface_state* formed [[buffer(3)]],
    device Surface_state* state [[buffer(4)]],
    const device float* reached [[buffer(5)]],
    device Differential* tops [[buffer(6)]]) {
    const uint index = Bake_pixel{region}.index;
    const float share = reached[index];
    const auto merge = [&]() {
        const Surface_state found = formed[index];
        const auto beside = [&]() __attribute__((always_inline)) {
            const Surface_state held = state[index];
            return covered(held, found, share);
        };
        state[index] = share < 1.0F ? beside() : found;
    };
    share > 0.0F ? merge() : void();
    tops != nullptr ? void(tops[index] = Differential(Dual<2>(state[index].coat))) : void();
}

[[kernel]] void material_sampled(constant uint& count [[buffer(1)]],
    constant material_region& region [[buffer(2)]],
    const device material_worn_depth* worn [[buffer(4)]],
    const device float* risen [[buffer(6)]],
    device material_sampled_depth* sampled [[buffer(7)]]) {
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    each(Steps<material_readings_limit>(count), [&](const uint row) {
        const uint entry = row * texels + texel;
        const float depth = worn[entry].depth.x;
        metal::atomic_fetch_min_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].least), as_type<uint>(depth), metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].risen), depth > 0.0F ? as_type<uint>(risen[entry]) : 0U, metal::memory_order_relaxed);
    });
}

[[kernel]] void material_depths(const device material_loss_reading* readings [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant material_region& region [[buffer(2)]],
    const device Differential* depths [[buffer(3)]],
    device material_worn_depth* worn [[buffer(4)]],
    device float* reached [[buffer(5)]],
    const device material_stored_loss* losses [[buffer(6)]],
    constant float* sunk [[buffer(7)]],
    constant uint& place [[buffer(8)]]) {
    struct Changes {
        bool taken MEANING("An event no forming shows yet took something here");
        bool marked MEANING("One shown before left its marks here, which the face between them must not show");
        bool worn MEANING("The face between them does not stand as it was formed");
    };

    constexpr float apart = 4.0F;
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    const auto top = [&](const uint index) { return depths[index * texels + texel].field(); };
    const auto loss_at = [&](const uint index) -> material_stored_loss {
        const uint entry = readings[index].loss;
        const auto held = [&]() -> material_stored_loss { return losses[(entry - 1U) * texels + texel]; };
        return entry != 0U ? held() : material_stored_loss{};
    };
    const auto over_marks = [&](const auto start, const auto met) {
        return fold(Steps<material_readings_limit>(count), start, [&](const uint index, const auto held) {
            const material_stored_loss loss = loss_at(index);
            return loss.marks() ? met(held, loss) : held;
        });
    };

    // --- [PLACES]

    const float2 range =
        over_marks(float2(INFINITY, 0.0F), [](const float2 held, const material_stored_loss mark) { return float2(metal::min(held.x, mark.deep()), metal::max(held.y, mark.deep())); });
    const float border = range.y > apart * range.x ? metal::sqrt(range.x * range.y) : range.y;
    const auto place_of = [&](const material_stored_loss loss) { return !loss.marks() ? 0U : loss.deep() > border ? 2U : 1U; };
    const float clear = over_marks(1.0F, [&](const float held, const material_stored_loss mark) { return place_of(mark) == place ? held * (1.0F - mark.struck) : held; });
    const float share = place > 0U ? 1.0F - clear : 1.0F;

    // --- [SURFACES]

    const Changes changes = fold(Steps<material_readings_limit>(count), Changes{}, [&](const uint index, const Changes held) -> Changes {
        const material_loss_reading surface = readings[index];
        const material_stored_loss loss = loss_at(index);
        const uint own = place_of(loss);
        const auto below = [&]() -> material_worn_depth {
            const material_worn_depth above = worn[(surface.reader - 1U) * texels + texel];
            const Dual<2> later = above.field();
            const Dual<2> laid = top(readings[surface.reader - 1U].top) - top(surface.top) + loss.field();
            const Dual<2> gone = own > place ? Dual<2>() : own < place ? loss.field() : loss.field() * safe_div(1.0F, share);
            const Dual<2> through = max(later - max(laid, 0.0F), 0.0F);
            const float narrowed = (gone.value > 0.0F ? loss.narrowed : 1.0F) * (through.value > 0.0F ? above.narrowed : 1.0F);
            return (surface.flags & material_loss_reading_second) != 0U ? above : material_worn_depth::of(max(gone + through, 0.0F), narrowed);
        };
        const material_worn_depth beneath = surface.reader != 0U ? below() : material_worn_depth::of(0.0F, 1.0F);
        const Dual<2> reach = beneath.field();
        worn[index * texels + texel] = beneath;
        const float formed = sunk[surface.node];
        const bool fresh = (surface.flags & material_loss_reading_fresh) != 0U;
        const bool strays = beneath.narrowed != 1.0F || metal::any(metal::abs(float3(reach.value - formed, reach.slope)) > formed / float(material_evenness));
        return {held.taken || (fresh && loss.depth.x > 0.0F), held.marked || (!fresh && own > 0U), held.worn || (formed > 0.0F ? strays : fresh && reach.value > 0.0F)};
    });
    reached[texel] = place > 0U ? share * float(changes.taken) : float(changes.worn || (changes.taken && changes.marked));
}
