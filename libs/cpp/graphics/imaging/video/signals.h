#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "displays.h"

// --- [VALUES] --------------------------------------------------------------------------

enum {
    imaging_video_lanes = 128,
    imaging_video_reach_limit = 128,
    imaging_video_tap_limit = 3 * imaging_video_reach_limit + 1,
    imaging_video_window_limit = imaging_video_lanes + imaging_video_tap_limit - 1,
    imaging_video_sample_limit = 4096,
    imaging_video_line_limit = 2048,
    imaging_video_link_limit = 8,
    imaging_video_copy_limit = 64
};

CONSTANT float imaging_video_pull_in = 0.85F;
CONSTANT float imaging_video_settling = 4.15888308F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_video_color_system : uint32_t {
    imaging_video_color_system_ntsc,
    imaging_video_color_system_pal,
    imaging_video_color_system_secam
} imaging_video_color_system;

typedef enum __attribute__((enum_extensibility(closed))) imaging_video_wiring : uint32_t {
    imaging_video_wiring_composite MEANING("One wire for luma, sync and the color carrier"),
    imaging_video_wiring_separate MEANING("One for luma and sync, one for the color carrier"),
    imaging_video_wiring_component MEANING("One for luma and sync, one for each color difference")
} imaging_video_wiring;

// --- [STANDARD]

typedef struct SUBJECT(tone) imaging_video_raster {
    float line PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Time from one line to the next, the width of every signal texture");
    float picture PARAMETER(parameter_unit_second, 1e-6F, 1e-3F, "Part of a line that holds picture");
    float lead PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Time from the sync edge, where a line starts, to the picture");
    float sync PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Length of the sync pulse");
    uint32_t lines PARAMETER(parameter_unit_one, 0U, imaging_video_line_limit, "Lines of a frame, blanked ones among them, the height of every signal texture");
    imaging_raster_lines active MEANING("Lines of a frame that hold picture, the last ones of each field");
    uint32_t field_sync PARAMETER(parameter_unit_one, 0U, 64U, "Lines of long sync pulses that open a field");
} imaging_video_raster;

typedef struct imaging_video_carrier {
    imaging_video_color_system system MEANING("How color rides on the carrier");
    uint32_t cycles PARAMETER(parameter_unit_one, 0U, 0x7FFFFFFFU, "Whole carrier cycles in a run of lines");
    uint32_t run PARAMETER(parameter_unit_one, 0U, 0x7FFFFFFFU, "Lines in that run");
} imaging_video_carrier;

typedef struct SUBJECT(tone) imaging_video_band {
    float luma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Luma bandwidth at half amplitude, 0 without limit");
    packed_float2 chroma PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Bandwidth of the wide and the narrow color axis at half amplitude, 0 without limit") LANES("wide", "narrow") USUAL(3e5F, 1.5e6F);
    float axis PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the wide color axis from V, 33 degrees for I and Q") USUAL(-3.1415927F, 3.1415927F);
    float lobes PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Half cycles of ringing kept on each side of an edge, up to 1 none and more a sharper cutoff");
    float delay PARAMETER(parameter_unit_second, -1e-5F, 1e-5F, "Time color lags behind luma") USUAL(0.0F, 6e-7F);
} imaging_video_band;

typedef struct SUBJECT(tone) imaging_video_standard {
    imaging_video_raster raster;
    imaging_video_carrier carrier;
    imaging_video_band band MEANING("Bandwidth of the signal the camera sends");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from signal to light the camera assumes");
} imaging_video_standard;

typedef struct imaging_video_signal {
    imaging_video_standard standard;
    imaging_video_wiring wiring MEANING("Wires the signal is on here");
    uint32_t frame MEANING("Frames since the start");
    uint32_t place MEANING("Stages passed before this one, which keeps the draws of like stages apart");
    uint32_t seed MEANING("Draw of noise and dropouts");
} imaging_video_signal;

// --- [CAMERA]

typedef struct SUBJECT(tone) imaging_video_camera {
    float exposure PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Stops the scene is exposed by") USUAL(-4.0F, 4.0F);
    float clip PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Signal level highlights are cut at, picture white at 1 and 0 without limit") USUAL(0.8F, 1.2F);
    float setup PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Level of black over blanking, 0.075 in North America");
    float detail PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Boost of edges across and down, whose outlines give a studio camera away") USUAL(0.0F, 1.5F);
    float detail_time PARAMETER(parameter_unit_second, 0.0F, 1e-5F, "Width of those outlines along a line") USUAL(1e-7F, 6e-7F);
    float lag PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time a pickup tube takes to let go of 1 - 1/e of the last picture, 0 for a chip") USUAL(0.0F, 0.2F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise of the camera over picture white") USUAL(0.0F, 0.05F);
    packed_float2 red PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the red tube against the green one in picture heights") LANES("right", "down") USUAL(-0.01F, 0.01F);
    packed_float2 blue PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the blue tube against the green one in picture heights") LANES("right", "down") USUAL(-0.01F, 0.01F);
} imaging_video_camera;

