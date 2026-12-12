#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/hosts/state.hpp"

namespace rasm::rhino::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add(
    scene::State& scene, ui::State& ui, widgets::State& widgets, grips::State& grips, rasm_rhino_handle list, const rasm_rhino_host& spec, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal> {
    switch (spec.kind) {
    case rasm_rhino_host_kind_overlay:
        return ui::add_ui_object(scene, ui, list, spec.data.overlay, now, boot);
    case rasm_rhino_host_kind_widget:
        return widgets::add_object(scene, widgets, grips, list, spec.data.widget);
    case rasm_rhino_host_kind_phantom:
        return widgets::add_phantom(scene, widgets, grips, list, spec.data.phantom);
    case rasm_rhino_host_kind_grips:
        return grips::attach_grips(scene, grips, list, spec.data.grips, now);
    case rasm_rhino_host_kind_conduit:
        return scene::add_conduit(scene, list, spec.data.conduit);
    }
    return std::unexpected{Refusal::invalid};
}

}
