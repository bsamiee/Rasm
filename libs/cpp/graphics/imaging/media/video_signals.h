#pragma once

#include "../../shading/hash.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { video_reach_limit = 128, video_sample_limit = 4096 };

typedef enum Video_color_system : uint32_t { video_color_system_ntsc, video_color_system_pal, video_color_system_secam } Video_color_system;

typedef enum Video_wiring : uint32_t { video_wiring_composite, video_wiring_separate, video_wiring_component } Video_wiring;

// --- [RASTER]

typedef struct Video_carrier {
    Video_color_system system MEANING("How color rides on the carrier");
    uint32_t cycles MEANING("Whole carrier cycles in a run of lines");
    uint32_t run MEANING("Lines in that run");
} Video_carrier;

typedef struct Video_timing {
    float line PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Time from one line to the next");
    float picture PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Part of a line that holds picture, the width of every signal texture");
    float lead PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Time from the sync edge to the picture");
    float sync PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Length of the sync pulse");
} Video_timing;

typedef struct Video_raster {
    Video_carrier carrier;
    Video_timing timing;
    uint32_t lines MEANING("Lines of a frame, blanked ones among them");
    uint32_t active MEANING("Lines of a frame that hold picture, the height of every signal texture");
    uint32_t fields MEANING("Passes the beam takes over a frame, 1 progressive and 2 interlaced");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light the camera assumes");
} Video_raster;

typedef struct Video_band {
    float luma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Luma bandwidth at half amplitude, 0 without limit");
    packed_float2 chroma MEANING("Bandwidth of the wide and the narrow color axis in Hz at half amplitude, 0 without limit");
    float axis PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the wide color axis from V, 33 degrees for I and Q");
    float lobes PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Half cycles of ringing kept on each side of an edge, up to 1 none and more a sharper cutoff");
    float delay PARAMETER(parameter_unit_second, -1e-5F, 1e-5F, "Time color lags behind luma") USUAL(0.0F, 6e-7F);
} Video_band;

// --- [CHANNEL]

typedef struct Video_channel {
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Receiver noise over the carrier, more than 1 an empty channel") USUAL(0.0F, 0.3F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise added on the cable over picture white") USUAL(0.0F, 0.1F);
    float bandwidth PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Bandwidth of the receiver before its detector, 0 without limit");
    float echo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of a reflected wave against the direct one");
    float echo_delay PARAMETER(parameter_unit_second, 0.0F, 5e-5F, "Time the reflected wave arrives late") USUAL(0.0F, 5e-6F);
    float echo_phase PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Carrier phase of the reflected wave, a half turn making a dark ghost");
    float beat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of another transmitter in the channel");
    float beat_frequency PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Distance of the other carrier from the picture carrier");
    float hum PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mains voltage left on the signal");
    float mains PARAMETER(parameter_unit_hertz, 0.0F, 400.0F, "Mains frequency");
} Video_channel;

// --- [TAPE]

typedef struct Video_transport {
    float head_step PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time error between the two heads");
    float head_lines PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Lines before the end of a field where the heads switch");
    float jitter PARAMETER(parameter_unit_second, 0.0F, 1e-5F, "Deviation of line timing");
    float wow PARAMETER(parameter_unit_second, 0.0F, 3e-5F, "Slow swing of line timing from stretched tape");
    float wow_lines PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Lines one swing spans");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost where the head leaves its track");
    float tracking_position PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of that band down the field");
    float tracking_height PARAMETER(parameter_unit_one, 1e-4F, 1.0F, "Extent of that band as a share of the field");
} Video_transport;

typedef struct Video_tape {
    Video_band band;
    Video_transport transport;
    float deviation PARAMETER(parameter_unit_hertz, 1e5F, 1e8F, "Swing of the luma carrier from black to white");
    float emphasis PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boost of fine luma before recording, less 1");
    float emphasis_time PARAMETER(parameter_unit_second, 1e-8F, 1e-4F, "Time constant of that boost");
    float clip PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boosted level the recorder clips at, which smears bright edges, 0 without limit");
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tape noise over the recorded carrier") USUAL(0.005F, 0.25F);
    float luma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Luma noise over picture white on a good track") USUAL(0.003F, 0.02F);
    float chroma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color noise on a good track") USUAL(0.002F, 0.03F);
    float hue_noise PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue from line to line");
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color taken from the line above against crosstalk between tracks");
    float dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes of missing oxide passing the head each second") USUAL(0.0F, 600.0F);
    float dropout_length PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Mean time a flake hides the signal");
    float compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dropouts the player fills with the line above");
} Video_tape;

// --- [RECEIVER]

