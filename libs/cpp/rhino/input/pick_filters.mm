#include <cstdint>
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

namespace {

constexpr Correspondence pick_styles{
    Row{.face = RasmRhinoPickStyleNone, .sdk = CRhinoPickContext::no_pick},
    Row{.face = RasmRhinoPickStylePointPick, .sdk = CRhinoPickContext::point_pick},
    Row{.face = RasmRhinoPickStyleWindowPick, .sdk = CRhinoPickContext::window_pick},
    Row{.face = RasmRhinoPickStyleCrossingPick, .sdk = CRhinoPickContext::crossing_pick},
};

constexpr Correspondence pick_modes{
    Row{.face = RasmRhinoPickModeWireframe, .sdk = CRhinoPickContext::wireframe_pick},
    Row{.face = RasmRhinoPickModeShaded, .sdk = CRhinoPickContext::shaded_pick},
};

}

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

    friend struct Retirement;

    // --- [PICKING]

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_layer_locking, bool ignore_layer_visibility) -> bool override {
        const ProtectedRegion region;
        std::uint32_t accepted{};
        const std::optional<RasmRhinoStatus> status = registration_ && object != nullptr ? ask(*registration_, context, *object, accepted) : std::nullopt;
        return status == RasmRhinoStatusDone && registration_ ? accepted != 0U
                                                              : CRhinoPickFilter::IsAcceptableCandidate(context, object, ignore_selection_state, ignore_layer_locking, ignore_layer_visibility);
    }

private:
    static auto ask(const Registration<RasmRhinoPickFilterCallbacks>& registration, const CRhinoPickContext& context, const CRhinoObject& object, std::uint32_t& accepted)
        -> std::optional<RasmRhinoStatus> {
        return pick_styles.encode(context.m_pick_style).and_then([&registration, &context, &object, &accepted](RasmRhinoPickStyle style) {
            return pick_modes.encode(context.m_pick_mode).transform([&registration, &context, &object, &accepted, style](RasmRhinoPickMode mode) {
                return registration.ask(RasmRhinoPickFilterEvent{
                    .accepted = &accepted,
                    .object = object.RuntimeSerialNumber(),
                    .object_type = static_cast<std::uint32_t>(object.ObjectType()),
                    .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                    .style = style,
                    .mode = mode,
                    .flags = flag_of(context.m_bSubSelect, RasmRhinoPickFlagBitsSubObjectSelection) | flag_of(context.m_bPickGroups, RasmRhinoPickFlagBitsPickGroups),
                });
            });
        });
    }

    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration_;
};

auto Retirement::operator()(DefinedPickFilter* filter) const noexcept -> void {
    filter->registration_.reset();
    ProtectedRegion::retire(std::unique_ptr<DefinedPickFilter>{filter});
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_register(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoHandle* _Nonnull filter) noexcept {
    return status_of(
        session->input->pick_filters.add([callbacks](RasmRhinoHandle) { return std::unique_ptr<DefinedPickFilter, Retirement>{std::make_unique<DefinedPickFilter>(callbacks).release()}; }), *filter);
}

}
