#pragma once

#include <benchmark/state.h>
#include <boost/scope/scope_fail.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino_host/library_session.hpp"
#include "rhino_host/runtime.hpp"

namespace bench::interactive {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t interactive_seed = 0x9E3779B9U;
inline constexpr std::uint32_t list_components = 64U;
inline constexpr double default_pickbox_radius = 6.0;
inline constexpr std::array<std::uint16_t, 9> font_family{u'H', u'e', u'l', u'v', u'e', u't', u'i', u'c', u'a'};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program_kind : std::uint8_t { shared, chained };

enum class Drag_coupling : std::uint8_t { steady, coupled };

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

    auto spec() const& noexcept [[clang::lifetimebound]] -> rhino_display_list {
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

    auto append_program(std::ranges::input_range auto&& body) -> rhino_range {
        const auto start = operations.size();
        operations.append_range(std::forward<decltype(body)>(body));
        return {.first = static_cast<std::uint32_t>(start), .count = static_cast<std::uint32_t>(operations.size() - start)};
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto operation(rhino_operation_kind kind, std::uint32_t component = 0U, std::uint32_t axis = 0U) noexcept -> rhino_operation {
    return {.constant = 0.0, .ordinate = 0.0, .component = component, .axis = axis, .kind = kind, .second = 0U};
}

constexpr auto constant(double value) noexcept -> rhino_operation { return {.constant = value, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = rhino_operation_kind_constant, .second = 0U}; }

constexpr auto scalar(double value) noexcept -> rhino_scalar { return {.constant = value, .program = {}}; }

inline auto scalar_point(const ON_3dPoint& point) noexcept -> rhino_place { return {.x = scalar(point.x), .y = scalar(point.y), .z = scalar(point.z)}; }

inline auto sector_of(double inner, double outer, double angle, double sweep) noexcept -> rhino_primitive {
    const ON_Xform rotation = ON_Xform::RotationTransformationFromAngleRadians(angle, ON_3dVector::ZAxis, ON_3dPoint::Origin);
    const ON_Plane plane{ON_3dPoint::Origin, rotation * ON_3dVector::XAxis, rotation * ON_3dVector::YAxis};
    return {
        .data =
            {.sector = {.plane = rhino::values::plane_record(plane), .origin = {}, .inner = scalar(inner), .outer = scalar(outer), .from = {}, .to = scalar(sweep), .start_arrow = 0, .end_arrow = 0}},
        .hatch_pitch = 0.0,
        .hatch_angle = 0.0,
        .fill = {},
        .kind = rhino_primitive_kind_sector,
        .reserved = 0U
    };
}

inline auto marker_of() noexcept -> rhino_primitive { return {.data = {.point = {}}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U}; }

template <std::unsigned_integral Count, typename Make>
    requires std::invocable<Make&, Count>
auto generate_rows(Count count, Make make) -> std::vector<std::invoke_result_t<Make&, Count>> {
    std::vector<std::invoke_result_t<Make&, Count>> rows;
    rows.reserve(static_cast<std::size_t>(count));
    std::ranges::for_each(std::views::indices(count), [&](Count index) { rows.push_back(std::invoke(make, std::move(index))); });
    return std::vector(std::move(rows));
}

inline auto display_list_of(std::uint32_t count, std::uint32_t components, std::mt19937& engine, std::invocable<std::uint32_t> auto primitive_of) -> Display_list {
    const auto plane = rhino::values::plane_record(ON_Plane::World_xy);
    std::vector<rhino_part> parts(count);
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t row) {
        auto& part = parts[row];
        part.frame = plane;
        part.origin = scalar_point(ON_3dPoint{0.0, std::uniform_real_distribution<>{-40.0, 40.0}(engine), std::uniform_real_distribution<>{-20.0, 20.0}(engine)});
        part.shown = part.repeat = scalar(1.0);
        part.input.kind = rhino_input_kind_hold;
        part.primitives = {.first = row, .count = 1U};
        part.group = row;
        part.frame_kind = rhino_frame_kind_model;
        part.id = std::uint64_t{row} + 1U;
    });
    rhino_style style{};
    style.pickbox_radius = default_pickbox_radius;
    std::ranges::for_each(style.states, [](rhino_state_style& state) static { state.opacity = scalar(1.0); });
    rhino_format format{};
    format.factor = 1.0;
    format.kind = rhino_format_kind_number;
    format.angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees);
    return Display_list{
        .parts = std::move(parts),
        .primitives = generate_rows(count, std::move(primitive_of)),
        .operations = {},
        .components = std::vector<rhino_component>(components),
        .landmarks = {},
        .values = generate_rows(components, [&engine](std::uint32_t) { return std::uniform_real_distribution<>{1.5, 7.5}(engine); }),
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

inline auto with_registered_list(benchmark::State& state, const Display_list& fixture, std::invocable<rhino_session&, rhino_handle> auto work) -> void {
    with_geometry_kernel(state, [&] {
        with_session(state, [&](const auto& session) {
            const auto registered = test::Display_list_registration::add(session, fixture.spec());
            verify(state, rhino_status_done, registered.error_or(rhino_status_done));
            const auto released = registered.transform([&](const test::Display_list_registration& registration) {
                const auto handle = registration.handle();
                const auto release = [owner = session.get(), handle] noexcept { return rhino_release(owner, handle); };
                const auto retire = boost::scope::make_scope_fail(release);
                std::invoke(std::move(work), *session, handle);
                return release() == rhino_status_done && registration.await_release() == 1U;
            });
            verify(state, released.value_or(true), "display-list registration was not released exactly once");
        });
    });
}

inline auto with_scene_list(benchmark::State& state, const Display_list& fixture, std::invocable<rhino::interactive::scene::List&> auto work) -> void {
    with_geometry_kernel(state, [&] {
        const rhino_display_callbacks callbacks{
            .on = [](void*, const rhino_display_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr, .paint = nullptr
        };
        constexpr unsigned first_pool = 1U;
        constexpr auto list_pool = first_pool + rhino::viewport::Displays::pool_count;
        const auto scene = std::make_shared<rhino::interactive::scene::Scene>(std::make_shared<rhino::viewport::Displays>(first_pool), list_pool, list_pool + 1U);
        rhino_refused_row detail{};
        const auto result = rhino::interactive::scene::add_list(*scene, fixture.spec(), callbacks, rhino::interactive::scene::Clock::time_point{}, detail)
                                .and_then([&scene](rhino_handle handle) { return scene->lists.find(handle); })
                                .transform([&work](const std::shared_ptr<rhino::interactive::scene::List>& list) { std::invoke(std::move(work), *list); });
        verify(state,
            result.has_value(),
            result ? std::string{}
                   : std::format("Rhino refused the native display list at pool {}, row {}, with status {}",
                         std::to_underlying(detail.pool),
                         detail.row,
                         std::to_underlying(rhino::values::status_of(result.error()))));
    });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto display_list_define(benchmark::State& state) -> void;

auto display_list_values_set(benchmark::State& state, Program_kind kind) -> void;

auto resolve_candidates(benchmark::State& state) -> void;

auto pick(benchmark::State& state) -> void;

auto attract(benchmark::State& state, Drag_coupling coupling) -> void;

}
