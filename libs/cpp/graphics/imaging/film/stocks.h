#pragma once

#include "graphics/imaging/film/emulsions.h"
#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_coating film_coating_negative_cyan = {
    .dye = {{.peak = 0.6842F, .shorter = 0.0649F, .longer = 0.0583F, .height = 1.01F}, {.peak = 0.3904F, .shorter = 0.0537F, .longer = 0.0279F, .height = 0.204F}},
    .inhibition = {0.14F, 0.12F, 0.05F},
    .depth = 21.0F,
    .halation = 0.42F,
    .push_contrast = 0.13F
};
PRESET Film_coating film_coating_negative_magenta = {
    .dye = {{.peak = 0.5381F, .shorter = 0.0328F, .longer = 0.0309F, .height = 1.0F}, {.peak = 0.6058F, .shorter = 0.005F, .longer = 0.106F, .height = 0.0752F}},
    .inhibition = {0.12F, 0.14F, 0.09F},
    .depth = 14.0F,
    .halation = 0.1F,
    .push_contrast = 0.13F
};
PRESET Film_coating film_coating_negative_yellow = {
    .dye = {{.peak = 0.453F, .shorter = 0.12F, .longer = 0.0237F, .height = 0.558F}, {.peak = 0.4376F, .shorter = 0.0167F, .longer = 0.0641F, .height = 0.434F}},
    .inhibition = {0.05F, 0.09F, 0.14F},
    .depth = 7.0F,
    .halation = 0.012F,
    .push_contrast = 0.13F
};

PRESET Film_family film_family_color_negative = {.size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F, .push_speed = 0.06F, .base = 125.0F, .base_index = 1.48F};

PRESET Film_stock film_stock_vision3_500t = {
    .layers =
        {{.coating = film_coating_negative_cyan,
             .sensitivity = {{.peak = 0.6568F, .shorter = 0.0401F, .longer = 0.0123F, .height = 0.791F}, {.peak = 0.6095F, .shorter = 0.0127F, .longer = 0.0316F, .height = 0.306F}},
             .curve = {.toe = -3.04F, .shoulder = 0.706F, .contrast = 0.539F, .toe_width = 0.282F, .shoulder_width = 0.399F},
             .crystals = {0.825F, 0.0412F, 0.00206F},
             .fog = 0.072F,
             .scatter = 3.02F},
            {.coating = film_coating_negative_magenta,
                .sensitivity = {{.peak = 0.5508F, .shorter = 0.0342F, .longer = 0.00713F, .height = 0.723F}, {.peak = 0.5708F, .shorter = 0.0165F, .longer = 0.00995F, .height = 0.638F}},
                .curve = {.toe = -3.02F, .shoulder = 0.848F, .contrast = 0.448F, .toe_width = 0.26F, .shoulder_width = 0.447F},
                .crystals = {0.888F, 0.0444F, 0.00222F},
                .fog = 0.0984F,
                .scatter = 3.41F},
            {.coating = film_coating_negative_yellow,
                .sensitivity = {{.peak = 0.4613F, .shorter = 0.0734F, .longer = 0.021F, .height = 0.714F}, {.peak = 0.4004F, .shorter = 0.00995F, .longer = 0.0264F, .height = 0.475F}},
                .curve = {.toe = -3.01F, .shoulder = 0.717F, .contrast = 0.52F, .toe_width = 0.223F, .shoulder_width = 0.365F},
                .crystals = {1.7F, 0.085F, 0.298F},
                .fog = 1.34F,
                .scatter = 5.35F}},
    .masks = {{.peak = 0.4383F, .shorter = 0.0491F, .longer = 0.0545F, .height = 0.478F}, {.peak = 0.5601F, .shorter = 0.12F, .longer = 0.0389F, .height = 0.372F}},
    .floor = 0.119F,
    .middle_exposure = -1.59F,
    .balance = 3200.0F,
    .antihalation = 1.6F,
    .family = film_family_color_negative
};

