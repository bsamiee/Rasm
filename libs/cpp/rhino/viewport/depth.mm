#include "rhino/viewport/depth.h"

#include <boost/scope/scope_exit.hpp>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <bit>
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
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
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

    auto aim(ON_DepthImage& image, std::uint32_t first, std::uint32_t rows) const -> std::expected<void, rhino::values::Rhino_error> {
        return rhino::values::require(
            image.SetProjection(projection, width, height, projection_id, first, rows)
                && std::ranges::all_of(clipping, [&](const std::vector<ON_PlaneEquation>& region) { return image.AddCustomClippingConvexRegion(region.data(), region.size()); }),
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
    rhino_cancellation cancellation;
    unsigned checkpoint{};
    bool cancelled{};

    auto crosses(rhino_depth_scene::Rows rows) const noexcept -> bool { return rows.high >= static_cast<float>(lower) - 1.0F && rows.low <= static_cast<float>(upper) + 2.0F; }

    auto interrupted(bool force = false) noexcept -> bool {
        cancelled = cancelled || (cancellation.requested != nullptr && (force || checkpoint++ % 4096U == 0U) && values::contain(true, [&] { return cancellation.requested(cancellation.context); }));
        return cancelled;
    }

    auto shade(const ON_DepthImagePixel& pixel, ON__UINT_PTR id, double depth) noexcept -> bool {
        const auto address = pixel.m_i < width && pixel.m_j >= lower && pixel.m_j <= upper && !interrupted() ? std::optional{std::size_t{upper - pixel.m_j} * width + pixel.m_i} : std::nullopt;
        std::ranges::for_each(address, [&](std::size_t index) {
            const bool nearer = depth < depths[index];
            depths[index] = nearer ? depth : depths[index];
            ids[index] = nearer ? static_cast<std::uint32_t>(id) : ids[index];
        });
        return address.has_value();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

auto depth_area(const CRhinoDisplayPipeline& pipeline, int frame_height, rhino_region region) -> std::expected<std::size_t, values::Rhino_error> {
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto count = std::int64_t{region.width} * region.height;
    return values::require(region.width > 0 && region.height > 0 && region.x >= 0 && region.y >= 0 && frame_height <= frame.cy && std::int64_t{region.x} + region.width <= frame.cx
                               && std::int64_t{region.y} + region.height <= frame_height && std::in_range<int>(count),
        values::Rhino_error::invalid)
        .transform([count] { return static_cast<std::size_t>(count); });
}

auto with_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rhino_region area, std::size_t count, auto&& receive) -> std::expected<void, values::Rhino_error> {
    std::array<float, 1> sample{};
    std::vector<float> storage(count == sample.size() ? 0U : count);
    const auto transferred = storage.empty() ? std::span<float>{sample} : std::span<float>{storage};
    return values::require(pipeline.GetDepthBuffer(transferred.data(), area.x, frame_height - area.y - area.height, area.width, area.height), values::Rhino_error::declined).transform([&] {
        std::invoke(receive, transferred);
    });
}

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rhino_region area, std::span<float> pixels, std::optional<float&> nearest, std::optional<float&> farthest)
    -> std::expected<void, values::Rhino_error> {
    return depth_area(pipeline, frame_height, area).and_then([&](std::size_t count) {
        const auto width = static_cast<std::size_t>(area.width);
        const auto height = static_cast<std::size_t>(area.height);
        return values::require(count <= pixels.size(), values::Rhino_error::invalid).and_then([&] {
            return with_depth(pipeline, frame_height, area, count, [&](std::span<const float> transferred) {
                std::ranges::for_each(
                    std::views::indices(height), [&](std::size_t row) { std::ranges::copy(transferred.subspan((height - 1U - row) * width, width), pixels.subspan(row * width, width).begin()); });
                auto hits = transferred | std::views::filter([](float depth) static { return depth >= 0.0F && depth < 1.0F; });
                const auto [low, high] = (nearest || farthest) && !hits.empty() ? std::ranges::minmax(hits) : std::ranges::min_max_result<float>{.min = 1.0F, .max = 0.0F};
                std::ranges::fill(nearest, low);
                std::ranges::fill(farthest, high);
            });
        });
    });
}

auto inverse_of(ON_Viewport camera, ON_2iSize frame) -> std::expected<ON_Xform, values::Rhino_error> {
    return values::filled(
        ON_Xform{}, values::Rhino_error::declined, [&](ON_Xform& inverse) { return camera.SetScreenPort(0, frame.cx, frame.cy, 0, 0, 1) && camera.GetXform(ON::screen_cs, ON::world_cs, inverse); });
}

auto read_depth_frame(CRhinoDisplayPipeline& pipeline, std::optional<const rhino_region&> region, bool color, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto area = region ? *region : rhino_region{.x = 0, .y = 0, .width = frame.cx, .height = frame.cy};
    return values::build_from(
        [&](std::size_t count, const ON_Xform& inverse) {
            const auto transfer = [&](const rhino_pixels* _Nullable picture) {
                return with_depth(pipeline, frame.cy, area, count, [&](std::span<const float> pixels) {
                    values::deliver(receiver,
                        std::array{rhino_depth_frame{
                            .pixel_to_world = std::bit_cast<rhino_xform>(inverse), .area = area, .frame_width = frame.cx, .frame_height = frame.cy, .bottom_up = pixels.data(), .color = picture
                        }});
                });
            };
            return color ? [&] {
                CRhinoDib picture;
                return values::require(pipeline.CopyBackBufferTo(picture), values::Rhino_error::declined).and_then([&] {
                    return values::read_dib_pixels(
                        picture,
                        [&](const rhino_pixels& pixels) {
                            return values::require(pixels.region.width == frame.cx && pixels.region.height == frame.cy, values::Rhino_error::mismatched).and_then([&] { return transfer(&pixels); });
                        },
                        rhino_pixel_format_bgra8);
                });
            }()
                         : transfer(nullptr);
        },
        depth_area(pipeline, frame.cy, area),
        inverse_of(pipeline.VP(), frame));
}

auto frame_pipeline(CRhinoViewport& shown) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(shown.DisplayPipeline(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& pipeline) {
        return values::require(pipeline.GetRhinoVP() == &shown, values::Rhino_error::mismatched)
            .and_then([&] { return values::require(!pipeline.RequiresCompleteDraw(), values::Rhino_error::declined); })
            .transform([&] { return std::ref(pipeline); });
    });
}

