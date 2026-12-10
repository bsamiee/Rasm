#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGError.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <span>

#include "boundary.hpp"
#include "sky_light_processes.h"
#include "window_overlay.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" std::int32_t rasm_focus_key_window_post(const std::uint64_t psn, const std::uint32_t window_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        std::array<std::uint8_t, 0x100U> record{};
        record[0x04U] = 0xF8U;
        record[0x08U] = 0x01U;
        record[0x3AU] = 0x10U;
        const std::span<std::uint8_t, 0x100U> view{record};
        std::ranges::copy(std::bit_cast<std::array<std::uint8_t, sizeof(CGPoint)>>(CGPoint{.x = 300000.0, .y = 300000.0}), view.subspan<0x20U, sizeof(CGPoint)>().begin());
        std::ranges::copy(std::bit_cast<std::array<std::uint8_t, sizeof(std::uint32_t)>>(window_id), view.subspan<0x3CU, sizeof(std::uint32_t)>().begin());
        return rasm_sls_raw_event_record_post(psn, record.data(), record.size());
    });
}

extern "C" std::int32_t rasm_focus_same_app_handoff_post(const std::uint64_t psn) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        std::array<std::uint8_t, 0x100U> record{};
        record[0x04U] = 0xF8U;
        record[0x08U] = 0x0DU;
        record[0x8AU] = 0x01U;
        return rasm_sls_raw_event_record_post(psn, record.data(), record.size());
    });
}
