#pragma once

#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <utility>

#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto adopt(std::unique_ptr<ON_Geometry> geometry) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)};
}

template <std::derived_from<ON_Geometry> Geometry, std::predicate<Geometry&> Modify>
auto modify(std::unique_ptr<Geometry> geometry, Modify modification) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return geometry != nullptr && std::invoke(modification, *geometry) ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(geometry)} : std::unexpected{Refusal::Declined};
}

}
