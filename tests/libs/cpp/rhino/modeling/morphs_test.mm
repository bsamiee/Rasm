#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/modeling/morphs.h"
#include "testing/string_makers.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Affine {
    ON_Xform map;

    auto step() -> rhino_morph_definition {
        return {.kind = rhino_morph_kind_function, .reserved = 0U, .source = {.function = {.context = this, .place = [](void* context, rhino_point point) static {
                                                                                               return std::bit_cast<rhino_point>(
                                                                                                   static_cast<const Affine*>(context)->map * std::bit_cast<ON_3dPoint>(point));
                                                                                           }}}};
    }
};

struct Owned_morph final : ON_SpaceMorph {
    bool& released;

    explicit Owned_morph(bool& flag)
        : released{flag} {}

    Owned_morph(const Owned_morph&) = delete;
    auto operator=(const Owned_morph&) -> Owned_morph& = delete;

    ~Owned_morph() override { released = true; }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return ON_3dPoint{point.x, point.y, 2.0 * point.z}; }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto morph_of(std::span<const rhino_morph_definition> parts) {
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(parts.data(), parts.size(), std::out_ptr(morph)) == rhino_status_done);
    return morph;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Steps apply in the order given, a caller's mapping beside a morph Rhino owns", "[modeling][morphs]") {
    const bool translate_first = GENERATE(false, true);
    CAPTURE(translate_first);
    ON_Xform sheared = ON_Xform::IdentityTransformation;
    sheared.m_xform[0][1] = 0.5;
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    Affine shear{.map = sheared};
    bool released = false;
    {
        const Owned_morph doubled{released};
        const rhino_morph_definition host{.kind = rhino_morph_kind_host, .reserved = 0U, .source = {.host = &doubled}};
        const std::array parts{(translate_first ? translate : shear).step(), host, (translate_first ? shear : translate).step()};
        auto morph = morph_of(parts);
        const std::array original{rhino_point{.x = 1.0, .y = 2.0, .z = 3.0}, rhino_point{.x = -4.0, .y = 6.0, .z = -0.5}};
        auto moved = original;
        REQUIRE(rhino_morph_points_apply(morph.get(), moved.data(), moved.size()) == rhino_status_done);
        std::ranges::for_each(std::views::zip(original, moved), [translate_first](const auto& pair) {
            const auto& [before, after] = pair;
            const ON_3dPoint expected{before.x + 0.5 * (translate_first ? before.y + 0.25 : before.y), before.y + 0.25, 2.0 * before.z};
            CHECK_THAT(expected.DistanceTo(std::bit_cast<ON_3dPoint>(after)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        });
        morph.reset();
        CHECK_FALSE(released);
    }
    CHECK(released);
}

TEST_CASE("A point one step cannot place stays unset through the steps after it, and its neighbors move", "[modeling][morphs]") {
    const rhino_morph_definition refusing{.kind = rhino_morph_kind_function, .reserved = 0U, .source = {.function = {.context = nullptr, .place = [](void*, rhino_point point) static {
                                                                                                                         return point.x < 0.0 ? std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)
                                                                                                                                              : point;
                                                                                                                     }}}};
    const rhino_morph_definition constant{
        .kind = rhino_morph_kind_function, .reserved = 0U, .source = {.function = {.context = nullptr, .place = [](void*, rhino_point) static { return rhino_point{.x = 7.0, .y = 8.0, .z = 9.0}; }}}
    };
    const auto morph = morph_of(std::array{refusing, constant});
    std::array points{rhino_point{.x = 1.0, .y = 0.0, .z = 0.0}, rhino_point{.x = -1.0, .y = 0.0, .z = 0.0}, rhino_point{.x = 2.0, .y = 0.0, .z = 0.0}};
    REQUIRE(rhino_morph_points_apply(morph.get(), points.data(), points.size()) == rhino_status_done);
    CHECK(std::bit_cast<ON_3dPoint>(points[0]) == ON_3dPoint{7.0, 8.0, 9.0});
    CHECK_FALSE(std::bit_cast<ON_3dPoint>(points[1]).IsValid());
    CHECK(std::bit_cast<ON_3dPoint>(points[2]) == ON_3dPoint{7.0, 8.0, 9.0});
}

TEST_CASE("A tolerance Rhino has no use for refuses before the geometry changes", "[modeling][morphs]") {
    const auto tolerance = GENERATE(ON_UNSET_VALUE, ON_DBL_QNAN);
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    const auto morph = morph_of(std::array{translate.step()});
    const ON_3dPoint origin{3.0, 0.0, 1.0};
    ON_Point geometry{origin};
    CHECK(rhino_morph_geometry_apply(morph.get(), {.tolerance = tolerance, .preserve_structure = false, .quick_preview = false, .reserved = {}}, &geometry) == rhino_status_invalid);
    CHECK(geometry.point == origin);
    CHECK(rhino_morph_geometry_apply(morph.get(), {}, &geometry) == rhino_status_done);
    CHECK_THAT(geometry.point.DistanceTo(ON_3dPoint{3.0, 0.25, 1.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
