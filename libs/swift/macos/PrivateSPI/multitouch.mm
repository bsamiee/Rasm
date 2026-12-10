#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "multitouch.h"

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFString.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOTypes.h>
#include <IOKit/hid/IOHIDProperties.h>
#include <IOKit/hidsystem/IOHIDEventSystemClient.h>
#include <IOKit/hidsystem/IOHIDParameter.h>
#include <mach/kern_return.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_raw_mt_touch;
using Rasm_raw_mt_contact_callback = void (*)(CFTypeRef device, const Rasm_raw_mt_touch* _Nullable touches, std::int32_t count, double timestamp, std::int32_t frame, void* _Nullable refcon);
using Io_object = rasm::private_spi::Unique_resource<io_object_t, IO_OBJECT_NULL, IOObjectRelease>;

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Rasm_raw_mt_point {
    float x;
    float y;
};

struct Rasm_raw_mt_vector {
    Rasm_raw_mt_point position;
    Rasm_raw_mt_point velocity;
};

struct Rasm_raw_mt_touch {
    std::int32_t frame;
    std::int32_t reserved_padding;
    double timestamp;
    std::int32_t path_index;
    std::int32_t state;
    std::int32_t finger_id;
    std::int32_t hand_id;
    Rasm_raw_mt_vector normalized;
    float z_total;
    std::int32_t field9;
    float angle;
    float major_axis;
    float minor_axis;
    Rasm_raw_mt_vector absolute;
    std::int32_t field14;
    std::int32_t field15;
    float z_density;
};

static_assert(sizeof(Rasm_raw_mt_touch) == 96U);
static_assert(offsetof(Rasm_raw_mt_touch, path_index) == 16U);
static_assert(offsetof(Rasm_raw_mt_touch, state) == 20U);
static_assert(offsetof(Rasm_raw_mt_touch, finger_id) == 24U);
static_assert(offsetof(Rasm_raw_mt_touch, normalized) == 32U);
static_assert(offsetof(Rasm_raw_mt_touch, angle) == 0x38U);
static_assert(offsetof(Rasm_raw_mt_touch, major_axis) == 0x3CU);
static_assert(offsetof(Rasm_raw_mt_touch, minor_axis) == 0x40U);

static_assert(sizeof(rasm_mt_contact) == 36U);
static_assert(alignof(rasm_mt_contact) == 4U);
static_assert(sizeof(rasm_mt_stream) == 8U);
static_assert(alignof(rasm_mt_stream) == 8U);

struct Mt_stream_impl {
    rasm::private_spi::Cf_ptr<CFTypeRef> device;
    std::uint64_t device_id{};
    rasm_mt_frame_callback _Nullable callback{nullptr};
    void* _Nullable context{nullptr};
    std::mutex guard{};
    bool active{true};
};

