#pragma once

#include "displays.h"

#ifdef __METAL_VERSION__
#include "../../shading/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Display_panel {
    Display_screen screen;
    Display_primaries primaries;
    float emission PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of its own a lit cell shows, 0 for a panel lit by the room");
    float levels PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Steps each cell shows, 0 without limit");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from an even step to light");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Exponent of the cosine a cell dims by off axis");
    float wash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Contrast lost at a grazing view");
    uint32_t scan MEANING("Rows that share a driver and light in turn, 0 or 1 where every row holds its light");
    uint32_t reflective MEANING("1 where cells switch the room light that a reflector returns");
    packed_float3 reflector MEANING("Room light returned between cells, linear Rec.709");
    packed_float3 dye MEANING("Share of it a dark cell lets through, or an unlit emissive cell returns");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass between cells and reflector, across which cells cast shadows");
    float penumbra PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Radius of the light that casts them");
    float capsule PARAMETER(parameter_unit_meter, 0.0F, 1e-3F, "Diameter of ink capsules, whose outlines the cells take, 0 for sharp cells");
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of shade between capsules of a middle gray");
} Display_panel;

static_assert(sizeof(Display_panel) == 768U && alignof(Display_panel) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [LAYOUTS]

PRESET Display_layout display_layout_stripe = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.135F, 0.44F}}}};

PRESET Display_layout display_layout_light_emitting_diodes = {.aspect = 1.0F, .triad = {0.0F, 0.13F}, .count = 1U, .apertures = {{.center = {0.5F, 0.37F}, .half_extent = {0.1F, 0.045F}, .corner = 0.012F}}};

PRESET Display_layout display_layout_dots = {.aspect = 1.017F, .count = 1U, .apertures = {{.center = {0.5F, 0.5085F}, .half_extent = {0.455F, 0.455F}}}};

PRESET Display_layout display_layout_paper = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.5F, 0.5F}}}};

