#include "depth.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "captures.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.hpp"
#include "rhino/pixels.hpp"
#include "rhino/threads.hpp"
#include "views.hpp"

using data::outcomes::borrowed;
using data::outcomes::traverse;

namespace rhino::viewport {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_area {
    rhino_region region;
    int reference_height;

    auto width() const noexcept -> std::size_t { return static_cast<std::size_t>(region.width); }

    auto count() const noexcept -> std::size_t { return width() * static_cast<std::size_t>(region.height); }

    auto read(CRhinoDisplayPipeline& pipeline, std::span<float> into) const -> bool {
        return pipeline.GetDepthBuffer(into.data(), region.x, reference_height - region.y - region.height, region.width, region.height);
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

    static auto of(ON_2iSize frame, int reference_height, rhino_region requested) -> std::expected<Depth_area, values::Rhino_error> {
        return values::require(requested.width > 0 && requested.height > 0 && requested.x >= 0 && requested.y >= 0 && reference_height <= frame.cy
                                   && std::int64_t{requested.x} + requested.width <= frame.cx && std::int64_t{requested.y} + requested.height <= reference_height
                                   && std::in_range<int>(std::int64_t{requested.width} * requested.height),
            values::Rhino_error::invalid)
            .transform([=] { return Depth_area{.region = requested, .reference_height = reference_height}; });
    }
};

struct Depth_snapshot {
    rhino_depth_snapshot metadata;
    ON_SimpleArray<float> depths;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto pixel_region(ON_2iPoint pixel) noexcept -> rhino_region { return {.x = pixel.x, .y = pixel.y, .width = 1, .height = 1}; }

auto depth_at(CRhinoDisplayPipeline& pipeline, ON_2iSize frame, ON_2iPoint pixel) -> std::expected<float, values::Rhino_error> {
    return Depth_area::of(frame, frame.cy, pixel_region(pixel)).and_then([&](Depth_area area) {
        return values::filled(1.0F, values::Rhino_error::declined, [&](float& sample) { return area.read(pipeline, std::views::counted(&sample, 1)); });
    });
}

auto frame_pipeline(const CRhinoViewport& shown) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return pipeline_of(shown).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto active = active_viewport_of(pipeline);
        return values::require(active && &*active == &shown, values::Rhino_error::mismatched)
            .and_then([&] { return values::require(!pipeline.RequiresCompleteDraw(), values::Rhino_error::declined); })
            .transform([&] { return std::ref(pipeline); });
    });
}

// --- [SAMPLES]

auto read_depth(CRhinoDisplayPipeline& pipeline, Depth_area area, std::span<float> into, std::optional<float&> nearest, std::optional<float&> farthest) -> std::expected<void, values::Rhino_error> {
    const auto publish = [&](std::span<const float> buffer) {
        const auto copied = std::ranges::copy(area.rows(buffer) | std::views::join, into.begin());
        auto hits = into.first(static_cast<std::size_t>(copied.out - into.begin())) | std::views::filter(hit);
        const auto [low, high] = (nearest || farthest) && !hits.empty() ? std::ranges::minmax(hits) : std::ranges::min_max_result<float>{.min = 1.0F, .max = 0.0F};
        std::ranges::fill(nearest, low);
        std::ranges::fill(farthest, high);
    };
    return values::require(area.count() <= into.size(), values::Rhino_error::invalid).and_then([&] {
        std::array<float, 1> single{};
        return area.count() == single.size() ? values::require(area.read(pipeline, single), values::Rhino_error::declined).transform([&] { publish(single); })
                                             : area.samples(pipeline).transform(publish);
    });
}

auto client_hit(const CRhinoViewport& shown, rhino_screen_point client) -> std::expected<rhino_depth_hit, values::Rhino_error> {
    ON_2iPoint at{client.x, client.y};
    return values::require(shown.ClientToScreenPort(at), values::Rhino_error::out_of_range).and_then([&] { return frame_pipeline(shown); }).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto frame = pipeline.GetFrameSize();
        const auto& projection = pipeline.VP();
        const auto physical = screen_port_of(projection).and_then([&](const rhino_frame_screen_port& port) {
            return mapped_pixel(at, shown.VP().ScreenPortSize(), projection.ScreenPortSize()).transform([&](ON_2iPoint local) {
                return ON_2iPoint{std::min(port.left, port.right) + local.x, std::min(port.top, port.bottom) + local.y};
            });
        });
        return values::present(physical, values::Rhino_error::out_of_range).and_then([&](ON_2iPoint pixel) {
            const auto located = [pixel](float depth, const ON_Xform& to_world) {
                return rhino_depth_hit{.world = std::bit_cast<rhino_point>(to_world * ON_3dPoint{pixel.x + 0.5, pixel.y + 0.5, static_cast<double>(depth)}), .depth = depth, .reserved = 0U};
            };
            return values::build_from(
                located, depth_at(pipeline, frame, pixel), buffer_projection(projection).and_then([](const ON_Viewport& camera) static { return projection_of(camera, ON::screen_cs, ON::world_cs); }));
        });
    });
}

}

