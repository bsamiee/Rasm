#include "rhino/viewport/depth.h"

#include <boost/scope/scope_exit.hpp>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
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
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rhino_depth_scene {
    struct Rows {
        float low{std::numeric_limits<float>::infinity()};
        float high{-std::numeric_limits<float>::infinity()};

        auto operator|(Rows other) const noexcept -> Rows { return {.low = std::min(low, other.low), .high = std::max(high, other.high)}; }
    };

    struct Triangles {
        ON_DepthImageTriangleMesh mesh;
        std::vector<Rows> rows;
        Rows covered;
    };

    struct Point {
        ON_3dPoint location;
        Rows rows;
    };

    struct Geometry : std::variant<std::vector<std::unique_ptr<const Triangles>>, std::unique_ptr<const ON_NurbsCurve>, std::vector<Point>> {
        using variant::variant;
    };

    struct Object {
        Geometry geometry;
        std::uint32_t id;
    };

    ON_Viewport projection;
    std::uint32_t width;
    std::uint32_t height;
    std::vector<ON_PlaneEquation> clipping;
    std::vector<Object> objects;

    auto aim(ON_DepthImage& image, std::uint32_t first, std::uint32_t rows) const -> std::expected<void, rhino::values::Rhino_error> {
        return rhino::values::require(
            image.SetProjection(projection, width, height, ON_max_uuid, first, rows) && (clipping.empty() || image.SetCustomClippingConvexRegion(clipping.data(), clipping.size())),
            rhino::values::Rhino_error::invalid);
    }
};

namespace rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Band {
    std::span<double> depths;
    std::span<std::uint32_t> ids;
    std::uint32_t width;
    std::uint32_t lower;
    std::uint32_t upper;
    std::span<const rhino_depth_scene::Rows> triangles{};

    auto crosses(rhino_depth_scene::Rows rows) const noexcept -> bool { return rows.high >= static_cast<float>(lower) - 1.0F && rows.low <= static_cast<float>(upper) + 2.0F; }

