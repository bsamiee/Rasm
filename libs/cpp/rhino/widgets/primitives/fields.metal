#include <metal_stdlib>

#include "surface_vertices.hpp"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto rhino_widget_surface_vertex(const uint index [[vertex_id]], constant rhino_widget_surface_vertex* const corners [[buffer(0)]]) -> Surface_fragment {
    const rhino_widget_surface_vertex corner = corners[index];
    return Surface_fragment{float4(corner.clip), float2(corner.plane)};
}
