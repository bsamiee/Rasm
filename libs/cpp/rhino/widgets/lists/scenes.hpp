#pragma once

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "lists.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/slot_map.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::viewport {

struct Displays;
struct Side;

}

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Selection;
class Shaders;

class Host : public values::Protected_region::Retire_node {
public:
    explicit Host(std::vector<rhino_handle> lists) noexcept
        : lists_{std::move(lists)} {}

    Host(Host&&) = delete("host owns the SDK object drawing its lists");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its lists");
    virtual ~Host();

    auto lists() const noexcept [[clang::lifetimebound]] -> std::span<const rhino_handle> { return lists_; }

    virtual auto acts_alone() const noexcept -> bool { return false; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto attached(const CRhinoViewport& viewport) const -> bool { return shows(viewport); }

    virtual auto extends(const CRhinoViewport&) const -> bool { return false; }

    virtual auto excludes(const CRhinoViewport&) const -> bool { return false; }

    virtual auto participates(const CRhinoDisplayPipeline&) const -> bool { return true; }

    virtual auto outputs(const CRhinoDisplayPipeline&) const -> bool { return false; }

    virtual auto overlaid() const noexcept -> bool { return false; }

    virtual auto split(const viewport::Side&) -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }

    virtual auto redefined(Clock::time_point) -> void {}

private:
    std::vector<rhino_handle> lists_;
};

struct Animation_request {
    unsigned int parent;
    unsigned int frame;
    unsigned int hint;
};

struct Scene : std::enable_shared_from_this<Scene> {
    Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial);

    auto open() const noexcept -> bool;

    std::shared_ptr<Shaders> shaders{};
    std::shared_ptr<viewport::Displays> viewport;
    values::Slot_map<std::shared_ptr<List>> lists;
    values::Slot_map<std::shared_ptr<Host>> hosts;
    std::unique_ptr<CRhinoDisplayConduit> conduit{};
    std::flat_map<ON_Arrowhead::arrow_type, std::optional<double>> arrowhead_bases{};
    std::optional<Animation_request> animated{};
};

struct List_access {
    std::shared_ptr<Scene> state;
    std::shared_ptr<List> list;

    auto draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCENES]

inline auto hosts_of(const Scene& state [[clang::lifetimebound]], rhino_handle list) {
    return state.hosts.entries() | std::views::filter([list](const auto entry) noexcept { return std::ranges::contains(entry.second->lists(), list); });
}

inline auto hosted(const Scene& state, rhino_handle list, const CRhinoViewport& viewport, auto (Host::*query)(const CRhinoViewport&) const->bool) -> bool {
    const bool exclusive = std::ranges::any_of(state.hosts.entries() | std::views::values, [&viewport](const auto& host) { return host->excludes(viewport); });
    return std::ranges::any_of(hosts_of(state, list) | std::views::values, [&](const auto& held) {
        const Host& host = *held;
        return (!exclusive || host.excludes(viewport)) && std::invoke(query, host, viewport);
    });
}

// --- [LISTS]

auto redraw(const List& list) -> void;

// --- [SCENES]

auto redraw(const Host& host) -> void;

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int>;

auto add_host(Scene& state, std::invocable<rhino_handle> auto make) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto attach = [&](rhino_handle handle) {
        return std::invoke_r<std::expected<std::shared_ptr<Host>, values::Rhino_error>>(std::move(make), handle).and_then([&state](std::shared_ptr<Host> host) {
            const bool attached = state.open() && std::ranges::all_of(host->lists(), [&state](rhino_handle list) { return state.lists.find(list).has_value(); });
            return values::require(attached, values::Rhino_error::missing)
                .transform_error([&host](values::Rhino_error error) noexcept {
                    values::Protected_region::end(std::move(host));
                    return error;
                })
                .transform([&host] { return std::move(host); });
        });
    };
    return state.hosts.add(attach).and_then([&state](rhino_handle handle) {
        const auto host = *state.hosts.copy(handle);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*host);
        });
        return values::require(state.open() && state.hosts.find(handle), values::Rhino_error::missing).transform([handle] { return handle; });
    });
}

// --- [LISTS]

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error>;

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error>;

auto read_list_bounds(const Scene& state, rhino_handle handle, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error>;

auto read_view_bounds(Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error>;

auto read_view_presentation(const Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id) -> std::expected<rhino_display_presentation, values::Rhino_error>;

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

// --- [SCENES]

auto lock_scene(const std::weak_ptr<Scene>& display) -> std::shared_ptr<Scene>;

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access>;

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error>;

auto host_handles(const Scene& state, rhino_handle list) -> std::vector<rhino_handle>;

}
