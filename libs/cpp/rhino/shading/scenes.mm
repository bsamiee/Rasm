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
#include <boost/scope/scope_fail.hpp>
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
#include "rhino/registrations.hxx"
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
    std::span<Vertex> vertices;
    ON_3dPoint middle;
    std::uint32_t base{};
    std::vector<std::uint32_t> indices{};
    std::vector<std::uint32_t> starts{0U};
    std::vector<Subd_fragment> subd_faces{};

    auto end_part(bool ends = true) -> void { starts.insert(starts.end(), ends ? 1UZ : 0UZ, static_cast<std::uint32_t>(indices.size() / 3UZ)); }

    auto add_quad(const auto& quad, bool drawn = true) -> void {
        static constexpr std::array corners{0UZ, 1UZ, 2UZ, 2UZ, 3UZ, 0UZ};
        indices.append_range(corners
                             | std::views::take(!drawn               ? 0
                                                : quad[2] == quad[3] ? 3
                                                                     : 6)
                             | std::views::transform([&](std::size_t corner) { return base + static_cast<std::uint32_t>(quad[corner]); }));
    }

    auto add(const ON_Mesh& mesh, const ON_Xform& to_object, bool by_face) -> void {
        const auto count = mesh.VertexCount();
        const bool stated = mesh.HasVertexNormals();
        const bool identity = to_object.IsIdentity();
        const auto turned = !stated || identity ? ON_Xform::IdentityTransformation : filled(ON_Xform{ON_Xform::IdentityTransformation}, values::Rhino_error::invalid, [&to_object](ON_Xform& turn) {
            return to_object.GetSurfaceNormalXform(turn) != 0.0;
        }).value_or(ON_Xform::IdentityTransformation);
        std::ranges::transform(std::views::indices(count), vertices.subspan(base).begin(), [&](int index) {
            const auto position = identity ? mesh.Vertex(index) : to_object * mesh.Vertex(index);
            const auto normal = !stated ? ON_3fVector::ZeroVector : identity ? mesh.m_N[index] : ON_3fVector{turned * ON_3dVector{mesh.m_N[index]}};
            return Vertex{.position = viewport::packed(position - middle), .normal = viewport::packed(normal)};
        });
        std::ranges::for_each(mesh.m_F, [&](const ON_MeshFace& face) {
            add_quad(std::span{face.vi}, face.IsValid(count));
            end_part(by_face);
        });
        base += static_cast<std::uint32_t>(count);
    }

    auto add(const ON_SubDMeshFragment& fragment) -> void {
        std::ranges::transform(std::views::indices(fragment.PointCount()), vertices.subspan(base).begin(), [&](unsigned int index) {
            return Vertex{.position = viewport::packed(fragment.VertexPoint(index) - middle), .normal = viewport::packed(fragment.VertexNormal(index))};
        });
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(fragment.m_grid.m_F_count)),
            [&](std::size_t index) { add_quad(borrowed(std::next(fragment.m_grid.m_F, static_cast<std::ptrdiff_t>(index * fragment.m_grid.m_F_stride)), 4UZ)); });
        subd_faces.push_back({.face = borrowed(fragment.m_face).transform(&ON_SubDFace::m_id).value_or(0U), .row = static_cast<std::uint32_t>(starts.size() - 1UZ)});
        end_part();
        base += fragment.PointCount();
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
        const double along = found ? bottom.plane_equation.Direction() * path : 0.0;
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
    std::shared_ptr<const Mesh_source> source;
    ON_3dPoint middle;
    ON_3dVector reach;
    std::vector<std::uint32_t> starts;
    std::vector<Subd_fragment> subd_faces;
    id<MTLBuffer> _Nonnull vertices;
    id<MTLBuffer> _Nonnull indices;

    static auto of(const graphics::scheduling::Memory& memory, std::shared_ptr<const Mesh_source> source) -> std::expected<Mesh, values::Rhino_error>;

    auto triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;

    auto coordinates(const graphics::scheduling::Memory& memory, const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error>;
};