PRESET Display_layout display_layout_pentile_diamond = {.aspect = 1.0F, .count = 8U, .apertures = {
    {.center = {0.15F, 0.15F}, .half_extent = {0.098F, 0.098F}, .light = {1.0F, 0.0F, 0.0F}, .corner = 0.02F, .angle = 0.7853982F},
    {.center = {0.65F, 0.65F}, .half_extent = {0.098F, 0.098F}, .light = {1.0F, 0.0F, 0.0F}, .corner = 0.02F, .angle = 0.7853982F},
    {.center = {0.65F, 0.15F}, .half_extent = {0.105F, 0.105F}, .light = {0.0F, 0.0F, 1.0F}, .corner = 0.02F, .angle = 0.7853982F},
    {.center = {0.15F, 0.65F}, .half_extent = {0.105F, 0.105F}, .light = {0.0F, 0.0F, 1.0F}, .corner = 0.02F, .angle = 0.7853982F},
    {.center = {0.4F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F},
    {.center = {0.4F, 0.9F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F},
    {.center = {0.9F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F},
    {.center = {0.9F, 0.9F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F}}};

PRESET Display_layout display_layout_seven_segments = {.aspect = 1.4F, .slant = 0.17F, .indexed = 1U, .count = 8U, .apertures = {
    {.center = {0.5F, 0.22F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
    {.center = {0.735F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
    {.center = {0.735F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
    {.center = {0.5F, 1.18F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
    {.center = {0.265F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
    {.center = {0.265F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
    {.center = {0.5F, 0.7F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
    {.center = {0.9F, 1.19F}, .half_extent = {0.05F, 0.05F}, .corner = 0.05F}}};

PRESET Display_layout display_layout_fourteen_segments = {.aspect = 1.4F, .slant = 0.12F, .indexed = 1U, .count = 15U, .apertures = {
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
    {.center = {0.92F, 1.2F}, .half_extent = {0.045F, 0.045F}, .corner = 0.045F}}};

// --- [GLASS]

PRESET Display_glass display_glass_cover = {.index = 1.52F, .reflectance = 0.008F};
PRESET Display_glass display_glass_matte = {.index = 1.52F, .coating = 0.12F, .reflectance = 0.01F};

// --- [EMISSIVE]

PRESET Display_panel display_panel_desktop_lcd = {
    .screen = {.face = {.size = {0.5314F, 0.2989F}, .bezel = 0.012F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_matte}, .rate = 60.0F, .leak = 0.001F, .pitch = 2.768e-4F, .layout = display_layout_stripe},
    .primaries = display_primaries_rec709, .emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 1.5F, .wash = 0.25F};

PRESET Display_panel display_panel_iphone_4 = {
    .screen = {.face = {.size = {0.0499F, 0.0749F}, .bezel = 0.004F, .frame = {0.01F, 0.01F, 0.01F}, .gloss = 0.04F, .glass = display_glass_cover}, .rate = 60.0F, .leak = 0.001F, .pitch = 7.79e-5F, .layout = display_layout_stripe},
    .primaries = display_primaries_rec709, .emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 1.5F, .wash = 0.03F};

PRESET Display_panel display_panel_pixel_2 = {
    .screen = {.face = {.size = {0.0622F, 0.1106F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover}, .rate = 60.0F, .pitch = 1.152e-4F, .layout = display_layout_pentile_diamond},
    .primaries = display_primaries_p3, .emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 0.6F};

PRESET Display_panel display_panel_light_wall = {
    .screen = {.face = {.size = {1.28F, 0.72F}, .glass = {.index = 1.52F, .reflectance = 0.015F}}, .rate = 3840.0F, .pitch = 4e-3F, .layout = display_layout_light_emitting_diodes},
    .primaries = {.red = {0.7F, 0.299F}, .green = {0.172F, 0.746F}, .blue = {0.13F, 0.075F}, .white = {0.3127F, 0.329F}},
    .emission = 1.0F, .levels = 16384.0F, .gamma = 2.8F, .falloff = 1.2F, .scan = 16U, .reflector = {0.012F, 0.012F, 0.012F}, .dye = {4.0F, 4.0F, 4.0F}};

PRESET Display_panel display_panel_digits_red = {
    .screen = {.face = {.size = {0.0762F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover}, .rate = 60.0F, .pitch = 0.0127F, .layout = display_layout_seven_segments},
    .primaries = {.white = {0.697F, 0.303F}}, .emission = 1.0F, .falloff = 0.8F, .reflector = {0.01F, 0.008F, 0.008F}, .dye = {5.0F, 4.0F, 4.0F}};

PRESET Display_panel display_panel_fluorescent = {
    .screen = {.face = {.size = {0.08F, 0.007F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover}, .rate = 60.0F, .pitch = 5e-3F, .layout = display_layout_fourteen_segments},
    .primaries = {.white = {0.235F, 0.405F}}, .emission = 1.0F, .falloff = 0.3F, .reflector = {0.01F, 0.01F, 0.01F}, .dye = {12.0F, 13.0F, 12.0F}};

// --- [REFLECTIVE]

PRESET Display_panel display_panel_game_boy = {
    .screen = {.face = {.size = {0.047F, 0.043F}, .bezel = 0.006F, .frame = {0.19F, 0.2F, 0.22F}, .gloss = 0.02F, .glass = {.index = 1.52F}}, .rate = 59.73F, .leak = 0.1F, .pitch = 2.937e-4F, .layout = display_layout_dots},
    .levels = 4.0F, .gamma = 1.0F, .wash = 0.35F, .reflective = 1U, .reflector = {0.42F, 0.45F, 0.1F}, .dye = {0.05F, 0.11F, 0.07F}, .gap = 7e-4F, .penumbra = 0.12F};

PRESET Display_panel display_panel_calculator = {
    .screen = {.face = {.size = {0.0889F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = {.index = 1.52F}}, .leak = 0.03F, .pitch = 0.0127F, .layout = display_layout_seven_segments},
    .wash = 0.2F, .reflective = 1U, .reflector = {0.42F, 0.46F, 0.37F}, .dye = {0.03F, 0.035F, 0.03F}, .gap = 8e-4F, .penumbra = 0.1F};

PRESET Display_panel display_panel_carta = {
    .screen = {.face = {.size = {0.0908F, 0.1226F}, .bezel = 0.01F, .frame = {0.03F, 0.03F, 0.03F}, .gloss = 0.01F, .glass = {.index = 1.52F}}, .pitch = 8.47e-5F, .layout = display_layout_paper},
    .levels = 16.0F, .gamma = 2.0F, .reflective = 1U, .reflector = {0.44F, 0.445F, 0.42F}, .dye = {0.066F, 0.067F, 0.066F}, .capsule = 4e-5F, .speckle = 0.08F};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace display {

static inline auto quantized(const float3 light, const float levels, const float gamma) -> float3 {
    const float steps = levels - 1.0F;
    return levels > 1.0F ? metal::powr(metal::rint(metal::powr(metal::saturate(light), 1.0F / gamma) * steps) / steps, gamma) : light;
}

template <typename State>
static inline auto encapsulated(const float2 point, const float diameter, const float speckle, const State state) -> float3 {
    const float2 place = point / diameter;
    const int2 cell = int2(metal::floor(place));
    const float4 nearest = fold(Steps<9U>(), float4(0.0F, 0.0F, 0.0F, INFINITY), [&](const uint index, const float4 held) {
        const int2 at = cell + int2(int(index % 3U), int(index / 3U)) - 1;
        const float4 draws = unit_draws(int4(at, 0, 0), 0U);
        const float2 center = float2(at) + draws.xy;
        const float away = metal::distance_squared(place, center);
        return away < held.w ? float4(center, draws.z, away) : held;
    });
    const float3 shade = state(nearest.xy * diameter);
    return metal::saturate(shade + 4.0F * shade * (1.0F - shade) * speckle * normal_quantile(nearest.z));
}

template <typename Panel, typename Read>
static inline auto panel_light(const Panel panel, const Display_view view, const Sight sight, const float down, const Read read) -> float3 {
    const auto layout = &panel->screen.layout;
    const float pitch = panel->screen.pitch;
    const float leak = panel->screen.leak;
    const Footprint seen = sight.footprint(panel->screen.face, view);
    const float2 tile = float2(1.0F, layout->aspect) * pitch;
    const float4 open = openness(layout);
    const float upright = sight.upright();
    const float washed = panel->wash * (1.0F - upright * upright);
    const bool single = monochrome(panel->primaries);
    const auto state = [&](const float2 center, const float2 reach, const bool older) {
        const float3 drive = read(center, reach, older);
        return metal::mix(quantized(single ? float3(rec709_luma(drive)) : drive, panel->levels, panel->gamma), float3(0.5F), washed);
    };
    const auto spread = [&](const Footprint at, const auto light) {
        return metal::any(at.extent > tile) ? light(open, at.center, metal::max(at.extent, tile)) : arranged(layout, pitch, at, light);
    };
    const auto glowing = [&] {
        const float2 window = shutter(view, panel->screen.rate, down);
        const float rows = float(metal::max(panel->scan, 1U));
        const auto lit = [&](const float4 passed, const float2 center, const float2 reach) {
            const float3 now = state(center, reach, false);
            const float3 before = window.y > 0.0F ? state(center, reach, true) : now;
            return passed.rgb * emitted(now, before, float3(0.0F), 1.0F / rows, metal::fract(metal::floor(center.y / tile.y) / rows), window, INFINITY);
        };
        const float3 cells = spread(seen, lit);
        const float3 light = layout->indexed != 0U ? cells : kept(lit(float4(1.0F), seen.center, metal::max(seen.extent, tile)), cells / open.rgb, open.rgb, view);
        return panel->emission * metal::powr(upright, panel->falloff) * metal::max(basis(panel->primaries) * metal::mix(light, 1.0F, leak), 0.0F);
    };
    const auto lit_by_room = [&] {
        const auto shade = [&](const float4 passed, const float3 held) { return passed.w - (panel->reflective != 0U ? passed.rgb * metal::mix(held, 1.0F, leak) : float3(0.0F)); };
        const auto dark = [&](const float4 passed, const float2 center, const float2 reach) { return shade(passed, state(center, reach, false)); };
        const auto returned = [&](const float3 covered) { return 1.0F - covered * (1.0F - float3(panel->dye)); };
        const auto inked = [&] { return shade(float4(1.0F), encapsulated(seen.center, panel->capsule, panel->speckle, [&](const float2 at) { return state((metal::floor(at / tile) + 0.5F) * tile, tile, false); })); };
        const float grained = panel->capsule > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.5F, metal::max(seen.extent.x, seen.extent.y) / panel->capsule) : 0.0F;
        const float3 covered = metal::mix(grained < 1.0F ? spread(seen, dark) : float3(0.0F), grained > 0.0F ? inked() : float3(0.0F), grained);
        const auto shadowed = [&] {
            const float3 lamp = float3(view.lamp) * float3(1.0F, -1.0F, 1.0F);
            const float blur = 2.0F * panel->gap * metal::tan(panel->penumbra);
            return returned(spread({seen.center - panel->gap * lamp.xy / metal::max(lamp.z, FLT_EPSILON), metal::sqrt(seen.extent * seen.extent + blur * blur)}, dark));
        };
        return view.ambient * float3(panel->reflector) * returned(covered) * (panel->gap > 0.0F ? shadowed() : float3(1.0F));
    };
    return (panel->emission > 0.0F ? glowing() : float3(0.0F)) + (metal::any(float3(panel->reflector) > 0.0F) ? lit_by_room() : float3(0.0F));
}

}

#endif
