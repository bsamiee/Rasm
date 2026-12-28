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
    const device Differential* worn [[buffer(4)]],
    const device uchar* reached [[buffer(5)]],
    const device float* risen [[buffer(6)]],
    device Sampled_depth* sampled [[buffer(7)]]) {
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    const bool changed = reached[texel] != 0U;
    each(Steps<material_readings_limit>(count), [&](const uint row) {
        const uint entry = row * texels + texel;
        const float depth = changed ? worn[entry].value : 0.0F;
        metal::atomic_fetch_min_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].least), as_type<uint>(depth), metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&sampled[row].risen), depth > 0.0F ? as_type<uint>(risen[entry]) : 0U, metal::memory_order_relaxed);
    });
}

[[kernel]] void material_depths(const device Material_reading* readings [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Differential* depths [[buffer(3)]],
    device Differential* worn [[buffer(4)]],
    device uchar* reached [[buffer(5)]],
    const device Stored_loss* losses [[buffer(6)]],
    constant float* sunk [[buffer(7)]]) {
    const uint texel = Bake_pixel{region}.index;
    const uint texels = region.stride * region.stride;
    const auto entry = [&](const device Differential* const held, const uint index) { return held[index * texels + texel].field(); };
    const bool lost = fold(Steps<material_readings_limit>(count), false, [&](const uint index, const bool any) {
        const Material_reading surface = readings[index];
        const auto depth = [&] {
            const uint reader = surface.reader - 1U;
            const Dual<2> later = entry(worn, reader);
            const Dual<2> rise = entry(depths, readings[reader].top) - entry(depths, surface.top);
            const auto through = [&] {
                const Dual<2> taken = losses[(surface.loss - 1U) * texels + texel].field().without_unresolved_variance();
                return depth_through(later, rise + taken, taken);
            };
            return (surface.flags & material_reading_second) != 0U ? later : surface.loss != 0U ? through() : depth_below(later, rise);
        };
        const Dual<2> reach = surface.reader != 0U ? depth() : Dual<2>();
        worn[index * texels + texel] = reach;
        const float formed = sunk[surface.node];
        const bool strays = metal::any(metal::abs(float3(reach.value - formed, reach.slope)) > formed / float(material_evenness));
        return any || (formed > 0.0F ? strays : (surface.flags & material_reading_fresh) != 0U && reach.value > 0.0F);
    });
    reached[texel] = uchar(lost);
}