// --- [PATCH]

typedef struct SUBJECT(tone) imaging_video_patch {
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
    uint32_t kept_sync PARAMETER(parameter_unit_one, 0U, 1U, "Whether sync and burst pass untouched, as through a mixer that puts them back");
} imaging_video_patch;

// --- [CHANNEL]

typedef struct SUBJECT(tone) imaging_video_channel {
    imaging_video_wiring wiring MEANING("Wires between two devices, which decide what color and luma share");
    float loss PARAMETER(parameter_unit_one, -8.0F, 20.0F, "Halvings of the signal on the way") USUAL(0.0F, 2.0F);
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Receiver noise over the carrier, more than 1 an empty channel") USUAL(0.0F, 0.3F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise added on the cable over picture white") USUAL(0.0F, 0.1F);
    float bandwidth PARAMETER(parameter_unit_hertz, 0.0F, 1e9F, "Bandwidth of the cable, or of the receiver before its detector, 0 without limit");
    float echo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of a reflected wave against the direct one");
    float echo_delay PARAMETER(parameter_unit_second, 0.0F, 5e-5F, "Time the reflected wave arrives late") USUAL(0.0F, 5e-6F);
    float echo_phase PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Carrier phase of the reflected wave, a half turn making a dark ghost") USUAL(-3.1415927F, 3.1415927F);
    float beat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of another transmitter in the channel");
    float beat_frequency PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Distance of the other carrier from the picture carrier");
    float hum PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mains voltage left on the signal");
    float mains PARAMETER(parameter_unit_hertz, 0.0F, 400.0F, "Mains frequency");
} imaging_video_channel;

// --- [DECODER]

typedef struct SUBJECT(tone) imaging_video_decoder {
    imaging_video_band band;
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color averaged with neighboring lines");
    float comb_luma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the carrier the comb takes from luma, a trap taking the rest");
    float comb_caution PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Weight the comb gives up for each step of luma between lines, 0 combing always");
    uint32_t comb_lines PARAMETER(parameter_unit_one, 0U, imaging_video_line_limit, "Lines of a field between taps of the comb, 0 or 1 for the next line and 2 for PAL");
    float peaking PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Boost of fine luma, the sharpness control");
} imaging_video_decoder;

// --- [TAPE]

typedef struct SUBJECT(motion) imaging_video_transport {
    float head_step PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time a line jumps by where one head takes over from the other, which stretched tape gives back over the field");
    float head_lines PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Lines above the end of the picture where one head takes over from the other, at any height of it") USUAL(0.0F, 20.0F);
    float head_bow PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time lines lean the other way in the middle of a pass, as where the guide that presses tape to the heads stands wrong")
        USUAL(-1e-5F, 1e-5F);
    float switch_sway PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Deviation in lines of the place where the heads change, as with a servo that hunts") USUAL(0.0F, 40.0F);
    float switch_rate PARAMETER(parameter_unit_hertz, 0.0F, 60.0F, "Swings of that place a second") USUAL(1.0F, 8.0F);
    uint32_t passes PARAMETER(parameter_unit_one, 0U, 64U, "Passes of a head that write one field, 0 or 1 for a slanted track and more for quadruplex tape, whose heads cross it") USUAL(1.0F, 20.0F);
    uint32_t heads PARAMETER(parameter_unit_one, 0U, 8U, "Heads that take turns, 0 for 2") USUAL(2.0F, 4.0F);
    float head_hue PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue where a pass begins, drawn anew for each") USUAL(0.0F, 1.5F);
    float head_hue_lines PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Lines of the pass in which that error falls to 1/e") USUAL(0.5F, 4.0F);
    float head_paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most color a pass lacks at its beginning, drawn anew for each");
    float head_paling_lines PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Lines of the pass in which that loss falls to 1/e") USUAL(1.0F, 10.0F);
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
} imaging_video_transport;

