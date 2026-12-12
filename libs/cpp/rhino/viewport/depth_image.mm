#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/viewport/display.h"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_depth_scene {
    struct Geometry : std::variant<std::unique_ptr<const ON_Mesh>, std::unique_ptr<const ON_NurbsCurve>, ON_3dPoint, std::vector<ON_3dPoint>> {
        using variant::variant;
    };

    struct Object {
        Geometry geometry;
        std::uint32_t id;

        auto draw(ON_DepthImage& image, ON_DepthImageTriangleMesh& scratch) const -> bool {
            const auto point = [&](const ON_3dPoint& value) { return image.Draw3dPoint(value, id, nullptr); };
            return geometry.visit(rasm::rhino::Overloaded{
                [&](const std::unique_ptr<const ON_Mesh>& mesh) { return image.DrawMesh(*mesh, &scratch, id, nullptr); },
                [&](const std::unique_ptr<const ON_NurbsCurve>& curve) { return image.DrawNurbsCurve(*curve, id, nullptr); },
                point,
                [&](const std::vector<ON_3dPoint>& points) { return std::ranges::all_of(points, point); },
            });
        }
    };

    ON_Viewport projection;
    std::vector<Object> objects;
    std::vector<ON_PlaneEquation> clipping;
};

namespace rasm::rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto capture_geometry(const ON_Geometry& source) -> std::expected<rasm_rhino_depth_scene::Geometry, Refusal> {
    return present(ON_Mesh::Cast(&source), Refusal::unsupported)
        .transform([](const ON_Mesh& mesh) static -> rasm_rhino_depth_scene::Geometry {
            auto copy = std::make_unique<ON_Mesh>(mesh);
            const auto& snapshot = std::as_const(*copy);
            const auto _ = snapshot.TriangleCount();
            const auto _ = snapshot.HasDoublePrecisionVertices() ? snapshot.DoublePrecisionVertices().Count() : 0;
            return copy;
        })
        .or_else(
            [&](Refusal) { return present(ON_Point::Cast(&source), Refusal::unsupported).transform([](const ON_Point& point) static -> rasm_rhino_depth_scene::Geometry { return point.point; }); })
        .or_else([&](Refusal) {
            return present(ON_PointCloud::Cast(&source), Refusal::unsupported).transform([](const ON_PointCloud& cloud) static -> rasm_rhino_depth_scene::Geometry {
                return std::views::indices(cloud.PointCount()) | std::views::filter([&cloud](int index) { return !cloud.PointIsHidden(index); }) | std::views::transform([&cloud](int index) {
                    return cloud[index];
                }) | std::ranges::to<std::vector>();
            });
        })
        .or_else([&](Refusal) {
            return present(ON_Curve::Cast(&source), Refusal::unsupported).and_then([](const ON_Curve& curve) static {
                auto copy = std::make_unique<ON_NurbsCurve>();
                return require(curve.GetNurbForm(*copy) > 0, Refusal::declined).transform([&] -> rasm_rhino_depth_scene::Geometry { return std::move(copy); });
            });
        });
}

auto capture_object(const rasm_rhino_depth_object& entry) -> std::expected<rasm_rhino_depth_scene::Object, Refusal> {
    return require(entry.id != 0U, Refusal::invalid)
        .and_then([&] { return present(static_cast<const ON_Geometry*>(entry.geometry), Refusal::invalid); })
        .and_then(capture_geometry)
        .transform([id = entry.id](rasm_rhino_depth_scene::Geometry geometry) { return rasm_rhino_depth_scene::Object{.geometry = std::move(geometry), .id = id}; });
}

auto clipping_equations(std::span<const rasm_rhino_plane> sides) -> std::expected<std::vector<ON_PlaneEquation>, Refusal> {
    return decode_each(sides, [](const rasm_rhino_plane& plane) static { return plane_of(plane).transform([](const ON_Plane& value) static { return value.plane_equation; }); });
}

