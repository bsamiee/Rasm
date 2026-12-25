#pragma once

#include "../stage.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_undulation_count = 3, material_blow_generations = 2, material_stroke_generations = 3, material_spot_overlap = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_undulation {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of a wave along the lay over its width");
} material_undulation;

typedef struct material_blows {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Distance between blows") USUAL(0.0001F, 0.03F);
    float radius PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Radius of the round face that lands, a bead, a sand grain or a hammer") USUAL(0.00005F, 0.1F);
    float depth PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Deepest a blow sinks, its width following from the radius, negative raising domes") USUAL(0.0F, 0.001F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth that differs from blow to blow");
    float lean PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Steepest slope at which a blow lands") USUAL(0.0F, 0.03F);
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height over which the ridge between blows rounds off");
} material_blows;

typedef struct material_cut {
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Advance between passes of the edge, 0 cutting nothing") USUAL(0.00005F, 0.002F);
    float nose PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at the tip of the edge") USUAL(0.0F, 0.003F);
    float flank PARAMETER(parameter_unit_one, 0.001F, 100.0F, "Steepest slope the sides of the edge leave") USUAL(0.2F, 2.0F);
    float land PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height above the deepest cut at which the stock keeps its old face");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between 2 sets of passes, 0 cutting one");
    float runout PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Farthest one edge sits from the next in depth") USUAL(0.0F, 0.00001F);
    float chatter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the ripples a vibrating edge leaves along its path") USUAL(0.0F, 0.00001F);
    float chatter_wavelength PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the edge travels in one vibration") USUAL(0.0005F, 0.01F);
    float chatter_shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a vibration by which one pass lags the last, slanting the ripples") USUAL(0.05F, 0.4F);
    float burr PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the lip an edge turns up where its cut ends") USUAL(0.0F, 0.00003F);
    float burr_width PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Width of that lip");
} material_cut;

typedef struct material_lay {
    simd_float2 center MEANING("Middle of a round lay in meters");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes or of the feed");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the arcs a rotating cutter leaves, 0 stroking straight") USUAL(0.0F, 0.1F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius a round lay reaches, 0 laying strokes in one direction");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between spots, or between lanes of a cutter, 0 laying one") USUAL(0.0F, 0.1F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a spot lands from its place over the pitch, 0 set by a machine") USUAL(0.0F, 0.15F);
} material_lay;

