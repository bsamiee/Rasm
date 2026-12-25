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

#include "rhino/document/holds.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::hosts {

// --- [TYPES] ---------------------------------------------------------------------------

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

    virtual auto perform(scene::Clock::time_point now) -> bool = 0;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWPORTS]

inline auto captures(const CRhinoDisplayPipeline& pipeline) -> bool { return pipeline.RequiresCompleteDraw(); }

inline constexpr auto serial_of = [](const CRhinoViewport& viewport) static { return viewport.RuntimeSerialNumber(); };

inline auto covers(unsigned int document, const CRhinoViewport& viewport) -> bool { return document == CRhinoDoc::NullRuntimeSerialNumber || document == viewport.DocumentRuntimeSerialNumber(); }

inline auto covers(const CRhinoObject& object, const CRhinoViewport& viewport) -> bool {
    return object.DocumentRuntimeSerialNumber() == viewport.DocumentRuntimeSerialNumber() && object.IsVisible() && object.IsActiveInViewport(viewport);
}

inline auto bound_viewport(unsigned int document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    return document == CRhinoDoc::NullRuntimeSerialNumber ? viewport::viewport_of(id).transform([](const CRhinoViewport& view) static { return std::cref(view); })
                                                          : document::viewport_at(document, id);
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
    requires std::invocable<Work&, scene::Clock::time_point> && std::same_as<std::invoke_result_t<Work&, scene::Clock::time_point>, bool>
auto when_idle(const ON_UUID& product, Work work) -> void {
    struct Pending final : Idle_work {
        explicit Pending(Work operation)
            : work{std::move(operation)} {}

        auto perform(scene::Clock::time_point now) -> bool override { return std::invoke(work, now); }

        Work work;
    };

    when_idle(product, std::make_unique<Pending>(std::move(work)));
}

auto add(State& state, rhino_handle list, const rhino_host& host, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

auto add_conduit(scene::Scene& display, rhino_handle list, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error>;

auto conduit_of(scene::Scene& state) -> std::unique_ptr<CRhinoDisplayConduit>;

auto rebind(const State& state, rhino_handle host, const ON_UUID& from, const ON_UUID& to) -> std::expected<void, values::Rhino_error>;

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rhino_handle>;

// --- [INPUT]

auto focus(State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto focused_input(unsigned int document) -> std::optional<Focused_input>;

auto parse_value(const scene::List& list,
    const scene::Rows& rows,
    std::uint32_t component,
    std::uint32_t format_index,
    const ON_wString& text,
    std::optional<const CRhinoDoc&> document,
    ON::active_space space = ON::model_space) -> std::expected<double, scene::Parse_error>;

}
