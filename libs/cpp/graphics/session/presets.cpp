#include "graphics/effects/presets.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <span>
#include <string_view>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/shading/presets.h"
#include "graphics/vector/presets.h"

#include "session.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

auto graphics_presets_read(const char* _Nullable record, const graphics_preset* _Nullable* _Nonnull presets) noexcept -> std::size_t {
    static constexpr auto record_of = [](const graphics_preset& held) static { return std::string_view{held.record}; };
#define GRAPHICS_PRESET(type, called, shown, evidence, constant) \
    graphics_preset{.record = #type, .name = #called, .title = (shown), .source = (evidence), .value = &(constant), .size = sizeof(constant)},
    [[clang::no_destroy]] static const auto shipped = [] static {
        std::array rows{GRAPHICS_EFFECTS_PRESETS(GRAPHICS_PRESET) GRAPHICS_IMAGING_PRESETS(GRAPHICS_PRESET) GRAPHICS_SHADING_PRESETS(GRAPHICS_PRESET) GRAPHICS_VECTOR_PRESETS(GRAPHICS_PRESET)};
        std::ranges::stable_sort(rows, {}, record_of);
        return rows;
    }();
#undef GRAPHICS_PRESET
    const std::span<const graphics_preset> every{shipped};
    const auto of_record = [every](const char& first) { return std::span{std::ranges::equal_range(every, std::string_view{&first}, {}, record_of)}; };
    const auto found = data::outcomes::borrowed(record).transform(of_record).value_or(every);
    *presets = found.data();
    return found.size();
}

#pragma clang assume_nonnull end
