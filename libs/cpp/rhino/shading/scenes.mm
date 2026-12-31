#include "scenes.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <future>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/transients.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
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
using data::outcomes::alternative;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::find;
using data::outcomes::fold;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr ON__UINT32 display_flags{RhRdk::CustomRenderMeshes::IManager::Flags::IsDocumentObject | RhRdk::CustomRenderMeshes::IManager::Flags::ReturnNullForStandardMaterial};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TRIANGLES]

struct Subd_fragment {
    unsigned int face;
    std::uint32_t row;
};

struct Triangulation {
    std::vector<ON_3dPoint> positions{};
    std::vector<ON_3fVector> normals{};
    std::vector<std::uint32_t> indices{};
    std::vector<std::uint32_t> starts{0U};
    std::vector<Subd_fragment> subd_faces{};

    auto end_part(bool ends = true) -> void { starts.insert(starts.end(), ends ? 1UZ : 0UZ, static_cast<std::uint32_t>(indices.size() / 3UZ)); }

    auto add_quad(std::uint32_t base, const auto& quad, bool drawn = true) -> void {
        static constexpr std::array corners{0UZ, 1UZ, 2UZ, 2UZ, 3UZ, 0UZ};
        indices.append_range(corners
                             | std::views::take(!drawn               ? 0
                                                : quad[2] == quad[3] ? 3
                                                                     : 6)
                             | std::views::transform([&](std::size_t corner) { return base + static_cast<std::uint32_t>(quad[corner]); }));
    }

    auto add(const ON_Mesh& mesh, const ON_Xform& to_object, bool by_face) -> void {
        const auto base = static_cast<std::uint32_t>(positions.size());
        const auto count = mesh.VertexCount();
        const bool stated = mesh.HasVertexNormals();
        const bool identity = to_object.IsIdentity();
        const auto turned = !stated || identity ? ON_Xform::IdentityTransformation : filled(ON_Xform{ON_Xform::IdentityTransformation}, values::Rhino_error::invalid, [&to_object](ON_Xform& turn) {
            return to_object.GetSurfaceNormalXform(turn) != 0.0;
        }).value_or(ON_Xform::IdentityTransformation);
        const auto vertices = std::views::indices(count);
        positions.append_range(vertices | std::views::transform([&](int index) { return identity ? mesh.Vertex(index) : to_object * mesh.Vertex(index); }));
        normals.append_range(vertices | std::views::transform([&](int index) {
            return !stated ? ON_3fVector::ZeroVector : identity ? mesh.m_N[index] : ON_3fVector{turned * ON_3dVector{mesh.m_N[index]}};
        }));
        std::ranges::for_each(mesh.m_F, [&](const ON_MeshFace& face) {
            add_quad(base, std::span{face.vi}, face.IsValid(count));
            end_part(by_face);
        });
    }

    auto add(const ON_SubDMeshFragment& fragment) -> void {
        const auto base = static_cast<std::uint32_t>(positions.size());
        const auto points = std::views::indices(fragment.PointCount());
        positions.append_range(points | std::views::transform([&](unsigned int index) { return fragment.VertexPoint(index); }));
        normals.append_range(points | std::views::transform([&](unsigned int index) { return ON_3fVector{fragment.VertexNormal(index)}; }));
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(fragment.m_grid.m_F_count)),
            [&](std::size_t index) { add_quad(base, borrowed(std::next(fragment.m_grid.m_F, static_cast<std::ptrdiff_t>(index * fragment.m_grid.m_F_stride)), 4UZ)); });
        subd_faces.push_back({.face = borrowed(fragment.m_face).transform(&ON_SubDFace::m_id).value_or(0U), .row = static_cast<std::uint32_t>(starts.size() - 1UZ)});
        end_part();
    }
};

// --- [EXTRUSIONS]

struct Extruded_side {
    std::array<ON_PlaneEquation, 2> ends;
    ON_Xform to_profile;
    ON_3dVector step;
    double slack;
    unsigned int caps;

    static auto of(const ON_Extrusion& beam, const ON_Mesh& mesh) -> std::expected<Extruded_side, values::Rhino_error> {
        ON_Plane bottom;
        ON_Plane top;
        ON_Xform to_profile;
        const ON_3dVector path = beam.PathTangent();
        const bool found = beam.GetProfilePlane(0.0, bottom) && beam.GetProfilePlane(1.0, top) && beam.GetProfileTransformation(0.0, to_profile) && to_profile.Invert();
        const double along = found ? ON_3dVector{bottom.plane_equation.x, bottom.plane_equation.y, bottom.plane_equation.z} * path : 0.0;
        return require(found && std::abs(along) > ON_ZERO_TOLERANCE, values::Rhino_error::invalid).transform([&] {
            const double epsilon = mesh.HasDoublePrecisionVertices() ? std::numeric_limits<double>::epsilon() : double{std::numeric_limits<float>::epsilon()};
            return Extruded_side{
                .ends = {bottom.plane_equation, top.plane_equation},
                .to_profile = to_profile,
                .step = path / along,
                .slack = ON_ZERO_TOLERANCE + epsilon * beam.BoundingBox().MaximumDistanceTo(ON_3dPoint::Origin),
                .caps = static_cast<unsigned int>(beam.IsCapped())
            };
        });
    }

