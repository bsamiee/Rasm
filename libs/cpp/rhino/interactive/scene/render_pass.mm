#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pass : std::uint8_t {
    occluded,
    tested,
    front,
    cell,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Layered {
    Reader reader;
    std::array<bool, magic_enum::enum_count<Pass>()> passes;
};

struct Layer {
    Reader reader;
    ON_Xform placed;
    Look look;
};

struct Cell {
    ON_SHA1_Hash digest;
    ON_Viewport projection;
    std::vector<Reader> parts;
};

struct Cell_frame {
    unsigned int pipeline;
    unsigned int detached;
    unsigned int host;

    static auto resolve(const CRhinoDisplayPipeline& pipeline, unsigned int serial) -> unsigned int {
        return composed && composed->detached == serial && composed->pipeline == pipeline.RuntimeSerialNumber() ? composed->host : serial;
    }

    static auto preserve(const CRhinoDisplayPipeline& pipeline) {
        const auto before = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
        const auto enclosing = resolve(pipeline, before);
        // A detached draw advances the SDK serial inside the enclosing host frame.
        return boost::scope::make_scope_exit([id = pipeline.RuntimeSerialNumber(), before, enclosing] noexcept {
            const auto after = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
            composed = after != before ? std::optional{Cell_frame{.pipeline = id, .detached = after, .host = enclosing}} : composed;
        });
    }

private:
    static thread_local std::optional<Cell_frame> composed;
};

constinit thread_local std::optional<Cell_frame> Cell_frame::composed{};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASSES]

auto paint_all(std::ranges::input_range auto&& entries, auto paint) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(entries, std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> prior, const auto& entry) {
        const auto drawn = pooled_catch(outcome_of, [&] { return std::invoke(paint, entry); });
        return prior ? drawn : prior;
    });
}

auto passes_of(const rasm_rhino_part& part, bool always_in_front, double occluded_opacity) noexcept -> std::array<bool, magic_enum::enum_count<Pass>()> {
    const bool projected = part.frame_kind == rasm_rhino_frame_kind_screen && part.projection.count != 0U;
    const bool front = always_in_front || is_flat(part) || occluded_opacity >= 1.0;
    return projected ? std::array{false, false, false, true} : std::array{!front && occluded_opacity > 0.0, !front, front, false};
}

auto with_depth(CRhinoDisplayPipeline& pipeline, Pass pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    const bool projected = pass == Pass::cell;
    pipeline.PushDepthTesting(pass == Pass::tested || projected);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
    const auto overridden = [&] {
        const EDepthMode mode = pipeline.DepthMode();
        const bool clipping = pipeline.EnableClippingPlanes(false);
        pipeline.PushDepthWriting(projected || pass == Pass::front);
        pipeline.SetDepthMode(projected ? DM_NEUTRAL : DM_ALWAYS_IN_FRONT);
        const boost::scope::scope_exit restored{[&pipeline, mode, clipping] noexcept {
            pipeline.SetDepthMode(mode);
            pipeline.PopDepthWriting();
            pipeline.EnableClippingPlanes(clipping);
        }};
        return std::invoke(drawn);
    };
    return pass == Pass::tested ? std::invoke(drawn) : overridden();
}