struct Placement {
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
    std::shared_ptr<const Mesh_source> source;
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

auto Mesh::of(const graphics::scheduling::Memory& memory, std::shared_ptr<const Mesh_source> source) -> std::expected<Mesh, values::Rhino_error> {
    ON_BoundingBox box;
    const auto count = source->visit(Overloaded{
        [&](const Render_meshes& held) {
            const auto measure = [&](std::size_t sum, const std::shared_ptr<const ON_Mesh>& mesh) {
                const auto length = mesh ? static_cast<std::size_t>(mesh->VertexCount()) : 0UZ;
                return require(length == 0UZ || mesh->GetTightBoundingBox(box, true), values::Rhino_error::declined).transform([=] { return sum + length; });
            };
            return fold(held.meshes, 0UZ, measure);
        },
        [&](const Custom_meshes& held) {
            const auto measure = [&](const Custom_meshes::Part& part) {
                return require(part.mesh->VertexCount() == 0 || part.mesh->GetTightBoundingBox(box, true, &part.to_object), values::Rhino_error::declined);
            };
            return each(held.parts, measure).transform([&] { return held.vertices; });
        },
        [&](const Limit_mesh& held) {
            box = held.mesh.BoundingBox();
            return require(box.IsValid(), values::Rhino_error::declined).transform([&] {
                return std::ranges::fold_left(fragments_of(held.mesh), 0UZ, [](std::size_t sum, const ON_SubDMeshFragment& fragment) static { return sum + fragment.PointCount(); });
            });
        }
    });
    const auto reserve = [&](std::size_t size) {
        return graphics::scheduling::buffer(memory, std::saturating_mul(size, sizeof(Vertex)), MTLResourceStorageModeShared).transform_error(viewport::refusal_of);
    };
    return count.and_then(reserve).and_then([&](id<MTLBuffer> vertices) {
        Triangulation made{.vertices = borrowed(static_cast<Vertex*>(vertices.contents), *count), .middle = box.Center()};
        source->visit(Overloaded{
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
            [&](const Limit_mesh& held) {
                made.subd_faces.reserve(held.mesh.FragmentCount());
                std::ranges::for_each(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { made.add(fragment); });
                std::ranges::sort(made.subd_faces, {}, &Subd_fragment::face);
            }
        });
        return require(!made.indices.empty(), values::Rhino_error::missing).and_then([&] {
            return graphics::scheduling::buffer(memory, std::as_bytes(std::span{made.indices})).transform_error(viewport::refusal_of).transform([&](id<MTLBuffer> indices) {
                return Mesh{
                    .source = std::move(source),
                    .middle = made.middle,
                    .reach = 0.5 * box.Diagonal(),
                    .starts = std::move(made.starts),
                    .subd_faces = std::move(made.subd_faces),
                    .vertices = vertices,
                    .indices = indices
                };
            });
        });
    });
}

auto Mesh::triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto extruded = borrowed(ON_Extrusion::Cast(object.Geometry()));
    const auto sides = [&](const ON_Extrusion& beam) {
        const auto mesh = alternative<Render_meshes>(*source).and_then([](const Render_meshes& held) static { return borrowed(held.meshes.size() == 1UZ ? held.meshes.front().get() : nullptr); });
        return present(mesh, values::Rhino_error::unsupported).and_then([&](const ON_Mesh& drawn) { return triangles_of(beam, drawn, faces); });
    };
    std::vector<std::uint32_t> rows;
    const auto rows_of = [&](ON_COMPONENT_INDEX face) {
        return source->visit<std::expected<void, values::Rhino_error>>(Overloaded{
            [&](const Render_meshes& held) {
                ON_MeshNgonBuffer buffer;
                const bool by_face = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face && held.meshes.size() == 1UZ;
                const auto ngon = borrowed(by_face ? held.meshes.front()->NgonFromComponentIndex(buffer, face) : nullptr);
                const bool named = by_face ? ngon.has_value() : face.m_type == held.face && face.m_index >= 0;
                return require(named, by_face ? values::Rhino_error::missing : values::Rhino_error::mismatched).transform([&] {
                    ngon ? rows.append_range(borrowed(ngon->m_fi, ngon->m_Fcount)) : rows.push_back(static_cast<std::uint32_t>(face.m_index));
                });
            },
            [](const Custom_meshes&) static { return std::unexpected{values::Rhino_error::unsupported}; },
            [&](const Limit_mesh&) {
                const auto found = face.m_index >= 0 ? std::ranges::equal_range(subd_faces, static_cast<unsigned int>(face.m_index), {}, &Subd_fragment::face)
                                                     : std::ranges::subrange{subd_faces.end(), subd_faces.end()};
                return all(require(face.m_type == ON_COMPONENT_INDEX::TYPE::subd_face, values::Rhino_error::mismatched), require(!found.empty(), values::Rhino_error::missing)).transform([&] {
                    rows.append_range(found | std::views::transform(&Subd_fragment::row));
                });
            }
        });
    };
    const auto range_of = [this](std::uint32_t row) {
        return require(row + 1UZ < starts.size(), values::Rhino_error::out_of_range).transform([&] { return rhino_range{.first = starts[row], .count = starts[row + 1UZ] - starts[row]}; });
    };
    const auto chosen = [&] {
        rows.reserve(faces.size());
        return each(faces, rows_of).and_then([&] { return traverse(rows, range_of); }).transform(merged);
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
                ->visit<std::expected<void, values::Rhino_error>>(Overloaded{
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

auto placed_in(const Layout& layout, const Layout::Placed& instance, const ON_Xform& to_document) -> Placement {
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

auto shown_instances(const CRhinoDisplayPipeline& pipeline, const Scene& scene, const ON_UUID& viewport, std::vector<ON_UUID> planes) -> Shaded_view::Participation {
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
    Shaded_view::Participation shown{.planes = std::move(planes)};
    const auto object_of = [document](const ON_UUID& id) { return borrowed(CRhinoObject::FromId(document, id)); };
    std::vector<std::optional<const CRhinoObject&>> members;
    const auto surface_mask = [&](const Surface& surface) -> std::optional<std::uint32_t> {
        const auto top = object_of(surface.path.front());
        const auto member_seen = [&](std::optional<const CRhinoObject&> object) {
            return object && object->IsVisible() && borrowed(object->ObjectLayerPtr()).transform([&](const CRhinoLayer& layer) { return layer.PerViewportIsVisible(viewport); }).value_or(true);
        };
        const auto cuts = [&](const Cutter& cutter) {
            const auto takes_part = [&](std::optional<const CRhinoObject&> object) { return !cutter.object || cutter.object->ObjectParticipatesWithClippingPlane(&*object); };
            return takes_part(top) && (!cutter.spares || std::ranges::all_of(members, takes_part));
        };
        const auto mask = [&](std::size_t first) {
            const auto block = std::span{cutters}.subspan(first) | std::views::take(planes_per_mask);
            return std::ranges::fold_left(std::views::enumerate(block), 0U, [&](std::uint32_t held, const auto& entry) {
                const auto& [index, cutter] = entry;
                return held | (cuts(cutter) ? 1U << static_cast<unsigned int>(index) : 0U);
            });
        };
        const auto listed = [&] {
            const auto first = shown.masks.size();
            shown.masks.append_range(std::views::indices(cutters.size()) | std::views::stride(planes_per_mask) | std::views::transform(mask));
            const auto words = shown.masks.size() - first;
            const bool cut = std::ranges::any_of(std::span{shown.masks}.subspan(first), [](std::uint32_t bits) static { return bits != 0U; });
            shown.masks.resize(cut ? shown.masks.size() : first);
            return cut ? static_cast<std::uint32_t>(shown.masks.size() / words) : 0U;
        };
        const auto visible = [&] {
            members.assign_range(surface.path | std::views::drop(1) | std::views::transform(object_of));
            return std::ranges::all_of(members, member_seen) ? std::optional{cutters.size() <= planes_per_mask ? mask(0UZ) : listed()} : std::nullopt;
        };
        const bool active_here = top && top->PerViewportIsVisible(viewport) && active.transform([&](const CRhinoViewport& view) { return top->IsActiveInViewport(view); }).value_or(true);
        return active_here ? visible() : std::nullopt;
    };
    std::vector<std::optional<std::uint32_t>> masks;
    masks.reserve(layout.source.surfaces->rows.size());
    std::ranges::for_each(layout.source.surfaces->rows, [&](const Surface& surface) { masks.push_back(surface_mask(surface)); });
    const auto row_of = [&](std::uint32_t instance) {
        return masks[layout.instances[instance].surface].transform([instance](std::uint32_t mask) { return Visible{.instance = instance, .planes = mask, .shown = 0U}; });
    };
    const auto order = [&](const Visible& row) {
        const Part& part = scene.part_of(row.instance).row;
        return std::tuple{part.translucent, part.slot, row.planes != 0U, part.whole, layout.instances[row.instance].part};
    };
    shown.instances.assign_range(std::views::indices(static_cast<std::uint32_t>(layout.instances.size())) | std::views::transform(row_of) | std::views::join);
    std::ranges::stable_sort(shown.instances, {}, order);
    return shown;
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

auto Layout::serves(const Source& wanted) const -> bool {
    return source.surfaces == wanted.surfaces && source.changes == wanted.changes && source.mode == wanted.mode && source.device == wanted.device && (whole || source.formed == wanted.formed)
           && (!turns || source.projection == wanted.projection);
}

auto Layout::of(
    const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, std::optional<std::chrono::nanoseconds> wait)
    -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error> {
    struct Met {
        std::reference_wrapper<const CRhinoObject> object;
        ON_Xform to_document;
        std::shared_ptr<Mesh_entry> entry{};
        std::shared_ptr<const Mapped_coordinates> coordinates{};
    };

    Layout layout{.source = std::move(source), .meters = ON::UnitScale(document.Properties().ModelUnitsAndTolerances().m_unit_system, ON::LengthUnitSystem::Meters)};
    const auto& [surfaces, slots] = *layout.source.surfaces;
    std::map<std::array<std::byte, sizeof(Part)>, std::uint32_t> known;
    ankerl::unordered_dense::map<unsigned int, std::shared_ptr<Mesh_entry>> entries;
    ankerl::unordered_dense::set<const void*> held_resources;
    std::optional<dispatch_group_t> loans;
    const auto join = [&loans] noexcept { std::ranges::for_each(loans, [](dispatch_group_t group) static noexcept { std::ignore = dispatch_group_wait(group, DISPATCH_TIME_FOREVER); }); };
    const auto failed = boost::scope::make_scope_fail(join);
    const auto launch = [&]<std::invocable Make, typename Result = std::invoke_result_t<Make&>>(const Mesh_source& input, Make make) {
        const auto group = !input.lent() ? meshes.group_ : loans ? *loans : loans.emplace(dispatch_group_create());
        auto work = [build = std::move(make)] { return values::pooled_catch([](rhino_status status) static -> Result { return std::unexpected{values::outcome_of(status).error()}; }, build); };
        const std::shared_ptr<std::packaged_task<Result()>> task{new std::packaged_task<Result()>{std::move(work)}, values::Release_on_main_thread<std::packaged_task<Result()>>{}};
        auto made = task->get_future();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0U), ^{
            std::invoke(*task);
        });
        return made.share();
    };
    const auto object_of = [serial = document.RuntimeSerialNumber()](const ON_UUID& id) { return present(CRhinoObject::FromId(serial, id), values::Rhino_error::missing); };
    const auto entered = [&](const Met& at, const ON_UUID& id) {
        return require(!draws_custom_meshes(at.object, pipeline), values::Rhino_error::unsupported)
            .and_then([&] { return values::as<CRhinoInstanceObject>(at.object.get()); })
            .and_then([&](const CRhinoInstanceObject& instance) {
                const auto* const definition = instance.InstanceDefinition();
                return require(definition != nullptr && definition->IsInstanceGeometryId(id), values::Rhino_error::missing)
                    .and_then([&] { return object_of(id); })
                    .transform([&](const CRhinoObject& member) { return Met{.object = member, .to_document = at.to_document * instance.InstanceXform()}; });
            });
    };
    const auto entry_of = [&](const CRhinoObject& object) {
        const auto serial = object.RuntimeSerialNumber();
        const auto read = [&] {
            return Mesh_source::of(object, pipeline).transform([&](Mesh_source next) {
                const auto [first, last] = meshes.entries_.equal_range(serial);
                const auto standing = std::ranges::subrange(first, last) | std::views::values | std::views::transform([](const std::weak_ptr<Mesh_entry>& held) static { return held.lock(); });
                const auto same = [&](const std::shared_ptr<Mesh_entry>& held) { return held != nullptr && held->device == memory.device && *held->source == next; };
                const auto formed = [&] {
                    const auto held = std::make_shared<const Mesh_source>(std::move(next));
                    auto mesh = launch(*held, [memory, held] { return Mesh::of(memory, held); });
                    auto entry = std::make_shared<Mesh_entry>(Mesh_entry{.source = held, .device = memory.device, .mesh = std::move(mesh)});
                    meshes.entries_.emplace(serial, entry);
                    return entry;
                };
                auto found = find(standing, same);
                auto entry = found ? *std::move(found) : formed();
                return entries.emplace(serial, std::move(entry)).first->second;
            });
        };
        return present(find(entries, serial), read);
    };
    const auto meet = [&](const Surface& surface) {
        return object_of(surface.path.front())
            .and_then([&](const CRhinoObject& top) { return fold(surface.path | std::views::drop(1), Met{.object = top, .to_document = ON_Xform::IdentityTransformation}, entered); })
            .and_then([&](const Met& at) {
                return entry_of(at.object).transform([&](std::shared_ptr<Mesh_entry> entry) { return Met{.object = at.object, .to_document = at.to_document, .entry = std::move(entry)}; });
            });
    };
    const auto lay = [&](Mesh_entry& entry, const std::shared_ptr<const Mapping>& mapping) {
        return values::shared_while_held(entry.mapped[mapping->content], [&] {
            const auto work = [memory, mapping, mesh = entry.mesh] { return mesh.get().and_then([&](const Mesh& held) { return held.coordinates(memory, mapping->stated); }); };
            return std::make_shared<const Mapped_coordinates>(Mapped_coordinates{.buffer = launch(*entry.source, work)});
        });
    };
    const auto part_of = [&](const Surface& surface, std::uint32_t area, const Mesh& mesh, const rhino_range& triangles, id<MTLBuffer> _Nullable coordinates) {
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
            .area = area,
            .translucent = surface.translucent ? 1U : 0U,
            .whole = surface.whole_object() ? 1U : 0U
        };
        const auto key = std::bit_cast<std::array<std::byte, sizeof(Part)>>(row);
        const auto [position, inserted] = known.try_emplace(key, static_cast<std::uint32_t>(layout.parts.size()));
        const auto made = [&] {
            std::ranges::for_each(std::array<id<MTLResource> _Nullable, 3>{mesh.vertices, mesh.indices, coordinates}, [&](id<MTLResource> _Nullable resource) {
                const bool fresh = resource != nil && held_resources.emplace((__bridge const void*)resource).second;
                layout.resources.insert(layout.resources.end(), fresh ? 1UZ : 0UZ, resource);
            });
            layout.parts.push_back({.row = row, .indices = mesh.indices});
            return position->second;
        };
        return inserted ? made() : position->second;
    };
    const auto add = [&](std::uint32_t index, std::uint32_t area, const Met& met) {
        const Surface& surface = surfaces[index];
        return met.entry->mesh.get().and_then([&](const Mesh& mesh) {
            const ON_Xform to_document = met.to_document * ON_Xform::TranslationTransformation(mesh.middle - ON_3dPoint::Origin);
            return build_from(
                [&](const std::vector<rhino_range>& ranges, std::optional<id<MTLBuffer>> coordinates) {
                    std::ranges::for_each(ranges, [&](const rhino_range& triangles) {
                        const auto number = static_cast<std::uint32_t>(layout.instances.size());
                        const std::array<std::uint64_t, 4> drawn{mesh.vertices.gpuAddress, surface.slot, triangles.first, triangles.count};
                        const auto identity = graphics::scheduling::Digest{}.add(std::as_bytes(std::span{surface.path})).add(std::as_bytes(std::span{drawn})).value();
                        layout.instances.push_back(Placed{
                            .to_document = to_document, .reach = mesh.reach, .identity = identity, .part = part_of(surface, area, mesh, triangles, coordinates.value_or(nil)), .surface = index
                        });
                        layout.numbers.emplace(identity, number);
                        layout.placed[surface.path.front()].push_back(number);
                    });
                },
                mesh.triangles(met.object, surface.faces),
                decode_optional(borrowed(surface.mapping.get()), [&](const Mapping&) { return met.coordinates->buffer.get(); }));
        });
    };
    auto met = surfaces | std::views::transform(meet) | std::ranges::to<std::vector>();
    layout.retained_meshes.assign_range(entries | std::views::values);
    const auto limit = wait ? dispatch_time(DISPATCH_TIME_NOW, wait->count()) : DISPATCH_TIME_FOREVER;
    const auto finish = [&] {
        join();
        std::ignore = dispatch_group_wait(meshes.group_, limit);
    };
    finish();
    const auto indices = std::views::indices(met.size());
    std::ranges::for_each(indices, [&](std::size_t index) {
        const auto& mapping = surfaces[index].mapping;
        std::ignore = met[index].transform([&](Met& row) { row.coordinates = mapping != nullptr && ready(row.entry->mesh) && row.entry->mesh.get() ? lay(*row.entry, mapping) : nullptr; });
    });
    finish();
    std::ranges::for_each(indices, [&](std::size_t index) {
        const Surface& surface = surfaces[index];
        const auto area = static_cast<std::uint32_t>(slots.find(surface.slot) - slots.begin());
        const auto outcome = met[index].and_then([&](const Met& row) {
            const bool done = ready(row.entry->mesh) && (!row.entry->mesh.get() || surface.mapping == nullptr || (row.coordinates != nullptr && ready(row.coordinates->buffer)));
            layout.retained_coordinates.insert(layout.retained_coordinates.end(), row.coordinates != nullptr ? 1UZ : 0UZ, row.coordinates);
            layout.turns = layout.turns || row.entry->source->turns();
            layout.whole = layout.whole && done;
            const auto made = done ? add(static_cast<std::uint32_t>(index), area, row) : all<values::Rhino_error>();
            layout.retry = layout.retry || made == std::unexpected{values::Rhino_error::out_of_memory};
            return made;
        });
        rhino_status& status = layout.statuses[area];
        status = status == rhino_status_done ? values::status_of(outcome) : status;
    });
    const auto exhausted = [&](const auto& job) { return layout.whole && layout.retry && ready(job) && job.get() == std::unexpected{values::Rhino_error::out_of_memory}; };
    std::ranges::for_each(entries | std::views::values, [&](const auto& entry) {
        std::erase_if(entry->mapped, [&](const auto& item) {
            const auto coordinates = item.second.lock();
            return !coordinates || exhausted(coordinates->buffer);
        });
    });
    std::erase_if(meshes.entries_, [&](const auto& row) {
        const auto entry = row.second.lock();
        return !entry || exhausted(entry->mesh);
    });
    graphics::scheduling::Storing storing{.memory = memory};
    layout.part_rows = stored_buffer<Part>(storing, layout.parts.size(), [&](std::span<Part> out) { std::ranges::transform(layout.parts, out.begin(), &Layout::Piece::row); });
    layout.instance_rows = stored_buffer<Instance>(storing, layout.instances.size(), [&](std::span<Instance> out) {
        layout.balls.resize(out.size());
        std::ranges::for_each(std::views::indices(out.size()), [&](std::size_t number) {
            const Placed& instance = layout.instances[number];
            const auto placement = placed_in(layout, instance, instance.to_document);
            layout.balls[number] = placement.ball;
            out[number] = placement.row;
        });
    });
    return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] {
        return std::shared_ptr<const Layout>{new Layout{std::move(layout)}, values::Release_on_main_thread<Layout>{}};
    });
}

auto Scene::of(const graphics::scheduling::Memory& memory, std::shared_ptr<const Layout> layout, ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions)
    -> std::expected<std::shared_ptr<const Scene>, values::Rhino_error> {
    const Layout& held = *layout;
    auto moved = motions | std::views::filter([&held](const auto& motion) { return held.placed.contains(motion.first); });
    const bool still = moved.empty();
    auto balls = still ? std::vector<Ball>{} : held.balls;
    const auto place = [&](std::span<Instance> rows) {
        std::ranges::copy(borrowed(static_cast<const Instance*>(held.instance_rows.contents), rows.size()), rows.begin());
        std::ranges::for_each(moved, [&](const auto& motion) {
            std::ranges::for_each(held.placed.at(motion.first), [&](std::uint32_t number) {
                const Layout::Placed& instance = held.instances[number];
                const auto placement = placed_in(held, instance, motion.second * instance.to_document);
                balls[number] = placement.ball;
                rows[number] = placement.row;
            });
        });
    };
    graphics::scheduling::Storing storing{.memory = memory};
    const auto instance_rows = still ? held.instance_rows : stored_buffer<Instance>(storing, held.instances.size(), place);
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
        const auto cutting = std::views::filter([&](const ON_ClippingPlaneInfo& plane) { return clipping.enabled && plane.m_bEnabled; });
        auto ids = clipping.planes | cutting | std::views::transform(&ON_ClippingPlaneInfo::m_plane_id) | std::ranges::to<std::vector>();
        const auto listed = [&] { return std::make_shared<const Participation>(shown_instances(pipeline, *scene, port_id, std::move(ids))); };
        auto placed_in_view = before && before->viewport_id == port_id && before->scene->layout == scene->layout && before->participation->planes == ids ? before->participation : listed();
        const Camera projection{
            .projection =
                {.to_clip = std::bit_cast<simd_float4x4>(
                     viewport::metal_clip(world_to_clip * ON_Xform::TranslationTransformation(eye - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(1.0 / layout.meters))),
                    .eye = viewport::packed(origin),
                    .perspective = seen.IsPerspectiveProjection() ? 1.0F : 0.0F,
                    .rest = rest_of(origin),
                    .reserved = 0U},
            .toward = viewport::packed(seen.CameraZ()),
            .plane_count = static_cast<std::uint32_t>(placed_in_view->planes.size())
        };
        const auto equation_of = [&](const ON_ClippingPlaneInfo& plane) {
            const auto& equation = plane.m_plane_equation;
            return Plane{
                .equation = {static_cast<float>(equation.x), static_cast<float>(equation.y), static_cast<float>(equation.z), static_cast<float>(layout.meters * equation.ValueAt(eye))},
                .depth = static_cast<float>(layout.meters * viewport::Clipping::depth_of(plane))
            };
        };
        const rhino_region& port = metadata.viewport_port;
        return Shaded_view{
            .camera = projection,
            .equations = clipping.planes | cutting | std::views::transform(equation_of) | std::ranges::to<std::vector>(),
            .world_to_clip = world_to_clip,
            .scene = std::move(scene),
            .participation = std::move(placed_in_view),
            .format = pass.format,
            .viewport_id = port_id,
            .size = port.width > 0 && port.height > 0 ? ON_2iSize{port.width, port.height} : ON_2iSize{metadata.frame_width, metadata.frame_height},
            .stereo_eye = pipeline.ActiveStereoProjection()
        };
    });
}