    auto shade(const ON_DepthImagePixel& pixel, ON__UINT_PTR id, double depth) const noexcept -> bool {
        const auto index = (std::size_t{upper - pixel.m_j} * width) + pixel.m_i;
        const bool nearer = depth < depths[index];
        depths[index] = nearer ? depth : depths[index];
        ids[index] = nearer ? static_cast<std::uint32_t>(id) : ids[index];
        return true;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rhino_region region, std::span<float> pixels, std::optional<float&> nearest, std::optional<float&> farthest)
    -> std::expected<void, values::Rhino_error> {
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto width = static_cast<std::size_t>(region.width);
    const auto height = static_cast<std::size_t>(region.height);
    return values::require(region.width > 0 && region.height > 0 && region.x >= 0 && region.y >= 0 && frame_height <= frame.cy && std::int64_t{region.x} + region.width <= frame.cx
                               && std::int64_t{region.y} + region.height <= frame_height && width <= pixels.size() / height,
        values::Rhino_error::invalid)
        .and_then([&] {
            std::vector<float> staging(width * height);
            float low = 0.0F;
            float high = 0.0F;
            return values::require(
                pipeline.GetDepthBuffer(staging.data(), region.x, frame_height - region.y - region.height, region.width, region.height, nearest ? &low : nullptr, farthest ? &high : nullptr),
                values::Rhino_error::declined)
                .transform([&] {
                    const std::span<const float> transferred{staging};
                    std::ranges::for_each(
                        std::views::indices(height), [&](std::size_t row) { std::ranges::copy(transferred.subspan((height - 1U - row) * width, width), pixels.subspan(row * width, width).begin()); });
                    std::ranges::fill(nearest, low);
                    std::ranges::fill(farthest, high);
                });
        });
}

// --- [CAPTURE]

auto rows_of(const ON_DepthImage& image, const ON_3dPoint& point) -> rhino_depth_scene::Rows {
    constexpr auto unbounded = std::numeric_limits<float>::infinity();
    ON_3dPoint placed;
    const auto status = image.ProjectPoint(point, placed);
    const bool bounded = (status & (ON_DepthImage::znear_clip | ON_DepthImage::zbehind_clip | ON_DepthImage::degenerate)) == 0U;
    return bounded ? rhino_depth_scene::Rows{.low = static_cast<float>(placed.y), .high = static_cast<float>(placed.y)} : rhino_depth_scene::Rows{.low = -unbounded, .high = unbounded};
}

auto triangles_of(const ON_DepthImage& image, std::optional<const ON_Mesh&> source) -> std::expected<std::vector<std::unique_ptr<const rhino_depth_scene::Triangles>>, values::Rhino_error> {
    const auto projected = [&image](const ON_Mesh& part) -> std::expected<std::unique_ptr<const rhino_depth_scene::Triangles>, values::Rhino_error> {
        auto held = std::make_unique<rhino_depth_scene::Triangles>();
        auto& mesh = held->mesh;
        const auto located = [&](unsigned int vertex) {
            return values::filled(ON_3dPoint{}, values::Rhino_error::declined, [&](ON_3dPoint& location) {
                return mesh.GetVertexLocation(vertex, &location);
            }).transform([&image](const ON_3dPoint& location) { return rows_of(image, location); });
        };
        return values::require(mesh.Set(&part, false) && mesh.ProjectMesh(image) != ON_DepthImage::VISIBILITY::unset, values::Rhino_error::declined)
            .and_then([&] { return values::traverse(std::views::indices(static_cast<unsigned int>(mesh.m_V_count)), located); })
            .transform([&](const std::vector<rhino_depth_scene::Rows>& vertices) {
                const auto corners = std::views::counted(mesh.m_T, static_cast<std::ptrdiff_t>(mesh.m_T_count * mesh.m_T_stride));
                held->rows = std::views::indices(mesh.m_T_count) | std::views::transform([&](std::size_t triangle) {
                    return std::ranges::fold_left(corners.subspan(triangle * mesh.m_T_stride, 3U), rhino_depth_scene::Rows{}, [&](auto rows, unsigned int vertex) { return rows | vertices[vertex]; });
                }) | std::ranges::to<std::vector>();
                held->covered = std::ranges::fold_left(held->rows, rhino_depth_scene::Rows{}, std::bit_or{});
                return std::unique_ptr<const rhino_depth_scene::Triangles>{std::move(held)};
            });
    };
    return values::present(source, values::Rhino_error::declined)
        .and_then([](const ON_Mesh& input) static { return values::require(!input.IsEmpty(), values::Rhino_error::declined).transform([&input] { return std::cref(input); }); })
        .and_then([&](const ON_Mesh& input) {
            const int count = input.VertexCount();
            const auto vertices = std::views::indices(count) | std::views::transform([&](int vertex) { return rows_of(image, input.Vertex(vertex)); }) | std::ranges::to<std::vector>();
            auto faces = std::views::indices(input.FaceCount()) | std::views::filter([&](int face) { return input.m_F[face].IsValid(count); }) | std::views::transform([&](int face) {
                const auto rows = std::ranges::fold_left(input.m_F[face].vi, rhino_depth_scene::Rows{}, [&](auto spanned, int vertex) { return spanned | vertices[static_cast<std::size_t>(vertex)]; });
                return std::pair{rows.low, face};
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(faces);
            const auto run = std::max(1UZ, static_cast<std::size_t>(std::ceil(std::sqrt(static_cast<double>(faces.size())))));
            return values::traverse(std::views::indices((faces.size() + run - 1UZ) / run), [&](std::size_t batch) {
                const auto first = batch * run;
                const auto chunk = std::span{faces}.subspan(first, std::min(run, faces.size() - first));
                const auto used = chunk | std::views::transform([&](const auto& entry) { return std::span{input.m_F[entry.second].vi}; }) | std::views::join | std::ranges::to<std::flat_set<int>>();
                ON_Mesh part{static_cast<int>(std::ranges::size(chunk)), static_cast<int>(used.size()), false, false};
                std::ranges::for_each(used, [&](int vertex) { part.m_dV.Append(input.Vertex(vertex)); });
                part.UpdateSinglePrecisionVertices();
                std::ranges::for_each(chunk, [&](const auto& entry) {
                    std::ranges::transform(input.m_F[entry.second].vi, part.m_F.AppendNew().vi, [&used](int vertex) { return static_cast<int>(used.find(vertex) - used.begin()); });
                });
                return projected(part);
            });
        });
}

auto capture_meshes(const ON_DepthImage& image, const std::ranges::sized_range auto& meshes) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return values::traverse(meshes, std::bind_front(triangles_of, std::cref(image))).transform([](auto parts) static -> rhino_depth_scene::Geometry {
        return parts | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
    });
}

auto capture_mesh(const ON_DepthImage& image, const std::unique_ptr<ON_Mesh>& mesh) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_meshes(image, std::array{values::borrowed<const ON_Mesh>(mesh.get())});
}

auto capture(const ON_DepthImage& image, const ON_Mesh& mesh, const ON_MeshParameters&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_meshes(image, std::array{values::borrowed(&mesh)});
}

auto capture(const ON_DepthImage& image, const ON_Point& point, const ON_MeshParameters&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return std::vector{rhino_depth_scene::Point{.location = point.point, .rows = rows_of(image, point.point)}};
}

auto capture(const ON_DepthImage& image, const ON_PointCloud& cloud, const ON_MeshParameters&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    std::vector<rhino_depth_scene::Point> points;
    points.reserve(static_cast<std::size_t>(cloud.PointCount() - cloud.HiddenPointCount()));
    points.append_range(std::views::indices(cloud.PointCount()) | std::views::filter([&cloud](int index) { return !cloud.PointIsHidden(index); }) | std::views::transform([&](int index) {
        return rhino_depth_scene::Point{.location = cloud[index], .rows = rows_of(image, cloud[index])};
    }));
    return points;
}

auto capture(const ON_DepthImage&, const ON_Curve& curve, const ON_MeshParameters&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    auto copy = std::make_unique<ON_NurbsCurve>();
    return values::require(curve.GetNurbForm(*copy) > 0, values::Rhino_error::declined).transform([&] -> rhino_depth_scene::Geometry { return std::move(copy); });
}

auto capture(const ON_DepthImage& image, const ON_Brep& brep, const ON_MeshParameters& parameters) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto tessellated = [&](values::Rhino_error) {
        ON_SimpleArray<ON_Mesh*> meshes;
        const auto cleanup = boost::scope::make_scope_exit([&meshes] noexcept { std::ranges::for_each(meshes, std::default_delete<ON_Mesh>{}); });
        const int created = ON_Brep{brep}.CreateMesh(parameters, meshes);
        return values::require(created == brep.m_F.Count() && meshes.Count() == created, values::Rhino_error::declined).and_then([&] {
            return capture_meshes(image, meshes | std::views::transform(values::borrowed<const ON_Mesh>));
        });
    };
    return values::require(brep.m_F.Count() > 0, values::Rhino_error::declined).and_then([&] {
        return capture_meshes(image, brep.m_F | std::views::transform([](const ON_BrepFace& face) static { return values::borrowed(face.Mesh(ON::render_mesh)); })).or_else(tessellated);
    });
}

