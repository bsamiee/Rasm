#include "depth.h"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <opennurbs_plus_idimage.h>

#include <algorithm>
#include <array>
#include <atomic>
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
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.hpp"
#include "rhino/pixels.hpp"
#include "rhino/threads.hpp"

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

// --- [FRAMES]

struct Depth_area {
    rhino_region region;
    int frame_height;

    auto width() const noexcept -> std::size_t { return static_cast<std::size_t>(region.width); }

    auto count() const noexcept -> std::size_t { return width() * static_cast<std::size_t>(region.height); }

    auto read(CRhinoDisplayPipeline& pipeline, std::span<float> into) const -> bool {
        return pipeline.GetDepthBuffer(into.data(), region.x, frame_height - region.y - region.height, region.width, region.height);
    }

    auto samples(CRhinoDisplayPipeline& pipeline) const -> std::expected<ON_SimpleArray<float>, values::Rhino_error> {
        ON_SimpleArray<float> storage;
        return values::require(storage.Reserve(count()) != nullptr, values::Rhino_error::out_of_memory).and_then([&] {
            storage.SetCount(static_cast<int>(count()));
            return values::filled(std::move(storage), values::Rhino_error::declined, [&](ON_SimpleArray<float>& samples) { return read(pipeline, std::span{samples}); });
        });
    }

    auto rows(std::span<const float> bottom_up) const noexcept {
        return std::views::indices(static_cast<std::size_t>(region.height))
               | std::views::reverse
               | std::views::transform([bottom_up, columns = width()](std::size_t row) { return bottom_up.subspan(row * columns, columns); });
    }

    static auto of(ON_2iSize frame, rhino_region requested) -> std::expected<Depth_area, values::Rhino_error> {
        return values::require(requested.width > 0 && requested.height > 0 && requested.x >= 0 && requested.y >= 0 && std::int64_t{requested.x} + requested.width <= frame.cx
                                   && std::int64_t{requested.y} + requested.height <= frame.cy && std::in_range<int>(std::int64_t{requested.width} * requested.height),
            values::Rhino_error::invalid)
            .transform([=] { return Depth_area{.region = requested, .frame_height = frame.cy}; });
    }
};

struct Depth_snapshot {
    rhino_depth_snapshot metadata;
    ON_SimpleArray<float> depths;
};

// --- [SCENES]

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

// --- [FRAMES]

constexpr auto hit(float sample) noexcept -> bool { return sample >= 0.0F && sample < 1.0F; }

auto buffer_projection(const ON_Viewport& projection, const rhino_frame_screen_port& port) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::filled(ON_Viewport{}, values::Rhino_error::declined, [&](ON_Viewport& camera) {
        projection.ShallowCopy(&camera);
        return camera.SetScreenPort(port.left, port.right, port.bottom, port.top, 0, 1);
    });
}

auto buffer_projection(const ON_Viewport& projection) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::present(screen_port_of(projection), values::Rhino_error::missing).and_then([&](const rhino_frame_screen_port& port) { return buffer_projection(projection, port); });
}

auto projection_of(const ON_Viewport& camera, ON::coordinate_system from, ON::coordinate_system to) -> std::expected<ON_Xform, values::Rhino_error> {
    return values::filled(ON_Xform{}, values::Rhino_error::declined, [&](ON_Xform& projection) { return camera.GetXform(from, to, projection); });
}

auto full_region(ON_2iSize size) noexcept -> rhino_region { return {.x = 0, .y = 0, .width = size.cx, .height = size.cy}; }

auto frame_pipeline(const CRhinoViewport& shown) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return pipeline_of(shown).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto active = active_viewport_of(pipeline);
        return values::require(active && &*active == &shown, values::Rhino_error::mismatched)
            .and_then([&] { return values::require(!pipeline.RequiresCompleteDraw(), values::Rhino_error::declined); })
            .transform([&] { return std::ref(pipeline); });
    });
}

