#include <RhinoSdkDisplayPipeline_GDI.h>
#include <benchmark/state.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/hosts.h"

namespace rasm::bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t pointer_count = 256U;

constexpr std::array<std::pair<ON::view_projection, std::array<double, 6>>, 2> frustums{
    std::pair{ON::perspective_view, std::array{-1.6, 1.6, -0.9, 0.9, 1.0, 400.0}},
    std::pair{ON::parallel_view, std::array{-80.0, 80.0, -45.0, 45.0, 1.0, 400.0}},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto screen_of(CRhinoViewport& viewport, Projection projection) -> std::optional<ON_Xform> {
    const auto& [kind, frustum] = frustums[std::to_underlying(projection)];
    const auto [left, right, bottom, top, near, far] = frustum;
    ON_Viewport projected;
    ON_Xform world_to_screen;
    const bool configured = projected.SetProjection(kind) && projected.SetCameraLocation(ON_3dPoint{45.0, -55.0, 38.0}) && projected.SetCameraDirection(ON_3dVector{-45.0, 55.0, -38.0})
                            && projected.SetCameraUp(ON_3dVector::ZAxis) && projected.SetFrustum(left, right, bottom, top, near, far) && projected.SetScreenPort(0, 1920, 1080, 0, 0, 1)
                            && viewport.SetVP(projected, FALSE, FALSE) && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, world_to_screen);
    return configured ? std::optional{world_to_screen} : std::nullopt;
}

auto with_frame(benchmark::State& state, std::uint32_t serial, Projection projection, auto work) -> void {
    auto* const view = CRhinoView::FromRuntimeSerialNumber(CRhinoView::CreateView(serial, nullptr, false));
    verify_oracle(state, view != nullptr, "Rhino could not create a hidden view for the display pipeline");
    std::ranges::for_each(view != nullptr ? std::optional{view} : std::nullopt, [&](auto* window) {
        auto& viewport = window->ActiveViewport();
        const auto screen = screen_of(viewport, projection);
        CRhinoDisplayPipeline_GDI pipeline{*window, viewport};
        pipeline.SetFrameSize(1920, 1080);
        const bool opened = screen && pipeline.OpenPipeline();
        const auto close = boost::scope::make_scope_exit([&] { pipeline.ClosePipeline(); }, opened);
        const bool ready = opened && pipeline.GetRhinoVP() != nullptr && pipeline.DisplayAttrs() != nullptr;
        verify_oracle(state, ready, "the offscreen viewport lacks a projected display pipeline");
        std::ranges::for_each(ready ? screen : std::nullopt, [&](const ON_Xform& transform) { work(pipeline, viewport, transform); });
    });
}

}

[[gnu::aligned(128)]] auto draw(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    with_document(state, [&](auto&, auto serial) {
        with_list(state, fixture, [&](auto* session, auto list) {
            with_frame(state, serial, Projection::parallel, [&](auto& pipeline, auto&, const auto&) {
                const auto status = measure(state, [&] { return rasm_rhino_display_list_draw(session, list, static_cast<CRhinoDisplayPipeline*>(&pipeline)); });
                CRhinoDib frame;
                verify_oracle(state, status == rasm_rhino_status_done && pipeline.CopyFrameBufferTo(frame), "the display list produced no readable frame");
                processed(state, count, static_cast<std::int64_t>(count * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive))));
            });
        });
    });
}

[[gnu::aligned(128)]] auto pick(benchmark::State& state, std::pair<Projection, ON_PickType> query) -> void {
    const auto [projection, kind] = query;
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, [](auto index, auto, auto) { return std::vector{constant(static_cast<double>(index % 80U) - 40.0)}; }, marker_of);
    with_document(state, [&](CRhinoDoc& document, auto serial) {
        with_list(state, fixture, [&](auto* session, auto list) {
            const rasm_rhino_host spec{.data = {.phantom = serial}, .kind = rasm_rhino_host_kind_phantom, .reserved = 0U};
            rasm_rhino_handle host{};
            const bool added = rasm_rhino_host_add(session, list, &spec, &host) == rasm_rhino_status_done;
            CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
            const auto* const object = added ? objects.First() : nullptr;
            verify_oracle(state, object != nullptr, "Rhino refused the selection phantom");
            const auto select = [&](CRhinoViewport& viewport, const ON_Xform& transform) {
                std::vector<CRhinoPickContext> contexts(pointer_count);
                const bool configured = std::ranges::all_of(contexts, [&](CRhinoPickContext& context) {
                    const auto& part = fixture.parts[lcg.next_index(count)];
                    const auto at = transform * ON_3dPoint{fixture.operations[part.origin.x.program.first].constant, part.origin.y.constant, part.origin.z.constant};
                    const ON_4iRect box{
                        static_cast<int>(at.x - pickbox_radius), static_cast<int>(at.y - pickbox_radius), static_cast<int>(at.x + pickbox_radius), static_cast<int>(at.y + pickbox_radius)};
                    context.m_view = viewport.ParentView();
                    context.m_pick_style = kind == ON_PickType::PointPick ? CRhinoPickContext::point_pick : CRhinoPickContext::crossing_pick;
                    ON_Xform clip;
                    return viewport.VP().GetFrustumLine(at.x, at.y, context.m_pick_line) && viewport.GetPickXform(box, clip) && context.m_pick_region.SetObjectToClipTransformation(clip);
                });
                verify_oracle(state, configured, "the projected pick regions were refused");
                const auto last = measure(state, [&] {
                    return std::ranges::count_if(contexts, [&](const auto& context) {
                        CRhinoObjRefArray picked;
                        return object->Pick(context, picked) == 1 && picked.Count() == 1;
                    });
                });
                verify_oracle(state, last == pointer_count, "projected selections missed a known part");
                processed(state, pointer_count, pointer_count * sizeof(ON_2dPoint));
                state.SetComplexityN(state.range(0));
            };
            const auto crossing = [&](auto) {
                CRhinoViewport viewport;
                const auto screen = screen_of(viewport, projection);
                verify_oracle(state, screen.has_value(), "the projected viewport was refused");
                std::ranges::for_each(screen, [&](const auto& transform) { select(viewport, transform); });
            };
            const auto point = [&](auto) {
                with_frame(state, serial, projection, [&](auto& pipeline, auto& viewport, const auto& transform) {
                    verify_oracle(
                        state, rasm_rhino_display_list_draw(session, list, static_cast<CRhinoDisplayPipeline*>(&pipeline)) == rasm_rhino_status_done, "could not project the selection markers");
                    select(viewport, transform);
                });
            };
            const auto selection = object != nullptr ? std::optional{kind} : std::nullopt;
            std::ranges::for_each(selection | std::views::filter([](auto mode) { return mode == ON_PickType::PointPick; }), point);
            std::ranges::for_each(selection | std::views::filter([](auto mode) { return mode == ON_PickType::CrossingPick; }), crossing);
            verify_oracle(state, added && rasm_rhino_release(session, host) == rasm_rhino_status_done, "phantom release failed");
        });
    });
}

}
