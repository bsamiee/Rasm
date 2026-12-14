#include <boost/scope/scope_exit.hpp>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_depth_scene {
    struct Rows {
        float low{std::numeric_limits<float>::infinity()};
        float high{-std::numeric_limits<float>::infinity()};

        auto operator|(Rows other) const noexcept -> Rows { return {.low = std::min(low, other.low), .high = std::max(high, other.high)}; }

        // A point nearer than the frustum has no image row, so what it bounds can reach every row.
        static auto of(const ON_DepthImage& image, std::span<const double, 3> point) -> Rows {
            std::array<double, 3> placed{};
            const auto status = image.ProjectPoint(point.data(), placed.data());
            const auto row = static_cast<float>(placed[1]);
            return (status & (ON_DepthImage::znear_clip | ON_DepthImage::zbehind_clip | ON_DepthImage::degenerate)) == 0U ? Rows{.low = row, .high = row}
                                                                                                                          : Rows{.low = -Rows{}.low, .high = Rows{}.low};
        }
    };

    // Every band draws one shared projection, computed by the first band reaching it.
    class Triangles {
    public:
        auto set(const ON_Mesh& mesh) -> bool { return mesh_.Set(&mesh, false); }

        auto project(const ON_DepthImage& image) const -> const Triangles& {
            std::call_once(once_, [&] {
                const auto _ = mesh_.ProjectMesh(image);
                const std::span vertices{mesh_.m_V, mesh_.m_V_count * mesh_.m_V_stride};
                const std::span corners{mesh_.m_T, mesh_.m_T_count * mesh_.m_T_stride};
                const auto placed = std::views::indices(mesh_.m_V_count)
                                    | std::views::transform([&](std::size_t vertex) { return Rows::of(image, vertices.subspan(vertex * mesh_.m_V_stride).first<3>()); })
                                    | std::ranges::to<std::vector>();
                rows_ = std::views::indices(mesh_.m_T_count) | std::views::transform([&](std::size_t triangle) {
                    const auto corner = corners.subspan(triangle * mesh_.m_T_stride).first<3>();
                    return placed[corner[0]] | placed[corner[1]] | placed[corner[2]];
                }) | std::ranges::to<std::vector>();
                covered_ = std::ranges::fold_left(rows_, Rows{}, std::bit_or{});
            });
            return *this;
        }

        auto mesh() const noexcept -> const ON_DepthImageTriangleMesh& { return mesh_; }

        auto rows() const noexcept -> std::span<const Rows> { return rows_; }

        auto covered() const noexcept -> Rows { return covered_; }

    private:
        mutable std::once_flag once_;
        mutable ON_DepthImageTriangleMesh mesh_;
        mutable std::vector<Rows> rows_;
        mutable Rows covered_;
    };

    class Points {
    public:
        explicit Points(std::vector<ON_3dPoint> locations) noexcept
            : locations_{std::move(locations)} {}

        auto rows(const ON_DepthImage& image) const -> std::span<const Rows> {
            std::call_once(once_, [&] {
                rows_ = locations_ | std::views::transform([&image](const ON_3dPoint& point) { return Rows::of(image, std::span<const double, 3>{&point.x, 3U}); }) | std::ranges::to<std::vector>();
            });
            return rows_;
        }

        auto locations() const noexcept -> std::span<const ON_3dPoint> { return locations_; }

    private:
        std::vector<ON_3dPoint> locations_;
        mutable std::once_flag once_;
        mutable std::vector<Rows> rows_;
    };

    struct Geometry : std::variant<std::vector<std::unique_ptr<const Triangles>>, std::unique_ptr<const ON_NurbsCurve>, std::unique_ptr<const Points>> {
        using variant::variant;
    };

    struct Object {
        Geometry geometry;
        std::uint32_t id;
    };

    ON_Viewport projection;
    std::uint32_t width;
    std::uint32_t height;
    std::vector<Object> objects;
    std::vector<ON_PlaneEquation> clipping;
};