typedef struct Video_receiver {
    Video_band band;
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color averaged with neighboring lines");
    float comb_luma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the carrier the comb takes from luma, a trap taking the rest");
    float comb_caution PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Weight the comb gives up for each step of luma between lines, 0 combing always");
    uint32_t comb_lines MEANING("Lines of a field between taps of the comb, 0 or 1 for the next line and 2 for PAL");
    float peaking PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Boost of fine luma, the sharpness control");
    float killer PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Noise over the carrier at which color shuts off, 0 never");
    float hue PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the color decoder");
    float saturation PARAMETER(parameter_unit_one, -8.0F, 3.0F, "Doublings of color");
    float contrast PARAMETER(parameter_unit_one, -8.0F, 3.0F, "Doublings of the picture");
    float brightness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Level added to black");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light of the set");
    float flywheel PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Lines the horizontal oscillator takes to follow an error");
    float horizontal_slip PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Lines a free horizontal oscillator gains on each line");
    float vertical_roll PARAMETER(parameter_unit_one, -1000.0F, 1000.0F, "Frames the picture has rolled without vertical hold");
} Video_receiver;

typedef struct Video_path {
    Video_raster raster;
    Video_wiring wiring MEANING("Wires between source and set, which decide what color and luma share");
    Video_band source;
    Video_channel channel;
    Video_tape tape;
    Video_receiver receiver;
    uint32_t frame MEANING("Frames since the start");
    uint32_t generation MEANING("Tape copies made before this one");
    uint32_t seed MEANING("Draw of noise and dropouts");
} Video_path;

