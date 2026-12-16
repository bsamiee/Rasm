#pragma once

#include <concepts>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/values/arguments.hpp"

namespace rhino::interactive::scene {

// --- [MODELS] --------------------------------------------------------------------------

struct Refusal;

struct Geometry : std::variant<std::shared_ptr<const ON_Curve>,
                      std::shared_ptr<const ON_Hatch>,
                      std::shared_ptr<const ON_PointCloud>,
                      std::shared_ptr<const ON_Mesh>,
                      std::shared_ptr<const ON_Brep>,
                      std::shared_ptr<const ON_Surface>,
                      std::shared_ptr<const ON_SubD>,
                      std::shared_ptr<const ON_Annotation>,
                      std::shared_ptr<const ON_TextDot>,
                      std::shared_ptr<const ON_Light>,
                      std::shared_ptr<const ON_NurbsCage>> {
    using variant::variant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Derived>
auto as(const Geometry& geometry [[clang::lifetimebound]]) -> std::optional<const Derived&> {
    return geometry.visit(
        values::Overloaded{[](const std::shared_ptr<const Derived>& held) static { return values::borrowed(held.get()); }, [](const auto&) static { return std::optional<const Derived&>{}; }});
}

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal>;

}
