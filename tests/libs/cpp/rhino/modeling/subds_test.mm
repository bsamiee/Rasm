#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/modeling/subds.h"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Splitting a SubD edge at its midpoint reports just the new components and restores selection marks", "[modeling][subd]") {
    std::array<ON_3dPoint, 8> corners{};
    const ON_BoundingBox box{ON_3dPoint::Origin, ON_3dPoint{2.0, 3.0, 5.0}};
    REQUIRE(box.GetCorners(corners.data()));
    ON_SubD subd;
    REQUIRE(ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, 1U, 1U, 1U, &subd) != nullptr);
    const auto selected = GENERATE(false, true) ? ON_SubDComponentPtr::Create(subd.FirstFace()) : ON_SubDComponentPtr::Create(subd.FirstVertex());
    selected.SetMark();
    const auto edge = ON_SubDComponentPtr::Create(subd.FirstEdge());
    const auto midpoint = edge.ControlNetCenterPoint();
    const auto index = std::bit_cast<rhino_component_index>(edge.ComponentIndex());
    const rhino_subd_component subject{.type = index.type, .id = index.index, .reversed = false, .reserved = {}};
    const rhino_subd_edit edit{
        .kind = rhino_subd_edit_kind_split_edge, .reserved = 0U, .parameters = {.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)}, .components = &subject, .count = 1U
    };
    ON_SimpleArray<ON_SubDComponentPtr> existing;
    subd.GetMarkedComponents(false, 0, true, true, true, existing);
    std::vector<ON_COMPONENT_INDEX> added;
    const rhino_rows receive{.context = &added, .receive = [](void* context, const void* rows, std::size_t count) {
                                 const auto decoded = rhino::values::elements_of(static_cast<const rhino_component_index*>(rows), count);
                                 REQUIRE(decoded.has_value());
                                 static_cast<decltype(added)*>(context)->append_range(
                                     *decoded | std::views::transform([](rhino_component_index row) static { return std::bit_cast<ON_COMPONENT_INDEX>(row); }));
                             }};
    REQUIRE(rhino_subd_edit_apply(&subd, &edit, receive) == rhino_status_done);
    REQUIRE(added.size() == 2U);
    CHECK(selected.Mark());
    CHECK(std::ranges::none_of(existing, [](ON_SubDComponentPtr component) static { return component.Mark(); }));
    std::ranges::for_each(added, [&](ON_COMPONENT_INDEX id) { CHECK_FALSE(std::ranges::contains(existing, id, [](ON_SubDComponentPtr component) static { return component.ComponentIndex(); })); });
    const auto vertex = std::ranges::find_if(added, [&](ON_COMPONENT_INDEX id) { return subd.VertexFromComponentIndex(id) != nullptr; });
    REQUIRE(vertex != added.end());
    CHECK_THAT(subd.VertexFromComponentIndex(*vertex)->ControlNetPoint().DistanceTo(midpoint), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK(std::ranges::count_if(added, [&](ON_COMPONENT_INDEX id) { return subd.EdgeFromComponentIndex(id) != nullptr; }) == 1);
}
