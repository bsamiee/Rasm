#pragma once

#include <rhinoSdkChannelAttributes.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "frames.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.hpp"

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Frame_pass {
    unsigned serial;
    unsigned started;
    int pass;
    int level;
    int eye;
    std::optional<unsigned> stage;
    CRhinoDisplayEngine* engine;

    explicit Frame_pass(CRhinoDisplayPipeline& pipeline)
        : serial{pipeline.RuntimeSerialNumber()},
          started{pipeline.m_nFrameStartTime},
          pass{pipeline.RenderPass()},
          level{pipeline.NestLevel()},
          eye{pipeline.ActiveStereoProjection()},
          stage{values::borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel)},
          engine{pipeline.Engine()} {}

    auto operator==(const Frame_pass&) const noexcept -> bool = default;
};

struct Offscreen_shot {
    const ON_Viewport& camera;
    const CDisplayPipelineAttributes& attributes;
    std::optional<const ObjectArray&> subjects{};
    std::span<const ON_PlaneEquation> sections{};
    std::optional<const ON_3dmView&> focus{};
    std::optional<const rhino_frame_mask&> mask{};
    bool conduits{};
    std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)> in_frame{};
    std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)> after_frame{};
};

class Offscreen {
public:
    auto draw(CRhinoDoc& document, const CRhinoViewport& source, const Offscreen_shot& shot) [[clang::lifetimebound]] -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error>;

private:
    CRhinoViewport target_{};
    CRhinoDib bitmap_{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VIEWS]

inline auto active_viewport_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<const CRhinoViewport&> {
    const auto* const detail = pipeline.InDetailViewDraw();
    return values::borrowed(detail != nullptr ? &detail->Viewport() : pipeline.GetRhinoVP());
}

inline auto screen_port_of(const ON_Viewport& viewport) -> std::optional<rhino_frame_screen_port> {
    rhino_frame_screen_port port{};
    return viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top, &port.near_depth, &port.far_depth) ? std::optional{port} : std::nullopt;
}

auto pass_of(const CRhinoDisplayPipeline& pipeline) -> rhino_frame_pass;

auto seen(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> places) -> std::vector<bool>;

auto seen(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& place) -> bool;

auto camera_distances(CRhinoDisplayPipeline& pipeline, ON_2iSize size) -> std::expected<std::vector<float>, values::Rhino_error>;

// --- [IMAGES]

auto drawable(ON_2iSize size) -> bool;

inline auto mapped_pixel(ON_2iPoint point, ON_2iSize logical, ON_2iSize frame) -> std::optional<ON_2iPoint> {
    const auto center = [](int coordinate, int source, int target) static { return static_cast<int>(((std::int64_t{coordinate} * 2 + 1) * target) / (std::int64_t{source} * 2)); };
    return point.x >= 0 && point.x < logical.cx && point.y >= 0 && point.y < logical.cy && frame.cx > 0 && frame.cy > 0
               ? std::optional{ON_2iPoint{center(point.x, logical.cx, frame.cx), center(point.y, logical.cy, frame.cy)}}
               : std::nullopt;
}

auto deliver_image(const CRhinoDib& image, const rhino_rows& receiver, std::optional<ON_2iSize> size = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error>;

}