PRESET Film_stock film_stock_vision3_250d = {
    .layers =
        {{.coating = film_coating_negative_cyan,
             .sensitivity = {{.peak = 0.653F, .shorter = 0.0309F, .longer = 0.0146F, .height = 0.909F}, {.peak = 0.5945F, .shorter = 0.0051F, .longer = 0.0367F, .height = 0.104F}},
             .curve = {.toe = -2.78F, .shoulder = 0.795F, .contrast = 0.562F, .toe_width = 0.263F, .shoulder_width = 0.394F},
             .crystals = {0.647F, 0.0323F, 0.00162F},
             .fog = 0.0652F,
             .scatter = 4.68F},
            {.coating = film_coating_negative_magenta,
                .sensitivity = {{.peak = 0.5563F, .shorter = 0.0328F, .longer = 0.0155F, .height = 0.926F}, {.peak = 0.4041F, .shorter = 0.011F, .longer = 0.0261F, .height = 0.0158F}},
                .curve = {.toe = -2.75F, .shoulder = 0.948F, .contrast = 0.466F, .toe_width = 0.262F, .shoulder_width = 0.408F},
                .crystals = {0.715F, 0.0358F, 0.00179F},
                .fog = 0.045F,
                .scatter = 3.12F},
            {.coating = film_coating_negative_yellow,
                .sensitivity = {{.peak = 0.412F, .shorter = 0.0235F, .longer = 0.034F, .height = 0.84F}, {.peak = 0.472F, .shorter = 0.0207F, .longer = 0.00654F, .height = 0.755F}},
                .curve = {.toe = -2.75F, .shoulder = 0.826F, .contrast = 0.539F, .toe_width = 0.219F, .shoulder_width = 0.357F},
                .crystals = {1.16F, 0.316F, 0.0158F},
                .fog = 0.242F,
                .scatter = 2.84F}},
    .masks = {{.peak = 0.4431F, .shorter = 0.0524F, .longer = 0.0815F, .height = 0.682F}, {.peak = 0.583F, .shorter = 0.0267F, .longer = 0.0063F, .height = 0.16F}},
    .floor = 0.17F,
    .middle_exposure = -1.29F,
    .balance = 5500.0F,
    .antihalation = 1.6F,
    .family = film_family_color_negative
};

PRESET Film_stock film_stock_portra_400 = {
    .layers =
        {{.coating = film_coating_negative_cyan,
             .sensitivity = {{.peak = 0.6546F, .shorter = 0.0359F, .longer = 0.00794F, .height = 0.881F}, {.peak = 0.6214F, .shorter = 0.059F, .longer = 0.00304F, .height = 0.0349F}},
             .curve = {.toe = -2.65F, .shoulder = 2.04F, .contrast = 0.649F, .toe_width = 0.185F, .shoulder_width = 0.0517F},
             .crystals = {0.668F, 0.0334F, 0.00167F},
             .fog = 0.0583F,
             .scatter = 4.93F},
            {.coating = film_coating_negative_magenta,
                .sensitivity = {{.peak = 0.5585F, .shorter = 0.0337F, .longer = 0.0151F, .height = 0.94F}, {.peak = 0.5063F, .shorter = 0.14F, .longer = 0.00435F, .height = 0.0769F}},
                .curve = {.toe = -2.71F, .shoulder = 2.39F, .contrast = 0.44F, .toe_width = 0.121F, .shoulder_width = 0.86F},
                .crystals = {0.72F, 0.036F, 0.0018F},
                .fog = 0.0797F,
                .scatter = 3.12F},
            {.coating = film_coating_negative_yellow,
                .sensitivity = {{.peak = 0.4066F, .shorter = 0.0131F, .longer = 0.0352F, .height = 1.01F}, {.peak = 0.4714F, .shorter = 0.0197F, .longer = 0.00793F, .height = 0.698F}},
                .curve = {.toe = -2.86F, .shoulder = 2.45F, .contrast = 0.628F, .toe_width = 0.13F, .shoulder_width = 0.0316F},
                .crystals = {1.38F, 0.0689F, 0.241F},
                .fog = 1.08F,
                .scatter = 2.68F}},
    .masks = {{.peak = 0.442F, .shorter = 0.15F, .longer = 0.0633F, .height = 0.509F}, {.peak = 0.5594F, .shorter = 0.0711F, .longer = 0.0188F, .height = 0.3F}},
    .floor = 0.203F,
    .middle_exposure = -1.44F,
    .balance = 5500.0F,
    .antihalation = 0.6F,
    .family = film_family_color_negative
};

