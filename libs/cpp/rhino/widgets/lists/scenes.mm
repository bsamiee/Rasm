#include "scenes.hpp"

#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "evaluations.hpp"
#include "lists.hpp"
#include "readers.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/registrations.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/hosts/hosts.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rows.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto host_handles(const Scene& state, rhino_handle list) -> std::vector<rhino_handle> { return hosts_of(state, list) | std::views::keys | std::ranges::to<std::vector>(); }

// --- [REDRAWS]

namespace {

auto redraw_views(const auto& request) -> void {
    CRhinoViewIterator views{CRhinoDoc::NullRuntimeSerialNumber};
    while (auto* const view = views.Next()) {
        std::ranges::for_each(request(*view), [view](unsigned int mode) { view->Redraw(mode); });
    }
}

auto view_hint(const CRhinoView& view, const auto& request) -> std::optional<unsigned int> {
    const auto main = request(view.Viewport());
    return borrowed(CRhinoPageView::FromRuntimeSerialNumber(view.RuntimeSerialNumber()))
        .and_then([&](const CRhinoPageView& page) {
            ON_SimpleArray<CRhinoDetailViewObject*> details;
            page.GetDetailViewObjects(details);
            return std::ranges::fold_left_first(
                details | std::views::transform([&](const CRhinoDetailViewObject* detail) { return request(detail->Viewport()); }) | std::views::join, std::ranges::min);
        })
        .transform([main](unsigned int detail) { return std::min(detail, main.value_or(detail)); })
        .or_else([main] { return main; });
}

auto drawn_on(const Evaluation& held, const CRhinoViewport& port) -> bool {
    return !held.complete && held.viewport == port.RuntimeSerialNumber() && held.view.id == port.ViewportId() && held.view.document == port.DocumentRuntimeSerialNumber()
           && (!held.apertures.empty() || std::ranges::any_of(held.placements, &Placement::visible));
}

}

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int> {
    const auto shows = [&view](const auto& host) { return host->shows(view); };
    const auto overlaid = [](const auto& host) static { return host->overlaid(); };
    const auto drawn = std::bind_back(drawn_on, std::cref(view));
    const bool departing = std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn)
                           || std::ranges::any_of(list.evaluations | std::views::filter([](const Evaluation& held) static { return !held.frame; }), drawn);
    const auto targeted = [&](const rhino_part& part) { return belongs_to(part, view.ViewportId()); };
    const bool authored = !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && std::ranges::any_of(list.rows->parts, targeted);
    const auto reads_depth = [&](const rhino_part& part) {
        return targeted(part)
               && std::ranges::any_of(themes_of(*list.rows, part.style), [](const rhino_style& style) static { return (style.flags & (rhino_style_flags_visible | rhino_style_flags_xray)) != 0U; });
    };
    const auto attached = [&] {
        return std::ranges::fold_left_first(hosts_of(state, list.handle) | std::views::values | std::views::filter(shows) | std::views::transform(overlaid), std::logical_and{})
            .transform([&](bool overlays) { return overlays && !std::ranges::any_of(list.rows->parts, reads_depth) ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint; });
    };
    return departing ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : authored ? attached() : std::nullopt;
}

auto redraw(const List& list) -> void {
    const auto state = list.state.lock();
    const bool hosted = state && !host_handles(*state, list.handle).empty();
    const auto hint_of = [&](const CRhinoViewport& port) -> std::optional<unsigned int> {
        const auto drawn = std::bind_back(drawn_on, std::cref(port));
        const auto former = [&] {
            return std::ranges::any_of(list.evaluations, drawn) || std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn);
        };
        return hosted ? redraw_hint(*state, list, port) : former() ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : std::nullopt;
    };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, hint_of); });
}

auto redraw(const Host& host) -> void {
    const unsigned int hint = host.overlaid() ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint;
    const auto shown = [&](const CRhinoViewport& viewport) { return host.attached(viewport) ? std::optional{hint} : std::nullopt; };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, shown); });
}

// --- [LIFETIME]

Host::~Host() = default;

Scene::Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial)
    : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

auto Scene::open() const noexcept -> bool { return !viewport->closing.stop_requested(); }

// --- [REGISTRATION]