typedef struct material_finish {
    material_undulation undulations[material_undulation_count];
    material_blows blows[material_blow_generations];
    material_cut cut;
    material_strands strokes[material_stroke_generations];
    material_lay lay;
    float pressure PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of the strokes' depth between bands") USUAL(0.0F, 1.0F);
    float band PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Width of a band pressed alike") USUAL(0.002F, 0.05F);
    float band_stretch PARAMETER(parameter_unit_one, 0.1F, 1000.0F, "Length of a band along the lay over its width") USUAL(5.0F, 100.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness inside the finest mark") USUAL(0.03F, 0.6F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of that roughness between patches") USUAL(0.0F, 0.5F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the finish leaves open, 0 smearing the grains under");
    uint32_t seed MEANING("Draw of the workpiece");
    STAGE
} material_finish;

// --- [PRESETS]

PRESET material_finish material_finish_mirror = {
    .undulations = {{.amplitude = 2.0e-5F, .wavelength = 0.05F, .stretch = 2.0F}, {.amplitude = 1.5e-6F, .wavelength = 0.005F, .stretch = 1.5F}},
    .strokes = {{.length = 0.012F, .length_spread = 1.5F, .width = 8.0e-6F, .width_spread = 1.0F, .depth = -8.0e-8F, .depth_spread = 1.5F, .curvature_spread = 40.0F, .orientation_spread = 3.1416F, .density = 0.005F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 1U}},
    .roughness = 0.055F, .mottle = 0.8F, .mottle_size = 0.03F, .haze = 0.02F, .haze_spread = 0.38F, .seed = 11U};

PRESET material_finish material_finish_rolled = {
    .undulations = {{.amplitude = 3.0e-4F, .wavelength = 0.45F, .stretch = 1.6F}, {.amplitude = 6.0e-6F, .wavelength = 0.03F, .stretch = 4.0F}, {.amplitude = 6.0e-7F, .wavelength = 0.003F, .stretch = 2.0F}},
    .strokes = {{.length = 0.15F, .length_spread = 1.0F, .width = 5.0e-5F, .width_spread = 1.0F, .depth = -4.8e-7F, .depth_spread = 1.0F, .orientation_spread = 0.002F, .density = 0.4F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.3F, .seed = 1U},
        {.length = 0.03F, .length_spread = 1.0F, .width = 1.5e-5F, .width_spread = 1.0F, .depth = -1.8e-7F, .depth_spread = 1.0F, .orientation_spread = 0.01F, .density = 1.5F, .taper = 0.8F, .displaced = 0.3F, .seed = 2U}},
    .pressure = 0.3F, .band = 0.012F, .band_stretch = 48.0F, .roughness = 0.18F, .mottle = 0.6F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.2F, .etch = 0.25F, .seed = 12U};

PRESET material_finish material_finish_satin = {
    .undulations = {{.amplitude = 5.0e-6F, .wavelength = 0.05F, .stretch = 3.0F}},
    .strokes = {{.length = 0.018F, .length_spread = 1.0F, .width = 1.3e-4F, .width_spread = 1.2F, .depth = -4.0e-6F, .depth_spread = 1.3F, .curvature_spread = 0.2F, .orientation_spread = 0.03F, .density = 0.12F, .density_spread = 1.5F, .taper = 0.8F, .displaced = 0.6F, .seed = 1U},
        {.length = 0.01F, .length_spread = 1.0F, .width = 2.2e-5F, .width_spread = 1.0F, .depth = -3.2e-7F, .depth_spread = 1.0F, .orientation_spread = 0.03F, .density = 0.8F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 2U},
        {.length = 0.005F, .length_spread = 1.0F, .width = 1.0e-5F, .width_spread = 0.8F, .depth = -1.4e-7F, .depth_spread = 1.0F, .orientation_spread = 0.05F, .density = 1.2F, .taper = 0.8F, .displaced = 0.5F, .seed = 3U}},
    .pressure = 0.12F, .band = 0.008F, .band_stretch = 48.0F, .roughness = 0.24F, .mottle = 0.1F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 13U};

PRESET material_finish material_finish_hairline = {
    .undulations = {{.amplitude = 5.0e-6F, .wavelength = 0.06F, .stretch = 4.0F}},
    .strokes = {{.length = 0.12F, .length_spread = 1.0F, .width = 1.8e-4F, .width_spread = 1.2F, .depth = -6.0e-6F, .depth_spread = 1.3F, .curvature_spread = 0.01F, .orientation_spread = 0.003F, .density = 0.14F, .density_spread = 1.5F, .taper = 0.7F, .displaced = 0.5F, .seed = 1U},
        {.length = 0.08F, .length_spread = 1.0F, .width = 3.5e-5F, .width_spread = 1.0F, .depth = -5.5e-7F, .depth_spread = 1.0F, .orientation_spread = 0.003F, .density = 0.8F, .density_spread = 1.0F, .taper = 0.7F, .displaced = 0.5F, .seed = 2U},
        {.length = 0.03F, .length_spread = 1.0F, .width = 1.4e-5F, .width_spread = 0.8F, .depth = -2.4e-7F, .depth_spread = 1.0F, .orientation_spread = 0.006F, .density = 1.2F, .taper = 0.7F, .displaced = 0.5F, .seed = 3U}},
    .pressure = 0.16F, .band = 0.006F, .band_stretch = 48.0F, .roughness = 0.22F, .mottle = 0.08F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 14U};

PRESET material_finish material_finish_radial = {
    .undulations = {{.amplitude = 5.0e-6F, .wavelength = 0.06F, .stretch = 1.0F}},
    .strokes = {{.length = 0.09F, .length_spread = 1.5F, .width = 1.0e-4F, .width_spread = 1.0F, .depth = -2.8e-6F, .depth_spread = 1.0F, .orientation_spread = 0.002F, .density = 0.15F, .density_spread = 1.5F, .taper = 0.6F, .displaced = 0.5F, .seed = 1U},
        {.length = 0.05F, .length_spread = 1.0F, .width = 3.5e-5F, .width_spread = 1.0F, .depth = -7.4e-7F, .depth_spread = 1.0F, .orientation_spread = 0.003F, .density = 0.8F, .density_spread = 1.0F, .taper = 0.6F, .displaced = 0.5F, .seed = 2U},
        {.length = 0.02F, .length_spread = 1.0F, .width = 1.4e-5F, .width_spread = 0.8F, .depth = -2.5e-7F, .depth_spread = 1.0F, .orientation_spread = 0.006F, .density = 1.2F, .taper = 0.6F, .displaced = 0.5F, .seed = 3U}},
    .lay = {.center = {0.15F, 0.15F}, .spot = 100.0F},
    .pressure = 0.6F, .band = 0.005F, .band_stretch = 48.0F, .roughness = 0.2F, .mottle = 0.08F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 15U};

PRESET material_finish material_finish_crosshatched = {
    .undulations = {{.amplitude = 8.0e-6F, .wavelength = 0.05F, .stretch = 1.0F}},
    .strokes = {{.length = 0.035F, .length_spread = 1.2F, .width = 1.6e-4F, .width_spread = 1.0F, .depth = -4e-6F, .depth_spread = 1.0F, .curvature_spread = 0.3F, .orientation_spread = 0.02F, .crossing = 1.5708F, .density = 0.16F, .density_spread = 2.0F, .taper = 0.7F, .displaced = 0.7F, .seed = 1U},
        {.length = 0.025F, .length_spread = 1.0F, .width = 5.0e-5F, .width_spread = 1.0F, .depth = -9e-7F, .depth_spread = 1.0F, .orientation_spread = 0.03F, .crossing = 1.5708F, .density = 0.8F, .density_spread = 1.5F, .taper = 0.7F, .displaced = 0.6F, .seed = 2U},
        {.length = 0.01F, .length_spread = 1.0F, .width = 1.6e-5F, .width_spread = 1.0F, .depth = -2e-7F, .depth_spread = 1.0F, .orientation_spread = 0.05F, .crossing = 1.5708F, .density = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 3U}},
    .roughness = 0.2F, .mottle = 0.5F, .mottle_size = 0.05F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 16U};

PRESET material_finish material_finish_angel_hair = {
    .undulations = {{.amplitude = 6.0e-6F, .wavelength = 0.05F, .stretch = 1.0F}},
    .strokes = {{.length = 0.02F, .length_spread = 1.0F, .width = 7.0e-5F, .width_spread = 1.0F, .depth = -2.4e-6F, .depth_spread = 1.0F, .curvature = 15.0F, .curvature_spread = 45.0F, .orientation_spread = 3.1416F, .density = 0.12F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.6F, .seed = 1U},
        {.length = 0.008F, .length_spread = 1.0F, .width = 2.5e-5F, .width_spread = 1.0F, .depth = -7.2e-7F, .depth_spread = 1.0F, .curvature = 20.0F, .curvature_spread = 80.0F, .orientation_spread = 3.1416F, .density = 0.6F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 2U}},
    .roughness = 0.24F, .mottle = 0.4F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 17U};

PRESET material_finish material_finish_blasted = {
    .undulations = {{.amplitude = 1.5e-5F, .wavelength = 0.05F, .stretch = 1.0F}},
    .blows = {{.pitch = 5.0e-4F, .radius = 0.0011F, .depth = 2.6e-5F, .spread = 0.8F, .lean = 0.03F, .softness = 2.5e-6F}, {.pitch = 4.5e-5F, .radius = 9.0e-5F, .depth = 3.0e-6F, .spread = 0.6F, .softness = 4.0e-7F}},
    .roughness = 0.28F, .mottle = 0.24F, .mottle_size = 0.03F, .haze = 0.15F, .haze_spread = 0.3F, .etch = 0.15F, .seed = 18U};

PRESET material_finish material_finish_cast = {
    .undulations = {{.amplitude = 1.5e-4F, .wavelength = 0.03F, .stretch = 1.0F}, {.amplitude = 4.0e-5F, .wavelength = 0.007F, .stretch = 1.0F}, {.amplitude = 2.0e-5F, .wavelength = 0.0022F, .stretch = 1.0F}},
    .blows = {{.pitch = 4.0e-4F, .radius = 5.0e-4F, .depth = 3.2e-5F, .spread = 0.9F, .lean = 0.1F, .softness = 9.0e-6F}, {.pitch = 0.0065F, .radius = 7.0e-4F, .depth = 2.6e-4F, .spread = 1.0F, .lean = 0.35F, .softness = 3.0e-5F}},
    .roughness = 0.32F, .mottle = 0.7F, .mottle_size = 0.02F, .haze = 0.2F, .haze_spread = 0.35F, .etch = 0.8F, .seed = 19U};

PRESET material_finish material_finish_hammered = {
    .undulations = {{.amplitude = 2.5e-4F, .wavelength = 0.09F, .stretch = 1.0F}},
    .blows = {{.pitch = 0.0125F, .radius = 0.055F, .depth = 9.0e-4F, .spread = 0.55F, .lean = 0.02F, .softness = 2.0e-5F}, {.pitch = 0.0016F, .radius = 0.02F, .depth = 8.0e-6F, .spread = 0.9F, .softness = 1.0e-6F}},
    .strokes = {{.length = 0.006F, .length_spread = 1.0F, .width = 2.0e-5F, .width_spread = 1.0F, .depth = -4.0e-7F, .depth_spread = 1.0F, .curvature_spread = 60.0F, .orientation_spread = 3.1416F, .density = 0.15F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 1U}},
    .roughness = 0.14F, .mottle = 0.7F, .mottle_size = 0.02F, .haze = 0.08F, .haze_spread = 0.25F, .seed = 20U};

PRESET material_finish material_finish_milled = {
    .cut = {.feed = 8.0e-4F, .nose = 0.006F, .flank = 0.7F, .runout = 5.0e-6F, .chatter = 2.5e-6F, .chatter_wavelength = 0.0035F, .chatter_shift = 0.2F, .burr = 2.0e-6F, .burr_width = 6.0e-5F},
    .strokes = {{.length = 0.02F, .length_spread = 1.0F, .width = 5.0e-5F, .width_spread = 1.0F, .depth = -1.2e-6F, .depth_spread = 1.0F, .orientation_spread = 0.002F, .density = 0.4F, .density_spread = 1.5F, .taper = 0.7F, .displaced = 0.5F, .seed = 1U}},
    .lay = {.sweep = 0.04F, .pitch = 0.058F},
    .pressure = 0.4F, .band = 0.01F, .band_stretch = 48.0F, .roughness = 0.16F, .mottle = 0.2F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 21U};

PRESET material_finish material_finish_knurled = {
    .undulations = {{.amplitude = 1.0e-5F, .wavelength = 0.02F, .stretch = 1.0F}},
    .cut = {.feed = 0.0016F, .nose = 8.0e-5F, .flank = 1.0F, .land = 6.0e-4F, .crossing = 1.0472F, .runout = 2.0e-5F, .burr = 2.0e-5F, .burr_width = 7.0e-5F},
    .strokes = {{.length = 0.004F, .length_spread = 1.0F, .width = 3.0e-5F, .width_spread = 1.0F, .depth = -1.0e-6F, .depth_spread = 1.0F, .orientation_spread = 0.05F, .density = 0.4F, .taper = 0.8F, .displaced = 0.5F, .seed = 1U}},
    .roughness = 0.24F, .mottle = 0.4F, .mottle_size = 0.01F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 22U};

PRESET material_finish material_finish_engine_turned = {
    .undulations = {{.amplitude = 5.0e-6F, .wavelength = 0.05F, .stretch = 1.0F}},
    .strokes = {{.length = 0.02F, .length_spread = 1.0F, .width = 1.2e-4F, .width_spread = 1.0F, .depth = -3.3e-6F, .depth_spread = 1.0F, .orientation_spread = 0.002F, .density = 0.3F, .density_spread = 1.0F, .taper = 0.5F, .displaced = 0.6F, .seed = 1U},
        {.length = 0.012F, .length_spread = 1.0F, .width = 3.0e-5F, .width_spread = 1.0F, .depth = -7.8e-7F, .depth_spread = 1.0F, .orientation_spread = 0.004F, .density = 1.2F, .density_spread = 0.5F, .taper = 0.5F, .displaced = 0.5F, .seed = 2U}},
    .lay = {.spot = 0.0095F, .pitch = 0.0125F, .wander = 0.03F},
    .roughness = 0.18F, .mottle = 0.3F, .mottle_size = 0.03F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 23U};

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

struct Tooled_relief {
    Dual<2> height;
    float3 spread;

    friend auto operator+(const Tooled_relief a, const Tooled_relief b) -> Tooled_relief { return {a.height + b.height, a.spread + b.spread}; }
};

struct Tool_path {
    Strand_guide guide;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual<2> along = lay.along / (wavelength * stretch);
    const Dual<2> across = lay.across / wavelength;
    const float4 noise = gradient_noise_slope(float2(along.value, across.value), field);
    return Dual<2>(noise.w, noise.x * along.slope + noise.y * across.slope) * noise_visibility(metal::length(across.slope));
}

static inline auto tool_path(const material_lay lay, const Surface_location at, const uint field) -> Tool_path {
    const auto spotted = [&]() -> Tool_path {
        const float2 origin = metal::floor((at.point.xy - lay.center) / lay.pitch);
        const float radius = metal::min(lay.spot, float(material_spot_overlap) * lay.pitch);
        constexpr uint widest = 2U * (material_spot_overlap + 1U) + 1U;
        const uint side = 2U * Steps<material_spot_overlap + 1>(metal::ceil(radius / lay.pitch + lay.wander)).count + 1U;
        const auto key = [&](const float2 cell) { return pcg(uint3(as_type<uint2>(int2(cell)), field)); };
        const auto middle = [&](const float2 cell) { return lay.center + lay.pitch * (cell + 0.5F + lay.wander * (2.0F * unit_draws(key(cell)).yz - 1.0F)); };
        const float2 top = fold(Steps<widest * widest>(side * side), float2(-INFINITY), [&](const uint index, const float2 held) {
            const float2 cell = origin + float2(index % side, index / side) - float(side / 2U);
            const bool later = cell.y > held.y || (cell.y == held.y && cell.x > held.x);
            return later && metal::distance(at.point.xy, middle(cell)) < radius ? cell : held;
        });
        const float2 cell = metal::isfinite(top.x) ? top : origin;
        return {round_guide(at, middle(cell)), key(cell).x};
    };
    const auto laned = [&]() -> Tool_path {
        const Strand_guide path = straight_guide(at, lay.angle);
        const float lane = lay.pitch > 0.0F ? metal::floor(path.across.value / lay.pitch) : 0.0F;
        const uint key = branch(field, as_type<uint>(int(lane)));
        const float2 shift(lay.sweep * unit_draws(pcg(uint3(key, 0U, 0U))).x, lay.pitch * (lane + 0.5F));
        const float2 heading = bearing(lay.angle);
        const float3 moved = at.point - float3(shift.x * heading + shift.y * float2(-heading.y, heading.x), 0.0F);
        return {swept_guide(Surface_location{moved, at.dx, at.dy}, lay.angle, lay.sweep), key};
    };
    return lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : Tool_path{round_guide(at, lay.center), field}) : lay.sweep > 0.0F ? laned() : Tool_path{straight_guide(at, lay.angle), field};
}

