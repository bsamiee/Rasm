#include "rhino/interactive/scene/geometry.hpp"

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename... Class>
auto adopt(const ON_Geometry& source, std::type_identity<std::variant<std::shared_ptr<const Class>...>>) -> std::expected<Geometry, values::Rhino_error> {
    const std::shared_ptr<const ON_Geometry> duplicate{source.Duplicate()};
    const values::Overloaded match{
        [] -> std::expected<Geometry, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; },
        [&duplicate]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, values::Rhino_error> {
            const Kind* const typed = Kind::Cast(duplicate.get());
            return typed != nullptr ? std::expected<Geometry, values::Rhino_error>{std::shared_ptr<const Kind>{duplicate, typed}} : self(rest...);
        }
    };
    return duplicate ? match(std::type_identity<Class>{}...) : std::unexpected{((Class::Cast(&source) != nullptr) || ...) ? values::Rhino_error::declined : values::Rhino_error::unsupported};
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal> {
    return pool_of<rhino_display_pool_geometries, const void*>(list)
        .transform_error(refused_in(rhino_display_pool_geometries))
        .and_then([prior](std::span<const void* const> pointers) {
            return values::traverse(indices_of(pointers), [prior, pointers](std::uint32_t index) {
                const auto* pointer = static_cast<const ON_Geometry*>(pointers[index]);
                auto adopted = pointer != nullptr     ? adopt(*pointer, std::type_identity<Geometry::variant>{})
                               : index < prior.size() ? std::expected<Geometry, values::Rhino_error>{prior[index]}
                                                      : std::unexpected{values::Rhino_error::out_of_range};
                return std::move(adopted).transform_error(refused_in(rhino_display_pool_geometries, index));
            });
        });
}

}
