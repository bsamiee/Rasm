#pragma once

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <vector>

#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/frames.hpp"

namespace rhino::interactive::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWPORTS]

auto covers(unsigned int document, const std::ranges::random_access_range auto& viewports, const CRhinoViewport& viewport) -> bool {
    const CRhinoViewport& source = viewport::source_of(viewport);
    return (document == CRhinoDoc::NullRuntimeSerialNumber || document == source.DocumentRuntimeSerialNumber())
           && (std::ranges::empty(viewports) || std::ranges::binary_search(viewports, source.RuntimeSerialNumber()));
}

inline auto covers(const CRhinoObject& object, const CRhinoViewport& viewport) -> bool {
    return object.DocumentRuntimeSerialNumber() == viewport::source_of(viewport).DocumentRuntimeSerialNumber() && object.IsVisible() && object.IsActiveInViewport(viewport);
}

// --- [HOSTS]

auto add_conduit(scene::Scene& display, rasm_rhino_handle list, const rasm_rhino_conduit& spec) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

auto conduit_of(scene::Scene& state) -> std::unique_ptr<CRhinoDisplayConduit>;

auto add(State& state, rasm_rhino_handle list, const rasm_rhino_host& host, scene::Clock::time_point now) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

auto rebind(const State& state, rasm_rhino_handle host, const ON_UUID& from, const ON_UUID& to) -> std::expected<void, values::Rhino_error>;

auto focus(State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rasm_rhino_handle>;

}
