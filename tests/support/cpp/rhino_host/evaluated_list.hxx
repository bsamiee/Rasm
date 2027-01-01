#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>

#include "data/outcomes/requirements.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/registrations.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"

namespace test {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr rhino_display_callbacks display_callbacks{
    .on = [](void*, const rhino_display_event*) static noexcept { return rhino_status_done; }, .released = [](void*) static noexcept {}, .context = nullptr, .paint = nullptr, .picture = nullptr
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_primitive {
    static constexpr auto point_at(rhino_place at = {}) -> rhino_primitive { return {.data = {.point = at}, .kind = rhino_primitive_kind_point}; }

    double rotation{};
    ON_3dPoint origin{ON_3dPoint::Origin};
    ON_3dVector offset{ON_3dVector::ZeroVector};
    rhino_input input{};
    rhino_primitive primitive = point_at();
    std::uint32_t copies{1U};
    rhino_part_flags flags{};
    rhino_range secondary{};
    bool visible{true};

    static auto place(const auto& point) noexcept -> rhino_place { return {.x = {.constant = point.x}, .y = {.constant = point.y}, .z = {.constant = point.z}}; }

    auto part(std::uint32_t index) const -> rhino_part {
        return {
            .xaxis = {.x = 1.0},
            .yaxis = {.y = 1.0},
            .origin = place(origin),
            .repeat_offset = place(offset),
            .shown = {.constant = static_cast<double>(visible)},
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

struct Display_list {
    std::vector<rhino_part> parts{};
    std::vector<rhino_primitive> primitives{};
    std::vector<rhino_component> components{};
    std::vector<rhino_detent> detents{};
    std::vector<double> values = std::vector<double>(components.size());
    std::vector<rhino_operation> operations{};
    std::vector<rhino_scalar> scalars{};
    std::vector<rhino_piece> pieces{};
    std::vector<rhino_format> formats{};
    std::vector<rhino_graduation> graduations{};
    std::vector<rhino_stop> stops{};
    std::vector<rhino_style> styles{};
    std::vector<rhino_font> fonts{};
    std::vector<rhino_readout_run> readout_runs{};
    std::vector<rhino_track> tracks{};
    std::vector<rhino_motion> motions{};
    std::vector<rhino_join> joins{};
    std::vector<rhino_drag> drags{};
    std::vector<std::uint16_t> characters{};
    std::vector<const void*> geometries{};
    rhino_presence_flags presence{};
    std::uint32_t alternate{};

    auto spec() const& noexcept [[clang::lifetimebound]] -> rhino_display_list {
        rhino_display_list list{.scale = 1.0, .presence = presence, .alternate = alternate};
        const auto bind = [&list](
                              rhino_display_pool pool, const auto& rows) { std::span{list.pools}[std::to_underlying(pool)] = {.data = static_cast<const void*>(rows.data()), .count = rows.size()}; };
        bind(rhino_display_pool_parts, parts);
        bind(rhino_display_pool_primitives, primitives);
        bind(rhino_display_pool_components, components);
        bind(rhino_display_pool_detents, detents);
        bind(rhino_display_pool_values, values);
        bind(rhino_display_pool_operations, operations);
        bind(rhino_display_pool_scalars, scalars);
        bind(rhino_display_pool_pieces, pieces);
        bind(rhino_display_pool_formats, formats);
        bind(rhino_display_pool_graduations, graduations);
        bind(rhino_display_pool_stops, stops);
        bind(rhino_display_pool_styles, styles);
        bind(rhino_display_pool_fonts, fonts);
        bind(rhino_display_pool_readout_runs, readout_runs);
        bind(rhino_display_pool_tracks, tracks);
        bind(rhino_display_pool_motions, motions);
        bind(rhino_display_pool_joins, joins);
        bind(rhino_display_pool_drags, drags);
        bind(rhino_display_pool_characters, characters);
        bind(rhino_display_pool_geometries, geometries);
        return list;
    }

    auto append_program(std::ranges::input_range auto&& body) -> rhino_range {
        const auto start = operations.size();
        operations.append_range(std::forward<decltype(body)>(body));
        return {.first = static_cast<std::uint32_t>(start), .count = static_cast<std::uint32_t>(operations.size() - start)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto scene() -> std::shared_ptr<rhino::widgets::Scene> {
    constexpr auto list_pool = 1U + rhino::viewport::Displays::pool_count;
    return std::make_shared<rhino::widgets::Scene>(std::make_shared<rhino::viewport::Displays>(1U), list_pool, list_pool + 1U);
}

inline auto default_font() -> rhino_font {
    return {.weight = std::to_underlying(ON_Font::Default.FontWeight()), .style = std::to_underlying(ON_Font::Default.FontStyle()), .stretch = std::to_underlying(ON_Font::Default.FontStretch())};
}

inline auto opaque_style(double pickbox_radius) -> rhino_style {
    rhino_style style{.pickbox_radius = pickbox_radius};
    std::ranges::fill(style.states, rhino_state_style{.opacity = {.constant = 1.0}});
    return style;
}

inline auto pipeline_view(CRhinoViewport& viewport, CDisplayPipelineAttributes& attributes) -> std::optional<rhino::widgets::View> {
    CRhinoDisplayPipeline pipeline{viewport};
    pipeline.VP() = viewport.VP();
    pipeline.SetDpiScale(1.0F);
    auto* const previous = std::exchange(pipeline.m_pDisplayAttrs, &attributes);
    const auto restore = boost::scope::make_scope_exit([&] noexcept { pipeline.m_pDisplayAttrs = previous; });
    return viewport.VP().IsValid() ? rhino::widgets::view_of(pipeline) : std::nullopt;
}

inline auto evaluated_list(const CRhinoViewport& viewport, double pickbox_radius, std::span<const Placed_primitive> placed, Display_list data = {}, double dpi = 1.0)
    -> std::expected<std::shared_ptr<rhino::widgets::List>, rhino::widgets::Refusal> {
    const ON_Viewport& camera = viewport.VP();
    rhino::widgets::View view{
        .viewport = camera,
        .document = viewport.DocumentRuntimeSerialNumber(),
        .id = viewport.ViewportId(),
        .projection = {},
        .device = {},
        .local = {},
        .dpi = dpi,
        .serial = viewport.RuntimeSerialNumber()
    };
    const auto transform = [&camera](ON::coordinate_system from, ON::coordinate_system to, ON_Xform& matrix) { return camera.GetXform(from, to, matrix) && matrix.IsValid(); };
    auto& port = view.port;
    const bool projected = transform(ON::world_cs, ON::camera_cs, view.projection.camera) && transform(ON::world_cs, ON::clip_cs, view.projection.clip.emplace())
                           && transform(ON::world_cs, ON::screen_cs, view.device) && transform(ON::screen_cs, ON::world_cs, view.local)
                           && camera.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto rows = [&] {
        data.parts = rhino::widgets::indices_of(placed) | std::views::transform([placed](std::uint32_t index) { return placed[index].part(index); }) | std::ranges::to<std::vector>();
        data.primitives = placed | std::views::transform(&Placed_primitive::primitive) | std::ranges::to<std::vector>();
        data.styles = {opaque_style(pickbox_radius)};
        data.fonts = {default_font()};
        data.formats = {{.factor = 1.0, .kind = rhino_format_kind_number, .angle = static_cast<rhino_angle_format>(ON_DimStyle::Default.AngleFormat())}};
        const decltype(rhino::viewport::Displays::drawings) drawings{1U};
        return rhino::widgets::validate_list_rows(drawings, data.spec(), std::nullopt);
    };
    return data::outcomes::require(projected, rhino::values::Rhino_error::invalid)
        .transform_error(rhino::widgets::refused_in(rhino_display_pool_parts))
        .and_then(rows)
        .and_then(rhino::widgets::prepare_list_parts)
        .transform([&view](rhino::widgets::Rows prepared) {
            auto list = std::make_shared<rhino::widgets::List>(
                rhino::values::Registration{display_callbacks}, std::weak_ptr<rhino::widgets::Scene>{}, rhino_handle{}, std::make_shared<const rhino::widgets::Rows>());
            constexpr rhino::widgets::Clock::time_point at{};
            rhino::widgets::define(*list, std::move(prepared), at);
            rhino::widgets::prepare(*list, view, at);
            return list;
        });
}

}
