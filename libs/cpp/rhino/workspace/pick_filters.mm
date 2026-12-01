#include <bit>
#include <memory>
#include <optional>
#include <utility>

#include "scripting/handles.hpp"
#include "scripting/session.hpp"
#include "workspace/state.hpp"
#include "workspace/workspace.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace rasm::rhino::workspace {

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickStyleNone), std::to_underlying(CRhinoPickContext::no_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStylePointPick), std::to_underlying(CRhinoPickContext::point_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleWindowPick), std::to_underlying(CRhinoPickContext::window_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleCrossingPick), std::to_underlying(CRhinoPickContext::crossing_pick)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickModeWireframe), std::to_underlying(CRhinoPickContext::wireframe_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickModeShaded), std::to_underlying(CRhinoPickContext::shaded_pick)));

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::workspace {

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
        .subobject_selection = context.m_bSubSelect ? 1U : 0U,
        .group_selection = context.m_bPickGroups ? 1U : 0U,
        .ignore_selection_state = ignore_selection_state ? 1U : 0U,
        .ignore_locking = ignore_locking ? 1U : 0U,
        .ignore_visibility = ignore_visibility ? 1U : 0U,
    };
    return callbacks->on(callbacks->context, &event) == RasmRhinoStatusDone;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_workspace_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                     RasmRhinoPickRules rules,
                                                     const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                     RasmRhinoPickFilterHandle* _Nonnull filter) noexcept {
    const std::shared_ptr<rasm::rhino::workspace::State>& state = session->workspace;
    const auto added = state->pick_filters
                           .add([&state, rules, callbacks](RasmRhinoHandle handle) {
                               return rasm::rhino::workspace::PickFilter{
                                   .registration = callbacks == nullptr ? std::nullopt : std::optional{rasm::rhino::workspace::Registration{*callbacks}},
                                   .filter = std::make_unique<rasm::rhino::workspace::DefinedPickFilter>(state, handle, rules),
                               };
                           })
                           .transform([](RasmRhinoHandle handle) { return RasmRhinoPickFilterHandle{.handle = handle}; });
    return rasm::rhino::status_of(added, *filter);
}

RasmRhinoStatus rasm_rhino_workspace_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter) noexcept {
    return rasm::rhino::status_of(session->workspace->pick_filters.remove(filter.handle));
}