auto client_region(const CRhinoViewport& shown, const ON_Viewport& drawn, const rhino_region& client) -> std::expected<rhino_region, values::Rhino_error> {
    const auto located = [&](const rhino_frame_screen_port& port) -> std::optional<rhino_region> {
        const auto pixel = [&](ON_2iPoint at) { return shown.ClientToScreenPort(at) ? mapped_pixel(at, shown.VP().ScreenPortSize(), drawn.ScreenPortSize()) : std::nullopt; };
        const auto first = pixel({client.x, client.y});
        const auto last = pixel({client.x + client.width - 1, client.y + client.height - 1});
        return first && last ? std::optional{rhino_region{
                                   .x = std::min(port.left, port.right) + first->x, .y = std::min(port.top, port.bottom) + first->y, .width = last->x - first->x + 1, .height = last->y - first->y + 1
                               }}
                             : std::nullopt;
    };
    return values::require(
        client.width > 0 && client.height > 0 && std::in_range<int>(std::int64_t{client.x} + client.width) && std::in_range<int>(std::int64_t{client.y} + client.height), values::Rhino_error::invalid)
        .and_then([&] { return values::present(screen_port_of(drawn).and_then(located), values::Rhino_error::out_of_range); });
}

auto cropped(const rhino_pixels& picture, const rhino_region& area) -> std::expected<rhino_pixels, values::Rhino_error> {
    return values::pixel_buffer(picture).transform([&](const values::Pixel_buffer& buffer) {
        const auto rows = static_cast<std::size_t>(area.height);
        const auto row_bytes = static_cast<std::size_t>(area.width) * picture.pixel_size;
        const auto first = static_cast<std::size_t>(picture.bottom_up ? picture.region.height - area.y - area.height : area.y);
        const auto shown = buffer.bytes.subspan(first * buffer.bounds.stride + static_cast<std::size_t>(area.x) * picture.pixel_size, (rows - 1UZ) * buffer.bounds.stride + row_bytes);
        auto crop = picture;
        crop.data = shown.data();
        crop.length = shown.size_bytes();
        crop.stride = buffer.bounds.stride;
        crop.region = area;
        return crop;
    });
}

auto read_snapshot(CRhinoDisplayPipeline& pipeline, const rhino_depth_view& request, std::optional<const CRhinoViewport&> shown, bool finished, std::optional<CRhinoDib&> color = std::nullopt)
    -> std::expected<Depth_snapshot, values::Rhino_error> {
    const Frame_pass active{pipeline};
    const auto serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const auto& projection = pipeline.VP();
    const auto stamp = projection.ViewProjectionContentHash();
    const auto pass = pass_of(pipeline);
    const ON_2iSize frame{pass.frame_width, pass.frame_height};
    const auto stated = borrowed(request.region);
    const auto area = stated && request.client_region
                          ? values::present(shown, values::Rhino_error::missing).and_then([&](const CRhinoViewport& client) { return client_region(client, projection, *stated); })
                          : std::expected<rhino_region, values::Rhino_error>{stated.value_or(full_region(frame))};
    const auto unchanged = [&] {
        const auto now = pipeline.GetFrameSize();
        return (!finished || !pipeline.RequiresCompleteDraw()) && active == Frame_pass{pipeline} && now.cx == frame.cx && now.cy == frame.cy
               && CRhinoDisplayPipeline::DrawFrameBufferSerialNumber() == serial && pipeline.VP().ViewProjectionContentHash() == stamp;
    };
    const auto taken = [&](Depth_area crop, const ON_Xform& pixel_to_world) {
        return crop.samples(pipeline).and_then([&](ON_SimpleArray<float> depths) {
            return values::require((!color || pipeline.CopyBackBufferTo(*color)) && unchanged(), values::Rhino_error::declined).transform([&] {
                auto hits = std::span<const float>{depths} | std::views::filter(hit);
                const auto [nearest, farthest] = hits.empty() ? std::ranges::min_max_result<float>{.min = 1.0F, .max = 0.0F} : std::ranges::minmax(hits);
                return Depth_snapshot{
                    .metadata =
                        {.pixel_to_world = std::bit_cast<rhino_xform>(pixel_to_world),
                            .area = crop.region,
                            .bottom_up = depths.Array(),
                            .color = nullptr,
                            .pass = pass,
                            .serial = serial,
                            .document = shown.transform(&CRhinoViewport::DocumentRuntimeSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber),
                            .nearest = nearest,
                            .farthest = farthest},
                    .depths = std::move(depths)
                };
            });
        });
    };
    return values::build_from(taken,
        area.and_then([frame](const rhino_region& stated_area) { return Depth_area::of(frame, stated_area); }),
        buffer_projection(projection).and_then([](const ON_Viewport& view) static { return projection_of(view, ON::screen_cs, ON::world_cs); }));
}

