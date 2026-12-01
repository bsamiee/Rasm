#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickStyleNone), std::to_underlying(CRhinoPickContext::no_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStylePointPick), std::to_underlying(CRhinoPickContext::point_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleWindowPick), std::to_underlying(CRhinoPickContext::window_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickStyleCrossingPick), std::to_underlying(CRhinoPickContext::crossing_pick)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPickModeWireframe), std::to_underlying(CRhinoPickContext::wireframe_pick))
              && std::cmp_equal(std::to_underlying(RasmRhinoPickModeShaded), std::to_underlying(CRhinoPickContext::shaded_pick)));

// --- [SERVICES] ------------------------------------------------------------------------

class DefinedPickFilter final : public CRhinoPickFilter {
public:
    // --- [LIFETIME]

    DefinedPickFilter(RasmRhinoHandle handle, RasmRhinoPickRules rules, std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration)
        : registration_{std::move(registration)}, handle_{handle} {
        if (rules.object_types != 0U || rules.geometry_attributes != 0U) {
            CRhinoGetObject& ruled = rules_.emplace();
            ruled.SetGeometryFilter(rules.object_types == 0U ? std::to_underlying(CRhinoGetObject::any_object) : rules.object_types);
            ruled.SetGeometryAttributeFilter(rules.geometry_attributes);
        }
        Register();
    }

    DefinedPickFilter(const DefinedPickFilter&) = delete("Rhino's pick filter list holds the address Register gave it");
    DefinedPickFilter(DefinedPickFilter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(const DefinedPickFilter&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(DefinedPickFilter&&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~DefinedPickFilter() override = default;

    static auto retire(std::unique_ptr<DefinedPickFilter> filter) -> void {
        filter->rules_.reset();
        filter->registration_.reset();
        ProtectedRegion::retire(std::move(filter));
    }

    // --- [PICKING]

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_locking, bool ignore_visibility) -> bool override {
        if (object == nullptr || (rules_ && !object->PickFilter(*rules_, context.m_bSubSelect || (context.m_go != nullptr && context.m_go->SubObjectSelect())))) {
            return false;
        }
        if (!registration_) {
            return true;
        }
        const ProtectedRegion region;
        const Registration registration = *registration_;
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
        return registration.ask(event) != RasmRhinoStatusDeclined || !registration_;
    }

private:
    std::optional<CRhinoGetObject> rules_;
    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration_;
    RasmRhinoHandle handle_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto add_filter(State& state, RasmRhinoPickRules rules, std::optional<RasmRhinoPickFilterCallbacks> callbacks) -> std::expected<RasmRhinoPickFilterHandle, Refusal> {
    return state.pick_filters
        .add([rules, callbacks](RasmRhinoHandle handle) {
            auto filter = std::make_unique<DefinedPickFilter>(handle, rules, callbacks.transform([](RasmRhinoPickFilterCallbacks registered) { return Registration{registered}; }));
            return std::shared_ptr<DefinedPickFilter>{filter.release(), [](DefinedPickFilter* removed) { DefinedPickFilter::retire(std::unique_ptr<DefinedPickFilter>{removed}); }};
        })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoPickFilterHandle{.handle = handle}; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                            RasmRhinoPickRules rules,
                                                            const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                            RasmRhinoPickFilterHandle* _Nonnull filter) noexcept {
    return status_of(add_filter(*session->input, rules, callbacks == nullptr ? std::nullopt : std::optional{*callbacks}), *filter);
}

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter) noexcept {
    return status_of(session->input->pick_filters.remove(filter.handle));
}

}
