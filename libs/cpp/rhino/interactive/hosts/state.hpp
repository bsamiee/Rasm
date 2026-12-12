#pragma once

#include <expected>

#include "rhino/core/status.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/widget/state.hpp"

namespace rasm::rhino::scene {

auto add_conduit(State& state, rasm_rhino_handle list, const rasm_rhino_conduit& spec) -> std::expected<rasm_rhino_handle, Refusal>;

}

namespace rasm::rhino::hosts {

auto add(
    scene::State& scene, ui::State& ui, widgets::State& widgets, grips::State& grips, rasm_rhino_handle list, const rasm_rhino_host& spec, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal>;

}
