#pragma once

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/lines.h"

#pragma METAL fp math_mode(relaxed)

namespace viewport {

enum class Surface_mark : uint { hatch, dots };

enum class Hatch_filter : uint { stroke, area };

static inline auto periodic_distance(const float level) -> float { return shading::periodic_distance(level); }

static inline auto line_coverage(const float distance, const float footprint, const float width) -> float { return shading::line_coverage(distance, footprint, width); }

static inline auto isoline(const float2 field, const float2 widths, const float index_step) -> float { return shading::isoline(field, widths, index_step); }

template <typename Plate>
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float aspect_floor, const Plate& plate) -> float {
    return shading::print_layers(paper, footprint, spacing, aspect_floor, plate);
}

static inline auto projected_paper(const float3 world, const float3 dx, const float3 dy, const metal::float2x2 turn, const uint axis) -> float4 {
    return shading::projected_paper(world, dx, dy, turn, axis);
}

template <typename Mark>
static inline auto projected_marks(const float3 normal, const float sharpness, const Mark& mark) -> float { return shading::projected_marks(normal, sharpness, mark); }

template <Hatch_filter Filter>
static inline auto hatched(const float4 paper, const float4 style, const float2 cross, const float tone, const float aspect_floor) -> float {
    return shading::hatched<Filter == Hatch_filter::area ? metal_hatch_filter_code_area : metal_hatch_filter_code_stroke>(paper, style, cross, tone, aspect_floor);
}

static inline auto dotted(const float4 paper, const float4 style, const float tone, const float aspect_floor) -> float { return shading::dotted(paper, style, tone, aspect_floor); }

template <Hatch_filter Filter, typename Light>
static inline auto surface_print(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const Light light,
    const bool has_normals,
    const Surface_mark mark,
    const float4 style,
    const float2 cross,
    const float4 paper_color,
    const float4 ink_color,
    const metal_print_projection projection) -> float4 {
    return shading::surface_print<Filter == Hatch_filter::area ? metal_hatch_filter_code_area : metal_hatch_filter_code_stroke>(
        positions, normals, p, light, has_normals, mark == Surface_mark::hatch ? metal_surface_mark_code_hatch : metal_surface_mark_code_dots, style, cross, paper_color, ink_color, projection);
}

template <typename Scalar, typename Ramp, typename Gap>
static inline auto isoline_band(const Scalar scalar, const Ramp ramp, const float4 style, const float2 range, const float origin, const float index_width, const float4 ink, const Gap gap) -> float4 {
    return shading::isoline_band(scalar, ramp, style, range, origin, index_width, ink, gap);
}

}
