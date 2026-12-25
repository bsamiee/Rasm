#pragma once

#include "emulsions.h"

// --- [VALUES] --------------------------------------------------------------------------

#define NEGATIVE_CYAN(...) {.dye = {{0.6842F, 0.0649F, 0.0583F, 1.01F}, {0.3904F, 0.0537F, 0.0279F, 0.204F}}, .depth = 21.0F, .halation = 0.42F, .inhibition = {0.14F, 0.12F, 0.05F}, .push_contrast = 0.13F, __VA_ARGS__}
#define NEGATIVE_MAGENTA(...) {.dye = {{0.5381F, 0.0328F, 0.0309F, 1.0F}, {0.6058F, 0.005F, 0.106F, 0.0752F}}, .depth = 14.0F, .halation = 0.1F, .inhibition = {0.12F, 0.14F, 0.09F}, .push_contrast = 0.13F, __VA_ARGS__}
#define NEGATIVE_YELLOW(...) {.dye = {{0.453F, 0.12F, 0.0237F, 0.558F}, {0.4376F, 0.0167F, 0.0641F, 0.434F}}, .depth = 7.0F, .halation = 0.012F, .inhibition = {0.05F, 0.09F, 0.14F}, .push_contrast = 0.13F, __VA_ARGS__}
#define COLOR_NEGATIVE .size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F, .push_speed = 0.06F, .base = 125.0F, .base_index = 1.48F

PRESET Film_stock film_stock_vision3_500t = {
    .layers = {
        NEGATIVE_CYAN(.sensitivity = {{0.6568F, 0.0401F, 0.0123F, 0.791F}, {0.6095F, 0.0127F, 0.0316F, 0.306F}}, .curve = {-3.04F, 0.706F, 0.539F, 0.282F, 0.399F}, .crystals = {0.793F, 0.0317F, 0.00793F}, .fog = 0.0383F, .scatter = 3.02F),
        NEGATIVE_MAGENTA(.sensitivity = {{0.5508F, 0.0342F, 0.00713F, 0.723F}, {0.5708F, 0.0165F, 0.00995F, 0.638F}}, .curve = {-3.02F, 0.848F, 0.448F, 0.26F, 0.447F}, .crystals = {0.887F, 0.0355F, 0.00887F}, .fog = 0.0466F, .scatter = 3.41F),
        NEGATIVE_YELLOW(.sensitivity = {{0.4613F, 0.0734F, 0.021F, 0.714F}, {0.4004F, 0.00995F, 0.0264F, 0.475F}}, .curve = {-3.01F, 0.717F, 0.52F, 0.223F, 0.365F}, .crystals = {0.469F, 0.0188F, 0.00469F}, .fog = 0.633F, .scatter = 5.35F)},
    .floor = 0.119F, .masks = {{0.4383F, 0.0491F, 0.0545F, 0.478F}, {0.5601F, 0.12F, 0.0389F, 0.372F}}, .middle_exposure = -1.59F, .balance = 3200.0F, .antihalation = 1.6F, COLOR_NEGATIVE};

PRESET Film_stock film_stock_vision3_250d = {
    .layers = {
        NEGATIVE_CYAN(.sensitivity = {{0.653F, 0.0309F, 0.0146F, 0.909F}, {0.5945F, 0.0051F, 0.0367F, 0.104F}}, .curve = {-2.78F, 0.795F, 0.562F, 0.263F, 0.394F}, .crystals = {0.648F, 0.0259F, 0.00648F}, .fog = 0.0274F, .scatter = 4.68F),
        NEGATIVE_MAGENTA(.sensitivity = {{0.5563F, 0.0328F, 0.0155F, 0.926F}, {0.4041F, 0.011F, 0.0261F, 0.0158F}}, .curve = {-2.75F, 0.948F, 0.466F, 0.262F, 0.408F}, .crystals = {0.697F, 0.0279F, 0.00697F}, .fog = 0.0237F, .scatter = 3.12F),
        NEGATIVE_YELLOW(.sensitivity = {{0.412F, 0.0235F, 0.034F, 0.84F}, {0.472F, 0.0207F, 0.00654F, 0.755F}}, .curve = {-2.75F, 0.826F, 0.539F, 0.219F, 0.357F}, .crystals = {1.42F, 0.0569F, 0.0142F}, .fog = 0.115F, .scatter = 2.84F)},
    .floor = 0.17F, .masks = {{0.4431F, 0.0524F, 0.0815F, 0.682F}, {0.583F, 0.0267F, 0.0063F, 0.16F}}, .middle_exposure = -1.29F, .balance = 5500.0F, .antihalation = 1.6F, COLOR_NEGATIVE};

