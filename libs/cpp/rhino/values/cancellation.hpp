#pragma once

#include <algorithm>
#include <bit>
#include <optional>

#include "rhino/values/cancellation.h"

namespace rhino::values {

// --- [SERVICES] ------------------------------------------------------------------------

class Cancellation {
public:
    explicit Cancellation(rasm_rhino_cancellation asked) noexcept
        : asked_{asked} {
        std::ranges::for_each(terminator(), [this](ON_Terminator& asking) {
            asking.SetTerminationQueryCallbackFunction(
                [](ON__UINT_PTR context) static noexcept {
                    const auto& [state, requested] = std::bit_cast<const Cancellation*>(context)->asked_;
                    return requested(state);
                },
                std::bit_cast<ON__UINT_PTR>(this));
        });
    }

    ~Cancellation() = default;
    Cancellation(Cancellation&&) = delete("ON_Terminator holds this address as its callback context");
    auto operator=(Cancellation&&) -> Cancellation& = delete("ON_Terminator holds this address as its callback context");

    auto terminator() [[clang::lifetimebound]] -> std::optional<ON_Terminator&> { return asked_.requested == nullptr ? std::nullopt : std::optional<ON_Terminator&>{terminator_}; }

private:
    rasm_rhino_cancellation asked_;
    ON_Terminator terminator_{};
};

}
