#pragma once

#include "displays.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_supply_lanes = 32 };

typedef struct Display_phosphor {
    packed_float3 decay MEANING("Time in seconds each color takes to fall to 1/e");
    Display_primaries primaries;
} Display_phosphor;

typedef struct Display_magnet {
    packed_float2 center MEANING("Middle of the magnetized part of the mask in meters from the middle of the face");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which its pull falls to 1/e, 0 for a mask free of it");
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Colors the beams land beside their own at its middle, 1 the next one of the mask");
} Display_magnet;

typedef struct Display_tube {
    Display_screen screen;
    Display_phosphor phosphor;
    uint32_t lines MEANING("Lines the beam draws down the picture");
    uint32_t fields MEANING("Passes the beam takes over a picture, 2 where it is interlaced");
    packed_float2 overscan MEANING("Share of the face the beam sweeps past its edges, -1 collapsed to a line or a dot");
    packed_float2 spot MEANING("Diameter of the beam at 5% of its peak, in meters, for the faintest and for white light");
    packed_float2 red MEANING("Landing error of the red beam in meters at the middle of the face");
    packed_float2 blue MEANING("Landing error of the blue beam in meters at the middle of the face");
    Display_magnet magnet;
    float misconvergence PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Growth of those errors out to the corners") USUAL(0.0F, 8.0F);
    float backscatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that returns from the faceplate to the phosphor") USUAL(0.0F, 0.2F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the face scatters in front of the mask") USUAL(0.0F, 0.1F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of the picture under a white screen, as the supply gives way to the beam") USUAL(0.0F, 0.06F);
    float loosening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Growth of the spot with it") USUAL(0.0F, 0.8F);
    float supply_time PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time the supply takes to follow the beam, short enough to bend the sides beside a bright bar") USUAL(0.0005F, 0.1F);
} Display_tube;

static_assert(sizeof(Display_phosphor) == 44U && alignof(Display_phosphor) == 4U);
static_assert(sizeof(Display_magnet) == 16U && alignof(Display_magnet) == 4U);
static_assert(sizeof(Display_tube) == 852U && alignof(Display_tube) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [MASKS]

PRESET Display_layout display_layout_aperture_grille = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.125F, 0.5F}}}};

PRESET Display_layout display_layout_slot_mask = {
    .aspect = 0.5F, .triad = {1.0F / 6.0F, 0.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {1.0F / 12.0F, 0.25F}, .half_extent = {0.0645F, 0.215F}, .corner = 0.03F}}
};

PRESET Display_layout display_layout_dot_mask = {
    .aspect = 1.7320508F, .triad = {-0.5F, -1.7320508F / 6.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {0.5F, 1.7320508F / 6.0F}, .half_extent = {0.24F, 0.24F}, .corner = 0.24F}}
};

// --- [PHOSPHORS]

PRESET Display_phosphor display_phosphor_smpte_c = {
    .decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.63F, 0.34F}, .green = {0.31F, 0.595F}, .blue = {0.155F, 0.07F}, .white = {0.3127F, 0.329F}}
};
PRESET Display_phosphor display_phosphor_ebu = {.decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.64F, 0.33F}, .green = {0.29F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}}};
PRESET Display_phosphor display_phosphor_p22 = {.decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.625F, 0.34F}, .green = {0.28F, 0.605F}, .blue = {0.155F, 0.07F}, .white = {0.3127F, 0.329F}}};
PRESET Display_phosphor display_phosphor_p1 = {.decay = {0.0104F, 0.0104F, 0.0104F}, .primaries = {.white = {0.218F, 0.712F}}};
PRESET Display_phosphor display_phosphor_p3 = {.decay = {5.6e-3F, 5.6e-3F, 5.6e-3F}, .primaries = {.white = {0.523F, 0.469F}}};
PRESET Display_phosphor display_phosphor_p4 = {.decay = {8e-5F, 8e-5F, 8e-5F}, .primaries = {.white = {0.265F, 0.285F}}};
PRESET Display_phosphor display_phosphor_p39 = {.decay = {0.065F, 0.065F, 0.065F}, .primaries = {.white = {0.223F, 0.698F}}};

// --- [GLASS]

PRESET Display_glass display_glass_tinted = {.thickness = 0.012F, .index = 1.54F, .reflectance = 0.03F};
PRESET Display_glass display_glass_clear = {.thickness = 0.012F, .index = 1.54F, .reflectance = 0.07F};
PRESET Display_glass display_glass_etched = {.thickness = 0.009F, .index = 1.54F, .coating = 0.035F, .reflectance = 0.05F};

// --- [MACHINES]

