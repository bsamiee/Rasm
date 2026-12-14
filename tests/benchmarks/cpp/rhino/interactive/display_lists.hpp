#pragma once

#include <RhinoSdkDisplayPipeline_GDI.h>
#include <benchmark/state.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "../runtime.hpp"
#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "cases.hpp"
#include "rhino/core/runtime.h"
#include "rhino/interactive/lists.h"

namespace rasm::bench::interactive {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t list_components = 64U;
inline constexpr double pickbox_radius = 16.0;
inline constexpr std::array<std::uint16_t, 9> font_family{u'H', u'e', u'l', u'v', u'e', u't', u'i', u'c', u'a'};

inline constexpr std::size_t pointer_count = 256U;

// --- [MODELS] --------------------------------------------------------------------------

struct Frustum {
    ON::view_projection kind;
    double half_width;
    double half_height;
};

struct Display_list {
    std::vector<rasm_rhino_part> parts;
    std::vector<rasm_rhino_primitive> primitives;
    std::vector<rasm_rhino_operation> operations;
    std::vector<rasm_rhino_component> components;
    std::vector<double> values;
    std::array<rasm_rhino_drag, 1> drags;
    std::vector<rasm_rhino_motion> motions{};
    std::array<rasm_rhino_format, 1> formats;
    std::array<rasm_rhino_font, 1> fonts;
    std::array<rasm_rhino_style, 1> styles;

    auto spec() const noexcept -> rasm_rhino_display_list {
        rasm_rhino_display_list list{};
        list.scale = 1.0;
        const auto bind = [&list](rasm_rhino_display_pool pool, const auto& rows) {
            std::span{list.pools}[std::to_underlying(pool)] = {.data = std::ranges::data(rows), .count = std::ranges::size(rows)};
        };
        bind(rasm_rhino_display_pool_drags, drags);
        bind(rasm_rhino_display_pool_motions, motions);
        bind(rasm_rhino_display_pool_parts, parts);
        bind(rasm_rhino_display_pool_primitives, primitives);
        bind(rasm_rhino_display_pool_components, components);
        bind(rasm_rhino_display_pool_values, values);
        bind(rasm_rhino_display_pool_operations, operations);
        bind(rasm_rhino_display_pool_formats, formats);
        bind(rasm_rhino_display_pool_styles, styles);
        bind(rasm_rhino_display_pool_fonts, fonts);
        bind(rasm_rhino_display_pool_characters, font_family);
        return list;
    }

