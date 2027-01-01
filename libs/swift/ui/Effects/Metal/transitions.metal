#include <metal_stdlib>

#include <SwiftUI/SwiftUI_Metal.h>

#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/transitions/exposure.h"
#include "graphics/effects/transitions/letters.h"
#include "graphics/effects/transitions/sheets.h"
#include "graphics/effects/transitions/solids.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/glyphs.h"

#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_grid {
    const device packed_float4* values;
    uint count;
    uint2 extent;

    Value_grid(const device float* const data, const int size, const float2 grid)
        : values(reinterpret_cast<const device packed_float4*>(data)),
          count(uint(metal::max(size, 0)) / uint(sizeof(packed_float4) / sizeof(float))),
          extent(metal::all(grid >= 1.0F && grid <= float(count)) ? uint2(grid) : uint2(0U)) {}

    auto operator()(const float2 uv, const bool smooth = true) const -> float4 {
        const Sample_grid grid{extent, [&](const uint2 at) { return float4(values[at.y * extent.x + at.x]); }};
        const auto sampled = [&] { return smooth ? bilinear(grid, uv * float2(extent)) : grid.read(texel_under(uv, extent)); };
        return extent.x != 0U && extent.y <= count / extent.x ? sampled() : float4(0.0F);
    }
};

struct Stacked_atlas {
    metal::texture2d<half> image;
    float2 cell;

    auto sample(const float2 uv, const float2 origin, const float2 size, const bool smooth = true) const -> half4 {
        const float2 inset = metal::min(0.5F / float2(texture_extent(image)), 0.5F * size);
        const float2 at = origin + metal::clamp(uv * size, inset, size - inset);
        return smooth ? image.sample(unit_linear, at) : image.sample(unit_nearest, at);
    }

    auto level(const float2 uv, const bool smooth) const -> float { return cell.x > 0.0F ? float(sample(uv, float2(0.0F), cell, smooth).a) : 0.0F; }
};

template <typename Read>
struct Layer_pair {
    struct Side {
        const Read& read;
        shading_color_encoding encoding;
        bool incoming;
        bool mirrored;
        float transmission = 1.0F;

        auto sample(const float2 uv) const -> float4 { return display_decoded(float4(read(transition_oriented(uv, mirrored), incoming)), encoding); }

        auto operator()(const float2 uv, const metal::float2x2) const -> float4 { return sample(uv); }

        auto operator()(const float2 uv) const -> float4 { return transmission * sample(uv); }
    };

    Side first;
    Side second;
    Value_grid moves;
    Value_grid guides;
    Stacked_atlas lane;

    Layer_pair(
        const Read& read, const shading_color_encoding encoding, const bool mirrored, const Value_grid movement, const Value_grid field, const Stacked_atlas atlas, const float transmission = 1.0F)
        : first{read, encoding, false, mirrored}, second{read, encoding, true, mirrored, transmission}, moves(movement), guides(field), lane(atlas) {}

    auto motion(const float2 uv, const bool incoming, const float = 0.0F) const -> float3 {
        const float4 moved = moves(transition_oriented(uv, first.mirrored));
        return float3(transition_oriented(incoming ? -moved.xy : moved.xy, first.mirrored, 0.0F), moved.w);
    }

    auto has_depth(const bool) const -> bool { return false; }

    auto depth(const float2, const bool) const -> float { return 1.0F; }

    auto guided(const float2 uv, const bool smooth) const -> float4 { return guides.count != 0U ? guides(uv, smooth) : float4(lane.level(uv, smooth), 0.0F, 0.0F, 1.0F); }