PRESET Film_stock film_stock_portra_400 = {
    .layers = {
        NEGATIVE_CYAN(.sensitivity = {{0.6546F, 0.0359F, 0.00794F, 0.881F}, {0.6214F, 0.059F, 0.00304F, 0.0349F}}, .curve = {-2.65F, 2.04F, 0.649F, 0.185F, 0.0517F}, .crystals = {0.643F, 0.0257F, 0.00643F}, .fog = 0.031F, .scatter = 4.93F),
        NEGATIVE_MAGENTA(.sensitivity = {{0.5585F, 0.0337F, 0.0151F, 0.94F}, {0.5063F, 0.14F, 0.00435F, 0.0769F}}, .curve = {-2.71F, 2.39F, 0.44F, 0.121F, 0.86F}, .crystals = {0.719F, 0.0287F, 0.00719F}, .fog = 0.0378F, .scatter = 3.12F),
        NEGATIVE_YELLOW(.sensitivity = {{0.4066F, 0.0131F, 0.0352F, 1.01F}, {0.4714F, 0.0197F, 0.00793F, 0.698F}}, .curve = {-2.86F, 2.45F, 0.628F, 0.13F, 0.0316F}, .crystals = {0.38F, 0.0152F, 0.0038F}, .fog = 0.512F, .scatter = 2.68F)},
    .floor = 0.203F, .masks = {{0.442F, 0.15F, 0.0633F, 0.509F}, {0.5594F, 0.0711F, 0.0188F, 0.3F}}, .middle_exposure = -1.44F, .balance = 5500.0F, .antihalation = 0.6F, COLOR_NEGATIVE};

PRESET Film_stock film_stock_ektar_100 = {
    .layers = {
        NEGATIVE_CYAN(.sensitivity = {{0.6537F, 0.0124F, 0.00914F, 0.746F}, {0.6146F, 0.0193F, 0.0312F, 0.566F}}, .curve = {-2.03F, 1.42F, 0.729F, 0.2F, 0.772F}, .crystals = {0.62F, 0.0248F, 0.0062F}, .fog = 0.0262F, .scatter = 4.93F),
        NEGATIVE_MAGENTA(.sensitivity = {{0.5608F, 0.0404F, 0.0124F, 1.01F}, {0.4046F, 0.0118F, 0.0263F, 0.139F}}, .curve = {-2.07F, 1.63F, 0.482F, 0.14F, 0.874F}, .crystals = {0.509F, 0.0204F, 0.00509F}, .fog = 0.0173F, .scatter = 3.6F),
        NEGATIVE_YELLOW(.sensitivity = {{0.4716F, 0.0242F, 0.00673F, 0.822F}, {0.4081F, 0.0133F, 0.0295F, 0.75F}}, .curve = {-2.24F, 2.74F, 0.673F, 0.158F, 0.974F}, .crystals = {0.64F, 0.0256F, 0.0064F}, .fog = 0.0517F, .scatter = 3.12F)},
    .floor = 0.235F, .masks = {{0.4313F, 0.15F, 0.0541F, 0.481F}, {0.572F, 0.0924F, 0.0139F, 0.34F}}, .middle_exposure = -0.84F, .balance = 5500.0F, .antihalation = 0.6F, COLOR_NEGATIVE};

PRESET Film_stock film_stock_ektachrome_100d = {
    .layers = {
        {.dye = {{0.6636F, 0.0624F, 0.0435F, 0.964F}, {0.3628F, 0.111F, 0.0571F, 0.156F}}, .sensitivity = {{0.6514F, 0.0123F, 0.00503F, 0.827F}, {0.6238F, 0.0203F, 0.0209F, 0.382F}}, .curve = {0.445F, 2.18F, 1.78F, 0.268F, 0.169F}, .crystals = {8.38E-17F, 2.33F, 9.21F}, .fog = 6.82E-15F, .scatter = 6.69F, .depth = 20.0F, .halation = 0.42F, .inhibition = {-0.04F, -0.05F, -0.02F}, .push_contrast = 0.1F},
        {.dye = {{0.5503F, 0.0451F, 0.0388F, 0.932F}, {0.434F, 0.0514F, 0.0139F, 0.105F}}, .sensitivity = {{0.5716F, 0.0211F, 0.00746F, 0.747F}, {0.5393F, 0.026F, 0.0223F, 0.607F}}, .curve = {0.823F, 2.15F, 2.54F, 0.304F, 0.168F}, .crystals = {1.24E-11F, 2.19F, 8.38F}, .fog = 0.00629F, .scatter = 4.16F, .depth = 12.0F, .halation = 0.12F, .inhibition = {-0.05F, -0.04F, -0.035F}, .push_contrast = 0.1F},
        {.dye = {{0.4515F, 0.12F, 0.0335F, 0.565F}, {0.438F, 0.0168F, 0.0405F, 0.354F}}, .sensitivity = {{0.4251F, 0.0155F, 0.0272F, 0.896F}, {0.4662F, 0.00929F, 0.00355F, 0.404F}}, .curve = {0.951F, 2.32F, 2.54F, 0.331F, 0.158F}, .crystals = {2.75E-21F, 7.68F, 23.1F}, .fog = 1.11E-18F, .scatter = 3.41F, .depth = 6.0F, .halation = 0.015F, .inhibition = {-0.02F, -0.035F, -0.04F}, .push_contrast = 0.1F}},
    .floor = 0.164F, .masks = {{0.38F, 0.0726F, 0.0249F, 0.071F}}, .middle_exposure = -0.99F, .balance = 5500.0F, .antihalation = 0.9F, .reversal = 1U, .size_spread = 0.4F, .cloud_density = 0.3F, .inhibitor_reach = 9.0F, .push_speed = 0.25F, .base = 125.0F, .base_index = 1.48F};

