#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ruler_length(double radius, double scale) -> double {
    const double unit = std::pow(10.0, std::floor(std::log10(radius / scale)));
    return unit * (5.0 * unit * scale <= radius ? 5.0 : 2.0 * unit * scale <= radius ? 2.0 : 1.0);
}

auto draw_leader(const Lens& lens, const Candidate& candidate, const Look& look, const ON_Color& rim, CRhinoDisplayPipeline& pipeline) -> void {
    const double width = look.width * look.dpi;
    const double spread = look.halo_width * look.dpi;
    const auto segment = candidate.origin.and_then([&](const ON_2dPoint& origin) {
        return width > 0.0 ? lens.rim_toward(origin).transform([&](const ON_2dPoint& tip) { return std::pair{ON_2fPoint{origin}, ON_2fPoint{tip}}; }) : std::nullopt;
    });
    std::ranges::for_each(segment, [&](const auto& endpoints) {
        const auto& [from, to] = endpoints;
        const auto lead = [&](const ON_Color& color, double thickness) {
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, look.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
        };
        std::ranges::for_each(painted(look.halo, spread > 0.0 ? 1.0 : 0.0), [&](const ON_Color& halo) { lead(halo, width + 2.0 * spread); });
        lead(rim, width);
    });
}

auto draw_caption(const Lens& lens, const Rows& rows, const std::optional<double>& ruler, double baseline, const Look& look, const ON_Color& ink, const View& view, CRhinoDisplayPipeline& pipeline)
    -> void {
    const rhino_style& style = look.row;
    const auto run = ruler.and_then([&](double length) -> std::optional<Run> {
        const auto measure_length = [&] {
            const ON_wString text = format(rows,
                rhino_format{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}},
                length,
                document_of(view));
            return measure(std::array{Word{.text = text, .font = style.font}}, rows, style, look.font_size, look.dpi);
        };
        return look.font_size > 0.0 ? std::optional{measure_length()} : std::nullopt;
    });
    const auto placement = run.and_then([&](const Run& written) -> std::optional<Anchor> {
        const ON_2dVector offset{-0.5 * (written.max.x + written.min.x), baseline - (3.0 * look.dpi) - written.max.y};
        auto anchor = anchor_of(written, lens.at + offset, 0.0, style, look.dpi);
        return lens.holds(anchor.box, (look.halo_width + look.width) * look.dpi) ? std::optional{std::move(anchor)} : std::nullopt;
    });
    std::ranges::for_each(placement, [&](const Anchor& placed) {
        Look caption = look;
        caption.ink = ink;
        caption.fill = look.halo;
        caption.width = 0.0;
        label(pipeline, *run, placed, caption, false, std::nullopt);
    });
}

}

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const Lens lens = lens_of(reader.rows(), inset, candidate);
    const auto captured = look.opacity > 0.0 ? capture_of(reader, inset, candidate, lens, pipeline) : std::nullopt;
    std::ranges::for_each(captured, [&](const Inset_image& image) {
        const bool modeled = image.scale.has_value();
        const double zoom = modeled ? 1.0 : candidate.zoom;
        const auto ruler = image.annotations == inset_annotations_none ? image.scale.transform([&lens](double scale) { return ruler_length(lens.radius, scale); }) : std::nullopt;
        const double baseline = lens.radius * 0.6;
        const ON_Color ink = visible(look.ink) ? look.ink : look.stroke;
        const ON_Color rim = visible(look.stroke) ? look.stroke : ink;
        const Inset_uniforms uniforms{
            .ink = rgba(ink),
            .rim = rgba(rim),
            .halo = rgba(look.halo),
            .wash = rgba(look.fill),
            .center = modeled ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(image.bottom_up ? 1.0 - inset.sample.y : inset.sample.y)},
            .texel =
                {static_cast<float>(1.0 / (static_cast<double>(image.texture.width) * zoom)), static_cast<float>((image.bottom_up ? -1.0 : 1.0) / (static_cast<double>(image.texture.height) * zoom))},
            .radius = static_cast<float>(lens.radius),
            .width = pixel_length(look, look.width),
            .spread = pixel_length(look, look.halo_width),
            .opacity = static_cast<float>(look.opacity),
            .nearest = inset.filter == rhino_inset_filter_nearest || (inset.filter == rhino_inset_filter_automatic && zoom > 1.0) ? 1U : 0U,
            .ruler = ruler.transform([&image](double length) { return static_cast<float>(0.5 * length * *image.scale); }).value_or(0.0F),
            .baseline = static_cast<float>(baseline),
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
        draw_leader(lens, candidate, look, rim, pipeline);
        const auto ready = render_pass_of(state, pipeline).and_then([](const Render_pass& pass) static { return pass.bound(Fragment::magnified); });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            constexpr std::uint32_t unclipped{};
            image.outline != nil ? [encoder setFragmentBuffer:image.outline offset:0U atIndex:1U] : [encoder setFragmentBytes:&unclipped length:sizeof(unclipped) atIndex:1U];
            [encoder setFragmentTexture:image.texture atIndex:0U];
            [encoder setFragmentTexture:image.overlay atIndex:1U];
            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
            draw_surface(encoder, {corner(-1.0, -1.0), corner(1.0, -1.0), corner(-1.0, 1.0), corner(1.0, 1.0)});
            draw_caption(lens, reader.rows(), ruler, baseline, look, ink, view, pipeline);
        });
    });
}

}
