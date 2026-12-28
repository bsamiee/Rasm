#include "scenes.hxx"

#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <simd/matrix_types.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/transients.hxx"
#include "rhino/arguments.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/passes.hxx"
#include "surfaces.h"
#include "surfaces.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::filled;
using data::outcomes::find;
using data::outcomes::fold;
using data::outcomes::Overloaded;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr ON__UINT32 display_flags{RhRdk::CustomRenderMeshes::IManager::Flags::IsDocumentObject | RhRdk::CustomRenderMeshes::IManager::Flags::ReturnNullForStandardMaterial};

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(std::to_underlying(rhino_shading_no_slot) == std::to_underlying(rhino_shading_absent));

struct Triangulation {
    std::vector<ON_3dPoint> positions{};
    std::vector<ON_3fVector> normals{};
    std::vector<std::uint32_t> indices{};
    std::vector<std::uint32_t> starts{0U};
    std::vector<unsigned int> subd_faces{};

    auto end_part(bool ends = true) -> void { starts.insert(starts.end(), ends ? 1UZ : 0UZ, static_cast<std::uint32_t>(indices.size() / 3UZ)); }

    auto add_quad(std::uint32_t base, const std::array<std::uint32_t, 4>& quad, bool drawn = true) -> void {
        static constexpr std::array corners{0UZ, 1UZ, 2UZ, 2UZ, 3UZ, 0UZ};
        indices.append_range(corners | std::views::take(!drawn ? 0 : quad[2] == quad[3] ? 3 : 6) | std::views::transform([&](std::size_t corner) { return base + quad[corner]; }));
    }

    auto add(const ON_Mesh& mesh, const ON_Xform& to_object, bool by_face) -> void;

    auto add(const ON_SubDMeshFragment& fragment) -> void;
};

struct Placement {
    std::vector<std::reference_wrapper<const CRhinoObject>> path;
    ON_Xform to_document;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRIANGLES]

auto strided(const double& first, std::size_t stride, std::size_t index) -> ON_3dPoint { return ON_3dPoint{std::next(&first, static_cast<std::ptrdiff_t>(stride * index))}; }

auto fragments_of(const ON_SubDMesh& mesh) -> std::vector<std::reference_wrapper<const ON_SubDMeshFragment>> {
    std::vector<std::reference_wrapper<const ON_SubDMeshFragment>> fragments;
    fragments.reserve(mesh.FragmentCount());
    const auto* fragment = mesh.FirstFragment();
    std::ranges::for_each(std::views::repeat(0) | std::views::take_while([&fragment](int) { return fragment != nullptr; }), [&](int) {
        fragments.emplace_back(*fragment);
        fragment = fragment->m_next_fragment;
    });
    return fragments;
}

auto Triangulation::add(const ON_Mesh& mesh, const ON_Xform& to_object, bool by_face) -> void {
    const auto base = static_cast<std::uint32_t>(positions.size());
    const auto count = mesh.VertexCount();
    const bool stated = mesh.HasVertexNormals();
    const auto turned = filled(ON_Xform{ON_Xform::IdentityTransformation}, values::Rhino_error::invalid, [&to_object](ON_Xform& normals) {
        return to_object.GetSurfaceNormalXform(normals) != 0.0;
    }).value_or(ON_Xform::IdentityTransformation);
    positions.append_range(std::views::indices(count) | std::views::transform([&](int index) { return to_object * mesh.Vertex(index); }));
    normals.append_range(std::views::indices(count) | std::views::transform([&](int index) { return stated ? ON_3fVector{turned * ON_3dVector{mesh.m_N[index]}} : ON_3fVector::ZeroVector; }));
    std::ranges::for_each(mesh.m_F, [&](const ON_MeshFace& face) {
        std::array<std::uint32_t, 4> quad{};
        std::ranges::transform(face.vi, quad.begin(), [](int index) static { return static_cast<std::uint32_t>(index); });
        add_quad(base, quad, face.IsValid(count));
        end_part(by_face);
    });
}

auto Triangulation::add(const ON_SubDMeshFragment& fragment) -> void {
    const auto base = static_cast<std::uint32_t>(positions.size());
    const auto points = std::views::indices(fragment.PointCount());
    positions.append_range(points | std::views::transform([&](unsigned int index) { return strided(*fragment.m_P, fragment.m_P_stride, index); }));
    normals.append_range(points | std::views::transform([&](unsigned int index) { return ON_3fVector{ON_3dVector{strided(*fragment.m_N, fragment.m_N_stride, index)}}; }));
    std::ranges::for_each(std::views::indices(static_cast<std::size_t>(fragment.m_grid.m_F_count)), [&](std::size_t index) {
        std::array<std::uint32_t, 4> quad{};
        std::ranges::copy_n(std::next(fragment.m_grid.m_F, static_cast<std::ptrdiff_t>(index * fragment.m_grid.m_F_stride)), 4, quad.begin());
        add_quad(base, quad);
    });
    end_part();
    subd_faces.push_back(borrowed(fragment.m_face).transform([](const ON_SubDFace& face) static { return face.m_id; }).value_or(0U));
}