auto pixel_at(ON_2iSize frame, double x, double y) -> std::optional<ON_2iPoint> {
    return x >= 0.0 && x < frame.cx && y >= 0.0 && y < frame.cy ? std::optional{ON_2iPoint{static_cast<int>(x), static_cast<int>(y)}} : std::nullopt;
}

auto depth_at(CRhinoDisplayPipeline& pipeline, ON_2iSize frame, ON_2iPoint pixel) -> std::expected<float, values::Rhino_error> {
    return values::filled(1.0F, values::Rhino_error::declined, [&](float& sample) { return pipeline.GetDepthBuffer(&sample, pixel.x, frame.cy - 1 - pixel.y, 1, 1); });
}

auto client_depth(CRhinoViewport& shown, rhino_screen_point client) -> std::expected<float, values::Rhino_error> {
    const auto logical = shown.VP().ScreenPortSize();
    ON_2iPoint at{client.x, client.y};
    return values::require(logical.cx > 0 && logical.cy > 0 && shown.ClientToScreenPort(at), values::Rhino_error::out_of_range)
        .and_then([&] { return frame_pipeline(shown); })
        .and_then([&](CRhinoDisplayPipeline& pipeline) {
            const auto frame = pipeline.GetFrameSize();
            const auto pixel = pixel_at(frame, (at.x + 0.5) * frame.cx / logical.cx, (at.y + 0.5) * frame.cy / logical.cy);
            return values::present(pixel, values::Rhino_error::out_of_range).and_then([&](ON_2iPoint found) { return depth_at(pipeline, frame, found); });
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

auto rows_of(const ON_DepthImage& image, const ON_BoundingBox& bounds) -> rhino_depth_scene::Rows {
    std::array<ON_3dPoint, 8> corners{};
    constexpr auto unbounded = std::numeric_limits<float>::infinity();
    return bounds.GetCorners(corners.data()) ? std::ranges::fold_left(corners, rhino_depth_scene::Rows{}, [&](auto rows, const auto& corner) { return rows | rows_of(image, corner); })
                                             : rhino_depth_scene::Rows{.low = -unbounded, .high = unbounded};
}

auto capture_meshes(const ON_DepthImage& image, const std::ranges::sized_range auto& meshes) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return values::traverse(meshes, [&image](std::optional<const ON_Mesh&> source) {
        return values::present(source, values::Rhino_error::declined).and_then([&image](const ON_Mesh& input) {
            auto held = std::make_unique<rhino_depth_scene::Triangles>();
            const auto valid = [count = input.VertexCount()](const ON_MeshFace& face) { return face.IsValid(count); };
            return values::require(!input.IsEmpty() && std::ranges::all_of(input.m_F, valid) && held->mesh.Set(&input, false) && held->mesh.ProjectMesh(image) != ON_DepthImage::VISIBILITY::unset,
                values::Rhino_error::declined)
                .transform([&] {
                    held->covered = rows_of(image, input.BoundingBox());
                    return std::unique_ptr<const rhino_depth_scene::Triangles>{std::move(held)};
                });
        });
    });
}

auto capture_mesh(const ON_DepthImage& image, const std::unique_ptr<ON_Mesh>& mesh) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_meshes(image, std::array{values::borrowed<const ON_Mesh>(mesh.get())});
}

auto capture(const ON_DepthImage& image, const ON_Mesh& mesh, const ON_MeshParameters&, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_meshes(image, std::array{values::borrowed(&mesh)});
}

auto capture(const ON_DepthImage& image, const ON_Point& point, const ON_MeshParameters&, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return std::vector{rhino_depth_scene::Point{.location = point.point, .rows = rows_of(image, point.point)}};
}

auto capture(const ON_DepthImage& image, const ON_PointCloud& cloud, const ON_MeshParameters&, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    std::vector<rhino_depth_scene::Point> points;
    points.reserve(static_cast<std::size_t>(cloud.PointCount() - cloud.HiddenPointCount()));
    points.append_range(std::views::indices(cloud.PointCount()) | std::views::filter([&cloud](int index) { return !cloud.PointIsHidden(index); }) | std::views::transform([&](int index) {
        return rhino_depth_scene::Point{.location = cloud[index], .rows = rows_of(image, cloud[index])};
    }));
    return points;
}

auto capture(const ON_DepthImage& image, const ON_Curve& curve, const ON_MeshParameters&, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    auto copy = std::make_unique<ON_NurbsCurve>();
    return values::require(curve.GetNurbForm(*copy) > 0, values::Rhino_error::declined).transform([&] -> rhino_depth_scene::Geometry {
        const auto bounds = rows_of(image, copy->BoundingBox());
        return rhino_depth_scene::Curve{.geometry = std::move(copy), .rows = bounds};
    });
}

auto capture(const ON_DepthImage& image, const ON_Brep& brep, const ON_MeshParameters& parameters, bool use_render_mesh) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto tessellated = [&] {
        ON_SimpleArray<ON_Mesh*> meshes;
        const auto cleanup = boost::scope::make_scope_exit([&meshes] noexcept { std::ranges::for_each(meshes, std::default_delete<ON_Mesh>{}); });
        const int created = ON_Brep{brep}.CreateMesh(parameters, meshes);
        return values::require(created == brep.m_F.Count() && meshes.Count() == created, values::Rhino_error::declined).and_then([&] {
            return capture_meshes(image, meshes | std::views::transform(values::borrowed<const ON_Mesh>));
        });
    };
    return values::require(brep.m_F.Count() > 0, values::Rhino_error::declined).and_then([&] {
        return use_render_mesh ? capture_meshes(image, brep.m_F | std::views::transform([](const ON_BrepFace& face) static {
            return values::borrowed(face.Mesh(ON::render_mesh));
        })).or_else([&](values::Rhino_error) { return tessellated(); })
                               : tessellated();
    });
}