static_assert(sizeof(std::uint64_t) == sizeof(Mt_stream_impl*));

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] CFArrayRef _Nullable rasm_raw_mt_device_create_list() CF_RETURNS_RETAINED __asm__("_MTDeviceCreateList") __attribute__((weak_import));
[[gnu::nothrow]] CFTypeRef _Nullable rasm_raw_mt_device_create_from_device_id(std::uint64_t device_id) CF_RETURNS_RETAINED __asm__("_MTDeviceCreateFromDeviceID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_device_get_device_id(CFTypeRef device, std::uint64_t* device_id) __asm__("_MTDeviceGetDeviceID") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_mt_device_is_built_in(CFTypeRef device) __asm__("_MTDeviceIsBuiltIn") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_device_start(CFTypeRef device, std::int32_t mode) __asm__("_MTDeviceStart") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_device_stop(CFTypeRef device) __asm__("_MTDeviceStop") __attribute__((weak_import));
[[gnu::nothrow]] io_service_t rasm_raw_mt_device_get_service(CFTypeRef device) __asm__("_MTDeviceGetService") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_mt_register_contact_frame_callback_with_refcon(CFTypeRef device,
                                                                              Rasm_raw_mt_contact_callback callback,
                                                                              void* _Nullable refcon) __asm__("_MTRegisterContactFrameCallbackWithRefcon") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_mt_unregister_contact_frame_callback(CFTypeRef device, Rasm_raw_mt_contact_callback callback) __asm__("_MTUnregisterContactFrameCallback") __attribute__((weak_import));
[[gnu::nothrow]] CFTypeRef _Nullable rasm_raw_mt_actuator_create_from_device_id(std::uint64_t device_id) CF_RETURNS_RETAINED __asm__("_MTActuatorCreateFromDeviceID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_actuator_open(CFTypeRef actuator) __asm__("_MTActuatorOpen") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_actuator_close(CFTypeRef actuator) __asm__("_MTActuatorClose") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_mt_actuator_actuate(CFTypeRef actuator, std::int32_t actuation_id, std::uint32_t flags, float intensity, float duration) __asm__("_MTActuatorActuate")
    __attribute__((weak_import));
}

namespace {

constexpr Rasm_raw_mt_contact_callback k_contact_trampoline =
    +[](const CFTypeRef device, const Rasm_raw_mt_touch* const _Nullable touches, const std::int32_t count, const double timestamp, const std::int32_t frame, void* const _Nullable refcon) noexcept {
        if (refcon == nullptr) {
            return;
        }
        rasm::private_spi::contain([&] {
            auto& stream = *static_cast<Mt_stream_impl*>(refcon);
            const std::scoped_lock lock{stream.guard};
            if (!stream.active || stream.callback == nullptr) {
                return;
            }
            std::uint64_t device_id = 0ULL;
            if (&rasm_raw_mt_device_get_device_id == nullptr || rasm_raw_mt_device_get_device_id(device, &device_id) != 0 || device_id == 0ULL) {
                device_id = stream.device_id;
            }
            std::array<rasm_mt_contact, 16U> converted{};
            const std::size_t clamped = touches == nullptr || count <= 0 ? 0U : std::min<std::size_t>(static_cast<std::size_t>(count), converted.size());
            std::ranges::transform(rasm::private_spi::span_of(touches, clamped), converted.begin(), [](const Rasm_raw_mt_touch& touch) noexcept {
                return rasm_mt_contact{
                    .path_id = touch.path_index,
                    .finger_id = touch.finger_id,
                    .state = static_cast<std::uint32_t>(std::max(0, touch.state)),
                    .x = touch.normalized.position.x,
                    .y = touch.normalized.position.y,
                    .major_axis = touch.major_axis,
                    .minor_axis = touch.minor_axis,
                    .angle = touch.angle,
                    .pressure = touch.z_total,
                };
            });
            stream.callback(device_id, clamped > 0U ? converted.data() : nullptr, clamped, timestamp, frame, stream.context);
        });
    };

auto copy_device_ids(const CFArrayRef list, const std::span<std::uint64_t> destination) noexcept -> std::size_t {
    const CFIndex total = CFArrayGetCount(list);
    const std::size_t available = total > 0 ? static_cast<std::size_t>(total) : 0U;
    const std::size_t written = std::min(destination.size(), available);
    std::ranges::transform(std::views::iota(std::size_t{0U}, written), destination.begin(), [list](const std::size_t index) noexcept {
        const CFTypeRef device = CFArrayGetValueAtIndex(list, static_cast<CFIndex>(index));
        std::uint64_t device_id = 0ULL;
        return (device != nullptr && rasm_raw_mt_device_get_device_id(device, &device_id) == 0) ? device_id : 0ULL;
    });
    return available;
}

auto entry_matches_source(const CFTypeRef item, const std::uint64_t source_usage) noexcept -> bool {
    if (CFGetTypeID(item) != CFDictionaryGetTypeID()) {
        return false;
    }
    const CFTypeRef _Nullable raw_source = CFDictionaryGetValue(static_cast<CFDictionaryRef>(item), CFSTR(kIOHIDKeyboardModifierMappingSrcKey));
    if (raw_source == nullptr || CFGetTypeID(raw_source) != CFNumberGetTypeID()) {
        return false;
    }
    std::int64_t value = 0;
    return CFNumberGetValue(static_cast<CFNumberRef>(raw_source), kCFNumberSInt64Type, &value) != 0 && std::cmp_equal(value, source_usage);
}

auto append_preserved_mappings(const CFArrayRef entries, CFMutableArrayRef destination, const std::uint64_t excluded_source) noexcept -> void {
    const CFIndex count = CFArrayGetCount(entries);
    std::ranges::for_each(std::views::iota(CFIndex{0}, std::max<CFIndex>(0, count)), [entries, destination, excluded_source](const CFIndex index) noexcept {
        const CFTypeRef _Nullable item = CFArrayGetValueAtIndex(entries, index);
        if (item != nullptr && !entry_matches_source(item, excluded_source)) {
            CFArrayAppendValue(destination, item);
        }
    });
}

auto make_key_mapping_entry(const std::uint64_t source_usage, const std::uint64_t destination_usage) noexcept -> rasm::private_spi::Cf_ptr<CFDictionaryRef> {
    const auto source_value = static_cast<std::int64_t>(source_usage);
    const auto destination_value = static_cast<std::int64_t>(destination_usage);
    const rasm::private_spi::Cf_ptr<CFNumberRef> src{CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &source_value)};
    const rasm::private_spi::Cf_ptr<CFNumberRef> dst{CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &destination_value)};
    if (src == nullptr || dst == nullptr) {
        return {};
    }
    std::array<const void*, 2U> keys{CFSTR(kIOHIDKeyboardModifierMappingSrcKey), CFSTR(kIOHIDKeyboardModifierMappingDstKey)};
    std::array<const void*, 2U> values{src.get(), dst.get()};
    return rasm::private_spi::Cf_ptr<CFDictionaryRef>{CFDictionaryCreate(kCFAllocatorDefault, keys.data(), values.data(), 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
}

auto update_user_key_mapping(const std::uint64_t source_usage, const std::optional<std::uint64_t> destination_usage) noexcept -> bool {
    const rasm::private_spi::Cf_ptr<IOHIDEventSystemClientRef> client{IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)};
    const rasm::private_spi::Cf_ptr<CFMutableArrayRef> updated{CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks)};
    if (client == nullptr || updated == nullptr) {
        return false;
    }
    const rasm::private_spi::Cf_ptr<CFTypeRef> existing{IOHIDEventSystemClientCopyProperty(client.get(), CFSTR(kIOHIDUserKeyUsageMapKey))};
    if (existing != nullptr && CFGetTypeID(existing.get()) == CFArrayGetTypeID()) {
        append_preserved_mappings(static_cast<CFArrayRef>(existing.get()), updated.get(), source_usage);
    }
    if (destination_usage) {
        const auto entry = make_key_mapping_entry(source_usage, *destination_usage);
        if (entry == nullptr) {
            return false;
        }
        CFArrayAppendValue(updated.get(), entry.get());
    }
    return IOHIDEventSystemClientSetProperty(client.get(), CFSTR(kIOHIDUserKeyUsageMapKey), updated.get()) != 0;
}

}