    auto part(const ON_Extrusion& beam, std::span<const ON_3dPoint> corners) const -> ON_COMPONENT_INDEX {
        const auto capped = [&](const ON_PlaneEquation& plane) { return std::ranges::all_of(corners, [&](const ON_3dPoint& corner) { return std::abs(plane.ValueAt(corner)) < slack; }); };
        const auto wall = [&] {
            const ON_3dPoint& corner = corners.front();
            const ON_3dPoint on_profile = to_profile * (corner - ends.front().ValueAt(corner) * step);
            const auto nearest = [&](int index) {
                const auto distance = borrowed(beam.Profile(index))
                                          .and_then([&](const ON_Curve& profile) {
                                              double at{};
                                              return profile.GetClosestPoint(on_profile, &at) ? std::optional{profile.PointAt(at).DistanceTo(on_profile)} : std::nullopt;
                                          })
                                          .value_or(std::numeric_limits<double>::infinity());
                return std::pair{distance, index};
            };
            return std::ranges::min(std::views::indices(beam.ProfileCount()) | std::views::transform(nearest)).second;
        };
        const auto indices = std::views::indices(ends.size());
        const auto cap = std::ranges::find_if(indices, [&](std::size_t end) { return (caps & (1U << end)) != 0U && capped(ends[end]); });
        return cap != indices.end() ? ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::extrusion_cap_surface, static_cast<int>(*cap)}
                                    : ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::extrusion_wall_surface, beam.ProfileCount() > 1 ? wall() : 0};
    }
};

// --- [MESHES]

struct Render_meshes {
    std::vector<std::shared_ptr<const ON_Mesh>> meshes;
    ON_COMPONENT_INDEX::TYPE face;
    bool lent{};

    auto operator==(const Render_meshes&) const -> bool = default;
};

struct Custom_meshes {
    struct Part {
        std::shared_ptr<const ON_Mesh> mesh;
        ON_Xform to_object;
    };

    std::vector<Part> parts;
    std::size_t vertices;
    ON__UINT32 hash;
    bool incomplete;
    bool turns;

    auto operator==(const Custom_meshes& other) const -> bool { return hash == other.hash && vertices == other.vertices && incomplete == other.incomplete && turns == other.turns; }
};

struct Limit_mesh {
    ON_SubDMesh mesh;
    ON_SubDRef faces;

    auto operator==(const Limit_mesh& other) const -> bool { return mesh.ContentSerialNumber() == other.mesh.ContentSerialNumber(); }
};

struct Mesh_source : std::variant<Render_meshes, Custom_meshes, Limit_mesh> {
    using variant::variant;

    static auto of(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<Mesh_source, values::Rhino_error>;

    auto lent() const -> bool { return alternative<Render_meshes>(*this).transform(&Render_meshes::lent).value_or(false); }

    auto turns() const -> bool { return alternative<Custom_meshes>(*this).transform(&Custom_meshes::turns).value_or(false); }
};

struct Mesh {
    Mesh_source source;
    ON_3dPoint middle;
    ON_3dVector reach;
    std::vector<std::uint32_t> starts;
    std::vector<Subd_fragment> subd_faces;
    id<MTLBuffer> _Nonnull vertices;
    id<MTLBuffer> _Nonnull indices;

    static auto of(const graphics::scheduling::Memory& memory, Mesh_source source) -> std::expected<Mesh, values::Rhino_error>;

    auto triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;