static_assert(sizeof(Video_raster) == 44U && alignof(Video_raster) == 4U);
static_assert(sizeof(Video_band) == 24U && alignof(Video_band) == 4U);
static_assert(sizeof(Video_channel) == 40U && alignof(Video_channel) == 4U);
static_assert(sizeof(Video_transport) == 32U && alignof(Video_transport) == 4U);
static_assert(sizeof(Video_tape) == 104U && alignof(Video_tape) == 4U);
static_assert(sizeof(Video_receiver) == 80U && alignof(Video_receiver) == 4U);
static_assert(sizeof(Video_path) == 308U && alignof(Video_path) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [RASTERS]

PRESET Video_timing video_timing_525 = {.line = 63.5556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F};
PRESET Video_timing video_timing_625 = {.line = 64e-6F, .picture = 51.95e-6F, .lead = 10.4e-6F, .sync = 4.7e-6F};

PRESET Video_carrier video_carrier_ntsc = {.system = video_color_system_ntsc, .cycles = 455U, .run = 2U};

PRESET Video_raster video_raster_ntsc = {.carrier = video_carrier_ntsc, .timing = video_timing_525, .lines = 525U, .active = 480U, .fields = 2U, .gamma = 2.2F};
PRESET Video_raster video_raster_ntsc_progressive = {.carrier = video_carrier_ntsc, .timing = video_timing_525, .lines = 262U, .active = 240U, .fields = 1U, .gamma = 2.2F};
PRESET Video_raster video_raster_nes = {
    .carrier = {.system = video_color_system_ntsc, .cycles = 682U, .run = 3U}, .timing = {.line = 63.5114e-6F, .picture = 47.68e-6F, .lead = 11.9e-6F, .sync = 4.7e-6F}, .lines = 262U, .active = 240U, .fields = 1U, .gamma = 2.2F};
PRESET Video_raster video_raster_pal = {.carrier = {.system = video_color_system_pal, .cycles = 709379U, .run = 2500U}, .timing = video_timing_625, .lines = 625U, .active = 576U, .fields = 2U, .gamma = 2.2F};
PRESET Video_raster video_raster_pal_m = {.carrier = {.system = video_color_system_pal, .cycles = 909U, .run = 4U}, .timing = video_timing_525, .lines = 525U, .active = 480U, .fields = 2U, .gamma = 2.2F};
PRESET Video_raster video_raster_pal_n = {.carrier = {.system = video_color_system_pal, .cycles = 573129U, .run = 2500U}, .timing = video_timing_625, .lines = 625U, .active = 576U, .fields = 2U, .gamma = 2.2F};
PRESET Video_raster video_raster_secam = {.carrier = {.system = video_color_system_secam, .cycles = 272U, .run = 1U}, .timing = video_timing_625, .lines = 625U, .active = 576U, .fields = 2U, .gamma = 2.2F};

// --- [SOURCES]

PRESET Video_band video_band_ntsc = {.luma = 4.2e6F, .chroma = {1.3e6F, 0.5e6F}, .axis = 0.5759587F, .lobes = 3.0F};
PRESET Video_band video_band_pal = {.luma = 5e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 3.0F};
PRESET Video_band video_band_secam = {.luma = 3.8e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 4.0F};

// --- [CHANNELS]

PRESET Video_channel video_channel_cable = {.noise = 0.002F};
PRESET Video_channel video_channel_antenna = {.carrier_noise = 0.025F, .bandwidth = 4.2e6F, .echo = 0.18F, .echo_delay = 1.6e-6F, .echo_phase = 0.4F};
PRESET Video_channel video_channel_fringe = {
    .carrier_noise = 0.2F, .bandwidth = 4.2e6F, .echo = 0.12F, .echo_delay = 2.4e-6F, .echo_phase = 2.6F, .beat = 0.03F, .beat_frequency = 0.92e6F, .hum = 0.02F, .mains = 60.0F};
PRESET Video_channel video_channel_empty = {.carrier_noise = 100.0F, .bandwidth = 4.2e6F};

// --- [TAPES]

PRESET Video_transport video_transport_vhs = {.head_step = 4e-6F, .head_lines = 7.0F, .jitter = 2e-8F, .wow = 4e-8F, .wow_lines = 60.0F};
PRESET Video_transport video_transport_vhs_long_play = {.head_step = 7e-6F, .head_lines = 7.0F, .jitter = 5e-8F, .wow = 1.2e-7F, .wow_lines = 60.0F};

PRESET Video_tape video_tape_vhs = {
    .band = {.luma = 3e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 2.5e-7F}, .transport = video_transport_vhs, .deviation = 0.714e6F, .emphasis = 4.0F, .emphasis_time = 1.3e-6F, .clip = 1.6F,
    .carrier_noise = 0.05F, .luma_noise = 0.007F, .chroma_noise = 0.0126F, .hue_noise = 0.04F, .comb = 0.5F, .dropouts = 6.0F, .dropout_length = 8e-6F, .compensation = 0.9F};
PRESET Video_tape video_tape_vhs_long_play = {
    .band = {.luma = 2.4e6F, .chroma = {3e5F, 3e5F}, .lobes = 2.0F, .delay = 4e-7F}, .transport = video_transport_vhs_long_play, .deviation = 0.714e6F, .emphasis = 4.0F, .emphasis_time = 1.3e-6F, .clip = 1.5F,
    .carrier_noise = 0.14F, .luma_noise = 0.0126F, .chroma_noise = 0.025F, .hue_noise = 0.08F, .comb = 0.5F, .dropouts = 60.0F, .dropout_length = 1e-5F, .compensation = 0.7F};
PRESET Video_tape video_tape_super_vhs = {
    .band = {.luma = 5e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 1.5e-7F}, .transport = video_transport_vhs, .deviation = 1.14e6F, .emphasis = 4.0F, .emphasis_time = 1.3e-6F, .clip = 2.1F,
    .carrier_noise = 0.03F, .luma_noise = 0.0056F, .chroma_noise = 0.01F, .hue_noise = 0.03F, .comb = 0.5F, .dropouts = 3.0F, .dropout_length = 8e-6F, .compensation = 0.95F};
PRESET Video_tape video_tape_betacam_sp = {
    .band = {.luma = 4.5e6F, .chroma = {1.5e6F, 1.5e6F}, .lobes = 3.0F}, .deviation = 1.43e6F, .emphasis = 2.0F, .emphasis_time = 6e-7F, .clip = 2.5F,
    .carrier_noise = 0.01F, .luma_noise = 0.0028F, .chroma_noise = 0.0022F, .dropouts = 0.5F, .dropout_length = 6e-6F, .compensation = 1.0F};

// --- [RECEIVERS]

PRESET Video_receiver video_receiver_portable = {
    .band = {.luma = 3e6F, .chroma = {5e5F, 5e5F}, .lobes = 2.0F, .delay = 1.2e-7F}, .peaking = 0.5F, .killer = 0.355F, .saturation = 0.14F, .gamma = 2.4F, .flywheel = 6.0F};
PRESET Video_receiver video_receiver_comb = {
    .band = {.luma = 4.2e6F, .chroma = {6e5F, 6e5F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 8.0F, .peaking = 0.3F, .killer = 0.355F, .gamma = 2.4F, .flywheel = 6.0F};
PRESET Video_receiver video_receiver_pal = {.band = {.luma = 3.8e6F, .chroma = {8e5F, 8e5F}, .lobes = 2.0F}, .comb = 1.0F, .peaking = 0.3F, .killer = 0.355F, .gamma = 2.4F, .flywheel = 6.0F};
PRESET Video_receiver video_receiver_monitor = {
    .band = {.luma = 6e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 12.5F, .killer = 0.5F, .gamma = 2.4F, .flywheel = 6.0F};

// --- [PATHS]

PRESET Video_path video_path_ntsc = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_cable, .receiver = video_receiver_portable};
PRESET Video_path video_path_comb = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_cable, .receiver = video_receiver_comb};
PRESET Video_path video_path_console = {.raster = video_raster_nes, .channel = video_channel_cable, .receiver = video_receiver_portable};
PRESET Video_path video_path_pal = {.raster = video_raster_pal, .source = video_band_pal, .channel = video_channel_cable, .receiver = video_receiver_pal};
PRESET Video_path video_path_secam = {.raster = video_raster_secam, .source = video_band_secam, .channel = video_channel_cable, .receiver = video_receiver_pal};
PRESET Video_path video_path_antenna = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_antenna, .receiver = video_receiver_portable};
PRESET Video_path video_path_fringe = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_fringe, .receiver = video_receiver_portable};
PRESET Video_path video_path_empty = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_empty, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_cable, .tape = video_tape_vhs, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs_long_play = {.raster = video_raster_ntsc, .source = video_band_ntsc, .channel = video_channel_cable, .tape = video_tape_vhs_long_play, .receiver = video_receiver_portable};
PRESET Video_path video_path_super_vhs = {.raster = video_raster_ntsc, .wiring = video_wiring_separate, .source = video_band_ntsc, .channel = video_channel_cable, .tape = video_tape_super_vhs, .receiver = video_receiver_comb};
PRESET Video_path video_path_betacam_sp = {.raster = video_raster_ntsc, .wiring = video_wiring_component, .source = video_band_ntsc, .channel = video_channel_cable, .tape = video_tape_betacam_sp, .receiver = video_receiver_monitor};