extern "C" rhino_status rhino_depth_read(void* pipeline, int32_t frame_height, rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest) noexcept {
    return values::boundary(
        [=](CRhinoDisplayPipeline& target) {
            return values::require_main_thread().and_then([&] {
                return values::build_from([&](Depth_area area, std::span<float> into) { return read_depth(target, area, into, borrowed(nearest), borrowed(farthest)); },
                    Depth_area::of(target.GetFrameSize(), frame_height, region),
                    values::elements_of(pixels, count));
            });
        },
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_depth_client_read(void* viewport, rhino_screen_point client, rhino_depth_hit* hit) noexcept {
    return values::boundary(
        borrowed(hit),
        [client](const CRhinoViewport& shown) { return values::require_main_thread().and_then([&] { return client_hit(shown, client); }); },
        borrowed(static_cast<const CRhinoViewport*>(viewport)));
}

// --- [SNAPSHOTS]

namespace {

auto full_region(ON_2iSize size) noexcept -> rhino_region { return {.x = 0, .y = 0, .width = size.cx, .height = size.cy}; }

auto read_snapshot(CRhinoDisplayPipeline& pipeline, std::uint32_t document, rhino_uuid viewport, const rhino_depth_view& request, std::optional<CRhinoDib&> color = std::nullopt)
    -> std::expected<Depth_snapshot, values::Rhino_error> {
    const bool captured = request.width != 0 || request.height != 0;
    const Frame_pass active{pipeline};
    const auto serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const auto& projection = pipeline.VP();
    const auto stamp = projection.ViewProjectionContentHash();
    auto pass = pass_of(pipeline);
    pass.viewport = viewport;
    const ON_2iSize frame{pass.frame_width, pass.frame_height};
    const auto area = borrowed(request.region).value_or(full_region(frame));
    const auto inverse = buffer_projection(projection).and_then([](const ON_Viewport& view) static { return projection_of(view, ON::screen_cs, ON::world_cs); });
    const auto ready = [&] {
        const auto now = pipeline.GetFrameSize();
        return (captured || !pipeline.RequiresCompleteDraw()) && active == Frame_pass{pipeline} && now.cx == frame.cx && now.cy == frame.cy
               && CRhinoDisplayPipeline::DrawFrameBufferSerialNumber() == serial && pipeline.VP().ViewProjectionContentHash() == stamp;
    };
    return values::require(!captured || (frame.cx == request.width && frame.cy == request.height), values::Rhino_error::mismatched).and_then([&] {
        return values::build_from(
            [&](Depth_area crop, const ON_Xform& pixel_to_world) {
                return crop.samples(pipeline).and_then([&](ON_SimpleArray<float> depths) {
                    return values::require((!color || pipeline.CopyBackBufferTo(*color)) && ready(), values::Rhino_error::declined).transform([&] {
                        return Depth_snapshot{
                            .metadata =
                                {.pixel_to_world = std::bit_cast<rhino_xform>(pixel_to_world),
                                    .area = area,
                                    .bottom_up = depths.Array(),
                                    .color = nullptr,
                                    .pass = pass,
                                    .serial = serial,
                                    .document = document},
                            .depths = std::move(depths)
                        };
                    });
                });
            },
            Depth_area::of(frame, frame.cy, area),
            inverse);
    });
}

auto deliver(const Depth_snapshot& snapshot, const CRhinoDib& color, const rhino_depth_view& request, auto&& receive) -> std::expected<void, values::Rhino_error> {
    auto data = snapshot.metadata;
    data.bottom_up = snapshot.depths.Array();
    const auto publish = [&](const rhino_pixels* _Nullable picture) {
        data.color = picture;
        return values::build_from([&] { std::invoke(receive, data); });
    };
    const auto transfer = [&](const rhino_pixels& picture) {
        const auto& frame = data.pass;
        const auto area = data.area;
        const auto cropped = [&] {
            const auto rows = static_cast<std::size_t>(area.height);
            const auto left = static_cast<std::size_t>(area.x) * picture.pixel_size;
            auto crop = picture;
            crop.region = area;
            const auto by_rows = [&] {
                const auto start = static_cast<std::size_t>(picture.bottom_up ? frame.frame_height - area.y - area.height : area.y);
                return values::pixel_buffer(picture).and_then([&](const values::Pixel_buffer& buffer) {
                    const auto& layout = buffer.bounds;
                    const auto view = buffer.bytes.subspan(start * layout.stride, (rows - 1UZ) * layout.stride + layout.row_bytes);
                    crop.data = view.data();
                    crop.length = view.size_bytes();
                    return publish(&crop);
                });
            };
            const auto by_columns = [&] {
                crop.stride = static_cast<std::size_t>(area.width) * picture.pixel_size;
                crop.length = rows * crop.stride;
                crop.bottom_up = false;
                std::vector<std::byte> storage(crop.length);
                crop.data = storage.data();
                return values::rows_of(picture).and_then([&](auto source) {
                    const auto window = source | std::views::drop(area.y) | std::views::take(area.height);
                    const auto end = std::ranges::fold_left(window, storage.begin(), [&](auto output, auto row) { return std::ranges::copy(row.subspan(left, crop.stride), output).out; });
                    crop.length = static_cast<std::size_t>(end - storage.begin());
                    return publish(&crop);
                });
            };
            return area.width == frame.frame_width ? by_rows() : by_columns();
        };
        return values::require(picture.region.width == frame.frame_width && picture.region.height == frame.frame_height, values::Rhino_error::mismatched).and_then([&] {
            return request.crops_color ? cropped() : publish(&picture);
        });
    };
    return request.color ? values::read_dib_pixels(color, rhino_pixel_format_bgra8, std::cref(transfer)) : publish(nullptr);
}

auto capture_snapshot(CRhinoDoc& doc, const CRhinoViewport& source, rhino_uuid viewport, const rhino_depth_view& request, const auto& receive) -> std::expected<void, values::Rhino_error> {
    const ON_2iSize size{request.width, request.height};
    const rhino_frame_screen_port port{.left = 0, .right = size.cx, .bottom = size.cy, .top = 0, .near_depth = 0, .far_depth = 1};
    return values::require(drawable(size), values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [&](const ON_Viewport& camera, const CDisplayPipelineAttributes& attributes) {
                Offscreen target;
                std::optional<Depth_snapshot> held;
                const auto take = [&](CRhinoDisplayPipeline& drawn) {
                    return read_snapshot(drawn, doc.RuntimeSerialNumber(), viewport, request).transform([&](Depth_snapshot sample) { held.emplace(std::move(sample)); });
                };
                return values::require(ON_UuidIsNil(attributes.RealtimeDisplayId()) && attributes.Id() != CRhinoDisplayAttrsMgr::RaytracedModeId(), values::Rhino_error::unsupported)
                    .and_then([&] { return target.draw(doc, source, {.camera = camera, .attributes = attributes, .in_frame = take}); })
                    .and_then([&](const CRhinoDib& picture) {
                        return held ? deliver(*held, picture, request, receive) : std::expected<void, values::Rhino_error>{std::unexpected{values::Rhino_error::missing}};
                    });
            },
            buffer_projection(source.VP(), port).and_then([&](ON_Viewport camera) {
                return values::require(camera.SetFrustumAspect(static_cast<double>(size.cx) / size.cy), values::Rhino_error::invalid).transform([&] { return camera; });
            }),
            pipeline_of(source).and_then([](const CRhinoDisplayPipeline& live) static { return values::present(live.DisplayAttrs(), values::Rhino_error::missing); }));
    });
}

auto view_snapshot(std::uint32_t document, rhino_uuid viewport, const rhino_depth_view& request, const auto& receive) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([&] { return values::document_of(document); }).and_then([&](CRhinoDoc& doc) {
        return viewport_in(doc, viewport).and_then([&](const CRhinoViewport& shown) {
            const auto live = [&] {
                return frame_pipeline(shown).and_then([&](CRhinoDisplayPipeline& pipeline) {
                    CRhinoDib color;
                    return read_snapshot(pipeline, document, viewport, request, request.color ? std::optional<CRhinoDib&>{color} : std::nullopt).and_then([&](const Depth_snapshot& snapshot) {
                        return deliver(snapshot, color, request, receive);
                    });
                });
            };
            return request.width == 0 && request.height == 0 ? live() : capture_snapshot(doc, shown, viewport, request, receive);
        });
    });
}

}