auto projected(CRhinoDisplayPipeline& pipeline, const ON_Viewport& projection, viewport::Depth_buffer depth, std::invocable auto drawn) -> std::expected<void, Refusal> {
    return viewport::push(pipeline, {.projection = projection, .depth = depth}).and_then([&](const auto& pushed) {
        boost::scope::scope_exit rollback{std::bind_front(viewport::restore, std::ref(pipeline), std::cref(pushed))};
        const auto rendered = std::invoke(drawn);
        rollback.set_active(false);
        const auto restored = viewport::restore(pipeline, pushed);
        return rendered ? restored : rendered;
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Paint>
class Cell_pipeline final : public CRhinoDisplayPipeline {
public:
    // --- [LIFETIME]

    Cell_pipeline(CRhinoViewport& viewport, CRhinoDisplayEngine& source, Paint paint)
        : CRhinoDisplayPipeline{viewport}, source_{source}, paint_{std::move(paint)} {}

    // --- [FRAME]

    auto SetupLighting() -> bool override {
        return borrowed(Engine())
            .transform([&](CRhinoDisplayEngine& engine) {
                engine.ClearLights();
                const CRhinoDisplayEngine& source = source_;
                auto lights = std::views::indices(source.LightCount()) | std::views::transform([&](int index) { return borrowed(source.GetLight(index)); }) | std::views::join;
                std::ranges::for_each(lights, [&](const ON_Light& light) { engine.AddLight(light); });
                return true;
            })
            .value_or(false);
    }

    auto DrawMiddleground() -> bool override { return std::invoke(paint_, *this); }

    auto DrawForeground() -> bool override { return true; }

    auto DrawOverlays() -> void override {}

protected:
    auto EngineClass() -> const ON_ClassId* override { return source_.get().ClassId(); }

private:
    std::reference_wrapper<CRhinoDisplayEngine> source_;
    Paint paint_;
};

template <typename Paint>
Cell_pipeline(CRhinoViewport&, CRhinoDisplayEngine&, Paint) -> Cell_pipeline<Paint>;

auto draw_offscreen_cell(CRhinoDisplayPipeline& host, ON_Viewport projection, const ON_4iRect& port, std::invocable<CRhinoDisplayPipeline&, const ON_4iRect&> auto paint)
    -> std::expected<void, Refusal> {
    const ON_4iRect local{0, 0, port.Width(), port.Height()};
    CRhinoViewport viewport;
    const auto render = [&](CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes) -> std::expected<void, Refusal> {
        CRhinoDib pixels;
        const auto capture = [&](CRhinoDisplayPipeline& pipeline) {
            pipeline.SetModelTransform(host.ModelTransform());
            const auto serial = CRhinoDoc::RuntimeSerialNumber(host.GeometrySource());
            auto* const original = pipeline.SetGeometrySource(CRhinoDoc::FromRuntimeSerialNumber(serial));
            const boost::scope::scope_exit restore{[&] noexcept { pipeline.SetGeometrySource(original); }};
            return projected(pipeline, projection, viewport::Depth_buffer::unchanged, [&] { return std::invoke(paint, pipeline, local); }) && pipeline.CopyBackBufferTo(pixels);
        };
        Cell_pipeline detached{viewport, engine, capture};
        CDisplayPipelineAttributes transparent{attributes};
        transparent.SetRealtimeDisplayId(ON_nil_uuid);
        transparent.m_eFillMode = FBFM_TRANSPARENT;
        transparent.m_bUseDocumentGrid = transparent.m_bDrawGrid = transparent.m_bDrawAxes = transparent.m_bDrawWorldAxes = false;
        detached.SetFrameSize(local.Width(), local.Height());
        engine.FlushAll();
        const auto preserve_frame = Cell_frame::preserve(host);
        const bool rendered = detached.DrawFrameBuffer(transparent, projection, true, false, 0U);
        return require(rendered && pixels.IsAllocated(), Refusal::declined).transform([&] { with_depth(host, Pass::occluded, [&] { host.DrawBitmap(pixels, port.left, port.top); }); });
    };
    return require(
        local.Width() > 0 && local.Height() > 0 && projection.SetScreenPort(local.left, local.right, local.bottom, local.top, 0, 1) && viewport.SetVP(projection, false, false), Refusal::invalid)
        .and_then([&] { return build_from(render, present(host.Engine(), Refusal::declined), present(host.DisplayAttrs(), Refusal::declined)); });
}

auto animated_window(const List& list, const Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline) -> std::optional<CRhinoView&> {
    const Frame& frame = *evaluation.frame;
    const bool continues = !evaluation.complete && evaluation.redraw_frame != frame.serial && is_animating(list, evaluation, frame.at);
    return continues ? borrowed(pipeline.GetRhinoView()) : std::nullopt;
}

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(List& list [[clang::lifetimebound]],
        State& state [[clang::lifetimebound]],
        Evaluation& evaluation [[clang::lifetimebound]],
        CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
        std::optional<ON_4iRect> port,
        Pass pass)
        : list_{list}, state_{state}, evaluation_{evaluation}, pipeline_{pipeline}, port_{port}, pass_{pass} {}

private:
    std::reference_wrapper<List> list_;
    std::reference_wrapper<State> state_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline_;
    std::optional<ON_4iRect> port_;
    Pass pass_;

public:
    // --- [PARTS]

    auto draw(std::span<const Layered> layers) -> std::expected<void, Refusal> {
        auto members = layers | std::views::filter([this](const Layered& layer) { return layer.passes[std::to_underlying(pass_)]; }) | std::views::transform(&Layered::reader);
        const auto draw_on_host = [&] {
            const auto alike = [this](const Reader& left, const Reader& right) { return port_.has_value() && is_flat(left.row()) == is_flat(right.row()); };
            const auto draw_run = [this](
                                      const auto& run) { return port_ && is_flat((*run.begin()).row()) ? draw_flat(run) : paint_all(run, [this](const Reader& reader) { return draw_part(reader); }); };
            const auto result = port_ ? paint_all(members | std::views::chunk_by(alike), draw_run) : paint_all(members, [this](const Reader& reader) { return draw_part(reader); });
            flush();
            return result;
        };
        evaluation_.get().points.clear();
        return std::ranges::empty(members) ? std::expected<void, Refusal>{} : pass_ == Pass::cell ? draw_cells(members, *port_) : with_depth(pipeline_, pass_, draw_on_host);
    }

private:
    auto draw_cells(std::ranges::input_range auto&& members, const ON_4iRect& port) -> std::expected<void, Refusal> {
        const View& host = evaluation_.get().frame->view;
        std::vector<Cell> cells;
        std::ranges::for_each(members, [&](const Reader& reader) {
            const ON_Viewport projection = projection_of(reader, host.port, port);
            const ON_SHA1_Hash digest = projection.ViewProjectionContentHash();
            const auto found = std::ranges::find(cells, digest, &Cell::digest);
            Cell& cell = found == cells.end() ? cells.emplace_back(digest, projection, std::vector<Reader>{}) : *found;
            cell.parts.push_back(reader);
        });
        return paint_all(cells, [&](const Cell& cell) { return draw_cell(cell, port); });
    }

    auto draw_cell(const Cell& cell, const ON_4iRect& port) -> std::expected<void, Refusal> {
        CRhinoDisplayPipeline& host = pipeline_;
        const auto belongs = [&](const Candidate& candidate) { return std::ranges::contains(cell.parts, candidate.part, &Reader::part); };
        const auto paint = [&](CRhinoDisplayPipeline& pipeline, const ON_4iRect& local) {
            const auto previous = std::exchange(pipeline_, std::ref(pipeline));
            const boost::scope::scope_exit restore{[&] noexcept { pipeline_ = previous; }};
            return view_of(pipeline)
                .transform([&](const View& view) {
                    const View_canvas canvas{.prefix = ON_Xform::IdentityTransformation, .device = view.device, .view = view};
                    const auto draw_member = [&](const Reader& reader) {
                        draw_at(reader, canvas, local);
                        flush();
                    };
                    with_depth(pipeline, Pass::cell, [&] { std::ranges::for_each(cell.parts, draw_member); });
                    const ON_3dVector shift{static_cast<double>(port.left - local.left), static_cast<double>(port.top - local.top), 0.0};
                    auto moved = evaluation_.get().candidates | std::views::filter([&](const Candidate& candidate) { return shift.IsNotZero() && belongs(candidate); });
                    std::ranges::for_each(moved, [&](Candidate& candidate) {
                        candidate.anchor.at += ON_2dVector{shift};
                        candidate.anchor.box.Transform(ON_Xform::TranslationTransformation(shift));
                    });
                    return std::expected<void, Refusal>{};
                })
                .value_or(std::expected<void, Refusal>{std::unexpect, Refusal::invalid});
        };
        const auto result = pooled_catch(outcome_of, [&] {
            return projected(host, cell.projection, viewport::Depth_buffer::clear_and_restore, [&] { return paint(host, port); }).or_else([&](Refusal reason) -> std::expected<void, Refusal> {
                return reason == Refusal::unsupported ? draw_offscreen_cell(host, cell.projection, port, paint) : std::unexpected{reason};
            });
        });
        return result.or_else([&](Refusal reason) -> std::expected<void, Refusal> {
            std::erase_if(evaluation_.get().candidates, belongs);
            return std::unexpected{reason};
        });
    }

    auto draw_part(const Reader& reader) -> std::expected<void, Refusal> {
        const View& view = evaluation_.get().frame->view;
        draw_at(reader, View_canvas{.prefix = ON_Xform::IdentityTransformation, .device = view.device, .view = view});
        return {};
    }

    auto draw_flat(std::ranges::input_range auto&& run) -> std::expected<void, Refusal> {
        const Evaluation& evaluation = evaluation_.get();
        CRhinoDisplayPipeline& pipeline = pipeline_;
        flush();
        return projected(pipeline, projection_of(*run.begin(), evaluation.frame->view.port, *port_), viewport::Depth_buffer::unchanged, [&] {
            return view_of(pipeline)
                .transform([&](const View& seen) {
                    return paint_all(run, [&](const Reader& reader) -> std::expected<void, Refusal> {
                        const ON_Xform prefix = prefix_of(reader.row(), *port_, evaluation.dpi);
                        draw_at(reader, View_canvas{.prefix = prefix, .device = seen.device * prefix, .view = seen}, port_);
                        flush();
                        return {};
                    });
                })
                .value_or(std::expected<void, Refusal>{std::unexpect, Refusal::invalid});
        });
    }

    auto flush() -> void { std::ranges::for_each(std::exchange(batch_, std::nullopt), std::bind_front(&Drawing::paint_points, this)); }

    auto draw_at(const Reader& reader, const View_canvas& canvas, std::optional<ON_4iRect> port = std::nullopt) -> void {
        const rasm_rhino_part& part = reader.row();
        const rasm_rhino_style& row = style_of(reader, part.style);
        const ON_Xform placed = canvas.prefix * reader.placement().sized;
        const auto now = evaluation_.get().frame->at;
        const Look look = look_of(reader, now);
        const auto obscured = [&] {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            Look occluded = fade(look, row.occluded_opacity);
            occluded.dash_on = std::countl_one(dotted);
            occluded.dash_off = std::countr_zero(dotted);
            return std::array{std::optional{Layer{.reader = reader, .placed = placed, .look = occluded}}, std::optional<Layer>{}, std::optional<Layer>{}};
        };
        const auto stacked = [&] {
            const Reader initial = reader.at(Source::initial);
            const auto ghost = [&] { return Layer{.reader = initial, .placed = canvas.prefix * part_frame_of(initial, canvas.view), .look = fade(look, row.ghosted_opacity)}; };
            const auto focus = [&] { return Layer{.reader = reader, .placed = placed, .look = look_with(reader, part.style, rasm_rhino_style_state_focused, now)}; };
            return std::array{
                list_.get().interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{ghost()} : std::nullopt,
                list_.get().interaction.focused == reader.part() ? std::optional{focus()} : std::nullopt,
                std::optional{Layer{.reader = reader, .placed = placed, .look = look}},
            };
        };
        std::ranges::for_each(port, [&](const ON_4iRect& area) { add_candidates(reader, pipeline_.get(), canvas, area, now); });
        const auto layers = pass_ == Pass::occluded ? obscured() : stacked();
        std::ranges::for_each(layers | std::views::join, [&](const Layer& layer) { draw_primitives(layer, canvas.view); });
    }

    auto draw_primitives(const Layer& layer, const View& view) -> void {
        const auto& [reader, placed, look] = layer;
        const std::span<const Primitive> rows = list_.get().rows->primitives;
        const auto drawn = [&reader, rows](std::uint32_t copy, std::uint32_t primitive) {
            return rows[primitive].shape.visit(Overloaded{
                [copy, &reader](const rasm_rhino_label&) { return copy == 0U && reader.source() == Source::current; },
                [copy](const rasm_rhino_ruler&) { return copy == 0U; },
                [](const rasm_rhino_place&) { return false; },
                [](const auto&) { return true; },
            });
        };
        const auto draw_copy = [&](std::uint32_t copy) {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            const auto primitives = indices_of(reader.row().primitives);
            std::ranges::for_each(primitives, [&](std::uint32_t primitive) {
                std::ranges::for_each(as<rasm_rhino_place>(rows[primitive]), [&](const rasm_rhino_place& point) { gather(look, transform * place_of(reader, point)); });
            });
            const auto draw_strokes = [&](auto& drawable) {
                CRhinoDisplayPipeline& pipeline = pipeline_;
                pipeline.PushModelTransform(pipeline.ModelTransform() * transform);
                const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                std::ranges::for_each(drawable, [&](std::uint32_t primitive) { contain([&] { scene::draw(list_.get(), state_.get(), reader, primitive, look, view, pipeline); }); });
            };
            auto strokes = filled(primitives | std::views::filter(std::bind_front(drawn, copy)));
            std::ranges::for_each(strokes, draw_strokes);
        };
        std::ranges::for_each(std::views::indices(reader.placement().copies), draw_copy);
    }

    // --- [POINTS]

    auto paint_points(const Look& look) -> void {
        std::vector<ON_3dPoint>& points = evaluation_.get().points;
        scene::draw(pipeline_.get(), std::span<const ON_3dPoint>{points}, look);
        points.clear();
    }

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto colors = [](const Look& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Look& held) static { return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi}; };
        const auto same = [&](const Look& batched) { return batched.row.get().point_style == look.row.get().point_style && colors(batched) == colors(look) && identical(sizes(batched), sizes(look)); };
        const auto ended = batch_.and_then([&](const Look& batched) { return same(batched) ? std::nullopt : std::optional{batched}; });
        std::ranges::for_each(ended, std::bind_front(&Drawing::paint_points, this));
        batch_ = look;
        evaluation_.get().points.push_back(point);
    }

    std::optional<Look> batch_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_serial(const CRhinoDisplayPipeline& pipeline) -> unsigned int { return Cell_frame::resolve(pipeline, CRhinoDisplayPipeline::DrawFrameBufferSerialNumber()); }

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rasm_rhino_range {
    return selection.parts.value_or(rasm_rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rasm_rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool hosted = selection.port.has_value() || (part.frame_kind != rasm_rhino_frame_kind_screen && !facts.in_cell);
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    return !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden) && hosted && taken && answered && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == (style_of(reader, part.style).occluded_opacity > 0.0));
}

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, Refusal> {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden);
    const auto prepared = hidden ? std::nullopt : prepare_frame(list, pipeline, selection, now);
    return prepared
        .transform([&](Evaluation& evaluation) {
            const Frame& frame = *evaluation.frame;
            declutter(state, list, evaluation, pipeline);
            const bool in_front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
            const auto layers = indices_of(parts_of(list, selection))
                                | std::views::transform([&](std::uint32_t part) { return Reader{list, evaluation, part}; })
                                | std::views::filter([&selection](const Reader& reader) { return is_selected(reader, selection); })
                                | std::views::transform([in_front](const Reader& reader) {
                                      return Layered{.reader = reader, .passes = passes_of(reader.row(), in_front, style_of(reader, reader.row().style).occluded_opacity)};
                                  })
                                | std::ranges::to<std::vector>();
            const auto result = paint_all(magic_enum::enum_values<Pass>(), [&](Pass pass) { return Drawing{list, state, evaluation, pipeline, selection.port, pass}.draw(layers); });
            with_depth(pipeline, Pass::front, [&] { draw_labels(list, evaluation, pipeline, selection, frame.at); });
            std::ranges::for_each(animated_window(list, evaluation, pipeline), [&](CRhinoView& window) {
                evaluation.redraw_frame = frame.serial;
                window.Redraw();
            });
            return result;
        })
        .value_or(std::expected<void, Refusal>{});
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto _ = scene::draw(*list, *state, pipeline, selection, now).transform_error([](Refusal reason) static {
        os_log_error(OS_LOG_DEFAULT, "display list draw refused: %u", static_cast<unsigned int>(reason));
        return reason;
    });
}

auto draw_list(State& state, rasm_rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
