#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "sprites.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sprite_drawing {
    scheduling::Resource sprites{};
    scheduling::Resource count{};
    scheduling::Resource scene{};
    scheduling::Resource depth{};
    scheduling::Resource pictures{};
    scheduling::Resource light{};
    scheduling::Resource transmission{};
    scheduling::Resource froxel_light{};
    scheduling::Resource froxel_transmission{};
    scheduling::Resource picture{};
    scheduling::Resource nearest{};
    scheduling::Resource surface{};
    scheduling::Resource motion{};
    scheduling::Resource identity{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_sprites(scheduling::Plan& plan, effect_sprites drawing, const scheduling_request& request, const Sprite_drawing& reads) -> void;

}