namespace {

auto decode(const Scene& state, const rhino_display_list& spec, std::optional<const Rows&> prior, std::optional<rhino_refused_row&> detail) -> std::expected<Rows, values::Rhino_error> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts).transform_error([detail](const Refusal& refusal) {
        std::ranges::for_each(detail, [&](rhino_refused_row& row) { row = {.status = values::status_of(refusal.error), .pool = refusal.pool, .row = refusal.row}; });
        return refusal.error;
    });
}

}

auto lock_scene(const std::weak_ptr<Scene>& display) -> std::shared_ptr<Scene> {
    auto state = display.lock();
    return state && state->open() ? std::move(state) : nullptr;
}

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access> {
    const auto state = lock_scene(display);
    return borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt, detail).and_then([&state, callbacks, now](Rows rows) {
        const auto make = [&](rhino_handle added) {
            auto made = std::make_shared<List>(values::Registration{callbacks, state.viewport->closing}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows), now);
            return made;
        };
        return enable_conduit(state)
            .and_then([&] { return values::require(state.open(), values::Rhino_error::missing); })
            .and_then([&] { return state.lists.add(make); })
            .transform([&](rhino_handle added) {
                const auto list = *state.lists.copy(added);
                list->registration.adopt();
                notify_redefinition(*list, now);
                return added;
            });
    });
}

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& found) {
        const auto base = found->pending ? found->pending : found->rows;
        return decode(state, spec, *base, detail).transform([&](Rows rows) { define(*found, std::move(rows), now); });
    });
}

// --- [QUERIES]

auto read_bounds(Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid viewport, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error> {
    const auto in_model = [now](const std::shared_ptr<List>& list) { return std::bit_cast<rhino_bounding_box>(bounds_of(*list, std::nullopt, now)); };
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(viewport))
               ? state.lists.copy(handle).transform(in_model)
               : values::build_from(
                     [&](const std::shared_ptr<List>& list, const CRhinoViewport& view) {
                         const auto pipeline = screen_pipeline_of(view).and_then([&](const CRhinoDisplayPipeline& target) {
                             const auto* const source = target.GeometrySource();
                             return borrowed(source == nullptr || source->RuntimeSerialNumber() == view.DocumentRuntimeSerialNumber() ? &target : nullptr);
                         });
                         const bool visible = host_handles(state, handle).empty() || hosted(state, handle, view, &Host::shows);
                         return values::present(visible ? pipeline : std::nullopt, values::Rhino_error::missing).and_then([&](const CRhinoDisplayPipeline& target) {
                             const ON_BoundingBox box = bounds_of(*list, target, now);
                             return values::require(box.IsValid(), values::Rhino_error::missing).transform([&] { return std::bit_cast<rhino_bounding_box>(box); });
                         });
                     },
                     state.lists.copy(handle),
                     viewport::resolve_viewport(document, viewport));
}

auto read_presentation(const Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid viewport) -> std::expected<rhino_display_presentation, values::Rhino_error> {
    return values::build_from(
        [](const std::shared_ptr<List>& list, const CRhinoViewport& view) static { return presentation(*list, view); }, state.lists.copy(handle), viewport::resolve_viewport(document, viewport));
}

// --- [RELEASE]

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto retire_and_redraw = [](const auto& retired) {
        values::Protected_region::end(retired);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_list = [&] {
        const values::Protected_region region;
        return state.lists.find(handle).and_then([&](const auto&) {
            const auto attached = host_handles(state, handle);
            return state.lists.take(handle).transform([&](const std::shared_ptr<List>& list) {
                list->registration.retire();
                list->pending.reset();
                const auto live = [&state](rhino_handle other) { return state.lists.find(other).has_value(); };
                const auto serves = [&live](const std::shared_ptr<Host>& host) { return host->acts_alone() || std::ranges::any_of(host->lists(), live); };
                const auto idle = [&](rhino_handle host) { return !state.hosts.copy(host).transform(serves).value_or(false); };
                std::ranges::for_each(attached | std::views::filter(idle), [&state](rhino_handle host) { return state.hosts.take(host).transform(values::Protected_region::end); });
                retire_and_redraw(list);
            });
        });
    };
    return handle.pool == state.lists.serial() ? release_list() : state.hosts.take(handle).transform(retire_and_redraw);
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto result = widgets::draw(*list, *state, pipeline, selection, now);
    const auto refused = [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "display list draw refused: %u", static_cast<unsigned int>(reason)); };
    const auto refusal = result ? std::nullopt : std::optional{result.error()};
    std::ranges::for_each(refusal, refused);
}

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
