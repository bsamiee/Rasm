#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_bitwise.hpp>

#include <concepts>
#include <cstdint>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/input/input.h"
#include "rhino/input/state.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_style)>, rasm_rhino_pick_style>
              && std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_mode)>, rasm_rhino_pick_mode> && std::same_as<std::underlying_type_t<ON::object_type>, rasm_rhino_object_type>);

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter final : public CRhinoPickFilter {
public:
    // --- [LIFETIME]

    explicit Defined_pick_filter(rasm_rhino_pick_filter_callbacks callbacks)
        : registration_{std::in_place, callbacks} {
        Register();
    }

    Defined_pick_filter(const Defined_pick_filter&) = delete("Rhino's pick filter list holds the address Register gave it");
    Defined_pick_filter(Defined_pick_filter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(const Defined_pick_filter&) -> Defined_pick_filter& = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(Defined_pick_filter&&) -> Defined_pick_filter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~Defined_pick_filter() override;

    friend struct Retirement;

    auto adopt() noexcept -> void {
        if (registration_) {
            registration_->adopt();
        }
    }

    // --- [PICKING]

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_layer_locking, bool ignore_layer_visibility) -> bool override {
        return contain(false, [&] {
            using magic_enum::bitwise_operators::operator|;
            std::uint32_t accepted{};
            const bool answered = registration_ && object != nullptr
                                  && registration_
                                         ->ask(rasm_rhino_pick_filter_event{
                                             .accepted = &accepted,
                                             .object = object->RuntimeSerialNumber(),
                                             .object_type = std::to_underlying(object->ObjectType()),
                                             .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                                             .style = std::to_underlying(context.m_pick_style),
                                             .mode = std::to_underlying(context.m_pick_mode),
                                             .flags = (context.m_bSubSelect ? rasm_rhino_pick_flags_sub_object_selection : rasm_rhino_pick_flags_none)
                                                      | (context.m_bPickGroups ? rasm_rhino_pick_flags_pick_groups : rasm_rhino_pick_flags_none),
                                         })
                                         .has_value();
            return answered && registration_ ? accepted != 0U : CRhinoPickFilter::IsAcceptableCandidate(context, object, ignore_selection_state, ignore_layer_locking, ignore_layer_visibility);
        });
    }

private:
    std::optional<Registration<rasm_rhino_pick_filter_callbacks>> registration_;
    Protected_region::Retire_node retire_node_{};
};

Defined_pick_filter::~Defined_pick_filter() = default;

auto Retirement::operator()(Defined_pick_filter* filter) const noexcept -> void {
    std::unique_ptr<Defined_pick_filter> owned{filter};
    if (owned == nullptr) {
        return;
    }
    owned->registration_.reset();
    if (::RhinoIsMainThread() && !Protected_region::active()) {
        return;
    }
    Protected_region::Retire_node& node = owned->retire_node_;
    node.context = owned.release();
    node.run = [](void* _Nullable context) noexcept -> void { const std::unique_ptr<Defined_pick_filter> retired{static_cast<Defined_pick_filter*>(context)}; };
    Protected_region::retire(node);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_input_pick_filter_register(rasm_rhino_session* session, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* filter) noexcept {
    return boundary(borrowed(filter), [session, callbacks] {
        return present(session, Refusal::invalid).and_then([callbacks](rasm_rhino_session& held) {
            return held.input->pick_filters.add([callbacks](rasm_rhino_handle) {
                auto made = std::make_unique<Defined_pick_filter>(callbacks);
                made->adopt();
                return std::unique_ptr<Defined_pick_filter, Retirement>{made.release()};
            });
        });
    });
}

}
