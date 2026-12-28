#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "region.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_copied(
    constant Material_region& region [[buffer(2)]], const device Surface_state* before [[buffer(3)]], device Surface_state* state [[buffer(4)]], const device uchar* reached [[buffer(5)]]) {
    const uint index = Bake_pixel{region}.index;
    const auto copy = [&] { state[index] = before[index]; };
    (reached != nullptr && reached[index] == 0U) ? void() : copy();
}

[[kernel]] void material_sampled(constant uint& count [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Stored_wear* worn [[buffer(4)]],
    const device uchar* reached [[buffer(5)]],
    const device float* risen [[buffer(6)]],
    device Sampled_depth* sampled [[buffer(7)]]) {
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    const bool changed = reached[texel] != 0U;
    each(Steps<material_readings_limit>(count), [&](const uint row) {
        const uint entry = row * texels + texel;
        const float depth = changed ? worn[entry].depth.x : 0.0F;
        metal::atomic_fetch_min_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].least), as_type<uint>(depth), metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].risen), depth > 0.0F ? as_type<uint>(risen[entry]) : 0U, metal::memory_order_relaxed);
    });
}

[[kernel]] void material_depths(const device Material_reading* readings [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Differential* depths [[buffer(3)]],
    device Stored_wear* worn [[buffer(4)]],
    device uchar* reached [[buffer(5)]],
    const device Stored_loss* losses [[buffer(6)]],
    constant float* sunk [[buffer(7)]]) {
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    const auto top = [&](const uint index) { return depths[index * texels + texel].field(); };
    const bool lost = fold(Steps<material_readings_limit>(count), false, [&](const uint index, const bool any) {
        const Material_reading surface = readings[index];
        const auto below = [&]() -> Marked_wear {
            const uint reader = surface.reader - 1U;
            const Marked_wear later = worn[reader * texels + texel].wear();
            const Dual<2> rise = top(readings[reader].top) - top(surface.top);
            const auto through = [&] {
                const Marked_wear taken = Marked_wear::of(losses[(surface.loss - 1U) * texels + texel].field());
                return taken.joined(later.under(rise + taken.depth));
            };
            return (surface.flags & material_reading_second) != 0U ? later : surface.loss != 0U ? through() : later.under(rise);
        };
        const Marked_wear reach = surface.reader != 0U ? below() : Marked_wear{};
        worn[index * texels + texel] = Stored_wear::of(reach);
        const float formed = sunk[surface.node];
        const bool strays = metal::any(metal::abs(float4(reach.depth.value - formed, reach.depth.slope, reach.marked)) > formed / float(material_evenness));
        return any || (formed > 0.0F ? strays : (surface.flags & material_reading_fresh) != 0U && reach.depth.value > 0.0F);
    });
    reached[texel] = uchar(lost);
}
