#include "insets.hpp"

#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "captures.hpp"
#include "inset_uniforms.hpp"
#include "lenses.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/shaders.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/primitives/surface_vertices.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/text/candidates.hpp"
#include "rhino/widgets/text/formats.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Calibration {
    double length;
    double half;
    double baseline;
};

struct Scale_caption {
    Run run;
    Anchor anchor;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto calibration_of(const Lens& lens, const Resolved_style& style, double scale) -> std::optional<Calibration> {
    const double rim = style.dpi * (0.5 * style.width + style.halo_width);
    const double room = lens.radius - rim;
    const double unrounded = room / scale;
    const auto measure = [&] -> std::optional<Calibration> {
        const double unit = std::pow(10.0, std::floor(std::log10(unrounded)));
        const auto fit = [&](double multiplier) -> std::optional<Calibration> {
            const double length = multiplier * unit;
            const double half = 0.5 * length * scale;
            const double below = std::sqrt(std::max(0.0, (room - half) * (room + half))) - 3.0 * style.dpi;
            const ON_2dVector reach{half, 3.0 * style.dpi};
            const auto at = [&](double baseline) {
                const ON_2dPoint bar = lens.at + ON_2dVector{0.0, baseline};
                return lens.holds(ON_BoundingBox{bar - reach, bar + reach}, rim) ? std::optional{Calibration{.length = length, .half = half, .baseline = baseline}} : std::nullopt;
            };
            return half >= style.dpi && length <= unrounded ? at(below).or_else([&] { return at(-below); }).or_else([&] { return at(0.0); }) : std::nullopt;
        };
        auto available = std::array{5.0, 2.0, 1.0, 0.5, 0.2, 0.1} | std::views::transform(fit) | std::views::join;
        const auto first = available.begin();
        return first == available.end() ? std::nullopt : std::optional{*first};
    };
    return ON_IsValidPositiveNumber(unrounded) ? measure() : std::nullopt;
}

auto leader_of(const Lens& lens, const Candidate& candidate, const Resolved_style& style) -> std::optional<ON_Line> {
    const auto from_origin = [&lens](const ON_2dPoint& origin) { return lens.rim_toward(origin).transform([&origin](const ON_2dPoint& tip) { return ON_Line{origin, tip}; }); };
    return style.width * style.dpi > 0.0 ? candidate.origin.and_then(from_origin) : std::nullopt;
}

auto draw_lines(std::span<const ON_Line> lines, const Resolved_style& style, const ON_Color& ink, double width, CRhinoDisplayPipeline& pipeline) -> void {
    const double spread = style.halo_width * style.dpi;
    const auto draw = [&](const ON_Color& color, double thickness) {
        std::ranges::for_each(lines, [&](const ON_Line& line) {
            const ON_2fPoint from{line.from};
            const ON_2fPoint to{line.to};
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, style.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
        });
    };
    std::ranges::for_each(painted(style.halo, spread > 0.0 ? 1.0 : 0.0), [&](const ON_Color& halo) { draw(halo, width + 2.0 * spread); });
    draw(ink, width);
}

auto scale_bar(const Lens& lens, const Calibration& ruler, double dpi) -> std::array<ON_Line, 3> {
    const ON_2dPoint center = lens.at + ON_2dVector{0.0, ruler.baseline};
    const auto mark = [&center](const ON_2dVector& from, const ON_2dVector& to) { return ON_Line{ON_3dPoint{center + from}, ON_3dPoint{center + to}}; };
    const auto tick = [&](double across) { return mark(ON_2dVector{across, -3.0 * dpi}, ON_2dVector{across, 3.0 * dpi}); };
    return {mark(ON_2dVector{dpi - ruler.half, 0.0}, ON_2dVector{ruler.half - dpi, 0.0}), tick(-ruler.half), tick(ruler.half)};
}

auto caption_of(const Lens& lens, const Reader& reader, const Calibration& ruler, const Resolved_style& resolved, const View& view) -> std::optional<Scale_caption> {
    const auto lettered = [&] {
        const rhino_style& style = resolved.row;
        const Rows& rows = reader.rows();
        const rhino_format distance{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}};
        const ON_wString text = format(rows, distance, ruler.length, document_of(view), format_space(view.serial));
        Run run = measure(std::array{Word{.text = text, .font = font_of(style, reader.placement().state), .tabular = true}}, rows, style, resolved.font_size, resolved.dpi);
        const ON_BoundingBox plate = plate_of(run, style, resolved.dpi);
        const double gap = std::max(style.gap * resolved.dpi, 3.0 * resolved.dpi);
        const auto at = [&](double side) -> std::optional<Anchor> {
            const double edge = side < 0.0 ? plate.m_min.y : plate.m_max.y;
            const ON_2dPoint origin = lens.at + ON_2dVector{-plate.Center().x, ruler.baseline + side * gap + edge};
            auto anchor = anchor_of(run, origin, 0.0, style, resolved.dpi);
            return lens.holds(anchor.box, (resolved.halo_width + 0.5 * resolved.width) * resolved.dpi) ? std::optional{std::move(anchor)} : std::nullopt;
        };
        const double toward = ruler.baseline < 0.0 ? 1.0 : -1.0;
        return at(toward).or_else([&] { return at(-toward); }).transform([&run](Anchor anchor) { return Scale_caption{.run = std::move(run), .anchor = std::move(anchor)}; });
    };
    return resolved.font_size > 0.0 ? lettered() : std::nullopt;
}

