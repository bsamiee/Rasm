#pragma once

#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "sprites.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sprite_reads {
    scheduling::Resource sprites{scheduling::Resource::none};
    scheduling::Resource count{scheduling::Resource::none};
    scheduling::Resource scene{scheduling::Resource::none};
    scheduling::Resource depth{scheduling::Resource::none};
    scheduling::Resource pictures{scheduling::Resource::none};
    scheduling::Resource light{scheduling::Resource::none};
    scheduling::Resource transmission{scheduling::Resource::none};
    scheduling::Resource froxel_light{scheduling::Resource::none};
    scheduling::Resource froxel_transmission{scheduling::Resource::none};
};

struct Sprite_pictures {
    scheduling::Resource picture{scheduling::Resource::none};
    scheduling::Resource nearest{scheduling::Resource::none};
    scheduling::Resource surface{scheduling::Resource::none};
    scheduling::Resource motion{scheduling::Resource::none};
    scheduling::Resource identity{scheduling::Resource::none};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<void, scheduling_refusal>;

auto drawn(scheduling::Plan& plan, const effect_sprites& drawing, const scheduling_request& request, const Sprite_reads& reads, Sprite_pictures into = {}) -> Sprite_pictures;

}
