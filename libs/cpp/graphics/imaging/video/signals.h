#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { video_copy_limit = 8, video_reach_limit = 128, video_tap_limit = 3 * video_reach_limit + 1, video_sample_limit = 4096, video_phase_lanes = 32 };

typedef enum Video_color_system : uint32_t { video_color_system_ntsc, video_color_system_pal, video_color_system_secam } Video_color_system;

typedef enum Video_wiring : uint32_t { video_wiring_composite, video_wiring_separate, video_wiring_component } Video_wiring;

// --- [STANDARD]

typedef enum Video_scan_mode : uint32_t { video_scan_mode_progressive = 1U, video_scan_mode_top_first, video_scan_mode_bottom_first } Video_scan_mode;

typedef struct Video_raster {
    float line PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Time from one line to the next");
    float picture PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Part of a line that holds picture, the width of every signal texture");
    float lead PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Time from the sync edge to the picture");
    float sync PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Length of the sync pulse");
    uint32_t lines MEANING("Lines of a frame, blanked ones among them");
    uint32_t active MEANING("Lines of a frame that hold picture, the height of every signal texture");
    Video_scan_mode scan MEANING("Progressive scan or the order of interlaced fields");
} Video_raster;

typedef struct Video_carrier {
    Video_color_system system MEANING("How color rides on the carrier");
    uint32_t cycles MEANING("Whole carrier cycles in a run of lines");
    uint32_t run MEANING("Lines in that run");
} Video_carrier;

typedef struct Video_band {
    float luma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Luma bandwidth at half amplitude, 0 without limit");
    packed_float2 chroma MEANING("Bandwidth of the wide and the narrow color axis in Hz at half amplitude, 0 without limit");
    float axis PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the wide color axis from V, 33 degrees for I and Q");
    float lobes PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Half cycles of ringing kept on each side of an edge, up to 1 none and more a sharper cutoff");
    float delay PARAMETER(parameter_unit_second, -1e-5F, 1e-5F, "Time color lags behind luma") USUAL(0.0F, 6e-7F);
} Video_band;

typedef struct Video_standard {
    Video_raster raster;
    Video_carrier carrier;
    Video_band source;
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light the camera assumes");
} Video_standard;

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
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tape noise over the recorded carrier, which gives fine luma noise and near 1 clicks") USUAL(0.005F, 0.1F);
    float chroma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color noise on a good track") USUAL(0.002F, 0.03F);
    float hue_noise PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue from line to line");
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color taken from the line above against crosstalk between tracks");
    float dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes of missing oxide passing the head each second") USUAL(0.0F, 600.0F);
    float dropout_length PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Mean time a dropout hides the signal");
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
    Video_standard standard;
    Video_wiring wiring MEANING("Wires between source and set, which decide what color and luma share");
    Video_channel channel;
    Video_tape tape;
    Video_receiver receiver;
    uint32_t frame MEANING("Frames since the start");
    uint32_t generation MEANING("Tape copies made before this one");
    uint32_t seed MEANING("Draw of noise and dropouts");
} Video_path;

