#pragma once

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

// --- [MODELS] --------------------------------------------------------------------------

struct Focused_input {
    bool focused;
    bool entering;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWPORTS]

auto covers(unsigned int document, const std::ranges::random_access_range auto& viewports, const CRhinoViewport& viewport) -> bool {
    return (document == CRhinoDoc::NullRuntimeSerialNumber || document == viewport.DocumentRuntimeSerialNumber())
           && (std::ranges::empty(viewports) || std::ranges::binary_search(viewports, viewport.RuntimeSerialNumber()));
}

inline auto covers(const CRhinoObject& object, const CRhinoViewport& viewport) -> bool {
    return object.DocumentRuntimeSerialNumber() == viewport.DocumentRuntimeSerialNumber() && object.IsVisible() && object.IsActiveInViewport(viewport);
}

// --- [HOSTS]

auto add_conduit(scene::Scene& display, rhino_handle list, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error>;

auto conduit_of(scene::Scene& state) -> std::unique_ptr<CRhinoDisplayConduit>;

auto add(State& state, rhino_handle list, const rhino_host& host, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

auto rebind(const State& state, rhino_handle host, const ON_UUID& from, const ON_UUID& to) -> std::expected<void, values::Rhino_error>;

auto focus(State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto focused_input(unsigned int document) -> std::optional<Focused_input>;

auto parse_value(const scene::List& list, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document)
    -> std::expected<double, scene::Parse_error>;

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rhino_handle>;

}