auto deliver(const Depth_snapshot& snapshot, const CRhinoDib& color, const rhino_depth_view& request, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    auto data = snapshot.metadata;
    data.bottom_up = snapshot.depths.Array();
    const auto publish = [&](const rhino_pixels* _Nullable picture) {
        data.color = picture;
        return values::build_from([&] { values::deliver(receiver, std::views::single(data)); });
    };
    const auto transfer = [&](const rhino_pixels& picture) {
        return values::require(picture.region.width == data.pass.frame_width && picture.region.height == data.pass.frame_height, values::Rhino_error::mismatched).and_then([&] {
            return request.crops_color ? cropped(picture, data.area).and_then([&](const rhino_pixels& crop) { return publish(&crop); }) : publish(&picture);
        });
    };
    return request.color ? values::read_dib_pixels(color, rhino_pixel_format_bgra8, std::cref(transfer)) : publish(nullptr);
}

auto read_drawn(CRhinoDisplayPipeline& pipeline, const rhino_depth_view& request, std::optional<const CRhinoViewport&> shown, bool finished, const rhino_rows& receiver)
    -> std::expected<void, values::Rhino_error> {
    CRhinoDib color;
    return read_snapshot(pipeline, request, shown, finished, request.color ? std::optional<CRhinoDib&>{color} : std::nullopt).and_then([&](const Depth_snapshot& snapshot) {
        return deliver(snapshot, color, request, receiver);
    });
}

auto read_captured(const CRhinoViewport& source, const rhino_depth_view& request, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_2iSize size{request.width, request.height};
    const rhino_frame_screen_port port{.left = 0, .right = size.cx, .bottom = size.cy, .top = 0, .near_depth = 0, .far_depth = 1};
    const auto shoot = [&](CRhinoDoc& document, const ON_Viewport& camera, const CDisplayPipelineAttributes& attributes) {
        Offscreen target;
        std::optional<Depth_snapshot> held;
        const auto take = [&](CRhinoDisplayPipeline& drawn) {
            const auto now = drawn.GetFrameSize();
            return values::require(now.cx == size.cx && now.cy == size.cy, values::Rhino_error::mismatched)
                .and_then([&] { return read_snapshot(drawn, request, source, false); })
                .transform([&](Depth_snapshot sample) {
                    sample.metadata.pass.viewport = std::bit_cast<rhino_uuid>(source.ViewportId());
                    held.emplace(std::move(sample));
                });
        };
        return values::require(ON_UuidIsNil(attributes.RealtimeDisplayId()) && attributes.Id() != CRhinoDisplayAttrsMgr::RaytracedModeId(), values::Rhino_error::unsupported)
            .and_then([&] { return target.draw(document, source, {.camera = camera, .attributes = attributes, .in_frame = take}); })
            .and_then([&](const CRhinoDib& picture) {
                return values::present(held ? &*held : nullptr, values::Rhino_error::missing).and_then([&](const Depth_snapshot& snapshot) { return deliver(snapshot, picture, request, receiver); });
            });
    };
    return values::require(drawable(size), values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(shoot,
            values::document_of(source.DocumentRuntimeSerialNumber()),
            buffer_projection(source.VP(), port).and_then([&](ON_Viewport camera) {
                return values::require(camera.SetFrustumAspect(static_cast<double>(size.cx) / size.cy), values::Rhino_error::invalid).transform([&] { return camera; });
            }),
            pipeline_of(source).and_then([](const CRhinoDisplayPipeline& live) static { return values::present(live.DisplayAttrs(), values::Rhino_error::missing); }));
    });
}

}

