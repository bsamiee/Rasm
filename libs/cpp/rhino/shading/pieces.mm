#include "pieces.hpp"

#import <Metal/Metal.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "engine.hpp"
#include "graphics/scheduling/transients.hpp"
#include "pixels.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"

using data::outcomes::borrowed;
using data::outcomes::iterate;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint64_t looks_kept{64U};

// --- [TYPES] ---------------------------------------------------------------------------

struct Triangulation {
    std::vector<ON_3dPoint> places{};
    std::vector<ON_3fVector> normals{};
    std::vector<std::uint32_t> corners{};
    std::vector<std::uint32_t> starts{0U};
    std::vector<unsigned int> labels{};

    auto end_part(bool ends = true) -> void { starts.insert(starts.end(), ends ? 1UZ : 0UZ, static_cast<std::uint32_t>(corners.size() / 3UZ)); }

    auto add_quad(std::uint32_t base, std::span<const std::uint32_t, 4> quad) -> void {
        const auto corner = [&](std::size_t index) { return base + quad[index]; };
        corners.append_range(std::array{corner(0UZ), corner(1UZ), corner(2UZ)});
        corners.append_range(quad[2] == quad[3] ? std::vector<std::uint32_t>{} : std::vector{corner(2UZ), corner(3UZ), corner(0UZ)});
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRIANGLES]

auto fragments_of(const ON_SubDMesh& mesh) -> std::vector<std::reference_wrapper<const ON_SubDMeshFragment>> {
    std::vector<std::reference_wrapper<const ON_SubDMeshFragment>> fragments;
    fragments.reserve(mesh.FragmentCount());
    std::ranges::for_each(borrowed(mesh.FirstFragment()), [&fragments](const ON_SubDMeshFragment& first) {
        iterate(std::cref(first), [&fragments](std::reference_wrapper<const ON_SubDMeshFragment> fragment) {
            fragments.push_back(fragment);
            return borrowed(static_cast<const ON_SubDMeshFragment*>(fragment.get().m_next_fragment)).transform([](const ON_SubDMeshFragment& next) static { return std::cref(next); });
        });
    });
    return fragments;
}

auto strided(const double* values, std::size_t stride, std::size_t index) -> ON_3dPoint { return ON_3dPoint{std::next(values, static_cast<std::ptrdiff_t>(stride * index))}; }

auto add(Triangulation& into, const ON_Mesh& mesh, bool by_face) -> void {
    const auto base = static_cast<std::uint32_t>(into.places.size());
    const auto count = mesh.VertexCount();
    const bool stated = mesh.HasVertexNormals();
    const auto draws = [&](const ON_MeshFace& face) { return face.IsValid(count); };
    const auto quad_of = [](const ON_MeshFace& face) static {
        return std::array{static_cast<std::uint32_t>(face.vi[0]), static_cast<std::uint32_t>(face.vi[1]), static_cast<std::uint32_t>(face.vi[2]), static_cast<std::uint32_t>(face.vi[3])};
    };
    into.places.append_range(std::views::indices(count) | std::views::transform([&](int index) { return mesh.Vertex(index); }));
    into.normals.append_range(std::views::indices(count) | std::views::transform([&](int index) { return stated ? mesh.m_N[index] : ON_3fVector::ZeroVector; }));
    std::ranges::for_each(mesh.m_F, [&](const ON_MeshFace& face) {
        std::ranges::for_each(std::views::single(face) | std::views::filter(draws), [&](const ON_MeshFace& drawn) { into.add_quad(base, quad_of(drawn)); });
        into.end_part(by_face);
    });
}

auto add(Triangulation& into, const ON_SubDMeshFragment& fragment) -> void {
    const auto base = static_cast<std::uint32_t>(into.places.size());
    const auto count = fragment.PointCount();
    const auto quad_at = [&](unsigned int index) {
        std::array<std::uint32_t, 4> quad{};
        std::ranges::copy_n(std::next(fragment.m_grid.m_F, static_cast<std::ptrdiff_t>(std::size_t{index} * fragment.m_grid.m_F_stride)), 4, quad.begin());
        return quad;
    };
    into.places.append_range(std::views::indices(count) | std::views::transform([&](unsigned int index) { return strided(fragment.m_P, fragment.m_P_stride, index); }));
    into.normals.append_range(std::views::indices(count) | std::views::transform([&](unsigned int index) { return ON_3fVector{ON_3dVector{strided(fragment.m_N, fragment.m_N_stride, index)}}; }));
    std::ranges::for_each(std::views::indices(static_cast<unsigned int>(fragment.m_grid.m_F_count)), [&](unsigned int index) { into.add_quad(base, quad_at(index)); });
    into.end_part();
    into.labels.push_back(borrowed(fragment.m_face).transform([](const ON_SubDFace& face) static { return face.m_id; }).value_or(0U));
}

auto triangulated(const std::variant<Render_meshes, Limit_mesh>& source) -> Triangulation {
    Triangulation made;
    source.visit(Overloaded{
        [&](const Render_meshes& held) {
            const bool own = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face;
            std::ranges::for_each(held.meshes, [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                std::ranges::for_each(borrowed(mesh.get()), [&](const ON_Mesh& face) { add(made, face, own); });
                made.end_part(!own);
            });
        },
        [&](const Limit_mesh& held) { std::ranges::for_each(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { add(made, fragment); }); }
    });
    return made;
}

auto merged(std::vector<rhino_range> ranges) -> std::vector<rhino_range> {
    std::ranges::sort(ranges, {}, &rhino_range::first);
    return std::ranges::fold_left(
        ranges | std::views::filter([](const rhino_range& range) static { return range.count > 0U; }), std::vector<rhino_range>{}, [](std::vector<rhino_range> kept, const rhino_range& next) static {
            const bool joins = !kept.empty() && kept.back().first + kept.back().count >= next.first;
            const auto join = [&] {
                kept.back().count = std::max(kept.back().first + kept.back().count, next.first + next.count) - kept.back().first;
                return std::move(kept);
            };
            const auto add_next = [&] {
                kept.push_back(next);
                return std::move(kept);
            };
            return joins ? join() : add_next();
        });
}

// --- [SOURCES]

auto source_of(const CRhinoObject& object) -> std::expected<std::variant<Render_meshes, Limit_mesh>, values::Rhino_error> {
    const auto* const geometry = object.Geometry();
    const auto drawn = [](Render_meshes held) static -> std::expected<std::variant<Render_meshes, Limit_mesh>, values::Rhino_error> {
        const bool meshed = std::ranges::any_of(held.meshes, [](const auto& mesh) static { return mesh != nullptr && mesh->FaceCount() > 0; });
        return values::require(meshed, values::Rhino_error::missing).transform([&] { return std::variant<Render_meshes, Limit_mesh>{std::move(held)}; });
    };
    const auto of_brep = [&](const ON_Brep& brep) {
        return drawn(
            {.meshes = std::views::indices(brep.m_F.Count()) | std::views::transform([&](int face) {
                 return brep.m_F[face].SharedMesh(ON::render_mesh);
             }) | std::ranges::to<std::vector<std::shared_ptr<const ON_Mesh>>>(),
                .face = ON_COMPONENT_INDEX::TYPE::brep_face});
    };
    const auto of_subd = [](const ON_SubD& subd) static -> std::expected<std::variant<Render_meshes, Limit_mesh>, values::Rhino_error> {
        const Limit_mesh held{subd.SubDSurfaceMesh()};
        return values::require(held.mesh.FragmentCount() > 0U, values::Rhino_error::missing).transform([&] { return std::variant<Render_meshes, Limit_mesh>{held}; });
    };
    const auto of_meshes = [&] {
        const bool mesh = ON_Mesh::Cast(geometry) != nullptr;
        return drawn({.meshes = object.GetMeshes(ON::render_mesh), .face = mesh ? ON_COMPONENT_INDEX::TYPE::mesh_face : ON_COMPONENT_INDEX::TYPE::invalid_type});
    };
    const auto brep = borrowed(ON_Brep::Cast(geometry));
    const auto subd = borrowed(ON_SubD::Cast(geometry));
    return brep ? of_brep(*brep) : subd ? of_subd(*subd) : of_meshes();
}

}

