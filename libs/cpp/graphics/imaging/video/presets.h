#pragma once

#include "codecs.h"
#include "displays.h"
#include "signals.h"

// --- [VALUES] --------------------------------------------------------------------------

// --- [STANDARDS]

PRESET Video_raster video_raster_525 = {
    .line = 63.555556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 525U, .active = 480U, .field_sync = 3U, .scan = video_scan_mode_top_first
};
PRESET Video_raster video_raster_262 = {
    .line = 63.555556e-6F, .picture = 52.6556e-6F, .lead = 9.4e-6F, .sync = 4.7e-6F, .lines = 262U, .active = 240U, .field_sync = 3U, .scan = video_scan_mode_progressive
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

// --- [VIEWS]

PRESET Display_view display_view_front = {.distance = 2.0F, .zoom = 1.0F, .photosite = 1.5F, .lamp = {-0.4F, 0.6F, 0.7F}, .lamp_radius = 0.1F, .headroom = 1.0F, .spill = 1.0F};

// --- [LAYOUTS]

PRESET Display_layout display_layout_aperture_grille = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.125F, 0.5F}}}};

PRESET Display_layout display_layout_slot_mask = {
    .aspect = 0.5F, .triad = {1.0F / 6.0F, 0.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {1.0F / 12.0F, 0.25F}, .half_extent = {0.0645F, 0.215F}, .corner = 0.03F}}
};

PRESET Display_layout display_layout_dot_mask = {
    .aspect = 1.7320508F, .triad = {-0.5F, -1.7320508F / 6.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {0.5F, 1.7320508F / 6.0F}, .half_extent = {0.24F, 0.24F}, .corner = 0.24F}}
};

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

// --- [COLORS]

