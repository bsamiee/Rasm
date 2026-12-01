#include <bit>
#include <memory>
#include <optional>
#include <utility>

#include "input/input.h"
#include "input/state.hpp"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"
#include "runtime/session.hpp"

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
    : state_{std::move(state)}, handle_{handle}, object_types_{rules.object_types} {
    attributes_.SetGeometryAttributeFilter(rules.geometry_attributes);
    Register();
}

auto DefinedPickFilter::IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_locking, bool ignore_visibility) -> bool {
    if (!CRhinoPickFilter::IsAcceptableCandidate(context, object, ignore_selection_state, ignore_locking, ignore_visibility) || object == nullptr
        || (static_cast<unsigned int>(object->ObjectType()) & object_types_) == 0U || !attributes_.PassesGeometryAttributeFilter(object, object->Geometry(), ON_COMPONENT_INDEX{})) {
        return false;
    }
    const std::shared_ptr<State> state = state_.lock();
    const auto callbacks = state == nullptr ? std::nullopt
                                            : state->pick_filters.find(handle_)
                                                  .transform([](const PickFilter& filter) {
                                                      return filter.registration.and_then([](const Registration<RasmRhinoPickFilterCallbacks>& registration) { return registration.callbacks(); });
                                                  })
                                                  .value_or(std::nullopt);
    if (!callbacks) {
        return true;
    }
    const RasmRhinoPickFilterEvent event{
        .object = {.document = object->DocumentRuntimeSerialNumber(), .id = std::bit_cast<RasmRhinoUuid>(object->ModelObjectId())},
        .filter = {.handle = handle_},
        .view = CRhinoView::RuntimeSerialNumber(context.m_view),
        .style = static_cast<RasmRhinoPickStyle>(context.m_pick_style),
        .mode = static_cast<RasmRhinoPickMode>(context.m_pick_mode),
        .flags = static_cast<RasmRhinoPickFlags>(flag_of(context.m_bSubSelect, RasmRhinoPickFlagsSubobjectSelection) | flag_of(context.m_bPickGroups, RasmRhinoPickFlagsGroupSelection)
                                                 | flag_of(ignore_selection_state, RasmRhinoPickFlagsIgnoreSelectionState) | flag_of(ignore_locking, RasmRhinoPickFlagsIgnoreLocking)
                                                 | flag_of(ignore_visibility, RasmRhinoPickFlagsIgnoreVisibility)),
    };
    return rhino::ask(state->pick_filters, handle_, *callbacks, event) == RasmRhinoStatusDone;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                            RasmRhinoPickRules rules,
                                                            const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                            RasmRhinoPickFilterHandle* _Nonnull filter) noexcept {
    const std::shared_ptr<State>& state = session->input;
    const auto added = state->pick_filters
                           .add([&state, rules, callbacks](RasmRhinoHandle handle) {
                               return PickFilter{
                                   .registration = callbacks == nullptr ? std::nullopt : std::optional{Registration{*callbacks}},
                                   .filter = std::make_unique<DefinedPickFilter>(state, handle, rules),
                               };
                           })
                           .transform([](RasmRhinoHandle handle) { return RasmRhinoPickFilterHandle{.handle = handle}; });
    return status_of(added, *filter);
}

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter) noexcept {
    return status_of(session->input->pick_filters.remove(filter.handle));
}

}