auto draws_custom_meshes(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> bool {
    ON__UINT32 flags = display_flags;
    const auto* const attributes = pipeline.DisplayAttrs();
    return attributes != nullptr && object.HasCustomRenderMeshes(ON::render_mesh, &pipeline.VP(), &flags, nullptr, attributes);
}

auto custom_meshes_of(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::optional<Custom_meshes> {
    ON__UINT32 flags = display_flags;
    const auto made = draws_custom_meshes(object, pipeline) ? object.RenderMeshes(ON::render_mesh, &pipeline.VP(), nullptr, &flags, nullptr, pipeline.DisplayAttrs()) : nullptr;
    return borrowed(made.get()).transform([&flags](const RhRdk::CustomRenderMeshes::IRenderMeshes& held) {
        const auto instances = std::views::indices(held.InstanceCount()) | std::views::transform([&held](std::size_t index) { return held.cbegin()[index]; }) | std::ranges::to<std::vector>();
        const auto part = [](const auto& instance) static { return Custom_meshes::Part{.mesh = instance->Geometry().Mesh(), .to_object = instance->Xform()}; };
        const auto present = [](const Custom_meshes::Part& row) static { return row.mesh != nullptr; };
        auto parts = instances | std::views::transform(part) | std::views::filter(present) | std::ranges::to<std::vector>();
        const auto vertices = std::ranges::fold_left(parts, 0UZ, [](std::size_t sum, const Custom_meshes::Part& row) static { return sum + static_cast<std::size_t>(row.mesh->VertexCount()); });
        return Custom_meshes{
            .parts = std::move(parts),
            .vertices = vertices,
            .hash = held.Hash(),
            .incomplete = (flags & RhRdk::CustomRenderMeshes::IManager::Flags::Incomplete) != 0U,
            .turns = std::ranges::any_of(instances, [](const auto& instance) static { return instance->IsViewDependent(); }),
            .recolored = std::ranges::any_of(instances, [](const auto& instance) static { return instance->Material() != nullptr; })
        };
    });
}

auto merged(std::vector<rhino_range> ranges) -> std::vector<rhino_range> {
    std::erase_if(ranges, [](const rhino_range& range) static { return range.count == 0U; });
    std::ranges::sort(ranges, {}, &rhino_range::first);
    return ranges
           | std::views::chunk_by([](const rhino_range& held, const rhino_range& next) static { return held.first + held.count >= next.first; })
           | std::views::transform([](const auto& run) static { return rhino_range{.first = run.front().first, .count = run.back().first + run.back().count - run.front().first}; })
           | std::ranges::to<std::vector>();
}

// --- [EXTRUSIONS]

struct Extruded_side {
    std::array<ON_PlaneEquation, 2> ends;
    ON_Xform to_profile;
    ON_3dVector path;
    double slack;

    static auto of(const ON_Extrusion& beam) -> std::expected<Extruded_side, values::Rhino_error> {
        ON_Plane bottom;
        ON_Plane top;
        ON_Xform to_profile;
        const bool found = beam.GetProfilePlane(0.0, bottom) && beam.GetProfilePlane(1.0, top) && beam.GetProfileTransformation(0.0, to_profile) && to_profile.Invert();
        return require(found, values::Rhino_error::invalid).transform([&] {
            const double rounded = double{std::numeric_limits<float>::epsilon()} * beam.BoundingBox().MaximumDistanceTo(ON_3dPoint::Origin);
            return Extruded_side{
                .ends = {bottom.plane_equation, top.plane_equation}, .to_profile = to_profile, .path = beam.PathTangent(), .slack = rounded + 1.0e-3 * beam.PathStart().DistanceTo(beam.PathEnd())
            };
        });
    }

    auto covers(const ON_Extrusion& beam, ON_COMPONENT_INDEX side, std::span<const ON_3dPoint> corners) const -> bool {
        const auto capped = [&](const ON_PlaneEquation& plane) { return std::ranges::all_of(corners, [&](const ON_3dPoint& corner) { return std::abs(plane.ValueAt(corner)) < slack; }); };
        const auto wall = [&] {
            const ON_3dPoint& corner = corners.front();
            const ON_3dVector normal{ends.front().x, ends.front().y, ends.front().z};
            const ON_3dPoint on_profile = to_profile * (corner - (ends.front().ValueAt(corner) / (normal * path)) * path);
            const auto distance = [&](int index) {
                return borrowed(beam.Profile(index))
                    .and_then([&](const ON_Curve& profile) {
                        double at{};
                        return profile.GetClosestPoint(on_profile, &at) ? std::optional{profile.PointAt(at).DistanceTo(on_profile)} : std::nullopt;
                    })
                    .value_or(std::numeric_limits<double>::infinity());
            };
            return std::ranges::min(std::views::indices(beam.ProfileCount()), {}, distance);
        };
        const auto end = std::ranges::find_if(ends, capped);
        return end != ends.end() ? side.m_type == ON_COMPONENT_INDEX::extrusion_cap_surface && side.m_index == std::ranges::distance(ends.begin(), end)
                                 : side.m_type == ON_COMPONENT_INDEX::extrusion_wall_surface && side.m_index == (beam.ProfileCount() > 1 ? wall() : 0);
    }
};

auto triangles_of(const ON_Extrusion& beam, const ON_Mesh& mesh, ON_COMPONENT_INDEX side) -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const bool capped = side.m_type == ON_COMPONENT_INDEX::extrusion_cap_surface && (side.m_index == 0 || side.m_index == 1);
    const bool walled = side.m_type == ON_COMPONENT_INDEX::extrusion_wall_surface && side.m_index >= 0 && side.m_index < beam.ProfileCount();
    return require(capped || walled, values::Rhino_error::mismatched).and_then([&] { return Extruded_side::of(beam); }).and_then([&](const Extruded_side& sides) {
        std::vector<rhino_range> found;
        std::uint32_t first{};
        std::ranges::for_each(mesh.m_F, [&](const ON_MeshFace& face) {
            const bool drawn = face.IsValid(mesh.VertexCount());
            const std::uint32_t count = !drawn ? 0U : face.IsTriangle() ? 1U : 2U;
            const auto covered = [&] {
                const std::array corners{mesh.Vertex(face.vi[0]), mesh.Vertex(face.vi[1]), mesh.Vertex(face.vi[2]), mesh.Vertex(face.vi[3])};
                return sides.covers(beam, side, corners);
            };
            found.push_back({.first = first, .count = drawn && covered() ? count : 0U});
            first += count;
        });
        auto runs = merged(std::move(found));
        return require(!runs.empty(), values::Rhino_error::missing).transform([&] { return std::move(runs); });
    });
}

// --- [RECORDS]

auto axes_of(const ON_Xform& xform, double scale = 1.0) -> packed_float3x3 {
    const auto axis = [&](const ON_3dVector& along) { return packed(scale * (xform * along)); };
    return {.c0 = axis(ON_3dVector::XAxis), .c1 = axis(ON_3dVector::YAxis), .c2 = axis(ON_3dVector::ZAxis)};
}

auto rest_of(const ON_3dPoint& point) -> packed_float3 {
    const auto near = packed(point);
    return packed(point - ON_3dPoint{static_cast<double>(near.x), static_cast<double>(near.y), static_cast<double>(near.z)});
}

auto metal_clip(const ON_Xform& to_clip) -> simd_float4x4 {
    const auto column = [&to_clip](double x, double y, double z, double w) {
        const ON_4dPoint held = to_clip * ON_4dPoint{x, y, z, w};
        return simd_float4{static_cast<float>(held.x), static_cast<float>(held.y), static_cast<float>(0.5 * (held.w - held.z)), static_cast<float>(held.w)};
    };
    return {.columns = {column(1.0, 0.0, 0.0, 0.0), column(0.0, 1.0, 0.0, 0.0), column(0.0, 0.0, 1.0, 0.0), column(0.0, 0.0, 0.0, 1.0)}};
}

// --- [VISIBILITY]

auto shown_instances(const CRhinoDisplayPipeline& pipeline, const Scene& scene, const ON_UUID& viewport, std::span<const ON_UUID> planes) -> std::vector<rhino_shading_visible> {
    struct Cutter {
        std::optional<const CRhinoClippingPlaneObject&> object;
        bool spares;
    };

    const auto document = borrowed(pipeline.GeometrySource()).transform([](const CRhinoDoc& held) static { return held.RuntimeSerialNumber(); }).value_or(CRhinoDoc::NullRuntimeSerialNumber);
    const auto active = viewport::active_viewport_of(pipeline);
    const auto cutters = planes | std::views::transform([document](const ON_UUID& id) {
        const auto object = borrowed(CRhinoClippingPlaneObject::Cast(CRhinoObject::FromId(document, id)));
        const auto spares = object.transform([](const CRhinoClippingPlaneObject& held) static {
            const auto plane = held.ClippingPlane();
            return plane.ParticipationListsEnabled() && plane.ClipParticipationListsAreExclusionLists();
        });
        return Cutter{.object = object, .spares = spares.value_or(false)};
    }) | std::ranges::to<std::vector>();
    const Layout& layout = *scene.layout;
    const auto path_of = [&](std::uint32_t instance) { return std::span{layout.paths[layout.instances[instance].surface]}; };
    const auto seen = [&](std::uint32_t instance) {
        const auto path = path_of(instance);
        const CRhinoObject& top = path.front();
        const auto member_seen = [&](const CRhinoObject& object) {
            return object.IsVisible() && borrowed(object.ObjectLayerPtr()).transform([&](const CRhinoLayer& layer) { return layer.PerViewportIsVisible(viewport); }).value_or(true);
        };
        return top.PerViewportIsVisible(viewport) && active.transform([&](const CRhinoViewport& view) { return top.IsActiveInViewport(view); }).value_or(true)
               && std::ranges::all_of(path | std::views::drop(1), member_seen);
    };
    const auto row_of = [&](std::uint32_t instance) {
        const auto path = path_of(instance);
        const auto cuts = [&](const Cutter& cutter) {
            const auto takes_part = [&](const CRhinoObject& object) { return !cutter.object || cutter.object->ObjectParticipatesWithClippingPlane(&object); };
            return takes_part(path.front()) && (!cutter.spares || std::ranges::all_of(path | std::views::drop(1), takes_part));
        };
        const auto mask = std::ranges::fold_left(std::views::enumerate(cutters), 0U, [&](std::uint32_t held, const auto& entry) {
            const auto& [index, cutter] = entry;
            return held | (cuts(cutter) ? 1U << static_cast<unsigned int>(index) : 0U);
        });
        return rhino_shading_visible{.instance = instance, .planes = mask, .shown = 0U};
    };
    const auto order = [&](const rhino_shading_visible& row) { return std::tuple{scene.part_of(row.instance).row.translucent, layout.instances[row.instance].part, row.planes != 0U}; };
    auto rows = std::views::indices(static_cast<std::uint32_t>(layout.instances.size())) | std::views::filter(seen) | std::views::transform(row_of) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(rows, {}, order);
    return rows;
}

}