PRESET Display_tube display_tube_pvm_20m4u = {
    .screen =
        {.face = {.size = {0.386F, 0.2895F}, .curvature = {1.11F, 0.0F}, .corner = 0.004F, .bezel = 0.02F, .frame = {0.03F, 0.03F, 0.032F}, .gloss = 0.06F, .glass = display_glass_tinted},
            .rate = 29.97F,
            .pitch = 3.1e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_smpte_c,
    .lines = 480U,
    .fields = 2U,
    .spot = {4.5e-4F, 9.5e-4F},
    .red = {2e-5F, 0.0F},
    .blue = {-2e-5F, 0.0F},
    .misconvergence = 3.0F,
    .backscatter = 0.03F,
    .haze = 0.02F,
    .swelling = 0.004F,
    .loosening = 0.05F,
    .supply_time = 0.004F
};

PRESET Display_tube display_tube_gdm_fw900 = {
    .screen =
        {.face = {.size = {0.4821F, 0.3082F}, .corner = 0.003F, .bezel = 0.015F, .frame = {0.12F, 0.12F, 0.13F}, .gloss = 0.05F, .glass = display_glass_tinted},
            .rate = 85.0F,
            .pitch = 2.5e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_p22,
    .lines = 1200U,
    .spot = {2.5e-4F, 3.8e-4F},
    .red = {1e-5F, 0.0F},
    .blue = {-1e-5F, 0.0F},
    .misconvergence = 4.0F,
    .backscatter = 0.02F,
    .haze = 0.012F,
    .swelling = 0.002F,
    .loosening = 0.03F,
    .supply_time = 0.004F
};

PRESET Display_tube display_tube_1084s = {
    .screen =
        {.face = {.size = {0.27F, 0.2F}, .curvature = {1.33F, 1.33F}, .corner = 0.012F, .bezel = 0.02F, .frame = {0.55F, 0.52F, 0.45F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.94F,
            .pitch = 8.4e-4F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_ebu,
    .lines = 240U,
    .spot = {5e-4F, 1.1e-3F},
    .red = {5e-5F, 3e-5F},
    .blue = {-5e-5F, -2e-5F},
    .misconvergence = 4.0F,
    .backscatter = 0.05F,
    .haze = 0.04F,
    .swelling = 0.02F,
    .loosening = 0.25F,
    .supply_time = 0.006F
};

PRESET Display_tube display_tube_ibm_5153 = {
    .screen =
        {.face = {.size = {0.245F, 0.18F}, .curvature = {1.67F, 1.67F}, .corner = 0.012F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.92F,
            .pitch = 4.3e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .lines = 200U,
    .spot = {4e-4F, 8e-4F},
    .red = {8e-5F, 5e-5F},
    .blue = {-7e-5F, -4e-5F},
    .misconvergence = 4.0F,
    .backscatter = 0.05F,
    .haze = 0.04F,
    .swelling = 0.02F,
    .loosening = 0.25F,
    .supply_time = 0.006F
};

PRESET Display_tube display_tube_television_27_inch = {
    .screen =
        {.face = {.size = {0.549F, 0.411F}, .curvature = {0.91F, 0.91F}, .corner = 0.025F, .bezel = 0.03F, .frame = {0.012F, 0.012F, 0.013F}, .gloss = 0.08F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 1.5e-3F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_p22,
    .lines = 480U,
    .fields = 2U,
    .spot = {7e-4F, 1.5e-3F},
    .red = {1e-4F, 1e-4F},
    .blue = {-8e-5F, -1e-4F},
    .misconvergence = 8.0F,
    .backscatter = 0.06F,
    .haze = 0.05F,
    .swelling = 0.035F,
    .loosening = 0.45F,
    .supply_time = 0.005F
};

PRESET Display_tube display_tube_delta_gun = {
    .screen =
        {.face = {.size = {0.404F, 0.303F}, .curvature = {1.54F, 1.54F}, .corner = 0.045F, .bezel = 0.03F, .frame = {0.08F, 0.045F, 0.025F}, .gloss = 0.06F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 6e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .lines = 480U,
    .fields = 2U,
    .spot = {7e-4F, 1.8e-3F},
    .red = {2.5e-4F, 1.5e-4F},
    .blue = {-2e-4F, -1.2e-4F},
    .misconvergence = 4.0F,
    .backscatter = 0.09F,
    .haze = 0.06F,
    .swelling = 0.05F,
    .loosening = 0.6F,
    .supply_time = 0.008F
};

PRESET Display_tube display_tube_macintosh = {
    .screen =
        {.face = {.size = {0.178F, 0.119F}, .curvature = {2.0F, 2.0F}, .corner = 0.006F, .bezel = 0.02F, .frame = {0.52F, 0.49F, 0.42F}, .gloss = 0.05F, .glass = display_glass_clear}, .rate = 60.15F},
    .phosphor = display_phosphor_p4,
    .lines = 342U,
    .spot = {3e-4F, 4.5e-4F},
    .backscatter = 0.05F,
    .haze = 0.03F,
    .swelling = 0.015F,
    .loosening = 0.2F,
    .supply_time = 0.004F
};

PRESET Display_tube display_tube_ibm_5151 = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 50.0F},
    .phosphor = display_phosphor_p39,
    .lines = 350U,
    .spot = {3e-4F, 5e-4F},
    .backscatter = 0.05F,
    .haze = 0.04F,
    .swelling = 0.02F,
    .loosening = 0.25F,
    .supply_time = 0.005F
};

PRESET Display_tube display_tube_amber_terminal = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.3F, 0.28F, 0.24F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 60.0F},
    .phosphor = display_phosphor_p3,
    .lines = 240U,
    .spot = {3.5e-4F, 6e-4F},
    .backscatter = 0.05F,
    .haze = 0.04F,
    .swelling = 0.025F,
    .loosening = 0.3F,
    .supply_time = 0.005F
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace display {

struct Beam {
    float3 energy;
    float3 radius;
};

template <uint Most, typename State, typename Step>
static inline auto fold_reached(const float2 reached, const float count, const State start, const Step step) -> State {
    const float2 ends = metal::clamp(float2(metal::floor(reached.x), metal::ceil(reached.y)), 0.0F, count);
    const float stride = metal::max(metal::ceil((ends.y - ends.x) / float(Most)), 1.0F);
    const auto stepped = [&](const uint index, const State held) { return step(held, ends.x + (float(index) + 0.5F) * stride, stride); };
    return fold(Steps<Most>(metal::ceil((ends.y - ends.x) / stride)), start, stepped);
}

// --- [RASTER]

template <typename Tube>
struct Raster {
    Tube tube;
    float2 load;

    auto swept() const -> float2 { return metal::max(1.0F + float2(tube->overscan) + tube->swelling * load, 1.0F / float(tube->lines)) * float2(tube->screen.face.size); }

    auto gathered() const -> float {
        const float2 gain = float2(tube->screen.face.size) / swept();
        return gain.x * gain.y;
    }

    auto spot(const float3 light) const -> float3 {
        constexpr float edge = 0.865F;
        return (1.0F + tube->loosening * load.x) * 0.5F / edge * metal::mix(float3(tube->spot[0]), float3(tube->spot[1]), metal::sqrt(metal::max(light, 0.0F)));
    }

    auto landing(const float2 point, const uint axis) const -> float3 {
        const float2 across = 2.0F * point / float2(tube->screen.face.size);
        return float3(tube->red[axis], 0.0F, tube->blue[axis]) * metal::fma(tube->misconvergence, 0.5F * metal::length_squared(across), 1.0F);
    }

    auto reach(const float3 error) const -> float {
        const float3 stray = metal::abs(error) + metal::max(spot(float3(0.0F)), spot(float3(1.0F)));
        return metal::max3(stray.x, stray.y, stray.z);
    }

    auto strayed(const float3 light, const float2 point) const -> float3 {
        const Display_magnet magnet = tube->magnet;
        const float2 away = (point - float2(magnet.center)) / metal::max(magnet.radius, FLT_EPSILON);
        const float share = magnet.shift * metal::exp(-metal::length_squared(away));
        return metal::mix(light, share < 0.0F ? light.gbr : light.brg, metal::min(metal::abs(share), 1.0F));
    }

    template <typename Read, typename Older, typename Masked>
    [[gnu::always_inline]] auto shown(const Display_view view, const Sight sight, const Read beam, const Older older, const float3 glow, const Masked mask) const -> float3 {
        const auto screen = &tube->screen;
        const float2 size = screen->face.size;
        const Footprint seen = sight.footprint(screen->face, view);
        const float height = metal::max(seen.extent.y, FLT_EPSILON * size.y);
        const float lines = float(tube->lines);
        const float fields = float(metal::max(tube->fields, 1U));
        const float pitch = swept().y / lines;
        const float limit = brightest(view);
        const float place = seen.center.y - 0.5F * (size.y - swept().y);
        const float3 error = landing(sight.point, 1U);
        const float around = metal::max(reach(error), pitch / limit) + height;
        const float3 drawn = fold_reached<64U>((place + float2(-around, around)) / pitch, lines, float3(0.0F), [&](const float3 held, const float line, const float count) {
            const Footprint at{float2(seen.center.x / size.x, line / lines), float2(seen.extent.x / size.x, 0.0F)};
            const float phase = (metal::fmod(metal::floor(line), fields) + at.center.y) / fields;
            const Beam landed = beam(at);
            const float3 decay = screen->rate * float3(tube->phosphor.decay);
            const float3 light = emitted(gathered() * landed.energy, gathered() * older(at, landed), decay, 0.0F, float3(phase), shutter(view, screen->rate, sight.down), limit);
            const float3 radius = metal::max(landed.radius, light * pitch / limit);
            const float3 width = metal::sqrt(radius * radius + height * height);
            const float3 away = metal::min(metal::abs(place - error - line * pitch) / width, 1.0F);
            return held + light * (count * pitch) * (1.0F + away * away * (2.0F * away - 3.0F)) / width;
        });
        const float3 struck = strayed(metal::mix(drawn, glow, tube->backscatter), sight.point);
        const float3 open = metal::max(mask.open().rgb, FLT_EPSILON);
        const float3 holes = mask(seen, float2(0.0F), [](const float4 passed, const Footprint) { return passed.rgb; }) / open;
        return colored(tube->phosphor.primaries, metal::mix(kept(struck, struck * metal::mix(holes, 1.0F, screen->leak), open, view), glow, tube->haze));
    }
};

template <typename Tube>
Raster(Tube, float2) -> Raster<Tube>;

}

#endif
