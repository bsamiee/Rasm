#pragma once

#include <stddef.h>
#include <stdint.h>

#include "clouds.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/weather.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum, enum_extensibility(closed))) effect_cloud_derived_flags : uint32_t {
    effect_cloud_derived_flags_none = 0U,
    effect_cloud_derived_flags_base MEANING("Where rising air turns to cloud, or where a layer is nearest to saturation") = 1U << 0U,
    effect_cloud_derived_flags_depth MEANING("Up to where a rising parcel is no warmer than the air around it, or where the moist layer ends") = 1U << 1U,
    effect_cloud_derived_flags_lean MEANING("Lean of updrafts, bend of streaks and slant of rain, from the change of wind with height") = 1U << 2U,
    effect_cloud_derived_flags_wind MEANING("Wind that carries the deck, as it blows in the middle of it") = 1U << 3U,
    effect_cloud_derived_flags_water MEANING("Water gained by the rise, and what the dry air beside takes up") = 1U << 4U,
    effect_cloud_derived_flags_ice MEANING("Heights at which drops start to freeze and the last has frozen") = 1U << 5U,
    effect_cloud_derived_flags_all = 63U
} effect_cloud_derived_flags;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("The deck the air of a sounding forms. Rows rise, and the first stands on the ground, from which a deck counts its heights. Only what derived names is worked out, so every other number stays "
        "the author's") effect_cloud_deck
effect_cloud_formed(const effect_cloud_deck* deck, const shading_weather_level* levels, size_t count, effect_cloud_derived_flags derived);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
