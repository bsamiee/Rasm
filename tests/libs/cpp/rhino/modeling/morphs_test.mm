#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/modeling/morphs.h"
#include "testing/string_makers.hpp"

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Affine {
    ON_Xform map;

    auto step() -> rhino_morph_definition {
        return {.kind = rhino_morph_kind_function, .reserved = 0U, .source = {.function = {.context = this, .place = [](void* context, rhino_point point) static {
                                                                                               return std::bit_cast<rhino_point>(
                                                                                                   static_cast<const Affine*>(context)->map * std::bit_cast<ON_3dPoint>(point));
                                                                                           }}}};
    }
};

auto morph_of(std::span<const rhino_morph_definition> parts) {
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(parts.data(), parts.size(), std::out_ptr(morph)) == rhino_status_done);
    return morph;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A composed morph applies its steps in the order given to every point", "[modeling][morphs]") {
    const bool translate_first = GENERATE(false, true);
    CAPTURE(translate_first);
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    Affine shear{.map = ON_Xform::IdentityTransformation};
    shear.map.m_xform[0][1] = 0.5;
    const auto morph = morph_of(std::array{(translate_first ? translate : shear).step(), (translate_first ? shear : translate).step()});
    constexpr int count = 9;
    const auto original = std::views::indices(count) | std::views::transform([](int index) static {
        const auto t = static_cast<double>(index) / count;
        return rhino_point{.x = t / 3.0, .y = t * t / 2.0, .z = 1.0 - t};
    }) | std::ranges::to<std::vector>();
    auto moved = original;
    REQUIRE(rhino_morph_points_apply(morph.get(), moved.data(), moved.size()) == rhino_status_done);
    std::ranges::for_each(std::views::zip(original, moved), [translate_first](const auto& pair) {
        const auto& [before, after] = pair;
        const ON_3dPoint expected{before.x + 0.5 * (translate_first ? before.y + 0.25 : before.y), before.y + 0.25, before.z};
        CHECK_THAT(expected.DistanceTo(std::bit_cast<ON_3dPoint>(after)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("An unset source point or one that overflows a step stays unset through the steps after it, and its neighbors move", "[modeling][morphs]") {
    const auto [scale, last] = GENERATE(table<double, double>({{0.0, ON_UNSET_VALUE}, {0x1p600, 0x1p600}}));
    CAPTURE(scale, last);
    Affine stretch{.map = ON_Xform::DiagonalTransformation(scale, 1.0, 1.0)};
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    const auto morph = morph_of(std::array{stretch.step(), translate.step()});
    std::array<rhino_point, 9> points{};
    points.fill(rhino_point{.x = 0x1p-600, .y = 0.25, .z = 0.75});
    points.back().x = last;
    REQUIRE(rhino_morph_points_apply(morph.get(), points.data(), points.size()) == rhino_status_done);
    CHECK(std::bit_cast<ON_3dPoint>(points.back()) == ON_3dPoint::UnsetPoint);
    const ON_3dPoint expected{scale * 0x1p-600, 0.5, 0.75};
    CHECK(std::ranges::all_of(std::span{points}.first<8>(), [&expected](const rhino_point& point) { return std::bit_cast<ON_3dPoint>(point) == expected; }));
}

TEST_CASE("A morph refuses an invalid tolerance before the geometry changes", "[modeling][morphs]") {
    const auto accuracy = GENERATE(ON_UNSET_VALUE, ON_DBL_QNAN);
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    const auto morph = morph_of(std::array{translate.step()});
    const ON_3dPoint origin{3.0, 0.0, 1.0};
    ON_Point geometry{origin};
    CHECK(rhino_morph_geometry_apply(morph.get(), {.tolerance = accuracy, .preserve_structure = false, .quick_preview = false, .reserved = {}}, &geometry) == rhino_status_invalid);
    CHECK(geometry.point == origin);
    CHECK(rhino_morph_geometry_apply(morph.get(), {}, &geometry) == rhino_status_done);
    CHECK_THAT(geometry.point.DistanceTo(ON_3dPoint{3.0, 0.25, 1.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
