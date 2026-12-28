#include "geometry.hpp"

#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Class>
auto geometry_of(const ON_Geometry& source, std::type_identity<std::variant<std::shared_ptr<const Class>...>>) -> std::expected<Geometry, values::Rhino_error> {
    const Overloaded duplicate{
        [](const ON_Curve& curve) static { return curve.DuplicateCurve(); },
        [](const ON_Surface& surface) static { return surface.DuplicateSurface(); },
        [](const auto& held) static { return held.Duplicate(); }
    };
    const auto own = [&duplicate]<typename Kind>(const Kind& typed) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<ON_Object> copy{duplicate(typed)};
        return values::present(Kind::Cast(copy.get()), values::Rhino_error::declined).transform([&copy](const Kind& held) {
            return Geometry{std::shared_ptr<const Kind>{std::shared_ptr<ON_Object>{std::move(copy)}, &held}};
        });
    };
    const Overloaded adopt_as{
        [] -> std::expected<Geometry, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; },
        [&source, &own]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, values::Rhino_error> {
            const auto typed = borrowed(Kind::Cast(&source));
            return typed ? own(*typed) : self(rest...);
        }
    };
    return adopt_as(std::type_identity<Class>{}...);
}

auto geometry_of(const ON_Geometry& source) -> std::expected<Geometry, values::Rhino_error> {
    const auto beam = borrowed(ON_Extrusion::Cast(&source));
    const auto converted = [&](const ON_Extrusion& extrusion) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<const ON_Brep> form{extrusion.BrepForm()};
        return values::require(form != nullptr, values::Rhino_error::declined).transform([&] { return Geometry{std::shared_ptr<const ON_Brep>{std::move(form)}}; });
    };
    return beam ? converted(*beam) : geometry_of(source, std::type_identity<Geometry::variant>{});
}

}

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal> {
    return pool_of<rhino_display_pool_geometries, const void*>(list).transform_error(refused_in(rhino_display_pool_geometries)).and_then([prior](std::span<const void* const> pointers) {
        return traverse(indices_of(pointers), [&](std::uint32_t index) {
            const auto pointer = borrowed(static_cast<const ON_Geometry*>(pointers[index]));
            const auto inherited = [&] { return index < prior.size() ? std::expected<Geometry, values::Rhino_error>{prior[index]} : std::unexpected{values::Rhino_error::out_of_range}; };
            return (pointer ? geometry_of(*pointer) : inherited()).transform_error(refused_in(rhino_display_pool_geometries, index));
        });
    });
}

}
