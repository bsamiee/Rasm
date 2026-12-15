#include <RhinoSdkDisplayPipeline_GDI.h>
#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/primitives.h"
#include "rhino/runtime.hpp"
#include "rhino/session/hosts.h"
#include "rhino/session/library.h"
#include "rhino/session/lists.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rasm::bench::interactive {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pixels_of(CRhinoDisplayPipeline_GDI& pipeline) -> std::optional<std::uint64_t> {
    CRhinoDib frame;
    return pipeline.CopyFrameBufferTo(frame) && frame.FindDIBBits() != nullptr ? std::optional{digest(std::views::counted(frame.FindDIBBits(), static_cast<std::ptrdiff_t>(frame.SizeBits())))}
                                                                               : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto display_list_draw(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    with_document(state, [&](auto&, auto serial) {
        with_list(state, fixture, [&](auto* session, auto list) {
            with_frame(state, serial, Projection::parallel, [&](auto& pipeline, auto&, const auto&) {
                const auto blank = pixels_of(pipeline);
                const auto status = measure(state, [&] { return rasm_rhino_display_list_draw(session, list, static_cast<CRhinoDisplayPipeline*>(&pipeline)); });
                const auto drawn = pixels_of(pipeline);
                verify_oracle(state, status == rasm_rhino_status_done && blank && drawn && *blank != *drawn, "the display list left the frame as it found it");
                processed(state, count, count * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive)));
            });
        });
    });
}

[[gnu::aligned(128)]] auto pick(benchmark::State& state, Pick_query query) -> void {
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
            const auto* const phantom = added ? objects.First() : nullptr;
            const auto select = [&](const CRhinoObject& object, CRhinoViewport& viewport, const ON_Xform& transform) {
                std::vector<CRhinoPickContext> contexts(pointer_count);
                const bool configured = std::ranges::all_of(contexts, [&](CRhinoPickContext& context) {
                    const auto at = transform * fixture.spread_at(static_cast<std::uint32_t>(lcg.next_index(count)));
                    const ON_4iRect box{
                        static_cast<int>(at.x - pickbox_radius), static_cast<int>(at.y - pickbox_radius), static_cast<int>(at.x + pickbox_radius), static_cast<int>(at.y + pickbox_radius)
                    };
                    context.m_view = viewport.ParentView();
                    context.m_pick_style = kind == ON_PickType::PointPick ? CRhinoPickContext::point_pick : CRhinoPickContext::crossing_pick;
                    ON_Xform clip;
                    return viewport.VP().GetFrustumLine(at.x, at.y, context.m_pick_line) && viewport.GetPickXform(box, clip) && context.m_pick_region.SetObjectToClipTransformation(clip);
                });
                verify_oracle(state, configured, "the projected pick regions were refused");
                const auto hits = measure_batch(state, std::ssize(contexts), [&] {
                    return std::ranges::count_if(contexts, [&](const CRhinoPickContext& context) {
                        CRhinoObjRefArray picked;
                        return object.Pick(context, picked) == 1 && picked.Count() == 1;
                    });
                });
                verify_oracle(state, hits == std::ssize(contexts), "projected selections missed a known part");
                processed(state, count, sizeof(ON_2dPoint));
            };
            const auto crossing = [&](const CRhinoObject& object) {
                CRhinoViewport viewport;
                const auto screen = screen_of(viewport, projection);
                verify_oracle(state, screen.has_value(), "the projected viewport was refused");
                std::ranges::for_each(screen, [&](const ON_Xform& transform) { select(object, viewport, transform); });
            };
            const auto point = [&](const CRhinoObject& object) {
                with_frame(state, serial, projection, [&](auto& pipeline, auto& viewport, const auto& transform) {
                    verify_oracle(
                        state, rasm_rhino_display_list_draw(session, list, static_cast<CRhinoDisplayPipeline*>(&pipeline)) == rasm_rhino_status_done, "could not project the selection markers");
                    select(object, viewport, transform);
                });
            };
            const auto pick_with = kind == ON_PickType::PointPick ? std::function<void(const CRhinoObject&)>{point} : std::function<void(const CRhinoObject&)>{crossing};
            verify_oracle(state, rhino::values::present(phantom, rhino::values::Rhino_error::missing).transform(pick_with).has_value(), "Rhino refused the selection phantom");
            verify_oracle(state, added && rasm_rhino_release(session, host) == rasm_rhino_status_done, "phantom release failed");
        });
    });
}

}