#ifdef __METAL_VERSION__

namespace video {

constexpr constant float sync_level = -0.4F;
constexpr constant float carrier_depth = 0.625F;
constexpr constant float burst_level = 0.2F;
constexpr constant float2 burst_span(5.3e-6F, 7.8e-6F);
constexpr constant float2 color_scale(0.492F, 0.877F);
constexpr constant float3 luma_weights(0.299F, 0.587F, 0.114F);
constexpr constant float2 secam_scale(1.505F / 0.492F, -1.902F / 0.877F);
constexpr constant float2 secam_rest(4.25e6F, 4.40625e6F);
constexpr constant float2 secam_deviation(2.3e5F, 2.8e5F);
constexpr constant float secam_level = 0.115F;
constexpr constant float secam_swing = 5.06e5F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELS]

static inline auto component_of(const float3 rgb) -> float3 {
    const float luma = metal::dot(luma_weights, rgb);
    return float3(luma, color_scale * (rgb.br - luma));
}

static inline auto rgb_of(const float3 component) -> float3 {
    const float2 chroma = component.yz / color_scale;
    return component.x + float3(chroma.y, -metal::dot(luma_weights.zx, chroma) / luma_weights.y, chroma.x);
}

// --- [FILTERS]

struct Low_pass {
    float3 cutoff;
    float lobes;
    float3 delay;

    auto reach() const -> int {
        const float widest = lobes / (2.0F * metal::min3(cutoff.x, cutoff.y, cutoff.z)) + metal::max3(metal::abs(delay.x), metal::abs(delay.y), metal::abs(delay.z));
        return int(metal::min(metal::ceil(widest), float(video_reach_limit)));
    }

    auto operator()(const float tap) const -> float3 {
        const float3 lobe = 2.0F * cutoff * (tap + delay);
        const float3 window = metal::cos(metal::min(metal::abs(lobe) / lobes, 1.0F) * M_PI_2_F);
        return window * window * metal::select(metal::sinpi(lobe) / (M_PI_F * lobe), float3(1.0F), metal::abs(lobe) < FLT_EPSILON);
    }
};

struct Filtered {
    float3 value;
    float3 mass;
    float3 power;

    auto mean() const -> float3 { return value / mass; }

    auto grain() const -> float3 { return value / metal::sqrt(power); }
};

template <typename Read>
static inline auto filtered(const Low_pass pass, const Read read, const float offset = 0.0F) -> Filtered {
    const int reach = pass.reach();
    return fold(Steps<2U * video_reach_limit + 1U>(uint(2 * reach + 1)), Filtered{}, [&](const uint index, const Filtered held) {
        const int tap = int(index) - reach;
        const float3 weight = pass(float(tap) - offset);
        return Filtered{held.value + weight * read(tap), held.mass + weight, held.power + weight * weight};
    });
}

// --- [CLOCK]

struct Clock {
    Video_path path;
    float rate;

    Clock(const Video_path sent, const uint samples) : path(sent), rate(float(samples) / sent.raster.timing.picture) {}
    Clock(const Video_path sent, const float hertz) : path(sent), rate(hertz) {}

    // --- [BANDS]

    auto width(const float hertz) const -> float { return hertz > 0.0F ? metal::min(hertz, 0.5F * rate) : 0.5F * rate; }

    auto pass(const Video_band band) const -> Low_pass {
        return {float3(width(band.luma), width(band.chroma[0]), width(band.chroma[1])) / rate, metal::max(band.lobes, 1.0F), float3(0.0F, float2(band.delay * rate))};
    }

    auto even_pass(const float hertz, const float lobes) const -> Low_pass { return {float3(width(hertz) / rate), metal::max(lobes, 1.0F), float3(0.0F)}; }

    // --- [LINES]

    auto field(const uint row) const -> uint { return row % path.raster.fields; }

