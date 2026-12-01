#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/session.hpp"

namespace rasm::rhino::input {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickStyleNone), std::to_underlying(CRhinoPickContext::no_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStylePointPick), std::to_underlying(CRhinoPickContext::point_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleWindowPick), std::to_underlying(CRhinoPickContext::window_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleCrossingPick), std::to_underlying(CRhinoPickContext::crossing_pick)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickModeWireframe), std::to_underlying(CRhinoPickContext::wireframe_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickModeShaded), std::to_underlying(CRhinoPickContext::shaded_pick)));

// --- [SERVICES] ------------------------------------------------------------------------

DefinedPickFilter::DefinedPickFilter(std::weak_ptr<State> state, RasmRhinoHandle handle, RasmRhinoPickRules rules)
    : state_{std::move(state)}, handle_{handle} {
    filter_.SetGeometryFilter(rules.object_types);
    filter_.SetGeometryAttributeFilter(rules.geometry_attributes);
    Register();
}

auto DefinedPickFilter::IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_locking, bool ignore_visibility) -> bool {
    if (object == nullptr || !CRhinoPickFilter::IsAcceptableCandidate(context, object, ignore_selection_state, ignore_locking, ignore_visibility)
        || (static_cast<unsigned int>(object->ObjectType()) & filter_.GeometryFilter()) == 0U || !filter_.PassesGeometryAttributeFilter(object, object->Geometry(), ON_COMPONENT_INDEX{})) {
        return false;
    }
    const RasmRhinoPickFilterEvent event{
        .object = identity_of(*object),
        .filter = {.handle = handle_},
        .view = CRhinoView::RuntimeSerialNumber(context.m_view),
        .style = static_cast<RasmRhinoPickStyle>(context.m_pick_style),
        .mode = static_cast<RasmRhinoPickMode>(context.m_pick_mode),
        .flags = flag_of(context.m_bSubSelect, RasmRhinoPickFlagBitsSubobjectSelection) | flag_of(context.m_bPickGroups, RasmRhinoPickFlagBitsGroupSelection)
                 | flag_of(ignore_selection_state, RasmRhinoPickFlagBitsIgnoreSelectionState) | flag_of(ignore_locking, RasmRhinoPickFlagBitsIgnoreLocking)
                 | flag_of(ignore_visibility, RasmRhinoPickFlagBitsIgnoreVisibility),
    };
    return rhino::ask(state_, [](State& state, RasmRhinoHandle handle) { return registration_of(state.pick_filters, handle, &PickFilter::registration); }, handle_, event) != RasmRhinoStatusDeclined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto add_filter(const std::shared_ptr<State>& state, RasmRhinoPickRules rules, std::optional<RasmRhinoPickFilterCallbacks> callbacks) -> std::expected<RasmRhinoPickFilterHandle, Refusal> {
    return state->pick_filters
        .add([&state, rules, callbacks](RasmRhinoHandle handle) {
            return PickFilter{
                .registration = callbacks.transform([](RasmRhinoPickFilterCallbacks registered) { return Registration{registered}; }),
                .filter = std::make_unique<DefinedPickFilter>(state, handle, rules),
            };
        })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoPickFilterHandle{.handle = handle}; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                            RasmRhinoPickRules rules,
                                                            const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                            RasmRhinoPickFilterHandle* _Nonnull filter) noexcept {
    return status_of(add_filter(session->input, rules, callbacks == nullptr ? std::nullopt : std::optional{*callbacks}), *filter);
}

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter) noexcept {
    return status_of(session->input->pick_filters.remove(filter.handle));
}

}
