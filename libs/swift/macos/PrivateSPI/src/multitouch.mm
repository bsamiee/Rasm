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
#include <IOKit/IOReturn.h>
#include <IOKit/hid/IOHIDProperties.h>
#include <IOKit/hidsystem/IOHIDEventSystemClient.h>
#include <IOKit/hidsystem/IOHIDParameter.h>
#include <mach/kern_return.h>
#include <os/lock.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_raw_mt_touch;
using Rasm_raw_mt_contact_callback = void (*)(CFTypeRef device, const Rasm_raw_mt_touch* _Nullable touches, std::int32_t count, double timestamp, std::int32_t frame, void* _Nullable refcon);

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

struct Client_context {
    void* _Nullable value{nullptr};
};

struct Rasm_mt_registration {
    std::uint64_t device_id{};
    rasm_mt_frame_callback _Nullable callback{nullptr};
    Client_context context{};
    bool active{false};
};

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

class Unfair_lock_guard {
public:
    explicit Unfair_lock_guard(os_unfair_lock& lock) noexcept
        : lock_(lock) {
        os_unfair_lock_lock(&lock_);
    }

    ~Unfair_lock_guard() noexcept { os_unfair_lock_unlock(&lock_); }

    Unfair_lock_guard(const Unfair_lock_guard&) = delete;
    auto operator=(const Unfair_lock_guard&) -> Unfair_lock_guard& = delete;
    Unfair_lock_guard(Unfair_lock_guard&&) = delete;
    auto operator=(Unfair_lock_guard&&) -> Unfair_lock_guard& = delete;

private:
    os_unfair_lock& lock_;
};

class Io_object {
public:
    explicit Io_object(const io_object_t handle = IO_OBJECT_NULL) noexcept
        : handle_(handle) {}

    ~Io_object() noexcept {
        if (handle_ != IO_OBJECT_NULL) {
            IOObjectRelease(handle_);
        }
    }

    Io_object(const Io_object&) = delete;
    auto operator=(const Io_object&) -> Io_object& = delete;

    Io_object(Io_object&&) = delete;

    auto operator=(Io_object&& other) noexcept -> Io_object& {
        if (this != &other) {
            if (handle_ != IO_OBJECT_NULL) {
                IOObjectRelease(handle_);
            }
            handle_ = std::exchange(other.handle_, IO_OBJECT_NULL);
        }
        return *this;
    }

    auto get() const noexcept -> io_object_t { return handle_; }

    auto valid() const noexcept -> bool { return handle_ != IO_OBJECT_NULL; }

private:
    io_object_t handle_;
};

class Mt_registry {
public:
    static auto claim(const Rasm_mt_registration request) noexcept -> std::optional<std::reference_wrapper<Rasm_mt_registration>> {
        const Unfair_lock_guard lock{guard};
        const auto existing = std::ranges::find_if(slots, [device_id = request.device_id](const Rasm_mt_registration& slot) noexcept { return !slot.active || slot.device_id == device_id; });
        if (existing == slots.end()) {
            return std::nullopt;
        }
        *existing = request;
        existing->active = true;
        return std::ref(*existing);
    }

    static auto release(const Rasm_mt_registration request) noexcept -> void {
        const Unfair_lock_guard lock{guard};
        std::ranges::replace_if(
            slots,
            [&](const Rasm_mt_registration& slot) noexcept {
                return slot.active && slot.device_id == request.device_id && slot.callback == request.callback && slot.context.value == request.context.value;
            },
            Rasm_mt_registration{});
    }

    static auto snapshot(const Rasm_mt_registration& slot) noexcept -> std::optional<Rasm_mt_registration> {
        const Unfair_lock_guard lock{guard};
        if (!slot.active || slot.callback == nullptr) {
            return std::nullopt;
        }
        return slot;
    }

private:
    static inline constinit os_unfair_lock guard = OS_UNFAIR_LOCK_INIT;
    static inline constinit std::array<Rasm_mt_registration, 16U> slots{};
};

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
        const auto held = Mt_registry::snapshot(*static_cast<const Rasm_mt_registration*>(refcon));
        if (!held || held->callback == nullptr) {
            return;
        }
        std::uint64_t device_id = 0ULL;
        if (&rasm_raw_mt_device_get_device_id == nullptr || rasm_raw_mt_device_get_device_id(device, &device_id) != 0 || device_id == 0ULL) {
            device_id = held->device_id;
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
        held->callback(device_id, clamped > 0U ? converted.data() : nullptr, clamped, timestamp, frame, held->context.value);
    };

