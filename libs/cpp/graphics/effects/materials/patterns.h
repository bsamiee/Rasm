#pragma once

#include "graphics/effects/materials/concrete.h"
#include "graphics/effects/materials/fibers.h"
#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/masonry.h"
#include "graphics/effects/materials/metals.h"
#include "graphics/effects/materials/stone.h"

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
