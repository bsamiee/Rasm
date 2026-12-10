#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "launch_services.h"

#include <CoreFoundation/CFBase.h>

#include <cstdint>

#include "boundary.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

extern const CFStringRef rasm_raw_ls_permitted_front_asns_array_key __asm__("__kLSPermittedFrontASNsArrayKey") __attribute__((weak_import));
[[gnu::nothrow]] CFTypeRef _Nullable rasm_raw_ls_copy_meta_application_information_item(std::int32_t session, CFStringRef key) CF_RETURNS_RETAINED __asm__("__LSCopyMetaApplicationInformationItem")
    __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" CFTypeRef _Nullable rasm_ls_permitted_front_asns_copy() noexcept {
    constexpr std::int32_t k_ls_default_session_id{-2};
    return rasm::private_spi::contain(nullptr, [&] -> CFTypeRef {
        return (&rasm_raw_ls_copy_meta_application_information_item != nullptr && &rasm_raw_ls_permitted_front_asns_array_key != nullptr)
                   ? rasm_raw_ls_copy_meta_application_information_item(k_ls_default_session_id, rasm_raw_ls_permitted_front_asns_array_key)
                   : nullptr;
    });
}
