#include <magic_enum/magic_enum_bitwise.hpp>

#include <concepts>
#include <cstdint>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_style)>, RasmRhinoPickStyle>
              && std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_mode)>, RasmRhinoPickMode> && std::same_as<std::underlying_type_t<ON::object_type>, RasmRhinoObjectType>);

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

    ~DefinedPickFilter() override;

    friend struct Retirement;

    // --- [PICKING]

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_layer_locking, bool ignore_layer_visibility) -> bool override {
        using magic_enum::bitwise_operators::operator|;
        std::uint32_t accepted{};
        const bool answered = registration_ && object != nullptr
                              && registration_
                                     ->ask(RasmRhinoPickFilterEvent{
                                         .accepted = &accepted,
                                         .object = object->RuntimeSerialNumber(),
                                         .object_type = std::to_underlying(object->ObjectType()),
                                         .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                                         .style = std::to_underlying(context.m_pick_style),
                                         .mode = std::to_underlying(context.m_pick_mode),
                                         .flags = (context.m_bSubSelect ? RasmRhinoPickFlagsSubObjectSelection : RasmRhinoPickFlagsNone)
                                                  | (context.m_bPickGroups ? RasmRhinoPickFlagsPickGroups : RasmRhinoPickFlagsNone),
                                     })
                                     .has_value();
        return answered && registration_ ? accepted != 0U : CRhinoPickFilter::IsAcceptableCandidate(context, object, ignore_selection_state, ignore_layer_locking, ignore_layer_visibility);
    }

private:
    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration_;
};

DefinedPickFilter::~DefinedPickFilter() = default;

auto Retirement::operator()(DefinedPickFilter* filter) const noexcept -> void {
    filter->registration_.reset();
    ProtectedRegion::retire(std::unique_ptr<DefinedPickFilter>{filter});
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_pick_filter_register(RasmRhinoSession* session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoHandle* filter) noexcept {
    return status_of(
        session->input->pick_filters.add([callbacks](RasmRhinoHandle) { return std::unique_ptr<DefinedPickFilter, Retirement>{std::make_unique<DefinedPickFilter>(callbacks).release()}; }), *filter);
}

}
