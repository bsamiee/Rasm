#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/captures.hpp"
#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/lenses.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/interactive/scene/shaders.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Calibration {
    double length;
    double half;
    double baseline;
};

struct Caption {
    Run run;
    Anchor anchor;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto calibration_of(const Lens& lens, const Look& look, double scale) -> std::optional<Calibration> {
    const double rim = look.dpi * (0.5 * look.width + look.halo_width);
    const double room = lens.radius - rim;
    const double unrounded = room / scale;
    const auto measure = [&] -> std::optional<Calibration> {
        const double unit = std::pow(10.0, std::floor(std::log10(unrounded)));
        const auto fit = [&](double multiplier) -> std::optional<Calibration> {
            const double length = multiplier * unit;
            const double half = 0.5 * length * scale;
            const double below = std::sqrt(std::max(0.0, (room - half) * (room + half))) - 3.0 * look.dpi;
            const ON_2dVector reach{half, 3.0 * look.dpi};
            const auto at = [&](double baseline) {
                const ON_2dPoint bar = lens.at + ON_2dVector{0.0, baseline};
                return lens.holds(ON_BoundingBox{bar - reach, bar + reach}, rim) ? std::optional{Calibration{.length = length, .half = half, .baseline = baseline}} : std::nullopt;
            };
            return half >= look.dpi && length <= unrounded ? at(below).or_else([&] { return at(-below); }).or_else([&] { return at(0.0); }) : std::nullopt;
        };
        auto available = std::array{5.0, 2.0, 1.0, 0.5, 0.2, 0.1} | std::views::transform(fit) | std::views::join;
        const auto first = available.begin();
        return first == available.end() ? std::nullopt : std::optional{*first};
    };
    return ON_IsValidPositiveNumber(unrounded) ? measure() : std::nullopt;
}

auto leader_of(const Lens& lens, const Candidate& candidate, const Look& look) -> std::optional<ON_Line> {
    const auto from_origin = [&lens](const ON_2dPoint& origin) { return lens.rim_toward(origin).transform([&origin](const ON_2dPoint& tip) { return ON_Line{origin, tip}; }); };
    return look.width * look.dpi > 0.0 ? candidate.origin.and_then(from_origin) : std::nullopt;
}

auto draw_leader(const ON_Line& leader, const Look& look, const ON_Color& rim, CRhinoDisplayPipeline& pipeline) -> void {
    const double width = look.width * look.dpi;
    const double spread = look.halo_width * look.dpi;
    const ON_2fPoint from{leader.from};
    const ON_2fPoint to{leader.to};
    const auto lead = [&](const ON_Color& color, double thickness) {
        pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, look.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
    };
    std::ranges::for_each(painted(look.halo, spread > 0.0 ? 1.0 : 0.0), [&](const ON_Color& halo) { lead(halo, width + 2.0 * spread); });
    lead(rim, width);
}

auto caption_of(const Lens& lens, const Reader& reader, const Calibration& ruler, const Look& look, const View& view) -> std::optional<Caption> {
    const auto lettered = [&] {
        const rhino_style& style = look.row;
        const Rows& rows = reader.rows();
        const rhino_format distance{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}};
        const ON_wString text = format(rows, distance, ruler.length, document_of(view), format_space(view.serial));
        Run run = measure(std::array{Word{.text = text, .font = font_of(style, reader.placement().state), .tabular = true}}, rows, style, look.font_size, look.dpi);
        const ON_BoundingBox plate = plate_of(run, style, look.dpi);
        const double gap = std::max(style.gap * look.dpi, 3.0 * look.dpi);
        const auto at = [&](double side) -> std::optional<Anchor> {
            const double edge = side < 0.0 ? plate.m_min.y : plate.m_max.y;
            const ON_2dPoint origin = lens.at + ON_2dVector{-plate.Center().x, ruler.baseline + side * gap + edge};
            auto anchor = anchor_of(run, origin, 0.0, style, look.dpi);
            return lens.holds(anchor.box, (look.halo_width + 0.5 * look.width) * look.dpi) ? std::optional{std::move(anchor)} : std::nullopt;
        };
        const double toward = ruler.baseline < 0.0 ? 1.0 : -1.0;
        return at(toward).or_else([&] { return at(-toward); }).transform([&run](Anchor anchor) { return Caption{.run = std::move(run), .anchor = std::move(anchor)}; });
    };
    return look.font_size > 0.0 ? lettered() : std::nullopt;
}