    auto field_lines(const uint field) const -> uint { return (path.raster.lines + path.raster.fields - 1U - field) / path.raster.fields; }

    auto line(const uint row) const -> uint { return field(row) * field_lines(0U) + row / path.raster.fields; }

    auto order(const uint row) const -> uint { return path.frame * path.raster.lines + line(row); }

    auto neighbor(const uint row, const int lines) const -> uint {
        const int step = lines * int(path.raster.fields);
        const int beside = int(row) + step;
        return uint(beside >= 0 && beside < int(path.raster.active) ? beside : int(row) - step);
    }

    // --- [CARRIER]

    auto sequential() const -> bool { return path.raster.carrier.system == video_color_system_secam && path.wiring != video_wiring_component; }

    auto axes(const float sample, const uint order, const float hue = 0.0F) const -> float2 {
        const Video_carrier carrier = path.raster.carrier;
        const float whole = float(((carrier.cycles % carrier.run) * (order % carrier.run)) % carrier.run) / float(carrier.run);
        const float along = float(carrier.cycles) / (float(carrier.run) * path.raster.timing.line) / rate * (sample + 0.5F);
        const float2 heading = bearing(metal::fma(math_tau, whole + metal::fract(along), hue));
        return float2(heading.y, carrier.system == video_color_system_pal && (order & 1U) != 0U ? -heading.x : heading.x);
    }

    // --- [BLANKING]

    auto blank(const float time) const -> float3 {
        const Video_timing timing = path.raster.timing;
        const float after = time + timing.lead - (time >= timing.picture ? timing.line : 0.0F);
        const bool burst = after >= burst_span.x && after < burst_span.y;
        return float3(after >= 0.0F && after < timing.sync ? sync_level : 0.0F, burst ? -burst_level : 0.0F, 0.0F);
    }

    // --- [NOISE]

    auto noise(const uint stage) const -> uint { return pcg(uint3(path.seed, path.frame, 8U * path.generation + stage)).x; }
};

// --- [SOURCE]

template <typename Read>
static inline auto encoded(const Clock clock, const uint2 at, const float phase, const Read component) -> float3 {
    const Video_path path = clock.path;
    const float2 heading = bearing(path.source.axis);
    const metal::float2x2 turned(float2(-heading.y, heading.x), heading);
    const float3 narrow = filtered(clock.pass(path.source), [&](const int tap) {
        const float3 held = component(tap);
        return float3(held.x, turned * held.yz);
    }).mean();
    const float2 chroma = narrow.yz * turned;
    const float carried = clock.sequential() ? secam_level * metal::cospi(2.0F * phase) : metal::dot(chroma, clock.axes(float(at.x), clock.order(at.y)));
    const bool shared = path.wiring == video_wiring_composite;
    return path.wiring == video_wiring_component ? float3(narrow.x, chroma) : float3(narrow.x + (shared ? carried : 0.0F), shared ? 0.0F : carried, 0.0F);
}

template <typename Read>
static inline auto secam_frequency(const Clock clock, const uint row, const Read component) -> float {
    const Video_band source = clock.path.source;
    const uint kind = clock.order(row) & 1U;
    const float3 chroma = filtered(clock.even_pass(source.chroma[0], source.lobes), [&](const int tap) { return component(tap).yzx; }).mean();
    return secam_rest[kind] + metal::clamp(chroma[kind] * secam_scale[kind] * secam_deviation[kind], -secam_swing, secam_swing);
}

// --- [CHANNEL]

template <typename Read>
static inline auto transmitted(const Clock clock, const uint2 at, const Read wires) -> float3 {
    const Video_channel channel = clock.path.channel;
    const Video_timing timing = clock.path.raster.timing;
    const uint field = clock.noise(0U);
    const float order = float(clock.order(at.y));
    const float bandwidth = clock.width(channel.bandwidth);
    const auto draws = [&](const int tap) { return normal_draws(int4(int(at.x) + tap, int(at.y), 0, 0), field).xyz; };
    const auto detected = [&] {
        const float2 echo = channel.echo * bearing(channel.echo_phase);
        const float late = channel.echo_delay * clock.rate;
        const int whole = int(late);
        const Low_pass pass = clock.even_pass(channel.bandwidth, 2.0F);
        const auto amplitude = [&](const int tap) { return 1.0F - carrier_depth * (wires(tap).x - sync_level); };
        const auto wave = [&](const int tap) {
            const auto reflected = [&] { return echo * metal::mix(amplitude(tap - whole), amplitude(tap - whole - 1), late - float(whole)); };
            const float turn = channel.beat_frequency / clock.rate * float(int(at.x) + tap) + period_product(channel.beat_frequency * timing.line, order);
            const float2 other = channel.beat * bearing(math_tau * metal::fract(turn));
            return float3(float2(amplitude(tap), 0.0F) + (channel.echo > 0.0F ? reflected() : float2(0.0F)) + other, 0.0F);
        };
        const float2 grain = channel.carrier_noise > 0.0F ? filtered(pass, draws).grain().xy : float2(0.0F);
        const float2 received = filtered(pass, wave).mean().xy + M_SQRT1_2_F * channel.carrier_noise * grain;
        const float peaks = channel.carrier_noise * metal::sqrt(metal::log(2.0F * bandwidth * timing.sync));
        return float3((1.0F - metal::length(received) / metal::length(float3(1.0F + echo.x, echo.y, peaks))) / carrier_depth + sync_level, 0.0F, 0.0F);
    };
    const bool airborne = clock.path.wiring == video_wiring_composite && (channel.carrier_noise > 0.0F || channel.echo > 0.0F || channel.beat > 0.0F);
    const float hum = channel.hum > 0.0F ? channel.hum * metal::sinpi(2.0F * period_product(channel.mains * timing.line, order + float(at.x) / (clock.rate * timing.line))) : 0.0F;
    const float3 added = channel.noise > 0.0F ? channel.noise * metal::sqrt(0.5F * clock.rate / bandwidth) * draws(0) : float3(0.0F);
    return (airborne ? detected() : wires(0)) + float3(hum, 0.0F, 0.0F) + added;
}