typedef struct SUBJECT(age) imaging_video_tape {
    imaging_video_decoder input MEANING("How the deck tells color from luma on composite or separate wires");
    imaging_video_band band;
    imaging_video_transport transport;
    float deviation PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Swing of the luma carrier from black to white, 0 for no tape") USUAL(5e5F, 5e6F);
    float emphasis PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boost of fine luma before recording, less 1");
    float emphasis_time PARAMETER(parameter_unit_second, 1e-8F, 1e-4F, "Time constant of that boost");
    float clip PARAMETER(parameter_unit_one,
        0.0F,
        16.0F,
        "Boosted level the recorder clips at, which smears bright edges. Dark edges clip below the tip of sync, by two thirds of what passes above white. 0 without limit");
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tape noise over the recorded carrier, which gives fine luma noise and near 1 clicks") USUAL(0.005F, 0.1F);
    float chroma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color noise on a good track") USUAL(0.002F, 0.03F);
    float hue_noise PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue from line to line");
    float level_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which light deviates from line to line") USUAL(0.0F, 0.05F);
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color taken from the line above, in PAL the second one above, against crosstalk between tracks. SECAM takes none");
    float dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes of missing oxide passing the head each second") USUAL(0.0F, 600.0F);
    float driven_dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes added each second where the driving picture is white") USUAL(0.0F, 6000.0F);
    float dropout_length PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Mean time a dropout hides the signal");
    float compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dropouts the player fills with the line above");
} imaging_video_tape;

// --- [RECEIVER]

typedef struct SUBJECT(tone) imaging_video_receiver {
    imaging_video_decoder decoder;
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wrong level the set takes out, which it reads from the depth of sync");
    float color_gain PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Most gain given to weak color to bring its burst back, 0 without color control") USUAL(1.0F, 8.0F);
    float killer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full burst below which color shuts off, 0 never");
    float hue PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the color decoder") USUAL(-3.1415927F, 3.1415927F);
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
    uint32_t open_lines PARAMETER(parameter_unit_one, 0U, 1U, "Whether missing lines and uncompensated dropouts leave holes in the light of the set, with remaining coverage in alpha");
} imaging_video_receiver;

// --- [PATH]

typedef enum __attribute__((enum_extensibility(closed))) imaging_video_drive : uint32_t {
    imaging_video_drive_none,
    imaging_video_drive_first,
    imaging_video_drive_second,
    imaging_video_drive_third,
    imaging_video_drive_fourth,
    imaging_video_drive_shown MEANING("The picture the set drew a frame before")
} imaging_video_drive;

typedef struct SUBJECT(tone) imaging_video_link {
    imaging_video_patch patch MEANING("Bend of the signal before it leaves");
    imaging_video_channel channel MEANING("Wires or air it crosses");
    imaging_video_tape tape UNUSED_WHEN_ZERO MEANING("Tape it is copied to at their end, played into the wires of the next link, or of this one where it is the last");
    imaging_video_drive drive MEANING("Picture that drives the patch and the tape");
    uint32_t copies PARAMETER(parameter_unit_one, 0U, imaging_video_copy_limit, "Times the signal goes through the link, each on the result of the one before. 0 leaves the link out");
} imaging_video_link;

typedef struct SUBJECT(tone) imaging_video_path {
    imaging_video_standard standard;
    imaging_video_camera camera;
    imaging_video_link links[imaging_video_link_limit];
    imaging_video_receiver receiver;
    float samples PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Samples in one cycle of the color carrier, 0 for 4") USUAL(3.0F, 8.0F);
    uint32_t seed MEANING("Draw of noise and dropouts");
} imaging_video_path;

static_assert(sizeof(imaging_video_standard) == 76U && alignof(imaging_video_standard) == 4U);
static_assert(sizeof(imaging_video_signal) == 92U && alignof(imaging_video_signal) == 4U);
static_assert(sizeof(imaging_video_camera) == 44U && alignof(imaging_video_camera) == 4U);
static_assert(sizeof(imaging_video_patch) == 56U && alignof(imaging_video_patch) == 4U);
static_assert(sizeof(imaging_video_channel) == 48U && alignof(imaging_video_channel) == 4U);
static_assert(sizeof(imaging_video_decoder) == 44U && alignof(imaging_video_decoder) == 4U);
static_assert(sizeof(imaging_video_receiver) == 100U && alignof(imaging_video_receiver) == 4U);
static_assert(sizeof(imaging_video_transport) == 84U && alignof(imaging_video_transport) == 4U);
static_assert(sizeof(imaging_video_tape) == 204U && alignof(imaging_video_tape) == 4U);
static_assert(sizeof(imaging_video_link) == 316U && alignof(imaging_video_link) == 4U);
static_assert(sizeof(imaging_video_path) == 2756U && alignof(imaging_video_path) == 4U);