auto capture(const ON_DepthImage& image, const ON_Extrusion& extrusion, const ON_MeshParameters& parameters, bool use_render_mesh) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto tessellated = [&] { return capture_mesh(image, std::unique_ptr<ON_Mesh>{ON_Extrusion{extrusion}.CreateMesh(parameters)}); };
    const auto* const mesh = use_render_mesh ? extrusion.Mesh(ON::render_mesh) : nullptr;
    return mesh == nullptr ? tessellated() : capture_meshes(image, std::array{values::borrowed(mesh)}).or_else([&](values::Rhino_error) { return tessellated(); });
}

auto capture(const ON_DepthImage& image, const ON_SubD& subd, const ON_MeshParameters& parameters, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_mesh(image, std::unique_ptr<ON_Mesh>{ON_SubD{subd}.GetSurfaceMesh(parameters.SubDDisplayParameters(), nullptr)});
}

auto capture(const ON_DepthImage& image, const ON_Surface& surface, const ON_MeshParameters& parameters, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return capture_mesh(image, std::unique_ptr<ON_Mesh>{surface.CreateMesh(parameters)});
}

template <typename... None>
    requires(sizeof...(None) == 0U)
auto capture_as(const ON_DepthImage&, const ON_Geometry&, const ON_MeshParameters&, bool) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return std::unexpected{values::Rhino_error::unsupported};
}