PRESET Display_primaries display_primaries_rec709 = {.red = {0.64F, 0.33F}, .green = {0.3F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_primaries display_primaries_p3 = {.red = {0.68F, 0.32F}, .green = {0.265F, 0.69F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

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
PRESET Display_glass display_glass_cover = {.index = 1.52F, .reflectance = 0.008F};
PRESET Display_glass display_glass_matte = {.index = 1.52F, .coating = 0.12F, .reflectance = 0.01F};

// --- [TUBES]

PRESET imaging_display display_tube_pvm_20m4u = {
    .screen =
        {.face = {.size = {0.386F, 0.2895F}, .curvature = {1.11F, 0.0F}, .corner = 0.004F, .bezel = 0.02F, .frame = {0.03F, 0.03F, 0.032F}, .gloss = 0.06F, .glass = display_glass_tinted},
            .rate = 29.97F,
            .pitch = 3.1e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_smpte_c,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_gdm_fw900 = {
    .screen =
        {.face = {.size = {0.4821F, 0.3082F}, .corner = 0.003F, .bezel = 0.015F, .frame = {0.12F, 0.12F, 0.13F}, .gloss = 0.05F, .glass = display_glass_tinted},
            .rate = 85.0F,
            .pitch = 2.5e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_p22,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_1084s = {
    .screen =
        {.face = {.size = {0.27F, 0.2F}, .curvature = {1.33F, 1.33F}, .corner = 0.012F, .bezel = 0.02F, .frame = {0.55F, 0.52F, 0.45F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.94F,
            .pitch = 8.4e-4F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_ebu,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_ibm_5153 = {
    .screen =
        {.face = {.size = {0.245F, 0.18F}, .curvature = {1.67F, 1.67F}, .corner = 0.012F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.92F,
            .pitch = 4.3e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_television_27_inch = {
    .screen =
        {.face = {.size = {0.549F, 0.411F}, .curvature = {0.91F, 0.91F}, .corner = 0.025F, .bezel = 0.03F, .frame = {0.012F, 0.012F, 0.013F}, .gloss = 0.08F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 1.5e-3F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_delta_gun = {
    .screen =
        {.face = {.size = {0.404F, 0.303F}, .curvature = {1.54F, 1.54F}, .corner = 0.045F, .bezel = 0.03F, .frame = {0.08F, 0.045F, 0.025F}, .gloss = 0.06F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 6e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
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
    }
};

PRESET imaging_display display_tube_macintosh = {
    .screen =
        {.face = {.size = {0.178F, 0.119F}, .curvature = {2.0F, 2.0F}, .corner = 0.006F, .bezel = 0.02F, .frame = {0.52F, 0.49F, 0.42F}, .gloss = 0.05F, .glass = display_glass_clear}, .rate = 60.15F},
    .phosphor = display_phosphor_p4,
    .beam = {.lines = 342U, .spot = {3e-4F, 4.5e-4F}, .backscatter = 0.05F, .haze = 0.03F, .swelling = 0.015F, .loosening = 0.2F, .supply_time = 0.004F}
};

PRESET imaging_display display_tube_ibm_5151 = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 50.0F},
    .phosphor = display_phosphor_p39,
    .beam = {.lines = 350U, .spot = {3e-4F, 5e-4F}, .backscatter = 0.05F, .haze = 0.04F, .swelling = 0.02F, .loosening = 0.25F, .supply_time = 0.005F}
};

PRESET imaging_display display_tube_amber_terminal = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.3F, 0.28F, 0.24F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 60.0F},
    .phosphor = display_phosphor_p3,
    .beam = {.lines = 240U, .spot = {3.5e-4F, 6e-4F}, .backscatter = 0.05F, .haze = 0.04F, .swelling = 0.025F, .loosening = 0.3F, .supply_time = 0.005F}
};

// --- [EMISSIVE]

PRESET imaging_display display_panel_desktop_lcd = {
    .screen =
        {.face = {.size = {0.5314F, 0.2989F}, .bezel = 0.012F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 2.768e-4F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {
        .emission = 1.0F,
        .levels = 256.0F,
        .gamma = 2.2F,
        .falloff = 1.5F,
        .wash = 0.25F,
        .backlight = {.unevenness = 0.04F, .patch = 0.12F, .edge_glow = 0.006F, .edge_width = 0.02F},
        .response = {.rise = {0.004F, 0.004F, 0.004F}, .fall = {0.006F, 0.006F, 0.006F}, .overdrive = 0.2F}
    }
};

PRESET imaging_display display_panel_iphone_4 = {
    .screen =
        {.face = {.size = {0.0499F, 0.0749F}, .bezel = 0.004F, .frame = {0.01F, 0.01F, 0.01F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 7.79e-5F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 1.5F, .wash = 0.03F, .response = {.rise = {0.009F, 0.009F, 0.009F}, .fall = {0.011F, 0.011F, 0.011F}}}
};

PRESET imaging_display display_panel_pixel_2 = {
    .screen =
        {.face = {.size = {0.0622F, 0.1106F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 1.152e-4F,
            .layout = display_layout_pentile_diamond},
    .phosphor = {.primaries = display_primaries_p3},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 0.6F}
};

PRESET imaging_display display_panel_light_wall = {
    .screen = {.face = {.size = {1.28F, 0.72F}, .glass = {.index = 1.52F, .reflectance = 0.015F}}, .rate = 3840.0F, .pitch = 4e-3F, .layout = display_layout_light_emitting_diodes},
    .phosphor = {.primaries = {.red = {0.7F, 0.299F}, .green = {0.172F, 0.746F}, .blue = {0.13F, 0.075F}, .white = {0.3127F, 0.329F}}},
    .cells = {.emission = 1.0F, .core = {0.5F, 0.5F}, .levels = 16384.0F, .gamma = 2.8F, .falloff = 1.2F, .scan = 16U, .reflector = {0.012F, 0.012F, 0.012F}, .dye = {4.0F, 4.0F, 4.0F}}
};

PRESET imaging_display display_panel_television_lcd = {
    .screen =
        {.face = {.size = {1.21F, 0.68F}, .bezel = 0.01F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.05F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.0004F,
            .pitch = 3.15e-4F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_p3},
    .cells = {
        .emission = 1.0F,
        .levels = 256.0F,
        .gamma = 2.2F,
        .falloff = 2.0F,
        .wash = 0.4F,
        .dither = 1.0F,
        .backlight = {.columns = 16U, .rows = 9U, .unevenness = 0.05F, .patch = 0.2F},
        .response = {.rise = {0.005F, 0.005F, 0.005F}, .fall = {0.008F, 0.008F, 0.008F}, .overdrive = 0.25F}
    }
};

PRESET imaging_display display_panel_plasma = {
    .screen =
        {.face = {.size = {0.922F, 0.519F}, .bezel = 0.035F, .frame = {0.015F, 0.015F, 0.015F}, .gloss = 0.08F, .glass = {.thickness = 0.003F, .index = 1.52F, .reflectance = 0.03F}},
            .rate = 60.0F,
            .leak = 0.0006F,
            .pitch = 9.0e-4F,
            .life = {7.0F, 6.0F, 3.5F},
            .layout = display_layout_ribs},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 1.0F, .falloff = 0.4F, .subfields = 10U, .dither = 1.0F}
};

PRESET imaging_display display_panel_projector_mirrors = {
    .screen = {.face = {.size = {2.4F, 1.35F}}, .rate = 60.0F, .leak = 0.0012F, .pitch = 1.875e-3F, .layout = display_layout_mirrors},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .sequence = 4U, .dither = 1.0F},
    .projection = {.distance = 3.2F, .falloff = 0.2F, .softness = 0.35F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET imaging_display display_panel_projector_crystals = {
    .screen =
        {.face = {.size = {2.0F, 1.5F}},
            .rate = 60.0F,
            .leak = 0.003F,
            .pitch = 1.953e-3F,
            .layout = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.42F, 0.42F}}}}},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F},
    .projection = {.distance = 3.0F, .falloff = 0.3F, .softness = 0.5F, .fringe = 0.0012F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET imaging_display display_panel_digits_red = {
    .screen =
        {.face = {.size = {0.0762F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .phosphor = {.primaries = {.white = {0.697F, 0.303F}}},
    .cells = {.emission = 1.0F, .falloff = 0.8F, .reflector = {0.01F, 0.008F, 0.008F}, .dye = {5.0F, 4.0F, 4.0F}}
};

PRESET imaging_display display_panel_fluorescent = {
    .screen =
        {.face = {.size = {0.08F, 0.007F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 5e-3F,
            .layout = display_layout_fourteen_segments},
    .phosphor = {.primaries = {.white = {0.235F, 0.405F}}},
    .cells = {.emission = 1.0F, .falloff = 0.3F, .reflector = {0.01F, 0.01F, 0.01F}, .dye = {12.0F, 13.0F, 12.0F}}
};

// --- [REFLECTIVE]

PRESET imaging_display display_panel_game_boy = {
    .screen =
        {.face = {.size = {0.047F, 0.043F}, .bezel = 0.006F, .frame = {0.19F, 0.2F, 0.22F}, .gloss = 0.02F, .glass = {.index = 1.52F}},
            .rate = 59.73F,
            .leak = 0.1F,
            .pitch = 2.937e-4F,
            .layout = display_layout_dots},
    .cells = {
        .levels = 4.0F,
        .gamma = 1.0F,
        .wash = 0.35F,
        .reflective = 1U,
        .reflector = {0.42F, 0.45F, 0.1F},
        .dye = {0.05F, 0.11F, 0.07F},
        .gap = 7e-4F,
        .penumbra = 0.12F,
        .response = {.rise = {0.05F, 0.05F, 0.05F}, .fall = {0.09F, 0.09F, 0.09F}}
    }
};

PRESET imaging_display display_panel_calculator = {
    .screen =
        {.face = {.size = {0.0889F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = {.index = 1.52F}},
            .leak = 0.03F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .cells = {.wash = 0.2F, .reflective = 1U, .reflector = {0.42F, 0.46F, 0.37F}, .dye = {0.03F, 0.035F, 0.03F}, .gap = 8e-4F, .penumbra = 0.1F}
};

PRESET imaging_display display_panel_carta = {
    .screen = {.face = {.size = {0.0908F, 0.1226F}, .bezel = 0.01F, .frame = {0.03F, 0.03F, 0.03F}, .gloss = 0.01F, .glass = {.index = 1.52F}}, .pitch = 8.47e-5F, .layout = display_layout_paper},
    .cells = {
        .levels = 16.0F,
        .gamma = 2.0F,
        .reflective = 1U,
        .reflector = {0.44F, 0.445F, 0.42F},
        .dye = {0.066F, 0.067F, 0.066F},
        .capsule = 4e-5F,
        .speckle = 0.08F,
        .response = {.rise = {0.12F, 0.12F, 0.12F}, .fall = {0.12F, 0.12F, 0.12F}, .residue = 0.03F}
    }
};

// --- [CODECS]

PRESET imaging_codec_motion imaging_codec_motion_picture = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U}, .pace = 1.0F, .known = 0.25F, .unknown = imaging_codec_unknown_motion_neighboring
};

PRESET imaging_codec_motion imaging_codec_motion_clip = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U, .fit = picture_fit_covering}, .pace = 1.0F, .known = 0.25F, .unknown = imaging_codec_unknown_motion_kept
};

PRESET imaging_codec_partition imaging_codec_partition_quadtree = {.largest = imaging_codec_limit_block, .smallest = imaging_codec_limit_cell, .spread = 1.0F, .precision = 4.0F};

PRESET imaging_codec_partition imaging_codec_partition_macroblock = {.largest = imaging_codec_limit_macroblock, .smallest = imaging_codec_limit_macroblock, .precision = 2.0F};

PRESET imaging_codec_stream imaging_codec_stream_clean = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_quadtree,
    .correction = {.quality = 40, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F,
    .smoothing = 0.04F,
    .group = 48U
};

PRESET imaging_codec_stream imaging_codec_stream_packet_loss = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_macroblock,
    .damage = {.pictures = {0.004F, 0.008F}, .blocks = {0.004F, 0.008F}, .corrections = {0.002F, 0.004F}, .vectors = 0.002F, .heals = 0.02F, .stray = 24.0F, .drift = 0.05F, .slice = 40U},
    .correction = {.quality = 30, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F,
    .smoothing = 0.04F,
    .group = 48U
};

PRESET imaging_codec_stream imaging_codec_stream_stale_color = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_quadtree,
    .damage = {.pictures = {0.0F, 1.0F}, .blocks = {0.0F, 1.0F}, .corrections = {0.0F, 1.0F}},
    .correction = {.quality = 40, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F
};

PRESET imaging_codec_stream imaging_codec_stream_datamosh = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_macroblock,
    .damage = {.pictures = {1.0F, 1.0F}, .corrections = {1.0F, 1.0F}},
    .correction = {.quality = 60, .color = jpeg_color_code_ratio420},
    .tolerance = 8.0F
};
