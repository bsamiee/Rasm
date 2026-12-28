#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "halftones.h"
#include "processes.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "inks.h"
#include "plates.h"
#include "press.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Separation_table {
    separation_table_coarsest MEANING("Colors along a side of the first table. Each next one doubles its steps and starts from the last") = 3U,
    separation_table_side = 33U
} Separation_table;

typedef struct Halftone {
    metal_table_texture films MEANING("Tones of the plates over every color, 33 rows for each four plates, as `imaging_separation_table` solves them");
    metal_table_texture inks MEANING("Solved inks, as `imaging_ink_table` writes them");
    metal_table_texture thresholds MEANING("Screens of all plates one below another, as `imaging_screen_thresholds` writes them");
    packed_float2 corner MEANING("Place on the sheet of the picture's first corner, meters");
    Print_process process MEANING("The plates follow it");
} Halftone;

static_assert(sizeof(Halftone) == 32U + sizeof(Print_process) && alignof(Halftone) == 8U && sizeof(Halftone) % 16U == 0U && __builtin_offsetof(Halftone, process) == 32U);

#ifdef __METAL_VERSION__

struct Laid_inks {
    Printed_light light{1.0F, 0.0F, 0.0F};
    Wet_ink wet{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Table>
static inline auto separated(const float3 color, const Table films, const uint side, const uint group) -> float4 {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(side - 2U)));
    return tetrahedral(at - float3(low), [&](const uint3 step) { return films.read(uint2(low.x + step.x + side * (low.y + step.y), side * group + low.z + step.z)); });
}

static inline auto halftone_applied(const float4 color, const float2 point, const device Halftone& halftone) -> float4 {
    const device Print_process& process = halftone.process;
    const device Print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float2 place = point * texel + float2(halftone.corner);
    const uint chance = seeded(process.screen);
    const uint landing = seeded(process.registration);
    const auto struck = [&](const uint index, const float tone, const Laid_inks held) {
        const device Print_plate& plate = plates[index];
        const Print_screen screen = plate.screen;
        const float spread = plate.press.spread;
        const float2 at = registered(place, plate_register(plate, branch(landing, index)), plate.stretch);
        const float edge = exposed_edge(
            plate,
            halftone.thresholds,
            index,
            [&](const float2) { return tone; },
            at,
            texel,
            branch(chance, index),
            Screen_bend{float2(0.0F), metal::float2x2(0.0F), {}},
            process.separation.gain_compensation);
        const float share = screened_coverage(screen, edge, edge * texel - spread, spread, texel, texel);
        const float around = metal::mix(spread_tone(screen, area_tone(tone, plate.press.depth), spread), share, dot_contrast(screen, process.stock.scattering));
        const float laid = tone_film(tone, plate.press.depth);
        const float film = laid * held.wet.taken(plate);
        const auto over = [&] {
            return ink_over(held.light, solved_ink(halftone.inks, index), float2(share, share * film), float2(around, around * film), unresolved_contrast(screen, process.stock.scattering, texel));
        };
        return Laid_inks{share > 0.0F || around > 0.0F ? over() : held.light, held.wet.under(plate, share * laid)};
    };
    const auto grouped = [&](const uint group, const Laid_inks held) {
        const float4 tones = separated(color.rgb, halftone.films, separation_table_side, group);
        return fold(Steps<4U>(metal::subsat(process.count, 4U * group)), held, [&](const uint lane, const Laid_inks under) { return struck(4U * group + lane, tones[lane], under); });
    };
    const Printed_light light = fold(Steps<(plate_limit_count + 3U) / 4U>(print_groups(process)), Laid_inks{}, grouped).light;
    return float4(printed_reflectance(sheet_bands(process.stock), light).color(), color.a);
}

#endif
