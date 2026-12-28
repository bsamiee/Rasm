#pragma once

#import <Metal/Metal.h>

#include <array>
#include <cstdint>
#include <expected>
#include <map>
#include <memory>
#include <mutex>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "pixels.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/viewport/passes.hpp"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Appearance {
    std::array<std::uint32_t, rhino_shading_most_maps> channels;
    bool cut;
    bool translucent;
    bool finished;

    auto operator<=>(const Appearance&) const = default;
};

class Engine {
public:
    static auto open(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error>;

    auto device() const -> id<MTLDevice> _Nonnull { return pipelines_.device(); }

    auto schedule() -> graphics::scheduling::Schedule { return {*machine_, queue_, scheduling_pace_frame}; }

    auto raster(bool cut) const -> id<MTLRenderPipelineState> _Nonnull { return raster_[cut ? 1UZ : 0UZ]; }

    auto nearest() const -> id<MTLDepthStencilState> _Nonnull { return nearest_; }

    auto pipelines() -> viewport::Pass_pipelines& { return pipelines_; }

    auto stage(const Appearance& appearance) -> std::expected<viewport::Stage, values::Rhino_error>;

private:
    Engine(std::unique_ptr<graphics::scheduling::Machine> machine,
        id<MTL4CommandQueue> _Nonnull queue,
        id<MTLLibrary> _Nonnull library,
        std::array<id<MTLRenderPipelineState>, 2> raster,
        id<MTLDepthStencilState> _Nonnull nearest);

    std::unique_ptr<graphics::scheduling::Machine> machine_;
    id<MTL4CommandQueue> _Nonnull queue_;
    id<MTLLibrary> _Nonnull library_;
    std::array<id<MTLRenderPipelineState>, 2> raster_;
    id<MTLDepthStencilState> _Nonnull nearest_;
    viewport::Pass_pipelines pipelines_;
    id<MTLFunction> _Nullable place_;
    std::map<Appearance, id<MTLFunction>> fragments_{};
    std::mutex gate_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refusal_of(const graphics::scheduling::Failure& failure) -> values::Rhino_error;

}
