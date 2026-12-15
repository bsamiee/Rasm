#include "rhino/interactive/hosts/hosts.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <iterator>
#include <memory>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gumball/frames.h"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/runtime.hpp"
#include "rhino/session/hosts.h"
#include "rhino/session/lists.h"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace rasm::bench::interactive {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto gumball_frame_read(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    with_curves(state, count, [&](auto&, auto serial, const auto& curves, const auto& ids) {
        const auto selection = std::ranges::fold_left(
            curves, ON_BoundingBox::EmptyBoundingBox, [](ON_BoundingBox box, const CRhinoObject* curve) { return box.Union(curve->BoundingBox()) ? box : ON_BoundingBox::EmptyBoundingBox; });
        rasm_rhino_gumball_frame frame{};
        const auto status = measure(state, [&] { return rasm_rhino_gumball_frame_read(serial, ids.data(), ids.size(), nullptr, &frame); });
        verify_oracle(state,
            status == rasm_rhino_status_done && selection.IsValid() && std::bit_cast<ON_3dPoint>(frame.plane.origin).DistanceTo(selection.Center()) <= ON_SQRT_EPSILON * selection.Diagonal().Length(),
            "the gumball frame left the center of the selection's extents");
        processed(state, count, count * std::int64_t{sizeof(rasm_rhino_uuid)});
    });
}

[[gnu::aligned(128)]] auto pointer_move(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = draggable(display_list_of(count, list_components, lcg, spread, marker_of));
    const rasm_rhino_host spec{.data = {.overlay = {.viewport = {}, .owner = {}, .document = CRhinoDoc::NullRuntimeSerialNumber}}, .kind = rasm_rhino_host_kind_overlay, .reserved = 0U};
    with_document(state, [&](auto&, auto serial) {
        with_list(state, fixture, [&](rasm_rhino_session* session, auto list) {
            rasm_rhino_handle host{};
            const bool added = rasm_rhino_host_add(session, list, &spec, &host) == rasm_rhino_status_done;
            const auto overlay = added ? session->interactive->overlays->overlays.front().lock() : nullptr;
            verify_oracle(state, overlay != nullptr, "Rhino refused the overlay");
            std::ranges::for_each(rhino::values::borrowed(overlay.get()), [&](rhino::interactive::hosts::Overlay& shown) {
                with_frame(state, serial, Projection::parallel, [&](auto& pipeline, auto& viewport, const auto& transform) {
                    const bool drawn = rasm_rhino_display_list_draw(session, list, static_cast<CRhinoDisplayPipeline*>(&pipeline)) == rasm_rhino_status_done;
                    const auto moves = std::views::indices(pointer_count) | std::views::transform([&](auto) {
                        const ON_3dPoint at = transform * fixture.spread_at(static_cast<std::uint32_t>(lcg.next_index(count)));
                        return CRhinoMouseEventArgs{static_cast<int>(at.x), static_cast<int>(at.y), CRhinoMouseCallback::no_mouse_button, &viewport};
                    }) | std::ranges::to<std::vector>();
                    const auto& hovered = shown.list_of(list)->interaction.hovered;
                    const auto hits = measure_batch(state, std::ssize(moves), [&] {
                        return std::ranges::count_if(moves, [&](const CRhinoMouseEventArgs& mouse) {
                            shown.canvas->OnMouseMove(mouse);
                            return hovered.has_value();
                        });
                    });
                    verify_oracle(state, drawn && hits == std::ssize(moves), "a pointer over a known part hovered nothing");
                    processed(state, count, sizeof(ON_2fPoint));
                });
            });
        });
    });
}

[[gnu::aligned(128)]] auto apply_move(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = draggable(display_list_of(count, list_components, lcg, chained, marker_of));
    with_list(state, fixture, [&](rasm_rhino_session* session, auto handle) {
        constexpr rhino::interactive::scene::Clock::time_point now{};
        auto held = session->interactive->scene->lists.find(handle).and_then(
            [&](const std::shared_ptr<rhino::interactive::scene::List>& list) { return rhino::interactive::gestures::press(list, 0U, ON_3dPoint::Origin, CRhinoDoc::NullRuntimeSerialNumber, now); });
        verify_oracle(state, held.has_value(), "the pressed part was refused");
        const auto pressed = [&] { return rhino::values::borrowed(held ? held->get() : nullptr); };
        std::ranges::for_each(pressed(), [&](rhino::interactive::gestures::Holding& hold) {
            const std::array steps{ON_Xform::TranslationTransformation(1.0, 0.0, 0.0), ON_Xform::TranslationTransformation(0.0, 1.0, 1.0)};
            const bool moved = measure_batch(
                state, std::ssize(steps), [&] { return std::ranges::all_of(steps, [&](const ON_Xform& step) { return rhino::interactive::gestures::apply_move(hold, step, now).has_value(); }); });
            const double travelled = hold.list->values[1].current - fixture.values[1];
            verify_oracle(state, moved && std::fabs(travelled - 1.0) < ON_ZERO_TOLERANCE, "a step moved its component by another distance");
            processed(state, count, sizeof(ON_Xform));
        });
    });
}

}