// --- [TOOLS]

static inline auto struck(const material_blows blow, const Surface_location at, const uint field) -> Tooled_relief {
    const float pixel = at.footprint();
    const float deep = metal::abs(blow.depth);
    const float crowd = math_tau * blow.radius * deep * (1.0F - 0.5F * blow.spread) / (blow.pitch * blow.pitch);
    const float power = blow.pitch * blow.pitch * M_1_PI_F * (1.0F - metal::exp(-crowd) * (1.0F + crowd)) / (blow.radius * blow.radius);
    const float visible = noise_visibility(1.5F * pixel / blow.pitch);
    const auto dished = [&]() -> Dual<2> {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
        const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
        const float2 cell = metal::floor(at.point.xy / blow.pitch);
        const auto blow_at = [&](const uint index) -> Dual<2> {
            const float2 site = cell + float2(index % 3U, index / 3U) - 1.0F;
            const auto draws = paired_draws(hashed(int4(int2(site), 0, 0), field));
            const float4 draw = draws[0];
            const Dual<2> u = x - blow.pitch * (site.x + draw.x);
            const Dual<2> v = y - blow.pitch * (site.y + draw.y);
            const float2 lean = blow.lean * metal::sqrt(draws[1].x) * bearing(math_tau * draw.w);
            return (u * u + v * v) * (0.5F / blow.radius) + u * lean.x + v * lean.y - deep * (1.0F - blow.spread * draw.z);
        };
        const Dual<2> lowest = fold(Steps<9>(), Dual<2>(0.0F), [&](const uint index, const Dual<2> held) { return min(held, blow_at(index)); });
        const auto eased = [&] {
            const float rate = -1.0F / blow.softness;
            const Dual<2> total = fold(Steps<9>(), Dual<2>(metal::exp(-lowest.value * rate)), [&](const uint index, const Dual<2> held) { return held + exp((blow_at(index) - lowest.value) * rate); });
            return total.mapped(metal::log(total.value) / rate + lowest.value, 1.0F / (rate * total.value), -1.0F / (rate * total.value * total.value));
        };
        return blow.softness > 0.0F ? eased() : lowest;
    };
    const float2 step(metal::length(at.dx), metal::length(at.dy));
    const float lost = 0.5F * power * (1.0F - visible * visible);
    const float side = metal::copysign(1.0F, blow.depth);
    return deep > 0.0F ? Tooled_relief{visible > 0.0F ? dished() * (side * visible) : Dual<2>(0.0F), float3(step * step * lost, 0.0F)} : Tooled_relief{0.0F, float3(0.0F)};
}