    template <typename Geometry, typename Endpoint>
    [[gnu::always_inline]] auto draw(const effect_transition_scene& scene, const Geometry& geometry, const Transition_location at, const Endpoint endpoint) const -> half4 {
        return half4(transition_between(scene.timing.progress, endpoint, [&] { return display_encoded(transition_drawn(scene, geometry, at, *this), first.encoding); }));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Geometry>
[[gnu::always_inline]] static inline auto viewed(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const effect_transition_scene& scene,
    const thread Geometry& geometry,
    const Value_grid moves,
    const Value_grid guides,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float2 cell,
    const float3 layout) -> half4 {
    const bool pictured = layout.x > 0.0F;
    const bool arriving = layout.x < 0.0F;
    const float2 separation = layout.yz;
    const bool mirrored = scene.frame.mirrored != 0U;
    const float2 pixel = swiftui_pixel_size(position);
    const float2 extent = metal::max(bounds.zw - metal::abs(separation), pixel);
    const auto shown = [&] {
        const float2 seen = (position - bounds.xy) / extent;
        const shading_color_encoding encoding = swiftui_display_encoding(gray, red);
        const Stacked_atlas lane{image, cell};
        const float2 inset = 0.5F * metal::min(extent, pixel);
        const bool guided = cell.x > 0.0F;
        const float2 size = guided ? cell : float2(1.0F);
        const float2 scale = pictured && !guided ? float2(shading_picture_fitted_scale(scene.frame.fit, packed_float2(extent), packed_float2(float2(texture_extent(image))))) : float2(1.0F);
        const auto read = [&](const float2 place, const bool incoming) {
            const auto page = [&] {
                const float2 origin = bounds.xy + metal::max(incoming ? -separation : separation, float2(0.0F));
                return layer.sample(origin + metal::clamp(place * extent, inset, extent - inset));
            };
            const auto target = [&] {
                const float2 at = metal::fma(metal::saturate(place) - 0.5F, scale, float2(0.5F));
                return metal::all(at == metal::saturate(at)) ? lane.sample(at, 1.0F - size, size) : half4(display_encoded(scene.frame.surround, encoding));
            };
            const bool local = incoming ? arriving || metal::any(separation != 0.0F) : !arriving;
            return local ? page() : pictured ? target() : half4(0.0H);
        };
        const Transition_location at{.uv = transition_oriented(seen, mirrored), .extent = extent, .pixel = pixel};
        const auto drawn = [&](const thread Geometry& sheet, const float transmission) __attribute__((always_inline)) {
            const Layer_pair<decltype(read)> pictures{read, encoding, mirrored, moves, guides, lane, transmission};
            return pictures.draw(scene, sheet, at, [&](const bool to) { return float4(read(seen, to)); });
        };
        if constexpr (metal::is_same_v<Geometry, effect_transition_prisms>) {
            const auto card = with<&effect_transition_prisms::ground>(geometry, arriving ? float4(0.0F) : geometry.ground);
            return drawn(card, arriving ? 1.0F - geometry.ground.a : 1.0F);
        } else {
            return drawn(geometry, 1.0F);
        }
    };
    return metal::all(position >= bounds.xy && position < bounds.xy + extent) ? shown() : half4(0.0H);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Geometry>
[[stitchable]] half4 transition_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device float* const moves,
    const int move_count,
    const float2 move_grid,
    const device float* const guides,
    const int guide_count,
    const float2 guide_grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float2 cell,
    const float3 layout) {
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_transition_scene>(record, size, unchanged, [&](const thread effect_transition_scene& scene) {
        const auto shown = [&](const thread Geometry& geometry) __attribute__((always_inline)) {
            return viewed<Geometry>(position, layer, bounds, scene, geometry, {moves, move_count, move_grid}, {guides, guide_count, guide_grid}, gray, red, image, cell, layout);
        };
        if constexpr (metal::is_same_v<Geometry, effect_transition_scene>) {
            return shown(scene);
        } else {
            return load_record<Geometry>(step_after<effect_transition_scene>(record), payload_length<effect_transition_scene>(record, uint(size)), unchanged, shown);
        }
    });
}

[[stitchable]] half4 effect_text_transition_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device void* const change,
    const int change_size,
    const device float* const moves,
    const int move_count,
    const float2 move_grid,
    const device float* const guides,
    const int guide_count,
    const float2 guide_grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float2 guide) {
    const float2 pixel = swiftui_pixel_size(position);
    const auto unchanged = [&] { return layer.sample(position); };
    return load_record<effect_text_transition>(record, size, unchanged, [&](const effect_text_transition text) {
        const device auto* const rows = reinterpret_cast<const device effect_text_line*>(static_cast<const device effect_text_transition*>(record) + 1);
        const uint bytes = uint(size) - uint(sizeof(effect_text_transition));
        const uint lines = metal::min(metal::max(text.lines, 1U), bytes / uint(sizeof(effect_text_line)));
        const uint slots = (bytes - lines * uint(sizeof(effect_text_line))) / uint(sizeof(effect_text_slot));
        const device auto* const places = reinterpret_cast<const device effect_text_slot*>(rows + lines);
        const auto turned = [&](const float2 pair) { return text.vertical != 0U ? pair.yx : pair; };
        const bool alone = text.lines == 0U;
        const bool leaving = text.leaving != 0U;
        const float2 local = position - bounds.xy;
        const float2 axes = turned(local);
        const auto containing = [&](const device auto* const spans, const uint first, const uint last, const float point, const auto& found) {
            const uint index = alone ? first : partition_point(first, last, [&](const uint i) { return spans[i].end <= point; });
            return index < last && spans[index].end > spans[index].start && (alone || point >= spans[index].start) ? found(spans[index]) : unchanged();
        };
        const auto lined = [&](const effect_text_line line) {
            const auto shown = [&](const effect_text_slot slot) {
                const float here = effect_text_shown(text, slot.time);
                const float2 low = turned(float2(slot.start, line.start));
                const float2 high = turned(float2(slot.end, line.end));
                const float2 across = turned(float2(0.0F, 1.0F));
                const float2 moved = across * (text.rise * (1.0F - here));
                const auto letter = [&](const float2 point) {
                    const auto tap = [&](const float shift) {
                        const float2 source = point - moved + across * shift;
                        return alone || metal::all(source >= low && source < high) ? layer.sample(bounds.xy + source) : half4(0.0H);
                    };
                    return swept(tap, text.blur * (1.0F - here));
                };
                const auto dimmed = [&] { return letter(local) * half(reveal_opacity(local, here, text.grain, text.softness)); };
                const auto played = [&](const effect_transition_scene& stated) {
                    const float2 extent = high - low;
                    const float2 seen = (local - low) / extent;
                    const float2 inset = metal::min(0.5F * pixel / extent, 0.5F);
                    const float2 held = metal::clamp(seen, inset, 1.0F - inset);
                    const float side = line.side * metal::min(extent.x, extent.y) / (line.end - line.start);
                    const float slope = slot.time * (1.0F - slot.time);
                    const float phase = leaving ? 1.0F - here : here;
                    const effect_transition_scene scene = with<&effect_transition_scene::frame, &effect_transition_scene::timing>(stated,
                        with<&effect_transition_frame::side, &effect_transition_frame::seed>(stated.frame, side, branch(stated.frame.seed, slot.seed)),
                        with<&effect_transition_timing::progress, &effect_transition_timing::rate>(stated.timing, phase, 30.0F * slope * slope / text.duration));
                    const bool mirrored = scene.frame.mirrored != 0U;
                    const shading_color_encoding encoding = swiftui_display_encoding(gray, red);
                    const auto read = [&](const float2 uv, const bool incoming) { return incoming != leaving ? letter(metal::mix(low, high, uv) + (seen - held) * extent) : half4(0.0H); };
                    const Layer_pair<decltype(read)> pictures{read, encoding, mirrored, {moves, move_count, move_grid}, {guides, guide_count, guide_grid}, {image, guide}};
                    const Transition_location at{.uv = transition_oriented(held, mirrored), .extent = extent, .pixel = pixel};
                    return pictures.draw(scene, scene, at, [&](const bool to) { return to != leaving ? float4(letter(local)) : float4(0.0F); });
                };
                return here <= 0.0F ? half4(0.0H) : here >= 1.0F ? unchanged() : load_record<effect_transition_scene>(change, change_size, dimmed, played);
            };
            return line.first < line.last && line.last <= slots ? containing(places, line.first, line.last, axes.x, shown) : unchanged();
        };
        return text.duration > 0.0F && lines >= text.lines ? containing(rows, 0U, lines, axes.y, lined) : unchanged();
    });
}

INSTANTIATE("effect_transition_flat_view", stitchable, transition_view, effect_transition_scene);
INSTANTIATE("effect_transition_prisms_view", stitchable, transition_view, effect_transition_prisms);
INSTANTIATE("effect_transition_panels_view", stitchable, transition_view, effect_transition_panels);
INSTANTIATE("effect_transition_page_view", stitchable, transition_view, effect_transition_page);
INSTANTIATE("effect_transition_curtain_view", stitchable, transition_view, effect_transition_curtain);
INSTANTIATE("effect_transition_melt_view", stitchable, transition_view, effect_transition_melt);
INSTANTIATE("effect_transition_genie_view", stitchable, transition_view, effect_transition_genie);
INSTANTIATE("effect_transition_container_view", stitchable, transition_view, effect_transition_container);