auto Shaded_view::shows_same(const Shaded_view& other) const -> bool {
    return scene == other.scene && participation == other.participation && format == other.format && stereo_eye == other.stereo_eye && size.cx == other.size.cx && size.cy == other.size.cy
           && world_to_clip == other.world_to_clip && std::ranges::equal(std::as_bytes(std::span{&camera, 1UZ}), std::as_bytes(std::span{&other.camera, 1UZ}))
           && std::ranges::equal(std::as_bytes(std::span{equations}), std::as_bytes(std::span{other.equations}));
}

auto Shaded_view::prepare(const graphics::scheduling::Memory& memory, const ON_3dPoint& eye) -> std::expected<void, values::Rhino_error> {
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
    rows.assign_range(participation->instances | std::views::filter(visible));
    const auto opaque = [&](const Visible& row) { return scene->part_of(row.instance).row.translucent == 0U; };
    const auto distance = [&](const Visible& row) { return balls[row.instance].middle.DistanceTo(eye); };
    std::ranges::stable_sort(std::ranges::partition_point(rows, opaque), rows.end(), std::ranges::greater{}, distance);
    const auto bytes = std::views::concat(std::as_bytes(std::span{&camera, 1UZ}), std::as_bytes(std::span{equations}), std::as_bytes(std::span{participation->masks}));
    graphics::scheduling::Storing storing{.memory = memory};
    lens = stored_buffer<std::byte>(storing, bytes.size(), [&](std::span<std::byte> out) { std::ranges::copy(bytes, out.begin()); });
    return std::move(storing.outcome).transform_error(viewport::refusal_of);
}

}
