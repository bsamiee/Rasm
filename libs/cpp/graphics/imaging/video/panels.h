#pragma once

#include "displays.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_subfield_limit = 12 };

typedef struct Display_backlight {
    uint32_t columns MEANING("Zones across that dim apart, 0 for a light that never dims");
    uint32_t rows MEANING("Zones down that dim apart");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of brightness over the face") USUAL(0.0F, 0.15F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the patches it varies by");
    float edge_glow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that leaks in at the edges of a dark picture against white") USUAL(0.0F, 0.03F);
    float edge_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which that glow falls to 1/e");
} Display_backlight;

typedef struct Display_projection {
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance from the lens to the wall, 0 for a panel looked at itself");
    packed_float2 aim MEANING("Turn of the projector away from square to the wall, about its upright and its level axis in radians");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost at the corners of the picture") USUAL(0.0F, 0.4F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Blur of the lens in widths of a cell") USUAL(0.0F, 4.0F);
    float fringe PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the red picture and shrinkage of the blue one") USUAL(-0.004F, 0.004F);
    packed_float3 wall MEANING("Color of the wall, linear Rec.709");
    float gain PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light the wall sends back against a matte white one");
} Display_projection;

typedef struct Display_panel {
    Display_screen screen;
    Display_primaries primaries;
    float emission PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of its own a lit cell shows, 0 for a panel lit by the room");
    packed_float2 core MEANING("Share of its light a lit cell gives from a bright middle, a die behind its lens, and the size of that middle over the cell");
    float levels PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Steps each cell shows, 0 without limit");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from an even step to light");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Exponent of the cosine a cell dims by off axis");
    float wash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Contrast lost at a grazing view");
    uint32_t subfields MEANING("Pulses of doubling length a cell gives its light in, as plasma and mirrors do, 0 for steady light");
    uint32_t sequence MEANING("Rounds of red, green and blue in one picture, as through a color wheel, 0 where all three shine together");
    float dither PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a step cells are switched by from picture to picture to reach levels between");
    float stuck PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of cells stuck dark or lit") USUAL(0.0F, 0.0001F);
    uint32_t scan MEANING("Rows that share a driver and light in turn, 0 or 1 where every row holds its light");
    uint32_t reflective MEANING("1 where cells switch the room light that a reflector returns");
    packed_float3 reflector MEANING("Room light returned between cells, linear Rec.709");
    packed_float3 dye MEANING("Share of it a dark cell lets through, or an unlit emissive cell returns");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass between cells and reflector, across which cells cast shadows");
    float penumbra PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Radius of the light that casts them");
    float capsule PARAMETER(parameter_unit_meter, 0.0F, 1e-3F, "Diameter of ink capsules, whose outlines the cells take, 0 for sharp cells");
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of shade between capsules of a middle gray");
    Display_backlight backlight;
    Display_response response MEANING("How fast its cells follow");
    Display_projection projection;
} Display_panel;

static_assert(sizeof(Display_backlight) == 24U && alignof(Display_backlight) == 4U);
static_assert(sizeof(Display_projection) == 40U && alignof(Display_projection) == 4U);
static_assert(sizeof(Display_panel) == 952U && alignof(Display_panel) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [LAYOUTS]

PRESET Display_layout display_layout_stripe = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.135F, 0.44F}}}};

PRESET Display_layout display_layout_light_emitting_diodes = {
    .aspect = 1.0F, .triad = {0.0F, 0.13F}, .count = 1U, .apertures = {{.center = {0.5F, 0.37F}, .half_extent = {0.1F, 0.045F}, .corner = 0.012F}}
};

PRESET Display_layout display_layout_dots = {.aspect = 1.017F, .count = 1U, .apertures = {{.center = {0.5F, 0.5085F}, .half_extent = {0.455F, 0.455F}}}};

PRESET Display_layout display_layout_ribs = {
    .aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.125F, 0.46F}, .corner = 0.02F}}
};

PRESET Display_layout display_layout_mirrors = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.47F, 0.47F}}}};

PRESET Display_layout display_layout_paper = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.5F, 0.5F}}}};

