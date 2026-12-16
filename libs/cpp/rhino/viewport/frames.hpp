#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <span>
#include <vector>

#include "rhino/values/errors.hpp"

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Depth_buffer : std::uint8_t { unchanged, clear_and_restore, clear_in_place };

// --- [MODELS] --------------------------------------------------------------------------

struct Frame_change {
    std::optional<const ON_Viewport&> projection{};
    std::optional<std::span<const std::reference_wrapper<const ON_Light>>> lights{};
    Depth_buffer depth{Depth_buffer::unchanged};
    bool saves_back_buffer{};
    std::optional<bool> writes_color{};
};

struct Pushed {
    std::optional<std::vector<ON_Light>> lights;
    bool projection{};
    bool depth{};
    bool back_buffer{};
    bool color_write{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto source_of(const CRhinoViewport& viewport [[clang::lifetimebound]]) -> const CRhinoViewport&;

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, values::Rhino_error>;

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, values::Rhino_error>;

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, values::Rhino_error>;

}