namespace rasm::rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Capture {
    bool (*accepts)(const ON_Geometry&);
    std::expected<rasm_rhino_depth_scene::Geometry, Refusal> (*read)(const ON_Geometry&);
};

struct Band {
    std::span<double> depths;
    std::span<std::uint32_t> ids;
    std::uint32_t width;
    std::uint32_t lower_row;
    std::uint32_t upper_row;

    auto crosses(rasm_rhino_depth_scene::Rows rows) const noexcept -> bool { return rows.high >= static_cast<float>(lower_row) - 1.0F && rows.low <= static_cast<float>(upper_row) + 2.0F; }

    auto shade(const ON_DepthImagePixel& pixel, ON__UINT_PTR id, double depth) const noexcept -> bool {
        const auto index = (std::size_t{upper_row - pixel.m_j} * width) + pixel.m_i;
        const bool nearer = depth < depths[index];
        depths[index] = nearer ? depth : depths[index];
        ids[index] = nearer ? static_cast<std::uint32_t>(id) : ids[index];
        return true;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto triangles_of(std::optional<const ON_Mesh&> mesh) -> std::expected<std::unique_ptr<const rasm_rhino_depth_scene::Triangles>, Refusal> {
    auto triangles = std::make_unique<rasm_rhino_depth_scene::Triangles>();
    return require(mesh && !mesh->IsEmpty() && triangles->set(*mesh), Refusal::declined).transform([&] -> std::unique_ptr<const rasm_rhino_depth_scene::Triangles> { return std::move(triangles); });
}

auto capture_meshes(const std::ranges::sized_range auto& meshes) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    return decode_each(meshes, triangles_of).transform([](auto triangles) static -> rasm_rhino_depth_scene::Geometry { return std::move(triangles); });
}

auto capture_mesh(std::optional<const ON_Mesh&> mesh) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> { return capture_meshes(std::array{mesh}); }

auto capture_mesh(const std::unique_ptr<ON_Mesh>& mesh) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> { return capture_mesh(borrowed<const ON_Mesh>(mesh.get())); }

auto capture_points(std::vector<ON_3dPoint> points) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> { return std::make_unique<const rasm_rhino_depth_scene::Points>(std::move(points)); }

auto capture(const ON_Mesh& mesh) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> { return capture_mesh(mesh); }

auto capture(const ON_Point& point) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> { return capture_points({point.point}); }

auto capture(const ON_PointCloud& cloud) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    std::vector<ON_3dPoint> points;
    points.reserve(static_cast<std::size_t>(cloud.PointCount() - cloud.HiddenPointCount()));
    points.append_range(std::views::indices(cloud.PointCount()) | std::views::filter([&cloud](int index) { return !cloud.PointIsHidden(index); }) | std::views::transform([&cloud](int index) {
        return cloud[index];
    }));
    return capture_points(std::move(points));
}

auto capture(const ON_Curve& curve) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    auto copy = std::make_unique<ON_NurbsCurve>();
    return require(curve.GetNurbForm(*copy) > 0, Refusal::declined).transform([&] -> rasm_rhino_depth_scene::Geometry { return std::move(copy); });
}

auto capture(const ON_Brep& brep) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    const auto cached = brep.m_F | std::views::transform([](const ON_BrepFace& face) static { return borrowed(face.Mesh(ON::render_mesh)); });
    const auto tessellated = [&brep] {
        ON_SimpleArray<ON_Mesh*> meshes;
        const auto cleanup =
            boost::scope::make_scope_exit([&meshes] noexcept { std::ranges::for_each(meshes, [](ON_Mesh* const mesh) static noexcept { const std::unique_ptr<ON_Mesh> owned{mesh}; }); });
        const int created = ON_Brep{brep}.CreateMesh(ON_MeshParameters::DefaultMesh, meshes);
        return require(created == brep.m_F.Count() && meshes.Count() == created, Refusal::declined).and_then([&] { return capture_meshes(meshes | std::views::transform(borrowed<const ON_Mesh>)); });
    };
    return require(brep.m_F.Count() > 0, Refusal::declined).and_then([&] { return capture_meshes(cached).or_else([&](Refusal) { return tessellated(); }); });
}

