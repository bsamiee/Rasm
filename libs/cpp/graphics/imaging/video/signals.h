#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum {
    video_lanes = 128,
    video_reach_limit = 128,
    video_tap_limit = 3 * video_reach_limit + 1,
    video_window_limit = video_lanes + video_tap_limit - 1,
    video_phase_lanes = 32,
    video_sample_limit = 4096,
    video_line_limit = 2048,
    video_settling_lines = 64,
    video_link_limit = 8,
    video_copy_limit = 64
};

typedef enum __attribute__((enum_extensibility(closed))) Video_color_system : uint32_t { video_color_system_ntsc, video_color_system_pal, video_color_system_secam } Video_color_system;

typedef enum __attribute__((enum_extensibility(closed))) Video_wiring : uint32_t {
    video_wiring_composite MEANING("One wire for luma, sync and the color carrier"),
    video_wiring_separate MEANING("One for luma and sync, one for the color carrier"),
    video_wiring_component MEANING("One for luma and sync, one for each color difference")
} Video_wiring;

// --- [STANDARD]

typedef enum __attribute__((enum_extensibility(closed))) Video_scan_mode : uint32_t { video_scan_mode_progressive = 1U, video_scan_mode_top_first, video_scan_mode_bottom_first } Video_scan_mode;

typedef struct SUBJECT(tone) Video_raster {
    float line PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Time from one line to the next, the width of every signal texture");
    float picture PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Part of a line that holds picture");
    float lead PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Time from the sync edge, where a line starts, to the picture");
    float sync PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Length of the sync pulse");
    uint32_t lines MEANING("Lines of a frame, blanked ones among them, the height of every signal texture");
    uint32_t active MEANING("Lines of a frame that hold picture, the last ones of each field");
    uint32_t field_sync MEANING("Lines of long sync pulses that open a field");
    Video_scan_mode scan MEANING("Progressive scan or the order of interlaced fields");
} Video_raster;

typedef struct Video_carrier {
    Video_color_system system MEANING("How color rides on the carrier");
    uint32_t cycles MEANING("Whole carrier cycles in a run of lines");
    uint32_t run MEANING("Lines in that run");
} Video_carrier;

typedef struct SUBJECT(tone) Video_band {
    float luma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Luma bandwidth at half amplitude, 0 without limit");
    packed_float2 chroma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Bandwidth of the wide and the narrow color axis at half amplitude, 0 without limit") LANES("wide", "narrow") USUAL(3e5F, 1.5e6F);
    float axis PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the wide color axis from V, 33 degrees for I and Q");
    float lobes PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Half cycles of ringing kept on each side of an edge, up to 1 none and more a sharper cutoff");
    float delay PARAMETER(parameter_unit_second, -1e-5F, 1e-5F, "Time color lags behind luma") USUAL(0.0F, 6e-7F);
} Video_band;

typedef struct SUBJECT(tone) Video_standard {
    Video_raster raster;
    Video_carrier carrier;
    Video_band band MEANING("Bandwidth of the signal the camera sends");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light the camera assumes");
} Video_standard;

typedef struct Video_signal {
    Video_standard standard;
    Video_wiring wiring MEANING("Wires the signal is on here");
    uint32_t frame MEANING("Frames since the start");
    uint32_t place MEANING("Stages passed before this one, which keeps the draws of like stages apart");
    uint32_t seed MEANING("Draw of noise and dropouts");
} Video_signal;

// --- [CAMERA]

typedef struct SUBJECT(tone) Video_camera {
    float exposure PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Stops the scene is exposed by") USUAL(-4.0F, 4.0F);
    float clip PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Signal level highlights are cut at, picture white at 1 and 0 without limit") USUAL(0.8F, 1.2F);
    float setup PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Level of black over blanking, 0.075 in North America");
    float detail PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Boost of edges across and down, whose outlines give a studio camera away") USUAL(0.0F, 1.5F);
    float detail_time PARAMETER(parameter_unit_second, 0.0F, 1e-5F, "Width of those outlines along a line") USUAL(1e-7F, 6e-7F);
    float lag PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time a pickup tube takes to let go of 1 - 1/e of the last picture, 0 for a chip") USUAL(0.0F, 0.2F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise of the camera over picture white") USUAL(0.0F, 0.05F);
    packed_float2 red PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the red tube against the green one in picture heights") LANES("right", "down") USUAL(-0.01F, 0.01F);
    packed_float2 blue PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the blue tube against the green one in picture heights") LANES("right", "down") USUAL(-0.01F, 0.01F);
} Video_camera;

// --- [PATCH]

typedef struct SUBJECT(tone) Video_patch {
    float gain PARAMETER(parameter_unit_one, -9.0F, 7.0F, "Gain of the signal and its sync less 1, -1 silencing it and -2 turning it upside down") USUAL(-2.0F, 2.0F);
    float bias PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Level added, picture white at 1 and the tip of sync at -0.4") USUAL(-0.5F, 0.5F);
    float fold PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Level the waveform turns back from on both sides of black, 0 for none") USUAL(0.2F, 1.0F);
    float smear PARAMETER(parameter_unit_one, -0.9F, 8.0F, "Weight of the tail a level leaves behind it, less than 0 an overshoot") USUAL(0.0F, 2.0F);
    float smear_time PARAMETER(parameter_unit_second, 0.0F, 1e-4F, "Time that tail falls to 1/e in") USUAL(2e-7F, 8e-6F);
    float ringing PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Frequency the tail swings at, 0 for an even one") USUAL(0.0F, 3e6F);
    float oscillator PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Level of an oscillator added to the signal") USUAL(0.0F, 0.5F);
    float frequency PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Frequency of it. Multiples of the line rate stand still as upright bars, those of the field rate as level ones");
    float mix PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Level of the driving signal added") USUAL(-1.0F, 1.0F);
    float product PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the signal multiplied by the driving one");
    float key PARAMETER(parameter_unit_one, -1.0F, 2.0F, "Level of the driving signal it takes the place of this one above");
    float key_width PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Range of levels the change takes, 0 without a key") USUAL(0.0F, 0.2F);
    float pull PARAMETER(parameter_unit_second, -1e-3F, 1e-3F, "Time a line is moved by where the driving signal is white") USUAL(-1e-5F, 1e-5F);
    uint32_t kept_sync MEANING("1 where sync and burst pass untouched, as through a mixer that puts them back");
} Video_patch;

// --- [CHANNEL]

typedef struct SUBJECT(tone) Video_channel {
    Video_wiring wiring MEANING("Wires between two devices, which decide what color and luma share");
    float loss PARAMETER(parameter_unit_one, -8.0F, 20.0F, "Halvings of the signal on the way") USUAL(0.0F, 2.0F);
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Receiver noise over the carrier, more than 1 an empty channel") USUAL(0.0F, 0.3F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise added on the cable over picture white") USUAL(0.0F, 0.1F);
    float bandwidth PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Bandwidth of the cable, or of the receiver before its detector, 0 without limit");
    float echo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of a reflected wave against the direct one");
    float echo_delay PARAMETER(parameter_unit_second, 0.0F, 5e-5F, "Time the reflected wave arrives late") USUAL(0.0F, 5e-6F);
    float echo_phase PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Carrier phase of the reflected wave, a half turn making a dark ghost");
    float beat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of another transmitter in the channel");
    float beat_frequency PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Distance of the other carrier from the picture carrier");
    float hum PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mains voltage left on the signal");
    float mains PARAMETER(parameter_unit_hertz, 0.0F, 400.0F, "Mains frequency");
} Video_channel;