    auto coordinates(const graphics::scheduling::Memory& memory, const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error>;
};

// --- [RECORDS]

struct Standing {
    Ball ball;
    Instance row{};
};

}

// --- [CACHE]

struct Mapping {
    ON_TextureMapping stated;
    ON__UINT32 content{};
};

struct Mapped_coordinates {
    std::shared_future<std::expected<id<MTLBuffer>, values::Rhino_error>> buffer;
};

struct Mesh_entry {
    Mesh_source source;
    id<MTLDevice> _Nonnull device;
    std::shared_future<std::expected<Mesh, values::Rhino_error>> mesh;
    std::flat_map<ON__UINT32, std::weak_ptr<const Mapped_coordinates>> mapped{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [BUFFERS]

template <typename Item, std::invocable<std::span<Item>> Fill>
auto stored_buffer(graphics::scheduling::Storing& storing, std::size_t count, Fill fill) -> id<MTLBuffer> {
    const auto made = storing.room<Item>(count, MTLResourceStorageModeShared);
    std::ignore = storing.outcome.transform([&] { std::invoke(fill, borrowed(static_cast<Item*>(made.contents), count)); });
    return made;
}

auto ready(const auto& future) -> bool { return future.wait_for(std::chrono::seconds::zero()) == std::future_status::ready; }

template <std::invocable Make, typename Result = std::invoke_result_t<Make&>>
auto launch(dispatch_group_t group, Make make) -> std::shared_future<Result> {
    const std::shared_ptr<std::packaged_task<Result()>> task{new std::packaged_task<Result()>{std::move(make)}, values::Release_on_main_thread<std::packaged_task<Result()>>{}};
    auto made = task->get_future().share();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0U), ^{
        std::invoke(*task);
    });
    return made;
}

// --- [TRIANGLES]

auto fragments_of(const ON_SubDMesh& mesh [[clang::lifetimebound]]) {
    return values::linked(borrowed(mesh.FirstFragment()), &ON_SubDMeshFragment::m_next_fragment, static_cast<std::size_t>(mesh.FragmentCount()));
}

auto draws_custom_meshes(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> bool {
    ON__UINT32 flags = display_flags;
    const auto* const attributes = pipeline.DisplayAttrs();
    return attributes != nullptr && object.HasCustomRenderMeshes(ON::render_mesh, &pipeline.VP(), &flags, nullptr, attributes);
}

auto append_range(std::vector<rhino_range>& ranges, rhino_range next) -> void {
    const bool overlaps = !ranges.empty() && ranges.back().first + ranges.back().count >= next.first;
    rhino_range& current = overlaps ? ranges.back() : ranges.emplace_back(next);
    current.count = std::max(current.first + current.count, next.first + next.count) - current.first;
}

auto merged(std::vector<rhino_range> ranges) -> std::vector<rhino_range> {
    std::ranges::sort(ranges, {}, &rhino_range::first);
    std::vector<rhino_range> joined;
    std::ranges::for_each(ranges | std::views::filter([](rhino_range range) static { return range.count != 0U; }), [&](rhino_range next) { append_range(joined, next); });
    return joined;
}

// --- [EXTRUSIONS]

auto triangles_of(const ON_Extrusion& beam, const ON_Mesh& mesh, std::span<const ON_COMPONENT_INDEX> sides) -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto valid = [&beam](ON_COMPONENT_INDEX side) {
        return side.m_type == ON_COMPONENT_INDEX::extrusion_cap_surface ? side.m_index == 0 || side.m_index == 1
                                                                        : side.m_type == ON_COMPONENT_INDEX::extrusion_wall_surface && side.m_index >= 0 && side.m_index < beam.ProfileCount();
    };
    return require(std::ranges::all_of(sides, valid), values::Rhino_error::mismatched).and_then([&] { return Extruded_side::of(beam, mesh); }).and_then([&](const Extruded_side& profile) {
        const std::flat_set<ON_COMPONENT_INDEX> requested{sides.begin(), sides.end()};
        auto missing = requested;
        std::vector<rhino_range> found;
        std::uint32_t first{};
        std::ranges::for_each(mesh.m_F | std::views::filter([&](const ON_MeshFace& face) { return face.IsValid(mesh.VertexCount()); }), [&](const ON_MeshFace& face) {
            const std::uint32_t count = face.IsTriangle() ? 1U : 2U;
            const auto side = profile.part(beam, std::array{mesh.Vertex(face.vi[0]), mesh.Vertex(face.vi[1]), mesh.Vertex(face.vi[2]), mesh.Vertex(face.vi[3])});
            std::ranges::for_each(borrowed(requested.find(side), requested.end()), [&](const ON_COMPONENT_INDEX& selected) {
                missing.erase(selected);
                append_range(found, {.first = first, .count = count});
            });
            first += count;
        });
        return require(missing.empty(), values::Rhino_error::missing).transform([&] { return std::move(found); });
    });
}

// --- [MESHES]

auto Mesh_source::of(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<Mesh_source, values::Rhino_error> {
    const auto* const geometry = object.Geometry();
    const auto faced = [](const std::shared_ptr<const ON_Mesh>& mesh) static { return mesh != nullptr && mesh->FaceCount() > 0; };
    const auto meshed = [faced](Render_meshes held) { return require(std::ranges::any_of(held.meshes, faced), values::Rhino_error::missing).transform([&] { return Mesh_source{std::move(held)}; }); };
    const auto of_custom = [faced](const RhRdk::CustomRenderMeshes::IRenderMeshes& held, ON__UINT32 flags) {
        const auto instances = std::views::indices(held.InstanceCount()) | std::views::transform([first = held.cbegin()](std::size_t index) -> const auto& { return first[index]; });
        const auto part = [](const auto& instance) static -> std::optional<Custom_meshes::Part> {
            auto mesh = instance->Geometry().Mesh();
            return mesh ? std::optional{Custom_meshes::Part{.mesh = std::move(mesh), .to_object = instance->Xform()}} : std::nullopt;
        };
        auto parts = instances | std::views::transform(part) | std::views::join | std::ranges::to<std::vector>();
        const auto vertices = std::ranges::fold_left(parts, 0UZ, [](std::size_t sum, const Custom_meshes::Part& row) static { return sum + static_cast<std::size_t>(row.mesh->VertexCount()); });
        return all(require(std::ranges::none_of(instances, [](const auto& instance) static { return instance->Material() != nullptr; }), values::Rhino_error::unsupported),
            require(std::ranges::any_of(parts, faced, &Custom_meshes::Part::mesh), values::Rhino_error::missing))
            .transform([&] {
                return Mesh_source{Custom_meshes{
                    .parts = std::move(parts),
                    .vertices = vertices,
                    .hash = held.Hash(),
                    .incomplete = (flags & RhRdk::CustomRenderMeshes::IManager::Flags::Incomplete) != 0U,
                    .turns = std::ranges::any_of(instances, [](const auto& instance) static { return instance->IsViewDependent(); })
                }};
            });
    };
    const auto of_brep = [&](const ON_Brep& brep) {
        return meshed(
            {.meshes = brep.m_F | std::views::transform([](const ON_BrepFace& face) static { return face.SharedMesh(ON::render_mesh); }) | std::ranges::to<std::vector>(),
                .face = ON_COMPONENT_INDEX::TYPE::brep_face});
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
    ON__UINT32 flags = display_flags;
    const auto custom = draws_custom_meshes(object, pipeline) ? object.RenderMeshes(ON::render_mesh, &pipeline.VP(), nullptr, &flags, nullptr, pipeline.DisplayAttrs()) : nullptr;
    const auto brep = borrowed(ON_Brep::Cast(geometry));
    const auto subd = borrowed(CRhinoSubDObject::Cast(&object));
    return custom ? of_custom(*custom, flags) : brep ? of_brep(*brep) : subd ? of_subd(*subd) : of_others();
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
            made.positions.reserve(held.vertices);
            made.normals.reserve(held.vertices);
            std::ranges::for_each(held.parts, [&](const Custom_meshes::Part& part) { made.add(*part.mesh, part.to_object, false); });
            made.end_part();
        },
        [&](const Limit_mesh& held) {
            made.subd_faces.reserve(static_cast<std::size_t>(held.mesh.FragmentCount()));
            std::ranges::for_each(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { made.add(fragment); });
            std::ranges::sort(made.subd_faces, {}, &Subd_fragment::face);
        }
    });
    return require(!made.indices.empty(), values::Rhino_error::missing).and_then([&] {
        ON_BoundingBox box;
        std::ranges::for_each(made.positions, [&](const ON_3dPoint& position) { box.Set(position, 1); });
        const ON_3dPoint middle = box.Center();
        const auto vertex = [&middle](const ON_3dPoint& position, const ON_3fVector& normal) { return Vertex{.position = viewport::packed(position - middle), .normal = viewport::packed(normal)}; };
        graphics::scheduling::Storing storing{.memory = memory};
        const auto vertices = stored_buffer<Vertex>(storing, made.positions.size(), [&](std::span<Vertex> out) { std::ranges::transform(made.positions, made.normals, out.begin(), vertex); });
        const auto indices = storing.copy(made.indices);
        return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] {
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
    });
}