// --- [RECEIVER]

template <typename Read>
static inline auto demodulated(const Clock clock, const uint2 at, const Read wires) -> float4 {
    const Video_path path = clock.path;
    const Video_receiver receiver = path.receiver;
    const uint order = clock.order(at.y);
    const Low_pass pass = clock.even_pass(receiver.band.chroma[0], receiver.band.lobes);
    const uint carried = path.wiring == video_wiring_separate ? 1U : 0U;
    const float heard = receiver.killer <= 0.0F || path.channel.carrier_noise < receiver.killer ? 1.0F : 0.0F;
    const float trapped = path.wiring == video_wiring_composite ? 1.0F : 0.0F;
    const auto beside = [&](const int shift, const auto axes) {
        return filtered(pass, [&](const int tap) {
            const float3 held = wires(tap + shift);
            return float3(2.0F * held[carried] * axes(tap + shift), held.x);
        }).mean();
    };
    const auto quadrature = [&] {
        const auto axes = [&](const int tap) { return clock.axes(float(int(at.x) + tap), order, receiver.hue); };
        const float3 low = beside(0, axes);
        return float4(heard * low.xy, low.z, trapped * metal::dot(low.xy, axes(0)));
    };
    const auto discriminated = [&] {
        const uint kind = order & 1U;
        const float span = metal::max(metal::floor(0.5F * clock.rate / metal::max(clock.width(receiver.band.chroma[0]), secam_swing)), 1.0F);
        const auto wave = [&](const int tap) { return bearing(math_tau * metal::fract(secam_rest[kind] / clock.rate * float(int(at.x) + tap))) * float2(1.0F, -1.0F); };
        const int back = int(span) / 2;
        const float3 before = beside(-back, wave);
        const float3 after = beside(int(span) - back, wave);
        const float slip = metal::precise::atan2(before.x * after.y - before.y * after.x, metal::dot(before.xy, after.xy));
        const float difference = heard * slip / math_tau * clock.rate / (span * secam_deviation[kind] * secam_scale[kind]);
        const float3 center = 0.5F * (before + after);
        return float4(kind == 0U ? float2(difference, 0.0F) : float2(0.0F, difference), center.z, trapped * metal::dot(center.xy, wave(0)));
    };
    const auto wired = [&] { return float4(filtered(pass, [&](const int tap) { return wires(tap).yzx; }).mean(), 0.0F); };
    return path.wiring == video_wiring_component ? wired() : clock.sequential() ? discriminated() : quadrature();
}

