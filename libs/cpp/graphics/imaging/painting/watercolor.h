#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) Watercolor {
    float water PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Water laid with the paint, in depths of a usual wash") USUAL(0.3F, 1.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the water varies from place to place, whose fronts leave backruns") USUAL(0.0F, 0.8F);
    float wavelength PARAMETER(parameter_unit_pixel, 1.0F, INFINITY, "Distance between pools of the water");
    float staining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pigment the paper takes at once. The rest floats") USUAL(0.3F, 0.9F);
    float flow PARAMETER(parameter_unit_one, 0.0F, 0.25F, "Share of a difference in level that runs to each neighbor in one step") USUAL(0.1F, 0.25F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 0.25F, "Share of a difference in color that evens out in one step") USUAL(0.0F, 0.1F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the paper, in depths of a usual wash") USUAL(0.0F, 0.15F);
    float drying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water lost everywhere in one step") USUAL(0.002F, 0.02F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water lost besides where a wash ends, which draws pigment to a dark edge") USUAL(0.0F, 0.15F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the floating pigment that settles in one step") USUAL(0.005F, 0.05F);
    float granulation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which more settles in the valleys of the paper than on its peaks") USUAL(0.0F, 1.0F);
    float ending PARAMETER(parameter_unit_one, 0.01F, 16.0F, "Change of density between neighbors, as a share of their density, at which a wash ends") USUAL(0.1F, 0.5F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Density of the picture under which the paper stays dry") USUAL(0.02F, 0.1F);
    float paper_repeat MEANING("Times the paper repeats across the picture");
    float paper_angle MEANING("Turn of the paper in radians");
    uint32_t seed;
    packed_float3 paper_white MEANING("Linear reflectance of dry unpainted paper");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Scattering of the pigment at unit absorption density");
} Watercolor;

static_assert(sizeof(Watercolor) == 80U && alignof(Watercolor) == 4U);