auto Mesh::triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto extruded = borrowed(ON_Extrusion::Cast(object.Geometry()));
    const auto sides = [&](const ON_Extrusion& beam) {
        const auto mesh = alternative<Render_meshes>(source).and_then([](const Render_meshes& held) static { return borrowed(held.meshes.size() == 1UZ ? held.meshes.front().get() : nullptr); });
        return present(mesh, values::Rhino_error::unsupported).and_then([&](const ON_Mesh& drawn) { return triangles_of(beam, drawn, faces); });
    };
    const auto rows_of = [this](ON_COMPONENT_INDEX face) {
        return source.visit<std::expected<std::vector<std::uint32_t>, values::Rhino_error>>(Overloaded{
            [&](const Render_meshes& held) {
                ON_MeshNgonBuffer buffer;
                const bool by_face = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face && held.meshes.size() == 1UZ;
                const auto ngon = borrowed(by_face ? held.meshes.front()->NgonFromComponentIndex(buffer, face) : nullptr);
                const bool named = by_face ? ngon.has_value() : face.m_type == held.face && face.m_index >= 0;
                return require(named, by_face ? values::Rhino_error::missing : values::Rhino_error::mismatched).transform([&] {
                    return ngon ? borrowed(ngon->m_fi, ngon->m_Fcount) | std::ranges::to<std::vector<std::uint32_t>>() : std::vector{static_cast<std::uint32_t>(face.m_index)};
                });
            },
            [](const Custom_meshes&) static { return std::expected<std::vector<std::uint32_t>, values::Rhino_error>{std::unexpect, values::Rhino_error::unsupported}; },
            [&](const Limit_mesh&) {
                const auto found = face.m_index >= 0 ? std::ranges::equal_range(subd_faces, static_cast<unsigned int>(face.m_index), {}, &Subd_fragment::face)
                                                     : std::ranges::subrange{subd_faces.end(), subd_faces.end()};
                return all(require(face.m_type == ON_COMPONENT_INDEX::TYPE::subd_face, values::Rhino_error::mismatched), require(!found.empty(), values::Rhino_error::missing)).transform([&found] {
                    return found | std::views::transform(&Subd_fragment::row) | std::ranges::to<std::vector>();
                });
            }
        });
    };
    const auto range_of = [this](std::uint32_t row) {
        return require(row + 1UZ < starts.size(), values::Rhino_error::out_of_range).transform([&] { return rhino_range{.first = starts[row], .count = starts[row + 1UZ] - starts[row]}; });
    };
    const auto chosen = [&] {
        return traverse(faces, rows_of).and_then([&](const std::vector<std::vector<std::uint32_t>>& rows) { return traverse(rows | std::views::join, range_of); }).transform(merged);
    };
    return faces.empty() ? std::expected<std::vector<rhino_range>, values::Rhino_error>{std::vector{rhino_range{.first = 0U, .count = starts.back()}}} : extruded ? sides(*extruded) : chosen();
}

