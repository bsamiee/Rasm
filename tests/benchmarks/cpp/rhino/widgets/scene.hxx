#pragma once

#include <benchmark/state.h>
#include <boost/scope/scope_fail.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino_host/evaluated_list.hxx"
#include "rhino_host/library_session.hxx"
#include "rhino_host/runtime.hxx"

namespace bench::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t widget_seed = 0x9E3779B9U;

// --- [FIXTURES] ------------------------------------------------------------------------

inline auto sector_of(double inner, double outer, double angle, double sweep) noexcept -> rhino_primitive {
    const ON_Xform rotation = ON_Xform::RotationTransformationFromAngleRadians(angle, ON_3dVector::ZAxis, ON_3dPoint::Origin);
    return {
        .data =
            {.sector =
                    {.xaxis = std::bit_cast<rhino_vector>(rotation * ON_3dVector::XAxis),
                        .yaxis = std::bit_cast<rhino_vector>(rotation * ON_3dVector::YAxis),
                        .inner = {.constant = inner},
                        .outer = {.constant = outer},
                        .to = {.constant = sweep}}},
        .kind = rhino_primitive_kind_sector
    };
}

template <std::unsigned_integral Count, typename Make>
    requires std::invocable<Make&, Count>
auto generate_rows(Count count, Make make) -> std::vector<std::invoke_result_t<Make&, Count>> {
    std::vector<std::invoke_result_t<Make&, Count>> rows;
    rows.reserve(static_cast<std::size_t>(count));
    std::ranges::for_each(std::views::indices(count), [&](Count index) { rows.push_back(std::invoke(make, std::move(index))); });
    return rows;
}

template <std::invocable<std::uint32_t> Make = decltype([](std::uint32_t) static { return test::Placed_primitive::point_at(); })>
auto display_list_of(std::uint32_t count, std::uint32_t components, std::mt19937& engine, Make primitive_of = {}) -> test::Display_list {
    constexpr std::u16string_view name{u"Helvetica"};
    return {
        .parts = generate_rows(count,
            [&engine](std::uint32_t row) {
                return rhino_part{
                    .xaxis = {.x = 1.0},
                    .yaxis = {.y = 1.0},
                    .origin = test::Placed_primitive::place(ON_3dPoint{0.0, std::uniform_real_distribution<>{-40.0, 40.0}(engine), std::uniform_real_distribution<>{-20.0, 20.0}(engine)}),
                    .shown = {.constant = 1.0},
                    .repeat = {.constant = 1.0},
                    .input = {.kind = rhino_input_kind_hold},
                    .primitives = {.first = row, .count = 1U},
                    .group = row,
                    .frame_kind = rhino_frame_kind_model,
                    .id = std::uint64_t{row} + 1U
                };
            }),
        .primitives = generate_rows(count, std::move(primitive_of)),
        .components = std::vector<rhino_component>(components),
        .values = generate_rows(components, [&engine](std::uint32_t) { return std::uniform_real_distribution<>{1.5, 7.5}(engine); }),
        .formats = {{.factor = 1.0, .kind = rhino_format_kind_number, .angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DecimalDegrees)}},
        .styles = {test::opaque_style(6.0)},
        .fonts =
            {{.family = {.count = static_cast<std::uint32_t>(name.size())},
                .weight = static_cast<rhino_font_weight>(ON_Font::Weight::Normal),
                .style = static_cast<rhino_font_style>(ON_Font::Style::Upright),
                .stretch = static_cast<rhino_font_stretch>(ON_Font::Stretch::Medium)}},
        .drags = {{}},
        .characters = std::ranges::to<std::vector<std::uint16_t>>(name)
    };
}

inline auto with_registered_list(benchmark::State& state, const test::Display_list& fixture, std::invocable<rhino_session&, rhino_handle> auto work) -> void {
    with_geometry_kernel(state, [&] {
        with_session(state, [&](const test::Library_session& library) {
            const auto registered = test::Display_list_registration::add(library, fixture.spec());
            verify(state, rhino_status_done, registered.error_or(rhino_status_done));
            const auto released = registered.transform([&](const test::Display_list_registration& registration) {
                const auto handle = registration.handle();
                const auto release = [owner = library.ownership.get(), handle] noexcept { return rhino_session_release(owner, handle); };
                const auto retire = boost::scope::make_scope_fail(release);
                std::invoke(std::move(work), *library.ownership, handle);
                return release() == rhino_status_done && registration.await_release() == 1U;
            });
            verify(state, released.value_or(true), "display-list registration was not released exactly once");
        });
    });
}

inline auto with_scene_list(benchmark::State& state, const test::Display_list& fixture, std::invocable<rhino::widgets::List&> auto work) -> void {
    with_geometry_kernel(state, [&] {
        const auto scene = test::scene();
        rhino_refused_row detail{};
        const auto result = rhino::widgets::add_list(*scene, fixture.spec(), test::display_callbacks, rhino::widgets::Clock::time_point{}, detail)
                                .and_then([&scene](rhino_handle handle) { return scene->lists.find(handle); })
                                .transform([&work](const std::shared_ptr<rhino::widgets::List>& list) { std::invoke(std::move(work), *list); });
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

auto display_list_values_set(benchmark::State& state, bool shared) -> void;

auto resolve_candidates(benchmark::State& state) -> void;

auto pick(benchmark::State& state) -> void;

auto attract(benchmark::State& state) -> void;

}
