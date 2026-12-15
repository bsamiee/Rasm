#include "rhino/viewport/depth/reads.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rasm_rhino_region region, std::span<float> pixels, std::optional<float&> nearest, std::optional<float&> farthest)
    -> std::expected<void, values::Rhino_error> {
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto width = static_cast<std::size_t>(region.width);
    const auto height = static_cast<std::size_t>(region.height);
    return values::require(region.width > 0 && region.height > 0 && region.x >= 0 && region.y >= 0 && frame_height <= frame.cy && std::int64_t{region.x} + region.width <= frame.cx
                               && std::int64_t{region.y} + region.height <= frame_height && width <= pixels.size() / height,
        values::Rhino_error::invalid)
        .and_then([&] {
            float low = 0.0F;
            float high = 0.0F;
            return values::require(
                pipeline.GetDepthBuffer(pixels.data(), region.x, frame_height - region.y - region.height, region.width, region.height, nearest ? &low : nullptr, farthest ? &high : nullptr),
                values::Rhino_error::declined)
                .transform([&] {
                    std::ranges::for_each(std::views::indices(height / 2U),
                        [&](std::size_t row) { const auto _ = std::ranges::swap_ranges(pixels.subspan(row * width, width), pixels.subspan((height - 1U - row) * width, width)); });
                    std::ranges::fill(nearest, low);
                    std::ranges::fill(farthest, high);
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest) noexcept {
    return values::boundary([pipeline, frame_height, region, pixels, count, nearest, farthest] {
        return values::build_from([frame_height, region, nearest, farthest](CRhinoDisplayPipeline& target,
                                      std::span<float> buffer) { return read_depth(target, frame_height, region, buffer, values::borrowed(nearest), values::borrowed(farthest)); },
            values::present(static_cast<CRhinoDisplayPipeline*>(pipeline), values::Rhino_error::invalid),
            values::elements_of(pixels, count));
    });
}

}