auto Mesh::coordinates(const graphics::scheduling::Memory& memory, const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error> {
    const auto vertex_count = vertices.length / sizeof(Vertex);
    return graphics::scheduling::buffer(memory, std::saturating_mul(vertex_count, sizeof(packed_float3)), MTLResourceStorageModeShared)
        .transform_error(viewport::refusal_of)
        .and_then([&](id<MTLBuffer> made) {
            auto into = borrowed(static_cast<packed_float3*>(made.contents), vertex_count);
            ON_SimpleArray<ON_3fPoint> at;
            const auto of_mesh = [&](const ON_Mesh& mesh, const ON_Xform& to_object) {
                at.SetCount(0);
                const bool ok = mapping.GetTextureCoordinates(mesh, at, to_object.IsIdentity() ? nullptr : &to_object) && at.Count() == mesh.VertexCount();
                return require(ok, values::Rhino_error::declined).transform([&] {
                    std::ranges::transform(at, into.begin(), viewport::packed);
                    into = into.subspan(static_cast<std::size_t>(at.Count()));
                });
            };
            const auto of_fragment = [&](const ON_SubDMeshFragment& fragment) {
                return each(std::views::indices(fragment.PointCount()), [&](unsigned int index) {
                    ON_3dPoint point;
                    return require(mapping.Evaluate(fragment.VertexPoint(index), fragment.VertexNormal(index), &point) != 0, values::Rhino_error::declined).transform([&] {
                        into[index] = viewport::packed(point);
                    });
                }).transform([&] { into = into.subspan(static_cast<std::size_t>(fragment.PointCount())); });
            };
            return source
                .visit<std::expected<void, values::Rhino_error>>(Overloaded{
                    [&](const Render_meshes& held) {
                        return each(held.meshes | std::views::filter([](const std::shared_ptr<const ON_Mesh>& mesh) static { return mesh != nullptr; }),
                            [&](const std::shared_ptr<const ON_Mesh>& mesh) { return of_mesh(*mesh, ON_Xform::IdentityTransformation); });
                    },
                    [&](const Custom_meshes& held) { return each(held.parts, [&](const Custom_meshes::Part& part) { return of_mesh(*part.mesh, part.to_object); }); },
                    [&](const Limit_mesh& held) { return each(fragments_of(held.mesh), of_fragment); }
                })
                .transform([made] { return made; });
        });
}

// --- [RECORDS]

auto axes_of(const ON_Xform& xform, double scale = 1.0) -> packed_float3x3 {
    const auto axis = [&](const ON_3dVector& along) { return viewport::packed(scale * (xform * along)); };
    return {.c0 = axis(ON_3dVector::XAxis), .c1 = axis(ON_3dVector::YAxis), .c2 = axis(ON_3dVector::ZAxis)};
}

auto rest_of(const ON_3dPoint& point) -> packed_float3 {
    const auto near = viewport::packed(point);
    return viewport::packed(point - ON_3dPoint{static_cast<double>(near.x), static_cast<double>(near.y), static_cast<double>(near.z)});
}

auto view_of(const CRhinoDisplayPipeline& pipeline) -> ON_Xform {
    return filled(ON_Xform{ON_Xform::IdentityTransformation}, values::Rhino_error::invalid, [&pipeline](ON_Xform& to_clip) {
        return pipeline.VP().GetXform(ON::world_cs, ON::clip_cs, to_clip);
    }).value_or(ON_Xform::IdentityTransformation);
}

auto placed_in(const Layout& layout, const Layout::Placed& instance, const ON_Xform& to_document) -> Standing {
    const ON_3dPoint middle = to_document * ON_3dPoint::Origin;
    const ON_3dPoint origin = layout.meters * middle;
    const auto corner = [&](unsigned int side) {
        return (to_document * ON_3dVector{(side & 1U) != 0U ? instance.reach.x : -instance.reach.x, (side & 2U) != 0U ? instance.reach.y : -instance.reach.y, instance.reach.z}).Length();
    };
    return {
        .ball = {.middle = middle, .radius = std::ranges::max(std::views::indices(4U) | std::views::transform(corner))},
        .row = {.axes = axes_of(to_document, layout.meters), .origin = viewport::packed(origin), .rest = rest_of(origin), .part = instance.part}
    };
}

// --- [VISIBILITY]

auto shown_instances(const CRhinoDisplayPipeline& pipeline, const Scene& scene, const ON_UUID& viewport, std::span<const ON_UUID> planes) -> std::vector<Visible> {
    struct Cutter {
        std::optional<const CRhinoClippingPlaneObject&> object;
        bool spares;
    };

    const auto document = CRhinoDoc::RuntimeSerialNumber(pipeline.GeometrySource());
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
    const auto surface_mask = [&](const std::vector<std::reference_wrapper<const CRhinoObject>>& path) -> std::optional<std::uint32_t> {
        const auto member_seen = [&](const CRhinoObject& object) {
            return object.IsVisible() && borrowed(object.ObjectLayerPtr()).transform([&](const CRhinoLayer& layer) { return layer.PerViewportIsVisible(viewport); }).value_or(true);
        };
        const auto visible = [&] {
            const CRhinoObject& top = path.front();
            return top.PerViewportIsVisible(viewport) && active.transform([&](const CRhinoViewport& view) { return top.IsActiveInViewport(view); }).value_or(true)
                   && std::ranges::all_of(path | std::views::drop(1), member_seen);
        };
        const auto cuts = [&](const Cutter& cutter) {
            const auto takes_part = [&](const CRhinoObject& object) { return !cutter.object || cutter.object->ObjectParticipatesWithClippingPlane(&object); };
            return takes_part(path.front()) && (!cutter.spares || std::ranges::all_of(path | std::views::drop(1), takes_part));
        };
        const auto mask = [&] {
            return std::ranges::fold_left(std::views::enumerate(cutters), 0U, [&](std::uint32_t held, const auto& entry) {
                const auto& [index, cutter] = entry;
                return held | (cuts(cutter) ? 1U << static_cast<unsigned int>(index) : 0U);
            });
        };
        return !path.empty() && visible() ? std::optional{mask()} : std::nullopt;
    };
    const auto masks = layout.paths | std::views::transform(surface_mask) | std::ranges::to<std::vector>();
    const auto row_of = [&](std::uint32_t instance) {
        return masks[layout.instances[instance].surface].transform([instance](std::uint32_t mask) { return Visible{.instance = instance, .planes = mask, .shown = 0U}; });
    };
    const auto order = [&](const Visible& row) {
        const Part& part = scene.part_of(row.instance).row;
        return std::tuple{part.translucent, part.slot, row.planes != 0U, part.whole, layout.instances[row.instance].part};
    };
    auto rows = std::views::indices(static_cast<std::uint32_t>(layout.instances.size())) | std::views::transform(row_of) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::stable_sort(rows, {}, order);
    return rows;
}

}

// --- [CACHE]

auto Mesh_cache::afterwards(std::function<void()> work) const -> void {
    dispatch_group_notify(group_, dispatch_get_main_queue(), ^{
        values::contain(work);
    });
}

// --- [SURFACES]