PRESET Film_stock film_stock_ektar_100 = {
    .layers =
        {{.coating = film_coating_negative_cyan,
             .sensitivity = {{.peak = 0.6537F, .shorter = 0.0124F, .longer = 0.00914F, .height = 0.746F}, {.peak = 0.6146F, .shorter = 0.0193F, .longer = 0.0312F, .height = 0.566F}},
             .curve = {.toe = -2.03F, .shoulder = 1.42F, .contrast = 0.729F, .toe_width = 0.2F, .shoulder_width = 0.772F},
             .crystals = {0.618F, 0.0309F, 0.00155F},
             .fog = 0.0623F,
             .scatter = 4.93F},
            {.coating = film_coating_negative_magenta,
                .sensitivity = {{.peak = 0.5608F, .shorter = 0.0404F, .longer = 0.0124F, .height = 1.01F}, {.peak = 0.4046F, .shorter = 0.0118F, .longer = 0.0263F, .height = 0.139F}},
                .curve = {.toe = -2.07F, .shoulder = 1.63F, .contrast = 0.482F, .toe_width = 0.14F, .shoulder_width = 0.874F},
                .crystals = {0.523F, 0.0261F, 0.00131F},
                .fog = 0.0329F,
                .scatter = 3.6F},
            {.coating = film_coating_negative_yellow,
                .sensitivity = {{.peak = 0.4716F, .shorter = 0.0242F, .longer = 0.00673F, .height = 0.822F}, {.peak = 0.4081F, .shorter = 0.0133F, .longer = 0.0295F, .height = 0.75F}},
                .curve = {.toe = -2.24F, .shoulder = 2.74F, .contrast = 0.673F, .toe_width = 0.158F, .shoulder_width = 0.974F},
                .crystals = {0.523F, 0.142F, 0.00712F},
                .fog = 0.109F,
                .scatter = 3.12F}},
    .masks = {{.peak = 0.4313F, .shorter = 0.15F, .longer = 0.0541F, .height = 0.481F}, {.peak = 0.572F, .shorter = 0.0924F, .longer = 0.0139F, .height = 0.34F}},
    .floor = 0.235F,
    .middle_exposure = -0.84F,
    .balance = 5500.0F,
    .antihalation = 0.6F,
    .family = film_family_color_negative
};