template <typename Read, typename Colors>
static inline auto decoded(const Clock clock, const uint2 at, const Read wires, const Colors colors) -> float3 {
    const Video_receiver receiver = clock.path.receiver;
    const bool sequential = clock.sequential();
    const bool combs = clock.path.wiring != video_wiring_component && receiver.comb > 0.0F;
    const int apart = int(metal::max(receiver.comb_lines, 1U));
    const uint above = clock.neighbor(at.y, -apart);
    const uint below = clock.neighbor(at.y, apart);
    const auto averaged = [&](const int tap) {
        const float4 own = colors(tap, at.y);
        const auto beside = [&] {
            const float4 upper = colors(tap, above);
            const float4 lower = colors(tap, below);
            const float2 step = (float2(upper.z, lower.z) - own.z) * receiver.comb_caution;
            const float2 likeness = 1.0F / (1.0F + step * step);
            const float2 near = (upper.xy * likeness.x + lower.xy * likeness.y) / (likeness.x + likeness.y);
            return metal::mix(own.xy, near, 0.5F * receiver.comb * metal::max(likeness.x, likeness.y));
        };
        return sequential ? own.xy + colors(tap, clock.neighbor(at.y, -1)).xy : combs ? beside() : own.xy;
    };
    const float shared = clock.path.wiring == video_wiring_composite && !sequential ? receiver.comb_luma : 0.0F;
    const auto luma = [&](const int tap) {
        const float trap = colors(tap, at.y).w;
        const float carrier = shared > 0.0F ? metal::mix(trap, metal::dot(averaged(tap), clock.axes(float(int(at.x) + tap), clock.order(at.y), receiver.hue)), shared) : trap;
        return float3(wires(tap).x - carrier);
    };
    const Low_pass whole = clock.even_pass(receiver.band.luma, receiver.band.lobes);
    const float3 bands = filtered(Low_pass{whole.cutoff * float3(1.0F, 0.5F, 1.0F), whole.lobes, whole.delay}, luma).mean();
    return float3(bands.x + receiver.peaking * (bands.x - bands.y), averaged(-int(metal::rint(receiver.band.delay * clock.rate))));
}

// --- [TAPE]

struct Emphasis {
    float boost;
    float decay;

    Emphasis(const Video_tape tape, const float rate) : boost(tape.emphasis), decay(metal::exp(-1.0F / (tape.emphasis_time * rate))) {}

    static auto reach(const float held) -> Steps<video_reach_limit> { return Steps<video_reach_limit>(metal::ceil(metal::log(0x1p-6F) / metal::log(held))); }

    template <typename Read>
    auto raised(const Read luma) const -> float {
        const float lost = 1.0F + boost * (1.0F - decay);
        const float recorded = decay / lost;
        const Steps<video_reach_limit> steps = reach(recorded);
        const auto lifted = [&] {
            const float2 past = fold(steps, float2(0.0F), [&](const uint index, const float2 held) { return held + metal::powr(recorded, float(index)) * float2(luma(-int(index) - 1), 1.0F); });
            return (1.0F + boost) / lost * (luma(0) + (recorded - decay) / (1.0F - recorded) * past.x / past.y);
        };
        return boost > 0.0F ? lifted() : luma(0);
    }
};

struct Dropout {
    float start;
    float end;
    bool filled;

    Dropout(const Video_tape tape, const float line, const float4 draws)
        : start(draws.y * line), end(draws.x < tape.dropouts * line ? start - tape.dropout_length * metal::log(draws.z) : start), filled(draws.w < tape.compensation) {}

    auto hides(const float time) const -> bool { return time >= start && time < end; }
};

struct Played {
    float value;
    float mass;
    float noise;
    float power;
};

static inline auto clipped(const Video_tape tape, const float level, const float least) -> float { return tape.clip > 0.0F ? metal::clamp(level, least, tape.clip) : level; }

static inline auto recorded(const Video_tape tape, const float raised) -> float { return clipped(tape, raised, 1.0F - tape.clip + sync_level); }

static inline auto tracked(const Clock clock, const uint row) -> float {
    const Video_transport transport = clock.path.tape.transport;
    const float away = float(row) / float(clock.path.raster.active) - transport.tracking_position;
    const float reach = 2.0F * metal::abs(away - metal::rint(away)) / transport.tracking_height;
    return transport.tracking > 0.0F ? 1.0F - transport.tracking * (1.0F - metal::smoothstep(0.0F, 1.0F, reach)) : 1.0F;
}