// --- [SURFACES]

auto Surface::of(std::span<const rhino_shaded_surface> stated) -> std::expected<std::vector<Surface>, values::Rhino_error> {
    const auto named = stated | std::views::transform(&rhino_shaded_surface::texture_mapping) | std::ranges::to<std::set<const ON_TextureMapping*>>();
    const auto mappings = named | std::views::transform([](const ON_TextureMapping* mapping) static {
        return std::pair{mapping, mapping != nullptr ? std::make_shared<const Mapping>(Mapping{.stated = *mapping, .content = mapping->MappingCRC()}) : nullptr};
    }) | std::ranges::to<std::map<const ON_TextureMapping*, std::shared_ptr<const Mapping>>>();
    return traverse(stated, [&](const rhino_shaded_surface& row) {
        const auto made = [&](std::vector<ON_COMPONENT_INDEX> covered, std::span<const rhino_uuid> instances, const ON_Xform& to_meters) {
            return Surface{
                .to_material = to_meters,
                .path = std::views::concat(instances, std::views::single(row.object)) | std::views::transform([](const rhino_uuid& id) static {
                    return std::bit_cast<ON_UUID>(id);
                }) | std::ranges::to<std::vector>(),
                .faces = std::move(covered),
                .mapping = mappings.find(row.texture_mapping)->second,
                .slot = row.slot,
                .translucent = row.translucent
            };
        };
        return require(row.slot != rhino_shading_no_slot, values::Rhino_error::out_of_range).and_then([&] {
            return build_from(made,
                values::elements_of(row.faces, row.face_count).and_then([](std::span<const rhino_component_index> rows) static { return traverse(rows, values::component_index_of); }),
                values::elements_of(row.instances_outermost_first, row.instance_count),
                values::check(std::bit_cast<ON_Xform>(row.object_to_material_meters)));
        });
    });
}

// --- [MESHES]

