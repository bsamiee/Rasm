#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Placed_primitive {
    rhino_primitive primitive{.data = {.point = {}}, .kind = rhino_primitive_kind_point};
    ON_3dPoint origin{ON_3dPoint::Origin};
    std::uint32_t copies{1U};
    ON_3dVector offset{ON_3dVector::ZeroVector};
    double rotation{};
    bool visible{true};
    rhino_input input{};
    rhino_range secondary{};
    rhino_part_flags flags{};

    auto part(std::uint32_t index) const -> rhino_part {
        const auto place = [](const auto& point) static -> rhino_place {
            return {.x = {.constant = point.x}, .y = {.constant = point.y}, .z = {.constant = point.z}};
        };
        return {
            .frame = rhino::values::plane_record(ON_xy_plane),
            .origin = place(origin),
            .repeat_offset = place(offset),
            .shown = {.constant = visible ? 1.0 : 0.0},
            .repeat = {.constant = static_cast<double>(copies)},
            .repeat_rotation = {.constant = rotation},
            .input = input,
            .primitives = {.first = index, .count = 1U},
            .secondary = secondary,
            .negative_y = index,
            .positive_y = index,
            .group = index,
            .flags = flags
        };
    }
};

struct Evaluated_list {
    std::vector<rhino_component> components{};
    std::vector<double> values{};
    rhino_presence_flags presence{};
    double dpi{1.0};
    std::vector<rhino_scalar> scalars{};
    std::vector<rhino_rail> rails{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto evaluated_list(const CRhinoViewport& viewport, double pickbox_radius, std::span<const Placed_primitive> placed, const Evaluated_list& options = {})
    -> std::expected<std::shared_ptr<rhino::interactive::scene::List>, rhino::interactive::scene::Refusal> {
    const ON_Viewport& camera = viewport.VP();
    ON_Xform world_to_camera;
    ON_Xform world_to_screen;
    ON_Xform screen_to_world;
    ON_4iRect port{};
    const ON_Xform clip = camera.ClipModXform();
    const auto usable = [](int from, int to) static {
        const auto span = static_cast<std::int64_t>(to) - from;
        return span != 0 && span >= -std::numeric_limits<int>::max() && span <= std::numeric_limits<int>::max();
    };
    const bool projected = camera.GetXform(ON::world_cs, ON::camera_cs, world_to_camera) && world_to_camera.IsValid()
                           && camera.GetXform(ON::world_cs, ON::screen_cs, world_to_screen) && world_to_screen.IsValid()
                           && camera.GetXform(ON::screen_cs, ON::world_cs, screen_to_world) && screen_to_world.IsValid() && clip.IsValid()
                           && camera.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) && usable(port.left, port.right) && usable(port.top, port.bottom);
    const auto rows_of = [&] {
        const auto defaults = std::vector<double>(options.values.empty() ? options.components.size() : 0U);
        const std::span values = options.values.empty() ? std::span{defaults} : std::span{options.values};
        const auto parts = std::views::zip_transform(&Placed_primitive::part, placed, rhino::interactive::scene::indices_of(placed)) | std::ranges::to<std::vector>();
        const auto primitives = placed | std::views::transform(&Placed_primitive::primitive) | std::ranges::to<std::vector>();
        const auto surface = [](std::size_t) static { return rhino_state_style{.opacity = {.constant = 1.0}}; };
        const auto styles = [&]<std::size_t... States>(std::index_sequence<States...>) {
            return std::array{rhino_style{.states = {surface(States)...}, .pickbox_radius = pickbox_radius}};
        }(std::make_index_sequence<std::extent_v<decltype(rhino_style::states)>>{});
        const std::array fonts{rhino_font{
            .weight = static_cast<rhino_font_weight>(ON_Font::Default.FontWeight()),
            .style = static_cast<rhino_font_style>(ON_Font::Default.FontStyle()),
            .stretch = static_cast<rhino_font_stretch>(ON_Font::Default.FontStretch())
        }};
        const std::array formats{rhino_format{.factor = 1.0, .kind = rhino_format_kind_number, .angle = static_cast<rhino_angle_format>(ON_DimStyle::Default.AngleFormat())}};
        const auto pool_of = [](const std::ranges::contiguous_range auto& pool) static -> rhino_span { return {.data = std::ranges::data(pool), .count = std::ranges::size(pool)}; };
        const std::array pools{
            std::pair{rhino_display_pool_components, pool_of(options.components)},
            std::pair{rhino_display_pool_values, pool_of(values)},
            std::pair{rhino_display_pool_styles, pool_of(styles)},
            std::pair{rhino_display_pool_fonts, pool_of(fonts)},
            std::pair{rhino_display_pool_formats, pool_of(formats)},
            std::pair{rhino_display_pool_primitives, pool_of(primitives)},
            std::pair{rhino_display_pool_parts, pool_of(parts)},
            std::pair{rhino_display_pool_scalars, pool_of(options.scalars)},
            std::pair{rhino_display_pool_rails, pool_of(options.rails)}
        };
        const auto span_at = [&](std::size_t index) {
            const auto found = std::ranges::find_if(pools, [index](const auto& pool) { return std::to_underlying(pool.first) == index; });
            return found == pools.end() ? rhino_span{} : found->second;
        };
        const auto spec = [&]<std::size_t... Indices>(std::index_sequence<Indices...>) {
            return rhino_display_list{.pools = {span_at(Indices)...}, .scale = 1.0, .presence = options.presence};
        }(std::make_index_sequence<std::extent_v<decltype(rhino_display_list::pools)>>{});
        const decltype(rhino::viewport::Displays::drawings) drawings{1U};
        return rhino::interactive::scene::validate_list_rows(drawings, spec, std::nullopt).and_then(rhino::interactive::scene::prepare_list_parts);
    };
    return rhino::values::require(projected, rhino::values::Rhino_error::invalid)
        .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts))
        .and_then([&] {
            return rhino::values::require(ON_IsValidPositiveNumber(options.dpi) && ON_IsValidPositiveNumber(1.0 / options.dpi) && ON_IsValid(pickbox_radius) && pickbox_radius >= 0.0
                    && ON_IsValid(pickbox_radius * options.dpi),
                rhino::values::Rhino_error::invalid)
                .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_styles));
        })
        .and_then([&] {
            const std::array pools{
                std::pair{rhino_display_pool_parts, placed.size()},
                std::pair{rhino_display_pool_components, options.components.size()},
                std::pair{rhino_display_pool_values, options.values.size()},
                std::pair{rhino_display_pool_scalars, options.scalars.size()},
                std::pair{rhino_display_pool_rails, options.rails.size()}
            };
            return rhino::values::each(pools, [](const auto& pool) static {
                return rhino::values::require(std::in_range<std::uint32_t>(pool.second), rhino::values::Rhino_error::out_of_range)
                    .transform_error(rhino::interactive::scene::refused_in(pool.first));
            });
        })
        .and_then([&] {
            const auto invalid = std::ranges::find_if_not(placed, [](const Placed_primitive& item) static {
                return item.origin.IsValid() && item.offset.IsValid() && ON_IsValid(item.rotation);
            });
            return rhino::values::require(invalid == placed.end(), rhino::values::Rhino_error::invalid)
                .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts, static_cast<std::uint32_t>(invalid - placed.begin())));
        })
        .and_then(rows_of)
        .transform([&](rhino::interactive::scene::Rows rows) {
            auto list = std::make_shared<rhino::interactive::scene::List>(rhino::values::Registration{rhino_display_callbacks{}},
                std::weak_ptr<rhino::interactive::scene::Scene>{},
                rhino_handle{},
                std::make_shared<const rhino::interactive::scene::Rows>());
            const auto projection = std::bit_cast<std::array<std::array<double, 4>, 4>>(world_to_screen.m_xform);
            const rhino::interactive::scene::View view{
                .viewport = camera,
                .id = viewport.ViewportId(),
                .projection = {.camera = world_to_camera, .device = {projection[0], projection[1], projection[3]}, .clip = clip},
                .device = world_to_screen,
                .local = screen_to_world,
                .port = port,
                .dpi = options.dpi,
                .serial = viewport.RuntimeSerialNumber()
            };
            constexpr rhino::interactive::scene::Clock::time_point at{};
            rhino::interactive::scene::define(*list, std::move(rows), at);
            rhino::interactive::scene::prepare(*list, view, at);
            return list;
        });
}

}