template <typename Read>
static inline auto played(const Clock clock, const float place, const uint row, const Read track) -> float3 {
    const Video_tape tape = clock.path.tape;
    const float line = clock.path.raster.timing.line;
    const int middle = int(metal::floor(place));
    const float offset = place - 0.5F - float(middle);
    const Emphasis emphasis(tape, clock.rate);
    const Low_pass pass = clock.pass(tape.band);
    const uint field = clock.noise(2U);
    const uint above = clock.neighbor(row, -1);
    const float envelope = tracked(clock, row);
    const float lost = 1.0F / metal::max(envelope, FLT_EPSILON);
    const auto flaked = [&](const int behind) { return Dropout(tape, line, unit_draws(int4(int(row) - behind, 0, 0, 1), field)); };
    const Dropout own = flaked(0);
    const Dropout prior = flaked(int(clock.path.raster.fields));
    const auto response = [&](const float after) {
        const float direct = 2.0F * pass.cutoff.x * pass(after).x;
        const float onset = metal::smoothstep(-0.5F, 0.5F, pass.cutoff.x * after);
        const auto lagged = [&] { return emphasis.boost * (1.0F - emphasis.decay) * onset * metal::exp(-after / (tape.emphasis_time * clock.rate)); };
        return (direct + (emphasis.boost > 0.0F ? lagged() : 0.0F)) / (1.0F + emphasis.boost);
    };
    const int reach = int(metal::min(metal::ceil(0.5F * pass.lobes / pass.cutoff.x), float(video_reach_limit)));
    const uint span = uint(2 * reach + 1) + (emphasis.boost > 0.0F ? Emphasis::reach(emphasis.decay).count : 0U);
    const Played luma = fold(Steps<3U * video_reach_limit + 1U>(span), Played{}, [&](const uint index, const Played held) {
        const int tap = int(index) - reach;
        const int column = middle - tap;
        const float time = (float(column) + 0.5F) / clock.rate;
        const float weight = response(float(tap) + offset);
        const float slope = weight - response(float(tap) + offset + 1.0F);
        const bool hidden = own.hides(time) || prior.hides(time + line);
        const bool filled = own.hides(time) ? own.filled : prior.filled;
        const float strength = hidden && !filled ? 0.0F : envelope / tape.carrier_noise;
        const float4 draws = unit_draws(int4(column, int(row), 0, 0), field);
        const float click = draws.z < 0.5F * metal::exp(-strength * strength) ? metal::copysign(clock.rate / tape.deviation, draws.w - 0.5F) : 0.0F;
        return Played{held.value + weight * (track(column, hidden && filled ? above : row).x + click), held.mass + weight, held.noise + slope * normal_quantile(draws.x), held.power + slope * slope};
    });
    const auto crossed = [&](const int tap) { return metal::mix(track(middle + tap, row), track(middle + tap, above), tape.comb); };
    const auto drawn = [&](const int tap) { return normal_draws(int4(middle + tap, int(row), 1, 0), field).xyz; };
    const float turn = tape.hue_noise * normal_draws(int4(0, int(row), 2, 0), field).x;
    const float2 color = rotation(turn) * filtered(pass, crossed, offset).mean().yz + lost * tape.chroma_noise * filtered(pass, drawn, offset).grain().yz;
    return float3(clipped(tape, luma.value / luma.mass + lost * tape.luma_noise * luma.noise / metal::sqrt(luma.power), sync_level), envelope * color);
}

// --- [TIMING]

static inline auto line_error(const Clock clock, const uint row) -> float {
    const Video_raster raster = clock.path.raster;
    const Video_transport transport = clock.path.tape.transport;
    const uint noise = clock.noise(1U);
    const uint field = clock.field(row);
    const float envelope = metal::max(tracked(clock, row), FLT_EPSILON);
    const float line = float(row / raster.fields);
    const float after = line - float(raster.active / raster.fields) + transport.head_lines;
    const float age = after >= 0.0F ? after : after + float(clock.field_lines(1U - metal::min(field, 1U)));
    const auto swung = [&] {
        const float along = line / transport.wow_lines;
        const auto swing = [&](const float cell) { return normal_draws(int4(int(cell), int(field), 0, 1), noise).x; };
        return transport.wow * metal::mix(swing(metal::floor(along)), swing(metal::floor(along) + 1.0F), smootherstep(metal::fract(along)));
    };
    const float edge = 0.5F * metal::min(clock.path.channel.carrier_noise, 1.0F) / clock.width(clock.path.channel.bandwidth);
    const float quick = metal::length(float2(edge, transport.jitter / (envelope * envelope))) * normal_draws(int4(int(row), 0, 0, 0), noise).x;
    const float step = transport.head_step * metal::exp(-age / metal::max(clock.path.receiver.flywheel, FLT_EPSILON));
    return step + (transport.wow > 0.0F ? swung() : 0.0F) + metal::clamp(quick, -raster.timing.line, raster.timing.line);
}

template <typename Read>
static inline auto shown(const Clock clock, const float place, const uint output, const float error, const Read component) -> float3 {
    const Video_receiver receiver = clock.path.receiver;
    const Video_raster raster = clock.path.raster;
    const Video_timing timing = raster.timing;
    const float order = float(clock.line(output));
    const float rolled = metal::rint(metal::fract(receiver.vertical_roll) * float(raster.lines));
    const float elapsed = (place / clock.rate - error + timing.lead) / timing.line + order * receiver.horizontal_slip + rolled;
    const float whole = metal::floor(elapsed);
    const float within = (elapsed - whole) * timing.line - timing.lead;
    const uint line = uint(int(order + whole) + int(raster.lines)) % raster.lines;
    const uint second = line >= clock.field_lines(0U) && raster.fields > 1U ? 1U : 0U;
    const uint row = (line - second * clock.field_lines(0U)) * raster.fields + second;
    const float3 held = within >= 0.0F && within < timing.picture && row < raster.active ? component(within * clock.rate, row) : clock.blank(within);
    const float contrast = metal::exp2(receiver.contrast);
    const float3 drive = rgb_of(float3(metal::fma(held.x, contrast, receiver.brightness), held.yz * contrast * metal::exp2(receiver.saturation)));
    return metal::powr(metal::max(drive, 0.0F), receiver.gamma);
}

}

#endif