auto Mesh_source::of(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<Mesh_source, values::Rhino_error> {
    const auto* const geometry = object.Geometry();
    const auto faced = [](const std::shared_ptr<const ON_Mesh>& mesh) static { return mesh != nullptr && mesh->FaceCount() > 0; };
    const auto meshed = [faced](Render_meshes held) { return require(std::ranges::any_of(held.meshes, faced), values::Rhino_error::missing).transform([&] { return Mesh_source{std::move(held)}; }); };
    const auto of_custom = [faced](Custom_meshes held) {
        return all(require(!held.recolored, values::Rhino_error::unsupported), require(std::ranges::any_of(held.parts, faced, &Custom_meshes::Part::mesh), values::Rhino_error::missing))
            .transform([&] { return Mesh_source{std::move(held)}; });
    };
    const auto of_brep = [&](const ON_Brep& brep) {
        auto meshes = std::views::indices(brep.m_F.Count()) | std::views::transform([&](int face) { return brep.m_F[face].SharedMesh(ON::render_mesh); }) | std::ranges::to<std::vector>();
        return meshed({.meshes = std::move(meshes), .face = ON_COMPONENT_INDEX::TYPE::brep_face});
    };
    const auto of_subd = [](const CRhinoSubDObject& stated) static {
        const auto faces = stated.SubDRef();
        const Limit_mesh held{.mesh = faces.SubD().SubDSurfaceMesh(), .faces = faces};
        return require(held.mesh.FragmentCount() > 0U, values::Rhino_error::missing).transform([&] { return Mesh_source{held}; });
    };
    const auto of_others = [&] {
        const auto face = ON_Mesh::Cast(geometry) != nullptr        ? ON_COMPONENT_INDEX::TYPE::mesh_face
                          : ON_Extrusion::Cast(geometry) != nullptr ? ON_COMPONENT_INDEX::TYPE::extrusion_wall_surface
                                                                    : ON_COMPONENT_INDEX::TYPE::invalid_type;
        const bool lent = CRhinoMeshObject::Cast(&object) == nullptr && CRhinoExtrusionObject::Cast(&object) == nullptr;
        return meshed({.meshes = object.GetMeshes(ON::render_mesh), .face = face, .lent = lent});
    };
    const auto brep = borrowed(ON_Brep::Cast(geometry));
    const auto subd = borrowed(CRhinoSubDObject::Cast(&object));
    auto custom = custom_meshes_of(object, pipeline);
    return custom ? of_custom(*std::move(custom)) : brep ? of_brep(*brep) : subd ? of_subd(*subd) : of_others();
}

auto Mesh_source::lent() const -> bool {
    return visit<bool>(Overloaded{[](const Render_meshes& held) static { return held.lent; }, [](const auto&) static { return false; }});
}

auto Mesh_source::turns() const -> bool {
    return visit<bool>(Overloaded{[](const Custom_meshes& held) static { return held.turns; }, [](const auto&) static { return false; }});
}

auto Mesh::of(const graphics::scheduling::Memory& memory, Mesh_source source) -> std::expected<Mesh, values::Rhino_error> {
    Triangulation made;
    source.visit(Overloaded{
        [&](const Render_meshes& held) {
            const bool by_face = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face;
            std::ranges::for_each(held.meshes, [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                std::ranges::for_each(borrowed(mesh.get()), [&](const ON_Mesh& drawn) { made.add(drawn, ON_Xform::IdentityTransformation, by_face); });
                made.end_part(!by_face);
            });
        },
        [&](const Custom_meshes& held) {
            std::ranges::for_each(held.parts, [&](const Custom_meshes::Part& part) { made.add(*part.mesh, part.to_object, false); });
            made.end_part();
        },
        [&](const Limit_mesh& held) { std::ranges::for_each(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { made.add(fragment); }); }
    });
    ON_BoundingBox box;
    std::ranges::for_each(made.positions, [&](const ON_3dPoint& position) { box.Set(position, 1); });
    const ON_3dPoint middle = box.Center();
    const auto vertex = [&middle](const ON_3dPoint& position, const ON_3fVector& normal) { return rhino_shading_vertex{.position = packed(position - middle), .normal = packed(normal)}; };
    graphics::scheduling::Storing storing{.memory = memory};
    const auto vertices = storing.copy(std::views::zip_transform(vertex, made.positions, made.normals) | std::ranges::to<std::vector>());
    const auto indices = storing.copy(made.indices);
    return std::move(storing.outcome).transform_error(viewport::refusal_of).and_then([&] { return require(!made.indices.empty(), values::Rhino_error::missing); }).transform([&] {
        return Mesh{
            .source = std::move(source),
            .middle = middle,
            .reach = 0.5 * box.Diagonal(),
            .starts = std::move(made.starts),
            .subd_faces = std::move(made.subd_faces),
            .vertices = vertices,
            .indices = indices
        };
    });
}

auto Mesh::triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto extruded = borrowed(ON_Extrusion::Cast(object.Geometry()));
    const auto sides = [&](const ON_Extrusion& beam) {
        const auto mesh = source.visit<std::shared_ptr<const ON_Mesh>>(Overloaded{
            [](const Render_meshes& held) static { return held.meshes.size() == 1UZ ? held.meshes.front() : nullptr; }, [](const auto&) static { return std::shared_ptr<const ON_Mesh>{}; }
        });
        return require(mesh != nullptr, values::Rhino_error::unsupported)
            .and_then([&] { return traverse(faces, [&](ON_COMPONENT_INDEX face) { return triangles_of(beam, *mesh, face); }); })
            .transform([](const std::vector<std::vector<rhino_range>>& rows) static { return merged(rows | std::views::join | std::ranges::to<std::vector>()); });
    };
    const auto rows_of = [this](ON_COMPONENT_INDEX face) {
        return source.visit<std::expected<std::vector<std::size_t>, values::Rhino_error>>(Overloaded{
            [&](const Render_meshes& held) {
                ON_MeshNgonBuffer buffer;
                const bool by_face = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face && held.meshes.size() == 1UZ;
                const auto ngon = borrowed(by_face ? held.meshes.front()->NgonFromComponentIndex(buffer, face) : nullptr);
                const auto of_ngon = [](const ON_MeshNgon& found) static {
                    return std::views::counted(found.m_fi, static_cast<std::ptrdiff_t>(found.m_Fcount)) | std::ranges::to<std::vector<std::size_t>>();
                };
                const bool named = by_face ? ngon.has_value() : face.m_type == held.face && face.m_index >= 0;
                return require(named, by_face ? values::Rhino_error::missing : values::Rhino_error::mismatched).transform([&] {
                    return ngon ? of_ngon(*ngon) : std::vector{static_cast<std::size_t>(face.m_index)};
                });
            },
            [](const Custom_meshes&) static { return std::expected<std::vector<std::size_t>, values::Rhino_error>{std::unexpect, values::Rhino_error::unsupported}; },
            [&](const Limit_mesh&) {
                auto rows =
                    std::views::indices(subd_faces.size()) | std::views::filter([&](std::size_t row) { return std::cmp_equal(subd_faces[row], face.m_index); }) | std::ranges::to<std::vector>();
                return all(require(face.m_type == ON_COMPONENT_INDEX::TYPE::subd_face, values::Rhino_error::mismatched), require(!rows.empty(), values::Rhino_error::missing)).transform([&] {
                    return std::move(rows);
                });
            }
        });
    };
    const auto range_of = [this](std::size_t row) {
        return require(row + 1UZ < starts.size(), values::Rhino_error::out_of_range).transform([&] { return rhino_range{.first = starts[row], .count = starts[row + 1UZ] - starts[row]}; });
    };
    const auto chosen = [&] {
        return traverse(faces, rows_of).and_then([&](const std::vector<std::vector<std::size_t>>& rows) { return traverse(rows | std::views::join, range_of); }).transform(merged);
    };
    return faces.empty() ? std::expected<std::vector<rhino_range>, values::Rhino_error>{std::vector{rhino_range{.first = 0U, .count = starts.back()}}} : extruded ? sides(*extruded) : chosen();
}