auto draw_caption(const Scale_caption& caption, const Resolved_style& style, const ON_Color& ink, CRhinoDisplayPipeline& pipeline) -> void {
    Resolved_style plain = style;
    plain.ink = ink;
    plain.fill = style.halo;
    plain.width = 0.0;
    label(pipeline, caption.run, caption.anchor, plain, false, std::nullopt);
}

}

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Resolved_style& style, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error> {
    const Lens lens = lens_of(reader.rows(), inset, candidate);
    const auto captured = style.opacity > 0.0 ? capture_of(reader, inset, candidate, lens, pipeline) : std::nullopt;
    return captured
        .transform([&](const Inset_image& image) {
            const bool modeled = image.scale.has_value();
            const double zoom = modeled ? 1.0 : candidate.zoom;
            const auto ruler = image.annotations == rhino_widget_inset_annotations_none ? image.scale.and_then([&](double scale) { return calibration_of(lens, style, scale); }) : std::nullopt;
            const ON_Color ink = visible(style.ink) ? style.ink : style.stroke;
            const ON_Color rim = visible(style.stroke) ? style.stroke : ink;
            const rhino_widget_inset_uniforms uniforms{
                .rim = rgba(rim),
                .halo = rgba(style.halo),
                .wash = rgba(style.fill),
                .center = modeled ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(image.bottom_up ? 1.0 - inset.sample.y : inset.sample.y)},
                .texel =
                    {static_cast<float>(1.0 / (static_cast<double>(image.texture.width) * zoom)),
                        static_cast<float>((image.bottom_up ? -1.0 : 1.0) / (static_cast<double>(image.texture.height) * zoom))},
                .radius = static_cast<float>(lens.radius),
                .width = pixel_length(style, style.width),
                .spread = pixel_length(style, style.halo_width),
                .opacity = static_cast<float>(style.opacity),
                .nearest = inset.filter == rhino_inset_filter_nearest || (inset.filter == rhino_inset_filter_automatic && zoom > 1.0) ? 1U : 0U,
                .clip_count = static_cast<std::uint32_t>(image.outline.length / (3U * sizeof(std::uint32_t))),
                .associated_alpha = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_associated_alpha) ? 1U : 0U,
                .opaque = modeled ? 1U : 0U,
                .annotations = image.annotations
            };
            const auto corner = [&, edge = lens.radius + 1.0](double across, double down) {
                const simd_float2 at = clipped(view, lens.at + edge * ON_2dVector{across, down});
                return rhino_widget_surface_vertex{.clip = {at.x, at.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(edge * across), static_cast<float>(edge * down)}};
            };
            const auto paint = [&](Shaders& shaders, const viewport::Pass& pass) {
                return shaders.pipelines().bind(pass, shaders.inset()).and_then([&] {
                    constexpr std::uint32_t unclipped{};
                    image.outline != nil ? [pass.encoder setFragmentBuffer:image.outline offset:0U atIndex:1U] : [pass.encoder setFragmentBytes:&unclipped length:sizeof(unclipped) atIndex:1U];
                    [pass.encoder setFragmentTexture:image.texture atIndex:0U];
                    [pass.encoder setFragmentTexture:image.overlay atIndex:1U];
                    [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    return draw_surface(pass.encoder, MTLPrimitiveTypeTriangleStrip, std::array{corner(-1.0, -1.0), corner(1.0, -1.0), corner(-1.0, 1.0), corner(1.0, 1.0)});
                });
            };
            return draw_shaded(state, pipeline, paint).transform([&] {
                std::ranges::for_each(leader_of(lens, candidate, style), [&](const ON_Line& leader) { draw_lines(std::span{&leader, 1UZ}, style, rim, style.width * style.dpi, pipeline); });
                std::ranges::for_each(ruler, [&](const Calibration& placed) {
                    draw_lines(scale_bar(lens, placed, style.dpi), style, ink, 2.0 * style.dpi, pipeline);
                    std::ranges::for_each(caption_of(lens, reader, placed, style, view), [&](const Scale_caption& caption) { draw_caption(caption, style, ink, pipeline); });
                });
            });
        })
        .value_or(std::unexpected{values::Rhino_error::declined});
}

}
