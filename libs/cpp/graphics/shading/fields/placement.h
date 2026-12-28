#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_basis : uint32_t {
    field_basis_site MEANING("Where the point lies in the work"),
    field_basis_stock MEANING("Where it lies in the body its piece was cut from, so a mark runs through a cut and turns with the piece"),
    field_basis_piece MEANING("From the middle of its piece, along the axes of the piece"),
    field_basis_frame MEANING("Share of the whole picture, view or tile, 0 at its top left corner and 1 at its far edges")
} field_basis;

typedef struct field_placement {
    field_basis basis;
    packed_float3 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place the field is laid at, in the lengths of its basis") SUBJECT(pattern);
    packed_float3 turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading in the plane, tilt out of it, then spin about its own axis") USUAL(-3.1415927F, 3.1415927F) SUBJECT(pattern);
#ifdef __METAL_VERSION__
    auto operator()(Field_site at) const -> Field_site;
#endif
} field_placement;

static_assert(sizeof(field_placement) == 28U && alignof(field_placement) == 4U && __builtin_offsetof(field_placement, turn) == 16U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto attitude_of(const float3 turn) -> float4 {
    const float3 half_turn = 0.5F * turn;
    const float2 tilt = bearing(half_turn.y);
    return float4(tilt.y * bearing(half_turn.x - half_turn.z), tilt.x * bearing(half_turn.x + half_turn.z).yx);
}

static inline auto place_duals(const Field_site at) -> Dual_vector<3, 2> {
    return Dual_vector<3, 2>::made([&](const int axis) { return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis])); });
}

inline auto field_placement::operator()(const Field_site at) const -> Field_site {
    const Field_site moved = with<&Field_site::point>(at, at.point - float3(origin));
    const auto turned = [&] {
        const float4 attitude = attitude_of(turn);
        const float4 back(-attitude.xyz, attitude.w);
        return with<&Field_site::point, &Field_site::dx, &Field_site::dy, &Field_site::period>(moved, rotated(back, moved.point), rotated(back, moved.dx), rotated(back, moved.dy), float3(0.0F));
    };
    return metal::any(float3(turn) != 0.0F) ? turned() : moved;
}

#endif