static inline auto cut_by(const material_cut cut, const Strand_guide path, const uint field) -> Tooled_relief {
    struct Passes {
        Dual<2> first;
        Dual<2> second;
    };

    const float tip = metal::max(cut.nose * cut.flank, FLT_MIN);
    const uint sets = cut.crossing > 0.0F ? 2U : 1U;
    const auto guide_of = [&](const uint set) -> Strand_guide {
        const auto turned = rotation(float(sets - 1U) * (float(set) - 0.5F) * cut.crossing);
        return {path.along * turned[0].x + path.across * turned[0].y, path.along * turned[1].x + path.across * turned[1].y, path.closed};
    };
    const auto pass_at = [&](const uint index) -> Dual<2> {
        const Strand_guide guide = guide_of(index / 3U);
        const float line = metal::floor(guide.across.value / cut.feed) + float(index % 3U) - 1.0F;
        const float4 draw = unit_draws(pcg(uint4(as_type<uint>(int(line)), index / 3U, field, 0U)));
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const Dual<2> profile = (sqrt(side * side + tip * tip) - tip) * cut.flank;
        const auto shaken = [&] {
            const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(math_tau * metal::abs(guide.across.value) / cut.chatter_wavelength) : math_tau / cut.chatter_wavelength) + math_tau * cut.chatter_shift * line;
            const float sine = metal::sin(phase.value);
            return phase.mapped(sine, metal::cos(phase.value), -sine) * (0.5F * cut.chatter * draw.z * noise_visibility(metal::length(phase.slope) / math_tau));
        };
        const Dual<2> level = profile + cut.runout * draw.x;
        return cut.chatter > 0.0F ? level + shaken() : level;
    };
    const Passes found = fold(Steps<6>(3U * sets), Passes{Dual<2>(cut.land > 0.0F ? cut.land : INFINITY), Dual<2>(INFINITY)}, [&](const uint index, const Passes held) {
        const Dual<2> next = pass_at(index);
        return next.value < held.first.value ? Passes{next, held.first} : next.value < held.second.value ? Passes{held.first, next} : held;
    });
    const float gap = found.second.value - found.first.value;
    const float2 opening = found.second.slope - found.first.slope;
    const float metres = metal::length(path.across.slope);
    const Dual<2> beside = Dual<2>(gap, opening) * safe_div(metres, metal::length(opening) * cut.burr_width);
    const Dual<2> lip = beside.value < 1.0F ? coverage(beside * 2.0F - 1.0F, 2.0F) * cut.burr : Dual<2>(0.0F);
    const float half_feed = 0.5F * cut.feed / tip;
    const float power = cut.flank * cut.flank * (1.0F - metal::atan(half_feed) / half_feed);
    const float visible = noise_visibility(2.0F * metres / cut.feed);
    const auto lie = [&](const uint set) {
        const float2 grade = guide_of(set).across.slope;
        return float3(grade * grade, grade.x * grade.y) / float(sets);
    };
    const float3 spread = (lie(0U) + (sets > 1U ? lie(1U) : float3(0.0F))) * (power * (1.0F - visible * visible));
    return {(found.first + lip) * visible, spread};
}