// --- [DECODER]

typedef struct SUBJECT(tone) Video_decoder {
    Video_band band;
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color averaged with neighboring lines");
    float comb_luma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the carrier the comb takes from luma, a trap taking the rest");
    float comb_caution PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Weight the comb gives up for each step of luma between lines, 0 combing always");
    uint32_t comb_lines MEANING("Lines of a field between taps of the comb, 0 or 1 for the next line and 2 for PAL");
    float peaking PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Boost of fine luma, the sharpness control");
} Video_decoder;

// --- [TAPE]

typedef struct SUBJECT(motion) Video_transport {
    float head_step PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time a line jumps by where one head takes over from the other, which stretched tape gives back over the field");
    float head_lines PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Lines before the end of a field where one head takes over from the other, at any height of the picture") USUAL(0.0F, 20.0F);
    float head_bow PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time lines lean the other way in the middle of a pass, as where the guide that presses tape to the heads stands wrong")
        USUAL(-1e-5F, 1e-5F);
    float switch_sway PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Deviation in lines of the place where the heads change, as with a servo that hunts") USUAL(0.0F, 40.0F);
    float switch_rate PARAMETER(parameter_unit_hertz, 0.0F, 60.0F, "Swings of that place a second") USUAL(1.0F, 8.0F);
    uint32_t passes PARAMETER(parameter_unit_one, 0U, 64U, "Passes of a head that write one field, 0 or 1 for a slanted track and more for quadruplex tape, whose heads cross it") USUAL(1.0F, 20.0F);
    uint32_t heads PARAMETER(parameter_unit_one, 0U, 8U, "Heads that take turns, 0 for 2") USUAL(2.0F, 4.0F);
    float jitter PARAMETER(parameter_unit_second, 0.0F, 1e-5F, "Deviation of line timing");
    float wow PARAMETER(parameter_unit_second, 0.0F, 3e-5F, "Slow swing of line timing from stretched tape");
    float wow_lines PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Lines one swing spans");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost where the head leaves its track");
    float tracking_position PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of that band down the field");
    float tracking_height PARAMETER(parameter_unit_one, 1e-4F, 1.0F, "Extent of that band as a share of the field");
    float clog PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost by one of the heads, which leaves each of its passes in noise");
    float correction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the timing error a time base corrector takes out");
    float driven_time PARAMETER(parameter_unit_second, -1e-4F, 1e-4F, "Time a line is moved by where the driving picture is white along it") USUAL(-1e-5F, 1e-5F);
    float driven_tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost where the driving picture is white");
} Video_transport;

typedef struct SUBJECT(age) Video_tape {
    Video_decoder input MEANING("How the deck tells color from luma on composite or separate wires");
    Video_band band;
    Video_transport transport;
    float deviation PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Swing of the luma carrier from black to white, 0 for no tape") USUAL(5e5F, 5e6F);
    float emphasis PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boost of fine luma before recording, less 1");
    float emphasis_time PARAMETER(parameter_unit_second, 1e-8F, 1e-4F, "Time constant of that boost");
    float clip PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boosted level the recorder clips at, which smears bright edges, 0 without limit");
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tape noise over the recorded carrier, which gives fine luma noise and near 1 clicks") USUAL(0.005F, 0.1F);
    float chroma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color noise on a good track") USUAL(0.002F, 0.03F);
    float hue_noise PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue from line to line");
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color taken from the line above, in PAL the second one above, against crosstalk between tracks. SECAM takes none");
    float dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes of missing oxide passing the head each second") USUAL(0.0F, 600.0F);
    float driven_dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes added each second where the driving picture is white") USUAL(0.0F, 6000.0F);
    float dropout_length PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Mean time a dropout hides the signal");
    float compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dropouts the player fills with the line above");
} Video_tape;

// --- [RECEIVER]

typedef struct SUBJECT(tone) Video_receiver {
    Video_decoder decoder;
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wrong level the set takes out, which it reads from the depth of sync");
    float color_gain PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Most gain given to weak color to bring its burst back, 0 without color control") USUAL(1.0F, 8.0F);
    float killer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full burst below which color shuts off, 0 never");
    float hue PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the color decoder");
    float saturation PARAMETER(parameter_unit_one, -8.0F, 3.0F, "Doublings of color");
    float contrast PARAMETER(parameter_unit_one, -8.0F, 3.0F, "Doublings of the picture");
    float brightness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Level added to black");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light of the set");
    float flywheel PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Lines the horizontal oscillator takes to follow an error") USUAL(1.0F, 40.0F);
    float horizontal_slip PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Lines a free horizontal oscillator gains on each line") USUAL(-0.02F, 0.02F);
    float vertical_flywheel PARAMETER(
        parameter_unit_one, 0.0F, 1000.0F, "Fields the vertical oscillator takes to follow an error, by which a picture that lost its hold eases back to its place. 0 ends a sweep at the pulse itself")
        USUAL(0.0F, 20.0F);
    float vertical_slip PARAMETER(parameter_unit_one, -200.0F, 200.0F, "Lines a free field lasts past a true one, less than 0 out of reach of a pulse that ends the sweep itself") USUAL(0.0F, 30.0F);
    float vertical_roll PARAMETER(parameter_unit_one, -1000.0F, 1000.0F, "Fields the picture stands away from its place");
} Video_receiver;

// --- [PATH]

typedef enum __attribute__((enum_extensibility(closed))) Video_drive : uint32_t {
    video_drive_none,
    video_drive_first,
    video_drive_second,
    video_drive_third,
    video_drive_fourth,
    video_drive_shown MEANING("The picture the set drew a frame before")
} Video_drive;

typedef struct SUBJECT(tone) Video_link {
    Video_patch patch MEANING("Bend of the signal before it leaves");
    Video_channel channel MEANING("Wires or air it crosses");
    Video_tape tape MEANING("Tape it is copied to at their end, played into the wires of the next link, or of this one where it is the last");
    Video_drive drive MEANING("Picture that drives the patch and the tape");
    uint32_t copies PARAMETER(parameter_unit_one, 0U, video_copy_limit, "Times the signal goes through the link, each on the result of the one before. 0 leaves the link out");
} Video_link;

typedef struct SUBJECT(tone) Video_path {
    Video_standard standard;
    Video_camera camera;
    Video_link links[video_link_limit];
    Video_receiver receiver;
    float samples PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Samples in one cycle of the color carrier, 0 for 4") USUAL(3.0F, 8.0F);
    uint32_t seed MEANING("Draw of noise and dropouts");
} Video_path;

