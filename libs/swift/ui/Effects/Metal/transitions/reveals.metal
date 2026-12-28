#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/transitions/reveals.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/glyphs.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto glyph_reveal(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device void* const lines,
    const int,
    const device void* const slots,
    const int) -> half4 {
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_glyph_reveal>(record, size, unchanged, [&](const effect_glyph_reveal reveal) {
        const device effect_reveal_line* const rows = static_cast<const device effect_reveal_line*>(lines);
        const device effect_reveal_slot* const glyphs = static_cast<const device effect_reveal_slot*>(slots);
        const float2 local = position - bounds.xy;
        const float2 axes = reveal.vertical != 0U ? local.yx : local;
        const float2 transverse = reveal.vertical != 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const uint row = partition_point(0U, reveal.lines, [&](const uint index) { return rows[index].end <= axes.y; });
        const auto lined = [&] {
            const effect_reveal_line line = rows[row];
            const uint slot = partition_point(line.first, line.last, [&](const uint index) { return glyphs[index].end <= axes.x; });
            const auto shown = [&] {
                const float phase = smootherstep(metal::saturate((reveal.elapsed - reveal.stagger * glyphs[slot].rank) / reveal.duration));
                const float left = 1.0F - phase;
                const auto tap = [&](const float shift) {
                    const float offset = shift - reveal.rise * left;
                    const float place = axes.y + offset;
                    return place >= line.start && place < line.end ? layer.sample(position + transverse * offset) : half4(0.0H);
                };
                return swept(tap, reveal.blur * left) * half(reveal_opacity(local, phase, reveal.grain, reveal.softness));
            };
            return slot < line.last && axes.x >= glyphs[slot].start ? shown() : unchanged();
        };
        return row < reveal.lines && axes.y >= rows[row].start ? lined() : unchanged();
    });
}

[[stitchable]] auto glyph_reveal_group(const float2 position, const SwiftUI::Layer layer, const device void* const record, const int size) -> half4 {
    return load_record<effect_group_reveal>(
        record,
        size,
        [&] { return layer.sample(position); },
        [&](const effect_group_reveal reveal) {
            const float2 transverse = reveal.vertical != 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            return swept([&](const float shift) { return layer.sample(position + transverse * shift); }, reveal.blur) * half(reveal_opacity(position, reveal.phase, reveal.grain, reveal.softness));
        });
}