PRESET Film_stock film_stock_ektachrome_100d = {
    .layers =
        {{.coating =
                 {.dye = {{.peak = 0.6636F, .shorter = 0.0624F, .longer = 0.0435F, .height = 0.964F}, {.peak = 0.3628F, .shorter = 0.111F, .longer = 0.0571F, .height = 0.156F}},
                     .inhibition = {-0.04F, -0.05F, -0.02F},
                     .depth = 20.0F,
                     .halation = 0.42F,
                     .push_contrast = 0.1F},
             .sensitivity = {{.peak = 0.6514F, .shorter = 0.0123F, .longer = 0.00503F, .height = 0.827F}, {.peak = 0.6238F, .shorter = 0.0203F, .longer = 0.0209F, .height = 0.382F}},
             .curve = {.toe = 0.445F, .shoulder = 2.18F, .contrast = 1.78F, .toe_width = 0.268F, .shoulder_width = 0.169F},
             .crystals = {0.0F, 2.33F, 9.21F},
             .fog = 0.0F,
             .scatter = 6.69F},
            {.coating =
                    {.dye = {{.peak = 0.5503F, .shorter = 0.0451F, .longer = 0.0388F, .height = 0.932F}, {.peak = 0.434F, .shorter = 0.0514F, .longer = 0.0139F, .height = 0.105F}},
                        .inhibition = {-0.05F, -0.04F, -0.035F},
                        .depth = 12.0F,
                        .halation = 0.12F,
                        .push_contrast = 0.1F},
                .sensitivity = {{.peak = 0.5716F, .shorter = 0.0211F, .longer = 0.00746F, .height = 0.747F}, {.peak = 0.5393F, .shorter = 0.026F, .longer = 0.0223F, .height = 0.607F}},
                .curve = {.toe = 0.823F, .shoulder = 2.15F, .contrast = 2.54F, .toe_width = 0.304F, .shoulder_width = 0.168F},
                .crystals = {0.0F, 2.2F, 8.39F},
                .fog = 0.00601F,
                .scatter = 4.16F},
            {.coating =
                    {.dye = {{.peak = 0.4515F, .shorter = 0.12F, .longer = 0.0335F, .height = 0.565F}, {.peak = 0.438F, .shorter = 0.0168F, .longer = 0.0405F, .height = 0.354F}},
                        .inhibition = {-0.02F, -0.035F, -0.04F},
                        .depth = 6.0F,
                        .halation = 0.015F,
                        .push_contrast = 0.1F},
                .sensitivity = {{.peak = 0.4251F, .shorter = 0.0155F, .longer = 0.0272F, .height = 0.896F}, {.peak = 0.4662F, .shorter = 0.00929F, .longer = 0.00355F, .height = 0.404F}},
                .curve = {.toe = 0.951F, .shoulder = 2.32F, .contrast = 2.54F, .toe_width = 0.331F, .shoulder_width = 0.158F},
                .crystals = {0.0F, 7.68F, 23.1F},
                .fog = 0.0F,
                .scatter = 3.41F}},
    .masks = {{.peak = 0.38F, .shorter = 0.0726F, .longer = 0.0249F, .height = 0.071F}},
    .floor = 0.164F,
    .middle_exposure = -0.99F,
    .balance = 5500.0F,
    .antihalation = 0.9F,
    .family = {.size_spread = 0.4F, .cloud_density = 0.3F, .inhibitor_reach = 9.0F, .push_speed = 0.25F, .base = 125.0F, .base_index = 1.48F},
    .reversal = 1U
};

PRESET Film_stock film_stock_tri_x_400 = {
    .layers =
        {{.coating = {.dye = {{.peak = 0.55F, .shorter = 1.0e+6F, .longer = 1.0e+6F, .height = 1.0F}}, .depth = 8.0F, .halation = 0.3F, .push_contrast = 0.22F},
            .sensitivity = {{.peak = 0.4067F, .shorter = 0.12F, .longer = 0.0426F, .height = 0.908F}, {.peak = 0.6217F, .shorter = 0.111F, .longer = 0.0122F, .height = 0.536F}},
            .curve = {.toe = -2.71F, .shoulder = 0.49F, .contrast = 0.602F, .toe_width = 0.23F, .shoulder_width = 0.25F},
            .crystals = {0.495F, 1.31F, 3.1F},
            .fog = 0.0547F,
            .scatter = 3.6F}},
    .floor = 0.32F,
    .middle_exposure = -1.6F,
    .balance = 5500.0F,
    .antihalation = 0.3F,
    .family = {.size_spread = 0.4F, .cloud_density = 0.6F, .inhibitor_reach = 8.0F, .push_speed = 0.08F, .base = 125.0F, .base_index = 1.48F}
};

