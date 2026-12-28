#include "graphics/effects/presets.h"

#include <algorithm>
#include <array>
#include <span>
#include <string_view>

#include "graphics/imaging/presets.h"
#include "graphics/shading/presets.h"
#include "graphics/vector/presets.h"
#include "session.h"

#pragma clang assume_nonnull begin

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto record_of = [](const graphics_preset& held) static { return std::string_view{held.record}; };

auto shipped() -> std::span<const graphics_preset> {
#define GRAPHICS_PRESET(type, called, shown, evidence, constant) graphics_preset{.record = #type, .name = #called, .title = shown, .source = evidence, .value = &constant, .size = sizeof(constant)},
    static const auto held = [] static {
        std::array rows{GRAPHICS_EFFECTS_PRESETS(GRAPHICS_PRESET) GRAPHICS_IMAGING_PRESETS(GRAPHICS_PRESET) GRAPHICS_SHADING_PRESETS(GRAPHICS_PRESET) GRAPHICS_VECTOR_PRESETS(GRAPHICS_PRESET)};
        std::ranges::stable_sort(rows, {}, record_of);
        return rows;
    }();
#undef GRAPHICS_PRESET
    return held;
}

}

// --- [INTERFACE]

auto graphics_presets_read(const char* _Nullable record, const graphics_preset* _Nullable* _Nonnull presets) noexcept -> size_t {
    const auto every = shipped();
    const auto found = record != nullptr ? std::span{std::ranges::equal_range(every, std::string_view{record}, {}, record_of)} : every;
    *presets = found.data();
    return found.size();
}

#pragma clang assume_nonnull end