extern "C" bool rasm_mt_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        return &rasm_raw_mt_device_create_list != nullptr && &rasm_raw_mt_device_create_from_device_id != nullptr && &rasm_raw_mt_device_start != nullptr && &rasm_raw_mt_device_stop != nullptr
               && &rasm_raw_mt_register_contact_frame_callback_with_refcon != nullptr && &rasm_raw_mt_unregister_contact_frame_callback != nullptr;
    });
}

extern "C" std::size_t rasm_mt_device_ids_read(std::uint64_t* const _Nullable out_ids, const std::size_t capacity) noexcept {
    return rasm::private_spi::contain(static_cast<std::size_t>(0U), [&] -> std::size_t {
        if (&rasm_raw_mt_device_create_list == nullptr || &rasm_raw_mt_device_get_device_id == nullptr) {
            return 0U;
        }
        const rasm::private_spi::Cf_ptr<CFArrayRef> list{rasm_raw_mt_device_create_list()};
        return list != nullptr ? copy_device_ids(list.get(), rasm::private_spi::span_of(out_ids, capacity)) : 0U;
    });
}

extern "C" bool rasm_mt_device_is_built_in_check(const std::uint64_t device_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (&rasm_raw_mt_device_create_from_device_id == nullptr || &rasm_raw_mt_device_is_built_in == nullptr) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFTypeRef> device{rasm_raw_mt_device_create_from_device_id(device_id)};
        return device != nullptr && rasm_raw_mt_device_is_built_in(device.get());
    });
}

