#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/library_session.hpp"
#include "rhino/runtime.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace bench::interactive {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program_kind : std::uint8_t { shared, chained };

enum class Drag_coupling : std::uint8_t { steady, coupled };

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t interactive_seed = 0x9E3779B9U;
inline constexpr std::uint32_t list_components = 64U;
inline constexpr double default_pickbox_radius = 6.0;
inline constexpr std::array<std::uint16_t, 9> font_family{u'H', u'e', u'l', u'v', u'e', u't', u'i', u'c', u'a'};

// --- [MODELS] --------------------------------------------------------------------------

struct Display_list {
    std::vector<rhino_part> parts;
    std::vector<rhino_primitive> primitives;
    std::vector<rhino_operation> operations;
    std::vector<rhino_component> components;
    std::vector<rhino_landmark> landmarks{};
    std::vector<double> values;
    std::array<rhino_drag, 1> drags;
    std::vector<rhino_motion> motions{};
    std::array<rhino_format, 1> formats;
    std::array<rhino_font, 1> fonts;
    std::array<rhino_style, 1> styles;

    auto spec() const noexcept -> rhino_display_list {
        rhino_display_list list{};
        list.scale = 1.0;
        const auto bind = [&list](rhino_display_pool pool, const auto& rows) { std::span{list.pools}[std::to_underlying(pool)] = {.data = std::ranges::data(rows), .count = std::ranges::size(rows)}; };
        bind(rhino_display_pool_drags, drags);
        bind(rhino_display_pool_motions, motions);
        bind(rhino_display_pool_parts, parts);
        bind(rhino_display_pool_primitives, primitives);
        bind(rhino_display_pool_components, components);
        bind(rhino_display_pool_landmarks, landmarks);
        bind(rhino_display_pool_values, values);
        bind(rhino_display_pool_operations, operations);
        bind(rhino_display_pool_formats, formats);
        bind(rhino_display_pool_styles, styles);
        bind(rhino_display_pool_fonts, fonts);
        bind(rhino_display_pool_characters, font_family);
        return list;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operation(rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t axis = 0U) noexcept -> rhino_operation {
    return {.constant = 0.0, .ordinate = 0.0, .component = component, .axis = axis, .kind = kind, .second = 0U};
}

constexpr auto constant(double value) noexcept -> rhino_operation { return {.constant = value, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = rhino_operation_kind_constant, .second = 0U}; }

constexpr auto scalar(double value) noexcept -> rhino_scalar { return {.constant = value, .program = {}}; }

constexpr auto parent_of(std::uint32_t part) noexcept -> std::uint32_t { return (part - 1U) / 2U; }

inline auto world_plane(double angle) noexcept -> rhino_plane {
    return {
        .origin = {},
        .xaxis = {.x = std::cos(angle), .y = std::sin(angle), .z = 0.0},
        .yaxis = {.x = -std::sin(angle), .y = std::cos(angle), .z = 0.0},
        .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .equation = {0.0, 0.0, 1.0, 0.0}
    };
}

inline auto sector_of(double inner, double outer, double angle, double sweep) noexcept -> rhino_primitive {
    return {
        .data =
            {.sector =
                    {.plane = world_plane(angle),
                        .origin = {.x = scalar(0.0), .y = scalar(0.0), .z = scalar(0.0)},
                        .inner = scalar(inner),
                        .outer = scalar(outer),
                        .from = scalar(0.0),
                        .to = scalar(sweep),
                        .start_arrow = 0,
                        .end_arrow = 0}},
        .hatch_pitch = 0.0,
        .hatch_angle = 0.0,
        .fill = {},
        .kind = rhino_primitive_kind_sector,
        .reserved = 0U
    };
}

inline auto marker_of() noexcept -> rhino_primitive {
    return {.data = {.point = {.x = scalar(0.0), .y = scalar(0.0), .z = scalar(0.0)}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U};
}

inline auto display_list_of(std::uint32_t count, std::uint32_t components, Deterministic_lcg& lcg, auto origin_of, auto primitive_of) -> Display_list {
    const auto programs = std::views::indices(count) | std::views::transform([&](std::uint32_t part) { return origin_of(part); }) | std::ranges::to<std::vector>();
    const auto lengths = programs | std::views::transform([](const auto& program) { return static_cast<std::uint32_t>(program.size()); }) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> firsts(lengths.size());
    std::exclusive_scan(lengths.begin(), lengths.end(), firsts.begin(), 0U);
    rhino_style style{};
    style.pickbox_radius = default_pickbox_radius;
    std::ranges::for_each(style.states, [](rhino_state_style& state) static { state.opacity = scalar(1.0); });
    rhino_format format{};
    format.factor = 1.0;
    format.kind = rhino_format_kind_number;
    format.angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
    return Display_list{
        .parts =
            std::views::zip_transform(
                [&lcg](std::uint32_t index, std::uint32_t first, std::uint32_t length) {
                    return rhino_part{
                        .frame = world_plane(0.0),
                        .origin = {.x = {.constant = 0.0, .program = {.first = first, .count = length}}, .y = scalar(lcg.next_signed_unit() * 40.0), .z = scalar(lcg.next_signed_unit() * 20.0)},
                        .repeat_offset = {},
                        .shown = scalar(1.0),
                        .repeat = scalar(1.0),
                        .repeat_rotation = {},
                        .input = {.choice = 0.0, .joins = {}, .places = {}, .drag = 0U, .component = 0U, .edit = 0U, .candidate_style = 0U, .onto = rhino_object_type{}, .kind = rhino_input_kind_hold},
                        .primitives = {.first = index, .count = 1U},
                        .motions = {},
                        .readout = {},
                        .tooltip = {},
                        .step = {},
                        .scroll = {},
                        .secondary = {},
                        .click = {},
                        .viewport = {},
                        .negative_y = 0U,
                        .positive_y = 0U,
                        .group = index,
                        .style = 0U,
                        .readout_style = 0U,
                        .rank = 0U,
                        .frame_kind = rhino_frame_kind_model,
                        .flags = rhino_part_flags_none,
                        .id = std::uint64_t{index} + 1U
                    };
                },
                std::views::indices(count),
                firsts,
                lengths)
            | std::ranges::to<std::vector>(),
        .primitives = std::views::indices(count) | std::views::transform([&](std::uint32_t index) { return primitive_of(index); }) | std::ranges::to<std::vector>(),
        .operations = programs | std::views::join | std::ranges::to<std::vector>(),
        .components = std::vector<rhino_component>(components),
        .landmarks = {},
        .values = std::views::indices(components) | std::views::transform([&lcg](std::uint32_t) { return 1.5 + (lcg.next_unit() * 6.0); }) | std::ranges::to<std::vector>(),
        .drags = {},
        .motions = {},
        .formats = {format},
        .fonts = {rhino_font{
            .family = {.first = 0U, .count = static_cast<std::uint32_t>(font_family.size())},
            .weight = static_cast<rhino_font_weight>(ON_Font::Weight::Normal),
            .style = static_cast<rhino_font_style>(ON_Font::Style::Upright),
            .stretch = static_cast<rhino_font_stretch>(ON_Font::Stretch::Medium),
            .reserved = 0U
        }},
        .styles = {style}
    };
}

inline auto with_registered_list(
    benchmark::State& state, const Display_list& fixture, std::invocable<const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>>&, rhino_handle> auto work) -> void {
    with_geometry_kernel(state, [&] {
        with_session(state, [&](const auto& session) {
            const auto registered = test::Display_list_registration::add(session, fixture.spec());
            verify_oracle(state, rhino_status_done, registered.error_or(rhino_status_done));
            const auto released = registered.transform([&](const test::Display_list_registration& registration) {
                const auto handle = registration.handle();
                std::invoke(std::move(work), session, handle);
                return rhino_release(session.get(), handle) == rhino_status_done && registration.await_release() == 1U;
            });
            verify_oracle(state, released.value_or(true), "display-list registration was not released exactly once");
        });
    });
}

inline auto with_scene_list(benchmark::State& state, const Display_list& fixture, std::invocable<rhino::interactive::scene::List&> auto work) -> void {
    with_geometry_kernel(state, [&] {
        const rhino_display_callbacks callbacks{.on = [](void*, const rhino_display_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};
        constexpr unsigned first_pool = 1U;
        constexpr auto list_pool = first_pool + rhino::viewport::Displays::pool_count;
        const auto scene = std::make_shared<rhino::interactive::scene::Scene>(std::make_shared<rhino::viewport::Displays>(first_pool), list_pool, list_pool + 1U);
        const auto result = rhino::interactive::scene::add_list(*scene, fixture.spec(), callbacks, rhino::interactive::scene::Clock::time_point{})
                                .and_then([&scene](rhino_handle handle) { return scene->lists.find(handle); })
                                .transform([&work](const std::shared_ptr<rhino::interactive::scene::List>& list) { std::invoke(std::move(work), *list); });
        verify_oracle(state, result.has_value(), "Rhino refused the native display list");
    });
}

auto display_list_define(benchmark::State& state) -> void;

auto display_list_values_set(benchmark::State& state, Program_kind kind) -> void;

auto resolve_candidates(benchmark::State& state) -> void;

auto pick(benchmark::State& state) -> void;

auto attract(benchmark::State& state, Drag_coupling coupling) -> void;

}
