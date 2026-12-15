#include "rhino/interactive/gestures/keys.h"

#import <AppKit/NSEvent.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array held_keys{
    values::Row{.encoded = rasm_rhino_key_flags_shift, .decoded = VK_SHIFT},
    values::Row{.encoded = rasm_rhino_key_flags_command, .decoded = VK_CONTROL},
    values::Row{.encoded = rasm_rhino_key_flags_option, .decoded = VK_MENU},
    values::Row{.encoded = rasm_rhino_key_flags_escape, .decoded = VK_ESCAPE},
    values::Row{.encoded = rasm_rhino_key_flags_left_button, .decoded = VK_LBUTTON},
    values::Row{.encoded = rasm_rhino_key_flags_right_button, .decoded = VK_RBUTTON},
    values::Row{.encoded = rasm_rhino_key_flags_middle_button, .decoded = VK_MBUTTON}
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_held_keys_read(rasm_rhino_key_flags* keys) noexcept {
    return values::boundary(values::borrowed(keys), [] {
        const std::uint32_t control = (NSEvent.modifierFlags & NSEventModifierFlagControl) != 0U ? std::to_underlying(rasm_rhino_key_flags_control) : 0U;
        auto down = held_keys
                    | std::views::filter([](const auto& key) static { return (RhinoGetAsyncKeyState(key.decoded) & 0x8000) != 0; })
                    | std::views::transform([](const auto& key) static { return std::to_underlying(key.encoded); });
        return std::expected<rasm_rhino_key_flags, values::Rhino_error>{static_cast<rasm_rhino_key_flags>(std::ranges::fold_left(down, control, std::bit_or{}))};
    });
}

}
