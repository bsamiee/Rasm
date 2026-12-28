#include "scenes.h"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct rhino_depth_scene {
    struct Rows {
        double low{std::numeric_limits<double>::infinity()};
        double high{-std::numeric_limits<double>::infinity()};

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

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::viewport {

namespace {

constexpr rhino_depth_scene::Rows unbounded{.low = -std::numeric_limits<double>::infinity(), .high = std::numeric_limits<double>::infinity()};

struct Pixels {
    std::span<double> depths;
    std::span<std::uint32_t> ids;
    std::span<std::uint32_t> triangles;

    auto part(std::size_t start, std::size_t count) const -> Pixels {
        const auto taken = [=](auto grid) { return grid.empty() ? grid : grid.subspan(start, count); };
        return {.depths = taken(depths), .ids = taken(ids), .triangles = taken(triangles)};
    }
};

struct Band {
    std::uint32_t lower{};
    std::uint32_t upper{};
    bool indexed{};
    rhino_cancellation cancellation{};
    ON_DepthImageDefaultShaderContext shader{};
    unsigned checkpoint{};
    bool cancelled{};

    auto crosses(rhino_depth_scene::Rows rows) const noexcept -> bool { return rows.high >= static_cast<double>(lower) - 1.0 && rows.low <= static_cast<double>(upper) + 2.0; }

    auto interrupted(bool force = false) noexcept -> bool {
        cancelled = cancelled || (cancellation.requested != nullptr && (force || checkpoint++ % 4096U == 0U) && values::contain(true, [&] { return cancellation.requested(cancellation.context); }));
        return cancelled;
    }

    auto publish(const ON_DepthImage& image, std::uint32_t left, std::uint32_t width, const Pixels& output) const -> void {
        const double erased = image.ErasedDepthValue();
        std::ranges::for_each(std::views::indices(upper - lower + 1U), [&](unsigned row) {
            const auto start = std::size_t{row} * width;
            std::ranges::for_each(std::views::indices(width), [&](unsigned column) {
                const auto pixel = start + column;
                const auto at = [pixel](std::span<std::uint32_t> grid) { return borrowed(grid.empty() ? nullptr : &grid[pixel]); };
                ON__UINT_PTR id{};
                double depth = erased;
                const bool hit =
                    image.GetPixel(left + column, upper - row, shader.m_bWriteId ? &id : nullptr, &depth) && depth > -ON_DBL_MAX && depth < ON_DBL_MAX && ON_CompareDouble(depth, erased) != 0;
                output.depths[pixel] = hit ? depth : std::numeric_limits<double>::infinity();
                std::ranges::fill(at(output.ids), hit ? static_cast<std::uint32_t>(id) : 0U);
                std::ranges::fill(at(output.triangles), hit ? static_cast<std::uint32_t>(id >> 32U) : 0U);
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAPTURE]

auto rows_of(const ON_DepthImage& image, const ON_3dPoint& point) -> rhino_depth_scene::Rows {
    ON_3dPoint placed;
    const auto status = image.ProjectPoint(point, placed);
    const bool bounded = (status & (ON_DepthImage::znear_clip | ON_DepthImage::zbehind_clip | ON_DepthImage::degenerate)) == 0U;
    return bounded ? rhino_depth_scene::Rows{.low = placed.y, .high = placed.y} : unbounded;
}

auto rows_of(const ON_DepthImage& image, const ON_BoundingBox& bounds) -> rhino_depth_scene::Rows {
    std::array<ON_3dPoint, 8> corners{};
    return bounds.GetCorners(corners.data()) ? std::ranges::fold_left(corners, rhino_depth_scene::Rows{}, [&](auto rows, const auto& corner) { return rows | rows_of(image, corner); }) : unbounded;
}

auto capture_meshes(const ON_DepthImage& image, const std::ranges::sized_range auto& meshes) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return traverse(meshes, [&image](std::optional<const ON_Mesh&> source) {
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

template <typename... Shapes>
    requires(sizeof...(Shapes) == 0U)
auto capture_as(const ON_Geometry&, const auto&) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    return std::unexpected{values::Rhino_error::unsupported};
}

template <typename Shape, typename... Rest>
auto capture_as(const ON_Geometry& source, const auto& capture) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto* const shape = Shape::Cast(&source);
    return shape == nullptr ? capture_as<Rest...>(source, capture) : capture(*shape);
}

auto capture_geometry(const ON_DepthImage& image, const ON_Geometry& source, const ON_MeshParameters& parameters, bool use_render_mesh)
    -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto mesh = [&image](std::optional<const ON_Mesh&> input) { return capture_meshes(image, std::views::single(input)); };
    const auto surface = [&](const ON_Surface& shape) {
        ON_Mesh generated;
        return mesh(borrowed<const ON_Mesh>(shape.CreateMesh(parameters, &generated)));
    };
    const auto point = [&image](const ON_3dPoint& at) { return rhino_depth_scene::Point{.location = at, .rows = rows_of(image, at)}; };
    const auto tessellate = [use_render_mesh](auto cached, auto generate) {
        return values::require(use_render_mesh, values::Rhino_error::declined).and_then(cached).or_else([&](values::Rhino_error) { return generate(); });
    };
    const Overloaded capture{
        [&](const ON_Mesh& input) { return mesh(input); },
        [&](const ON_Point& input) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> { return std::vector{point(input.point)}; },
        [&](const ON_PointCloud& cloud) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
            return std::views::indices(cloud.PointCount()) | std::views::filter([&](int index) { return !cloud.PointIsHidden(index); }) | std::views::transform([&](int index) {
                return point(cloud[index]);
            }) | std::ranges::to<std::vector>();
        },
        [&](const ON_Curve& curve) {
            auto copy = std::make_unique<ON_NurbsCurve>();
            return values::require(curve.GetNurbForm(*copy) > 0, values::Rhino_error::declined).transform([&] -> rhino_depth_scene::Geometry {
                const auto bounds = rows_of(image, copy->BoundingBox());
                return rhino_depth_scene::Curve{.geometry = std::move(copy), .rows = bounds};
            });
        },
        [&](const ON_Brep& brep) {
            const auto cached = [&] { return capture_meshes(image, brep.m_F | std::views::transform([](const ON_BrepFace& face) static { return borrowed(face.Mesh(ON::render_mesh)); })); };
            const auto generate = [&] {
                ON_SimpleArray<ON_Mesh*> meshes;
                const auto cleanup = boost::scope::make_scope_exit([&meshes] noexcept { std::ranges::for_each(meshes, std::default_delete<ON_Mesh>{}); });
                const int created = ON_Brep{brep}.CreateMesh(parameters, meshes);
                return values::require(created == brep.m_F.Count() && meshes.Count() == created, values::Rhino_error::declined).and_then([&] {
                    return capture_meshes(image, meshes | std::views::transform(borrowed<const ON_Mesh>));
                });
            };
            return values::require(brep.m_F.Count() > 0, values::Rhino_error::declined).and_then([&] { return tessellate(cached, generate); });
        },
        [&](const ON_Extrusion& extrusion) { return tessellate([&] { return mesh(borrowed(extrusion.Mesh(ON::render_mesh))); }, [&] { return surface(ON_Extrusion{extrusion}); }); },
        [&](const ON_SubD& subd) {
            const auto display = parameters.SubDDisplayParameters();
            ON_Mesh generated;
            return mesh(borrowed<const ON_Mesh>(display.MeshLocation() == ON_SubDComponentLocation::ControlNet ? subd.GetControlNetMesh(&generated, ON_SubDGetControlNetMeshPriority::Geometry)
                                                                                                               : subd.GetSurfaceMesh(display, &generated)));
        },
        surface
    };
    return capture_as<ON_Mesh, ON_Point, ON_PointCloud, ON_Curve, ON_Brep, ON_Extrusion, ON_SubD, ON_Surface>(source, capture);
}

auto capture_object(const ON_DepthImage& image, const rhino_depth_object& entry) -> std::expected<rhino_depth_scene::Object, values::Rhino_error> {
    return values::require(entry.id != 0U, values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from([&](const ON_Geometry& source, const ON_MeshParameters& parameters) { return capture_geometry(image, source, parameters, entry.mesh_parameters == nullptr); },
                values::as<ON_Geometry>(entry.geometry),
                values::mesh_parameters_of(borrowed(entry.mesh_parameters)));
        })
        .transform([id = entry.id](rhino_depth_scene::Geometry geometry) { return rhino_depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto clipping_of(std::span<const rhino_depth_region> regions) -> std::expected<std::vector<std::vector<ON_PlaneEquation>>, values::Rhino_error> {
    const auto limit = ON_DepthImage::MaximumCustomClippingPlaneCount();
    const auto counts = regions | std::views::transform(&rhino_depth_region::plane_count);
    const bool fits =
        regions.size() <= limit && std::ranges::all_of(counts, [limit](std::size_t count) { return count > 0U && count <= limit; }) && std::ranges::fold_left(counts, 0UZ, std::plus{}) <= limit;
    return values::require(fits, values::Rhino_error::out_of_range).and_then([&] {
        return traverse(regions, [](const rhino_depth_region& region) static {
            return values::elements_of(region.planes, region.plane_count).and_then([](auto sides) static {
                return traverse(sides, [](const rhino_plane& side) static { return values::plane_of(side).transform([](const ON_Plane& plane) static { return plane.plane_equation; }); });
            });
        });
    });
}

auto capture_scene(std::uint32_t width, std::uint32_t height, const ON_Viewport& view, std::span<const rhino_depth_object> entries, std::vector<std::vector<ON_PlaneEquation>> clipping)
    -> std::expected<std::unique_ptr<rhino_depth_scene>, values::Rhino_error> {
    auto scene = std::make_unique<rhino_depth_scene>(view, width, height, ON_CreateId(), std::move(clipping), std::vector<rhino_depth_scene::Object>{});
    ON_DepthImage image;
    return values::require(width != 0U && height != 0U && std::in_range<int>(width) && std::in_range<int>(height), values::Rhino_error::invalid)
        .and_then([&] { return scene->aim(image, 0U, 1U); })
        .and_then([&] { return traverse(entries, std::bind_front(capture_object, std::cref(image))); })
        .transform([&scene](std::vector<rhino_depth_scene::Object> captured) {
            scene->objects = std::move(captured);
            return std::move(scene);
        });
}

}

extern "C" rhino_status rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_depth_region* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return values::boundary(borrowed(scene), [=] {
        return values::build_from(std::bind_front(capture_scene, width, height),
            values::as<ON_Viewport>(projection),
            values::elements_of(objects, object_count),
            values::elements_of(clipping, clipping_count).and_then(clipping_of));
    });
}

extern "C" void rhino_depth_scene_destroy(rhino_depth_scene* _Nullable scene) noexcept { const std::unique_ptr<rhino_depth_scene> owned{scene}; }

// --- [RENDERING]

namespace {

auto depth_test(rhino_depth_comparison comparison) noexcept -> ON_DepthImage::DEPTH_TEST {
    using enum ON_DepthImage::DEPTH_TEST;
    switch (comparison) {
    case rhino_depth_comparison_nearer:
        return less_passes;
    case rhino_depth_comparison_nearer_or_equal:
        return less_or_equal_passes;
    case rhino_depth_comparison_farther:
        return greater_passes;
    case rhino_depth_comparison_farther_or_equal:
        return greater_or_equal_passes;
    case rhino_depth_comparison_always:
        return always_passes;
    }
    return unset;
}

auto triangle_mask(rhino_depth_facing facing) noexcept -> unsigned int {
    switch (facing) {
    case rhino_depth_facing_both:
        return 0U;
    case rhino_depth_facing_front:
        return ON_DepthImage::tridir_cw;
    case rhino_depth_facing_back:
        return ON_DepthImage::tridir_ccw;
    }
    return ON_DepthImage::tridir_status_mask;
}

auto draw(ON_DepthImage& image, Band& band, std::span<const rhino_depth_scene::Object> objects) -> bool {
    const bool custom = band.indexed || band.cancellation.requested != nullptr || !band.shader.m_bWriteId || band.shader.m_test_triangle_status != 0U
                        || band.shader.m_depth_test != ON_DepthImage::DEPTH_TEST::less_passes;
    ON_DepthImagePointShader point_shader;
    point_shader.m_context = &band;
    point_shader.m_shade_pixel_function = [](void* context, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
        auto& work = *static_cast<Band*>(context);
        return !work.interrupted() && ON_DepthImagePointShader::DefaultShadePixel(&work.shader, id, depth, pixel);
    };
    ON_DepthImageTriangleShader shader;
    shader.m_context = &band;
    shader.m_test_triangle_function = [](void* context, const ON_DepthImageTriangle* triangle) static {
        auto& work = *static_cast<Band*>(context);
        return !work.interrupted() && ON_DepthImageTriangleShader::DefaultTestTriangle(&work.shader, triangle);
    };
    shader.m_shade_pixel_function = [](void* context, const ON_DepthImageTriangle* triangle, ON__UINT_PTR id, double depth, const ON_DepthImagePixel* pixel) static {
        auto& work = *static_cast<Band*>(context);
        return !work.interrupted() && ON_DepthImageTriangleShader::DefaultShadePixel(&work.shader, triangle, id | (ON__UINT_PTR{triangle->m_triangle_index} << 32U), depth, pixel);
    };
    return std::ranges::all_of(objects, [&](const rhino_depth_scene::Object& object) {
        return !band.interrupted()
               && object.geometry.visit(Overloaded{
                   [&](const std::vector<std::unique_ptr<const rhino_depth_scene::Triangles>>& meshes) {
                       return std::ranges::all_of(meshes, [&](const auto& held) { return !band.crosses(held->covered) || image.DrawTriangleMesh(held->mesh, object.id, custom ? &shader : nullptr); });
                   },
                   [&](const rhino_depth_scene::Curve& curve) { return !band.crosses(curve.rows) || image.DrawNurbsCurve(*curve.geometry, object.id, custom ? &point_shader : nullptr); },
                   [&](const std::vector<rhino_depth_scene::Point>& points) {
                       return std::ranges::all_of(points,
                           [&](const auto& point) { return !band.interrupted() && (!band.crosses(point.rows) || image.Draw3dPoint(point.location, object.id, custom ? &point_shader : nullptr)); });
                   }
               });
    });
}

auto render_band(const rhino_depth_scene& scene, const rhino_depth_request& request, rhino_region area, const Pixels& output) -> std::expected<void, values::Rhino_error> {
    const auto top = static_cast<unsigned>(area.y);
    const auto rows = static_cast<unsigned>(area.height);
    const bool farthest = request.comparison == rhino_depth_comparison_farther || request.comparison == rhino_depth_comparison_farther_or_equal;
    ON_DepthImage image;
    Band band{.lower = scene.height - top - rows, .upper = scene.height - 1U - top, .indexed = !output.triangles.empty(), .cancellation = request.cancellation};
    band.shader.m_depth_test = depth_test(request.comparison);
    band.shader.m_test_triangle_status = triangle_mask(request.facing);
    band.shader.m_bWriteId = band.indexed || !output.ids.empty();
    return values::require(!band.interrupted(true), values::Rhino_error::declined).and_then([&] { return scene.aim(image, band.lower, rows); }).and_then([&] {
        image.EraseImageDepth(farthest ? -ON_DBL_MAX : ON_DBL_MAX);
        image.EraseImageId(0U);
        return values::require(draw(image, band, scene.objects) && !band.interrupted(true), values::Rhino_error::declined).transform([&] {
            band.publish(image, static_cast<unsigned>(area.x), static_cast<unsigned>(area.width), output);
        });
    });
}

auto render_bands(const rhino_depth_scene& scene, const rhino_depth_request& request, const Pixels& output) -> std::expected<void, values::Rhino_error> {
    const auto area = request.area;
    const auto width = static_cast<std::size_t>(area.width);
    const auto height = static_cast<std::size_t>(area.height);
    const auto workers = std::min<std::size_t>(request.workers == 0U ? std::max(std::thread::hardware_concurrency(), 1U) : request.workers, height);
    const auto count = workers == 1UZ ? 1UZ : std::min(workers * std::max(request.bands_per_worker, 1U), height);
    std::vector<std::expected<void, values::Rhino_error>> outcomes(count);
    std::atomic_size_t next{};
    const auto render = [&](std::size_t band) {
        const auto top = height * band / count;
        const auto rows = height * (band + 1UZ) / count - top;
        const rhino_region strip{.x = area.x, .y = area.y + static_cast<int>(top), .width = area.width, .height = static_cast<int>(rows)};
        return render_band(scene, request, strip, output.part(top * width, rows * width));
    };
    const auto drain = [&] {
        std::ranges::for_each(std::views::indices(count), [&](std::size_t) {
            const auto band = next.fetch_add(1UZ, std::memory_order_relaxed);
            std::ranges::for_each(borrowed(band < count ? &outcomes[band] : nullptr),
                [&](std::expected<void, values::Rhino_error>& outcome) { outcome = values::unpooled_catch(values::outcome_of, [&] { return render(band); }); });
        });
    };
    const auto& work = drain;
    dispatch_apply(workers, DISPATCH_APPLY_AUTO, ^(std::size_t) {
        work();
    });
    return each(outcomes, std::identity{});
}

auto sample_scene(const rhino_depth_scene& scene, const rhino_depth_request& request) -> std::expected<void, values::Rhino_error> {
    const auto area = request.area;
    return values::require(area.x >= 0 && area.y >= 0 && area.width > 0 && area.height > 0 && std::int64_t{area.x} + area.width <= scene.width && std::int64_t{area.y} + area.height <= scene.height
                               && std::uint64_t{static_cast<unsigned>(area.width)} * static_cast<unsigned>(area.height) == request.count
                               && depth_test(request.comparison) != ON_DepthImage::DEPTH_TEST::unset && triangle_mask(request.facing) != ON_DepthImage::tridir_status_mask,
        values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from(
                [&](std::span<double> depths, std::span<std::uint32_t> ids, std::span<std::uint32_t> triangles) {
                    return values::require(values::disjoint(depths, ids) && values::disjoint(depths, triangles) && values::disjoint(ids, triangles), values::Rhino_error::invalid).and_then([&] {
                        return render_bands(scene, request, {.depths = depths, .ids = ids, .triangles = triangles});
                    });
                },
                values::elements_of(request.depths, request.count),
                values::elements_of(request.ids, request.ids == nullptr ? 0U : request.count),
                values::elements_of(request.triangles, request.triangles == nullptr ? 0U : request.count));
        });
}

}

extern "C" rhino_status rhino_depth_scene_sample(const rhino_depth_scene* scene, const rhino_depth_request* request) noexcept {
    return values::boundary(sample_scene, borrowed(scene), borrowed(request));
}

}