PRESET Film_stock film_stock_tri_x_400 = {
    .layers = {{.dye = {{0.55F, 1.0E+6F, 1.0E+6F, 1.0F}}, .sensitivity = {{0.4067F, 0.12F, 0.0426F, 0.908F}, {0.6217F, 0.111F, 0.0122F, 0.536F}}, .curve = {-2.71F, 0.49F, 0.602F, 0.23F, 0.25F}, .crystals = {0.651F, 1.26F, 2.95F}, .fog = 0.0293F, .scatter = 3.6F, .depth = 8.0F, .halation = 0.3F, .push_contrast = 0.22F}},
    .floor = 0.32F, .middle_exposure = -1.6F, .balance = 5500.0F, .antihalation = 0.3F, .size_spread = 0.4F, .cloud_density = 0.6F, .inhibitor_reach = 8.0F, .push_speed = 0.08F, .base = 125.0F, .base_index = 1.48F};

PRESET Film_stock film_stock_vision_2383 = {
    .layers = {
        {.dye = {{0.6615F, 0.0568F, 0.0578F, 1.1F}, {0.3842F, 0.0118F, 0.0373F, 0.305F}}, .sensitivity = {{0.6948F, 0.0167F, 0.0128F, 0.972F}, {0.6448F, 0.0274F, 0.0282F, 0.195F}}, .curve = {1.09F, 1.44F, 12.0F, 0.185F, 0.204F}, .crystals = {0.0684F, 0.538F, 1.17F}, .fog = 0.0054F, .scatter = 1.97F, .depth = 8.0F, .halation = 0.42F, .push_contrast = 0.1F},
        {.dye = {{0.5398F, 0.0383F, 0.0354F, 0.878F}, {0.4268F, 0.0379F, 0.0136F, 0.075F}}, .sensitivity = {{0.5459F, 0.003F, 0.00671F, 0.897F}, {0.5484F, 0.0431F, 0.0143F, 0.257F}}, .curve = {0.705F, 1.26F, 7.48F, 0.211F, 0.199F}, .crystals = {0.0681F, 0.552F, 1.32F}, .fog = 0.00581F, .scatter = 1.25F, .depth = 4.0F, .halation = 0.1F, .push_contrast = 0.1F},
        {.dye = {{0.4466F, 0.036F, 0.0341F, 0.771F}, {0.3618F, 0.146F, 0.15F, 0.0601F}}, .sensitivity = {{0.4744F, 0.0205F, 0.00319F, 0.889F}, {0.4659F, 0.14F, 0.0126F, 0.157F}}, .curve = {0.379F, 0.898F, 8.04F, 0.23F, 0.0714F}, .crystals = {0.188F, 11.2F, 18.8F}, .fog = 0.0845F, .scatter = 3.12F, .depth = 12.0F, .halation = 0.012F, .push_contrast = 0.1F}},
    .floor = 0.0383F, .masks = {{0.38F, 0.008F, 0.0133F, 0.174F}, {0.48F, 0.12F, 0.011F, 0.0384F}}, .balance = 3200.0F, .antihalation = 1.2F, .size_spread = 0.4F, .cloud_density = 0.4F, .inhibitor_reach = 6.0F, .push_speed = 0.05F, .base = 120.0F, .base_index = 1.64F};

#undef NEGATIVE_CYAN
#undef NEGATIVE_MAGENTA
#undef NEGATIVE_YELLOW
#undef COLOR_NEGATIVE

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
