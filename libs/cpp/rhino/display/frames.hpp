#pragma once

#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/status.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct RasmRhinoPriorFrame {
    CDisplayPipelineAttributes attributes;
    std::optional<std::vector<ON_Light>> lights;
    bool projection;
    bool depth;
};

namespace rasm::rhino::display {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> RasmRhinoFrame;

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline, std::optional<const ON_Viewport&> projection, std::optional<std::span<const ON_Light>> lights, bool clears_depth)
    -> std::expected<std::unique_ptr<RasmRhinoPriorFrame>, Refusal>;

auto pop(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> std::expected<void, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> void;

}