inline auto material_finish::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const Strand_guide straight = straight_guide(at, lay.angle);
    const Tool_path path = tool_path(lay, at, branch(seed, 0U));

    const Dual<2> waves = fold(Steps<material_undulation_count>(), Dual<2>(0.0F), [&](const uint index, const Dual<2> sum) {
        const material_undulation wave = undulations[index];
        return wave.amplitude > 0.0F ? sum + undulating(straight, wave.wavelength, wave.stretch, branch(seed, 1U + index)) * wave.amplitude : sum;
    });
    const Tooled_relief dents = fold(Steps<material_blow_generations>(), Tooled_relief{waves, float3(0.0F)}, [&](const uint index, const Tooled_relief sum) { return sum + struck(blows[index], at, branch(seed, 8U + index)); });
    const Tooled_relief milled = cut.feed > 0.0F ? dents + cut_by(cut, path.guide, path.key) : dents;

    const Dual<2> press = pressure > 0.0F ? exp(undulating({straight.along, path.guide.across, false}, band, band_stretch, path.key) * (M_LN2_F * pressure)) : Dual<2>(1.0F);
    const Tooled_relief stroked = fold(Steps<material_stroke_generations>(), milled, [&](const uint index, const Tooled_relief sum) {
        const auto generation = [&] {
            material_strands stroke = strokes[index];
            stroke.seed = pcg(uint3(stroke.seed, path.key, index)).x;
            const Strand_sample marks = stroke(path.guide);
            return sum + Tooled_relief{marks.height * press.value, marks.spread * (press.value * press.value)};
        };
        return strokes[index].density > 0.0F ? generation() : sum;
    });

    const float patch = undulating(straight, mottle_size, 1.0F, branch(seed, 16U)).value;
    auto surface = held.surface;
    surface.roughness = metal::saturate(roughness * metal::exp2(mottle * patch));
    surface.anisotropy = float2(0.0F);
    surface.haze = haze;
    surface.haze_spread = haze_spread;
    return held.with<&Surface_state::surface>(roughened(surface, stroked.spread, at)).raised(stroked.height);
}

#endif