auto Surface::of(std::span<const rhino_shaded_surface> stated) -> std::expected<std::vector<Surface>, values::Rhino_error> {
    ankerl::unordered_dense::map<const ON_TextureMapping*, std::shared_ptr<const Mapping>> mappings;
    const auto mapping_of = [&](const ON_TextureMapping* mapping) {
        const auto made = [&] { return mappings.emplace(mapping, std::make_shared<const Mapping>(Mapping{.stated = *mapping, .content = mapping->MappingCRC()})).first->second; };
        const auto found = find(mappings, mapping);
        return found || mapping == nullptr ? found.value_or(nullptr) : made();
    };
    return traverse(stated, [&](const rhino_shaded_surface& row) {
        const auto made = [&](std::vector<ON_COMPONENT_INDEX> covered, std::span<const rhino_uuid> instances, const ON_Xform& to_meters) {
            return Surface{
                .to_material = to_meters,
                .path = std::views::concat(instances, std::views::single(row.object)) | std::views::transform([](const rhino_uuid& id) static {
                    return std::bit_cast<ON_UUID>(id);
                }) | std::ranges::to<std::vector>(),
                .faces = std::move(covered),
                .mapping = mapping_of(row.texture_mapping),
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

// --- [SCENES]

auto Layout::serves(Source wanted, const CRhinoDisplayPipeline& pipeline) const -> bool {
    wanted.formed = whole ? source.formed : wanted.formed;
    return source == wanted && (!turns || seen_through == view_of(pipeline));
}

auto Layout::of(
    const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, std::optional<std::chrono::nanoseconds> wait)
    -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error> {
    struct Met {
        std::vector<std::reference_wrapper<const CRhinoObject>> path;
        ON_Xform to_document;
        std::shared_ptr<Mesh_entry> entry{};
        std::shared_ptr<const Mapped_coordinates> coordinates{};
    };

    const auto surfaces = source.surfaces;
    Layout layout{.source = std::move(source), .seen_through = view_of(pipeline), .meters = ON::UnitScale(document.Properties().ModelUnitsAndTolerances().m_unit_system, ON::LengthUnitSystem::Meters)};
    ankerl::unordered_dense::map<const CRhinoInstanceDefinition*, ankerl::unordered_dense::map<ON_UUID, const CRhinoObject*, ON_UuidHasher>> definitions;
    std::map<std::array<std::byte, sizeof(Part)>, std::uint32_t> known;
    ankerl::unordered_dense::map<unsigned int, std::shared_ptr<Mesh_entry>> entries;
    ankerl::unordered_dense::set<const void*> held_resources;
    const auto member_in = [&](const CRhinoInstanceDefinition& definition, const ON_UUID& id) {
        const auto [entry, added] = definitions.try_emplace(&definition);
        auto& members = entry->second;
        std::ranges::for_each(std::views::indices(added ? definition.ObjectCount() : 0),
            [&](int index) { std::ranges::for_each(borrowed(definition.Object(index)), [&](const CRhinoObject& member) { members.emplace(member.ModelObjectId(), &member); }); });
        return present(find(members, id).value_or(nullptr), values::Rhino_error::missing);
    };
    const auto entered = [&](Met at, const ON_UUID& id) {
        return require(!draws_custom_meshes(at.path.back(), pipeline), values::Rhino_error::unsupported)
            .and_then([&] { return values::as<CRhinoInstanceObject>(at.path.back().get()); })
            .and_then([&](const CRhinoInstanceObject& instance) {
                return present(instance.InstanceDefinition(), values::Rhino_error::missing)
                    .and_then([&](const CRhinoInstanceDefinition& definition) { return member_in(definition, id); })
                    .transform([&](const CRhinoObject& member) {
                        at.path.emplace_back(member);
                        return Met{.path = std::move(at.path), .to_document = at.to_document * instance.InstanceXform()};
                    });
            });
    };
    const auto entry_of = [&](const CRhinoObject& object) {
        const auto serial = object.RuntimeSerialNumber();
        const auto read = [&] {
            return Mesh_source::of(object, pipeline).transform([&](Mesh_source next) {
                const auto [first, last] = meshes.entries_.equal_range(serial);
                const auto standing = std::ranges::subrange(first, last) | std::views::values | std::views::transform([](const std::weak_ptr<Mesh_entry>& held) static { return held.lock(); });
                const auto same = [&](const std::shared_ptr<Mesh_entry>& held) { return held != nullptr && held->device == memory.device && held->source == next; };
                const auto formed = [&] {
                    auto made = [memory, next](this auto&&) { return Mesh::of(memory, std::move(next)); };
                    auto entry = std::make_shared<Mesh_entry>(Mesh_entry{.source = std::move(next), .device = memory.device, .mesh = launch(meshes.group_, std::move(made))});
                    meshes.entries_.emplace(serial, entry);
                    return entry;
                };
                auto found = find(standing, same);
                return entries.emplace(serial, found ? *std::move(found) : formed()).first->second;
            });
        };
        return present(find(entries, serial), read);
    };
    const auto meet = [&](const Surface& surface) {
        return present(CRhinoObject::FromId(document.RuntimeSerialNumber(), surface.path.front()), values::Rhino_error::missing)
            .and_then([&](const CRhinoObject& top) { return fold(surface.path | std::views::drop(1), Met{.path = {top}, .to_document = ON_Xform::IdentityTransformation}, entered); })
            .and_then([&](Met at) {
                return entry_of(at.path.back()).transform([&](std::shared_ptr<Mesh_entry> entry) { return Met{.path = std::move(at.path), .to_document = at.to_document, .entry = std::move(entry)}; });
            });
    };
    const auto lay = [&](Mesh_entry& entry, const std::shared_ptr<const Mapping>& mapping) {
        const auto made = [&] {
            const auto work = [memory, mapping, mesh = entry.mesh] { return mesh.get().and_then([&](const Mesh& held) { return held.coordinates(memory, mapping->stated); }); };
            auto laid = std::make_shared<const Mapped_coordinates>(Mapped_coordinates{.buffer = launch(meshes.group_, work)});
            std::erase_if(entry.mapped, [](const auto& row) static { return row.second.expired(); });
            entry.mapped.insert_or_assign(mapping->content, laid);
            return laid;
        };
        const auto found = find(entry.mapped, mapping->content).transform([](const auto& held) static { return held.lock(); }).value_or(nullptr);
        return found != nullptr ? found : made();
    };
    const auto part_of = [&](const Surface& surface, const Mesh& mesh, const rhino_range& triangles, id<MTLBuffer> _Nullable coordinates) {
        const ON_Xform to_material = coordinates != nil ? surface.to_material : surface.to_material * ON_Xform::TranslationTransformation(mesh.middle - ON_3dPoint::Origin);
        const Part row{
            .material_axes = axes_of(to_material),
            .material_origin = viewport::packed(to_material * ON_3dPoint::Origin),
            .vertices = mesh.vertices.gpuAddress,
            .coordinates = coordinates.gpuAddress,
            .indices = mesh.indices.gpuAddress,
            .first_triangle = triangles.first,
            .triangle_count = triangles.count,
            .slot = surface.slot,
            .area = static_cast<std::uint32_t>(layout.slots.find(surface.slot) - layout.slots.begin()),
            .translucent = surface.translucent ? 1U : 0U,
            .whole = surface.whole_object() ? 1U : 0U
        };
        const auto key = std::bit_cast<std::array<std::byte, sizeof(Part)>>(row);
        const auto found = known.find(key);
        const auto made = [&] {
            std::ranges::for_each(std::array<id<MTLResource> _Nullable, 3>{mesh.vertices, mesh.indices, coordinates}, [&](id<MTLResource> _Nullable resource) {
                const bool fresh = resource != nil && held_resources.emplace((__bridge const void*)resource).second;
                layout.resources.insert(layout.resources.end(), fresh ? 1UZ : 0UZ, resource);
            });
            layout.parts.push_back({.row = row, .indices = mesh.indices});
            return known.emplace(key, static_cast<std::uint32_t>(layout.parts.size() - 1UZ)).first;
        };
        return (found != known.end() ? found : made())->second;
    };
    const auto add = [&](std::uint32_t index, const Surface& surface, const Met& met) {
        return met.entry->mesh.get().and_then([&](const Mesh& mesh) {
            const ON_Xform to_document = met.to_document * ON_Xform::TranslationTransformation(mesh.middle - ON_3dPoint::Origin);
            return build_from(
                [&](const std::vector<rhino_range>& ranges, std::optional<id<MTLBuffer>> coordinates) {
                    std::ranges::for_each(ranges, [&](const rhino_range& triangles) {
                        const auto number = static_cast<std::uint32_t>(layout.instances.size());
                        const std::array<std::uint64_t, 4> drawn{mesh.vertices.gpuAddress, surface.slot, triangles.first, triangles.count};
                        const auto identity = graphics::scheduling::Digest{}.add(std::as_bytes(std::span{surface.path})).add(std::as_bytes(std::span{drawn})).value();
                        const auto& instance = layout.instances.emplace_back(
                            Placed{.to_document = to_document, .reach = mesh.reach, .identity = identity, .part = part_of(surface, mesh, triangles, coordinates.value_or(nil)), .surface = index});
                        const auto [ball, row] = placed_in(layout, instance, to_document);
                        layout.balls.push_back(ball);
                        layout.rows.push_back(row);
                        layout.numbers.emplace(identity, number);
                        layout.placed[surface.path.front()].push_back(number);
                        std::ranges::for_each(surface.whole_object(), [&](const ON_UUID& id) { layout.objects.insert_or_assign(id, number); });
                    });
                },
                mesh.triangles(met.path.back(), surface.faces),
                decode_optional(borrowed(surface.mapping.get()), [&](const Mapping&) { return met.coordinates->buffer.get(); }));
        });
    };
    std::ranges::for_each(*surfaces, [&](const Surface& surface) { layout.slots.try_emplace(surface.slot, rhino_status_done); });
    std::vector<std::expected<Met, values::Rhino_error>> met;
    met.reserve(surfaces->size());
    std::ranges::for_each(*surfaces, [&](const Surface& surface) { met.push_back(meet(surface)); });
    layout.retained.meshes.assign_range(entries | std::views::values);
    const bool lent = std::ranges::any_of(entries | std::views::values, [](const std::shared_ptr<Mesh_entry>& entry) static { return entry->source.lent(); });
    const auto limit = lent || !wait ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, wait->count());
    std::ignore = dispatch_group_wait(meshes.group_, limit);
    const auto indices = std::views::indices(met.size());
    std::ranges::for_each(indices, [&](std::size_t index) {
        const auto& mapping = (*surfaces)[index].mapping;
        std::ignore = met[index].transform([&](Met& row) { row.coordinates = mapping != nullptr && ready(row.entry->mesh) ? lay(*row.entry, mapping) : nullptr; });
    });
    std::ignore = dispatch_group_wait(meshes.group_, limit);
    layout.paths.reserve(surfaces->size());
    std::ranges::for_each(indices, [&](std::size_t index) {
        const Surface& surface = (*surfaces)[index];
        const auto outcome = met[index].and_then([&](const Met& row) {
            const bool done = ready(row.entry->mesh) && (surface.mapping == nullptr || (row.coordinates != nullptr && ready(row.coordinates->buffer)));
            layout.retained.coordinates.insert(layout.retained.coordinates.end(), row.coordinates != nullptr ? 1UZ : 0UZ, row.coordinates);
            layout.turns = layout.turns || row.entry->source.turns();
            layout.whole = layout.whole && done;
            return done ? add(static_cast<std::uint32_t>(index), surface, row) : all<values::Rhino_error>();
        });
        layout.paths.push_back(met[index].transform([](Met& row) static { return std::move(row.path); }).value_or(decltype(Met::path){}));
        rhino_status& status = layout.slots[surface.slot];
        status = status == rhino_status_done ? values::status_of(outcome) : status;
    });
    std::erase_if(meshes.entries_, [](const auto& row) static { return row.second.expired(); });
    graphics::scheduling::Storing storing{.memory = memory};
    layout.part_rows = stored_buffer<Part>(storing, layout.parts.size(), [&](std::span<Part> out) { std::ranges::transform(layout.parts, out.begin(), &Layout::Piece::row); });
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
    auto balls = still ? std::vector<Ball>{} : held.balls;
    auto rows = still ? std::vector<Instance>{} : held.rows;
    std::ranges::for_each(motions | std::views::filter(moves), [&](const auto& motion) {
        const auto& [object, moved] = motion;
        std::ranges::for_each(held.placed.find(object)->second, [&](std::uint32_t number) {
            const Layout::Placed& instance = held.instances[number];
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

auto Shaded_view::of(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const Scene> scene, std::optional<const Shaded_view&> before)
    -> std::expected<Shaded_view, values::Rhino_error> {
    return present(pass.projection(), values::Rhino_error::unsupported).transform([&](const ON_Xform& world_to_clip) {
        const auto& metadata = pass.metadata.get();
        const auto& seen = pipeline.VP();
        const auto port_id = std::bit_cast<ON_UUID>(metadata.viewport);
        const ON_3dPoint eye = seen.CameraLocation();
        const Layout& layout = *scene->layout;
        const ON_3dPoint origin = layout.meters * eye;
        const auto clipping = viewport::Clipping::of(pipeline);
        auto cutting = clipping.planes | std::views::filter(&ON_ClippingPlaneInfo::m_bEnabled) | std::views::take(clipping.enabled ? static_cast<std::ptrdiff_t>(most_planes) : 0);
        auto ids = cutting | std::views::transform(&ON_ClippingPlaneInfo::m_plane_id) | std::ranges::to<std::vector>();
        const auto listed = [&] { return std::make_shared<const std::vector<Visible>>(shown_instances(pipeline, *scene, port_id, ids)); };
        auto placed_in_view = before && before->viewport_id == port_id && before->scene->layout == scene->layout && before->planes == ids ? before->instances : listed();
        Camera lens{
            .projection =
                {.to_clip = std::bit_cast<simd_float4x4>(
                     viewport::metal_clip(world_to_clip * ON_Xform::TranslationTransformation(eye - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(1.0 / layout.meters))),
                    .eye = viewport::packed(origin),
                    .perspective = seen.IsPerspectiveProjection() ? 1.0F : 0.0F,
                    .rest = rest_of(origin),
                    .reserved = 0U},
            .toward = viewport::packed(seen.CameraZ()),
            .reserved = 0U,
            .planes = {}
        };
        std::ranges::transform(cutting, lens.planes.begin(), [&](const ON_ClippingPlaneInfo& plane) {
            const auto& equation = plane.m_plane_equation;
            return Plane{
                .equation = {static_cast<float>(equation.x), static_cast<float>(equation.y), static_cast<float>(equation.z), static_cast<float>(layout.meters * equation.ValueAt(eye))},
                .depth = plane.DepthEnabled() ? static_cast<float>(layout.meters * plane.Depth()) : std::numeric_limits<float>::infinity()
            };
        });
        const rhino_region& port = metadata.viewport_port;
        return Shaded_view{
            .camera = lens,
            .world_to_clip = world_to_clip,
            .scene = std::move(scene),
            .instances = std::move(placed_in_view),
            .planes = std::move(ids),
            .format = pass.format,
            .viewport_id = port_id,
            .size = port.width > 0 && port.height > 0 ? ON_2iSize{port.width, port.height} : ON_2iSize{metadata.frame_width, metadata.frame_height},
            .stereo_eye = pipeline.ActiveStereoProjection()
        };
    });
}

auto Shaded_view::shows_same(const Shaded_view& other) const -> bool {
    return scene == other.scene && instances == other.instances && format == other.format && stereo_eye == other.stereo_eye && size.cx == other.size.cx && size.cy == other.size.cy
           && world_to_clip == other.world_to_clip && std::ranges::equal(std::as_bytes(std::span{&camera, 1UZ}), std::as_bytes(std::span{&other.camera, 1UZ}));
}

auto Shaded_view::in_frustum(const ON_3dPoint& eye) const -> std::vector<Visible> {
    const auto side = [cells = std::span{world_to_clip.m_xform}](std::size_t index) {
        const auto cell = [&](std::size_t column) { return std::span{cells[3U]}[column] + (index % 2U == 0U ? 1.0 : -1.0) * std::span{cells[index / 2U]}[column]; };
        return ON_PlaneEquation{cell(0U), cell(1U), cell(2U), cell(3U)}.UnitizedPlaneEquation();
    };
    std::array<ON_PlaneEquation, 6> sides{};
    std::ranges::transform(std::views::indices(sides.size()), sides.begin(), side);
    const auto& balls = scene->balls.empty() ? scene->layout->balls : scene->balls;
    const auto visible = [&](const Visible& row) {
        const Ball& ball = balls[row.instance];
        return std::ranges::none_of(sides, [&](const ON_PlaneEquation& plane) { return plane.ValueAt(ball.middle) < -ball.radius; });
    };
    auto ordered = *instances | std::views::filter(visible) | std::ranges::to<std::vector>();
    const auto opaque = [&](const Visible& row) { return scene->part_of(row.instance).row.translucent == 0U; };
    const auto distance = [&](const Visible& row) { return balls[row.instance].middle.DistanceTo(eye); };
    std::ranges::stable_sort(std::ranges::partition_point(ordered, opaque), ordered.end(), std::ranges::greater{}, distance);
    return ordered;
}

auto runs_of(const Layout& layout, std::span<const Visible> rows) -> std::vector<Run> {
    const auto alike = [&](const Visible& left, const Visible& right) {
        return layout.instances[left.instance].part == layout.instances[right.instance].part && (left.planes != 0U) == (right.planes != 0U) && (left.shown != 0U) == (right.shown != 0U);
    };
    return rows | std::views::chunk_by(alike) | std::views::transform([&](const auto& run) {
        const Visible& head = run.front();
        return Run{
            .part = layout.instances[head.instance].part,
            .rows = {.first = static_cast<std::uint32_t>(std::ranges::distance(rows.begin(), run.begin())), .count = static_cast<std::uint32_t>(std::ranges::size(run))},
            .clipped = head.planes != 0U,
            .shown = head.shown != 0U
        };
    }) | std::ranges::to<std::vector>();
}

}
