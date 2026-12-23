#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/ceramics.h"
#include "graphics/materials/concrete.h"
#include "graphics/materials/fabric.h"
#include "graphics/materials/field.h"
#include "graphics/materials/flakes.h"
#include "graphics/materials/liquid_metal.h"
#include "graphics/materials/machining.h"
#include "graphics/materials/masonry.h"
#include "graphics/materials/paper.h"
#include "graphics/materials/stone.h"
#include "graphics/materials/timber.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#define INSTANTIATE_PATTERNS(form) \
    form("paper", Paper); \
    form("timber", Timber); \
    form("stone", Stone); \
    form("concrete", Concrete); \
    form("masonry_running", Masonry<Bond::running>); \
    form("masonry_flemish", Masonry<Bond::flemish>); \
    form("masonry_herringbone", Masonry<Bond::herringbone>); \
    form("masonry_patterned", Masonry<Bond::patterned>); \
    form("fabric", Fabric); \
    form("liquid_metal", Liquid_metal); \
    form("metal_flake", Metal_flake); \
    form("ceramic", Ceramic); \
    form("terrazzo", Terrazzo); \
    form("machined_linear", Machined<Machining::linear>); \
    form("machined_circular", Machined<Machining::circular>); \
    form("machined_crossed", Machined<Machining::crossed>); \
    form("lit", Lit); \
    form("thin_film", Thin_film)

#endif