auto capture(const ON_DepthImage& image, const ON_Extrusion& extrusion, const ON_MeshParameters& parameters) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_meshes(image, std::array{values::borrowed(extrusion.Mesh(ON::render_mesh))}).or_else([&](values::Rhino_error) {
        return capture_mesh(image, std::unique_ptr<ON_Mesh>{ON_Extrusion{extrusion}.CreateMesh(parameters)});
    });
}

auto capture(const ON_DepthImage& image, const ON_SubD& subd, const ON_MeshParameters& parameters) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_mesh(image, std::unique_ptr<ON_Mesh>{ON_SubD{subd}.GetSurfaceMesh(parameters.SubDDisplayParameters(), nullptr)});
}

auto capture(const ON_DepthImage& image, const ON_Surface& surface, const ON_MeshParameters& parameters) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_mesh(image, std::unique_ptr<ON_Mesh>{surface.CreateMesh(parameters)});
}

template <typename... None>
    requires(sizeof...(None) == 0U)
auto capture_as(const ON_DepthImage&, const ON_Geometry&, const ON_MeshParameters&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return std::unexpected{values::Rhino_error::unsupported};
}

template <typename Shape, typename... Rest>
auto capture_as(const ON_DepthImage& image, const ON_Geometry& source, const ON_MeshParameters& parameters) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto* const shape = Shape::Cast(&source);
    return shape == nullptr ? capture_as<Rest...>(image, source, parameters) : capture(image, *shape, parameters);
}

