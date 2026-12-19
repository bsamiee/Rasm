#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"

namespace test {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr rhino_display_callbacks display_callbacks{
    .on = [](void*, const rhino_display_event*) static noexcept { return rhino_status_done; }, .released = [](void*) static noexcept {}, .context = nullptr
};

// --- [MODELS] --------------------------------------------------------------------------

struct Placed_primitive {
    static constexpr auto point_at(rhino_place at) -> rhino_primitive {
        return {.data = {.point = at}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U};
    }

    double rotation{};
    ON_3dPoint origin{ON_3dPoint::Origin};
    ON_3dVector offset{ON_3dVector::ZeroVector};
    rhino_input input{};
    rhino_primitive primitive = point_at({});
    std::uint32_t copies{1U};
    rhino_part_flags flags{};
    rhino_range secondary{};
    bool visible{true};

    static constexpr auto command(rhino_input_kind kind, double choice = 0.0) -> rhino_input {
        rhino_input input{};
        input.kind = kind;
        input.choice = choice;
        return input;
    }

    auto part(std::uint32_t index) const -> rhino_part {
        const auto place = [](const auto& point) static -> rhino_place {
            return {.x = {.constant = point.x, .program = {}}, .y = {.constant = point.y, .program = {}}, .z = {.constant = point.z, .program = {}}};
        };
        rhino_part posed{};
        posed.frame = rhino::values::plane_record(ON_xy_plane);
        posed.origin = place(origin);
        posed.repeat_offset = place(offset);
        posed.shown.constant = static_cast<double>(visible);
        posed.repeat.constant = static_cast<double>(copies);
        posed.repeat_rotation.constant = rotation;
        posed.input = input;
        posed.primitives = {.first = index, .count = 1U};
        posed.secondary = secondary;
        posed.negative_y = posed.positive_y = posed.group = index;
        posed.flags = flags;
        return posed;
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

inline auto set_pool(rhino_display_list& list, rhino_display_pool pool, std::ranges::borrowed_range auto&& items) -> void {
    const std::span rows{std::forward<decltype(items)>(items)};
    std::span{list.pools}[std::to_underlying(pool)] = {.data = std::as_bytes(rows).data(), .count = rows.size()};
}

inline auto evaluated_list(const CRhinoViewport& viewport, double pickbox_radius, std::span<const Placed_primitive> placed, const Evaluated_list& options = {})
    -> std::expected<std::shared_ptr<rhino::interactive::scene::List>, rhino::interactive::scene::Refusal> {
    const ON_Viewport& camera = viewport.VP();
    rhino::interactive::scene::View view{
        .viewport = camera,
        .id = viewport.ViewportId(),
        .projection = {.camera = {}, .clip = camera.ClipModXform()},
        .device = {},
        .local = {},
        .dpi = options.dpi,
        .serial = viewport.RuntimeSerialNumber()
    };
    const auto transform = [&camera](ON::coordinate_system from, ON::coordinate_system to, ON_Xform& matrix) { return camera.GetXform(from, to, matrix) && matrix.IsValid(); };
    const auto usable = [](int from, int to) static {
        const auto extent = std::abs(std::int64_t{to} - from);
        return extent > 0 && extent <= std::numeric_limits<int>::max();
    };
    auto& port = view.port;
    const bool projected = transform(ON::world_cs, ON::camera_cs, view.projection.camera) && transform(ON::world_cs, ON::screen_cs, view.device) && transform(ON::screen_cs, ON::world_cs, view.local)
                           && view.projection.clip.IsValid() && camera.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) && usable(port.left, port.right)
                           && usable(port.top, port.bottom);
    const bool scaled = ON_IsValidPositiveNumber(view.dpi) && ON_IsValidPositiveNumber(1.0 / view.dpi) && ON_IsValid(pickbox_radius) && pickbox_radius >= 0.0 && ON_IsValid(pickbox_radius * view.dpi);
    const std::array pools{
        std::pair{rhino_display_pool_parts, placed.size()},
        std::pair{rhino_display_pool_components, options.components.size()},
        std::pair{rhino_display_pool_values, options.values.size()},
        std::pair{rhino_display_pool_scalars, options.scalars.size()},
        std::pair{rhino_display_pool_rails, options.rails.size()}
    };
    const auto part_at = [placed](std::uint32_t index) {
        const auto& item = placed[index];
        return rhino::values::require(item.origin.IsValid() && item.offset.IsValid() && ON_IsValid(item.rotation), rhino::values::Rhino_error::invalid)
            .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts, index))
            .transform([&item, index] { return item.part(index); });
    };
    const auto rows_of = [&](const std::vector<rhino_part>& parts) {
        const std::vector<double> defaults(options.values.empty() ? options.components.size() : 0U);
        const auto primitives = placed | std::views::transform(&Placed_primitive::primitive) | std::ranges::to<std::vector>();
        auto styles = std::array{rhino_style{}};
        rhino_state_style surface{};
        surface.opacity.constant = 1.0;
        std::ranges::fill(styles.front().states, surface);
        styles.front().pickbox_radius = pickbox_radius;
        const std::array fonts{rhino_font{
            .family = {},
            .weight = std::to_underlying(ON_Font::Default.FontWeight()),
            .style = std::to_underlying(ON_Font::Default.FontStyle()),
            .stretch = std::to_underlying(ON_Font::Default.FontStretch()),
            .reserved = 0U
        }};
        auto formats = std::array{rhino_format{}};
        formats.front().factor = 1.0;
        formats.front().kind = rhino_format_kind_number;
        formats.front().angle = std::to_underlying(ON_DimStyle::Default.AngleFormat());
        rhino_display_list spec{};
        spec.scale = 1.0;
        spec.presence = options.presence;
        set_pool(spec, rhino_display_pool_components, options.components);
        set_pool(spec, rhino_display_pool_values, options.values.empty() ? defaults : options.values);
        set_pool(spec, rhino_display_pool_styles, styles);
        set_pool(spec, rhino_display_pool_fonts, fonts);
        set_pool(spec, rhino_display_pool_formats, formats);
        set_pool(spec, rhino_display_pool_primitives, primitives);
        set_pool(spec, rhino_display_pool_parts, parts);
        set_pool(spec, rhino_display_pool_scalars, options.scalars);
        set_pool(spec, rhino_display_pool_rails, options.rails);
        const decltype(rhino::viewport::Displays::drawings) drawings{1U};
        return rhino::interactive::scene::validate_list_rows(drawings, spec, std::nullopt);
    };
    return rhino::values::require(projected, rhino::values::Rhino_error::invalid)
        .transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_parts))
        .and_then([scaled] { return rhino::values::require(scaled, rhino::values::Rhino_error::invalid).transform_error(rhino::interactive::scene::refused_in(rhino_display_pool_styles)); })
        .and_then([&pools] {
            return rhino::values::each(pools, [](const auto& pool) static {
                return rhino::values::require(std::in_range<std::uint32_t>(pool.second), rhino::values::Rhino_error::out_of_range).transform_error(rhino::interactive::scene::refused_in(pool.first));
            });
        })
        .and_then([&] { return rhino::values::traverse(rhino::interactive::scene::indices_of(placed), part_at); })
        .and_then(rows_of)
        .and_then(rhino::interactive::scene::prepare_list_parts)
        .transform([&view](rhino::interactive::scene::Rows rows) {
            auto list = std::make_shared<rhino::interactive::scene::List>(
                rhino::values::Registration{display_callbacks}, std::weak_ptr<rhino::interactive::scene::Scene>{}, rhino_handle{}, std::make_shared<const rhino::interactive::scene::Rows>());
            const auto [x, y, _, w] = std::bit_cast<std::array<std::array<double, 4>, 4>>(view.device.m_xform);
            view.projection.device = {x, y, w};
            constexpr rhino::interactive::scene::Clock::time_point at{};
            rhino::interactive::scene::define(*list, std::move(rows), at);
            rhino::interactive::scene::prepare(*list, view, at);
            return list;
        });
}

}