extern "C" rhino_status rhino_depth_read(const rhino_depth_source* source, const rhino_depth_view* view, rhino_rows snapshots) noexcept {
    return values::boundary(
        [](const rhino_depth_source& from, const rhino_depth_view& request, const rhino_rows& receiver) static {
            const bool sized = request.width != 0 || request.height != 0;
            const auto drawing = [&](CRhinoDisplayPipeline& pipeline) {
                return values::require(!sized, values::Rhino_error::invalid).and_then([&] { return read_drawn(pipeline, request, active_viewport_of(pipeline), false, receiver); });
            };
            const auto shown = [&] {
                return resolve_viewport(from.document, from.viewport).and_then([&](const CRhinoViewport& found) {
                    return sized ? read_captured(found, request, receiver)
                                 : frame_pipeline(found).and_then([&](CRhinoDisplayPipeline& pipeline) { return read_drawn(pipeline, request, found, true, receiver); });
                });
            };
            const auto lent = borrowed(from.pipeline);
            return values::require_main_thread().and_then([&] { return lent ? drawing(*lent) : shown(); });
        },
        borrowed(source),
        borrowed(view),
        values::receiver_of(snapshots));
}

auto camera_distances(CRhinoDisplayPipeline& pipeline, ON_2iSize size) -> std::expected<std::vector<float>, values::Rhino_error> {
    const auto frame = pipeline.GetFrameSize();
    const auto measure = [&pipeline](Depth_area area, const ON_Xform& to_camera) {
        return area.samples(pipeline).transform([&](const ON_SimpleArray<float>& depths) {
            const auto distance = [&to_camera](float depth) {
                return hit(depth) ? static_cast<float>(-(to_camera * ON_3dPoint{0.0, 0.0, static_cast<double>(depth)}).z) : std::numeric_limits<float>::infinity();
            };
            return area.rows(depths) | std::views::join | std::views::transform(distance) | std::ranges::to<std::vector>();
        });
    };
    return values::require(frame.cx == size.cx && frame.cy == size.cy, values::Rhino_error::mismatched).and_then([&] {
        return values::build_from(measure, Depth_area::of(frame, full_region(frame)), buffer_projection(pipeline.VP()).and_then([](const ON_Viewport& camera) static {
            return projection_of(camera, ON::screen_cs, ON::camera_cs);
        }));
    });
}

// --- [VISIBILITY]

auto seen(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> places) -> std::vector<bool> {
    struct Probe {
        std::size_t place;
        ON_3dPoint at;
        ON_2iPoint pixel;
    };

    const auto frame = pipeline.GetFrameSize();
    const auto engine = borrowed(pipeline.Engine());
    const auto clipped = [&](const ON_3dPoint& placed) {
        return engine && engine->UseClipPlanes()
               && std::ranges::any_of(engine->ClippingPlanes(), [&](const ON_ClippingPlaneInfo& plane) { return plane.m_bEnabled && plane.m_plane_equation.ValueAt(placed) > 0.0; });
    };
    const auto placed = places | std::views::transform([model = pipeline.ModelTransform()](const ON_3dPoint& place) { return model * place; }) | std::ranges::to<std::vector>();
    auto shown = std::views::zip_transform([&](const ON_3dPoint& place, const ON_3dPoint& at) { return at.IsValid() && pipeline.IsVisible(place) && !clipped(at); }, places, placed)
                 | std::ranges::to<std::vector<bool>>();
    const auto occluded = [&](const ON_Viewport& camera, const ON_Xform& screen, const ON_Xform& world) -> std::expected<std::vector<std::size_t>, values::Rhino_error> {
        const auto probe = [&](std::size_t place) -> std::optional<Probe> {
            const ON_3dPoint at = screen * placed[place];
            return shown[place] && at.x >= 0.0 && at.x < frame.cx && at.y >= 0.0 && at.y < frame.cy
                       ? std::optional{Probe{.place = place, .at = placed[place], .pixel = {static_cast<int>(at.x), static_cast<int>(at.y)}}}
                       : std::nullopt;
        };
        const auto probes = std::views::indices(places.size()) | std::views::transform(probe) | std::views::join | std::ranges::to<std::vector>();
        const auto hidden = [&] {
            const auto [left, right] = std::ranges::minmax(probes | std::views::transform([](const Probe& held) static { return held.pixel.x; }));
            const auto [top, bottom] = std::ranges::minmax(probes | std::views::transform([](const Probe& held) static { return held.pixel.y; }));
            return Depth_area::of(frame, {.x = left, .y = top, .width = right - left + 1, .height = bottom - top + 1}).and_then([&](Depth_area area) {
                return area.samples(pipeline).transform([&](const ON_SimpleArray<float>& depths) {
                    const auto behind = [&](const Probe& held) {
                        const float depth = depths[(bottom - held.pixel.y) * area.region.width + held.pixel.x - left];
                        const ON_3dPoint nearest = world * ON_3dPoint{held.pixel.x + 0.5, held.pixel.y + 0.5, static_cast<double>(depth)};
                        double scale = 0.0;
                        return hit(depth) && camera.GetWorldToScreenScale(held.at, &scale) && scale > 0.0 && (nearest - held.at) * camera.CameraZ() > 1.0 / scale;
                    };
                    return probes | std::views::filter(behind) | std::views::transform(&Probe::place) | std::ranges::to<std::vector>();
                });
            });
        };
        return probes.empty() ? std::expected<std::vector<std::size_t>, values::Rhino_error>{} : hidden();
    };
    const auto found = pipeline.RequiresCompleteDraw() ? std::expected<std::vector<std::size_t>, values::Rhino_error>{} : buffer_projection(pipeline.VP()).and_then([&](const ON_Viewport& camera) {
        return projection_of(camera, ON::world_cs, ON::screen_cs).and_then([&](const ON_Xform& screen) {
            return projection_of(camera, ON::screen_cs, ON::world_cs).and_then([&](const ON_Xform& world) { return occluded(camera, screen, world); });
        });
    });
    std::ranges::for_each(found.value_or(std::vector<std::size_t>{}), [&](std::size_t place) { shown[place] = false; });
    return shown;
}

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool { return seen(pipeline, std::views::single(place)).front(); }