auto set_user_key_mapping(const CFArrayRef mappings) noexcept -> bool {
    const rasm::private_spi::Cf_ptr<IOHIDEventSystemClientRef> client{IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)};
    return client != nullptr && IOHIDEventSystemClientSetProperty(client.get(), CFSTR(kIOHIDUserKeyUsageMapKey), mappings) != 0;
}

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

extern "C" bool rasm_mt_device_start(const std::uint64_t device_id, const rasm_mt_frame_callback callback, void* const _Nullable context) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (!rasm_mt_available_check()) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFTypeRef> device{rasm_raw_mt_device_create_from_device_id(device_id)};
        if (device == nullptr) {
            return false;
        }
        const Rasm_mt_registration request{.device_id = device_id, .callback = callback, .context = {.value = context}, .active = true};
        const auto chosen = Mt_registry::claim(request);
        if (!chosen) {
            return false;
        }
        const bool registered = rasm_raw_mt_register_contact_frame_callback_with_refcon(device.get(), k_contact_trampoline, &chosen->get());
        if (registered && rasm_raw_mt_device_start(device.get(), 0) == 0) {
            return true;
        }
        Mt_registry::release(request);
        if (registered) {
            const bool _ = rasm_raw_mt_unregister_contact_frame_callback(device.get(), k_contact_trampoline);
        }
        return false;
    });
}

extern "C" bool rasm_mt_device_stop(const std::uint64_t device_id, const rasm_mt_frame_callback callback, void* const _Nullable context) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (&rasm_raw_mt_device_create_from_device_id == nullptr || &rasm_raw_mt_unregister_contact_frame_callback == nullptr || &rasm_raw_mt_device_stop == nullptr) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFTypeRef> device{rasm_raw_mt_device_create_from_device_id(device_id)};
        if (device == nullptr) {
            return false;
        }
        Mt_registry::release({.device_id = device_id, .callback = callback, .context = {.value = context}, .active = true});
        const bool unregistered = rasm_raw_mt_unregister_contact_frame_callback(device.get(), k_contact_trampoline);
        const bool stopped = rasm_raw_mt_device_stop(device.get()) == 0;
        return unregistered && stopped;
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
        if (service == IO_OBJECT_NULL) {
            return false;
        }
        IOObjectRetain(service);
        Io_object current{service};
        constexpr std::size_t k_max_hops{32U};
        for (std::size_t hop = 0U; hop < k_max_hops && current.valid(); ++hop) {
            if (IOObjectConformsTo(current.get(), "IOHIDEventService") != 0) {
                return IORegistryEntryGetRegistryEntryID(current.get(), out_sender_id) == KERN_SUCCESS;
            }
            io_registry_entry_t parent = IO_OBJECT_NULL;
            current = Io_object{IORegistryEntryGetParentEntry(current.get(), kIOServicePlane, &parent) == KERN_SUCCESS ? parent : IO_OBJECT_NULL};
        }
        return false;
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
    return rasm::private_spi::contain(false, [&] {
        const rasm::private_spi::Cf_ptr<CFNumberRef> src{CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &source_usage)};
        const rasm::private_spi::Cf_ptr<CFNumberRef> dst{CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &destination_usage)};
        if (src == nullptr || dst == nullptr) {
            return false;
        }
        std::array<const void*, 2U> keys{CFSTR(kIOHIDKeyboardModifierMappingSrcKey), CFSTR(kIOHIDKeyboardModifierMappingDstKey)};
        std::array<const void*, 2U> values{src.get(), dst.get()};
        const rasm::private_spi::Cf_ptr<CFDictionaryRef> entry{
            CFDictionaryCreate(kCFAllocatorDefault, keys.data(), values.data(), 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
        if (entry == nullptr) {
            return false;
        }
        const void* raw_entry = entry.get();
        const rasm::private_spi::Cf_ptr<CFArrayRef> array{CFArrayCreate(kCFAllocatorDefault, &raw_entry, 1, &kCFTypeArrayCallBacks)};
        return array != nullptr && set_user_key_mapping(array.get());
    });
}

extern "C" bool rasm_mt_user_key_mapping_clear() noexcept {
    return rasm::private_spi::contain(false, [] {
        const rasm::private_spi::Cf_ptr<CFArrayRef> empty{CFArrayCreate(kCFAllocatorDefault, nullptr, 0, &kCFTypeArrayCallBacks)};
        return empty != nullptr && set_user_key_mapping(empty.get());
    });
}