auto Mesh::coordinates(const graphics::scheduling::Memory& memory, const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error> {
    const auto of_mesh = [&](const ON_Mesh& mesh, const ON_Xform& to_object) {
        return filled(ON_SimpleArray<ON_3fPoint>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_3fPoint>& at) {
            return mapping.GetTextureCoordinates(mesh, at, &to_object) && at.Count() == mesh.VertexCount();
        }).transform([&](const ON_SimpleArray<ON_3fPoint>& at) { return at | std::views::transform(packed) | std::ranges::to<std::vector>(); });
    };
    const auto of_fragment = [&](const ON_SubDMeshFragment& fragment) {
        return traverse(std::views::indices(fragment.PointCount()), [&](unsigned int index) {
            return filled(ON_3dPoint{}, values::Rhino_error::declined, [&](ON_3dPoint& at) {
                return mapping.Evaluate(strided(*fragment.m_P, fragment.m_P_stride, index), ON_3dVector{strided(*fragment.m_N, fragment.m_N_stride, index)}, &at) != 0;
            }).transform(packed);
        });
    };
    const auto found = source.visit<std::expected<std::vector<std::vector<packed_float3>>, values::Rhino_error>>(Overloaded{
        [&](const Render_meshes& held) {
            const auto present = [](const std::shared_ptr<const ON_Mesh>& mesh) static { return mesh != nullptr; };
            return traverse(held.meshes | std::views::filter(present), [&](const std::shared_ptr<const ON_Mesh>& mesh) { return of_mesh(*mesh, ON_Xform::IdentityTransformation); });
        },
        [&](const Custom_meshes& held) { return traverse(held.parts, [&](const Custom_meshes::Part& part) { return of_mesh(*part.mesh, part.to_object); }); },
        [&](const Limit_mesh& held) { return traverse(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { return of_fragment(fragment); }); }
    });
    return found.and_then([&memory](const std::vector<std::vector<packed_float3>>& rows) {
        graphics::scheduling::Storing storing{.memory = memory};
        const auto made = storing.copy(rows | std::views::join | std::ranges::to<std::vector>());
        return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] { return made; });
    });
}

