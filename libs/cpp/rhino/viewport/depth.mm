#include "rhino/viewport/depth.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/pixels.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

auto depth_area(ON_2iSize frame, int frame_height, rhino_region region) -> std::expected<std::size_t, values::Rhino_error> {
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
    return values::build_from(std::forward<decltype(receive)>(receive), values::filled(transferred, values::Rhino_error::declined, [&](auto buffer) {
        return pipeline.GetDepthBuffer(buffer.data(), area.x, frame_height - area.y - area.height, area.width, area.height);
    }));
}

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rhino_region area, std::span<float> pixels, std::optional<float&> nearest, std::optional<float&> farthest)
    -> std::expected<void, values::Rhino_error> {
    return depth_area(pipeline.GetFrameSize(), frame_height, area).and_then([&](std::size_t count) {
        const auto width = static_cast<std::size_t>(area.width);
        return values::require(count <= pixels.size(), values::Rhino_error::invalid).and_then([&] {
            return with_depth(pipeline, frame_height, area, count, [&](std::span<const float> transferred) {
                std::ranges::for_each(std::views::indices(count / width),
                    [&](std::size_t row) { std::ranges::copy(transferred.subspan(count - (row + 1U) * width, width), pixels.subspan(row * width, width).begin()); });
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
    const Frame_pass pass{pipeline};
    const auto projection = pipeline.VP().ViewProjectionContentHash();
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto area = region.value_or(rhino_region{.x = 0, .y = 0, .width = frame.cx, .height = frame.cy});
    return values::build_from(
        [&](std::size_t count, const ON_Xform& inverse) {
            const auto transfer = [&](std::optional<const rhino_pixels&> picture) {
                return values::require(!picture || (picture->region.width == frame.cx && picture->region.height == frame.cy), values::Rhino_error::mismatched).and_then([&] {
                    return with_depth(pipeline, frame.cy, area, count, [&](std::span<const float> pixels) {
                        const auto size = pipeline.GetFrameSize();
                        return values::require(
                            !pipeline.RequiresCompleteDraw() && pass == Frame_pass{pipeline} && size.cx == frame.cx && size.cy == frame.cy && pipeline.VP().ViewProjectionContentHash() == projection,
                            values::Rhino_error::declined)
                            .transform([&] {
                                values::deliver(receiver,
                                    std::array{rhino_depth_frame{
                                        .pixel_to_world = std::bit_cast<rhino_xform>(inverse),
                                        .area = area,
                                        .frame_width = frame.cx,
                                        .frame_height = frame.cy,
                                        .bottom_up = pixels.data(),
                                        .color = picture ? &*picture : nullptr
                                    }});
                            });
                    });
                });
            };
            const auto colored = [&] {
                CRhinoDib picture;
                return values::require(pipeline.CopyBackBufferTo(picture), values::Rhino_error::declined).and_then([&] {
                    return values::read_dib_pixels(picture, transfer, rhino_pixel_format_bgra8);
                });
            };
            return color ? colored() : transfer(std::nullopt);
        },
        depth_area(frame, frame.cy, area),
        inverse_of(pipeline.VP(), frame));
}

auto frame_pipeline(CRhinoViewport& shown) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return pipeline_of(shown).and_then([&](CRhinoDisplayPipeline& pipeline) {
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
    return values::require(shown.ClientToScreenPort(at), values::Rhino_error::out_of_range).and_then([&] { return frame_pipeline(shown); }).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto frame = pipeline.GetFrameSize();
        const auto pixel = mapped_pixel(at, logical, frame);
        return values::present(pixel, values::Rhino_error::out_of_range).and_then([&](ON_2iPoint found) { return depth_at(pipeline, frame, found); });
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
            return values::require_main_thread().and_then([&viewport] { return viewport_of(viewport); }).and_then([&](CRhinoViewport& shown) {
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

}
