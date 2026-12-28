#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <vector>

#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hit;
struct List;
struct Scene;
struct Selection;

// --- [EVALUATIONS]

struct Aperture_batch {
    std::vector<rhino_display_aperture> rows;
    std::vector<rhino_display_aperture_vertex> vertices;
    rhino_pipeline_stage_flags stage;
    unsigned int channel;
};

// --- [PICKING]

struct Aperture_map {
    ON_Triangle device;
    std::array<ON_2dPoint, 3> source;
    std::array<double, 3> reciprocal_w;
    std::uint32_t primitive;

    auto at(ON_2dPoint local_device) const -> std::optional<ON_2dPoint>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto aperture_sample(const rhino_display_aperture& row, std::span<const rhino_display_aperture_vertex> polygon, ON_2dPoint pointer, const ON_Viewport& camera) -> std::optional<Hit>;

auto aperture_hit(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto aperture_admitted(List& list, const CRhinoViewport& viewport, std::uint32_t part) -> bool;

// --- [LISTS]

auto set_apertures(Scene& state,
    rhino_handle handle,
    std::uint64_t definition,
    CRhinoDisplayPipeline& pipeline,
    rhino_pipeline_stage_flags stage,
    std::span<const rhino_display_aperture> apertures,
    std::span<const rhino_display_aperture_vertex> vertices,
    Clock::time_point now) -> std::expected<void, values::Rhino_error>;

}