auto read_band(const ON_DepthImage& image, std::uint32_t width, std::uint32_t top_row, std::span<double> depths, std::span<std::uint32_t> ids) -> void {
    std::ranges::for_each(std::views::indices(depths.size() / width), [&](std::size_t row) {
        const auto sample_y = top_row - static_cast<std::uint32_t>(row);
        const auto offset = row * width;
        const auto pixels = std::views::zip(std::views::indices(width), depths.subspan(offset, width), ids.subspan(offset, width));
        std::ranges::for_each(pixels, [&](auto pixel) {
            auto [sample_x, depth, id] = pixel;
            ON__UINT_PTR sampled_id = 0U;
            double sampled_depth = 0.0;
            const bool hit = image.GetPixel(sample_x, sample_y, &sampled_id, &sampled_depth) && sampled_id != 0U;
            id = hit ? static_cast<std::uint32_t>(sampled_id) : 0U;
            depth = hit ? sampled_depth : std::numeric_limits<double>::infinity();
        });
    });
}

auto render_band(const rasm_rhino_depth_scene& scene, std::uint32_t width, std::uint32_t height, std::uint32_t top, std::uint32_t rows, std::span<double> depths, std::span<std::uint32_t> ids)
    -> std::expected<void, Refusal> {
    return require(
        width != 0U && rows != 0U && top < height && rows <= height - top && std::in_range<int>(width) && std::in_range<int>(height) && std::uint64_t{width} * rows == depths.size(), Refusal::invalid)
        .and_then([&] {
            ON_DepthImage image;
            ON_DepthImageTriangleMesh scratch;
            return require(image.SetProjection(scene.projection, width, height, ON_nil_uuid, height - top - rows, rows), Refusal::invalid)
                .and_then([&] { return require(scene.clipping.empty() || image.SetCustomClippingConvexRegion(scene.clipping.data(), scene.clipping.size()), Refusal::invalid); })
                .and_then([&] {
                    image.EraseImageId(0U);
                    return require(std::ranges::all_of(scene.objects, [&](const auto& entry) { return entry.draw(image, scratch); }), Refusal::declined);
                })
                .transform([&] { read_band(image, width, height - 1U - top, depths, ids); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_depth_scene_create(const void* projection,
    const rasm_rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rasm_rhino_plane* _Nullable clipping,
    size_t clipping_count,
    rasm_rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return boundary(
        borrowed(scene),
        [=](const ON_Viewport& view) {
            return build_from([&](std::vector<rasm_rhino_depth_scene::Object> captured,
                                  std::vector<ON_PlaneEquation> planes) { return std::make_unique<rasm_rhino_depth_scene>(view, std::move(captured), std::move(planes)); },
                elements_of(objects, object_count).and_then([](auto entries) { return decode_each(entries, capture_object); }),
                require(clipping_count <= ON_DepthImage::MaximumCustomClippingPlaneCount(), Refusal::out_of_range)
                    .and_then([&] { return elements_of(clipping, clipping_count); })
                    .and_then(clipping_equations));
        },
        borrowed(static_cast<const ON_Viewport*>(projection)));
}

extern "C" void rasm_rhino_depth_scene_destroy(rasm_rhino_depth_scene* _Nullable scene) noexcept { const std::unique_ptr<rasm_rhino_depth_scene> owned{scene}; }

extern "C" rasm_rhino_status rasm_rhino_depth_image_render(
    const rasm_rhino_depth_scene* scene, uint32_t width, uint32_t height, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count) noexcept {
    return boundary(
        [=](const rasm_rhino_depth_scene& captured) {
            return build_from([&](std::span<double> depth, std::span<std::uint32_t> id) { return render_band(captured, width, height, top, rows, depth, id); },
                elements_of(depths, pixel_count),
                elements_of(ids, pixel_count));
        },
        borrowed(scene));
}

}