auto Mesh_cache::find(const graphics::scheduling::Memory& memory, const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<std::shared_ptr<Entry>, values::Rhino_error> {
    return Mesh_source::of(object, pipeline).transform([&](Mesh_source source) {
        const auto serial = object.RuntimeSerialNumber();
        const auto [first, last] = entries_.equal_range(serial);
        const auto standing = std::ranges::subrange(first, last) | std::views::values | std::views::transform([](const std::weak_ptr<Entry>& held) static { return held.lock(); });
        const auto same = [&](const std::shared_ptr<Entry>& held) { return held != nullptr && held->device == memory.device && held->source == source; };
        const auto formed = [&] {
            const auto made = [memory, source] { return Mesh::of(memory, source).transform([](Mesh mesh) static { return std::make_shared<const Mesh>(std::move(mesh)); }); };
            auto entry = std::make_shared<Entry>(Entry{.source = source, .device = memory.device, .mesh = {.made = workers_.start(made)}});
            entries_.emplace(serial, entry);
            return entry;
        };
        auto found = data::outcomes::find(standing, same);
        return found ? *std::move(found) : formed();
    });
}

auto Mesh_cache::lay(const graphics::scheduling::Memory& memory, Entry& entry, const std::shared_ptr<const Mapping>& mapping) -> std::shared_ptr<const Formed<id<MTLBuffer>>> {
    const auto made = [&] {
        const auto work = [memory, mapping, mesh = entry.mesh.made.get()] {
            return mesh.and_then([&](const std::shared_ptr<const Mesh>& held) { return held->coordinates(memory, mapping->stated); });
        };
        auto laid = std::make_shared<const Formed<id<MTLBuffer>>>(Formed<id<MTLBuffer>>{.made = workers_.start(work)});
        std::erase_if(entry.mapped, [](const auto& row) static { return row.second.expired(); });
        entry.mapped.insert_or_assign(mapping->content, laid);
        return laid;
    };
    const auto found = data::outcomes::find(entry.mapped, mapping->content).transform([](const auto& held) static { return held.lock(); }).value_or(nullptr);
    return found != nullptr ? found : made();
}

auto Mesh_cache::drop_released() -> void {
    std::erase_if(entries_, [](const auto& row) static { return row.second.expired(); });
}

// --- [SCENES]

namespace {

auto view_of(const CRhinoDisplayPipeline& pipeline) -> ON_Xform {
    return filled(ON_Xform{ON_Xform::IdentityTransformation}, values::Rhino_error::invalid, [&pipeline](ON_Xform& to_clip) {
        return pipeline.VP().GetXform(ON::world_cs, ON::clip_cs, to_clip);
    }).value_or(ON_Xform::IdentityTransformation);
}

struct Standing {
    Ball ball;
    rhino_shading_instance row;
};

auto placed_in(const Layout& layout, const Layout::Instance& instance, const ON_Xform& to_document) -> Standing {
    const ON_3dPoint middle = to_document * ON_3dPoint::Origin;
    const ON_3dPoint origin = layout.meters * middle;
    const auto corner = [&](unsigned int side) {
        return (to_document * ON_3dVector{(side & 1U) != 0U ? instance.reach.x : -instance.reach.x, (side & 2U) != 0U ? instance.reach.y : -instance.reach.y, instance.reach.z}).Length();
    };
    return {
        .ball = {.middle = middle, .radius = std::ranges::max(std::views::indices(4U) | std::views::transform(corner))},
        .row = {.axes = axes_of(to_document, layout.meters), .origin = packed(origin), .rest = rest_of(origin), .part = instance.part}
    };
}

}

auto Layout::serves(Source wanted, const CRhinoDisplayPipeline& pipeline) const -> bool {
    wanted.formed = whole ? source.formed : wanted.formed;
    return source == wanted && (!turns || seen_through == view_of(pipeline));
}

auto Layout::of(const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, dispatch_time_t until)
    -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error> {
    struct Met {
        Placement at;
        Form form;
    };

    const auto surfaces = source.surfaces;
    Layout layout{.source = std::move(source), .seen_through = view_of(pipeline), .meters = ON::UnitScale(document.Properties().ModelUnitsAndTolerances().m_unit_system, ON::LengthUnitSystem::Meters)};
    std::map<const CRhinoInstanceDefinition*, ankerl::unordered_dense::map<ON_UUID, const CRhinoObject*, ON_UuidHasher>> definitions;
    std::map<std::array<std::byte, sizeof(rhino_shading_part)>, std::uint32_t> known;
    std::map<unsigned int, std::shared_ptr<Mesh_cache::Entry>> entries;
    const auto member_in = [&](const CRhinoInstanceDefinition& definition, const ON_UUID& id) {
        const auto [entry, added] = definitions.try_emplace(&definition);
        auto& members = entry->second;
        std::ranges::for_each(std::views::indices(added ? definition.ObjectCount() : 0),
            [&](int index) { std::ranges::for_each(borrowed(definition.Object(index)), [&](const CRhinoObject& member) { members.emplace(member.ModelObjectId(), &member); }); });
        const auto found = members.find(id);
        return data::outcomes::present(found != members.end() ? found->second : nullptr, values::Rhino_error::missing);
    };
    const auto entered = [&](Placement at, const ON_UUID& id) {
        return require(!draws_custom_meshes(at.path.back(), pipeline), values::Rhino_error::unsupported)
            .and_then([&] { return values::as<CRhinoInstanceObject>(at.path.back().get()); })
            .and_then([&](const CRhinoInstanceObject& instance) {
                return data::outcomes::present(instance.InstanceDefinition(), values::Rhino_error::missing)
                    .and_then([&](const CRhinoInstanceDefinition& definition) { return member_in(definition, id); })
                    .transform([&](const CRhinoObject& member) {
                        at.path.emplace_back(member);
                        return Placement{.path = std::move(at.path), .to_document = at.to_document * instance.InstanceXform()};
                    });
            });
    };
    const auto placed = [&](const Surface& surface) {
        return data::outcomes::present(CRhinoObject::FromId(document.RuntimeSerialNumber(), surface.path.front()), values::Rhino_error::missing).and_then([&](const CRhinoObject& top) {
            return fold(surface.path | std::views::drop(1), Placement{.path = {top}, .to_document = ON_Xform::IdentityTransformation}, entered);
        });
    };
    const auto entry_of = [&](const CRhinoObject& object) {
        const auto read = [&] {
            return meshes.find(memory, object, pipeline).transform([&](std::shared_ptr<Mesh_cache::Entry> entry) {
                return entries.emplace(object.RuntimeSerialNumber(), std::move(entry)).first->second;
            });
        };
        return data::outcomes::present(find(entries, object.RuntimeSerialNumber()), read);
    };
    const auto meet = [&](const Surface& surface) {
        return placed(surface).and_then(
            [&](Placement at) { return entry_of(at.path.back()).transform([&](std::shared_ptr<Mesh_cache::Entry> entry) { return Met{.at = std::move(at), .form = {.entry = std::move(entry)}}; }); });
    };
    const auto part_of = [&](const Surface& surface, const Mesh& mesh, const rhino_range& triangles, id<MTLBuffer> _Nullable coordinates) {
        const ON_Xform to_material = coordinates != nil ? surface.to_material : surface.to_material * ON_Xform::TranslationTransformation(mesh.middle - ON_3dPoint::Origin);
        const rhino_shading_part row{
            .material_axes = axes_of(to_material),
            .material_origin = packed(to_material * ON_3dPoint::Origin),
            .vertices = mesh.vertices.gpuAddress,
            .coordinates = coordinates.gpuAddress,
            .indices = mesh.indices.gpuAddress,
            .first_triangle = triangles.first,
            .triangle_count = triangles.count,
            .slot = surface.slot,
            .area = layout.slots[surface.slot].area,
            .translucent = surface.translucent ? 1U : 0U,
            .whole = surface.whole_object() ? 1U : 0U
        };
        const auto key = std::bit_cast<std::array<std::byte, sizeof(rhino_shading_part)>>(row);
        const auto found = known.find(key);
        const auto made = [&] {
            std::vector<id<MTLResource>> resources{mesh.vertices, mesh.indices, coordinates};
            std::erase(resources, nil);
            layout.parts.push_back({.row = row, .indices = mesh.indices, .resources = std::move(resources)});
            return known.emplace(key, static_cast<std::uint32_t>(layout.parts.size() - 1UZ)).first;
        };
        return (found != known.end() ? found : made())->second;
    };
    const auto put = [&](std::uint32_t index, const Surface& surface, const Mesh& mesh, const ON_Xform& to_document, const rhino_range& triangles, id<MTLBuffer> _Nullable coordinates) {
        const auto number = static_cast<std::uint32_t>(layout.instances.size());
        const std::array<std::uint64_t, 4> drawn{mesh.vertices.gpuAddress, surface.slot, triangles.first, triangles.count};
        const auto identity = graphics::scheduling::Digest{}.add(std::as_bytes(std::span{surface.path})).add(std::as_bytes(std::span{drawn})).value();
        const auto& instance =
            layout.instances.emplace_back(Instance{.to_document = to_document, .reach = mesh.reach, .identity = identity, .part = part_of(surface, mesh, triangles, coordinates), .surface = index});
        const auto [ball, row] = placed_in(layout, instance, to_document);
        layout.balls.push_back(ball);
        layout.rows.push_back(row);
        layout.numbers.emplace(identity, number);
        layout.placed[surface.path.front()].push_back(number);
    };
    const auto add = [&](std::uint32_t index, const Surface& surface, const Met& met) {
        return met.form.entry->mesh.made.get().and_then([&](const std::shared_ptr<const Mesh>& mesh) {
            const ON_Xform to_document = met.at.to_document * ON_Xform::TranslationTransformation(mesh->middle - ON_3dPoint::Origin);
            return build_from(
                [&](const std::vector<rhino_range>& ranges, std::optional<id<MTLBuffer>> coordinates) {
                    std::ranges::for_each(ranges, [&](const rhino_range& triangles) { put(index, surface, *mesh, to_document, triangles, coordinates.value_or(nil)); });
                },
                mesh->triangles(met.at.path.back(), surface.faces),
                decode_optional(borrowed(surface.mapping.get()), [&](const Mapping&) { return met.form.coordinates->made.get(); }));
        });
    };
    std::ranges::for_each(*surfaces, [&](const Surface& surface) { layout.slots.try_emplace(surface.slot); });
    std::ranges::for_each(std::views::enumerate(layout.slots | std::views::values), [](const auto& row) static {
        const auto& [area, slot] = row;
        slot.area = static_cast<std::uint32_t>(area);
    });
    std::vector<std::expected<Met, values::Rhino_error>> met;
    met.reserve(surfaces->size());
    std::ranges::for_each(*surfaces, [&](const Surface& surface) { met.push_back(meet(surface)); });
    const bool lent = std::ranges::any_of(entries | std::views::values, [](const std::shared_ptr<Mesh_cache::Entry>& entry) static { return entry->source.lent(); });
    const auto limit = lent ? DISPATCH_TIME_FOREVER : until;
    const auto rows = std::views::indices(surfaces->size());
    const auto lay = [&](Form& form, const std::shared_ptr<const Mapping>& mapping) {
        form.coordinates = mapping != nullptr && form.entry->mesh.ready() ? meshes.lay(memory, *form.entry, mapping) : nullptr;
    };
    meshes.workers().wait(limit);
    std::ranges::for_each(rows, [&](std::size_t index) { std::ignore = met[index].transform([&](Met& row) { lay(row.form, (*surfaces)[index].mapping); }); });
    meshes.workers().wait(limit);
    std::ranges::for_each(rows, [&](std::size_t index) {
        const Surface& surface = (*surfaces)[index];
        const auto first = static_cast<std::uint32_t>(layout.instances.size());
        const auto show = [&] { std::ranges::for_each(surface.whole_object(), [&](const ON_UUID& id) { layout.objects.insert_or_assign(id, first); }); };
        const auto outcome = met[index].and_then([&](const Met& row) {
            const bool ready = row.form.ready(surface);
            layout.forms.push_back(row.form);
            layout.turns = layout.turns || row.form.entry->source.turns();
            layout.whole = layout.whole && ready;
            return ready ? add(static_cast<std::uint32_t>(index), surface, row).transform(show) : std::expected<void, values::Rhino_error>{};
        });
        layout.paths.push_back(std::move(met[index]).transform([](Met row) static { return std::move(row.at.path); }).value_or(std::vector<std::reference_wrapper<const CRhinoObject>>{}));
        Slot& slot = layout.slots[surface.slot];
        slot.status = slot.status == rhino_status_done ? values::status_of(outcome) : slot.status;
    });
    meshes.drop_released();
    graphics::scheduling::Storing storing{.memory = memory};
    layout.part_rows = storing.copy(layout.parts | std::views::transform(&Part::row) | std::ranges::to<std::vector>());
    layout.instance_rows = storing.copy(layout.rows);
    return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] {
        return std::shared_ptr<const Layout>{new Layout{std::move(layout)}, values::Release_on_main_thread<Layout>{}};
    });
}

