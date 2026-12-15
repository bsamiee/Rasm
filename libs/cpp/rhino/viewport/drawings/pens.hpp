#pragma once

#include <magic_enum/magic_enum.hpp>

#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <type_traits>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/viewport/drawings/paths.h"

extern "C" auto create_native_pen(std::int32_t color,
    std::int32_t halo,
    ON::LineCapStyle cap,
    ON::LineJoinStyle join,
    int pattern_count,
    const float* _Nullable pattern,
    float offset,
    float scale,
    bool by_segment,
    bool autoscale,
    bool world_lengths,
    int thickness_space,
    float thickness,
    float taper_position,
    float taper_thickness,
    float end_thickness,
    float halo_thickness) -> CRhinoDisplayPen* _Nonnull asm("_CRhinoDisplayPen_New");

extern "C" auto destroy_native_pen(CRhinoDisplayPen* _Nonnull pen) noexcept -> void asm("_CRhinoDisplayPen_Delete");

namespace rhino::viewport {

// --- [SERVICES] ------------------------------------------------------------------------

struct Release_pen {
    static auto operator()(CRhinoDisplayPen* _Nonnull pen) noexcept -> void { destroy_native_pen(pen); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto make_pen(const rasm_rhino_pen& pen) -> std::expected<std::unique_ptr<CRhinoDisplayPen, Release_pen>, values::Rhino_error> {
    const bool stated = std::in_range<int>(pen.pattern_count) && std::in_range<std::underlying_type_t<ON::LineCapStyle>>(pen.cap) && std::in_range<std::underlying_type_t<ON::LineJoinStyle>>(pen.join)
                        && magic_enum::enum_contains<ON::coordinate_system>(pen.thickness_space);
    return values::require(stated, values::Rhino_error::invalid).and_then([&pen] {
        return values::build_from(
            [&pen](std::span<const float> pattern, ON::LineCapStyle cap, ON::LineJoinStyle join) {
                return std::unique_ptr<CRhinoDisplayPen, Release_pen>{create_native_pen(std::bit_cast<std::int32_t>(pen.color.argb),
                    std::bit_cast<std::int32_t>(pen.halo.argb),
                    cap,
                    join,
                    static_cast<int>(pattern.size()),
                    pattern.empty() ? nullptr : pattern.data(),
                    pen.pattern_offset,
                    pen.pattern_scale,
                    pen.pattern_by_segment,
                    pen.pattern_autoscale,
                    pen.pattern_world_lengths,
                    static_cast<int>(pen.thickness_space),
                    pen.thickness,
                    pen.taper_position,
                    pen.taper_thickness,
                    pen.end_thickness,
                    pen.halo_thickness)};
            },
            values::elements_of(pen.pattern, pen.pattern_count),
            values::enumerator_of(static_cast<ON::LineCapStyle>(pen.cap)),
            values::enumerator_of(static_cast<ON::LineJoinStyle>(pen.join)));
    });
}

}
