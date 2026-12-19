#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/modeling/deformation/morphs.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto morph_of(const rhino_morph_definition& definition) -> std::unique_ptr<void, std::constant_wrapper<rhino_morph_destroy>> {
    std::unique_ptr<void, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(&definition, std::out_ptr(morph)) == rhino_status_done);
    return morph;
}

auto lattice_of(std::invocable<double, double, double> auto place) -> std::unique_ptr<void, std::constant_wrapper<rhino_morph_destroy>> {
    const auto points = std::views::indices(8) | std::views::transform([&place](int index) {
        const auto [x, y, z] = std::array{index % 2, index / 2 % 2, index / 4};
        return place(x, y, z);
    }) | std::ranges::to<std::vector>();
    return morph_of(
        {.kind = rhino_morph_kind_lattice,
            .reserved = 0U,
            .source = {
                .lattice = {
                    .world_to_unit = std::bit_cast<rhino_xform>(ON_Xform::IdentityTransformation), .cv_count = {2, 2, 2}, .count = static_cast<std::uint32_t>(points.size()), .points = points.data()
                }
            }});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A composed lattice preserves transformation order across parallel batches and their tails", "[modeling][morphs]") {
    const auto count = GENERATE(1UZ, 7UZ, 8UZ, 9UZ, 1024UZ, 1025UZ, 2051UZ);
    const bool translate_first = GENERATE(false, true);
    CAPTURE(count, translate_first);
    const auto morph = [translate_first] {
        const auto translated = lattice_of([](double x, double y, double z) static { return rhino_point{.x = x, .y = y + 0.25, .z = z}; });
        const auto sheared = lattice_of([](double x, double y, double z) static { return rhino_point{.x = x + 0.5 * y, .y = y, .z = z}; });
        const std::array<const void*, 2> parts{(translate_first ? translated : sheared).get(), (translate_first ? sheared : translated).get()};
        return morph_of({.kind = rhino_morph_kind_sequence, .reserved = 0U, .source = {.sequence = {.morphs = parts.data(), .count = parts.size()}}});
    }();
    const auto original = std::views::indices(count) | std::views::transform([count](auto index) {
        const auto t = static_cast<double>(index) / static_cast<double>(count);
        return rhino_point{.x = t / 3.0, .y = t * t / 2.0, .z = 1.0 - t};
    }) | std::ranges::to<std::vector>();
    auto moved = original;
    const rhino_morph_subjects batch{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = moved.data()}, .count = moved.size()};
    REQUIRE(rhino_morph_apply(morph.get(), {}, &batch, nullptr) == rhino_status_done);
    std::ranges::for_each(std::views::zip(original, moved), [translate_first](const auto& pair) {
        const auto& [before, after] = pair;
        const ON_3dPoint expected{before.x + 0.5 * (translate_first ? before.y + 0.25 : before.y), before.y + 0.25, before.z};
        CHECK_THAT(expected.DistanceTo(std::bit_cast<ON_3dPoint>(after)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("An unset source point or an overflowing morphed point refuses at its index and leaves the entire batch unchanged", "[modeling][morphs]") {
    const auto [scale, last] = GENERATE(table<double, double>({{0.0, ON_UNSET_VALUE}, {0x1p600, 0x1p600}}));
    CAPTURE(scale, last);
    const auto morph = lattice_of([scale](double x, double y, double z) { return rhino_point{.x = x * scale, .y = y, .z = z}; });
    const auto original =
        std::views::indices(9UZ) | std::views::transform([last](std::size_t index) { return rhino_point{.x = index == 8U ? last : 0x1p-600, .y = 0.25, .z = 0.75}; }) | std::ranges::to<std::vector>();
    auto points = original;
    const rhino_morph_subjects batch{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = points.data()}, .count = points.size()};
    std::size_t refused{};
    CHECK(rhino_morph_apply(morph.get(), {}, &batch, &refused) == rhino_status_invalid);
    CHECK(refused == 8U);
    CHECK(std::ranges::equal(std::as_bytes(std::span{points}), std::as_bytes(std::span{original})));
}

TEST_CASE("A twist refuses invalid settings before any subject and reports the first malformed plane", "[modeling][morphs]") {
    const auto morph = morph_of(
        {.kind = rhino_morph_kind_twist, .reserved = 0U, .source = {.twist = {.axis = {.from = {}, .to = {.x = 0.0, .y = 0.0, .z = 2.0}}, .angle = ON_PI, .infinite = false, .reserved = {}}}});
    constexpr rhino_plane plane{
        .origin = {.x = 3.0, .y = 0.0, .z = 1.0},
        .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
        .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
        .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .equation = {0.0, 0.0, 1.0, -1.0}
    };
    SECTION("Invalid tolerance refuses every subject kind without starting the batch") {
        const auto accuracy = GENERATE(ON_UNSET_VALUE, ON_DBL_QNAN);
        const rhino_morph_settings settings{.tolerance = accuracy, .preserve_structure = false, .quick_preview = false, .reserved = {}};
        auto point = plane.origin;
        auto frame = plane;
        const auto origin = std::bit_cast<ON_3dPoint>(point);
        ON_Point geometry{origin};
        const std::array<void*, 1> objects{&geometry};
        const std::array batches{
            rhino_morph_subjects{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = &point}, .count = 1U},
            rhino_morph_subjects{.kind = rhino_morph_subject_kind_planes, .reserved = 0U, .data = {.planes = &frame}, .count = 1U},
            rhino_morph_subjects{.kind = rhino_morph_subject_kind_geometries, .reserved = 0U, .data = {.geometries = objects.data()}, .count = 1U}
        };
        std::ranges::for_each(batches, [&](const rhino_morph_subjects& batch) {
            CAPTURE(batch.kind);
            std::size_t refused{};
            CHECK(rhino_morph_apply(morph.get(), settings, &batch, &refused) == rhino_status_invalid);
            CHECK(refused == batch.count);
        });
        CHECK(std::bit_cast<ON_3dPoint>(point) == origin);
        CHECK(std::bit_cast<ON_3dPoint>(frame.origin) == origin);
        CHECK(geometry.point == origin);
    }
    SECTION("The first unfinished plane and its suffix remain recoverable") {
        const auto bad = GENERATE(0UZ, 1UZ, 2UZ);
        std::array planes{plane, plane, plane};
        planes[bad] = {};
        const auto original = planes;
        const rhino_morph_subjects batch{.kind = rhino_morph_subject_kind_planes, .reserved = 0U, .data = {.planes = planes.data()}, .count = planes.size()};
        std::size_t refused = planes.size();
        CHECK(rhino_morph_apply(morph.get(), {}, &batch, &refused) == rhino_status_invalid);
        CHECK(refused == bad);
        std::ranges::for_each(std::span{planes}.first(bad),
            [](const rhino_plane& moved) static { CHECK_THAT(std::bit_cast<ON_3dPoint>(moved.origin).DistanceTo(ON_3dPoint{0.0, 3.0, 1.0}), Catch::Matchers::WithinAbs(0.0, tolerance)); });
        CHECK(std::ranges::equal(std::as_bytes(std::span{planes}.subspan(bad)), std::as_bytes(std::span{original}.subspan(bad))));
    }
}
