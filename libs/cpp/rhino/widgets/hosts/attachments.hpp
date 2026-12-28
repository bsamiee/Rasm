#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "attachments.h"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/formats.hpp"

namespace rhino::viewport {

struct Pick_filters;

}

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Widgets;
struct Grips;
struct Overlays;

struct State {
    static constexpr std::uint32_t pool_count{3U};

    State(const ON_UUID& product, const std::shared_ptr<viewport::Displays>& viewport, std::uint32_t first_pool);
    ~State();

    auto release(rhino_handle handle) const -> std::expected<void, values::Rhino_error>;

    std::shared_ptr<Widgets> widgets;
    std::shared_ptr<Grips> grips;
    std::shared_ptr<Scene> scene;
    std::shared_ptr<Overlays> overlays;
    std::unique_ptr<viewport::Pick_filters> filters;
};

struct Focused_input {
    bool focused;
    bool entering;
};

struct Idle_work {
    Idle_work() = default;
    Idle_work(const Idle_work&) = delete;
    auto operator=(const Idle_work&) -> Idle_work& = delete;
    Idle_work(Idle_work&&) = delete;
    auto operator=(Idle_work&&) -> Idle_work& = delete;
    virtual ~Idle_work();

    virtual auto perform(Clock::time_point now) -> bool = 0;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWPORTS]

inline constexpr auto serial_of = [](const CRhinoViewport& viewport) static { return viewport.RuntimeSerialNumber(); };

inline auto covers(unsigned int document, const CRhinoViewport& viewport) -> bool { return document == CRhinoDoc::NullRuntimeSerialNumber || document == viewport.DocumentRuntimeSerialNumber(); }

inline auto covers(const CRhinoObject& object, const CRhinoViewport& viewport) -> bool {
    return object.DocumentRuntimeSerialNumber() == viewport.DocumentRuntimeSerialNumber() && object.IsVisible() && object.IsActiveInViewport(viewport);
}

// --- [HOSTS]

inline auto object_ids(std::span<const rhino_uuid> ids) -> ON_UuidList {
    ON_UuidList objects;
    objects.Reserve(ids.size());
    std::ranges::for_each(ids, [&](const rhino_uuid& id) { objects.AddUuid(std::bit_cast<ON_UUID>(id)); });
    objects.Compact();
    return objects;
}

auto when_idle(const ON_UUID& product, std::unique_ptr<Idle_work> work) -> void;

template <typename Work>
    requires std::invocable<Work&, Clock::time_point> && std::same_as<std::invoke_result_t<Work&, Clock::time_point>, bool>
auto when_idle(const ON_UUID& product, Work work) -> void {
    struct Pending final : Idle_work {
        explicit Pending(Work operation)
            : work{std::move(operation)} {}

        auto perform(Clock::time_point now) -> bool override { return std::invoke(work, now); }

        Work work;
    };

    when_idle(product, std::make_unique<Pending>(std::move(work)));
}

auto add(State& state, rhino_handle list, const rhino_host& host, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

auto add_conduit(Scene& display, rhino_handle list, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error>;

auto enable_conduit(Scene& state) -> std::expected<void, values::Rhino_error>;

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rhino_handle>;

// --- [INPUT]

auto focus(State& state, std::uint32_t document, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto focused_input(unsigned int document) -> std::optional<Focused_input>;

auto parse_value(
    const List& list, const Rows& rows, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space = ON::model_space)
    -> std::expected<double, Parse_error>;

}