extern "C" rhino_status rhino_depth_view_sample(uint32_t document, rhino_uuid viewport, const rhino_depth_view* request, rhino_rows snapshots) noexcept {
    return values::boundary(
        [&](const rhino_depth_view& view, const rhino_rows& receiver) {
            return view_snapshot(document, viewport, view, [&](const rhino_depth_snapshot& frame) { values::deliver(receiver, std::views::single(frame)); });
        },
        borrowed(request),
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
        return values::build_from(measure, Depth_area::of(frame, frame.cy, full_region(frame)), buffer_projection(pipeline.VP()).and_then([](const ON_Viewport& camera) static {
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
            return Depth_area::of(frame, frame.cy, {.x = left, .y = top, .width = right - left + 1, .height = bottom - top + 1}).and_then([&](Depth_area area) {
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

extern "C" rhino_status rhino_visible_points_read(void* pipeline, const rhino_point* points, bool* visible, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoDisplayPipeline& target) {
            return values::require_main_thread().and_then([&] {
                return values::build_from([&](const std::vector<ON_3dPoint>& places, std::span<bool> shown) { std::ranges::copy(seen(target, places), shown.begin()); },
                    values::elements_of(points, count).and_then([](std::span<const rhino_point> given) static { return traverse(given, values::point_of); }),
                    values::elements_of(visible, count));
            });
        },
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

}
