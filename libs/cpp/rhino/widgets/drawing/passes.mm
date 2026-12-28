#include "passes.hxx"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/boundary.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/passes.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/shapes.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "styles.hxx"
#include "uniforms.hxx"
#include "views.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Redraw {
    std::reference_wrapper<CRhinoView> window;
    Animation_request request;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shaders_on(Scene& state, id<MTLDevice> device) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error> {
    const bool ready = state.shaders && state.shaders->pipelines().device() == device;
    return ready ? std::expected<std::shared_ptr<Shaders>, values::Rhino_error>{state.shaders} : Shaders::open(device).transform([&state](std::shared_ptr<Shaders> opened) {
        state.shaders = std::move(opened);
        return state.shaders;
    });
}

}

// --- [LIBRARY]

Shaders::Shaders(id<MTLDevice> device, std::array<id<MTLFunction>, magic_enum::enum_count<Entry>()> functions)
    : functions_{functions}, pipelines_{device} {}

auto Shaders::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error> {
    return viewport::library_of(device).and_then([device](id<MTLLibrary> library) {
        const auto load = [library](Entry entry) {
            const std::string_view name = magic_enum::enum_name(entry);
            NSString* const symbol = [[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSASCIIStringEncoding];
            return symbol != nil ? [library newFunctionWithName:symbol constantValues:[MTLFunctionConstantValues new] error:nil] : nil;
        };
        const auto functions = std::apply([&load](auto... entries) { return std::array<id<MTLFunction>, sizeof...(entries)>{load(entries)...}; }, magic_enum::enum_values<Entry>());
        return require(std::ranges::none_of(functions, [](id<MTLFunction> function) static { return function == nil; }), values::Rhino_error::missing).transform([&] {
            return std::shared_ptr<Shaders>{new Shaders{device, functions}};
        });
    });
}

auto Shaders::at(Entry entry) const -> id<MTLFunction> { return functions_[std::to_underlying(entry)]; }

auto Shaders::stroke(MTLBlendFactor destination, bool projected) const -> viewport::Stage {
    return {.vertex = at(projected ? Entry::rhino_widget_path_vertex : Entry::rhino_widget_stroke_vertex), .fragment = at(Entry::rhino_widget_stroke_fragment), .destination = destination};
}

auto Shaders::burst() const -> viewport::Stage {
    return {.vertex = at(Entry::rhino_widget_burst_vertex), .fragment = at(Entry::rhino_widget_burst_fragment), .topology = MTLPrimitiveTopologyClassPoint};
}

auto Shaders::surface(id<MTLFunction> fragment) const -> viewport::Stage { return {.vertex = at(Entry::rhino_widget_surface_vertex), .fragment = fragment}; }

auto Shaders::letters() const -> viewport::Stage { return surface(at(Entry::rhino_widget_letters_fragment)); }

auto Shaders::inset() const -> viewport::Stage { return surface(at(Entry::rhino_widget_inset_fragment)); }

auto Shaders::picture(bool flat, bool sectioned) const -> viewport::Stage {
    return {
        .vertex = at(flat ? Entry::imaging_present_placed_vertex : Entry::imaging_present_projected_vertex),
        .fragment = at(sectioned ? Entry::imaging_present_sectioned_fragment : Entry::imaging_present_fragment)
    };
}

// --- [PASSES]

auto draw_shaded(const Draw_pass& target, const std::function<std::expected<void, values::Rhino_error>(Shaders&, const viewport::Pass&)>& draw) -> std::expected<void, values::Rhino_error> {
    return viewport::draw_in_pass(target.pipeline, [&](const viewport::Pass& pass) {
        return shaders_on(target.scene, pass.encoder.device).and_then([&](const std::shared_ptr<Shaders>& shaders) {
            const std::array stages{
                shaders->stroke(MTLBlendFactorOneMinusSourceAlpha), shaders->stroke(MTLBlendFactorOneMinusSourceAlpha, true), shaders->burst(), shaders->inset(), shaders->letters()
            };
            shaders->pipelines().prepare(pass.format, stages);
            return draw(*shaders, pass);
        });
    });
}

auto draw_surface(id<MTLRenderCommandEncoder> encoder, MTLPrimitiveType type, std::span<const rhino_widget_surface_corner> vertices) -> std::expected<void, values::Rhino_error> {
    return viewport::bind_bytes(encoder, std::as_bytes(vertices), MTLRenderStageVertex, 0U).transform([&] { [encoder drawPrimitives:type vertexStart:0U vertexCount:vertices.size()]; });
}

// --- [SHADER_VALUES]

auto packed(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto packed(const ON_Xform& to_clip) -> packed_float4x4 {
    const auto column = [&to_clip](const ON_4dPoint& axis) {
        const simd_float4 at = clipped(to_clip * axis);
        return packed_float4{at.x, at.y, at.z, at.w};
    };
    return {.rows = {column(ON_4dPoint{1.0, 0.0, 0.0, 0.0}), column(ON_4dPoint{0.0, 1.0, 0.0, 0.0}), column(ON_4dPoint{0.0, 0.0, 1.0, 0.0}), column(ON_4dPoint{0.0, 0.0, 0.0, 1.0})}};
}

auto rgba(const ON_Color& color) -> simd_float4 {
    const CColorVec channels{color};
    return simd_float4{channels.x, channels.y, channels.z, 1.0F} * channels.w;
}

auto clipped(const ON_4dPoint& transformed) -> simd_float4 {
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2 {
    const ON_4iRect& port = view.drawn;
    return {
        static_cast<float>(2.0 * (at.x - port.left) / (static_cast<double>(port.right) - port.left) - 1.0),
        static_cast<float>(2.0 * (at.y - port.bottom) / (static_cast<double>(port.top) - port.bottom) - 1.0)
    };
}

namespace {

auto paint_all(std::ranges::input_range auto&& entries, auto paint) -> std::expected<void, values::Rhino_error> {
    return std::ranges::fold_left(entries, all<values::Rhino_error>(), [&](std::expected<void, values::Rhino_error> prior, auto&& entry) {
        const auto drawn = values::pooled_catch(values::outcome_of, [&] { return std::invoke(paint, entry); });
        return prior ? drawn : prior;
    });
}

auto with_depth(CRhinoDisplayPipeline& pipeline, viewport::Depth_test::Shown pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    const EDepthMode mode = pipeline.DepthMode();
    pipeline.PushDepthTesting(pass == viewport::Depth_test::Shown::before);
    const boost::scope::scope_exit popped{[&pipeline, mode] noexcept {
        pipeline.SetDepthMode(mode);
        pipeline.PopDepthTesting();
    }};
    pipeline.SetDepthMode(pass == viewport::Depth_test::Shown::always ? DM_ALWAYS_IN_FRONT : DM_NEUTRAL);
    const auto above = [&] {
        const auto engine = borrowed(pass == viewport::Depth_test::Shown::always ? pipeline.Engine() : nullptr);
        const auto enabled = engine
                                 .transform([split = viewport::drawn_viewport_of(pipeline)](const CRhinoDisplayEngine& target) {
                                     const auto& planes = target.ClippingPlanes();
                                     const auto on = [&](int index) { return planes[index].m_bEnabled && planes[index].m_plane_id != split; };
                                     return std::views::indices(planes.Count()) | std::views::filter(on) | std::ranges::to<std::vector>();
                                 })
                                 .value_or(std::vector<int>{});
        const boost::scope::scope_exit clipped{[&] noexcept { std::ranges::for_each(enabled, [&](int index) { engine->EnableClipPlanes(true, index); }); }};
        std::ranges::for_each(enabled, [&](int index) { engine->EnableClipPlanes(false, index); });
        pipeline.PushDepthWriting(false);
        const boost::scope::scope_exit written{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
        return std::invoke(drawn);
    };
    return pass == viewport::Depth_test::Shown::before ? std::invoke(drawn) : above();
}

}

struct Drawing {
    Draw_pass target;
    std::reference_wrapper<Evaluation> evaluation;
    Clock::time_point at;
    std::span<const double> hidden_dash;
    std::optional<Resolved_style> batch{};

    auto draw(std::ranges::forward_range auto&& members, const List_snapshot& list) -> std::expected<void, values::Rhino_error> {
        const auto draw_on_host = [&] {
            const auto painted = paint_all(members, [&](const Staged& part) { return draw_part(Reader{list, evaluation, part.part}, part.style); });
            const auto points = values::pooled_catch(values::outcome_of, [this] {
                flush();
                return all<values::Rhino_error>();
            });
            return painted ? points : painted;
        };
        evaluation.get().points.clear();
        return std::ranges::empty(members) ? all<values::Rhino_error>() : with_depth(target.pipeline, target.shown, draw_on_host);
    }

private:
    auto flush() -> void { std::ranges::for_each(std::exchange(batch, std::nullopt), std::bind_front(&Drawing::paint_points, this)); }

    auto draw_part(const Reader& reader, const Resolved_style& resolved) -> std::expected<void, values::Rhino_error> {
        const std::uint32_t style = reader.row().style;
        const rhino_style& row = style_of(reader, style);
        const auto obscured = [&] {
            Resolved_style occluded = fade(resolved, row.occluded_opacity);
            occluded.fill = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray) ? with_opacity(resolved.fill, 0.0) : resolved.fill;
            occluded.halo_width = 0.0;
            occluded.dash = Dash{.lengths = reader.rows().dash_of(row.occluded_dash).value_or(hidden_dash)};
            return draw_primitives(reader, occluded);
        };
        const auto stacked = [&] {
            const Interaction& interaction = reader.list().interaction;
            const auto ghost = interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{fade(resolved, row.ghosted_opacity)} : std::nullopt;
            const auto focused = interaction.focused == reader.part() ? std::optional{resolved_style_of(reader, style, rhino_style_state_focused, at)} : std::nullopt;
            const auto departed = ghost.transform([&](const Resolved_style& outline) { return draw_primitives(reader.at(Source::initial), outline); }).value_or(all<values::Rhino_error>());
            const auto outlined = focused.transform([&](const Resolved_style& ink) { return draw_primitives(reader, ink); }).value_or(all<values::Rhino_error>());
            const auto painted = draw_primitives(reader, resolved, true);
            return !departed ? departed : !outlined ? outlined : painted;
        };
        return target.shown == viewport::Depth_test::Shown::behind ? obscured() : stacked();
    }

    auto draw_primitives(const Reader& reader, const Resolved_style& resolved, bool live = false) -> std::expected<void, values::Rhino_error> {
        const Part_facts& facts = reader.rows().facts[reader.part()];
        const Part_frame& frame = reader.source() == Source::initial ? evaluation.get().ghost : reader.placement().frame;
        CRhinoDisplayPipeline& pipeline = target.pipeline;
        Draw_pass pass = target;
        pass.live = live ? target.live : std::nullopt;
        const auto draw_strokes = [&](std::uint32_t copy) {
            flush();
            pipeline.PushModelTransform(pipeline.ModelTransform() * frame.placed(copy));
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            const auto visible = [&](std::uint32_t index) {
                return target.shown != viewport::Depth_test::Shown::behind || !is_shape<rhino_field, rhino_burst, rhino_inset, rhino_picture>(reader.rows().primitives[index]);
            };
            const auto paint = [&](std::uint32_t primitive) {
                const auto submitted = widgets::draw(pass, reader, primitive, copy, resolved);
                return is_shape<rhino_inset>(reader.rows().primitives[primitive]) ? submitted : all<values::Rhino_error>();
            };
            const auto strokes = facts.strokes_on(copy);
            const auto face_only = [&](std::uint32_t index) {
                return as<rhino_geometry_primitive>(reader.rows().primitives[index])
                    .transform([](const rhino_geometry_primitive& geometry) static { return geometry.display == rhino_geometry_display_faces; })
                    .value_or(false);
            };
            const auto planes = [&] {
                const ON_Xform camera = target.view.get().projection.camera * pipeline.ModelTransform();
                const auto distance = [&](std::uint32_t index) {
                    const ON_3dPoint point = camera * reader.cache(index).bounds.Center();
                    return Surface_depth{.distance = point.IsValid() ? point.z : 0.0, .primitive = index};
                };
                auto& ordered = evaluation.get().surface_order;
                ordered.clear();
                ordered.append_range(strokes | std::views::transform(distance));
                std::ranges::sort(ordered);
                return paint_all(ordered | std::views::transform(&Surface_depth::primitive), paint);
            };
            const double transparency = with_opacity(resolved.fill, resolved.opacity).FractionAlpha();
            return strokes.size() > 1U && transparency > 0.0 && transparency < 1.0 && std::ranges::all_of(strokes, face_only) ? planes() : paint_all(strokes | std::views::filter(visible), paint);
        };
        const auto copies = std::views::indices(reader.placement().copies);
        const auto pupil = [&] {
            Resolved_style center = resolved;
            center.fill = resolved.stroke;
            center.extent = 0.4 * resolved.extent;
            center.halo_width = 0.0;
            return center;
        };
        const auto gathered = [&](const Resolved_style& held) {
            std::ranges::for_each(copies, [&](std::uint32_t copy) {
                const ON_Xform transform = frame.placed(copy);
                std::ranges::for_each(facts.points, [&](std::uint32_t primitive) { gather(held, transform * reader.cache(primitive).anchor); });
            });
        };
        const auto center = !facts.points.empty() && faces_eye(reader) ? std::optional{pupil()} : std::nullopt;
        const auto laid = paint_all(copies | std::views::filter([&facts](std::uint32_t copy) { return !facts.strokes_on(copy).empty(); }), draw_strokes);
        gathered(resolved);
        std::ranges::for_each(center, gathered);
        return laid;
    }

    auto paint_points(const Resolved_style& resolved) const -> void {
        std::vector<ON_3dPoint>& points = evaluation.get().points;
        const boost::scope::scope_exit clear{[&points] noexcept { points.clear(); }};
        widgets::draw(target.pipeline, std::span<const ON_3dPoint>{points}, resolved);
    }

    auto gather(const Resolved_style& resolved, const ON_3dPoint& point) -> void {
        const auto colors = [](const Resolved_style& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Resolved_style& held) static {
            return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi, static_cast<double>(held.row.get().point_rotation)};
        };
        const auto same = [&](const Resolved_style& batched) {
            return batched.row.get().point_style == resolved.row.get().point_style && colors(batched) == colors(resolved) && identical(sizes(batched), sizes(resolved));
        };
        const auto ended = batch.and_then([&](const Resolved_style& batched) { return same(batched) ? std::nullopt : std::optional{batched}; });
        std::ranges::for_each(ended, std::bind_front(&Drawing::paint_points, this));
        batch = resolved;
        evaluation.get().points.push_back(point);
    }
};

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const viewport::Depth_test::Shown> {
    static constexpr auto order = magic_enum::enum_values<viewport::Depth_test::Shown>();
    const auto from = [](viewport::Depth_test::Shown first, std::size_t count) static { return std::span<const viewport::Depth_test::Shown>{order}.subspan(std::to_underlying(first), count); };
    const bool overlay = magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay);
    const bool visible = magic_enum::enum_flags_test(row.flags, rhino_style_flags_visible);
    const bool xray = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray);
    const bool front = overlay || (!visible && !xray && (always_in_front || row.occluded_opacity >= 1.0));
    return front                                    ? from(viewport::Depth_test::Shown::always, 1U)
           : !visible && row.occluded_opacity > 0.0 ? from(viewport::Depth_test::Shown::behind, 2U)
                                                    : from(viewport::Depth_test::Shown::before, 1U);
}