template <typename Shape, typename... Rest>
auto capture_as(const ON_DepthImage& image, const ON_Geometry& source, const ON_MeshParameters& parameters, bool use_render_mesh) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto* const shape = Shape::Cast(&source);
    return shape == nullptr ? capture_as<Rest...>(image, source, parameters, use_render_mesh) : capture(image, *shape, parameters, use_render_mesh);
}

auto capture_object(const ON_DepthImage& image, const rhino_depth_object& entry) -> std::expected<rhino_depth_scene::Object, values::Rhino_error> {
    return values::require(entry.id != 0U, values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from(
                [&](const ON_Geometry& source, const ON_MeshParameters& parameters) {
                    return capture_as<ON_Mesh, ON_Point, ON_PointCloud, ON_Curve, ON_Brep, ON_Extrusion, ON_SubD, ON_Surface>(image, source, parameters, entry.mesh_parameters == nullptr);
                },
                values::as<ON_Geometry>(entry.geometry),
                values::mesh_parameters_of(values::borrowed(entry.mesh_parameters)));
        })
        .transform([id = entry.id](rhino_depth_scene::Geometry geometry) { return rhino_depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto equation_of(const rhino_plane& plane) -> std::expected<ON_PlaneEquation, values::Rhino_error> {
    return values::plane_of(plane).transform([](const ON_Plane& side) static { return side.plane_equation; });
}

auto clipping_of(std::span<const rhino_depth_region> regions) -> std::expected<std::vector<std::vector<ON_PlaneEquation>>, values::Rhino_error> {
    const auto limit = ON_DepthImage::MaximumCustomClippingPlaneCount();
    return values::require(regions.size() <= limit, values::Rhino_error::out_of_range)
        .and_then([&] {
            return std::ranges::fold_left(regions, std::expected<std::size_t, values::Rhino_error>{0U}, [limit](auto total, const rhino_depth_region& region) {
                return total.and_then([&](std::size_t used) {
                    return values::require(region.plane_count > 0U && region.plane_count <= limit - used, values::Rhino_error::out_of_range).transform([&] { return used + region.plane_count; });
                });
            });
        })
        .and_then([&](std::size_t) {
            return values::traverse(regions, [](const rhino_depth_region& region) static {
                return values::elements_of(region.planes, region.plane_count).and_then([](auto sides) static { return values::traverse(sides, equation_of); });
            });
        });
}

auto capture_scene(const ON_Viewport& view, std::uint32_t width, std::uint32_t height, std::span<const rhino_depth_object> entries, std::vector<std::vector<ON_PlaneEquation>> clipping)
    -> std::expected<std::unique_ptr<rhino_depth_scene>, values::Rhino_error> {
    auto scene = std::make_unique<rhino_depth_scene>(view, width, height, ON_CreateId(), std::move(clipping));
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
    point_shader.m_shade_pixel_function = [](void* context, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static { return static_cast<Band*>(context)->shade(*pixel, id, depth); };

    return object.geometry.visit(values::Overloaded{
        [&](const std::vector<std::unique_ptr<const rhino_depth_scene::Triangles>>& meshes) {
            ON_DepthImageTriangleShader shader;
            shader.m_context = &band;
            shader.m_test_triangle_function = [](void*, const ON_DepthImageTriangle*) static { return true; };
            shader.m_shade_pixel_function = [](void* context, const ON_DepthImageTriangle*, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
                return static_cast<Band*>(context)->shade(*pixel, id, depth);
            };
            return std::ranges::all_of(meshes, [&](const auto& held) { return !band.crosses(held->covered) || image.DrawTriangleMesh(held->mesh, object.id, &shader); });
        },
        [&](const rhino_depth_scene::Curve& curve) { return !band.crosses(curve.rows) || image.DrawNurbsCurve(*curve.geometry, object.id, &point_shader); },
        [&](const std::vector<rhino_depth_scene::Point>& points) {
            return std::ranges::all_of(points, [&](const auto& point) { return !band.crosses(point.rows) || image.Draw3dPoint(point.location, object.id, &point_shader); });
        }
    });
}

auto render_band(const rhino_depth_scene& scene, std::uint32_t top, std::uint32_t rows, std::span<double> depths, std::span<std::uint32_t> ids, rhino_cancellation cancellation)
    -> std::expected<void, values::Rhino_error> {
    return values::require(rows != 0U && top < scene.height && rows <= scene.height - top && std::uint64_t{scene.width} * rows == depths.size(), values::Rhino_error::invalid).and_then([&] {
        ON_DepthImage image;
        Band band{.depths = depths, .ids = ids, .width = scene.width, .lower = scene.height - top - rows, .upper = scene.height - 1U - top, .cancellation = cancellation};
        return values::require(!band.interrupted(true), values::Rhino_error::declined).and_then([&] { return scene.aim(image, band.lower, rows); }).and_then([&] {
            std::ranges::fill(depths, std::numeric_limits<double>::infinity());
            std::ranges::fill(ids, 0U);
            return values::require(
                std::ranges::all_of(scene.objects, [&](const auto& object) { return !band.interrupted() && draw(image, band, object); }) && !band.interrupted(true), values::Rhino_error::declined);
        });
    });
}

}

// --- [READS]

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool {
    const ON_Viewport& viewport = pipeline.VP();
    const ON_2iSize frame = pipeline.GetFrameSize();
    const ON_3dPoint placed = pipeline.ModelTransform() * place;
    ON_Xform screen{};
    auto camera = viewport;
    double pixels = 0.0;
    const auto engine = values::borrowed(pipeline.Engine());
    const bool clipped = engine && engine->UseClipPlanes()
                         && std::ranges::any_of(engine->ClippingPlanes(), [&](const ON_ClippingPlaneInfo& side) { return side.m_bEnabled && side.m_plane_equation.ValueAt(placed) > 0.0; });
    const auto occluded = [&] {
        const ON_3dPoint at = screen * placed;
        return pixel_at(frame, at.x, at.y)
            .transform([&](ON_2iPoint pixel) {
                const auto depth = depth_at(pipeline, frame, pixel);
                ON_Xform world{};
                return depth && *depth >= 0.0F && *depth < 1.0F && camera.GetXform(ON::screen_cs, ON::world_cs, world)
                       && (world * ON_3dPoint{pixel.x + 0.5, pixel.y + 0.5, static_cast<double>(*depth)} - placed) * camera.CameraZ() > 1.0 / pixels;
            })
            .value_or(false);
    };
    const auto covered = [&] {
        return !pipeline.RequiresCompleteDraw() && frame.cx > 0 && frame.cy > 0 && camera.SetScreenPort(0, frame.cx, frame.cy, 0, 0, 1) && camera.GetXform(ON::world_cs, ON::screen_cs, screen)
               && camera.GetWorldToScreenScale(placed, &pixels) && pixels > 0.0 && occluded();
    };
    return placed.IsValid() && pipeline.IsVisible(place) && !clipped && !covered();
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

extern "C" rhino_status rhino_depth_view_read(uint32_t document, rhino_uuid viewport, const rhino_region* _Nullable region, bool color, rhino_rows frames) noexcept {
    return values::boundary(
        [region, viewport, document, color](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([=] { return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(viewport)), values::Rhino_error::missing); })
                .and_then([&](CRhinoViewport& shown) {
                    return values::require(shown.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched)
                        .and_then([&] { return frame_pipeline(shown); })
                        .and_then([&](CRhinoDisplayPipeline& pipeline) { return read_depth_frame(pipeline, values::borrowed(region), color, receiver); });
                });
        },
        values::receiver_of(frames));
}

extern "C" rhino_status rhino_depth_client_read(void* viewport, rhino_screen_point client, float* depth) noexcept {
    return values::boundary(
        values::borrowed(depth),
        [client](CRhinoViewport& shown) { return values::require_main_thread().and_then([&] { return client_depth(shown, client); }); },
        values::borrowed(static_cast<CRhinoViewport*>(viewport)));
}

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
        return values::build_from(
            [&](const ON_Viewport& view, std::span<const rhino_depth_object> entries, std::vector<std::vector<ON_PlaneEquation>> regions) {
                return capture_scene(view, width, height, entries, std::move(regions));
            },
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
        [=](const rhino_depth_scene& captured) {
            return values::build_from([&](std::span<double> depth, std::span<std::uint32_t> id) { return render_band(captured, top, rows, depth, id, cancellation); },
                values::elements_of(depths, pixel_count),
                values::elements_of(ids, pixel_count));
        },
        values::borrowed(scene));
}

}
