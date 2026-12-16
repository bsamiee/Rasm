#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/modeling/deformation/morphs.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr auto corners = std::views::indices(8) | std::views::transform([](int index) static { return std::array{index / 4, index / 2 % 2, index % 2}; });

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A composed lattice preserves transformation order across parallel batches and their tails", "[modeling][morphs]") {
    const auto count = GENERATE(1UZ, 7UZ, 8UZ, 9UZ, 1023UZ, 1024UZ, 1025UZ, 2051UZ);
    const auto translated = corners | std::views::transform([](auto corner) static {
        const auto [z, y, x] = corner;
        return rhino_point{.x = x * 1.0, .y = y + 0.25, .z = z * 1.0};
    }) | std::ranges::to<std::vector>();
    const auto sheared = corners | std::views::transform([](auto corner) static {
        const auto [z, y, x] = corner;
        return rhino_point{.x = x + 0.5 * y, .y = y * 1.0, .z = z * 1.0};
    }) | std::ranges::to<std::vector>();
    const std::array controls{std::span{translated}, std::span{sheared}};
    std::vector<std::unique_ptr<void, decltype(&rhino_morph_destroy)>> owners;
    std::ranges::for_each(controls, [&](auto points) {
        const rhino_morph_definition source{
            .kind = rhino_morph_kind_lattice,
            .reserved = 0U,
            .source = {
                .lattice = {
                    .world_to_unit = std::bit_cast<rhino_xform>(ON_Xform::IdentityTransformation), .cv_count = {2, 2, 2}, .count = static_cast<std::uint32_t>(points.size()), .points = points.data()
                }
            }
        };
        auto& owner = owners.emplace_back(nullptr, rhino_morph_destroy);
        REQUIRE(rhino_morph_create(&source, std::out_ptr(owner)) == rhino_status_done);
    });
    const bool translate_first = GENERATE(false, true);
    const std::array<const void*, 2> parts{owners[translate_first ? 0U : 1U].get(), owners[translate_first ? 1U : 0U].get()};
    const rhino_morph_definition sequence{.kind = rhino_morph_kind_sequence, .reserved = 0U, .source = {.sequence = {.morphs = parts.data(), .count = parts.size()}}};
    std::unique_ptr<void, decltype(&rhino_morph_destroy)> morph{nullptr, rhino_morph_destroy};
    REQUIRE(rhino_morph_create(&sequence, std::out_ptr(morph)) == rhino_status_done);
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

TEST_CASE("Invalid source or result coordinates leave the entire point batch unchanged", "[modeling][morphs]") {
    const auto lattice = corners | std::views::transform([](auto corner) static {
        const auto [z, y, x] = corner;
        return rhino_point{.x = x * 0x1p600, .y = y * 1.0, .z = z * 1.0};
    }) | std::ranges::to<std::vector>();
    const rhino_morph_definition scale{
        .kind = rhino_morph_kind_lattice,
        .reserved = 0U,
        .source = {
            .lattice = {
                .world_to_unit = std::bit_cast<rhino_xform>(ON_Xform::IdentityTransformation), .cv_count = {2, 2, 2}, .count = static_cast<std::uint32_t>(lattice.size()), .points = lattice.data()
            }
        }
    };
    std::unique_ptr<void, decltype(&rhino_morph_destroy)> morph{nullptr, rhino_morph_destroy};
    REQUIRE(rhino_morph_create(&scale, std::out_ptr(morph)) == rhino_status_done);
    std::array<rhino_point, 9> points{};
    points.fill({.x = 0x1p-600, .y = 0.25, .z = 0.75});
    points.back().x = GENERATE(ON_UNSET_VALUE, 0x1p600);
    const auto original = points;
    const rhino_morph_subjects batch{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = points.data()}, .count = points.size()};
    CHECK(rhino_morph_apply(morph.get(), {}, &batch, nullptr) == rhino_status_invalid);
    CHECK(std::ranges::equal(std::as_bytes(std::span{points}), std::as_bytes(std::span{original})));
}

TEST_CASE("A malformed plane reports the first unfinished index and leaves the suffix recoverable", "[modeling][morphs]") {
    const rhino_morph_definition twist{
        .kind = rhino_morph_kind_twist, .reserved = 0U, .source = {.twist = {.axis = {.from = {}, .to = {.x = 0.0, .y = 0.0, .z = 2.0}}, .angle = ON_PI, .infinite = false, .reserved = {}}}
    };
    std::unique_ptr<void, decltype(&rhino_morph_destroy)> morph{nullptr, rhino_morph_destroy};
    REQUIRE(rhino_morph_create(&twist, std::out_ptr(morph)) == rhino_status_done);
    constexpr rhino_plane plane{
        .origin = {.x = 3.0, .y = 0.0, .z = 1.0},
        .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
        .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
        .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .equation = {0.0, 0.0, 1.0, -1.0}
    };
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
