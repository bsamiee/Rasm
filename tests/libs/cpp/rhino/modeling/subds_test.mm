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
#include <span>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/subds.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/buffers.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A creased SubD box preserves its face identities through patch conversion and editing", "[modeling][subd]") {
    const ON_BoundingBox box{ON_3dPoint::Origin, ON_3dPoint{2.0, 3.0, 5.0}};
    const auto corners = test::box_corners(box);
    ON_SubD subd;
    REQUIRE(ON_SubD::CreateSubDBox(corners.data(), ON_SubDEdgeTag::Crease, 1U, 1U, 1U, &subd) != nullptr);
    SECTION("Every planar side has a NURBS patch with a matching face address") {
        struct Patch {
            unsigned face;
            std::unique_ptr<ON_Geometry> surface;
        };

        std::vector<Patch> patches;
        const rhino_owned_rows receiver{.context = &patches, .receive = [](void* context, const void* rows, std::size_t count, const void* batch, rhino_take_row take) static {
                                            const std::span regions{static_cast<const rhino_subd_patch_region*>(rows), count};
                                            static_cast<std::vector<Patch>*>(context)->append_range(std::views::indices(count) | std::views::transform([&](std::size_t index) {
                                                return Patch{.face = regions[index].face.component, .surface = std::unique_ptr<ON_Geometry>{static_cast<ON_Geometry*>(take(batch, index))}};
                                            }));
                                            return rhino_status_done;
                                        }};
        REQUIRE(rhino_subd_patches_read(&subd, static_cast<std::uint8_t>(ON_SubD::NurbsSurfaceType::Large), receiver) == rhino_status_done);
        const auto faces = patches | std::views::transform(&Patch::face) | std::ranges::to<std::set>();
        CHECK(faces.size() == subd.FaceCount());
        std::ranges::for_each(faces, [&subd](unsigned id) {
            CAPTURE(id);
            CHECK(subd.FaceFromId(id) != nullptr);
        });
        std::ranges::for_each(patches, [](const Patch& patch) static {
            const auto* nurbs = ON_NurbsSurface::Cast(patch.surface.get());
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
                     | std::views::transform([&subd](ON_COMPONENT_INDEX id) { return rhino::values::borrowed(subd.FaceFromComponentIndex(id)); });
        std::ranges::for_each(faces, [](const auto& face) static {
            REQUIRE(face);
            REQUIRE(face->SubdivisionPoint().IsValid());
            REQUIRE(face->SavedSubdivisionPoint().IsValid());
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
        constexpr auto component = [](rhino_component_index row) static noexcept { return std::bit_cast<ON_COMPONENT_INDEX>(row); };
        REQUIRE(rhino_subd_edit_apply(&subd, &edit, test::collecting_rows<rhino_component_index, component>(added)) == rhino_status_done);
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
