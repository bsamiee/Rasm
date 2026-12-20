#include <boost/scope/scope_exit.hpp>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/viewport/depth.h"

// --- [MODELS] --------------------------------------------------------------------------

namespace rhino::viewport {

struct Depth_scene {
    struct Rows {
        float low{std::numeric_limits<float>::infinity()};
        float high{-std::numeric_limits<float>::infinity()};

        auto operator|(Rows other) const noexcept -> Rows { return {.low = std::min(low, other.low), .high = std::max(high, other.high)}; }
    };

    struct Triangles {
        ON_DepthImageTriangleMesh mesh;
        Rows covered;
    };

    struct Point {
        ON_3dPoint location;
        Rows rows;
    };

    struct Curve {
        std::unique_ptr<const ON_NurbsCurve> geometry;
        Rows rows;
    };

    struct Geometry : std::variant<std::vector<std::unique_ptr<const Triangles>>, Curve, std::vector<Point>> {
        using variant::variant;
    };

    struct Object {
        Geometry geometry;
        std::uint32_t id;
    };

    ON_Viewport projection;
    std::uint32_t width;
    std::uint32_t height;
    ON_UUID projection_id;
    std::vector<std::vector<ON_PlaneEquation>> clipping;
    std::vector<Object> objects;

    auto aim(ON_DepthImage& image, std::uint32_t first, std::uint32_t rows) const -> std::expected<void, values::Rhino_error> {
        return values::require(image.SetProjection(projection, width, height, projection_id, first, rows)
                                   && std::ranges::all_of(clipping, [&](const std::vector<ON_PlaneEquation>& region) { return image.AddCustomClippingConvexRegion(region.data(), region.size()); }),
            values::Rhino_error::invalid);
    }
};

}

struct rhino_depth_scene {
    std::shared_ptr<const rhino::viewport::Depth_scene> captured;
};

namespace rhino::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr Depth_scene::Rows unbounded{.low = -std::numeric_limits<float>::infinity(), .high = std::numeric_limits<float>::infinity()};

// --- [MODELS] --------------------------------------------------------------------------

struct Band {
    std::uint32_t lower;
    std::uint32_t upper;
    rhino_cancellation cancellation;
    ON_DepthImageDefaultShaderContext shader{};
    unsigned checkpoint{};
    bool cancelled{};

    auto crosses(Depth_scene::Rows rows) const noexcept -> bool { return rows.high >= static_cast<float>(lower) - 1.0F && rows.low <= static_cast<float>(upper) + 2.0F; }

    auto interrupted(bool force = false) noexcept -> bool {
        cancelled = cancelled || (cancellation.requested != nullptr && (force || checkpoint++ % 4096U == 0U) && values::contain(true, [&] { return cancellation.requested(cancellation.context); }));
        return cancelled;
    }