// --- [PIECES]

auto Piece::of(id<MTLDevice> device, std::variant<Render_meshes, Limit_mesh> source) -> std::expected<std::shared_ptr<const Piece>, values::Rhino_error> {
    Triangulation made = triangulated(source);
    ON_BoundingBox box;
    std::ranges::for_each(made.places, [&](const ON_3dPoint& place) { box.Set(place, 1); });
    const ON_3dPoint origin = box.Center();
    const auto vertex = [&origin](const ON_3dPoint& place, const ON_3fVector& normal) {
        const ON_3dVector away = place - origin;
        return rhino_shading_vertex{
            .place = {.x = static_cast<float>(away.x), .y = static_cast<float>(away.y), .z = static_cast<float>(away.z)}, .normal = {.x = normal.x, .y = normal.y, .z = normal.z}
        };
    };
    graphics::scheduling::Storing storing{.device = device};
    const auto vertices = storing.copy(std::views::zip_transform(vertex, made.places, made.normals) | std::ranges::to<std::vector>());
    const auto corners = storing.copy(made.corners);
    return std::move(storing.outcome).transform_error(refusal_of).and_then([&] {
        return values::require(!made.corners.empty(), values::Rhino_error::missing).transform([&] {
            return std::make_shared<const Piece>(
                Piece{.source = std::move(source), .origin = origin, .vertices = vertices, .corners = corners, .starts = std::move(made.starts), .labels = std::move(made.labels)});
        });
    });
}