extern "C" bool rasm_mt_device_sender_id_get(const std::uint64_t device_id, std::uint64_t* const out_sender_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_sender_id = 0ULL;
        if (&rasm_raw_mt_device_create_from_device_id == nullptr || &rasm_raw_mt_device_get_service == nullptr) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFTypeRef> device{rasm_raw_mt_device_create_from_device_id(device_id)};
        if (device == nullptr) {
            return false;
        }
        const io_service_t service = rasm_raw_mt_device_get_service(device.get());
        if (service == IO_OBJECT_NULL || IOObjectRetain(service) != KERN_SUCCESS) {
            return false;
        }
        Io_object current{service};
        constexpr std::size_t k_max_hops{32U};
        for (std::size_t hop = 0U; hop < k_max_hops && current; ++hop) {
            if (IOObjectConformsTo(current.get(), "IOHIDEventService") != 0) {
                return IORegistryEntryGetRegistryEntryID(current.get(), out_sender_id) == KERN_SUCCESS;
            }
            io_registry_entry_t parent = IO_OBJECT_NULL;
            current.reset(IORegistryEntryGetParentEntry(current.get(), kIOServicePlane, &parent) == KERN_SUCCESS ? parent : IO_OBJECT_NULL);
        }
        return false;
    });
}

extern "C" bool rasm_mt_stream_create(const std::uint64_t device_id, const rasm_mt_frame_callback callback, void* const _Nullable context, rasm_mt_stream* const out_stream) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_stream = rasm_mt_stream{.handle = 0ULL};
        if (!rasm_mt_available_check()) {
            return false;
        }
        rasm::private_spi::Cf_ptr<CFTypeRef> device{rasm_raw_mt_device_create_from_device_id(device_id)};
        if (device == nullptr) {
            return false;
        }
        auto impl = std::make_unique<Mt_stream_impl>(std::move(device), device_id, callback, context);
        if (!rasm_raw_mt_register_contact_frame_callback_with_refcon(impl->device.get(), k_contact_trampoline, impl.get())) {
            return false;
        }
        if (rasm_raw_mt_device_start(impl->device.get(), 0) != 0) {
            const bool _ = rasm_raw_mt_unregister_contact_frame_callback(impl->device.get(), k_contact_trampoline);
            const std::scoped_lock lock{impl->guard};
            impl->active = false;
            return false;
        }
        *out_stream = rasm_mt_stream{.handle = std::bit_cast<std::uint64_t>(impl.release())};
        return true;
    });
}

extern "C" void rasm_mt_stream_destroy(const rasm_mt_stream stream) noexcept {
    if (stream.handle == 0ULL) {
        return;
    }
    rasm::private_spi::contain([&] {
        const std::unique_ptr<Mt_stream_impl> impl{std::bit_cast<Mt_stream_impl*>(stream.handle)};
        if (impl->device != nullptr) {
            if (&rasm_raw_mt_unregister_contact_frame_callback != nullptr) {
                const bool _ = rasm_raw_mt_unregister_contact_frame_callback(impl->device.get(), k_contact_trampoline);
            }
            if (&rasm_raw_mt_device_stop != nullptr) {
                const std::int32_t _ = rasm_raw_mt_device_stop(impl->device.get());
            }
        }
        {
            const std::scoped_lock lock{impl->guard};
            impl->active = false;
            impl->callback = nullptr;
            impl->context = nullptr;
        }
    });
}

extern "C" bool rasm_mt_actuator_actuate(const std::uint64_t device_id, const std::int32_t actuation_id, const std::uint32_t flags, const float intensity, const float duration) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (&rasm_raw_mt_actuator_create_from_device_id == nullptr || &rasm_raw_mt_actuator_open == nullptr || &rasm_raw_mt_actuator_actuate == nullptr || &rasm_raw_mt_actuator_close == nullptr) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFTypeRef> actuator{rasm_raw_mt_actuator_create_from_device_id(device_id)};
        if (actuator == nullptr || rasm_raw_mt_actuator_open(actuator.get()) != 0) {
            return false;
        }
        const bool actuated = rasm_raw_mt_actuator_actuate(actuator.get(), actuation_id, flags, intensity, duration) == 0;
        const bool closed = rasm_raw_mt_actuator_close(actuator.get()) == 0;
        return actuated && closed;
    });
}

extern "C" bool rasm_mt_user_key_mapping_set(const std::uint64_t source_usage, const std::uint64_t destination_usage) noexcept {
    return rasm::private_spi::contain(false, [&] { return update_user_key_mapping(source_usage, destination_usage); });
}

extern "C" bool rasm_mt_user_key_mapping_remove(const std::uint64_t source_usage) noexcept {
    return rasm::private_spi::contain(false, [&] { return update_user_key_mapping(source_usage, std::nullopt); });
}
