#include "rhino/interactive/scene/geometry.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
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
    const auto own = [&duplicate]<typename Kind>(const Kind& typed) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<ON_Object> copy{duplicate(typed)};
        return values::present(Kind::Cast(copy.get()), values::Rhino_error::declined).transform([&copy](const Kind& held) {
            return Geometry{std::shared_ptr<const Kind>{std::shared_ptr<ON_Object>{std::move(copy)}, &held}};
        });
    };
    const values::Overloaded adopt_as{
        [] -> std::expected<Geometry, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; },
        [&source, &own]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, values::Rhino_error> {
            const auto typed = values::borrowed(Kind::Cast(&source));
            return typed ? own(*typed) : self(rest...);
        }
    };
    return adopt_as(std::type_identity<Class>{}...);
}

auto adopt(const ON_Geometry& source) -> std::expected<Geometry, values::Rhino_error> {
    const auto beam = values::borrowed(ON_Extrusion::Cast(&source));
    const auto converted = [&](const ON_Extrusion& extrusion) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<const ON_Brep> form{extrusion.BrepForm()};
        return values::require(form != nullptr, values::Rhino_error::declined).transform([&] { return Geometry{std::shared_ptr<const ON_Brep>{std::move(form)}}; });
    };
    return beam ? converted(*beam) : adopt(source, std::type_identity<Geometry::variant>{});
}

// --- [PROJECTION]

auto barycentric(const ON_Triangle& triangle, ON_2dPoint pointer) -> std::optional<std::array<double, 3>> {
    double along{};
    double across{};
    const bool projected = pointer.IsValid() && !triangle.IsDegenerate() && triangle.GetBarycentricCoordinates(ON_3dPoint{pointer}, false, &along, &across);
    return projected ? std::optional{std::array{1.0 - along - across, along, across}} : std::nullopt;
}

auto perspective_weights(const Aperture_map& map, const std::array<double, 3>& linear) -> std::optional<std::array<double, 3>> {
    const double magnitude = std::ranges::max(map.reciprocal_w);
    const auto weight = [&](std::size_t at) { return linear[at] * (map.reciprocal_w[at] / magnitude); };
    const std::array weights{weight(0U), weight(1U), weight(2U)};
    const double total = std::ranges::fold_left(weights, 0.0, std::plus{});
    return ON_IsValidPositiveNumber(total) ? std::optional{std::array{weights[0] / total, weights[1] / total, weights[2] / total}} : std::nullopt;
}

auto source_at(const Aperture_map& map, const std::array<double, 3>& weights) -> std::optional<ON_2dPoint> {
    const auto terms = std::views::zip_transform([](const ON_2dPoint& point, double weight) static { return weight * ON_2dVector{point}; }, map.source, weights);
    return valid(ON_2dPoint{std::ranges::fold_left(terms, ON_2dVector::ZeroVector, std::plus{})});
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Aperture_map::at(ON_2dPoint local_device) const -> std::optional<ON_2dPoint> {
    return barycentric(device, local_device)
        .and_then([this](const std::array<double, 3>& linear) { return perspective_weights(*this, linear); })
        .and_then([this](const std::array<double, 3>& weights) { return source_at(*this, weights); });
}

auto aperture_sample(const rhino_display_aperture& row, std::span<const rhino_display_aperture_vertex> polygon, ON_2dPoint pointer, const ON_Viewport& camera) -> std::optional<Hit> {
    const bool world = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_world);
    const bool depth = magic_enum::enum_flags_test(row.flags, rhino_display_aperture_flags_depth);
    const auto triangle_at = [&](const rhino_display_aperture_vertex& from, const rhino_display_aperture_vertex& to) {
        const std::array triangle{polygon.front(), from, to};
        const auto device = [](const rhino_display_aperture_vertex& value) static { return ON_3dPoint{std::bit_cast<ON_2dPoint>(value.device)}; };
        const auto source = [](const rhino_display_aperture_vertex& value) static { return std::bit_cast<ON_2dPoint>(value.source); };
        const Aperture_map map{
            .device = ON_Triangle{device(triangle[0]), device(triangle[1]), device(triangle[2])},
            .source = {source(triangle[0]), source(triangle[1]), source(triangle[2])},
            .reciprocal_w = {triangle[0].reciprocal_w, triangle[1].reciprocal_w, triangle[2].reciprocal_w},
            .primitive = row.primitive
        };
        const auto linear = barycentric(map.device, pointer);
        const auto coordinate = [&](const std::array<double, 3>& weights) -> std::optional<Hit> {
            const auto contact = [&] {
                const auto points = std::views::zip_transform(
                    [](const rhino_display_aperture_vertex& value, double weight) static { return weight * std::bit_cast<ON_3dVector>(value.world); }, triangle, weights);
                return valid(ON_3dPoint{std::ranges::fold_left(points, ON_3dVector::ZeroVector, std::plus{})});
            };
            const auto point = world ? contact() : std::nullopt;
            const auto camera_depth = [&] {
                const auto samples = std::views::zip_transform([](const auto& value, double weight) static { return weight * value.depth; }, triangle, *linear);
                const double fraction = std::ranges::fold_left(samples, 0.0, std::plus{});
                const double near = camera.FrustumNear();
                const double far = camera.FrustumFar();
                return camera.IsPerspectiveProjection() ? 1.0 / std::lerp(1.0 / near, 1.0 / far, fraction) : std::lerp(near, far, fraction);
            };
            const double rank = depth ? camera_depth() : point ? (camera.CameraLocation() - *point) * camera.CameraZ() : 0.0;
            return (world && !point) || !ON_IsValid(rank) ? std::nullopt : source_at(map, weights).transform([&](ON_2dPoint uv) {
                const auto contact_point = point.value_or(ON_3dPoint::UnsetPoint);
                return Hit{
                    .distance = 0.0,
                    .depth = rank,
                    .origin = contact_point,
                    .selection_point = contact_point,
                    .part = row.part,
                    .background = true,
                    .identity = row.part_id,
                    .source = uv,
                    .contact_world = point,
                    .aperture = map
                };
            });
        };
        return linear && std::ranges::min(*linear) >= -ON_EPSILON ? perspective_weights(map, *linear).and_then(coordinate) : std::nullopt;
    };
    auto samples = polygon | std::views::drop(1U) | std::views::pairwise_transform(triangle_at) | std::views::join;
    const auto sample = samples.begin();
    return sample == samples.end() ? std::nullopt : std::optional{*sample};
}

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal> {
    return pool_of<rhino_display_pool_geometries, const void*>(list).transform_error(refused_in(rhino_display_pool_geometries)).and_then([prior](std::span<const void* const> pointers) {
        return values::traverse(indices_of(pointers), [&](std::uint32_t index) {
            const auto pointer = values::borrowed(static_cast<const ON_Geometry*>(pointers[index]));
            const auto inherited = [&] {
                return index < prior.size() ? std::expected<Geometry, values::Rhino_error>{prior[index]} : std::unexpected{values::Rhino_error::out_of_range};
            };
            return (pointer ? adopt(*pointer) : inherited()).transform_error(refused_in(rhino_display_pool_geometries, index));
        });
    });
}

}