auto capture_object(const ON_DepthImage& image, const rhino_depth_object& entry) -> std::expected<rhino_depth_scene::Object, values::Rhino_error> {
    return values::require(entry.id != 0U, values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from(
                [&](const ON_Geometry& source, const ON_MeshParameters& parameters) {
                    return capture_as<ON_Mesh, ON_Point, ON_PointCloud, ON_Curve, ON_Brep, ON_Extrusion, ON_SubD, ON_Surface>(image, source, parameters);
                },
                values::as<ON_Geometry>(entry.geometry),
                values::mesh_parameters_of(values::borrowed(entry.mesh_parameters)));
        })
        .transform([id = entry.id](rhino_depth_scene::Geometry geometry) { return rhino_depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto equation_of(const rhino_plane& plane) -> std::expected<ON_PlaneEquation, values::Rhino_error> {
    return values::plane_of(plane).transform([](const ON_Plane& side) static { return side.plane_equation; });
}

auto capture_scene(const ON_Viewport& view, std::uint32_t width, std::uint32_t height, std::span<const rhino_depth_object> entries, std::vector<ON_PlaneEquation> planes)
    -> std::expected<std::unique_ptr<rhino_depth_scene>, values::Rhino_error> {
    auto scene = std::make_unique<rhino_depth_scene>(view, width, height, std::move(planes));
    ON_DepthImage image;
    return values::require(width != 0U && height != 0U && std::in_range<int>(width) && std::in_range<int>(height), values::Rhino_error::invalid)
        .and_then([&] { return scene->aim(image, 0U, 1U); })
        .and_then([&] { return values::traverse(entries, std::bind_front(capture_object, std::cref(image))); })
        .transform([&scene](std::vector<rhino_depth_scene::Object> captured) {
            scene->objects = std::move(captured);
            return std::move(scene);
        });
}

// --- [DRAWING]

auto draw(ON_DepthImage& image, Band& band, const rhino_depth_scene::Object& object) -> bool {
    ON_DepthImagePointShader point_shader;
    point_shader.m_context = &band;
    point_shader.m_shade_pixel_function = [](void* context, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
        return static_cast<const Band*>(context)->shade(*pixel, id, depth);
    };

    return object.geometry.visit(values::Overloaded{
        [&](const std::vector<std::unique_ptr<const rhino_depth_scene::Triangles>>& meshes) {
            return std::ranges::all_of(meshes, [&](const auto& held) {
                Band mesh_band{.depths = band.depths, .ids = band.ids, .width = band.width, .lower = band.lower, .upper = band.upper, .triangles = held->rows};
                ON_DepthImageTriangleShader shader;
                shader.m_context = &mesh_band;
                shader.m_test_triangle_function = [](void* context, const ON_DepthImageTriangle* triangle) static {
                    const auto& mesh = *static_cast<const Band*>(context);
                    return mesh.crosses(mesh.triangles[triangle->m_triangle_index]);
                };
                shader.m_shade_pixel_function = [](void* context, const ON_DepthImageTriangle*, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
                    return static_cast<const Band*>(context)->shade(*pixel, id, depth);
                };
                return !band.crosses(held->covered) || image.DrawTriangleMesh(held->mesh, object.id, &shader);
            });
        },
        [&](const std::unique_ptr<const ON_NurbsCurve>& curve) { return image.DrawNurbsCurve(*curve, object.id, &point_shader); },
        [&](const std::vector<rhino_depth_scene::Point>& points) {
            return std::ranges::all_of(points, [&](const auto& point) { return !band.crosses(point.rows) || image.Draw3dPoint(point.location, object.id, &point_shader); });
        }
    });
}

auto render_band(const rhino_depth_scene& scene, std::uint32_t top, std::uint32_t rows, std::span<double> depths, std::span<std::uint32_t> ids) -> std::expected<void, values::Rhino_error> {
    ON_DepthImage image;
    return values::require(rows != 0U && top < scene.height && rows <= scene.height - top && std::uint64_t{scene.width} * rows == depths.size(), values::Rhino_error::invalid)
        .and_then([&] { return scene.aim(image, scene.height - top - rows, rows); })
        .and_then([&] {
            std::ranges::fill(depths, std::numeric_limits<double>::infinity());
            std::ranges::fill(ids, 0U);
            Band band{.depths = depths, .ids = ids, .width = scene.width, .lower = scene.height - top - rows, .upper = scene.height - 1U - top};
            return values::require(std::ranges::all_of(scene.objects, [&](const auto& object) { return draw(image, band, object); }), values::Rhino_error::declined);
        });
}

}

// --- [READS]

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool {
    const ON_Viewport& viewport = pipeline.VP();
    const ON_2iSize frame = pipeline.GetFrameSize();
    const ON_3dPoint placed = pipeline.ModelTransform() * place;
    ON_Xform screen{};
    ON_Xform world{};
    ON_4iRect port{};
    double pixels = 0.0;
    const bool projected = !pipeline.RequiresCompleteDraw() && placed.IsValid() && viewport.GetXform(ON::world_cs, ON::screen_cs, screen) && viewport.GetXform(ON::screen_cs, ON::world_cs, world)
                           && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) && viewport.GetWorldToScreenScale(placed, &pixels) && pixels > 0.0 && port.Width() != 0
                           && port.Height() != 0;
    const auto covered = [&] {
        const ON_3dPoint at = screen * placed;
        const double x = (at.x - port.left) * frame.cx / port.Width();
        const double y = (at.y - port.top) * frame.cy / port.Height();
        return x >= 0.0 && y >= 0.0 && x < frame.cx && y < frame.cy && [&] {
            float depth = 1.0F;
            return pipeline.GetDepthBuffer(&depth, static_cast<int>(x), frame.cy - 1 - static_cast<int>(y), 1, 1) && depth >= 0.0F && depth < 1.0F
                   && (world * ON_3dPoint{at.x, at.y, static_cast<double>(depth)} - placed) * viewport.CameraZ() > 1.0 / pixels;
        }();
    };
    return pipeline.IsVisible(place) && !(projected && covered());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [READS]

extern "C" rhino_status rhino_depth_seen(void* pipeline, rhino_point place, bool* seen) noexcept {
    return values::boundary(
        values::borrowed(seen),
        [=](CRhinoDisplayPipeline& target) { return values::point_of(place).transform([&target](const ON_3dPoint& at) { return viewport::seen(target, at); }); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_depth_read(void* pipeline, int32_t frame_height, rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest) noexcept {
    return values::boundary(
        [=](CRhinoDisplayPipeline& target) {
            return values::elements_of(pixels, count).and_then([&](std::span<float> buffer) {
                return read_depth(target, frame_height, region, buffer, values::borrowed(nearest), values::borrowed(farthest));
            });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

// --- [SCENES]

extern "C" rhino_status rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_plane* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return values::boundary(values::borrowed(scene), [=] {
        return values::build_from(
            [&](const ON_Viewport& view, std::span<const rhino_depth_object> entries, std::vector<ON_PlaneEquation> planes) { return capture_scene(view, width, height, entries, std::move(planes)); },
            values::as<ON_Viewport>(projection),
            values::elements_of(objects, object_count),
            values::require(clipping_count <= ON_DepthImage::MaximumCustomClippingPlaneCount(), values::Rhino_error::out_of_range)
                .and_then([&] { return values::elements_of(clipping, clipping_count); })
                .and_then([](auto sides) static { return values::traverse(sides, equation_of); }));
    });
}

extern "C" void rhino_depth_scene_destroy(rhino_depth_scene* _Nullable scene) noexcept { const std::unique_ptr<rhino_depth_scene> owned{scene}; }

extern "C" rhino_status rhino_depth_scene_render(const rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count) noexcept {
    return values::boundary(
        [=](const rhino_depth_scene& captured) {
            return values::build_from([&](std::span<double> depth, std::span<std::uint32_t> id) { return render_band(captured, top, rows, depth, id); },
                values::elements_of(depths, pixel_count),
                values::elements_of(ids, pixel_count));
        },
        values::borrowed(scene));
}

}