auto Scene::of(const graphics::scheduling::Memory& memory, std::shared_ptr<const Layout> layout, ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions)
    -> std::expected<std::shared_ptr<const Scene>, values::Rhino_error> {
    const Layout& held = *layout;
    const auto moves = [&held](const auto& motion) { return held.placed.contains(motion.first); };
    const bool still = std::ranges::none_of(motions, moves);
    auto balls = held.balls;
    auto rows = still ? std::vector<rhino_shading_instance>{} : held.rows;
    std::ranges::for_each(motions | std::views::filter(moves), [&](const auto& motion) {
        const auto& [object, moved] = motion;
        std::ranges::for_each(held.placed.find(object)->second, [&](std::uint32_t number) {
            const Layout::Instance& instance = held.instances[number];
            const auto [ball, row] = placed_in(held, instance, moved * instance.to_document);
            balls[number] = ball;
            rows[number] = row;
        });
    });
    graphics::scheduling::Storing storing{.memory = memory};
    const auto instance_rows = still ? held.instance_rows : storing.copy(rows);
    return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] {
        return std::make_shared<const Scene>(Scene{.layout = std::move(layout), .motions = std::move(motions), .balls = std::move(balls), .instance_rows = instance_rows});
    });
}

auto Scene::number_in(const Scene& then, std::uint32_t instance) const -> std::uint32_t {
    const auto matched = [&] { return find(then.layout->numbers, layout->instances[instance].identity).transform([](std::uint32_t number) static { return number + 1U; }).value_or(0U); };
    return then.layout == layout ? instance + 1U : matched();
}