static_assert(sizeof(Video_standard) == 68U && alignof(Video_standard) == 4U);
static_assert(sizeof(Video_channel) == 40U && alignof(Video_channel) == 4U);
static_assert(sizeof(Video_tape) == 100U && alignof(Video_tape) == 4U);
static_assert(sizeof(Video_receiver) == 80U && alignof(Video_receiver) == 4U);
static_assert(sizeof(Video_path) == 304U && alignof(Video_path) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [STANDARDS]

PRESET Video_raster video_raster_525 = {.line = 63.5556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 525U, .active = 480U, .scan = video_scan_mode_top_first};
PRESET Video_raster video_raster_262 = {.line = 63.5556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 262U, .active = 240U, .scan = video_scan_mode_progressive};
PRESET Video_raster video_raster_625 = {.line = 64e-6F, .picture = 51.95e-6F, .lead = 10.4e-6F, .sync = 4.7e-6F, .lines = 625U, .active = 576U, .scan = video_scan_mode_top_first};

PRESET Video_carrier video_carrier_ntsc = {.system = video_color_system_ntsc, .cycles = 455U, .run = 2U};

PRESET Video_band video_band_ntsc = {.luma = 4.2e6F, .chroma = {1.3e6F, 0.5e6F}, .axis = 0.5759587F, .lobes = 3.0F};
PRESET Video_band video_band_pal = {.luma = 5e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 3.0F};
PRESET Video_band video_band_pal_narrow = {.luma = 4.2e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 3.0F};
PRESET Video_band video_band_secam = {.luma = 3.8e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 4.0F};

PRESET Video_standard video_standard_ntsc = {.raster = video_raster_525, .carrier = video_carrier_ntsc, .source = video_band_ntsc, .gamma = 2.2F};
PRESET Video_standard video_standard_ntsc_progressive = {.raster = video_raster_262, .carrier = video_carrier_ntsc, .source = video_band_ntsc, .gamma = 2.2F};
PRESET Video_standard video_standard_nes = {
    .raster = {.line = 63.5114e-6F, .picture = 47.68e-6F, .lead = 11.9e-6F, .sync = 4.7e-6F, .lines = 262U, .active = 240U, .scan = video_scan_mode_progressive},
    .carrier = {.system = video_color_system_ntsc, .cycles = 682U, .run = 3U},
    .gamma = 2.2F
};
PRESET Video_standard video_standard_pal = {.raster = video_raster_625, .carrier = {.system = video_color_system_pal, .cycles = 709379U, .run = 2500U}, .source = video_band_pal, .gamma = 2.2F};
PRESET Video_standard video_standard_pal_m = {.raster = video_raster_525, .carrier = {.system = video_color_system_pal, .cycles = 909U, .run = 4U}, .source = video_band_pal_narrow, .gamma = 2.2F};
PRESET Video_standard video_standard_pal_n = {
    .raster = video_raster_625, .carrier = {.system = video_color_system_pal, .cycles = 573129U, .run = 2500U}, .source = video_band_pal_narrow, .gamma = 2.2F
};
PRESET Video_standard video_standard_secam = {.raster = video_raster_625, .carrier = {.system = video_color_system_secam, .cycles = 272U, .run = 1U}, .source = video_band_secam, .gamma = 2.2F};

// --- [CHANNELS]

PRESET Video_channel video_channel_cable = {.noise = 0.002F};
PRESET Video_channel video_channel_antenna = {.carrier_noise = 0.025F, .bandwidth = 4.2e6F, .echo = 0.18F, .echo_delay = 1.6e-6F, .echo_phase = 0.4F};
PRESET Video_channel video_channel_fringe = {
    .carrier_noise = 0.2F, .bandwidth = 4.2e6F, .echo = 0.12F, .echo_delay = 2.4e-6F, .echo_phase = 2.6F, .beat = 0.03F, .beat_frequency = 0.92e6F, .hum = 0.02F, .mains = 60.0F
};
PRESET Video_channel video_channel_empty = {.carrier_noise = 100.0F, .bandwidth = 4.2e6F};

// --- [TAPES]

PRESET Video_transport video_transport_vhs = {.head_step = 4e-6F, .head_lines = 7.0F, .jitter = 2e-8F, .wow = 4e-8F, .wow_lines = 60.0F};
PRESET Video_transport video_transport_vhs_long_play = {.head_step = 7e-6F, .head_lines = 7.0F, .jitter = 5e-8F, .wow = 1.2e-7F, .wow_lines = 60.0F};

PRESET Video_tape video_tape_vhs = {
    .band = {.luma = 3e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 2.5e-7F},
    .transport = video_transport_vhs,
    .deviation = 0.714e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 1.6F,
    .carrier_noise = 0.03F,
    .chroma_noise = 0.0126F,
    .hue_noise = 0.04F,
    .comb = 0.5F,
    .dropouts = 6.0F,
    .dropout_length = 8e-6F,
    .compensation = 0.9F
};
PRESET Video_tape video_tape_vhs_long_play = {
    .band = {.luma = 2.4e6F, .chroma = {3e5F, 3e5F}, .lobes = 2.0F, .delay = 4e-7F},
    .transport = video_transport_vhs_long_play,
    .deviation = 0.714e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 1.5F,
    .carrier_noise = 0.065F,
    .chroma_noise = 0.025F,
    .hue_noise = 0.08F,
    .comb = 0.5F,
    .dropouts = 60.0F,
    .dropout_length = 1e-5F,
    .compensation = 0.7F
};
PRESET Video_tape video_tape_super_vhs = {
    .band = {.luma = 5e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 1.5e-7F},
    .transport = video_transport_vhs,
    .deviation = 1.14e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 2.1F,
    .carrier_noise = 0.022F,
    .chroma_noise = 0.01F,
    .hue_noise = 0.03F,
    .comb = 0.5F,
    .dropouts = 3.0F,
    .dropout_length = 8e-6F,
    .compensation = 0.95F
};
PRESET Video_tape video_tape_betacam_sp = {
    .band = {.luma = 4.5e6F, .chroma = {1.5e6F, 1.5e6F}, .lobes = 3.0F},
    .deviation = 1.43e6F,
    .emphasis = 2.0F,
    .emphasis_time = 6e-7F,
    .clip = 2.5F,
    .carrier_noise = 0.0095F,
    .chroma_noise = 0.0022F,
    .dropouts = 0.5F,
    .dropout_length = 6e-6F,
    .compensation = 1.0F
};

// --- [RECEIVERS]

PRESET Video_receiver video_receiver_portable = {
    .band = {.luma = 3e6F, .chroma = {5e5F, 5e5F}, .lobes = 2.0F, .delay = 1.2e-7F}, .peaking = 0.5F, .killer = 0.355F, .saturation = 0.14F, .gamma = 2.4F, .flywheel = 6.0F
};
PRESET Video_receiver video_receiver_comb = {
    .band = {.luma = 4.2e6F, .chroma = {6e5F, 6e5F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 8.0F, .peaking = 0.3F, .killer = 0.355F, .gamma = 2.4F, .flywheel = 6.0F
};
PRESET Video_receiver video_receiver_pal = {.band = {.luma = 3.8e6F, .chroma = {8e5F, 8e5F}, .lobes = 2.0F}, .comb = 1.0F, .peaking = 0.3F, .killer = 0.355F, .gamma = 2.4F, .flywheel = 6.0F};
PRESET Video_receiver video_receiver_monitor = {
    .band = {.luma = 6e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 12.5F, .killer = 0.5F, .gamma = 2.4F, .flywheel = 6.0F
};

// --- [PATHS]

PRESET Video_path video_path_ntsc = {.standard = video_standard_ntsc, .channel = video_channel_cable, .receiver = video_receiver_portable};
PRESET Video_path video_path_comb = {.standard = video_standard_ntsc, .channel = video_channel_cable, .receiver = video_receiver_comb};
PRESET Video_path video_path_console = {.standard = video_standard_nes, .channel = video_channel_cable, .receiver = video_receiver_portable};
PRESET Video_path video_path_pal = {.standard = video_standard_pal, .channel = video_channel_cable, .receiver = video_receiver_pal};
PRESET Video_path video_path_secam = {.standard = video_standard_secam, .channel = video_channel_cable, .receiver = video_receiver_pal};
PRESET Video_path video_path_antenna = {.standard = video_standard_ntsc, .channel = video_channel_antenna, .receiver = video_receiver_portable};
PRESET Video_path video_path_fringe = {.standard = video_standard_ntsc, .channel = video_channel_fringe, .receiver = video_receiver_portable};
PRESET Video_path video_path_empty = {.standard = video_standard_ntsc, .channel = video_channel_empty, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs = {.standard = video_standard_ntsc, .channel = video_channel_cable, .tape = video_tape_vhs, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs_long_play = {.standard = video_standard_ntsc, .channel = video_channel_cable, .tape = video_tape_vhs_long_play, .receiver = video_receiver_portable};
PRESET Video_path video_path_super_vhs = {
    .standard = video_standard_ntsc, .wiring = video_wiring_separate, .channel = video_channel_cable, .tape = video_tape_super_vhs, .receiver = video_receiver_comb
};
PRESET Video_path video_path_betacam_sp = {
    .standard = video_standard_ntsc, .wiring = video_wiring_component, .channel = video_channel_cable, .tape = video_tape_betacam_sp, .receiver = video_receiver_monitor
};

#ifdef __METAL_VERSION__

namespace video {

constexpr constant float sync_level = -0.4F;
constexpr constant float carrier_depth = 0.625F;
constexpr constant float burst_level = 0.2F;
constexpr constant float2 burst_span(5.3e-6F, 7.8e-6F);
constexpr constant float2 color_scale(0.492F, 0.877F);
constexpr constant float3 luma_weights(0.299F, 0.587F, 0.114F);
constexpr constant float2 secam_rest(4.25e6F, 4.40625e6F);
constexpr constant float2 secam_deviation(2.3e5F * 1.505F / 0.492F, 2.8e5F * -1.902F / 0.877F);
constexpr constant float secam_level = 0.115F;
constexpr constant float secam_swing = 5.06e5F;
constexpr constant float uniform_width = 3.46410162F;
constexpr constant float settling = 4.15888308F;
constexpr constant uint ticks_per_line = 1U << 16U;

enum class Disturbance : uint { receiver, cable, burst, sync, jitter, wow, carrier, dropout, hue, count };

static inline auto phasor(const float turns) -> float2 {
    float cosine;
    const float sine = metal::fast::sincos(math_tau * (turns - metal::rint(turns)), cosine);
    return float2(cosine, sine);
}

struct Low_pass {
    float4 cutoff;
    float4 delay;
    float lobes;

    auto reach() const -> int {
        const float4 span = lobes / (2.0F * cutoff) + metal::abs(delay);
        return int(metal::ceil(metal::min(metal::max3(span.x, span.y, metal::max(span.z, span.w)), float(video_reach_limit))));
    }

    auto operator()(const float after) const -> float4 {
        const float4 lobe = math_tau * cutoff * (after - delay);
        const float4 window = metal::fast::cos(metal::min(metal::abs(lobe) * (0.5F / lobes), M_PI_2_F));
        return window * window * metal::select(metal::fast::sin(lobe) / lobe, float4(1.0F), metal::abs(lobe) < FLT_EPSILON);
    }
};

template <typename Weight>
struct Filter {
    int first;
    int last;
    Weight weight;

    auto taps() const -> Steps<video_tap_limit> { return Steps<video_tap_limit>(uint(metal::max(last - first + 1, 0))); }

    template <typename Read>
    auto operator()(const float place, const Read read) const -> float4 {
        const int middle = int(metal::floor(place));
        const float offset = place - 0.5F - float(middle);
        const metal::float2x4 sum = fold(taps(), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const int tap = first + int(index);
            const float4 share = weight(float(tap) + offset);
            return held + metal::float2x4(share * read(middle - tap), share);
        });
        return sum[0] / sum[1];
    }
};

template <typename Weight>
Filter(int, int, Weight) -> Filter<Weight>;

struct Stored_weights {
    const threadgroup float4* values;
    int first;

    auto operator()(const float after) const -> float4 { return values[int(metal::rint(after)) - first]; }
};

static inline auto symmetric(const Low_pass pass) { return Filter{-pass.reach(), pass.reach(), pass}; }

struct Raster_clock {
    Video_path path;
    float rate;

    // --- [BANDS]

    auto width(const float hertz) const -> float { return hertz > 0.0F ? metal::min(hertz, 0.5F * rate) : 0.5F * rate; }

    auto density(const float hertz) const -> float { return metal::sqrt(0.5F * rate / width(hertz)); }

    auto pass(const float hertz) const -> Low_pass { return {float4(width(hertz) / rate), float4(0.0F), metal::max(path.receiver.band.lobes, 1.0F)}; }

    auto pass(const Video_band band) const -> Low_pass {
        return {float4(width(band.luma), width(band.chroma[0]), width(band.chroma[1]), width(band.chroma[0])) / rate, float4(0.0F, float3(band.delay * rate)), metal::max(band.lobes, 1.0F)};
    }

    // --- [LINES]

    auto fields() const -> uint { return path.standard.raster.scan == video_scan_mode_top_first || path.standard.raster.scan == video_scan_mode_bottom_first ? 2U : 1U; }

    auto first_parity() const -> uint { return uint(path.standard.raster.scan == video_scan_mode_bottom_first); }

    auto field(const uint row) const -> uint { return (row % fields()) ^ first_parity(); }

    auto lines_in_field(const uint field, const uint count) const -> uint { return (count + fields() - 1U - (field ^ first_parity())) / fields(); }

    auto line(const uint row) const -> uint { return field(row) * lines_in_field(0U, path.standard.raster.lines) + row / fields(); }

    auto row(const uint line) const -> uint {
        const uint first = lines_in_field(0U, path.standard.raster.lines);
        const uint field = uint(line >= first);
        return (line - field * first) * fields() + (field ^ first_parity());
    }

    auto order(const uint row) const -> ulong { return ulong(path.frame) * path.standard.raster.lines + line(row); }

    auto neighbor(const uint row, const int lines) const -> uint {
        const int step = lines * int(fields());
        const int beside = int(row) + step;
        const int reflected = int(row) - step;
        const int active = int(path.standard.raster.active);
        return uint(beside >= 0 && beside < active ? beside : reflected >= 0 && reflected < active ? reflected : int(row));
    }

    auto blank(const float time) const -> float4 {
        const Video_raster raster = path.standard.raster;
        const float after = time + raster.lead - (time >= raster.picture ? raster.line : 0.0F);
        return float4(after >= 0.0F && after < raster.sync ? sync_level : 0.0F, after >= burst_span.x && after < burst_span.y ? -burst_level : 0.0F, 0.0F, 0.0F);
    }

    // --- [DISTURBANCES]

    auto noise(const Disturbance kind) const -> uint { return pcg(uint3(path.seed, path.frame, uint(Disturbance::count) * path.generation + uint(kind))).x; }

    auto grain(const Disturbance kind, const int column, const uint row) const -> float4 { return uniform_width * (unit_draws(int2(column, int(row)), noise(kind)) - 0.5F); }

    auto wander(const Disturbance kind, const float amount, const float lines, const uint row) const -> float {
        const ulong tick = order(row) * ticks_per_line;
        const uint interval = uint(metal::max(lines, 1.0F) * float(ticks_per_line));
        const ulong cell = tick / interval;
        const float along = float(tick - cell * interval) / float(interval);
        const uint field = pcg(uint3(path.seed, path.generation, uint(kind))).x;
        const auto drawn = [&](const ulong at) { return normal_draws(int4(int(uint(at)), int(uint(at >> 32U)), 0, 0), field).x; };
        return amount > 0.0F ? amount * metal::mix(drawn(cell), drawn(cell + 1U), smootherstep(along)) : 0.0F;
    }

    auto steadied(const Disturbance kind, const float amount, const uint row) const -> float {
        const float lines = metal::max(path.receiver.flywheel, 1.0F);
        return wander(kind, amount / metal::sqrt(lines), lines, row);
    }

    auto tracked(const uint row) const -> float {
        const Video_transport transport = path.tape.transport;
        const uint height = lines_in_field(field(row), path.standard.raster.active);
        const float away = (float(row / fields()) + 0.5F) / float(height) - transport.tracking_position;
        const float reach = 2.0F * metal::abs(away - metal::rint(away)) / metal::max(transport.tracking_height, FLT_EPSILON);
        return 1.0F - transport.tracking * (1.0F - metal::smoothstep(0.0F, 1.0F, reach));
    }

    // --- [CARRIERS]

    auto sequential() const -> bool { return path.standard.carrier.system == video_color_system_secam && path.wiring != video_wiring_component; }

    auto oscillator(const uint turn, const float hertz, const uint row, const float lead) const {
        return [start = lead + float(turn * uint(order(row))) * 0x1p-32F, step = hertz / rate](const int column) { return phasor(start + step * (float(column) + 0.5F)); };
    }

    auto oscillator(const float hertz, const uint row) const { return oscillator(uint(metal::fract(hertz * path.standard.raster.line) * 0x1p32F), hertz, row, 0.0F); }

    auto axes(const uint row, const float hue) const {
        const Video_carrier carrier = path.standard.carrier;
        const ulong count = order(row);
        const uint turn = uint((ulong(carrier.cycles % carrier.run) << 32U) / carrier.run);
        const float hertz = float(carrier.cycles) / (float(carrier.run) * path.standard.raster.line);
        const float side = carrier.system == video_color_system_pal && (count & 1U) != 0U ? -1.0F : 1.0F;
        const auto wave = sequential() ? oscillator(0U, secam_rest[uint(count & 1U)], row, count % 3U == 2U ? 0.5F : 0.0F) : oscillator(turn, hertz, row, hue / math_tau);
        return [side, wave](const int column) { return wave(column).yx * float2(1.0F, side); };
    }

    auto demodulation_axes(const uint row) const {
        const float cycles = width(path.channel.bandwidth) * (burst_span.y - burst_span.x);
        const float slip = path.wiring == video_wiring_composite ? path.channel.carrier_noise / (carrier_depth * burst_level * metal::sqrt(2.0F * cycles)) : 0.0F;
        return axes(row, path.receiver.hue + steadied(Disturbance::burst, slip, row));
    }
};

struct Video_scanlines {
    Raster_clock clock;
    metal::texture2d<float, metal::access::read> signal;

    [[gnu::always_inline]] auto operator()(const int column, const uint row) const -> float4 {
        const float4 held = clamped(signal, int2(column, int(row)));
        const bool inside = column >= 0 && column < int(signal.get_width());
        return inside ? held : float4(clock.blank((float(column) + 0.5F) / clock.rate).xyz, held.w);
    }
};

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

// --- [SOURCE]

[[gnu::always_inline]] inline auto source_filter(const Raster_clock clock) { return symmetric(clock.pass(clock.path.standard.source)); }

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto encoded(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read component) -> float4 {
    const Video_path path = clock.path;
    const float2 heading = bearing(path.standard.source.axis);
    const metal::float2x2 turned(float2(-heading.y, heading.x), heading);
    const float4 narrow = filter(place, [&](const int column) {
        const float4 held = component(column, row);
        return float4(held.x, turned * held.yz, held.y);
    });
    const float2 color = turned * narrow.yz;
    const float2 chroma = clock.sequential() ? secam_level * phasor(narrow.w).yx * float2(-1.0F, 1.0F) : color;
    const float carried = metal::dot(chroma, clock.axes(row, 0.0F)(int(place)));
    const float2 wires = path.wiring == video_wiring_composite ? float2(narrow.x + carried, 0.0F) : float2(narrow.x, carried);
    return path.wiring == video_wiring_component ? float4(narrow.x, chroma, 1.0F) : float4(wires, 0.0F, 1.0F);
}

// --- [CHANNEL]

[[gnu::always_inline]] inline auto channel_filter(const Raster_clock clock) { return symmetric(clock.pass(clock.path.channel.bandwidth)); }

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto transmitted(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read wires) -> float4 {
    const Video_channel channel = clock.path.channel;
    const auto detected = [&] {
        const float2 echo = channel.echo * bearing(channel.echo_phase);
        const int late = int(metal::rint(channel.echo_delay * clock.rate));
        const float spread = M_SQRT1_2_F * channel.carrier_noise * clock.density(channel.bandwidth);
        const auto beat = clock.oscillator(channel.beat_frequency, row);
        const auto amplitude = [&](const int column) { return 1.0F - carrier_depth * (wires(column, row).x - sync_level); };
        const float2 received = filter(place, [&](const int column) {
            const float2 wave = float2(amplitude(column), 0.0F) + echo * amplitude(column - late) + channel.beat * beat(column);
            return float4(wave + spread * clock.grain(Disturbance::receiver, column, row).xy, 0.0F, 0.0F);
        }).xy;
        const float peak = channel.carrier_noise * metal::sqrt(metal::log(metal::max(2.0F * clock.width(channel.bandwidth) * clock.path.standard.raster.sync, 1.0F)));
        return float3((1.0F - metal::length(received) / metal::length(float3(1.0F + echo.x, echo.y, peak))) / carrier_depth + sync_level, 0.0F, 0.0F);
    };
    const bool airborne = clock.path.wiring == video_wiring_composite && (channel.carrier_noise > 0.0F || channel.echo > 0.0F || channel.beat > 0.0F);
    const float hum = channel.hum * clock.oscillator(channel.mains, row)(int(place)).y;
    const float3 added = channel.noise * clock.density(channel.bandwidth) * clock.grain(Disturbance::cable, int(place), row).xyz;
    return float4((airborne ? detected() : wires(int(place), row).xyz) + float3(hum, 0.0F, 0.0F) + added, 1.0F);
}

// --- [RECEIVER]

[[gnu::always_inline]] inline auto color_filter(const Raster_clock clock) { return symmetric(clock.pass(clock.path.receiver.band.chroma[0])); }

[[gnu::always_inline]] inline auto luma_filter(const Raster_clock clock) {
    const Low_pass whole = clock.pass(clock.path.receiver.band.luma);
    return symmetric(Low_pass{whole.cutoff * float4(1.0F, 0.5F, 1.0F, 1.0F), whole.delay, whole.lobes});
}

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto demodulated(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read wires) -> float4 {
    const Video_path path = clock.path;
    const Video_receiver receiver = path.receiver;
    const bool shared = path.wiring == video_wiring_composite;
    const bool heard = !shared || receiver.killer <= 0.0F || path.channel.carrier_noise < receiver.killer;
    const auto axes = clock.demodulation_axes(row);
    const auto mixed = [&](const int shift) {
        return filter(place + float(shift), [&](const int column) {
            const float4 held = wires(column, row);
            return float4(0.0F, path.wiring == video_wiring_component ? held.yz : 2.0F * (shared ? held.x : held.y) * axes(column), held.x);
        });
    };
    const uint kind = clock.order(row) & 1U;
    const int span = clock.sequential() ? int(metal::max(0.5F * clock.rate / metal::max(clock.width(receiver.band.chroma[0]), secam_swing), 1.0F)) : 0;
    const float4 before = mixed(-span / 2);
    const float4 after = span > 0 ? mixed(span - span / 2) : before;
    const float4 smooth = 0.5F * (before + after);
    const auto discriminated = [&] {
        const float slip = metal::fast::atan2(before.y * after.z - before.z * after.y, metal::dot(before.yz, after.yz)) / math_tau;
        const float level = slip * clock.rate / (float(span) * secam_deviation[kind]);
        return kind == 0U ? float2(level, 0.0F) : float2(0.0F, level);
    };
    const float2 color = span > 0 ? discriminated() : smooth.yz;
    return float4(wires(int(place), row).x - (shared ? metal::dot(smooth.yz, axes(int(place))) : 0.0F), heard ? color : float2(0.0F), smooth.w);
}

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto decoded(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read colors) -> float4 {
    const Video_receiver receiver = clock.path.receiver;
    const bool sequential = clock.sequential();
    const bool combs = sequential || (clock.path.wiring != video_wiring_component && receiver.comb > 0.0F);
    const float shared = clock.path.wiring == video_wiring_composite && !sequential ? receiver.comb_luma : 0.0F;
    const int apart = sequential ? 1 : int(metal::max(receiver.comb_lines, 1U));
    const auto axes = clock.demodulation_axes(row);
    const auto combed = [&](const int column, const float4 own) {
        const auto beside = [&] {
            const float4 upper = colors(column, clock.neighbor(row, -apart));
            const float4 lower = colors(column, clock.neighbor(row, apart));
            const float2 step = (float2(upper.w, lower.w) - own.w) * receiver.comb_caution;
            const float2 likeness = 1.0F / (1.0F + step * step);
            const float2 share = 0.5F * receiver.comb * metal::max(likeness.x, likeness.y) / (likeness.x + likeness.y) * likeness;
            return sequential ? own.yz + upper.yz : own.yz + share.x * (upper.yz - own.yz) + share.y * (lower.yz - own.yz);
        };
        return combs ? beside() : own.yz;
    };
    const float4 bands = filter(place, [&](const int column) {
        const float4 own = colors(column, row);
        return float4(own.x + (shared > 0.0F ? shared * metal::dot(own.yz - combed(column, own), axes(column)) : 0.0F));
    });
    const int lagging = int(place) - int(metal::rint(receiver.band.delay * clock.rate));
    return float4(bands.x + receiver.peaking * (bands.x - bands.y), combed(lagging, colors(lagging, row)), 1.0F);
}

// --- [TAPE]

static inline auto clipped(const Video_tape tape, const float level, const float least) -> float { return tape.clip > 0.0F ? metal::clamp(level, least, tape.clip) : level; }

template <typename Read>
[[gnu::always_inline]] static inline auto read_tape_signal(const Raster_clock clock, const int column, const uint row, const Read written) -> float4 {
    const Video_tape tape = clock.path.tape;
    const Video_raster raster = clock.path.standard.raster;
    const auto dropout_state = [&] {
        constexpr uint bins = 4U;
        constexpr uint bins_per_lifetime = 16U;
        constexpr uint retained_lifetimes = 8U;
        const float tick = raster.line / float(ticks_per_line);
        const float elapsed = (float(column) + 0.5F) / clock.rate + raster.lead;
        const float interval = metal::min(raster.line / float(bins), 1.0F / (tape.dropouts * float(bins_per_lifetime)));
        const uint ticks = uint(metal::ceil(metal::max(interval, tape.dropout_length / float(bins_per_lifetime)) / tick));
        const ulong phase = clock.order(row) * ticks_per_line + ulong(elapsed / tick);
        const ulong address = phase / ticks;
        const float period = float(ticks) * tick;
        const float offset = float(phase - address * ticks) * tick;
        const uint field = pcg(uint3(clock.path.seed, clock.path.generation, uint(Disturbance::dropout))).x;
        const float chance = -expm1(-tape.dropouts * period);
        return fold(
            Steps<bins_per_lifetime * retained_lifetimes + 1U>(metal::ceil(float(retained_lifetimes) * tape.dropout_length / period) + 1.0F),
            0U,
            [&](const uint behind, const uint prior) {
                const ulong at = address - behind;
                const float4 draw = unit_draws(pcg(uint4(uint(at), uint(at >> 32U), field, 0U)));
                const float since = offset + (float(behind) - draw.y) * period;
                const bool lost = draw.x < chance && since >= 0.0F && since < -tape.dropout_length * metal::log(draw.z);
                return prior | (lost ? draw.w < tape.compensation ? 2U : 1U : 0U);
            },
            [](const uint state) { return (state & 1U) == 0U; });
    };
    const uint dropout = tape.dropouts > 0.0F && tape.dropout_length > 0.0F ? dropout_state() : 0U;
    const float4 held = written(column, dropout == 2U ? clock.neighbor(row, -1) : row);
    const float strength = (dropout & 1U) != 0U ? 0.0F : clock.tracked(row);
    const float clarity = strength / metal::max(tape.carrier_noise, FLT_EPSILON);
    const float spread = M_SQRT1_2_F * tape.carrier_noise * metal::sqrt(clock.rate / ((1.0F - sync_level) * tape.deviation + 2.0F * clock.width(tape.band.luma)));
    const float4 grain = clock.grain(Disturbance::carrier, column, row);
    const auto turns = [&](const float2 drift) { return metal::fast::atan2(spread * drift.y, strength + spread * drift.x) / math_tau; };
    const float slip = spread > 0.0F ? turns(grain.xy) - turns(clock.grain(Disturbance::carrier, column - 1, row).xy) : 0.0F;
    const float2 luma = held.xw * -expm1(-clarity * clarity) + float2(0.0F, (slip - metal::rint(slip)) * clock.rate / tape.deviation);
    return float4(luma.x, strength * held.yz + tape.chroma_noise * clock.density(tape.band.chroma[0]) * grain.zw, luma.y);
}

[[gnu::always_inline]] inline auto recording_filter(const Raster_clock clock) {
    const Video_tape tape = clock.path.tape;
    const float decay = metal::exp(-1.0F / (tape.emphasis_time * clock.rate));
    const float quick = decay / (1.0F + tape.emphasis * (1.0F - decay));
    const auto lift = [=](const float after) { return float4(after > 0.0F ? (quick - decay) * metal::powr(quick, after - 1.0F) : 1.0F); };
    return Filter{0, tape.emphasis > 0.0F ? int(metal::min(-settling / metal::log(quick), float(video_reach_limit))) : 0, lift};
}

[[gnu::always_inline]] inline auto playback_filter(const Raster_clock clock) {
    const Video_tape tape = clock.path.tape;
    const Low_pass pass = clock.pass(tape.band);
    const float lag = tape.emphasis_time * clock.rate;
    const float lifted = tape.emphasis * -expm1(-1.0F / lag);
    const auto response = [=](const float after) {
        const float4 direct = pass(after);
        const float late = lifted * metal::smoothstep(-0.5F, 0.5F, pass.cutoff.x * after) * metal::fast::exp(-metal::max(after, 0.0F) / lag);
        return float4(direct.xyz, 2.0F * pass.cutoff.x * direct.x + late);
    };
    return Filter{-pass.reach(), metal::max(pass.reach(), tape.emphasis > 0.0F ? int(metal::min(settling * lag, float(2 * video_reach_limit))) : 0), response};
}

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto recorded(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read signal) -> float4 {
    const Video_tape tape = clock.path.tape;
    return read_tape_signal(clock, int(place), row, [&](const int column, const uint source) {
        const float luma = filter(float(column) + 0.5F, [&](const int past) { return float4(signal(past, source).x); }).x;
        return float4(0.0F, signal(column, source).yz, clipped(tape, luma, 1.0F + sync_level - tape.clip));
    });
}

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto played(const Raster_clock clock, const thread Shape& filter, const float place, const uint row, const Read track) -> float4 {
    const Video_tape tape = clock.path.tape;
    const int oldest = int(metal::floor(place)) + filter.first;
    const uint above = clock.neighbor(row, -1);
    const float4 heard = filter(place, [&](const int column) {
        const float4 own = track(column, row);
        return tape.comb > 0.0F && column >= oldest ? float4(own.x, metal::mix(own.yz, track(column, above).yz, tape.comb), own.w) : own;
    });
    return float4(clipped(tape, heard.x + heard.w, sync_level), rotation(clock.wander(Disturbance::hue, tape.hue_noise, 1.0F, row)) * heard.yz, 1.0F);
}

// --- [TIMING]

[[gnu::always_inline]] static inline auto line_error(const Raster_clock clock, const uint row) -> float {
    const Video_raster raster = clock.path.standard.raster;
    const Video_transport transport = clock.path.tape.transport;
    const uint field = clock.field(row);
    const uint previous = (field + clock.fields() - 1U) % clock.fields();
    const float after = float(row / clock.fields()) + transport.head_lines;
    const float since = after - float(clock.lines_in_field(field, raster.active));
    const float age = since >= 0.0F ? since : after + float(clock.lines_in_field(previous, raster.lines) - clock.lines_in_field(previous, raster.active));
    const float envelope = metal::max(clock.tracked(row), FLT_EPSILON);
    const float edge = 0.5F * metal::min(clock.path.channel.carrier_noise, 1.0F) / clock.width(clock.path.channel.bandwidth);
    const float error = transport.head_step * metal::exp(-age / metal::max(clock.path.receiver.flywheel, FLT_EPSILON)) + clock.steadied(Disturbance::sync, edge, row)
                        + clock.wander(Disturbance::wow, transport.wow, transport.wow_lines, row) + clock.wander(Disturbance::jitter, transport.jitter / (envelope * envelope), 1.0F, row);
    return metal::clamp(error, -raster.line, raster.line);
}

template <typename Read>
[[gnu::always_inline]] static inline auto render_scan_sample(const Raster_clock clock, const float place, const uint output, const Read component) -> float3 {
    const Video_receiver receiver = clock.path.receiver;
    const Video_raster raster = clock.path.standard.raster;
    const float line = float(clock.line(output));
    const float rolled = metal::rint(metal::fract(receiver.vertical_roll) * float(raster.lines));
    const float elapsed = (place / clock.rate - line_error(clock, output) + raster.lead) / raster.line + line * receiver.horizontal_slip + rolled;
    const float whole = metal::floor(elapsed);
    const float within = (elapsed - whole) * raster.line - raster.lead;
    const int count = int(raster.lines);
    const int line_index = int(line + whole) % count;
    const uint row = clock.row(uint((line_index + count) % count));
    const float4 held = within >= 0.0F && within < raster.picture && row < raster.active ? component(within * clock.rate, row) : clock.blank(within);
    const float contrast = metal::exp2(receiver.contrast);
    const float3 drive = rgb_of(float3(metal::fma(held.x, contrast, receiver.brightness), held.yz * contrast * metal::exp2(receiver.saturation)));
    return metal::powr(metal::max(drive, 0.0F), receiver.gamma);
}

[[gnu::always_inline]] inline auto no_filter(const Raster_clock clock) { return Filter{0, -1, clock.pass(0.0F)}; }

template <typename Shape, typename Read>
[[gnu::always_inline]] inline auto synchronized(const Raster_clock clock, const thread Shape&, const float place, const uint row, const Read signal) -> float4 {
    const auto between = symmetric(clock.pass(0.0F));
    return float4(render_scan_sample(clock, place, row, [&](const float moved, const uint source) { return between(moved, [&](const int column) { return signal(column, source); }); }), 1.0F);
}

}

#endif