auto Piece::part(std::size_t index) const -> rhino_range { return {.first = starts[index], .count = starts[index + 1UZ] - starts[index]}; }

auto Piece::parts(ON_COMPONENT_INDEX face) const -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto at = [this](std::size_t index) { return values::require(index + 1UZ < starts.size(), values::Rhino_error::out_of_range).transform([&] { return std::vector{part(index)}; }); };
    return source.visit<std::expected<std::vector<rhino_range>, values::Rhino_error>>(Overloaded{
        [&](const Render_meshes& held) {
            const auto of_mesh = [&](const ON_Mesh& mesh) {
                ON_MeshNgonBuffer buffer;
                return values::present(mesh.NgonFromComponentIndex(buffer, face), values::Rhino_error::missing).and_then([&](const ON_MeshNgon& ngon) {
                    const auto one = [&](unsigned int index) { return at(index).transform([](const std::vector<rhino_range>& found) static { return found.front(); }); };
                    return traverse(std::views::counted(ngon.m_fi, static_cast<std::ptrdiff_t>(ngon.m_Fcount)), one);
                });
            };
            const bool own = held.face == ON_COMPONENT_INDEX::TYPE::mesh_face && held.meshes.size() == 1UZ;
            const auto of_part = [&] {
                return values::require(face.m_type == held.face && face.m_index >= 0, values::Rhino_error::mismatched).and_then([&] { return at(static_cast<std::size_t>(face.m_index)); });
            };
            return own ? of_mesh(*held.meshes.front()) : of_part();
        },
        [&](const Limit_mesh&) {
            auto found = std::views::enumerate(labels)
                         | std::views::filter([&](const auto& row) { return std::cmp_equal(std::get<1>(row), face.m_index); })
                         | std::views::transform([this](const auto& row) { return part(static_cast<std::size_t>(std::get<0>(row))); })
                         | std::ranges::to<std::vector>();
            return values::require(face.m_type == ON_COMPONENT_INDEX::TYPE::subd_face, values::Rhino_error::mismatched)
                .and_then([&] { return values::require(!found.empty(), values::Rhino_error::missing); })
                .transform([&] { return std::move(found); });
        }
    });
}