auto capture(const ON_Extrusion& extrusion) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    return capture_mesh(borrowed(extrusion.Mesh(ON::render_mesh))).or_else([&](Refusal) {
        return capture_mesh(std::unique_ptr<ON_Mesh>{ON_Extrusion{extrusion}.CreateMesh(ON_MeshParameters::DefaultMesh)});
    });
}

auto capture(const ON_SubD& subd) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    return capture_mesh(std::unique_ptr<ON_Mesh>{ON_SubD{subd}.GetSurfaceMesh(ON_SubDDisplayParameters::Default, nullptr)});
}

auto capture(const ON_Surface& surface) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    return capture_mesh(std::unique_ptr<ON_Mesh>{surface.CreateMesh(ON_MeshParameters::DefaultMesh)});
}

template <std::derived_from<ON_Geometry> Shape>
constexpr Capture capture_as{
    .accepts = [](const ON_Geometry& source) static { return Shape::Cast(&source) != nullptr; },
    .read = [](const ON_Geometry& source) static { return capture(*Shape::Cast(&source)); },
};

auto capture_geometry(const ON_Geometry& source) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    constexpr std::array captures{
        capture_as<ON_Mesh>,
        capture_as<ON_Point>,
        capture_as<ON_PointCloud>,
        capture_as<ON_Curve>,
        capture_as<ON_Brep>,
        capture_as<ON_Extrusion>,
        capture_as<ON_SubD>,
        capture_as<ON_Surface>,
    };
    const auto found = std::ranges::find_if(captures, [&source](const Capture& row) { return row.accepts(source); });
    return found == captures.end() ? std::unexpected{Refusal::unsupported} : found->read(source);
}

