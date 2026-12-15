#include "rhino/interactive/gestures/keys.h"

#import <AppKit/NSEvent.h>

#include <array>
#include <expected>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::interactive::gestures {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_held_keys_read(rasm_rhino_key_flags* keys) noexcept {
    return values::boundary(values::borrowed(keys), [] {
        constexpr auto down = [](int key) static { return (RhinoGetAsyncKeyState(key) & 0x8000) != 0; };
        return std::expected<rasm_rhino_key_flags, values::Rhino_error>{values::held_flags(std::array{
            values::Row{.encoded = rasm_rhino_key_flags_shift, .decoded = down(VK_SHIFT)},
            values::Row{.encoded = rasm_rhino_key_flags_command, .decoded = down(VK_CONTROL)},
            values::Row{.encoded = rasm_rhino_key_flags_option, .decoded = down(VK_MENU)},
            values::Row{.encoded = rasm_rhino_key_flags_control, .decoded = (NSEvent.modifierFlags & NSEventModifierFlagControl) != 0U},
            values::Row{.encoded = rasm_rhino_key_flags_escape, .decoded = down(VK_ESCAPE)},
            values::Row{.encoded = rasm_rhino_key_flags_left_button, .decoded = down(VK_LBUTTON)},
            values::Row{.encoded = rasm_rhino_key_flags_right_button, .decoded = down(VK_RBUTTON)},
            values::Row{.encoded = rasm_rhino_key_flags_middle_button, .decoded = down(VK_MBUTTON)}
        })};
    });
}

}
