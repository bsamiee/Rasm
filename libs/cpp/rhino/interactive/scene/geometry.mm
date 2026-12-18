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
    const values::Overloaded duplicate{
        [](const ON_Curve& curve) static { return curve.DuplicateCurve(); },
        [](const ON_Surface& surface) static { return surface.DuplicateSurface(); },
        [](const auto& held) static { return held.Duplicate(); }
    };
    const values::Overloaded match{
        [] -> std::expected<Geometry, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; },
        [&source, &duplicate]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, values::Rhino_error> {
            const Kind* const typed = Kind::Cast(&source);
            const std::shared_ptr<const ON_Geometry> owner{typed == nullptr ? nullptr : static_cast<ON_Geometry*>(duplicate(*typed))};
            const Kind* const held = Kind::Cast(owner.get());
            return held != nullptr    ? std::expected<Geometry, values::Rhino_error>{std::shared_ptr<const Kind>{owner, held}}
                   : typed == nullptr ? self(rest...)
                                      : std::unexpected{values::Rhino_error::declined};
        }
    };
    return match(std::type_identity<Class>{}...);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal> {
    return pool_of<rhino_display_pool_geometries, const void*>(list).transform_error(refused_in(rhino_display_pool_geometries)).and_then([prior](std::span<const void* const> pointers) {
        return values::traverse(indices_of(pointers), [prior, pointers](std::uint32_t index) {
            const auto* const pointer = static_cast<const ON_Geometry*>(pointers[index]);
            auto adopted = pointer != nullptr     ? [&]() -> std::expected<Geometry, values::Rhino_error> {
                const ON_Extrusion* extrusion = ON_Extrusion::Cast(pointer);
                const auto converted = [&]() -> std::expected<Geometry, values::Rhino_error> {
                    const std::shared_ptr<const ON_Brep> form{extrusion->BrepForm()};
                    return form ? std::expected<Geometry, values::Rhino_error>{form} : std::unexpected{values::Rhino_error::declined};
                };
                return extrusion != nullptr ? converted() : adopt(*pointer, std::type_identity<Geometry::variant>{});
            }()
                           : index < prior.size() ? std::expected<Geometry, values::Rhino_error>{prior[index]}
                                                  : std::unexpected{values::Rhino_error::out_of_range};
            return std::move(adopted).transform_error(refused_in(rhino_display_pool_geometries, index));
        });
    });
}

}