// --- [VIEWS]

auto View::of(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const Scene> scene, std::optional<const View&> before) -> std::expected<View, values::Rhino_error> {
    return data::outcomes::present(pass.projection(), values::Rhino_error::unsupported).transform([&](const ON_Xform& world_to_clip) {
        const auto& metadata = pass.metadata.get();
        const auto& seen = pipeline.VP();
        const auto port_id = std::bit_cast<ON_UUID>(metadata.viewport);
        const ON_3dPoint eye = seen.CameraLocation();
        const Layout& layout = *scene->layout;
        const ON_3dPoint origin = layout.meters * eye;
        const auto clipping = viewport::Clipping::of(pipeline);
        const auto cutting = clipping.planes
                             | std::views::filter([&](const ON_ClippingPlaneInfo& plane) { return clipping.enabled && plane.m_bEnabled; })
                             | std::views::take(std::size_t{rhino_shading_most_planes})
                             | std::ranges::to<std::vector>();
        auto ids = cutting | std::views::transform(&ON_ClippingPlaneInfo::m_plane_id) | std::ranges::to<std::vector>();
        const auto listed = [&] { return std::make_shared<const std::vector<rhino_shading_visible>>(shown_instances(pipeline, *scene, port_id, ids)); };
        auto placed_in_view = before && before->scene->layout == scene->layout && before->planes == ids ? before->instances : listed();
        rhino_shading_camera lens{
            .projection =
                {.to_clip = metal_clip(world_to_clip * ON_Xform::TranslationTransformation(eye - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(1.0 / layout.meters)),
                    .eye = packed(origin),
                    .perspective = seen.IsPerspectiveProjection() ? 1.0F : 0.0F,
                    .rest = rest_of(origin),
                    .reserved = 0U},
            .toward = packed(seen.CameraZ()),
            .reserved = 0U,
            .planes = {}
        };
        std::ranges::transform(cutting, std::begin(lens.planes), [&](const ON_ClippingPlaneInfo& plane) {
            const auto& equation = plane.m_plane_equation;
            return rhino_shading_plane{
                .equation = {static_cast<float>(equation.x), static_cast<float>(equation.y), static_cast<float>(equation.z), static_cast<float>(layout.meters * equation.ValueAt(eye))},
                .depth = plane.DepthEnabled() ? static_cast<float>(layout.meters * plane.Depth()) : std::numeric_limits<float>::infinity()
            };
        });
        const auto side = [cells = std::span{world_to_clip.m_xform}](std::size_t index) {
            const auto cell = [&](std::size_t column) { return std::span{cells[3U]}[column] + (index % 2U == 0U ? 1.0 : -1.0) * std::span{cells[index / 2U]}[column]; };
            return ON_PlaneEquation{cell(0U), cell(1U), cell(2U), cell(3U)}.UnitizedPlaneEquation();
        };
        const auto sides = std::views::indices(6UZ) | std::views::transform(side) | std::ranges::to<std::vector>();
        const auto in_frustum = [&](const rhino_shading_visible& row) {
            const Ball& ball = scene->balls[row.instance];
            return std::ranges::none_of(sides, [&](const ON_PlaneEquation& plane) { return plane.ValueAt(ball.middle) < -ball.radius; });
        };
        auto visible = *placed_in_view | std::views::filter(in_frustum) | std::ranges::to<std::vector>();
        const auto opaque = [&](const rhino_shading_visible& row) { return scene->part_of(row.instance).row.translucent == 0U; };
        const auto distance = [&](const rhino_shading_visible& row) { return scene->balls[row.instance].middle.DistanceTo(eye); };
        std::ranges::stable_sort(std::ranges::partition_point(visible, opaque), visible.end(), std::ranges::greater{}, distance);
        const rhino_region& port = metadata.viewport_port;
        return View{
            .camera = lens,
            .scene = std::move(scene),
            .instances = std::move(placed_in_view),
            .planes = std::move(ids),
            .rows = std::move(visible),
            .format = pass.format,
            .viewport_id = port_id,
            .size = port.width > 0 && port.height > 0 ? ON_2iSize{port.width, port.height} : ON_2iSize{metadata.frame_width, metadata.frame_height},
            .stereo_eye = pipeline.ActiveStereoProjection()
        };
    });
}

auto View::shows_same(const View& other) const -> bool {
    return scene == other.scene && instances == other.instances && stereo_eye == other.stereo_eye && size.cx == other.size.cx && size.cy == other.size.cy
           && std::ranges::equal(std::as_bytes(std::span{&camera, 1UZ}), std::as_bytes(std::span{&other.camera, 1UZ}));
}

auto runs_of(const Layout& layout, std::span<const rhino_shading_visible> rows) -> std::vector<Run> {
    const auto alike = [&](const rhino_shading_visible& left, const rhino_shading_visible& right) {
        return layout.instances[left.instance].part == layout.instances[right.instance].part && (left.planes != 0U) == (right.planes != 0U) && (left.shown != 0U) == (right.shown != 0U);
    };
    return rows | std::views::chunk_by(alike) | std::views::transform([&](const auto& run) {
        const rhino_shading_visible& head = run.front();
        return Run{
            .part = layout.instances[head.instance].part,
            .rows = {.first = static_cast<std::uint32_t>(std::ranges::distance(rows.begin(), run.begin())), .count = static_cast<std::uint32_t>(std::ranges::size(run))},
            .clipped = head.planes != 0U,
            .shown = head.shown != 0U
        };
    }) | std::ranges::to<std::vector>();
}

}
