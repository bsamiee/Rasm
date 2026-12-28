#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <ranges>
#include <vector>

#include "geometry.hpp"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/modeling/subds.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto component_of(const auto& component) -> rhino_subd_component { return {.component = std::bit_cast<rhino_component_index>(component.ComponentIndex()), .reversed = false, .reserved = {}}; }

// --- [FIXTURES] ------------------------------------------------------------------------

struct Creased_box {
    ON_SubD subd;

    Creased_box() {
        const auto corners = test::box_corners(ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{2.0, 3.0, 5.0}});
        REQUIRE(ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, 1U, 1U, 1U, &subd) != nullptr);
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Creased_box, "A midpoint split reports the new vertex and edge alone, forgets the saved limit surface and keeps the selection", "[modeling][subd]") {
    const auto& face = *subd.FirstFace();
    REQUIRE(face.SubdivisionPoint().IsValid());
    REQUIRE(face.SavedSubdivisionPoint().IsValid());
    ON_SimpleArray<ON_SubDComponentPtr> existing;
    subd.GetMarkedComponents(false, 0, true, true, true, existing);
    const auto original = existing | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
    const auto selected = ON_SubDComponentPtr::Create(subd.FirstVertex());
    selected.SetMark();
    const auto midpoint = ON_SubDComponentPtr::Create(subd.FirstEdge()).ControlNetCenterPoint();
    const auto subject = component_of(*subd.FirstEdge());
    const rhino_subd_edit edit{
        .kind = rhino_subd_edit_kind_split_edge, .reserved = 0U, .parameters = {.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)}, .components = &subject, .count = 1U
    };
    std::vector<rhino_subd_change> changes;
    std::int32_t refused{};
    REQUIRE(rhino_subd_edit_apply(&subd, &edit, nullptr, test::collecting_rows<rhino_subd_change>(changes), &refused) == rhino_status_done);
    CHECK(refused == -1);
    CHECK_FALSE(face.SavedSubdivisionPoint().IsValid());
    const auto added = changes | std::views::filter(&rhino_subd_change::added) | std::views::transform([](const rhino_subd_change& change) static {
        return std::bit_cast<ON_COMPONENT_INDEX>(change.target);
    }) | std::ranges::to<std::vector>();
    REQUIRE(added.size() == 2U);
    CHECK(std::ranges::none_of(added, [&original](ON_COMPONENT_INDEX id) { return std::ranges::contains(original, id); }));
    CHECK(std::ranges::count_if(added, [this](ON_COMPONENT_INDEX id) { return subd.EdgeFromComponentIndex(id) != nullptr; }) == 1);
    const auto vertex = std::ranges::find_if(added, [this](ON_COMPONENT_INDEX id) { return subd.VertexFromComponentIndex(id) != nullptr; });
    REQUIRE(vertex != added.end());
    CHECK_THAT(subd.VertexFromComponentIndex(*vertex)->ControlNetPoint().DistanceTo(midpoint), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    ON_SimpleArray<ON_SubDComponentPtr> marked;
    REQUIRE(subd.GetMarkedComponents(true, 0, true, true, true, marked) == 1U);
    CHECK(marked[0].ComponentIndex() == selected.ComponentIndex());
}

TEST_CASE_METHOD(Creased_box, "A patch names the first edge that bounds two faces and fills nothing", "[modeling][subd]") {
    const auto& lid = *subd.FirstFace();
    const auto& corner = *lid.Vertex(0U);
    const auto edges = std::views::indices(corner.EdgeCount()) | std::views::transform([&corner](unsigned index) -> const ON_SubDEdge& { return *corner.Edge(index); });
    const auto upright = std::ranges::find(edges, ON_UNSET_UINT_INDEX, [&lid](const ON_SubDEdge& edge) { return edge.FaceArrayIndex(&lid); });
    REQUIRE(upright != edges.end());
    const std::array rows{component_of(*lid.Edge(0U)), component_of(*lid.Edge(1U)), component_of(*upright), component_of(*lid.Edge(2U))};
    const auto doomed = ON_SubDComponentPtr::Create(&lid);
    REQUIRE(subd.DeleteComponents(&doomed, 1U, false));
    const rhino_subd_edit edit{
        .kind = rhino_subd_edit_kind_patch,
        .reserved = 0U,
        .parameters = {.patch = {.style = static_cast<std::uint8_t>(ON_SubD::PatchStyle::Automatic), .edge_tag = static_cast<std::uint8_t>(ON_SubDEdgeTag::Crease)}},
        .components = rows.data(),
        .count = rows.size()
    };
    const auto faces = subd.FaceCount();
    std::int32_t refused{};
    CHECK(rhino_subd_edit_apply(&subd, &edit, nullptr, {}, &refused) == rhino_status_invalid);
    CHECK(refused == 2);
    CHECK(subd.FaceCount() == faces);
}
