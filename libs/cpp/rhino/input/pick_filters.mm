#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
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

    explicit DefinedPickFilter(RasmRhinoPickFilterCallbacks callbacks)
        : registration_{std::in_place, callbacks} {
        Register();
    }

    DefinedPickFilter(const DefinedPickFilter&) = delete("Rhino's pick filter list holds the address Register gave it");
    DefinedPickFilter(DefinedPickFilter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(const DefinedPickFilter&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(DefinedPickFilter&&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~DefinedPickFilter() override = default;

    static auto retire(std::unique_ptr<DefinedPickFilter> filter) -> void {
        filter->registration_.reset();
        ProtectedRegion::retire(std::move(filter));
    }

    // --- [PICKING]

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool, bool, bool) -> bool override {
        const ProtectedRegion region;
        const std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration = registration_;
        if (!registration) {
            return true;
        }
        const RasmRhinoPickFilterEvent event{
            .object = object->RuntimeSerialNumber(),
            .object_type = static_cast<std::uint32_t>(object->ObjectType()),
            .view = CRhinoView::RuntimeSerialNumber(context.m_view),
            .style = static_cast<RasmRhinoPickStyle>(context.m_pick_style),
            .mode = static_cast<RasmRhinoPickMode>(context.m_pick_mode),
            .flags = flag_of(context.m_bSubSelect, RasmRhinoPickFlagBitsSubobjectSelection) | flag_of(context.m_bPickGroups, RasmRhinoPickFlagBitsGroupSelection),
        };
        return registration->ask(event) != RasmRhinoStatusDeclined || !registration_;
    }

private:
    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto add_filter(State& state, RasmRhinoPickFilterCallbacks callbacks) -> std::expected<RasmRhinoPickFilterHandle, Refusal> {
    return state.pick_filters
        .add([callbacks](RasmRhinoHandle) {
            return std::shared_ptr<DefinedPickFilter>{std::make_unique<DefinedPickFilter>(callbacks).release(),
                                                      [](DefinedPickFilter* removed) { DefinedPickFilter::retire(std::unique_ptr<DefinedPickFilter>{removed}); }};
        })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoPickFilterHandle{.handle = handle}; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoPickFilterHandle* _Nonnull filter) noexcept {
    return status_of(add_filter(*session->input, callbacks), *filter);
}

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter) noexcept {
    return status_of(session->input->pick_filters.remove(filter.handle));
}

}