static_assert(sizeof(Video_standard) == 72U && alignof(Video_standard) == 4U);
static_assert(sizeof(Video_signal) == 88U && alignof(Video_signal) == 4U);
static_assert(sizeof(Video_camera) == 44U && alignof(Video_camera) == 4U);
static_assert(sizeof(Video_patch) == 56U && alignof(Video_patch) == 4U);
static_assert(sizeof(Video_channel) == 48U && alignof(Video_channel) == 4U);
static_assert(sizeof(Video_decoder) == 44U && alignof(Video_decoder) == 4U);
static_assert(sizeof(Video_receiver) == 96U && alignof(Video_receiver) == 4U);
static_assert(sizeof(Video_transport) == 68U && alignof(Video_transport) == 4U);
static_assert(sizeof(Video_tape) == 184U && alignof(Video_tape) == 4U);
static_assert(sizeof(Video_link) == 296U && alignof(Video_link) == 4U);
static_assert(sizeof(Video_path) == 2588U && alignof(Video_path) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [STANDARDS]

PRESET Video_raster video_raster_525 = {
    .line = 63.5556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 525U, .active = 480U, .field_sync = 3U, .scan = video_scan_mode_top_first
};
PRESET Video_raster video_raster_262 = {
    .line = 63.5556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 262U, .active = 240U, .field_sync = 3U, .scan = video_scan_mode_progressive
};
PRESET Video_raster video_raster_625 = {.line = 64e-6F, .picture = 51.95e-6F, .lead = 10.4e-6F, .sync = 4.7e-6F, .lines = 625U, .active = 576U, .field_sync = 3U, .scan = video_scan_mode_top_first};

PRESET Video_carrier video_carrier_ntsc = {.system = video_color_system_ntsc, .cycles = 455U, .run = 2U};

PRESET Video_band video_band_ntsc = {.luma = 4.2e6F, .chroma = {1.3e6F, 0.5e6F}, .axis = 0.5759587F, .lobes = 3.0F};
PRESET Video_band video_band_pal = {.luma = 5e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 3.0F};
PRESET Video_band video_band_pal_narrow = {.luma = 4.2e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 3.0F};
PRESET Video_band video_band_secam = {.luma = 3.8e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 4.0F};

PRESET Video_standard video_standard_ntsc = {.raster = video_raster_525, .carrier = video_carrier_ntsc, .band = video_band_ntsc, .gamma = 2.2F};
PRESET Video_standard video_standard_ntsc_progressive = {.raster = video_raster_262, .carrier = video_carrier_ntsc, .band = video_band_ntsc, .gamma = 2.2F};
PRESET Video_standard video_standard_nes = {
    .raster = {.line = 63.5114e-6F, .picture = 47.68e-6F, .lead = 11.9e-6F, .sync = 4.7e-6F, .lines = 262U, .active = 240U, .field_sync = 3U, .scan = video_scan_mode_progressive},
    .carrier = {.system = video_color_system_ntsc, .cycles = 682U, .run = 3U},
    .gamma = 2.2F
};
PRESET Video_standard video_standard_pal = {.raster = video_raster_625, .carrier = {.system = video_color_system_pal, .cycles = 709379U, .run = 2500U}, .band = video_band_pal, .gamma = 2.2F};
PRESET Video_standard video_standard_pal_m = {.raster = video_raster_525, .carrier = {.system = video_color_system_pal, .cycles = 909U, .run = 4U}, .band = video_band_pal_narrow, .gamma = 2.2F};
PRESET Video_standard video_standard_pal_n = {.raster = video_raster_625, .carrier = {.system = video_color_system_pal, .cycles = 573129U, .run = 2500U}, .band = video_band_pal_narrow, .gamma = 2.2F};
PRESET Video_standard video_standard_secam = {.raster = video_raster_625, .carrier = {.system = video_color_system_secam, .cycles = 272U, .run = 1U}, .band = video_band_secam, .gamma = 2.2F};

// --- [CAMERAS]

PRESET Video_camera video_camera_studio = {.clip = 1.1F, .detail = 0.6F, .detail_time = 1.4e-7F, .noise = 0.003F};
PRESET Video_camera video_camera_vidicon = {.clip = 1.0F, .detail = 0.3F, .detail_time = 2e-7F, .lag = 0.09F, .noise = 0.012F, .red = {0.0015F, 0.0F}, .blue = {-0.002F, 0.001F}};
PRESET Video_camera video_camera_camcorder = {.clip = 0.95F, .detail = 1.1F, .detail_time = 3e-7F, .noise = 0.02F};

// --- [PATCHES]

PRESET Video_patch video_patch_inverted = {.gain = -2.0F, .bias = 0.4F};
PRESET Video_patch video_patch_folded = {.gain = 1.2F, .fold = 0.55F, .kept_sync = 1U};
PRESET Video_patch video_patch_smeared = {.smear = 1.6F, .smear_time = 4e-6F};
PRESET Video_patch video_patch_ringing = {.smear = 0.7F, .smear_time = 1.2e-6F, .ringing = 1.8e6F};
PRESET Video_patch video_patch_oscillating = {.oscillator = 0.35F, .frequency = 94.4e3F, .kept_sync = 1U};
PRESET Video_patch video_patch_pulled = {.pull = 6e-6F, .kept_sync = 1U};
PRESET Video_patch video_patch_feedback = {.mix = 0.85F, .kept_sync = 1U};

// --- [CHANNELS]

PRESET Video_channel video_channel_cable = {.noise = 0.002F};
PRESET Video_channel video_channel_long_cable = {.loss = 0.5F, .noise = 0.01F, .bandwidth = 3.2e6F, .hum = 0.03F, .mains = 60.0F};
PRESET Video_channel video_channel_antenna = {.carrier_noise = 0.025F, .bandwidth = 4.2e6F, .echo = 0.18F, .echo_delay = 1.6e-6F, .echo_phase = 0.4F};
PRESET Video_channel video_channel_fringe = {
    .carrier_noise = 0.2F, .bandwidth = 4.2e6F, .echo = 0.12F, .echo_delay = 2.4e-6F, .echo_phase = 2.6F, .beat = 0.03F, .beat_frequency = 0.92e6F, .hum = 0.02F, .mains = 60.0F
};
PRESET Video_channel video_channel_empty = {.carrier_noise = 100.0F, .bandwidth = 4.2e6F};

// --- [DECODERS]

PRESET Video_decoder video_decoder_trap = {.band = {.luma = 3e6F, .chroma = {5e5F, 5e5F}, .lobes = 2.0F, .delay = 1.2e-7F}};
PRESET Video_decoder video_decoder_comb = {.band = {.luma = 4.2e6F, .chroma = {6e5F, 6e5F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 8.0F};
PRESET Video_decoder video_decoder_delay_line = {.band = {.luma = 3.8e6F, .chroma = {8e5F, 8e5F}, .lobes = 2.0F}, .comb = 1.0F};
PRESET Video_decoder video_decoder_studio = {.band = {.luma = 6e6F, .chroma = {1.3e6F, 1.3e6F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 12.5F};

// --- [TAPES]

PRESET Video_transport video_transport_vhs = {.head_step = 4e-6F, .head_lines = 7.0F, .jitter = 2e-8F, .wow = 4e-8F, .wow_lines = 60.0F};
PRESET Video_transport video_transport_vhs_long_play = {.head_step = 7e-6F, .head_lines = 7.0F, .jitter = 5e-8F, .wow = 1.2e-7F, .wow_lines = 60.0F};

PRESET Video_tape video_tape_vhs = {
    .input = video_decoder_trap,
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
    .input = video_decoder_trap,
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
    .input = video_decoder_comb,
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
    .input = video_decoder_studio,
    .band = {.luma = 4.5e6F, .chroma = {1.5e6F, 1.5e6F}, .lobes = 3.0F},
    .transport = {.correction = 1.0F},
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
    .decoder = {.band = {.luma = 3e6F, .chroma = {5e5F, 5e5F}, .lobes = 2.0F, .delay = 1.2e-7F}, .peaking = 0.5F},
    .leveling = 0.8F,
    .color_gain = 4.0F,
    .killer = 0.12F,
    .saturation = 0.14F,
    .gamma = 2.4F,
    .flywheel = 6.0F,
    .vertical_slip = 9.0F
};
PRESET Video_receiver video_receiver_comb = {
    .decoder = {.band = {.luma = 4.2e6F, .chroma = {6e5F, 6e5F}, .lobes = 2.0F}, .comb = 1.0F, .comb_luma = 1.0F, .comb_caution = 8.0F, .peaking = 0.3F},
    .leveling = 0.9F,
    .color_gain = 4.0F,
    .killer = 0.12F,
    .gamma = 2.4F,
    .flywheel = 6.0F,
    .vertical_slip = 9.0F
};
PRESET Video_receiver video_receiver_pal = {
    .decoder = {.band = {.luma = 3.8e6F, .chroma = {8e5F, 8e5F}, .lobes = 2.0F}, .comb = 1.0F, .peaking = 0.3F},
    .leveling = 0.9F,
    .color_gain = 4.0F,
    .killer = 0.12F,
    .gamma = 2.4F,
    .flywheel = 6.0F,
    .vertical_slip = 9.0F
};
PRESET Video_receiver video_receiver_monitor = {.decoder = video_decoder_studio, .color_gain = 1.0F, .killer = 0.05F, .gamma = 2.4F, .flywheel = 6.0F, .vertical_slip = 9.0F};

// --- [PATHS]

PRESET Video_path video_path_ntsc = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_comb = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_comb};
PRESET Video_path video_path_console = {.standard = video_standard_nes, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_pal = {.standard = video_standard_pal, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_pal};
PRESET Video_path video_path_secam = {.standard = video_standard_secam, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_pal};
PRESET Video_path video_path_antenna = {
    .standard = video_standard_ntsc, .camera = video_camera_studio, .links = {{.channel = video_channel_antenna, .copies = 1U}}, .receiver = video_receiver_portable
};
PRESET Video_path video_path_fringe = {.standard = video_standard_ntsc, .camera = video_camera_studio, .links = {{.channel = video_channel_fringe, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_empty = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_empty, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_vhs_long_play = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs_long_play, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_super_vhs = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_super_vhs, .copies = 1U}, {.channel = {.wiring = video_wiring_separate, .noise = 0.002F}, .copies = 1U}},
    .receiver = video_receiver_comb
};
PRESET Video_path video_path_betacam_sp = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_betacam_sp, .copies = 1U}, {.channel = {.wiring = video_wiring_component, .noise = 0.002F}, .copies = 1U}},
    .receiver = video_receiver_monitor
};
PRESET Video_path video_path_taped_broadcast = {
    .standard = video_standard_ntsc,
    .camera = video_camera_studio,
    .links = {{.channel = video_channel_antenna, .tape = video_tape_vhs, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_third_generation = {
    .standard = video_standard_ntsc,
    .camera = video_camera_camcorder,
    .links =
        {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs, .copies = 1U},
            {.channel = video_channel_cable, .tape = video_tape_vhs_long_play, .copies = 2U},
            {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_inverted_sync = {
    .standard = video_standard_ntsc, .links = {{.patch = video_patch_inverted, .channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable
};
PRESET Video_path video_path_feedback = {
    .standard = video_standard_ntsc,
    .camera = video_camera_vidicon,
    .links = {{.patch = video_patch_feedback, .channel = video_channel_cable, .drive = video_drive_shown, .copies = 1U}},
    .receiver = video_receiver_portable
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

enum class Disturbance : uint { camera, receiver, cable, jitter, wow, head_switch, carrier, dropout, hue, count };

static inline auto phasor(const float turns) -> float2 {
    float cosine;
    const float sine = metal::fast::sincos(math_tau * (turns - metal::rint(turns)), cosine);
    return float2(cosine, sine);
}

static inline auto turned(const float2 color, const float2 turn) -> float2 { return float2(metal::dot(color, float2(turn.x, -turn.y)), metal::dot(color, turn.yx)); }

static inline auto floored(const int numerator, const int denominator) -> int { return numerator >= 0 ? numerator / denominator : -((denominator - 1 - numerator) / denominator); }

// --- [FILTERS]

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

struct Tail {
    float weight;
    float decay;
    float cycles;

    auto operator()(const float after) const -> float4 {
        return float4(after < 0.5F ? 1.0F : weight * -expm1(-decay) * metal::exp(-decay * (after - 1.0F)) * metal::fast::cos(math_tau * cycles * after));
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

static inline auto symmetric(const Low_pass pass) { return Filter{-pass.reach(), pass.reach(), pass}; }

// --- [CLOCK]

struct Scanlines {
    metal::texture2d<float, metal::access::read> signal;

    [[gnu::always_inline]] auto operator()(const int column, const int line) const -> float4 {
        const int2 extent = int2(texture_extent(signal));
        const int past = floored(column, extent.x);
        const int row = line + past;
        return signal.read(uint2(int2(column - past * extent.x, row - floored(row, extent.y) * extent.y)));
    }
};

struct Raster_clock {
    Video_signal signal;
    float rate;

    [[gnu::always_inline]] static auto of(const Video_signal signal, const uint width) -> Raster_clock { return {signal, float(width) / signal.standard.raster.line}; }

    // --- [BANDS]

    auto width(const float hertz) const -> float { return hertz > 0.0F ? metal::min(hertz, 0.5F * rate) : 0.5F * rate; }

    auto density(const float hertz) const -> float { return metal::sqrt(0.5F * rate / width(hertz)); }

    auto pass(const float hertz, const float lobes) const -> Low_pass { return {float4(width(hertz) / rate), float4(0.0F), metal::max(lobes, 1.0F)}; }

    auto pass(const Video_band band) const -> Low_pass {
        return {float4(width(band.luma), width(band.chroma[0]), width(band.chroma[1]), width(band.chroma[0])) / rate, float4(0.0F, float3(band.delay * rate)), metal::max(band.lobes, 1.0F)};
    }

    auto between() const { return symmetric(pass(0.0F, 2.0F)); }

    // --- [LINES]

    auto fields() const -> uint { return signal.standard.raster.scan == video_scan_mode_top_first || signal.standard.raster.scan == video_scan_mode_bottom_first ? 2U : 1U; }

    auto field_start(const uint field) const -> uint { return field * ((signal.standard.raster.lines + fields() - 1U) / fields()); }

    auto field(const uint line) const -> uint { return uint(fields() > 1U && line >= field_start(1U)); }

    auto field_lines(const uint field) const -> uint { return (field + 1U < fields() ? field_start(1U) : signal.standard.raster.lines) - field_start(field); }

    auto parity(const uint field) const -> uint { return field ^ uint(signal.standard.raster.scan == video_scan_mode_bottom_first); }

    auto top(const uint field) const -> uint { return field_lines(field) - (signal.standard.raster.active + fields() - 1U - parity(field)) / fields(); }

    auto within(const uint line) const -> uint { return line - field_start(field(line)); }

    auto row(const uint line) const -> int {
        const uint held = field(line);
        return within(line) >= top(held) ? int((within(line) - top(held)) * fields() + parity(held)) : -1;
    }

    auto order(const uint line) const -> ulong { return ulong(signal.frame) * signal.standard.raster.lines + line; }

    auto along(const int column) const -> float { return ((float(column) + 0.5F) / rate - signal.standard.raster.lead) / signal.standard.raster.picture; }

    auto seen(const int column, const uint line) const -> bool {
        const float place = along(column);
        return row(line) >= 0 && place >= 0.0F && place < 1.0F;
    }

    // --- [BLANKING]

    auto burst() const -> float2 {
        switch (signal.standard.carrier.system) {
        case video_color_system_ntsc:
            return float2(-burst_level, 0.0F);
        case video_color_system_pal:
            return burst_level * M_SQRT1_2_F * float2(-1.0F, 1.0F);
        case video_color_system_secam:
            return float2(0.0F);
        }
    }

    auto blank(const int column, const uint line) const -> float4 {
        const Video_raster raster = signal.standard.raster;
        const float time = (float(column) + 0.5F) / rate;
        const bool broad = within(line) < raster.field_sync;
        const bool low = time < (broad ? raster.line - raster.sync : raster.sync);
        const bool bursting = !broad && time >= burst_span.x && time < burst_span.y;
        return float4(low ? sync_level : 0.0F, bursting ? burst() : float2(0.0F), 1.0F);
    }

    // --- [DISTURBANCES]

    auto noise(const Disturbance kind) const -> uint { return pcg(uint3(signal.seed, signal.frame, uint(Disturbance::count) * signal.place + uint(kind))).x; }

    auto grain(const Disturbance kind, const int column, const uint line) const -> float4 { return uniform_width * (unit_draws(int2(column, int(line)), noise(kind)) - 0.5F); }

    auto lasting(const Disturbance kind) const -> uint { return pcg(uint3(signal.seed, signal.place, uint(kind))).x; }

    auto wander(const Disturbance kind, const float amount, const float lines, const uint line) const -> float {
        const ulong tick = order(line) * ticks_per_line;
        const uint interval = uint(metal::max(lines, 1.0F) * float(ticks_per_line));
        const ulong cell = tick / interval;
        const float share = float(tick - cell * interval) / float(interval);
        const uint stream = lasting(kind);
        const auto drawn = [&](const ulong at) { return normal_draws(int4(int(uint(at)), int(uint(at >> 32U)), 0, 0), stream).x; };
        return amount > 0.0F ? amount * metal::mix(drawn(cell), drawn(cell + 1U), smootherstep(share)) : 0.0F;
    }

    // --- [CARRIERS]

    auto sequential() const -> bool { return signal.standard.carrier.system == video_color_system_secam && signal.wiring != video_wiring_component; }

    auto oscillator(const uint turn, const float hertz, const uint line, const float lead) const {
        return [start = lead + float(turn * uint(order(line))) * 0x1p-32F, step = hertz / rate](const int column) { return phasor(start + step * (float(column) + 0.5F)); };
    }

    auto oscillator(const float hertz, const uint line) const { return oscillator(uint(metal::fract(hertz * signal.standard.raster.line) * 0x1p32F), hertz, line, 0.0F); }

    auto axes(const uint line) const {
        const Video_carrier carrier = signal.standard.carrier;
        const ulong count = order(line);
        const uint turn = uint((ulong(carrier.cycles % carrier.run) << 32U) / carrier.run);
        const float hertz = float(carrier.cycles) / (float(carrier.run) * signal.standard.raster.line);
        const float side = carrier.system == video_color_system_pal && (count & 1U) != 0U ? -1.0F : 1.0F;
        const auto wave = sequential() ? oscillator(0U, secam_rest[uint(count & 1U)], line, count % 3U == 2U ? 0.5F : 0.0F) : oscillator(turn, hertz, line, 0.0F);
        return [side, wave](const int column) { return wave(column).yx * float2(1.0F, side); };
    }

    auto wired(const float3 component, const int column, const uint line) const -> float3 {
        const float carried = signal.wiring == video_wiring_component ? 0.0F : metal::dot(component.yz, axes(line)(column));
        switch (signal.wiring) {
        case video_wiring_composite:
            return float3(component.x + carried, 0.0F, 0.0F);
        case video_wiring_separate:
            return float3(component.x, carried, 0.0F);
        case video_wiring_component:
            return component;
        }
    }
};

// --- [LINES]

struct Signal_line {
    Raster_clock clock;
    Scanlines signal;
    Scanlines drive;
    threadgroup float4* weights;
    threadgroup float4* samples;
    uint own;
    uint threads;
    int column;
    uint line;

    [[gnu::always_inline]] auto read(const int at, const int lines = 0) const -> float4 { return signal(at, int(line) + lines); }

    // --- [DRIVING]

    [[gnu::always_inline]] auto driven(const int at) const -> float4 { return !metal::is_null_texture(drive.signal) && clock.seen(at, line) ? drive(at, int(line)) : float4(0.0F); }

    auto driven() const -> float {
        constexpr uint taps = 8U;
        const Video_raster raster = clock.signal.standard.raster;
        return fold(
            Steps<taps>(), 0.0F, [&](const uint tap, const float held) { return held + driven(int((raster.lead + (float(tap) + 0.5F) / float(taps) * raster.picture) * clock.rate)).x / float(taps); });
    }

    // --- [FILTERING]

    template <typename Body>
    [[gnu::always_inline]] auto spread(const uint count, const Body body) const -> void {
        each(Steps<video_window_limit>((count + threads - 1U - own) / threads), [&](const uint round) { body(round * threads + own); });
    }

    template <typename Weight, typename Load>
    [[gnu::always_inline]] auto operator()(const thread Filter<Weight>& filter, const float shift, const Load load) const -> float4 {
        const uint taps = filter.taps().count;
        const int whole = int(metal::floor(shift + 0.5F));
        const float offset = shift - float(whole);
        const int first = column - int(own) + whole - filter.last;
        spread(taps, [&](const uint tap) { weights[tap] = filter.weight(float(filter.first + int(tap)) + offset); });
        spread(threads + taps - 1U, [&](const uint at) { samples[at] = load(first + int(at)); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const metal::float2x4 sum = fold(filter.taps(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
            const float4 share = weights[tap];
            return held + metal::float2x4(share * samples[own + taps - 1U - tap], share);
        });
        return sum[0] / sum[1];
    }

    template <typename Weight>
    auto held(const thread Filter<Weight>& filter, const int offset = 0) const -> float4 {
        return samples[int(own) + metal::clamp(filter.last + offset, 0, filter.last - filter.first)];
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

static inline auto folded_level(const float level, const float limit) -> float {
    const float share = metal::fract(level / (4.0F * limit) + 0.25F);
    return limit * (1.0F - 2.0F * metal::abs(2.0F * share - 1.0F));
}

// --- [ENCODING]

[[gnu::always_inline]] inline auto encoded(const Video_band band, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const float2 heading = bearing(band.axis);
    const metal::float2x2 basis(float2(-heading.y, heading.x), heading);
    const float4 narrow = at(symmetric(clock.pass(band)), 0.0F, [&](const int column) {
        const float4 held = at.read(column);
        return float4(held.x, basis * held.yz, held.y);
    });
    const float2 chroma = clock.sequential() ? secam_level * phasor(narrow.w).yx * float2(-1.0F, 1.0F) : basis * narrow.yz;
    return float4(clock.wired(float3(narrow.x, chroma), at.column, at.line), 1.0F);
}

// --- [PATCHING]

[[gnu::always_inline]] inline auto patched(const Video_patch patch, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const auto between = clock.between();
    const auto pulled = [&](const int column) {
        return patch.pull != 0.0F ? between(float(column) + 0.5F - patch.pull * at.driven(column).x * clock.rate, [&](const int source) { return at.read(source); }) : at.read(column);
    };
    const float decay = 1.0F / metal::max(patch.smear_time * clock.rate, FLT_EPSILON);
    const int reach = patch.smear != 0.0F ? int(metal::min(settling / decay + 1.0F, float(video_tap_limit - 1))) : 0;
    const Filter<Tail> filter{0, reach, {patch.smear, decay, patch.ringing / clock.rate}};
    const float3 bent = (1.0F + patch.gain) * at(filter, 0.0F, pulled).xyz + float3(patch.bias, 0.0F, 0.0F);
    const float3 turned_back = float3(patch.fold > 0.0F ? folded_level(bent.x, patch.fold) : bent.x, bent.yz);
    const float3 heard = turned_back + float3(patch.oscillator * clock.oscillator(patch.frequency, at.line)(at.column).y, 0.0F, 0.0F);
    const float4 other = at.driven(at.column);
    const float3 beside = clock.wired(other.xyz, at.column, at.line);
    const float3 mixed = heard * metal::mix(1.0F, other.x, patch.product) + patch.mix * beside;
    const float taken = patch.key_width > 0.0F ? metal::smoothstep(patch.key - 0.5F * patch.key_width, patch.key + 0.5F * patch.key_width, other.x) : 0.0F;
    const bool kept = patch.kept_sync != 0U && !clock.seen(at.column, at.line);
    return float4(kept ? at.read(at.column).xyz : metal::mix(mixed, beside, taken), 1.0F);
}

// --- [TRANSMISSION]

[[gnu::always_inline]] inline auto transmitted(const Video_channel channel, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool airborne = clock.signal.wiring == video_wiring_composite && (channel.carrier_noise > 0.0F || channel.echo > 0.0F || channel.beat > 0.0F);
    const float2 echo = channel.echo * bearing(channel.echo_phase);
    const int late = int(metal::rint(channel.echo_delay * clock.rate));
    const float spread = M_SQRT1_2_F * channel.carrier_noise * clock.density(channel.bandwidth);
    const auto beat = clock.oscillator(channel.beat_frequency, at.line);
    const auto amplitude = [&](const int column) { return 1.0F - carrier_depth * (at.read(column).x - sync_level); };
    const auto wave = [&](const int column) {
        const float2 heard = float2(amplitude(column), 0.0F) + (channel.echo > 0.0F ? echo * amplitude(column - late) : float2(0.0F)) + channel.beat * beat(column);
        return float4(heard + spread * clock.grain(Disturbance::receiver, column, at.line).xy, 0.0F, 0.0F);
    };
    const auto whole = symmetric(clock.pass(channel.bandwidth, 2.0F));
    const Filter<Low_pass> filter = airborne || channel.bandwidth > 0.0F ? whole : Filter<Low_pass>{0, 0, whole.weight};
    const float4 received = at(filter, 0.0F, [&](const int column) { return airborne ? wave(column) : at.read(column); });
    const auto detected = [&] {
        const float peak = channel.carrier_noise * metal::sqrt(metal::log(metal::max(2.0F * clock.width(channel.bandwidth) * clock.signal.standard.raster.sync, 1.0F)));
        return float3((1.0F - metal::length(received.xy) / metal::length(float3(1.0F + echo.x, echo.y, peak))) / carrier_depth + sync_level, 0.0F, 0.0F);
    };
    const float hum = channel.hum * clock.oscillator(channel.mains, at.line)(at.column).y;
    const float3 added = channel.noise * clock.density(channel.bandwidth) * clock.grain(Disturbance::cable, at.column, at.line).xyz;
    return float4(metal::exp2(-channel.loss) * (airborne ? detected() : received.xyz) + float3(hum, 0.0F, 0.0F) + added, 1.0F);
}

// --- [DECODING]

[[gnu::always_inline]] inline auto demodulated(const Video_decoder decoder, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool shared = clock.signal.wiring == video_wiring_composite;
    const auto axes = clock.axes(at.line);
    const auto filter = symmetric(clock.pass(decoder.band.chroma[0], decoder.band.lobes));
    const float4 mixed = at(filter, 0.0F, [&](const int column) {
        const float4 held = at.read(column);
        return float4(0.0F, clock.signal.wiring == video_wiring_component ? held.yz : 2.0F * (shared ? held.x : held.y) * axes(column), held.x);
    });
    return float4(at.held(filter).w - (shared ? metal::dot(mixed.yz, axes(at.column)) : 0.0F), mixed.yzw);
}

[[gnu::always_inline]] inline auto decoded(const Video_decoder decoder, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool sequential = clock.sequential();
    const bool combs = sequential || (clock.signal.wiring != video_wiring_component && decoder.comb > 0.0F);
    const float shared = clock.signal.wiring == video_wiring_composite && !sequential ? decoder.comb_luma : 0.0F;
    const int apart = sequential ? 1 : int(metal::max(decoder.comb_lines, 1U));
    const int span = int(metal::max(0.5F * clock.rate / metal::max(clock.width(decoder.band.chroma[0]), secam_swing), 1.0F));
    const auto discriminated = [&](const int column, const int lines) {
        const float2 before = at.read(column - span / 2, lines).yz;
        const float2 after = at.read(column + span - span / 2, lines).yz;
        const uint kind = uint((clock.order(at.line) + ulong(lines)) & 1U);
        const float slip = metal::fast::atan2(before.x * after.y - before.y * after.x, metal::dot(before, after)) / math_tau;
        const float level = slip * clock.rate / (float(span) * secam_deviation[kind]);
        return kind == 0U ? float2(level, 0.0F) : float2(0.0F, level);
    };
    const auto combed = [&](const int column, const float4 own) {
        const float4 upper = at.read(column, -apart);
        const float4 lower = at.read(column, apart);
        const float2 step = (float2(upper.w, lower.w) - own.w) * decoder.comb_caution;
        const float2 likeness = 1.0F / (1.0F + step * step);
        const float2 share = 0.5F * decoder.comb * metal::max(likeness.x, likeness.y) / (likeness.x + likeness.y) * likeness;
        return own.yz + share.x * (upper.yz - own.yz) + share.y * (lower.yz - own.yz);
    };
    const auto axes = clock.axes(at.line);
    const Low_pass whole = clock.pass(decoder.band);
    const auto filter = symmetric(Low_pass{whole.cutoff * float4(1.0F, 0.5F, 1.0F, 1.0F), whole.delay, whole.lobes});
    const float4 bands = at(filter, 0.0F, [&](const int column) {
        const float4 own = at.read(column);
        const float2 color = sequential ? discriminated(column, 0) + discriminated(column, -1) : combs ? combed(column, own) : own.yz;
        return float4(float2(own.x + (shared > 0.0F ? shared * metal::dot(own.yz - color, axes(column)) : 0.0F)), color);
    });
    return float4(bands.x + decoder.peaking * (bands.x - bands.y), at.held(filter, -int(metal::rint(decoder.band.delay * clock.rate))).zw, 1.0F);
}

// --- [TAPE]

struct Head_pass {
    uint head;
    float share;

    [[gnu::always_inline]] static auto of(const Raster_clock clock, const Video_transport transport, const uint line) -> Head_pass {
        constexpr float slowest = 0.2F;
        const uint field = clock.field(line);
        const uint count = metal::max(transport.passes, 1U);
        const float swing = 0.5F / (metal::max(transport.switch_rate, slowest) * clock.signal.standard.raster.line);
        const float place = transport.head_lines + clock.wander(Disturbance::head_switch, transport.switch_sway, swing, clock.field_start(field));
        const float passes = (float(clock.within(line)) + 0.5F + place) * float(count) / float(clock.field_lines(field));
        const float ended = metal::floor(passes);
        return {(clock.signal.frame * clock.fields() + field) * count + uint(int(ended)), passes - ended};
    }

    auto clogged(const Video_transport transport) const -> bool { return head % metal::max(transport.heads, 2U) == 1U; }

    auto error(const Video_transport transport) const -> float { return (1.0F - share) * (transport.head_step - 4.0F * share * transport.head_bow); }
};

[[gnu::always_inline]] static inline auto tracked(const Raster_clock clock, const Video_transport transport, const uint line, const float driving) -> float {
    const float away = (float(clock.within(line)) + 0.5F) / float(clock.field_lines(clock.field(line))) - transport.tracking_position;
    const float reach = 2.0F * metal::abs(away - metal::rint(away)) / metal::max(transport.tracking_height, FLT_EPSILON);
    const float strength = (1.0F - transport.tracking * (1.0F - metal::smoothstep(0.0F, 1.0F, reach))) * (1.0F - transport.driven_tracking * metal::saturate(driving));
    return Head_pass::of(clock, transport, line).clogged(transport) ? strength * (1.0F - transport.clog) : strength;
}

[[gnu::always_inline]] static inline auto dropout(const Raster_clock clock, const Video_tape tape, const float rate, const int column, const uint line) -> uint {
    constexpr uint bins = 4U;
    constexpr uint bins_per_lifetime = 16U;
    constexpr uint retained_lifetimes = 8U;
    const float span = clock.signal.standard.raster.line;
    const float tick = span / float(ticks_per_line);
    const float interval = metal::min(span / float(bins), 1.0F / (rate * float(bins_per_lifetime)));
    const uint ticks = uint(metal::ceil(metal::max(interval, tape.dropout_length / float(bins_per_lifetime)) / tick));
    const ulong phase = clock.order(line) * ticks_per_line + ulong((float(column) + 0.5F) / clock.rate / tick);
    const ulong address = phase / ticks;
    const float period = float(ticks) * tick;
    const float offset = float(phase - address * ticks) * tick;
    const uint stream = clock.lasting(Disturbance::dropout);
    const float chance = -expm1(-rate * period);
    return fold(
        Steps<bins_per_lifetime * retained_lifetimes + 1U>(metal::ceil(float(retained_lifetimes) * tape.dropout_length / period) + 1.0F),
        0U,
        [&](const uint behind, const uint prior) {
            const ulong at = address - behind;
            const float4 draw = unit_draws(uint(at), uint(at >> 32U), stream);
            const float since = offset + (float(behind) - draw.y) * period;
            const bool lost = draw.x < chance && since >= 0.0F && since < -tape.dropout_length * metal::log(draw.z);
            return prior | (lost ? draw.w < tape.compensation ? 2U : 1U : 0U);
        },
        [](const uint state) { return (state & 1U) == 0U; });
}

[[gnu::always_inline]] inline auto recorded(const Video_tape tape, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const float driving = at.driven(at.column).x;
    const float decay = metal::exp(-1.0F / metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON));
    const float quick = decay / (1.0F + tape.emphasis * (1.0F - decay));
    const auto lift = [=](const float after) { return float4(after > 0.5F ? (quick - decay) * metal::powr(quick, after - 1.0F) : 1.0F); };
    const Filter filter{0, tape.emphasis > 0.0F ? int(metal::min(-settling / metal::log(quick), float(video_reach_limit))) : 0, lift};
    const float boosted = at(filter, 0.0F, [&](const int column) { return float4(at.read(column).x); }).x;
    const float luma = tape.clip > 0.0F ? metal::clamp(boosted, 1.0F + sync_level - tape.clip, tape.clip) : boosted;
    const float rate = tape.dropouts + tape.driven_dropouts * metal::saturate(driving);
    const uint state = rate > 0.0F && tape.dropout_length > 0.0F ? dropout(clock, tape, rate, at.column, at.line) : 0U;
    const float strength = (state & 1U) != 0U ? 0.0F : tracked(clock, tape.transport, at.line, driving);
    const float clarity = strength / metal::max(tape.carrier_noise, FLT_EPSILON);
    const float spread = M_SQRT1_2_F * tape.carrier_noise * metal::sqrt(clock.rate / ((1.0F - sync_level) * tape.deviation + 2.0F * clock.width(tape.band.luma)));
    const float4 grain = clock.grain(Disturbance::carrier, at.column, at.line);
    const auto turns = [&](const float2 drift) { return metal::fast::atan2(spread * drift.y, strength + spread * drift.x) / math_tau; };
    const float slip = spread > 0.0F ? turns(grain.xy) - turns(clock.grain(Disturbance::carrier, at.column - 1, at.line).xy) : 0.0F;
    const float heard = luma * -expm1(-clarity * clarity) + (slip - metal::rint(slip)) * clock.rate / tape.deviation;
    return float4(heard, strength * at.read(at.column).yz + tape.chroma_noise * clock.density(tape.band.chroma[0]) * grain.zw, float(state == 2U));
}

[[gnu::always_inline]] inline auto played(const Video_tape tape, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const Video_transport transport = tape.transport;
    const float driving = at.driven();
    const Low_pass pass = clock.pass(tape.band);
    const float lag = metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON);
    const float lifted = tape.emphasis * -expm1(-1.0F / lag);
    const auto response = [=](const float after) {
        const float4 direct = pass(after);
        const float late = lifted * metal::smoothstep(-0.5F, 0.5F, pass.cutoff.x * after) * metal::fast::exp(-metal::max(after, 0.0F) / lag);
        return float4(2.0F * pass.cutoff.x * direct.x + late, direct.yzw);
    };
    const Filter filter{-pass.reach(), metal::max(pass.reach(), tape.emphasis > 0.0F ? int(metal::min(settling * lag, float(2 * video_reach_limit))) : 0), response};
    const float envelope = metal::max(tracked(clock, transport, at.line, driving), FLT_EPSILON);
    const float error = Head_pass::of(clock, transport, at.line).error(transport) + clock.wander(Disturbance::wow, transport.wow, transport.wow_lines, at.line)
                        + clock.wander(Disturbance::jitter, transport.jitter / (envelope * envelope), 1.0F, at.line) + transport.driven_time * driving;
    const float period = clock.signal.standard.raster.line;
    const float late = metal::clamp((1.0F - transport.correction) * error, -period, period);
    const Video_color_system system = clock.signal.standard.carrier.system;
    const int apart = system == video_color_system_pal ? 2 : 1;
    const float combed = system == video_color_system_secam ? 0.0F : tape.comb;
    const auto filled = [&](const int column, const int lines) {
        const float4 own = at.read(column, lines);
        return own.w > 0.0F ? at.read(column, lines - 1) : own;
    };
    const float4 heard = at(filter, -late * clock.rate, [&](const int column) {
        const float4 own = filled(column, 0);
        return combed > 0.0F ? float4(own.x, metal::mix(own.yz, filled(column, -apart).yz, combed), 0.0F) : own;
    });
    const float turn = clock.wander(Disturbance::hue, tape.hue_noise, 1.0F, at.line);
    return float4(tape.clip > 0.0F ? metal::clamp(heard.x, 1.5F * sync_level, tape.clip) : heard.x, rotation(turn) * heard.yz, 1.0F);
}

// --- [SYNCHRONIZING]

struct Oscillators {
    float phase;
    float down;
    float end;
    uint field;
    float2 levels;
    float2 burst;

    [[gnu::always_inline]] static auto resting(const Raster_clock clock, const uint line) -> Oscillators {
        return {0.0F, float(clock.within(line)) - 1.0F, float(clock.field_lines(clock.field(line))), clock.field(line), float2(sync_level, 0.0F), clock.burst()};
    }

    static auto depth(const float2 levels) -> float { return metal::max(levels.y - levels.x, 0.02F); }

    template <typename Pulses>
    [[gnu::always_inline]] auto followed(const Raster_clock clock, const Video_receiver receiver, const uint line, const Pulses pulses) const -> Oscillators {
        constexpr float level_lines = 16.0F;
        constexpr float burst_lines = 8.0F;
        constexpr float pull_in = 0.85F;
        const float4 pulse = pulses(0U, line);
        const float firmness = metal::saturate((pulse.z - pulse.y) / depth(levels));
        const float2 seen = metal::mix(levels, pulse.yz, firmness / level_lines);
        const float away = pulse.x - phase;
        const float next = phase + receiver.horizontal_slip + firmness * (away - metal::rint(away)) / (1.0F + receiver.flywheel);
        const auto broad = [&](const uint at) { return seen.y - pulses(0U, at).w > 0.5F * depth(seen); };
        const uint raster_lines = clock.signal.standard.raster.lines;
        const float lines = float(clock.field_lines(field));
        const float place = down + 1.0F;
        const bool ending = place > 0.5F * lines;
        const bool heard = (receiver.vertical_flywheel > 0.0F || place > pull_in * lines) && broad(line) && !broad((line + raster_lines - 1U) % raster_lines);
        const float ends = heard ? lines + (place - (ending ? lines : 0.0F)) / (1.0F + receiver.vertical_flywheel) : end;
        const uint swept = heard ? (clock.field(line) + (ending ? clock.fields() - 1U : 0U)) % clock.fields() : field;
        const uint following = (swept + 1U) % clock.fields();
        const bool turned_over = place >= ends;
        return {
            next - metal::rint(next),
            turned_over ? place - ends : place,
            turned_over ? float(clock.field_lines(following)) + receiver.vertical_slip : ends,
            turned_over ? following : swept,
            seen,
            metal::mix(burst, pulses(1U, line).xy, 1.0F / burst_lines)
        };
    }

    [[gnu::always_inline]] auto row(const Raster_clock clock, const float roll) const -> int {
        const float lines = float(clock.field_lines(field));
        const float place = metal::floor(down + roll * lines + 0.5F);
        const int within = int(place - lines * metal::floor(place / lines)) - int(clock.top(field));
        return within >= 0 ? within * int(clock.fields()) + int(clock.parity(field)) : -1;
    }

    [[gnu::always_inline]] auto color(const Raster_clock clock, const Video_receiver receiver) const -> float2 {
        const float2 wanted = clock.burst();
        const float strength = metal::length(burst);
        const float share = strength / burst_level;
        const float gain = receiver.color_gain > 0.0F ? metal::min(1.0F / metal::max(share, FLT_EPSILON), receiver.color_gain) : 1.0F;
        const float2 turn = turned(float2(wanted.x, wanted.y), float2(burst.x, -burst.y)) / metal::max(strength * burst_level, FLT_EPSILON);
        const bool carried = clock.signal.wiring != video_wiring_component && !clock.sequential();
        return carried ? (share < receiver.killer ? float2(0.0F) : gain * turned(turn, bearing(-receiver.hue))) : float2(1.0F, 0.0F);
    }
};

template <typename Read>
[[gnu::always_inline]] static inline auto swept(const Raster_clock clock, const Video_receiver receiver, const float along, const float4 drawn, const float4 color, const Read signal) -> float3 {
    const Video_raster raster = clock.signal.standard.raster;
    const float place = (raster.lead + along * raster.picture + drawn.y * raster.line) * clock.rate;
    const float4 held = clock.between()(place, [&](const int column) { return signal(column, int(drawn.x)); });
    const float contrast = metal::exp2(receiver.contrast);
    const float luma = metal::fma((held.x - drawn.w) * drawn.z, contrast, receiver.brightness);
    const float3 drive = rgb_of(float3(luma, turned(held.yz, color.xy) * contrast * metal::exp2(receiver.saturation)));
    return color.z > 0.0F ? metal::powr(metal::max(drive, 0.0F), receiver.gamma) : float3(0.0F);
}

}

#endif