    auto spread_at(std::uint32_t part) const -> ON_3dPoint {
        const rasm_rhino_place& origin = parts[part].origin;
        return ON_3dPoint{operations[origin.x.program.first].constant, origin.y.constant, origin.z.constant};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operation(rasm_rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t axis = 0U) noexcept -> rasm_rhino_operation {
    return {.constant = 0.0, .component = component, .axis = axis, .kind = kind, .reserved = 0U};
}

constexpr auto constant(double value) noexcept -> rasm_rhino_operation { return {.constant = value, .component = 0U, .axis = 0U, .kind = rasm_rhino_operation_kind_constant, .reserved = 0U}; }

constexpr auto scalar(double value) noexcept -> rasm_rhino_scalar { return {.constant = value, .program = {}}; }

constexpr auto parent_of(std::uint32_t part) noexcept -> std::uint32_t { return (part - 1U) / 2U; }

inline auto world_plane(double angle) noexcept -> rasm_rhino_plane {
    return {
        .origin = {},
        .xaxis = {.x = std::cos(angle), .y = std::sin(angle), .z = 0.0},
        .yaxis = {.x = -std::sin(angle), .y = std::cos(angle), .z = 0.0},
        .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .equation = {0.0, 0.0, 1.0, 0.0},
    };
}

inline auto chained(std::uint32_t part, std::uint32_t first, std::uint32_t) -> std::vector<rasm_rhino_operation> {
    return part == 0U ? std::vector{constant(1.0)}
                      : std::vector{operation(rasm_rhino_operation_kind_placed, parent_of(part)), operation(rasm_rhino_operation_kind_component, first), operation(rasm_rhino_operation_kind_add)};
}

inline auto spread(std::uint32_t part, std::uint32_t, std::uint32_t) -> std::vector<rasm_rhino_operation> { return {constant(static_cast<double>(part % 80U) - 40.0)}; }

inline auto sector_of(Deterministic_lcg& lcg) -> rasm_rhino_primitive {
    const double outer = 2.5 + (lcg.next_unit() * 4.0);
    const double angle = lcg.next_unit() * ON_2PI;
    const double sweep = 0.5 + (lcg.next_unit() * (ON_2PI - 0.6));
    return {
        .data =
            {
                .sector =
                    {
                        .plane = world_plane(angle),
                        .origin = {.x = scalar(0.0), .y = scalar(0.0), .z = scalar(0.0)},
                        .inner = scalar(0.5 * outer),
                        .outer = scalar(outer),
                        .from = scalar(0.0),
                        .to = scalar(sweep),
                        .start_arrow = 0,
                        .end_arrow = 0,
                    },
            },
        .fill = {},
        .kind = rasm_rhino_primitive_kind_sector,
        .reserved = 0U,
    };
}

inline auto marker_of(Deterministic_lcg&) -> rasm_rhino_primitive {
    return {.data = {.point = {.x = scalar(0.0), .y = scalar(0.0), .z = scalar(0.0)}}, .fill = {}, .kind = rasm_rhino_primitive_kind_point, .reserved = 0U};
}

inline auto display_list_of(std::uint32_t count, std::uint32_t components, Deterministic_lcg& lcg, auto origin_of, auto primitive_of, rasm_rhino_frame_kind odd_frame = rasm_rhino_frame_kind_model)
    -> Display_list {
    const auto programs = std::views::indices(count) | std::views::transform([&](std::uint32_t part) {
        const auto first = static_cast<std::uint32_t>(lcg.next_index(components));
        const auto second = static_cast<std::uint32_t>(lcg.next_index(components));
        return origin_of(part, first, second);
    }) | std::ranges::to<std::vector>();
    const auto lengths = programs | std::views::transform([](const auto& program) { return static_cast<std::uint32_t>(program.size()); }) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> firsts(lengths.size());
    std::exclusive_scan(lengths.begin(), lengths.end(), firsts.begin(), 0U);
    rasm_rhino_style style{};
    style.pickbox_radius = pickbox_radius;
    std::ranges::for_each(style.states, [](rasm_rhino_state_style& state) { state.opacity = scalar(1.0); });
    rasm_rhino_format format{};
    format.factor = 1.0;
    format.kind = rasm_rhino_format_kind_number;
    format.angle = static_cast<rasm_rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
    return Display_list{
        .parts = std::views::zip_transform(
                     [&lcg, odd_frame](std::uint32_t index, std::uint32_t first, std::uint32_t length) {
                         return rasm_rhino_part{
                             .frame = world_plane(0.0),
                             .origin = {.x = {.constant = 0.0, .program = {.first = first, .count = length}}, .y = scalar(lcg.next_signed_unit() * 40.0), .z = scalar(lcg.next_signed_unit() * 20.0)},
                             .repeat_offset = {},
                             .shown = scalar(1.0),
                             .repeat = scalar(1.0),
                             .repeat_rotation = {},
                             .input = {.choice = 0.0, .joins = {}, .places = {}, .drag = 0U, .component = 0U, .edit = 0U, .candidate_style = 0U, .onto = 0U, .kind = rasm_rhino_input_kind_hold},
                             .primitives = {.first = index, .count = 1U},
                             .motions = {},
                             .readout = {},
                             .tooltip = {},
                             .step = {},
                             .secondary = {},
                             .projection = {},
                             .group = index,
                             .style = 0U,
                             .readout_style = 0U,
                             .frame_kind = index % 2U == 0U ? rasm_rhino_frame_kind_model : odd_frame,
                             .flags = rasm_rhino_part_flags_none,
                             .reserved = 0U,
                         };
                     },
                     std::views::indices(count),
                     firsts,
                     lengths)
                 | std::ranges::to<std::vector>(),
        .primitives = std::views::indices(count) | std::views::transform([&](std::uint32_t) { return primitive_of(lcg); }) | std::ranges::to<std::vector>(),
        .operations = programs | std::views::join | std::ranges::to<std::vector>(),
        .components = std::vector<rasm_rhino_component>(components),
        .values = std::views::indices(components) | std::views::transform([&lcg](std::uint32_t) { return 1.5 + (lcg.next_unit() * 6.0); }) | std::ranges::to<std::vector>(),
        .drags = {},
        .formats = {format},
        .fonts =
            {
                rasm_rhino_font{
                    .family = {.first = 0U, .count = static_cast<std::uint32_t>(font_family.size())},
                    .weight = static_cast<rasm_rhino_font_weight>(ON_Font::Weight::Normal),
                    .style = static_cast<rasm_rhino_font_style>(ON_Font::Style::Upright),
                    .stretch = static_cast<rasm_rhino_font_stretch>(ON_Font::Stretch::Medium),
                    .reserved = 0U,
                },
            },
        .styles = {style},
    };
}

inline auto draggable(Display_list list) -> Display_list {
    constexpr std::uint32_t axes = 3U;
    list.motions = {
        rasm_rhino_motion{
            .plane = world_plane(0.0),
            .origin = {},
            .spans = {},
            .components = {.first = 0U, .count = axes},
            .rail = 0U,
            .axes = (1U << axes) - 1U,
            .kind = rasm_rhino_motion_kind_translate,
            .flags = rasm_rhino_motion_flags_none,
        },
    };
    list.drags.front().motions = {.first = 0U, .count = 1U};
    std::ranges::for_each(list.components | std::views::take(axes), [](rasm_rhino_component& component) { component.range = std::bit_cast<rasm_rhino_interval>(ON_Interval{-1000.0, 1000.0}); });
    return list;
}

inline auto callbacks_for(std::size_t& releases) -> rasm_rhino_display_callbacks {
    return {.on = [](void*, const rasm_rhino_display_event*) { return rasm_rhino_status_done; }, .released = [](void* context) { ++*static_cast<std::size_t*>(context); }, .context = &releases};
}

inline auto with_list(benchmark::State& state, const Display_list& fixture, auto work) -> void {
    std::size_t releases{};
    const auto session = open_session();
    const auto spec = fixture.spec();
    rasm_rhino_handle handle{};
    const auto added = session && rasm_rhino_display_list_add(session.get(), &spec, callbacks_for(releases), &handle) == rasm_rhino_status_done ? std::optional{handle} : std::nullopt;
    verify_oracle(state, added.has_value(), "Rhino refused the display list");
    std::ranges::for_each(added, [&](auto list) {
        work(session.get(), list);
        verify_oracle(state, rasm_rhino_release(session.get(), list) == rasm_rhino_status_done && releases == 1U, "display-list callback ownership was not released exactly once");
    });
}

inline auto bounds_of(rasm_rhino_session& session, rasm_rhino_handle list) -> ON_BoundingBox {
    rasm_rhino_bounding_box bounds{};
    return rasm_rhino_display_list_bounds_read(&session, list, &bounds) == rasm_rhino_status_done ? std::bit_cast<ON_BoundingBox>(bounds) : ON_BoundingBox::EmptyBoundingBox;
}

// --- [FRAMES]

inline auto screen_of(CRhinoViewport& viewport, Projection projection) -> std::optional<ON_Xform> {
    const auto [kind, width, height] = [projection] -> Frustum {
        switch (projection) {
        case Projection::perspective:
            return {.kind = ON::perspective_view, .half_width = 1.6, .half_height = 0.9};
        case Projection::parallel:
            return {.kind = ON::parallel_view, .half_width = 80.0, .half_height = 45.0};
        }
    }();
    ON_Viewport projected;
    ON_Xform world_to_screen;
    const bool configured = projected.SetProjection(kind) && projected.SetCameraLocation(ON_3dPoint{45.0, -55.0, 38.0}) && projected.SetCameraDirection(ON_3dVector{-45.0, 55.0, -38.0})
                            && projected.SetCameraUp(ON_3dVector::ZAxis) && projected.SetFrustum(-width, width, -height, height, 1.0, 400.0) && projected.SetScreenPort(0, 1920, 1080, 0, 0, 1)
                            && viewport.SetVP(projected, FALSE, FALSE) && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, world_to_screen);
    return configured ? std::optional{world_to_screen} : std::nullopt;
}

inline auto with_frame(benchmark::State& state, std::uint32_t serial, Projection projection, auto work) -> void {
    auto* const created = CRhinoView::FromRuntimeSerialNumber(CRhinoView::CreateView(serial, nullptr, false));
    const auto view = created == nullptr ? std::nullopt : std::optional<CRhinoView&>{*created};
    verify_oracle(state, view.has_value(), "Rhino could not create a hidden view for the display pipeline");
    std::ranges::for_each(view, [&](CRhinoView& window) {
        auto& viewport = window.ActiveViewport();
        const auto screen = screen_of(viewport, projection);
        CRhinoDisplayPipeline_GDI pipeline{window, viewport};
        pipeline.SetFrameSize(1920, 1080);
        const bool opened = screen && pipeline.OpenPipeline();
        const auto close = boost::scope::make_scope_exit([&] { pipeline.ClosePipeline(); }, opened);
        const auto ready = opened && pipeline.GetRhinoVP() != nullptr && pipeline.DisplayAttrs() != nullptr ? screen : std::nullopt;
        verify_oracle(state, ready.has_value(), "the offscreen viewport lacks a projected display pipeline");
        std::ranges::for_each(ready, [&](const ON_Xform& transform) { work(pipeline, viewport, transform); });
    });
}

}
