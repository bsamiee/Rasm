#include <benchmark/state.h>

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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const auto fixture = display_list_of(count, list_components, lcg, spread, marker_of);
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
                    const auto at = transform * fixture.spread_at(static_cast<std::uint32_t>(lcg.next_index(count)));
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