PRESET Film_stock film_stock_vision_2383 = {
    .layers =
        {{.coating =
                 {.dye = {{.peak = 0.6615F, .shorter = 0.0568F, .longer = 0.0578F, .height = 1.1F}, {.peak = 0.3842F, .shorter = 0.0118F, .longer = 0.0373F, .height = 0.305F}},
                     .depth = 8.0F,
                     .halation = 0.42F,
                     .push_contrast = 0.1F},
             .sensitivity = {{.peak = 0.6948F, .shorter = 0.0167F, .longer = 0.0128F, .height = 0.972F}, {.peak = 0.6448F, .shorter = 0.0274F, .longer = 0.0282F, .height = 0.195F}},
             .curve = {.toe = 1.09F, .shoulder = 1.44F, .contrast = 12.0F, .toe_width = 0.185F, .shoulder_width = 0.204F},
             .crystals = {0.0554F, 0.543F, 1.18F},
             .fog = 0.00958F,
             .scatter = 1.97F},
            {.coating =
                    {.dye = {{.peak = 0.5398F, .shorter = 0.0383F, .longer = 0.0354F, .height = 0.878F}, {.peak = 0.4268F, .shorter = 0.0379F, .longer = 0.0136F, .height = 0.075F}},
                        .depth = 4.0F,
                        .halation = 0.1F,
                        .push_contrast = 0.1F},
                .sensitivity = {{.peak = 0.5459F, .shorter = 0.003F, .longer = 0.00671F, .height = 0.897F}, {.peak = 0.5484F, .shorter = 0.0431F, .longer = 0.0143F, .height = 0.257F}},
                .curve = {.toe = 0.705F, .shoulder = 1.26F, .contrast = 7.48F, .toe_width = 0.211F, .shoulder_width = 0.199F},
                .crystals = {0.0544F, 0.558F, 1.34F},
                .fog = 0.0102F,
                .scatter = 1.25F},
            {.coating =
                    {.dye = {{.peak = 0.4466F, .shorter = 0.036F, .longer = 0.0341F, .height = 0.771F}, {.peak = 0.3618F, .shorter = 0.146F, .longer = 0.15F, .height = 0.0601F}},
                        .depth = 12.0F,
                        .halation = 0.012F,
                        .push_contrast = 0.1F},
                .sensitivity = {{.peak = 0.4744F, .shorter = 0.0205F, .longer = 0.00319F, .height = 0.889F}, {.peak = 0.4659F, .shorter = 0.14F, .longer = 0.0126F, .height = 0.157F}},
                .curve = {.toe = 0.379F, .shoulder = 0.898F, .contrast = 8.04F, .toe_width = 0.23F, .shoulder_width = 0.0714F},
                .crystals = {0.173F, 11.3F, 19.0F},
                .fog = 0.0945F,
                .scatter = 3.12F}},
    .masks = {{.peak = 0.38F, .shorter = 0.008F, .longer = 0.0133F, .height = 0.174F}, {.peak = 0.48F, .shorter = 0.12F, .longer = 0.011F, .height = 0.0384F}},
    .floor = 0.0383F,
    .balance = 3200.0F,
    .antihalation = 1.2F,
    .family = {.size_spread = 0.4F, .cloud_density = 0.4F, .inhibitor_reach = 6.0F, .push_speed = 0.05F, .base = 120.0F, .base_index = 1.64F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto film_stock(const film_stock_code code, const constant Film_stock* const measured) -> const constant Film_stock* {
    switch (code) {
    case film_stock_code_vision3_500t:
        return &film_stock_vision3_500t;
    case film_stock_code_vision3_250d:
        return &film_stock_vision3_250d;
    case film_stock_code_portra_400:
        return &film_stock_portra_400;
    case film_stock_code_ektar_100:
        return &film_stock_ektar_100;
    case film_stock_code_tri_x_400:
        return &film_stock_tri_x_400;
    case film_stock_code_ektachrome_100d:
        return &film_stock_ektachrome_100d;
    case film_stock_code_none:
    case film_stock_code_vision_2383:
        return &film_stock_vision_2383;
    case film_stock_code_measured:
        return measured;
    }
}
#endif