extern "C" rhino_status rhino_visible_points_read(CRhinoDisplayPipeline* pipeline, const rhino_point* points, bool* visible, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoDisplayPipeline& target) {
            return values::require_main_thread().and_then([&] {
                return values::build_from([&](const std::vector<ON_3dPoint>& places, std::span<bool> shown) { std::ranges::copy(seen(target, places), shown.begin()); },
                    values::elements_of(points, count).and_then([](std::span<const rhino_point> given) static { return traverse(given, values::point_of); }),
                    values::elements_of(visible, count));
            });
        },
        borrowed(pipeline));
}

// --- [SCENES]

namespace {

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

auto capture_geometry(const ON_DepthImage& image, const ON_Geometry& source, std::optional<const ON_MeshParameters&> stated) -> std::expected<rhino_depth_scene::Geometry, values::Rhino_error> {
    const auto parameters = stated.value_or(ON_MeshParameters::DefaultMesh);
    const auto mesh = [&image](std::optional<const ON_Mesh&> input) { return capture_meshes(image, std::views::single(input)); };
    const auto surface = [&](const ON_Surface& shape) {
        ON_Mesh generated;
        return mesh(borrowed<const ON_Mesh>(shape.CreateMesh(parameters, &generated)));
    };
    const auto point = [&image](const ON_3dPoint& at) { return rhino_depth_scene::Point{.location = at, .rows = rows_of(image, at)}; };
    const auto tessellate = [&stated](auto cached, auto generate) {
        return values::require(!stated, values::Rhino_error::declined).and_then(cached).or_else([&](values::Rhino_error) { return generate(); });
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
        .and_then([&] { return values::present(entry.geometry, values::Rhino_error::invalid); })
        .and_then([&](const ON_Geometry& source) { return capture_geometry(image, source, borrowed(entry.mesh_parameters)); })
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

extern "C" rhino_status rhino_depth_scene_create(const ON_Viewport* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_depth_region* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene) noexcept {
    return values::boundary(
        borrowed(scene),
        [=](const ON_Viewport& view) {
            return values::build_from(
                std::bind_front(capture_scene, width, height, std::cref(view)), values::elements_of(objects, object_count), values::elements_of(clipping, clipping_count).and_then(clipping_of));
        },
        borrowed(projection));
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
