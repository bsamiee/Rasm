#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <set>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "geometry.hxx"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/modeling/subds.h"
#include "rhino_host/library_session.hxx"
#include "testing/string_makers.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A creased SubD box preserves its face identities through patch conversion and editing", "[modeling][subd]") {
    const ON_BoundingBox box{ON_3dPoint::Origin, ON_3dPoint{2.0, 3.0, 5.0}};
    const auto corners = test::box_corners(box);
    ON_SubD subd;
    REQUIRE(ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, 1U, 1U, 1U, &subd) != nullptr);
    SECTION("Every planar side has a NURBS patch with a matching face address") {
        struct Patches {
            std::vector<unsigned> faces{};
            std::vector<std::unique_ptr<ON_Geometry>> surfaces{};
        };

        Patches patches;
        const rhino_rows receiver{.context = &patches, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry** geometry) static {
                                      auto& taken = *static_cast<Patches*>(context);
                                      const auto regions = std::views::counted(static_cast<const rhino_subd_patch_region*>(rows), static_cast<std::ptrdiff_t>(count));
                                      taken.faces.append_range(regions | std::views::transform([](const rhino_subd_patch_region& region) static { return region.face.component; }));
                                      return test::taking_geometry(taken.surfaces).receive(&taken.surfaces, rows, count, geometry);
                                  }};
        REQUIRE(rhino_subd_patches_read(&subd, static_cast<std::uint8_t>(ON_SubD::NurbsSurfaceType::Large), receiver) == rhino_status_done);
        CHECK(patches.surfaces.size() == patches.faces.size());
        const auto faces = patches.faces | std::ranges::to<std::set>();
        CHECK(faces.size() == subd.FaceCount());
        std::ranges::for_each(faces, [&subd](unsigned id) {
            CAPTURE(id);
            CHECK(subd.FaceFromId(id) != nullptr);
        });
        std::ranges::for_each(patches.surfaces, [](const std::unique_ptr<ON_Geometry>& surface) static {
            const auto* const nurbs = ON_NurbsSurface::Cast(surface.get());
            REQUIRE(nurbs != nullptr);
            CHECK(nurbs->IsValid());
        });
    }
    SECTION("A midpoint split reports only the new vertex and edge and preserves selection") {
        const auto selected = GENERATE(false, true) ? ON_SubDComponentPtr::Create(subd.FirstFace()) : ON_SubDComponentPtr::Create(subd.FirstVertex());
        const auto selected_id = selected.ComponentIndex();
        ON_SimpleArray<ON_SubDComponentPtr> existing;
        subd.GetMarkedComponents(false, 0, true, true, true, existing);
        const auto original = existing | std::views::transform(&ON_SubDComponentPtr::ComponentIndex) | std::ranges::to<std::vector>();
        auto faces = original
                     | std::views::filter([](ON_COMPONENT_INDEX id) static { return id.m_type == ON_COMPONENT_INDEX::subd_face; })
                     | std::views::transform([&subd](ON_COMPONENT_INDEX id) { return data::outcomes::borrowed(subd.FaceFromComponentIndex(id)); });
        std::ranges::for_each(faces, [](const auto& face) static {
            REQUIRE(face);
            REQUIRE(face->SubdivisionPoint().IsValid());
            REQUIRE(face->SavedSubdivisionPoint().IsValid());
        });
        selected.SetMark();
        const auto midpoint = ON_SubDComponentPtr::Create(subd.FirstEdge()).ControlNetCenterPoint();
        const rhino_subd_component subject{.component = std::bit_cast<rhino_component_index>(subd.FirstEdge()->ComponentIndex()), .reversed = false, .reserved = {}};
        const rhino_subd_edit edit{
            .kind = rhino_subd_edit_kind_split_edge, .reserved = 0U, .parameters = {.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)}, .components = &subject, .count = 1U
        };
        const auto vertices = subd.VertexCount();
        const auto edges = subd.EdgeCount();
        std::vector<rhino_subd_change> changes;
        std::int32_t refused{};
        REQUIRE(rhino_subd_edit_apply(&subd, &edit, nullptr, test::collecting_rows<rhino_subd_change>(changes), &refused) == rhino_status_done);
        CHECK(refused == -1);
        const auto added = changes | std::views::filter(&rhino_subd_change::added) | std::views::transform([](const rhino_subd_change& change) static {
            return std::bit_cast<ON_COMPONENT_INDEX>(change.target);
        }) | std::ranges::to<std::vector>();
        CHECK(std::ranges::all_of(faces, [](const auto& face) static { return face && !face->SavedSubdivisionPoint().IsValid(); }));
        REQUIRE(added.size() == 2U);
        CHECK(std::ranges::none_of(added, [&](ON_COMPONENT_INDEX id) { return std::ranges::contains(original, id); }));
        ON_SimpleArray<ON_SubDComponentPtr> marked;
        REQUIRE(subd.GetMarkedComponents(true, 0, true, true, true, marked) == 1U);
        CHECK(marked[0].ComponentIndex() == selected_id);
        CHECK(subd.VertexCount() == vertices + 1U);
        CHECK(subd.EdgeCount() == edges + 1U);
        const auto vertex = std::ranges::find_if(added, [&](ON_COMPONENT_INDEX id) { return subd.VertexFromComponentIndex(id) != nullptr; });
        REQUIRE(vertex != added.end());
        CHECK_THAT(subd.VertexFromComponentIndex(*vertex)->ControlNetPoint().DistanceTo(midpoint), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        CHECK(std::ranges::count_if(added, [&](ON_COMPONENT_INDEX id) { return subd.EdgeFromComponentIndex(id) != nullptr; }) == 1);
    }
}