    auto publish(const ON_DepthImage& image, std::span<double> depths, std::span<std::uint32_t> ids) const -> void {
        const auto width = image.Width();
        std::ranges::for_each(std::views::indices(upper - lower + 1U), [&](unsigned row) {
            const auto start = std::size_t{row} * width;
            std::ranges::for_each(std::views::indices(width), [&](unsigned column) {
                ON__UINT_PTR id{};
                double depth{};
                image.GetPixel(column, upper - row, &id, &depth);
                depths[start + column] = id == 0U ? std::numeric_limits<double>::infinity() : depth;
                ids[start + column] = static_cast<std::uint32_t>(id);
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAPTURE]

auto rows_of(const ON_DepthImage& image, const ON_3dPoint& point) -> Depth_scene::Rows {
    ON_3dPoint placed;
    const auto status = image.ProjectPoint(point, placed);
    const bool bounded = (status & (ON_DepthImage::znear_clip | ON_DepthImage::zbehind_clip | ON_DepthImage::degenerate)) == 0U;
    return bounded ? Depth_scene::Rows{.low = static_cast<float>(placed.y), .high = static_cast<float>(placed.y)} : unbounded;
}

auto rows_of(const ON_DepthImage& image, const ON_BoundingBox& bounds) -> Depth_scene::Rows {
    std::array<ON_3dPoint, 8> corners{};
    return bounds.GetCorners(corners.data()) ? std::ranges::fold_left(corners, Depth_scene::Rows{}, [&](auto rows, const auto& corner) { return rows | rows_of(image, corner); }) : unbounded;
}

auto capture_meshes(const ON_DepthImage& image, const std::ranges::sized_range auto& meshes) -> std::expected<Depth_scene::Geometry, values::Rhino_error> {
    return values::traverse(meshes, [&image](std::optional<const ON_Mesh&> source) {
        return values::present(source, values::Rhino_error::declined).and_then([&image](const ON_Mesh& input) {
            auto held = std::make_unique<Depth_scene::Triangles>();
            const auto valid = [count = input.VertexCount()](const ON_MeshFace& face) { return face.IsValid(count); };
            return values::require(!input.IsEmpty() && std::ranges::all_of(input.m_F, valid) && held->mesh.Set(&input, false) && held->mesh.ProjectMesh(image) != ON_DepthImage::VISIBILITY::unset,
                values::Rhino_error::declined)
                .transform([&] {
                    held->covered = rows_of(image, input.BoundingBox());
                    return std::unique_ptr<const Depth_scene::Triangles>{std::move(held)};
                });
        });
    });
}

template <typename... Shapes>
    requires(sizeof...(Shapes) == 0U)
auto capture_as(const ON_Geometry&, const auto&) -> std::expected<Depth_scene::Geometry, values::Rhino_error> {
    return std::unexpected{values::Rhino_error::unsupported};
}

template <typename Shape, typename... Rest>
auto capture_as(const ON_Geometry& source, const auto& capture) -> std::expected<Depth_scene::Geometry, values::Rhino_error> {
    const auto* const shape = Shape::Cast(&source);
    return shape == nullptr ? capture_as<Rest...>(source, capture) : capture(*shape);
}

auto capture_geometry(const ON_DepthImage& image, const ON_Geometry& source, const ON_MeshParameters& parameters, bool use_render_mesh) -> std::expected<Depth_scene::Geometry, values::Rhino_error> {
    const auto mesh = [&image](std::optional<const ON_Mesh&> input) { return capture_meshes(image, std::views::single(input)); };
    const auto surface = [&](const ON_Surface& shape) {
        ON_Mesh generated;
        return mesh(values::borrowed<const ON_Mesh>(shape.CreateMesh(parameters, &generated)));
    };
    const auto point = [&image](const ON_3dPoint& at) { return Depth_scene::Point{.location = at, .rows = rows_of(image, at)}; };
    const auto tessellate = [use_render_mesh](auto cached, auto generate) {
        return values::require(use_render_mesh, values::Rhino_error::declined).and_then(cached).or_else([&](values::Rhino_error) { return generate(); });
    };
    const values::Overloaded capture{
        [&](const ON_Mesh& input) { return mesh(input); },
        [&](const ON_Point& input) -> std::expected<Depth_scene::Geometry, values::Rhino_error> { return std::vector{point(input.point)}; },
        [&](const ON_PointCloud& cloud) -> std::expected<Depth_scene::Geometry, values::Rhino_error> {
            auto visible = std::views::indices(cloud.PointCount()) | std::views::filter([&](int index) { return !cloud.PointIsHidden(index); });
            return visible | std::views::transform([&](int index) { return point(cloud[index]); }) | std::ranges::to<std::vector>();
        },
        [&](const ON_Curve& curve) {
            auto copy = std::make_unique<ON_NurbsCurve>();
            return values::require(curve.GetNurbForm(*copy) > 0, values::Rhino_error::declined).transform([&] -> Depth_scene::Geometry {
                const auto bounds = rows_of(image, copy->BoundingBox());
                return Depth_scene::Curve{.geometry = std::move(copy), .rows = bounds};
            });
        },
        [&](const ON_Brep& brep) {
            const auto cached = [&] { return capture_meshes(image, brep.m_F | std::views::transform([](const ON_BrepFace& face) static { return values::borrowed(face.Mesh(ON::render_mesh)); })); };
            const auto generate = [&] {
                ON_SimpleArray<ON_Mesh*> meshes;
                const auto cleanup = boost::scope::make_scope_exit([&meshes] noexcept { std::ranges::for_each(meshes, std::default_delete<ON_Mesh>{}); });
                const int created = ON_Brep{brep}.CreateMesh(parameters, meshes);
                return values::require(created == brep.m_F.Count() && meshes.Count() == created, values::Rhino_error::declined).and_then([&] {
                    return capture_meshes(image, meshes | std::views::transform(values::borrowed<const ON_Mesh>));
                });
            };
            return values::require(brep.m_F.Count() > 0, values::Rhino_error::declined).and_then([&] { return tessellate(cached, generate); });
        },
        [&](const ON_Extrusion& extrusion) { return tessellate([&] { return mesh(values::borrowed(extrusion.Mesh(ON::render_mesh))); }, [&] { return surface(ON_Extrusion{extrusion}); }); },
        [&](const ON_SubD& subd) {
            const auto display = parameters.SubDDisplayParameters();
            ON_Mesh generated;
            return mesh(values::borrowed<const ON_Mesh>(display.MeshLocation() == ON_SubDComponentLocation::ControlNet ? subd.GetControlNetMesh(&generated, ON_SubDGetControlNetMeshPriority::Geometry)
                                                                                                                       : subd.GetSurfaceMesh(display, &generated)));
        },
        surface
    };
    return capture_as<ON_Mesh, ON_Point, ON_PointCloud, ON_Curve, ON_Brep, ON_Extrusion, ON_SubD, ON_Surface>(source, capture);
}

auto capture_object(const ON_DepthImage& image, const rhino_depth_object& entry) -> std::expected<Depth_scene::Object, values::Rhino_error> {
    return values::require(entry.id != 0U, values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from([&](const ON_Geometry& source, const ON_MeshParameters& parameters) { return capture_geometry(image, source, parameters, entry.mesh_parameters == nullptr); },
                values::as<ON_Geometry>(entry.geometry),
                values::mesh_parameters_of(values::borrowed(entry.mesh_parameters)));
        })
        .transform([id = entry.id](Depth_scene::Geometry geometry) { return Depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto clipping_of(std::span<const rhino_depth_region> regions) -> std::expected<std::vector<std::vector<ON_PlaneEquation>>, values::Rhino_error> {
    const auto limit = ON_DepthImage::MaximumCustomClippingPlaneCount();
    const auto counts = regions | std::views::transform(&rhino_depth_region::plane_count);
    const bool fits =
        regions.size() <= limit && std::ranges::all_of(counts, [limit](std::size_t count) { return count > 0U && count <= limit; }) && std::ranges::fold_left(counts, 0UZ, std::plus{}) <= limit;
    return values::require(fits, values::Rhino_error::out_of_range).and_then([&] {
        return values::traverse(regions, [](const rhino_depth_region& region) static {
            return values::elements_of(region.planes, region.plane_count).and_then([](auto sides) static {
                return values::traverse(sides, [](const rhino_plane& side) static { return values::plane_of(side).transform([](const ON_Plane& plane) static { return plane.plane_equation; }); });
            });
        });
    });
}

auto capture_scene(std::uint32_t width, std::uint32_t height, const ON_Viewport& view, std::span<const rhino_depth_object> entries, std::vector<std::vector<ON_PlaneEquation>> clipping)
    -> std::expected<std::unique_ptr<rhino_depth_scene>, values::Rhino_error> {
    auto scene = std::make_shared<Depth_scene>(view, width, height, ON_CreateId(), std::move(clipping));
    ON_DepthImage image;
    return values::require(width != 0U && height != 0U && std::in_range<int>(width) && std::in_range<int>(height), values::Rhino_error::invalid)
        .and_then([&] { return scene->aim(image, 0U, 1U); })
        .and_then([&] { return values::traverse(entries, std::bind_front(capture_object, std::cref(image))); })
        .transform([&scene](std::vector<Depth_scene::Object> captured) {
            scene->objects = std::move(captured);
            return std::make_unique<rhino_depth_scene>(std::move(scene));
        });
}

// --- [DRAWING]

auto draw(ON_DepthImage& image, Band& band, std::span<const Depth_scene::Object> objects) -> bool {
    const bool interruptible = band.cancellation.requested != nullptr;
    ON_DepthImagePointShader point_shader;
    point_shader.m_context = &band;
    point_shader.m_shade_pixel_function = [](void* context, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
        auto& work = *static_cast<Band*>(context);
        return !work.interrupted() && ON_DepthImagePointShader::DefaultShadePixel(&work.shader, id, depth, pixel);
    };
    ON_DepthImageTriangleShader shader;
    shader.m_context = &band;
    shader.m_test_triangle_function = [](void* context, const ON_DepthImageTriangle*) static { return !static_cast<Band*>(context)->interrupted(); };
    shader.m_shade_pixel_function = [](void* context, const ON_DepthImageTriangle* triangle, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
        auto& work = *static_cast<Band*>(context);
        return !work.interrupted() && ON_DepthImageTriangleShader::DefaultShadePixel(&work.shader, triangle, id, depth, pixel);
    };
    return std::ranges::all_of(objects, [&](const Depth_scene::Object& object) {
        return !band.interrupted()
               && object.geometry.visit(values::Overloaded{
                   [&](const std::vector<std::unique_ptr<const Depth_scene::Triangles>>& meshes) {
                       return std::ranges::all_of(
                           meshes, [&](const auto& held) { return !band.crosses(held->covered) || image.DrawTriangleMesh(held->mesh, object.id, interruptible ? &shader : nullptr); });
                   },
                   [&](const Depth_scene::Curve& curve) { return !band.crosses(curve.rows) || image.DrawNurbsCurve(*curve.geometry, object.id, interruptible ? &point_shader : nullptr); },
                   [&](const std::vector<Depth_scene::Point>& points) {
                       return std::ranges::all_of(points, [&](const auto& point) {
                           return !band.interrupted() && (!band.crosses(point.rows) || image.Draw3dPoint(point.location, object.id, interruptible ? &point_shader : nullptr));
                       });
                   }
               });
    });
}

auto render_band(const Depth_scene& scene, std::uint32_t top, std::uint32_t rows, std::span<double> depths, std::span<std::uint32_t> ids, rhino_cancellation cancellation)
    -> std::expected<void, values::Rhino_error> {
    return values::require(
        rows != 0U && top < scene.height && rows <= scene.height - top && std::uint64_t{scene.width} * rows == depths.size() && values::disjoint(depths, ids), values::Rhino_error::invalid)
        .and_then([&] {
            ON_DepthImage image;
            Band band{.lower = scene.height - top - rows, .upper = scene.height - 1U - top, .cancellation = cancellation};
            return values::require(!band.interrupted(true), values::Rhino_error::declined).and_then([&] { return scene.aim(image, band.lower, rows); }).and_then([&] {
                image.EraseImageDepth(ON_DBL_MAX);
                image.EraseImageId(0U);
                return values::require(draw(image, band, scene.objects) && !band.interrupted(true), values::Rhino_error::declined).transform([&] { band.publish(image, depths, ids); });
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [SCENES]

extern "C" rhino_status rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_depth_region* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return values::boundary(values::borrowed(scene), [=] {
        return values::build_from(std::bind_front(capture_scene, width, height),
            values::as<ON_Viewport>(projection),
            values::elements_of(objects, object_count),
            values::elements_of(clipping, clipping_count).and_then(clipping_of));
    });
}

extern "C" void rhino_depth_scene_destroy(rhino_depth_scene* _Nullable scene) noexcept { const std::unique_ptr<rhino_depth_scene> owned{scene}; }

extern "C" rhino_status rhino_depth_scene_render(const rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count) noexcept {
    return rhino_depth_scene_render_interruptible(scene, top, rows, depths, ids, pixel_count, {});
}

extern "C" rhino_status rhino_depth_scene_render_interruptible(
    const rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count, rhino_cancellation cancellation) noexcept {
    return values::boundary(
        [=](const rhino_depth_scene& handle) {
            return values::build_from([=, captured = handle.captured](std::span<double> depth, std::span<std::uint32_t> id) { return render_band(*captured, top, rows, depth, id, cancellation); },
                values::elements_of(depths, pixel_count),
                values::elements_of(ids, pixel_count));
        },
        values::borrowed(scene));
}

}
