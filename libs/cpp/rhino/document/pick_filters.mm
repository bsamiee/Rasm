#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_bitwise.hpp>

#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/document/document.h"
#include "rhino/document/state.hpp"

namespace rasm::rhino::document {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_style)>, rasm_rhino_pick_style>
              && std::same_as<std::underlying_type_t<decltype(CRhinoPickContext::m_pick_mode)>, rasm_rhino_pick_mode> && std::same_as<std::underlying_type_t<ON::object_type>, rasm_rhino_object_type>);

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter final : public CRhinoPickFilter, public Protected_region::Retire_node {
public:
    // --- [LIFETIME]

    explicit Defined_pick_filter(rasm_rhino_pick_filter_callbacks callbacks)
        : registration_{std::in_place, callbacks} {
        Register();
    }

    Defined_pick_filter(Defined_pick_filter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(Defined_pick_filter&&) -> Defined_pick_filter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~Defined_pick_filter() override;

    friend struct State;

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
};

Defined_pick_filter::~Defined_pick_filter() = default;

auto State::register_pick_filter(rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return require_callbacks(callbacks).and_then([this, callbacks] {
        return pick_filters.add([callbacks](rasm_rhino_handle) {
            auto made = std::make_shared<Defined_pick_filter>(callbacks);
            made->adopt();
            return made;
        });
    });
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
    return pick_filters.take(handle).transform([](std::shared_ptr<Defined_pick_filter> filter) noexcept {
        filter->registration_.reset();
        Protected_region::end(std::move(filter));
    });
}

}