namespace {

auto paint_parts(Scene& state,
    const List_snapshot& list,
    Evaluation& evaluation,
    const View& view,
    Clock::time_point at,
    CRhinoDisplayPipeline& pipeline,
    std::ranges::input_range auto&& parts,
    const Selection& selection,
    std::optional<const List&> live = std::nullopt) -> std::expected<void, values::Rhino_error> {
    const bool in_front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    const auto reader_of = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    const auto selected = [&](const Reader& reader) { return is_selected(reader, selection); };
    evaluation.staged.assign_range(parts | std::views::transform(reader_of) | std::views::filter(selected) | std::views::transform([&](const Reader& reader) {
        return Staged{
            .style = resolved_style_of(reader, at),
            .passes = passes_of(in_front, style_of(reader, reader.row().style)),
            .part = reader.part(),
            .layer = reader.rows().facts[reader.part()].picture            ? Layer_order::pictures
                     : reader.row().input.kind == rhino_input_kind_passive ? Layer_order::passive
                                                                           : Layer_order::active
        };
    }));
    const auto members_of = [&](viewport::Depth_test::Shown pass) {
        const auto in = [pass, &evaluation](Layer_order layer) {
            return evaluation.staged | std::views::filter([pass, layer](const Staged& staged) { return staged.layer == layer && std::ranges::contains(staged.passes, pass); });
        };
        return std::views::concat(in(Layer_order::pictures), in(Layer_order::passive), in(Layer_order::active));
    };
    const auto stipple = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
    const std::array hidden_dash{static_cast<double>(std::countl_one(stipple)), static_cast<double>(std::countr_zero(stipple))};
    return paint_all(magic_enum::enum_values<viewport::Depth_test::Shown>(), [&](viewport::Depth_test::Shown pass) {
        return Drawing{.target = {.scene = state, .view = view, .pipeline = pipeline, .shown = pass, .live = live}, .evaluation = evaluation, .at = at, .hidden_dash = hidden_dash}.draw(
            members_of(pass), list);
    });
}

auto paint_departures(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, const View& view, Clock::time_point at) -> std::expected<void, values::Rhino_error> {
    const Selection whole{.inputs = selection.inputs, .depth = selection.depth, .responsive = selection.responsive};
    const auto departing = [&](Departure& departure) {
        return departure.shown_in(view)
            .transform([&](Evaluation& held) { return paint_parts(state, *held.published, held, view, at, pipeline, departure.parts, whole); })
            .value_or(all<values::Rhino_error>());
    };
    return paint_all(list.departures, departing);
}

auto next_redraw(const Scene& state, const List& list, const Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline) -> std::optional<Redraw> {
    const Frame& frame = *evaluation.frame;
    const bool continues = !evaluation.complete && (is_animating(list, evaluation, frame.at) || !list.departures.empty());
    const auto animated = continues ? borrowed(pipeline.GetRhinoView()) : std::nullopt;
    return animated.and_then([&](CRhinoView& window) {
        const auto hint = viewport::active_viewport_of(pipeline).and_then([&](const CRhinoViewport& port) { return redraw_hint(state, list, port); });
        const Animation_request next{.parent = window.RuntimeSerialNumber(), .frame = frame.serial, .hint = hint.value_or(CRhinoView::regenerate_display_hint)};
        const auto covers = [&next](const Animation_request& prior) {
            return prior.parent == next.parent && prior.frame == next.frame && (prior.hint == next.hint || next.hint != CRhinoView::regenerate_display_hint);
        };
        return state.animated.transform(covers).value_or(false) ? std::nullopt : std::optional{Redraw{.window = window, .request = next}};
    });
}

}

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return list.read(now, [&] {
        const bool output = viewport::output_pass(pipeline);
        const bool transient = selection.parts || selection.preview || pipeline.InQuickDrawSurface() || pipeline.IsCloned() || (output && !pipeline.RequiresCompleteDraw());
        const auto scratch = transient ? std::optional{list.reading(now)} : std::nullopt;
        const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
        const bool withheld = output && std::ranges::none_of(list.rows->parts, outputs);
        const auto prepared = hidden || withheld ? std::nullopt : prepare_frame(list, pipeline, now);
        return prepared
            .transform([&](Evaluation& evaluation) {
                sight(list, evaluation, pipeline);
                const Frame& frame = *evaluation.frame;
                declutter(state, list, evaluation, pipeline);
                const bool interactive = !output && !transient && list.read_depth() == 1U;
                const auto departures = [&] {
                    std::erase_if(list.departures, [at = frame.at](const Departure& held) { return held.until <= at; });
                    return paint_departures(list, state, pipeline, selection, evaluation.view, frame.at);
                };
                const auto departed = interactive ? departures() : all<values::Rhino_error>();
                const auto painted =
                    paint_parts(state, list, evaluation, evaluation.view, frame.at, pipeline, indices_of(parts_of(list, selection)), selection, borrowed(interactive || output ? &list : nullptr));
                const auto result = departed ? painted : departed;
                const auto left_out = [&](std::uint32_t primitive) { return !is_selected(Reader{list, evaluation, list.rows->owners[primitive]}, {}); };
                std::ranges::for_each((interactive || output ? std::span<const std::uint32_t>{list.rows->pictures} : std::span<const std::uint32_t>{}) | std::views::filter(left_out),
                    [&](std::uint32_t primitive) { leave_out_picture(Reader{list, evaluation, list.rows->owners[primitive]}, primitive, list, pipeline); });
                with_depth(pipeline, viewport::Depth_test::Shown::always, [&] { draw_labels(list, evaluation, {.scene = state, .view = evaluation.view, .pipeline = pipeline}, selection, frame.at); });
                const bool current = interactive && list.registration.active();
                const auto shown = current ? result.transform([&] { publish(list, evaluation); }) : result;
                const auto animation = current ? next_redraw(state, list, evaluation, pipeline) : std::nullopt;
                std::ranges::for_each(animation, [&state](const Redraw& next) {
                    state.animated = next.request;
                    next.window.get().Redraw(next.request.hint);
                });
                return shown;
            })
            .value_or(all<values::Rhino_error>());
    });
}

}
