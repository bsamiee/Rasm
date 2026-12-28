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
#include <thread>
#include <utility>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/subds.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/buffers.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto component_of(const auto& component) -> rhino_subd_component {
    const auto index = std::bit_cast<rhino_component_index>(component.ComponentIndex());
    return {.type = index.type, .id = index.index, .reversed = false, .reserved = {}};
}

auto split_at_middle(const rhino_subd_component& edge [[clang::lifetimebound]]) -> rhino_subd_edit {
    return {.kind = rhino_subd_edit_kind_split_edge, .reserved = 0U, .parameters = {.point = std::bit_cast<rhino_point>(ON_3dPoint::UnsetPoint)}, .components = &edge, .count = 1U};
}

}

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
        const auto midpoint = ON_SubDComponentPtr::Create(subd.FirstEdge()).ControlNetCenterPoint();
        const auto subject = component_of(*subd.FirstEdge());
        const auto edit = split_at_middle(subject);
        const auto vertices = subd.VertexCount();
        const auto edges = subd.EdgeCount();
        std::vector<rhino_subd_change> changes;
        std::int32_t refused{};
        REQUIRE(rhino_subd_edit_apply(&subd, &edit, nullptr, test::collecting_rows<rhino_subd_change>(changes), nullptr, &refused) == rhino_status_done);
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
    SECTION("Copies split from one shared box on several threads match the copy split alone") {
        const auto subject = component_of(*subd.FirstEdge());
        const auto edit = split_at_middle(subject);
        const auto split = [&] {
            std::unique_ptr<ON_Geometry> copy;
            std::int32_t refused{};
            const auto status = rhino_subd_edit_apply(&subd, &edit, nullptr, {}, std::out_ptr(copy), &refused);
            return status == rhino_status_done ? std::move(copy) : nullptr;
        };
        const auto vertices = subd.VertexCount();
        const auto edges = subd.EdgeCount();
        std::array<std::unique_ptr<ON_Geometry>, 8> copies;
        {
            const auto workers =
                copies | std::views::transform([&split](std::unique_ptr<ON_Geometry>& copy) { return std::jthread{[&split, &out = copy] { out = split(); }}; }) | std::ranges::to<std::vector>();
        }
        const auto alone = split();
        REQUIRE(alone != nullptr);
        std::ranges::for_each(copies, [&alone](const std::unique_ptr<ON_Geometry>& copy) {
            const auto* const made = ON_SubD::Cast(copy.get());
            REQUIRE(made != nullptr);
            CHECK(made->GeometryHash() == ON_SubD::Cast(alone.get())->GeometryHash());
        });
        CHECK(subd.VertexCount() == vertices);
        CHECK(subd.EdgeCount() == edges);
    }
    SECTION("A patch names the first edge that bounds two faces and leaves the shared box as it was") {
        ON_SubD open{subd};
        const auto& lid = *open.FirstFace();
        const auto& corner = *lid.Vertex(0U);
        const auto edges = std::views::indices(corner.EdgeCount()) | std::views::transform([&corner](unsigned index) { return corner.Edge(index); });
        const auto upright = std::ranges::find(edges, ON_UNSET_UINT_INDEX, [&lid](const ON_SubDEdge* edge) { return edge->FaceArrayIndex(&lid); });
        REQUIRE(upright != edges.end());
        const std::array rows{component_of(*lid.Edge(0U)), component_of(*lid.Edge(1U)), component_of(**upright), component_of(*lid.Edge(2U))};
        const auto doomed = ON_SubDComponentPtr::Create(&lid);
        REQUIRE(open.DeleteComponents(&doomed, 1U, false));
        const rhino_subd_edit edit{
            .kind = rhino_subd_edit_kind_patch,
            .reserved = 0U,
            .parameters = {.patch = {.style = static_cast<std::uint8_t>(ON_SubD::PatchStyle::Automatic), .edge_tag = static_cast<std::uint8_t>(ON_SubDEdgeTag::Crease)}},
            .components = rows.data(),
            .count = rows.size()
        };
        const auto faces = open.FaceCount();
        std::int32_t refused{};
        test::expect_geometry_refusal(rhino_status_invalid, [&](void*& output) { return rhino_subd_edit_apply(&open, &edit, nullptr, {}, &output, &refused); });
        CHECK(refused == 2);
        CHECK(open.FaceCount() == faces);
    }
}