auto Piece::triangles(std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error> {
    const auto all = [this] { return std::vector{rhino_range{.first = 0U, .count = starts.back()}}; };
    return faces.empty() ? std::expected<std::vector<rhino_range>, values::Rhino_error>{all()} : traverse(faces, [this](ON_COMPONENT_INDEX face) {
        return parts(face);
    }).transform([](const std::vector<std::vector<rhino_range>>& found) static { return merged(found | std::views::join | std::ranges::to<std::vector>()); });
}

auto Piece::coordinates(const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error> {
    const auto packed = [](const auto& at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = static_cast<float>(at.z)}; };
    const auto of_mesh = [&](const ON_Mesh& mesh) {
        return values::filled(ON_SimpleArray<ON_3fPoint>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_3fPoint>& at) {
            return mapping.GetTextureCoordinates(mesh, at) && at.Count() == mesh.VertexCount();
        }).transform([&](const ON_SimpleArray<ON_3fPoint>& at) { return at | std::views::transform(packed) | std::ranges::to<std::vector>(); });
    };
    const auto of_fragment = [&](const ON_SubDMeshFragment& fragment) {
        return traverse(std::views::indices(fragment.PointCount()), [&](unsigned int index) {
            return values::filled(ON_3dPoint{}, values::Rhino_error::declined, [&](ON_3dPoint& at) {
                return mapping.Evaluate(strided(fragment.m_P, fragment.m_P_stride, index), ON_3dVector{strided(fragment.m_N, fragment.m_N_stride, index)}, &at) != 0;
            }).transform(packed);
        });
    };
    const auto laid = source.visit<std::expected<std::vector<std::vector<packed_float3>>, values::Rhino_error>>(Overloaded{
        [&](const Render_meshes& held) {
            const auto present = [](const std::shared_ptr<const ON_Mesh>& mesh) static { return mesh != nullptr; };
            return traverse(held.meshes | std::views::filter(present), [&](const std::shared_ptr<const ON_Mesh>& mesh) { return of_mesh(*mesh); });
        },
        [&](const Limit_mesh& held) { return traverse(fragments_of(held.mesh), [&](const ON_SubDMeshFragment& fragment) { return of_fragment(fragment); }); }
    });
    return laid.and_then([this](const std::vector<std::vector<packed_float3>>& rows) {
        return graphics::scheduling::buffer(vertices.device, std::as_bytes(std::span{rows | std::views::join | std::ranges::to<std::vector>()})).transform_error(refusal_of);
    });
}

// --- [RETENTION]

auto Pieces::find(id<MTLDevice> device, const CRhinoObject& object) -> std::expected<std::shared_ptr<const Piece>, values::Rhino_error> {
    return source_of(object).and_then([&](std::variant<Render_meshes, Limit_mesh> source) {
        const auto serial = object.RuntimeSerialNumber();
        const auto found = held_.find(serial);
        const auto keep = [&](std::shared_ptr<const Piece> piece) {
            held_.insert_or_assign(serial, Held{.piece = piece, .used = look_});
            return piece;
        };
        const auto same = [&]() -> std::expected<std::shared_ptr<const Piece>, values::Rhino_error> {
            found->second.used = look_;
            return found->second.piece;
        };
        const bool unchanged = found != held_.end() && found->second.piece->vertices.device == device && found->second.piece->source == source;
        return unchanged ? same() : Piece::of(device, std::move(source)).transform(keep);
    });
}

auto Pieces::coordinates(const CRhinoObject& object, const ON_TextureMapping& mapping) -> std::expected<id<MTLBuffer>, values::Rhino_error> {
    const auto found = held_.find(object.RuntimeSerialNumber());
    return values::require(found != held_.end(), values::Rhino_error::missing).and_then([&]() -> std::expected<id<MTLBuffer>, values::Rhino_error> {
        auto& held = found->second;
        const auto key = mapping.MappingCRC();
        const auto laid = std::ranges::find(held.laid, key, &Laid::mapping);
        const auto same = [&]() -> std::expected<id<MTLBuffer>, values::Rhino_error> {
            laid->used = look_;
            return laid->coordinates;
        };
        return laid != held.laid.end() ? same() : held.piece->coordinates(mapping).transform([&](id<MTLBuffer> made) {
            held.laid.push_back({.mapping = key, .coordinates = made, .used = look_});
            return made;
        });
    });
}

auto Pieces::age() -> void {
    const auto forgotten = [this](std::uint64_t used) { return look_ - used > looks_kept; };
    std::erase_if(held_, [&](const auto& entry) { return forgotten(entry.second.used); });
    std::ranges::for_each(held_ | std::views::values, [&](Held& held) { std::erase_if(held.laid, [&](const Laid& laid) { return forgotten(laid.used); }); });
    ++look_;
}

}