auto draw_caption(const Caption& caption, const Look& look, const ON_Color& ink, CRhinoDisplayPipeline& pipeline) -> void {
    Look plain = look;
    plain.ink = ink;
    plain.fill = look.halo;
    plain.width = 0.0;
    label(pipeline, caption.run, caption.anchor, plain, false, std::nullopt);
}

}

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> bool {
    const Lens lens = lens_of(reader.rows(), inset, candidate);
    const auto captured = look.opacity > 0.0 ? capture_of(reader, inset, candidate, lens, pipeline) : std::nullopt;
    return captured
        .transform([&](const Inset_image& image) {
            const bool modeled = image.scale.has_value();
            const double zoom = modeled ? 1.0 : candidate.zoom;
            const auto ruler = image.annotations == inset_annotations_none ? image.scale.and_then([&](double scale) { return calibration_of(lens, look, scale); }) : std::nullopt;
            const ON_Color ink = visible(look.ink) ? look.ink : look.stroke;
            const ON_Color rim = visible(look.stroke) ? look.stroke : ink;
            const Inset_uniforms uniforms{
                .ink = rgba(ink),
                .rim = rgba(rim),
                .halo = rgba(look.halo),
                .wash = rgba(look.fill),
                .center = modeled ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(image.bottom_up ? 1.0 - inset.sample.y : inset.sample.y)},
                .texel =
                    {static_cast<float>(1.0 / (static_cast<double>(image.texture.width) * zoom)),
                        static_cast<float>((image.bottom_up ? -1.0 : 1.0) / (static_cast<double>(image.texture.height) * zoom))},
                .radius = static_cast<float>(lens.radius),
                .width = pixel_length(look, look.width),
                .spread = pixel_length(look, look.halo_width),
                .opacity = static_cast<float>(look.opacity),
                .nearest = inset.filter == rhino_inset_filter_nearest || (inset.filter == rhino_inset_filter_automatic && zoom > 1.0) ? 1U : 0U,
                .ruler = static_cast<float>(ruler.transform(&Calibration::half).value_or(0.0)),
                .baseline = static_cast<float>(ruler.transform(&Calibration::baseline).value_or(0.0)),
                .weight = static_cast<float>(look.dpi),
                .clip_count = static_cast<std::uint32_t>(image.outline.length / (3U * sizeof(std::uint32_t))),
                .associated_alpha = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_associated_alpha) ? 1U : 0U,
                .opaque = modeled ? 1U : 0U,
                .annotations = image.annotations
            };
            const auto corner = [&, edge = lens.radius + 1.0](double across, double down) {
                const simd_float2 at = clipped(view, lens.at + edge * ON_2dVector{across, down});
                return Surface_vertex{.clip = {at.x, at.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(edge * across), static_cast<float>(edge * down)}};
            };
            const auto paint = [&](id<MTLRenderCommandEncoder> encoder) {
                constexpr std::uint32_t unclipped{};
                image.outline != nil ? [encoder setFragmentBuffer:image.outline offset:0U atIndex:1U] : [encoder setFragmentBytes:&unclipped length:sizeof(unclipped) atIndex:1U];
                [encoder setFragmentTexture:image.texture atIndex:0U];
                [encoder setFragmentTexture:image.overlay atIndex:1U];
                [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                draw_surface(encoder, {corner(-1.0, -1.0), corner(1.0, -1.0), corner(-1.0, 1.0), corner(1.0, 1.0)});
                return true;
            };
            const bool drawn = draw_in_pass(state, pipeline, [&](const Render_pass& pass) { return pass.bound(Fragment::inset_fragment).transform(paint).value_or(false); });
            const auto leader = drawn ? leader_of(lens, candidate, look) : std::nullopt;
            std::ranges::for_each(leader, [&](const ON_Line& line) { draw_leader(line, look, rim, pipeline); });
            const auto caption = drawn ? ruler.and_then([&](const Calibration& placed) { return caption_of(lens, reader, placed, look, view); }) : std::nullopt;
            std::ranges::for_each(caption, [&](const Caption& placed) { draw_caption(placed, look, ink, pipeline); });
            return drawn;
        })
        .value_or(false);
}

}
