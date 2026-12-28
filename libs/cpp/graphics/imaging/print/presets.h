#pragma once

#include "copying.h"
#include "paper.h"
#include "tearing.h"

// --- [WHOLE_SHEET]

PRESET Paper_sheet Paper_sheet_flat = {
    .size = {0.21F, 0.297F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_sheet Paper_sheet_folded = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.25F, .edge = 0.5F, .edge_reach = 0.008F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_folded_folds[] = {
    {.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.22F, .radius = 0.00018F, .wear = 0.55F, .band = 0.0009F, .crossing = sheet_crossing_turning},
    {.from = {0.0F, -0.5F}, .to = {0.0F, 0.5F}, .angle = -0.2F, .radius = 0.00016F, .wear = 0.45F, .band = 0.0008F, .crossing = sheet_crossing_turning},
    {.from = {-0.06F, 0.071F}, .to = {0.09F, 0.073F}, .angle = -0.16F, .radius = 0.00014F, .taper = 0.03F, .wear = 0.3F, .band = 0.00065F, .crossing = sheet_crossing_apart}
};

PRESET Paper_waves Whole_sheet_folded_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_crumpled = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 0.0002F, .wear = 0.35F, .seed = 5U},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_crumpled_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_torn = {
    .size = {0.19F, 0.26F},
    .contact = 1.0F,
    .tear = {.sides = {0.0F, 0.0F, 0.0F, 0.012F}, .wander = 0.06F, .core = 0.002F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_rip Whole_sheet_torn_rips[] = {{.count = 5U, .action = rip_action_removed, .following = 0.5F, .straying = 0.004F, .core = 0.0022F, .lift = 0.0006F}};

PRESET Rip_point Whole_sheet_torn_points[] = {{.place = {0.1F, -0.02F}}, {.place = {0.07F, -0.045F}}, {.place = {0.045F, -0.06F}}, {.place = {0.03F, -0.095F}}, {.place = {0.012F, -0.135F}}};

PRESET Paper_waves Whole_sheet_torn_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_burned = {
    .size = {0.19F, 0.26F},
    .contact = 1.0F,
    .burn =
        {.sides = {0.022F, 0.0F, 0.0F, 0.03F},
            .wander = 0.045F,
            .charring = 1.6F,
            .char_reach = 0.0011F,
            .tar = 2.3F,
            .tar_reach = 0.002F,
            .plateau = 0.17F,
            .plateau_reach = 0.007F,
            .tooth = 0.0012F,
            .flake = 0.009F,
            .flake_lift = 0.0006F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_burned_waves[] = {{.height = 0.0005F, .width = 0.03F, .length = 0.04F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_aged = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.9F, .edge = 1.6F, .edge_reach = 0.012F, .crease = 7.5F, .grime = 0.1F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_aged_folds[] = {{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.12F, .radius = 0.0002F, .wear = 0.4F, .band = 0.0008F, .crossing = sheet_crossing_turning}};

PRESET Paper_waves Whole_sheet_aged_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_aged_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.128F, .size = 0.05F, .size_spread = 0.5F, .roughness = 0.18F}, .browning = 0.35F, .rim = 1.3F, .rim_width = 0.0005F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.02F, .size = 0.0009F, .size_spread = 0.75F, .softness = 1.0F, .variation = 1.0F}, .browning = 4.0F}
};

PRESET Paper_sheet Paper_sheet_pasted = {
    .size = {0.6F, 0.85F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_pasted_waves[] = {{.height = 0.0001F, .width = 0.03F, .length = 0.05F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_pasted_marks[] = {
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.22F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.48F, .angle = -1.1F, .angle_spread = 0.2F}, .height = 0.00035F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.4F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.2F, .fork = 0.48F, .angle = -1.1F, .angle_spread = 0.2F, .seed = 1U},
        .height = 0.00035F},
    {.scattered = {.shape = mark_shape_line, .spacing = 0.055F, .size = 0.032F, .size_spread = 0.3F, .width = 0.0006F, .curl = 0.48F, .fork = 0.31F, .angle = -1.1F, .angle_spread = 0.2F},
        .height = 0.00025F}
};

PRESET Paper_sheet Paper_sheet_freshly_pasted = {
    .size = {0.6F, 0.85F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_freshly_pasted_waves[] = {{.height = 0.0001F, .width = 0.03F, .length = 0.05F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_freshly_pasted_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.1F, .size = 0.16F, .size_spread = 0.4F, .roughness = 0.2F}, .water = 1.0F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.012F, .size = 0.0012F, .size_spread = 0.4F, .roughness = 0.2F}, .water = -1.0F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.22F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.48F, .angle = -1.1F, .angle_spread = 0.2F}, .height = 0.00035F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.4F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.2F, .fork = 0.48F, .angle = -1.1F, .angle_spread = 0.2F, .seed = 1U},
        .height = 0.00035F},
    {.scattered = {.shape = mark_shape_line, .spacing = 0.055F, .size = 0.032F, .size_spread = 0.3F, .width = 0.0006F, .curl = 0.48F, .fork = 0.31F, .angle = -1.1F, .angle_spread = 0.2F},
        .height = 0.00025F}
};

PRESET Paper_sheet Paper_sheet_corrugated = {
    .size = {0.3F, 0.4F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.8F, -0.5F, 0.9F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_corrugated_waves[] = {{.height = 3e-05F, .width = 0.0072F, .angle = 1.5707964F}};

PRESET Paper_sheet Paper_sheet_rained_on = {
    .size = {0.42F, 0.594F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.012F},
    .light = {.toward = {-0.8F, -0.5F, 0.8F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_rained_on_folds[] = {
    {.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.22F, .radius = 0.00018F, .wear = 0.55F, .band = 0.0009F, .crossing = sheet_crossing_turning},
    {.from = {0.0F, -0.5F}, .to = {0.0F, 0.5F}, .angle = -0.2F, .radius = 0.00016F, .wear = 0.45F, .band = 0.0008F, .crossing = sheet_crossing_turning},
    {.from = {-0.06F, 0.071F}, .to = {0.09F, 0.073F}, .angle = -0.16F, .radius = 0.00014F, .taper = 0.03F, .wear = 0.3F, .band = 0.00065F, .crossing = sheet_crossing_apart}
};

PRESET Paper_waves Whole_sheet_rained_on_waves[] = {{.height = 0.0008F, .width = 0.035F, .length = 0.0875F}};

PRESET Paper_marks Whole_sheet_rained_on_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.22F, .size = 0.07F, .size_spread = 0.5F, .roughness = 0.18F}, .browning = 0.12F, .rim = 0.5F, .rim_width = 0.0007F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.03F, .size = 0.0039F, .size_spread = 0.45F, .roughness = 0.18F, .angle = 1.5707964F}, .rim = 0.5F, .rim_width = 0.0007F, .carrying = 0.012F},
    {.scattered = {.shape = mark_shape_run, .spacing = 0.2F, .size = 0.195F, .size_spread = 0.35F, .width = 0.004F, .roughness = 0.9F, .angle = 1.5707964F},
        .rim = 0.5F,
        .rim_width = 0.0007F,
        .carrying = 0.012F}
};

PRESET Paper_sheet Paper_sheet_intaglio = {
    .size = {0.28F, 0.38F},
    .contact = 1.0F,
    .plate_mark = {.size = {0.18F, 0.24F}, .depth = 0.00022F, .corner = 0.0018F, .bevel = 0.0014F, .flattening = 0.75F},
    .tear = {.sides = {0.0015F, 0.0015F, 0.0015F, 0.0015F}, .wander = 0.02F, .core = 0.0008F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F},
    .light = {.toward = {-1.0F, -0.35F, 0.45F}, .ambient = 0.4F, .spread = 0.05F}
};

PRESET Paper_sheet Paper_sheet_dog_eared = {
    .size = {0.21F, 0.297F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_curl Whole_sheet_dog_eared_curls[] = {{.from = {0.075F, -0.15F}, .to = {0.106F, -0.112F}, .radius = {0.0009F, 0.0016F}, .turn = 2.7F}};

// --- [IMAGING_SCAN]

PRESET Imaging_scan Imaging_scan_flatbed = {
    .lid = {0.78F, 0.78F, 0.76F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.012F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.18F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_book = {
    .lid = {0.02F, 0.02F, 0.02F},
    .skew = -0.008F,
    .spine = -0.5F,
    .gutter = 0.02F,
    .gutter_reach = 0.042F,
    .lamp = 0.009F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.004F,
    .shadow = 0.7F,
    .focus = 0.06F,
    .drag_length = 0.05F,
    .streaks = 0.01F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 0.92F,
    .wipes = {.amount = 0.0F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0094F, .clear = 0.3F, .burst = 0.04F, .size = 2.8e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.155F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_dragged = {
    .lid = {0.03F, 0.03F, 0.03F},
    .skew = 0.03F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.8F,
    .lamp_return = 0.35F,
    .lift = 0.004F,
    .shadow = 0.7F,
    .drag = 0.004F,
    .sway = 0.003F,
    .drag_length = 0.05F,
    .streaks = 0.06F,
    .streak_width = 0.006F,
    .banding = 0.05F,
    .split = 0.0002F,
    .fringe = {2e-06F, 6.5e-06F},
    .black = 0.01F,
    .white = 0.95F,
    .wipes = {.amount = 0.008F, .width = 0.0025F, .length = 0.08F, .angle = 1.2F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0051F, .clear = 0.3F, .burst = 0.04F, .size = 3.2e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.082F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0018F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_dirty = {
    .lid = {0.78F, 0.78F, 0.76F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0014F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs =
            {.shape = mark_shape_line,
                .spacing = 0.18F,
                .clear = 0.5F,
                .burst = 0.04F,
                .size = 0.0015F,
                .size_spread = 0.35F,
                .width = 6e-05F,
                .curl = 3.0F,
                .angle_spread = 3.1415927F,
                .variation = 1.0F},
        .flakes = {.shape = mark_shape_spot, .spacing = 0.07F, .size = 0.0012F, .size_spread = 0.5F, .roughness = 0.35F}
    }
};

PRESET Imaging_scan Imaging_scan_open_lid = {
    .lid = {0.0F, 0.0F, 0.0F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .veil = {0.009F, 0.0095F, 0.0065F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.012F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.18F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

// --- [IMAGING_PAGE_PHOTOGRAPH]

PRESET Imaging_page_photograph Imaging_page_photograph_book = {
    .aim = {0.0F, 0.01F},
    .distance = 0.38F,
    .tilt = 0.22F,
    .turn = 1.45F,
    .roll = 0.03F,
    .view = 1.15F,
    .focus = 0.012F,
    .rise = 0.011F,
    .reach = 0.024F,
    .ground = {0.13F, 0.08F, 0.05F},
    .light = {.toward = {-1.0F, -0.36F, 0.71F}, .ambient = 0.35F, .spread = 0.12F},
    .shadow = {.center = {0.09F, 0.05F}, .size = {0.09F, 0.2F}, .turn = 0.35F, .corner = 0.03F, .height = 0.25F, .darkness = 0.85F}
};

PRESET Imaging_page_photograph Imaging_page_photograph_sheet = {
    .aim = {0.0F, 0.0F},
    .distance = 0.34F,
    .tilt = 0.12F,
    .turn = 1.6F,
    .roll = -0.02F,
    .view = 1.15F,
    .focus = 0.01F,
    .rise = 0.0F,
    .reach = 0.024F,
    .ground = {0.3F, 0.21F, 0.14F},
    .light = {.toward = {0.6F, -0.8F, 1.0F}, .ambient = 0.5F, .spread = 0.2F},
    .shadow = {.center = {0.0F, 0.09F}, .size = {0.075F, 0.155F}, .turn = 0.0F, .corner = 0.012F, .height = 0.32F, .darkness = 0.6F}
};

// --- [PHOTOCOPIER]

PRESET Photocopier Photocopier_office = {
    .blur = 7e-05F,
    .exposure = 0.4F,
    .contrast = 5.0F,
    .starvation = 0.15F,
    .starvation_reach = 0.0025F,
    .grain = 0.03F,
    .grain_size = 7e-05F,
    .stray = {.shape = mark_shape_spot, .spacing = 0.0026F, .size = 8.7e-05F, .size_spread = 0.35F, .roughness = 0.24F},
    .stray_reach = 0.0004F,
    .scars = {.shape = mark_shape_spot, .spacing = 0.13F, .size = 0.00062F, .size_spread = 0.35F, .roughness = 0.24F},
    .drum_length = 0.094F,
    .supply = 1.0F,
    .enlargement = 1.0F,
    .skew_spread = 0.001F,
    .shift_spread = 0.0003F,
    .glass = {.color = {0.3F, 0.3F, 0.3F}, .dust = {.shape = mark_shape_spot, .spacing = 0.027F, .clear = 0.3F, .burst = 0.05F, .size = 3.2e-05F, .size_spread = 0.9F, .roughness = 0.24F}}
};

PRESET Photocopier Photocopier_worn = {
    .blur = 0.00011F,
    .exposure = 0.42F,
    .contrast = 9.0F,
    .starvation = 0.45F,
    .starvation_reach = 0.002F,
    .grain = 0.02F,
    .grain_size = 9e-05F,
    .stray = {.shape = mark_shape_spot, .spacing = 0.0011F, .size = 0.00011F, .size_spread = 0.35F, .roughness = 0.24F},
    .stray_reach = 0.0006F,
    .scars = {.shape = mark_shape_spot, .spacing = 0.05F, .size = 0.00062F, .size_spread = 0.35F, .roughness = 0.24F},
    .drum_length = 0.094F,
    .supply = 0.94F,
    .fading = {.amount = 0.05F, .width = 0.03F, .length = 0.2F, .angle = 1.5707964F},
    .enlargement = 1.004F,
    .skew = 0.003F,
    .skew_spread = 0.004F,
    .shift = {0.0003F, 0.0005F},
    .shift_spread = 0.0008F,
    .open_lid = 0.8F,
    .lid_reach = 0.006F,
    .glass = {
        .color = {0.2F, 0.2F, 0.2F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0094F, .clear = 0.3F, .burst = 0.05F, .size = 4.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.17F,
            .clear = 0.5F,
            .burst = 0.05F,
            .size = 0.0018F,
            .size_spread = 0.35F,
            .width = 7e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};
