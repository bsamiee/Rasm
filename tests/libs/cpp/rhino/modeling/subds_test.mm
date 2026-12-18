#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <set>
#include <span>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/modeling/subds.h"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A creased SubD box preserves its face identities through patch conversion and editing", "[modeling][subd]") {
    const ON_BoundingBox box{ON_3dPoint::Origin, ON_3dPoint{2.0, 3.0, 5.0}};
    const std::array corners{box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
    ON_SubD subd;
    REQUIRE(ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, 1U, 1U, 1U, &subd) != nullptr);
    SECTION("Every planar side has a NURBS patch with a matching face address") {
        ON_SimpleArray<int> addresses;
        ON_SimpleArray<ON_Geometry*> surfaces;
        const auto status = rhino_subd_patches_read(&subd, static_cast<std::uint8_t>(ON_SubD::NurbsSurfaceType::Large), &addresses, &surfaces);
        const auto owned = surfaces | std::views::transform([](ON_Geometry* surface) static { return std::unique_ptr<ON_Geometry>{surface}; }) | std::ranges::to<std::vector>();
        REQUIRE(status == rhino_status_done);
        constexpr auto stride = 2U + ON_SubDComponentRegionIndex::IndexCapacity;
        REQUIRE(owned.size() >= 6U);
        REQUIRE(addresses.UnsignedCount() == stride * owned.size());
        const auto faces = std::views::indices(owned.size())
                           | std::views::transform([&addresses](std::size_t index) { return static_cast<unsigned>(addresses[static_cast<int>(index * stride)]); })
                           | std::ranges::to<std::set>();
        CHECK(faces.size() == 6U);
        std::ranges::for_each(faces, [&subd](unsigned id) {
            CAPTURE(id);
            CHECK(subd.FaceFromId(id) != nullptr);
        });
        std::ranges::for_each(owned, [](const auto& surface) static {
            const auto* nurbs = ON_NurbsSurface::Cast(surface.get());
            REQUIRE(nurbs != nullptr);
            CHECK(nurbs->IsValid());
        });
    }
    SECTION("A midpoint split reports only the new vertex and edge and preserves selection") {
        const auto selected = GENERATE(false, true) ? ON_SubDComponentPtr::Create(subd.FirstFace()) : ON_SubDComponentPtr::Create(subd.FirstVertex());
        ON_SimpleArray<ON_SubDComponentPtr> existing;
        subd.GetMarkedComponents(false, 0, true, true, true, existing);
        const auto original = existing | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
        auto faces = existing | std::views::transform([](ON_SubDComponentPtr component) static { return rhino::values::borrowed(component.Face()); }) | std::views::join;
        std::ranges::for_each(faces, [](const ON_SubDFace& face) static {
            REQUIRE(face.SubdivisionPoint().IsValid());
            REQUIRE(face.SavedSubdivisionPoint().IsValid());
        });
        selected.SetMark();
        const auto edge = ON_SubDComponentPtr::Create(subd.FirstEdge());
        const auto midpoint = edge.ControlNetCenterPoint();
        const auto index = std::bit_cast<rhino_component_index>(edge.ComponentIndex());
        const rhino_subd_component subject{.type = index.type, .id = index.index, .reversed = false, .reserved = {}};
        const rhino_subd_edit edit{
            .kind = rhino_subd_edit_kind_split_edge, .reserved = 0U, .parameters = {.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)}, .components = &subject, .count = 1U
        };
        const auto vertices = subd.VertexCount();
        const auto edges = subd.EdgeCount();
        std::vector<ON_COMPONENT_INDEX> added;
        const rhino_rows receive{.context = &added, .receive = [](void* context, const void* rows, std::size_t count) {
                                     const auto decoded = rhino::values::elements_of(static_cast<const rhino_component_index*>(rows), count).value_or(std::span<const rhino_component_index>{});
                                     static_cast<decltype(added)*>(context)->append_range(
                                         decoded | std::views::transform([](rhino_component_index row) static { return std::bit_cast<ON_COMPONENT_INDEX>(row); }));
                                 }};
        REQUIRE(rhino_subd_edit_apply(&subd, &edit, receive) == rhino_status_done);
        CHECK(std::ranges::none_of(faces, [](const ON_SubDFace& face) static { return face.SavedSubdivisionPoint().IsValid(); }));
        REQUIRE(added.size() == 2U);
        CHECK(std::ranges::none_of(added, [&](ON_COMPONENT_INDEX id) { return std::ranges::contains(original, id); }));
        ON_SimpleArray<ON_SubDComponentPtr> marked;
        REQUIRE(subd.GetMarkedComponents(true, 0, true, true, true, marked) == 1U);
        CHECK(marked[0].ComponentIndex() == selected.ComponentIndex());
        CHECK(subd.VertexCount() == vertices + 1U);
        CHECK(subd.EdgeCount() == edges + 1U);
        const auto vertex = std::ranges::find_if(added, [&](ON_COMPONENT_INDEX id) { return subd.VertexFromComponentIndex(id) != nullptr; });
        REQUIRE(vertex != added.end());
        CHECK_THAT(subd.VertexFromComponentIndex(*vertex)->ControlNetPoint().DistanceTo(midpoint), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        CHECK(std::ranges::count_if(added, [&](ON_COMPONENT_INDEX id) { return subd.EdgeFromComponentIndex(id) != nullptr; }) == 1);
    }
}