PRESET Display_layout display_layout_pentile_diamond = {
    .aspect = 1.0F,
    .staggered = 1U,
    .count = 4U,
    .apertures = {
        {.center = {0.15F, 0.15F}, .half_extent = {0.098F, 0.098F}, .light = {1.0F, 0.0F, 0.0F}, .corner = 0.02F, .angle = 0.7853982F},
        {.center = {0.65F, 0.15F}, .half_extent = {0.105F, 0.105F}, .light = {0.0F, 0.0F, 1.0F}, .corner = 0.02F, .angle = 0.7853982F},
        {.center = {0.4F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F},
        {.center = {0.9F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F}
    }
};

PRESET Display_layout display_layout_seven_segments = {
    .aspect = 1.4F,
    .slant = 0.17F,
    .indexed = 1U,
    .count = 8U,
    .apertures = {
        {.center = {0.5F, 0.22F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.735F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.735F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.5F, 1.18F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.265F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.265F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.5F, 0.7F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.9F, 1.19F}, .half_extent = {0.05F, 0.05F}, .corner = 0.05F}
    }
};

PRESET Display_layout display_layout_fourteen_segments = {
    .aspect = 1.4F,
    .slant = 0.12F,
    .indexed = 1U,
    .count = 15U,
    .apertures = {
        {.center = {0.5F, 0.2F}, .half_extent = {0.21F, 0.034F}, .corner = 0.01F},
        {.center = {0.755F, 0.45F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.755F, 0.95F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.5F, 1.2F}, .half_extent = {0.21F, 0.034F}, .corner = 0.01F},
        {.center = {0.245F, 0.95F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.245F, 0.45F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.385F, 0.7F}, .half_extent = {0.095F, 0.034F}, .corner = 0.01F},
        {.center = {0.615F, 0.7F}, .half_extent = {0.095F, 0.034F}, .corner = 0.01F},
        {.center = {0.5F, 0.45F}, .half_extent = {0.034F, 0.19F}, .corner = 0.01F},
        {.center = {0.5F, 0.95F}, .half_extent = {0.034F, 0.19F}, .corner = 0.01F},
        {.center = {0.375F, 0.45F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = -0.359F},
        {.center = {0.625F, 0.45F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = 0.359F},
        {.center = {0.375F, 0.95F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = 0.359F},
        {.center = {0.625F, 0.95F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = -0.359F},
        {.center = {0.92F, 1.2F}, .half_extent = {0.045F, 0.045F}, .corner = 0.045F}
    }
};

// --- [GLASS]

PRESET Display_glass display_glass_cover = {.index = 1.52F, .reflectance = 0.008F};
PRESET Display_glass display_glass_matte = {.index = 1.52F, .coating = 0.12F, .reflectance = 0.01F};

// --- [EMISSIVE]

PRESET Display_panel display_panel_desktop_lcd = {
    .screen =
        {.face = {.size = {0.5314F, 0.2989F}, .bezel = 0.012F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 2.768e-4F,
            .layout = display_layout_stripe},
    .primaries = display_primaries_rec709,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .falloff = 1.5F,
    .wash = 0.25F,
    .backlight = {.unevenness = 0.04F, .patch = 0.12F, .edge_glow = 0.006F, .edge_width = 0.02F},
    .response = {.rise = {0.004F, 0.004F, 0.004F}, .fall = {0.006F, 0.006F, 0.006F}, .overdrive = 0.2F}
};

PRESET Display_panel display_panel_iphone_4 = {
    .screen =
        {.face = {.size = {0.0499F, 0.0749F}, .bezel = 0.004F, .frame = {0.01F, 0.01F, 0.01F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 7.79e-5F,
            .layout = display_layout_stripe},
    .primaries = display_primaries_rec709,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .falloff = 1.5F,
    .wash = 0.03F,
    .response = {.rise = {0.009F, 0.009F, 0.009F}, .fall = {0.011F, 0.011F, 0.011F}}
};

PRESET Display_panel display_panel_pixel_2 = {
    .screen =
        {.face = {.size = {0.0622F, 0.1106F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 1.152e-4F,
            .layout = display_layout_pentile_diamond},
    .primaries = display_primaries_p3,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .falloff = 0.6F
};

PRESET Display_panel display_panel_light_wall = {
    .screen = {.face = {.size = {1.28F, 0.72F}, .glass = {.index = 1.52F, .reflectance = 0.015F}}, .rate = 3840.0F, .pitch = 4e-3F, .layout = display_layout_light_emitting_diodes},
    .primaries = {.red = {0.7F, 0.299F}, .green = {0.172F, 0.746F}, .blue = {0.13F, 0.075F}, .white = {0.3127F, 0.329F}},
    .emission = 1.0F,
    .core = {0.5F, 0.5F},
    .levels = 16384.0F,
    .gamma = 2.8F,
    .falloff = 1.2F,
    .scan = 16U,
    .reflector = {0.012F, 0.012F, 0.012F},
    .dye = {4.0F, 4.0F, 4.0F}
};

PRESET Display_panel display_panel_television_lcd = {
    .screen =
        {.face = {.size = {1.21F, 0.68F}, .bezel = 0.01F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.05F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.0004F,
            .pitch = 3.15e-4F,
            .layout = display_layout_stripe},
    .primaries = display_primaries_p3,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .falloff = 2.0F,
    .wash = 0.4F,
    .dither = 1.0F,
    .backlight = {.columns = 16U, .rows = 9U, .unevenness = 0.05F, .patch = 0.2F},
    .response = {.rise = {0.005F, 0.005F, 0.005F}, .fall = {0.008F, 0.008F, 0.008F}, .overdrive = 0.25F}
};

PRESET Display_panel display_panel_plasma = {
    .screen =
        {.face = {.size = {0.922F, 0.519F}, .bezel = 0.035F, .frame = {0.015F, 0.015F, 0.015F}, .gloss = 0.08F, .glass = {.thickness = 0.003F, .index = 1.52F, .reflectance = 0.03F}},
            .rate = 60.0F,
            .leak = 0.0006F,
            .pitch = 9.0e-4F,
            .life = {7.0F, 6.0F, 3.5F},
            .layout = display_layout_ribs},
    .primaries = display_primaries_rec709,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 1.0F,
    .falloff = 0.4F,
    .subfields = 10U,
    .dither = 1.0F
};

PRESET Display_panel display_panel_projector_mirrors = {
    .screen = {.face = {.size = {2.4F, 1.35F}}, .rate = 60.0F, .leak = 0.0012F, .pitch = 1.875e-3F, .layout = display_layout_mirrors},
    .primaries = display_primaries_rec709,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .sequence = 4U,
    .dither = 1.0F,
    .projection = {.distance = 3.2F, .falloff = 0.2F, .softness = 0.35F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET Display_panel display_panel_projector_crystals = {
    .screen =
        {.face = {.size = {2.0F, 1.5F}},
            .rate = 60.0F,
            .leak = 0.003F,
            .pitch = 1.953e-3F,
            .layout = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.42F, 0.42F}}}}},
    .primaries = display_primaries_rec709,
    .emission = 1.0F,
    .levels = 256.0F,
    .gamma = 2.2F,
    .projection = {.distance = 3.0F, .falloff = 0.3F, .softness = 0.5F, .fringe = 0.0012F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET Display_panel display_panel_digits_red = {
    .screen =
        {.face = {.size = {0.0762F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .primaries = {.white = {0.697F, 0.303F}},
    .emission = 1.0F,
    .falloff = 0.8F,
    .reflector = {0.01F, 0.008F, 0.008F},
    .dye = {5.0F, 4.0F, 4.0F}
};

PRESET Display_panel display_panel_fluorescent = {
    .screen =
        {.face = {.size = {0.08F, 0.007F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 5e-3F,
            .layout = display_layout_fourteen_segments},
    .primaries = {.white = {0.235F, 0.405F}},
    .emission = 1.0F,
    .falloff = 0.3F,
    .reflector = {0.01F, 0.01F, 0.01F},
    .dye = {12.0F, 13.0F, 12.0F}
};

// --- [REFLECTIVE]

PRESET Display_panel display_panel_game_boy = {
    .screen =
        {.face = {.size = {0.047F, 0.043F}, .bezel = 0.006F, .frame = {0.19F, 0.2F, 0.22F}, .gloss = 0.02F, .glass = {.index = 1.52F}},
            .rate = 59.73F,
            .leak = 0.1F,
            .pitch = 2.937e-4F,
            .layout = display_layout_dots},
    .levels = 4.0F,
    .gamma = 1.0F,
    .wash = 0.35F,
    .reflective = 1U,
    .reflector = {0.42F, 0.45F, 0.1F},
    .dye = {0.05F, 0.11F, 0.07F},
    .gap = 7e-4F,
    .penumbra = 0.12F,
    .response = {.rise = {0.05F, 0.05F, 0.05F}, .fall = {0.09F, 0.09F, 0.09F}}
};

PRESET Display_panel display_panel_calculator = {
    .screen =
        {.face = {.size = {0.0889F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = {.index = 1.52F}},
            .leak = 0.03F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .wash = 0.2F,
    .reflective = 1U,
    .reflector = {0.42F, 0.46F, 0.37F},
    .dye = {0.03F, 0.035F, 0.03F},
    .gap = 8e-4F,
    .penumbra = 0.1F
};

PRESET Display_panel display_panel_carta = {
    .screen = {.face = {.size = {0.0908F, 0.1226F}, .bezel = 0.01F, .frame = {0.03F, 0.03F, 0.03F}, .gloss = 0.01F, .glass = {.index = 1.52F}}, .pitch = 8.47e-5F, .layout = display_layout_paper},
    .levels = 16.0F,
    .gamma = 2.0F,
    .reflective = 1U,
    .reflector = {0.44F, 0.445F, 0.42F},
    .dye = {0.066F, 0.067F, 0.066F},
    .capsule = 4e-5F,
    .speckle = 0.08F,
    .response = {.rise = {0.12F, 0.12F, 0.12F}, .fall = {0.12F, 0.12F, 0.12F}, .residue = 0.03F}
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace display {

// --- [LEVELS]

static inline auto quantized(const float3 light, const float levels, const float gamma, const float shift = 0.0F) -> float3 {
    const float steps = levels - 1.0F;
    return levels > 1.0F ? metal::powr(metal::clamp(metal::rint(metal::powr(metal::saturate(light), 1.0F / gamma) * steps + shift), 0.0F, steps) / steps, gamma) : light;
}

static inline auto pulsed(const float3 now, const float3 prior, const uint subfields, const float2 window) -> float3 {
    constexpr float lit_share = 0.6F;
    const Steps<display_subfield_limit> pulses(subfields);
    const float whole = float((1U << pulses.count) - 1U);
    const uint3 lit = uint3(metal::rint(metal::saturate(now) * whole));
    const uint3 before = uint3(metal::rint(metal::saturate(prior) * whole));
    return fold(pulses, float3(0.0F), [&](const uint index, const float3 held) {
        const float share = float(1U << index) / whole;
        const float start = (1.0F - lit_share) * float(index + 1U) / float(pulses.count) + lit_share * (share - 1.0F / whole);
        const auto given = [&](const uint3 level) { return share * float3((level >> index) & 1U); };
        return held + emitted(given(lit), given(before), float3(0.0F), lit_share * share, float3(start), window, INFINITY);
    });
}

// --- [FACES]

template <typename Panel, typename Masked, typename Read, typename Zones>
[[gnu::always_inline]] static inline auto panel_light(const Panel panel, const Display_view view, const Sight sight, const Wall_face face, const Masked mask, const Read read, const Zones zones)
    -> float3 {
    const auto screen = &panel->screen;
    const bool indexed = screen->layout.indexed != 0U;
    const float2 size = screen->face.size;
    const float2 tile = float2(1.0F, screen->layout.aspect) * screen->pitch;
    const Footprint seen = sight.footprint(screen->face, view);
    const float upright = sight.upright();
    const float washed = panel->wash * (1.0F - upright * upright);
    const Display_backlight backlight = panel->backlight;
    const float zone = panel->emission > 0.0F ? zones(face.place(seen.center)) : 1.0F;
    const auto working = [&](const float3 drive, const Footprint cell) {
        const float4 draws = unit_draws(int4(int2(metal::floor(cell.center / tile)), int2(face.index)), branch(screen->wall.seed, 1U));
        const float2 share = metal::min(tile / cell.extent, 1.0F);
        return metal::mix(drive, float3(draws.w > 0.5F), share.x * share.y * float3(draws.xyz < panel->stuck));
    };
    const auto state = [&](const Footprint cell, const bool older) {
        const float3 given = read(cell, older);
        const float3 light = zone < 1.0F ? metal::min(given, zone) : given;
        const float3 drive = monochrome(panel->primaries) ? float3(luminance(light)) : light;
        const uint2 cycle = uint2(view.refresh, view.refresh >> 1U) & 1U;
        const float shift = panel->dither > 0.0F ? panel->dither * (bayer_threshold(uint2(int2(metal::floor(cell.center / tile))) + cycle, 1U) - 0.5F) : 0.0F;
        const float3 level = quantized(drive, panel->levels, panel->gamma, shift);
        return metal::mix(panel->stuck > 0.0F ? working(level, cell) : level, float3(0.5F), washed);
    };
    const auto glowing = [&] {
        const float2 window = shutter(view, screen->rate, sight.down);
        const float rows = float(metal::max(panel->scan, 1U));
        const float rounds = float(metal::max(panel->sequence, 1U));
        const float3 turn = panel->sequence > 0U ? float3(0.0F, 1.0F, 2.0F) / 3.0F : float3(0.0F);
        const auto lit = [&](const float4 passed, const Footprint cell) {
            const float3 now = state(cell, false);
            const float3 before = window.y > 0.0F ? state(cell, true) : now;
            const float phase = metal::fract(metal::floor(safe_div(cell.center.y, tile.y)) / rows);
            const auto pulses = [&] { return pulsed(now, before, panel->subfields, window); };
            const auto steady = [&] { return emitted(now, before, float3(0.0F), panel->sequence > 0U ? 1.0F / 3.0F : 1.0F / rows, turn + phase, window * rounds, INFINITY); };
            return passed.rgb * (panel->subfields > 0U && window.y > 0.0F ? pulses() : steady());
        };
        const float3 cells = mask(seen, panel->core, lit);
        const auto spread = [&] {
            const float3 open = metal::max(mask.open().rgb, FLT_EPSILON);
            return kept(lit(float4(1.0F), Footprint{seen.center, metal::max(seen.extent, tile)}), cells / open, open, view);
        };
        const float2 inset = metal::min(seen.center, size - seen.center);
        const float edge = backlight.edge_width > 0.0F ? backlight.edge_glow * metal::exp(-metal::max(metal::min(inset.x, inset.y), 0.0F) / backlight.edge_width) : 0.0F;
        const auto uneven = [&] { return 1.0F + backlight.unevenness * gradient_noise(seen.center / backlight.patch + 17.0F * float2(face.index), branch(screen->wall.seed, 2U)) / noise_deviation; };
        const float even = backlight.unevenness > 0.0F && backlight.patch > 0.0F ? metal::max(uneven(), 0.0F) : 1.0F;
        const float3 light = metal::mix(indexed ? cells : spread(), zone, screen->leak) + edge;
        return panel->emission * even * metal::powr(upright, panel->falloff) * colored(panel->primaries, light);
    };
    const auto returned = [&] {
        const auto shade = [&](const float4 passed, const float3 held) { return passed.w - (panel->reflective != 0U ? passed.rgb * metal::mix(held, 1.0F, screen->leak) : float3(0.0F)); };
        const auto dimmed = [&](const float3 covered) { return 1.0F - covered * (1.0F - float3(panel->dye)); };
        const auto celled = [&](const Footprint at) { return mask(at, float2(0.0F), [&](const float4 passed, const Footprint cell) { return shade(passed, state(cell, false)); }); };
        const auto inked = [&] {
            const auto capsule = Cells<>{{}, 1.0F, 0.0F}(placed(seen.center / panel->capsule));
            const float2 middle = seen.center + panel->capsule * capsule.first.from;
            const float3 tone = shade(float4(1.0F), state(Footprint{(metal::floor(middle / tile) + 0.5F) * tile, tile}, false));
            return metal::saturate(tone + 4.0F * tone * (1.0F - tone) * panel->speckle * normal_quantile(capsule.draws(0U).x));
        };
        const auto shadowed = [&] {
            const float3 toward = lamp(view);
            const float blur = 2.0F * panel->gap * metal::tan(panel->penumbra);
            return dimmed(celled({seen.center - panel->gap * toward.xy / metal::max(toward.z, FLT_EPSILON), metal::sqrt(seen.extent * seen.extent + blur * blur)}));
        };
        const float grained = panel->capsule > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.5F, metal::max(seen.extent.x, seen.extent.y) / panel->capsule) : 0.0F;
        const float3 covered = metal::mix(grained < 1.0F ? celled(seen) : float3(0.0F), grained > 0.0F ? inked() : float3(0.0F), grained);
        return view.ambient * float3(panel->reflector) * dimmed(covered) * (panel->gap > 0.0F ? shadowed() : float3(1.0F));
    };
    return (panel->emission > 0.0F ? glowing() : float3(0.0F)) + (metal::any(float3(panel->reflector) > 0.0F) ? returned() : float3(0.0F));
}

// --- [WALLS]

struct Beamed {
    Sight sight;
    float light;
};

static inline auto projected(const Display_projection projection, const Display_face face, const float pitch, const Sight seen) -> Beamed {
    const float2 turn = bearing(projection.aim[0]);
    const float2 nod = bearing(projection.aim[1]);
    const float3 forward(nod.x * turn.y, -nod.y, nod.x * turn.x);
    const float3 right(turn.x, 0.0F, -turn.y);
    const float3 below = metal::cross(forward, right);
    const float3 ray = float3(seen.point, 0.0F) - projection.distance * forward;
    const float depth = -metal::dot(ray, forward);
    const float far = metal::length(ray);
    const float scale = projection.distance / metal::max(depth, FLT_EPSILON);
    const float2 point = scale * float2(metal::dot(ray, right), metal::dot(ray, below));
    const float2 reach = 2.0F * point / float2(face.size);
    const float outside = metal::max(metal::abs(reach.x), metal::abs(reach.y));
    const float arriving = scale * scale * far * metal::max(-ray.z / far, 0.0F) / metal::max(depth, FLT_EPSILON) * (1.0F - 0.5F * projection.falloff * metal::min(metal::length_squared(reach), 2.0F));
    const float blur = metal::length(float2(scale * seen.blur, projection.softness * pitch));
    return {Sight{point, scale * seen.step, seen.toward, seen.normal, seen.down, blur}, depth > 0.0F && outside < 1.0F ? arriving : 0.0F};
}

// --- [VIEWS]

template <typename Panel, typename Masked, typename Read, typename Zones, typename Glow, typename Surface>
[[gnu::always_inline]] static inline auto panel_seen(
    const Panel panel, const Display_view view, const float2 pixel, const float2 output, const Masked mask, const Read read, const Zones zones, const Glow glow, const Surface surface) -> float4 {
    const Display_face face = panel->screen.face;
    const Display_wall wall = panel->screen.wall;
    const Display_projection projection = panel->projection;
    const float2 middle = 0.5F * float2(face.size);
    const auto lit = [&](const Sight sight, const Wall_face shown) {
        const auto registered = [&](const Footprint cell, const bool older) {
            const auto grown = [&](const float growth) { return read(shown, Footprint{(cell.center - middle) / (1.0F + growth) + middle, cell.extent}, older); };
            const float3 light = read(shown, cell, older);
            return projection.fringe != 0.0F ? float3(grown(projection.fringe).r, light.g, grown(-projection.fringe).b) : light;
        };
        return panel_light(panel, view, sight, shown, mask, registered, zones);
    };
    const auto direct = [&] {
        const auto behind = [&](const float2 point, const Wall_face shown) { return panel->screen.layout.indexed != 0U ? float3(0.0F) : glow(point, shown); };
        return viewed(face, wall, view, pixel, output, [&](const Sight sight, const Wall_face shown) { return float4(lit(sight, shown), 1.0F); }, behind);
    };
    const auto cast = [&] {
        const Sight seen = sighted(with<&Display_face::curvature>(face, packed_float2(0.0F)), face.size[1], view, float2(view.center), pixel, output);
        const Beamed beamed = projected(projection, face, panel->screen.pitch, seen);
        const float3 arriving = beamed.light > 0.0F ? beamed.light * lit(beamed.sight, wall_face(face, wall, uint2(0U))) : float3(0.0F);
        const float3 returned = float3(projection.wall) * surface(pixel / output) * (view.ambient + projection.gain * arriving);
        return metal::all(metal::isfinite(seen.point)) ? float4(metal::exp2(view.exposure) * returned, 1.0F) : float4(0.0F);
    };
    return projection.distance > 0.0F ? cast() : direct();
}

}

#endif