auto capture_object(const rasm_rhino_depth_object& entry) -> std::expected<rasm_rhino_depth_scene::Object, Refusal> {
    return require(entry.id != 0U, Refusal::invalid)
        .and_then([&] { return present(static_cast<const ON_Geometry*>(entry.geometry), Refusal::invalid); })
        .and_then(capture_geometry)
        .transform([id = entry.id](rasm_rhino_depth_scene::Geometry geometry) { return rasm_rhino_depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto equation_of(const rasm_rhino_plane& plane) -> std::expected<ON_PlaneEquation, Refusal> {
    return plane_of(plane).transform([](const ON_Plane& side) static { return side.plane_equation; });
}

auto draw(ON_DepthImage& image, const Band& band, std::uint32_t id, const rasm_rhino_depth_scene::Triangles& triangles) -> bool {
    struct Pass {
        Band band;
        std::span<const rasm_rhino_depth_scene::Rows> rows;
    } pass{.band = band, .rows = triangles.rows()};

    ON_DepthImageTriangleShader shader;
    shader.m_context = &pass;
    shader.m_test_triangle_function = [](void* context, const ON_DepthImageTriangle* triangle) static {
        const auto& held = *static_cast<const Pass*>(context);
        return held.band.crosses(held.rows[triangle->m_triangle_index]);
    };
    shader.m_shade_pixel_function = [](void* context, const ON_DepthImageTriangle*, ON__UINT_PTR drawn, double depth, const ON_DepthImagePixel* pixel) static {
        return static_cast<const Pass*>(context)->band.shade(*pixel, drawn, depth);
    };
    return !band.crosses(triangles.covered()) || image.DrawTriangleMesh(triangles.mesh(), id, &shader);
}

auto draw(const rasm_rhino_depth_scene& scene, ON_DepthImage& image, Band& band) -> bool {
    ON_DepthImagePointShader shader;
    shader.m_context = &band;
    shader.m_shade_pixel_function = [](void* context, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static { return static_cast<const Band*>(context)->shade(*pixel, id, depth); };
    return std::ranges::all_of(scene.objects, [&](const rasm_rhino_depth_scene::Object& object) {
        return object.geometry.visit(Overloaded{
            [&](const std::vector<std::unique_ptr<const rasm_rhino_depth_scene::Triangles>>& meshes) {
                return std::ranges::all_of(meshes, [&](const auto& mesh) { return draw(image, band, object.id, mesh->project(image)); });
            },
            [&](const std::unique_ptr<const ON_NurbsCurve>& curve) { return image.DrawNurbsCurve(*curve, object.id, &shader); },
            [&](const std::unique_ptr<const rasm_rhino_depth_scene::Points>& points) {
                return std::ranges::all_of(std::views::zip(points->locations(), points->rows(image)), [&](const auto& placed) {
                    const auto& [point, rows] = placed;
                    return !band.crosses(rows) || image.Draw3dPoint(point, object.id, &shader);
                });
            },
        });
    });
}

auto render_band(const rasm_rhino_depth_scene& scene, std::uint32_t top, std::uint32_t rows, std::span<double> depths, std::span<std::uint32_t> ids) -> std::expected<void, Refusal> {
    return require(rows != 0U && top < scene.height && rows <= scene.height - top && std::uint64_t{scene.width} * rows == depths.size(), Refusal::invalid).and_then([&] {
        ON_DepthImage image;
        return require(image.SetProjection(scene.projection, scene.width, scene.height, ON_max_uuid, scene.height - top - rows, rows), Refusal::invalid)
            .and_then([&] { return require(scene.clipping.empty() || image.SetCustomClippingConvexRegion(scene.clipping.data(), scene.clipping.size()), Refusal::invalid); })
            .and_then([&] {
                std::ranges::fill(depths, std::numeric_limits<double>::infinity());
                std::ranges::fill(ids, 0U);
                Band band{.depths = depths, .ids = ids, .width = scene.width, .lower_row = scene.height - top - rows, .upper_row = scene.height - 1U - top};
                return require(draw(scene, image, band), Refusal::declined);
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rasm_rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rasm_rhino_plane* _Nullable clipping,
    size_t clipping_count,
    rasm_rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return boundary(
        borrowed(scene),
        [=](const ON_Viewport& view) {
            return require(width != 0U && height != 0U && std::in_range<int>(width) && std::in_range<int>(height), Refusal::invalid).and_then([&] {
                return build_from([&](std::vector<rasm_rhino_depth_scene::Object> captured,
                                      std::vector<ON_PlaneEquation> planes) { return std::make_unique<rasm_rhino_depth_scene>(view, width, height, std::move(captured), std::move(planes)); },
                    elements_of(objects, object_count).and_then([](auto entries) static { return decode_each(entries, capture_object); }),
                    require(clipping_count <= ON_DepthImage::MaximumCustomClippingPlaneCount(), Refusal::out_of_range)
                        .and_then([&] { return elements_of(clipping, clipping_count); })
                        .and_then([](auto sides) static { return decode_each(sides, equation_of); }));
            });
        },
        borrowed(static_cast<const ON_Viewport*>(projection)));
}

extern "C" void rasm_rhino_depth_scene_destroy(rasm_rhino_depth_scene* _Nullable scene) noexcept { const std::unique_ptr<rasm_rhino_depth_scene> owned{scene}; }

extern "C" rasm_rhino_status rasm_rhino_depth_image_render(const rasm_rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count) noexcept {
    return boundary(
        [=](const rasm_rhino_depth_scene& captured) {
            return build_from(
                [&](std::span<double> depth, std::span<std::uint32_t> id) { return render_band(captured, top, rows, depth, id); }, elements_of(depths, pixel_count), elements_of(ids, pixel_count));
        },
        borrowed(scene));
}

}
