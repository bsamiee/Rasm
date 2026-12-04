#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using KeyTable = std::flat_map<std::u16string, CAKeystroke, std::less<>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint64_t shift_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskShift) | static_cast<std::uint64_t>(NX_DEVICELSHIFTKEYMASK);
constexpr std::uint64_t option_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskAlternate) | static_cast<std::uint64_t>(NX_DEVICELALTKEYMASK);
constexpr std::uint32_t command_carbon_state = static_cast<std::uint32_t>(cmdKey) >> 8U;
constexpr std::uint32_t shift_carbon_state = static_cast<std::uint32_t>(shiftKey) >> 8U;
constexpr std::uint32_t option_carbon_state = static_cast<std::uint32_t>(optionKey) >> 8U;
constexpr std::size_t max_unicode_output = 255U;
constexpr std::size_t max_cg_unicode_length = 20U;

constexpr CAKeystroke empty_keystroke{.event_flags = 0U, .lead_event_flags = 0U, .key_code = 0U, .lead_key_code = 0U, .has_lead = 0U, .found = 0U};

// --- [MODELS] --------------------------------------------------------------------------

struct ModifierCombo {
    std::uint64_t event_flags;
    std::uint32_t carbon_state;
};

struct KeyPress {
    std::uint64_t event_flags;
    std::uint32_t carbon_state;
    std::uint16_t key_code;
};

struct Translation {
    std::u16string text;
    KeyPress press;
    std::uint32_t dead_state;
};

struct KeyEntry {
    std::u16string text;
    CAKeystroke stroke;
};

struct LayoutTables {
    std::string source_id;
    KeyTable plain;
    KeyTable command;
    std::uint32_t keyboard_type = 0U;
};

struct LayoutSnapshot {
    std::shared_ptr<const LayoutTables> tables;
    std::uint64_t epoch;
    bool fresh;
};

struct RawLayout {
    std::string source_id;
    ca::CfRef<CFDataRef> data;
};

// --- [SERVICES] ------------------------------------------------------------------------

class LayoutStore {
public:
    LayoutStore() noexcept = default;
    LayoutStore(const LayoutStore&) = delete("layout store owns its mutex");
    LayoutStore(LayoutStore&&) = delete("layout store owns its mutex");
    auto operator=(const LayoutStore&) -> LayoutStore& = delete("layout store owns its mutex");
    auto operator=(LayoutStore&&) -> LayoutStore& = delete("layout store owns its mutex");
    ~LayoutStore() = default;

    static auto shared() noexcept -> LayoutStore& {
        dispatch_once(&once, ^{
            instance = std::make_unique<LayoutStore>().release();
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDistributedCenter(),
                instance,
                [](CFNotificationCenterRef, void* _Nullable observer, CFNotificationName, const void* _Nullable, CFDictionaryRef _Nullable) noexcept {
                    static_cast<LayoutStore*>(observer)->epoch_.fetch_add(1U, std::memory_order_release);
                },
                kTISNotifySelectedKeyboardInputSourceChanged,
                nullptr,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        });
        return *instance;
    }

    __attribute__((locks_excluded(mutex_))) auto snapshot(std::uint32_t keyboard_type) const noexcept -> LayoutSnapshot {
        const std::uint64_t current_epoch = epoch_.load(std::memory_order_acquire);
        const std::scoped_lock lock{mutex_};
        const bool fresh = loaded_epoch_ == current_epoch && tables_ != nullptr && tables_->keyboard_type == keyboard_type;
        return LayoutSnapshot{.tables = tables_, .epoch = current_epoch, .fresh = fresh};
    }

    __attribute__((locks_excluded(mutex_))) auto confirm_epoch(std::uint64_t seen_epoch) noexcept -> void {
        const std::scoped_lock lock{mutex_};
        loaded_epoch_ = std::max(loaded_epoch_, seen_epoch);
    }

    __attribute__((locks_excluded(mutex_))) auto publish(std::uint64_t seen_epoch, std::shared_ptr<const LayoutTables> next) noexcept -> void {
        const std::scoped_lock lock{mutex_};
        if (seen_epoch >= loaded_epoch_) {
            tables_ = std::move(next);
            loaded_epoch_ = seen_epoch;
        }
    }

private:
    mutable std::mutex mutex_;
    std::shared_ptr<const LayoutTables> tables_ __attribute__((guarded_by(mutex_)));
    std::uint64_t loaded_epoch_ __attribute__((guarded_by(mutex_))) = 0U;
    std::atomic<std::uint64_t> epoch_{1U};
    static inline constinit dispatch_once_t once = 0;
    static inline constinit LayoutStore* _Nullable instance = nullptr;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto typing_combos = std::to_array<ModifierCombo>({
    ModifierCombo{.event_flags = 0U, .carbon_state = 0U},
    ModifierCombo{.event_flags = shift_event_flag, .carbon_state = shift_carbon_state},
    ModifierCombo{.event_flags = option_event_flag, .carbon_state = option_carbon_state},
    ModifierCombo{.event_flags = shift_event_flag | option_event_flag, .carbon_state = shift_carbon_state | option_carbon_state},
});

auto key_table_size(std::span<const std::byte> bytes, std::uint32_t keyboard_type) noexcept -> std::uint16_t {
    const auto headers = std::views::iota(UInt32{0U}, ca::read_pod<UInt32>(bytes, offsetof(UCKeyboardLayout, keyboardTypeCount)).value_or(0U))
                         | std::views::transform([bytes](UInt32 index) noexcept {
                               return ca::read_pod<UCKeyboardTypeHeader>(bytes, offsetof(UCKeyboardLayout, keyboardTypeList) + (std::size_t{index} * sizeof(UCKeyboardTypeHeader)));
                           })
                         | std::views::take_while([](const std::optional<UCKeyboardTypeHeader>& header) noexcept { return header.has_value(); });
    const auto matched = std::ranges::find_if(
        headers, [keyboard_type](const std::optional<UCKeyboardTypeHeader>& header) noexcept { return header->keyboardTypeFirst <= keyboard_type && keyboard_type <= header->keyboardTypeLast; });
    const std::optional<UCKeyboardTypeHeader> selected = matched != headers.end() ? *matched : headers.empty() ? std::nullopt : *headers.begin();
    return selected.and_then([bytes](const UCKeyboardTypeHeader& header) noexcept { return ca::read_pod<UCKeyToCharTableIndex>(bytes, header.keyToCharTableIndexOffset); })
        .transform([](const UCKeyToCharTableIndex& index) noexcept { return static_cast<std::uint16_t>(index.keyToCharTableSize); })
        .value_or(std::uint16_t{0U});
}

auto translate_key(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, KeyPress press, std::uint32_t dead_key_state) noexcept -> std::optional<Translation> {
    std::array<UniChar, max_unicode_output> buffer{};
    UniCharCount length = 0U;
    UInt32 next_dead = dead_key_state;
    const OSStatus status = UCKeyTranslate(&layout, press.key_code, kUCKeyActionDown, press.carbon_state, keyboard_type, 0U, &next_dead, buffer.size(), &length, buffer.data());
    if (status != noErr) {
        return std::nullopt;
    }
    return Translation{
        .text = buffer | std::views::take(length) | std::views::transform([](UniChar unit) noexcept { return static_cast<char16_t>(unit); }) | std::ranges::to<std::u16string>(),
        .press = press,
        .dead_state = next_dead,
    };
}

auto build_table(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t table_size, std::uint32_t held_carbon) noexcept -> KeyTable {
    const auto presses = typing_combos
                         | std::views::transform([table_size, held_carbon](ModifierCombo combo) noexcept {
                               return std::views::iota(std::uint16_t{0U}, table_size) | std::views::transform([combo, held_carbon](std::uint16_t key_code) noexcept {
                                          return KeyPress{.event_flags = combo.event_flags, .carbon_state = held_carbon | combo.carbon_state, .key_code = key_code};
                                      });
                           })
                         | std::views::join
                         | std::ranges::to<std::vector>();
    const auto translations = [&layout, keyboard_type](std::uint32_t dead_state) noexcept {
        return std::views::transform([&layout, keyboard_type, dead_state](KeyPress press) noexcept { return translate_key(layout, keyboard_type, press, dead_state); })
               | std::views::filter([](const std::optional<Translation>& typed) noexcept { return typed.has_value(); })
               | std::views::transform([](const std::optional<Translation>& typed) noexcept { return *typed; });
    };
    const auto entries_after = [](CAKeystroke lead) noexcept {
        return std::views::filter([](const Translation& typed) noexcept { return !typed.text.empty(); }) | std::views::transform([lead](const Translation& typed) noexcept {
                   return KeyEntry{
                       .text = typed.text,
                       .stroke =
                           CAKeystroke{
                               .event_flags = typed.press.event_flags,
                               .lead_event_flags = lead.event_flags,
                               .key_code = typed.press.key_code,
                               .lead_key_code = lead.key_code,
                               .has_lead = lead.found,
                               .found = 1U,
                           },
                   };
               });
    };
    const auto direct = presses | translations(0U) | std::ranges::to<std::vector>();
    auto entries = direct | entries_after(empty_keystroke) | std::ranges::to<std::vector>();
    entries.append_range(
        direct
        | std::views::filter([](const Translation& typed) noexcept { return typed.text.empty() && typed.dead_state != 0U; })
        | std::views::transform([&presses, &translations, &entries_after](const Translation& lead) noexcept {
              return presses
                     | translations(lead.dead_state)
                     | entries_after(CAKeystroke{.event_flags = lead.press.event_flags, .lead_event_flags = 0U, .key_code = lead.press.key_code, .lead_key_code = 0U, .has_lead = 0U, .found = 1U});
          })
        | std::views::join);
    std::ranges::stable_sort(entries, {}, &KeyEntry::text);
    const auto duplicate = std::ranges::unique(entries, {}, &KeyEntry::text);
    entries.erase(duplicate.begin(), duplicate.end());
    return KeyTable{std::sorted_unique,
                    entries | std::views::transform(&KeyEntry::text) | std::views::as_rvalue | std::ranges::to<std::vector>(),
                    entries | std::views::transform(&KeyEntry::stroke) | std::ranges::to<std::vector>()};
}

auto fetch_current_layout_on_main() noexcept -> RawLayout {
    RawLayout raw{.source_id = {}, .data = {}};
    RawLayout* const out = &raw;
    ca::run_on_main_sync(^{
        @autoreleasepool {
            const ca::CfRef<TISInputSourceRef> source{TISCopyCurrentKeyboardLayoutInputSource()};
            if (!source) {
                return;
            }
            const auto raw_id = static_cast<CFStringRef>(TISGetInputSourceProperty(source.get(), kTISPropertyInputSourceID));
            const char* const _Nullable utf8_id = raw_id != nullptr ? ((__bridge NSString*)raw_id).UTF8String : nullptr;
            if (utf8_id != nullptr) {
                const char* const nonnull_id = utf8_id;
                out->source_id = nonnull_id;
            }
            const auto raw_data = static_cast<CFDataRef>(TISGetInputSourceProperty(source.get(), kTISPropertyUnicodeKeyLayoutData));
            if (raw_data != nullptr) {
                out->data.reset(static_cast<CFDataRef>(CFRetain(raw_data)));
            }
        }
    });
    return raw;
}

auto build_layout_tables(std::uint32_t keyboard_type, const RawLayout& raw) noexcept -> std::shared_ptr<const LayoutTables> {
    const auto bytes = raw.data ? ca::bytes_of(raw.data.get()) : std::span<const std::byte>{};
    if (bytes.size() < sizeof(UCKeyboardLayout)) {
        return std::make_shared<const LayoutTables>(LayoutTables{.source_id = raw.source_id, .plain = {}, .command = {}, .keyboard_type = keyboard_type});
    }
    const auto& layout = *static_cast<const UCKeyboardLayout*>(((__bridge NSData*)raw.data.get()).bytes);
    const std::uint16_t table_size = key_table_size(bytes, keyboard_type);
    return std::make_shared<const LayoutTables>(LayoutTables{
        .source_id = raw.source_id,
        .plain = build_table(layout, keyboard_type, table_size, 0U),
        .command = build_table(layout, keyboard_type, table_size, command_carbon_state),
        .keyboard_type = keyboard_type,
    });
}

auto resolve_tables(LayoutStore& store, std::uint32_t keyboard_type) noexcept -> std::shared_ptr<const LayoutTables> {
    const LayoutSnapshot current = store.snapshot(keyboard_type);
    if (current.fresh) {
        return current.tables;
    }
    const RawLayout raw = fetch_current_layout_on_main();
    if (current.tables != nullptr && current.tables->keyboard_type == keyboard_type && current.tables->source_id == raw.source_id) {
        store.confirm_epoch(current.epoch);
        return current.tables;
    }
    auto next = build_layout_tables(keyboard_type, raw);
    store.publish(current.epoch, next);
    return next;
}

auto find_stroke(const LayoutTables& tables, std::u16string_view query, bool command_held) noexcept -> CAKeystroke {
    if (command_held) {
        if (const auto hit = tables.command.find(query); hit != tables.command.end()) {
            return hit->second;
        }
    }
    if (const auto hit = tables.plain.find(query); hit != tables.plain.end()) {
        return hit->second;
    }
    return empty_keystroke;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" CAKeystroke ca_keyboard_lookup(uint32_t keyboard_type, NSString* text, bool command_held) noexcept {
    if (text.length == 0U) {
        return empty_keystroke;
    }
    const auto query = std::views::iota(NSUInteger{0U}, text.length)
                       | std::views::transform([text](NSUInteger index) noexcept { return static_cast<char16_t>([text characterAtIndex:index]); })
                       | std::ranges::to<std::u16string>();
    const std::shared_ptr<const LayoutTables> tables = resolve_tables(LayoutStore::shared(), keyboard_type);
    return tables != nullptr ? find_stroke(*tables, query, command_held) : empty_keystroke;
}

extern "C" void ca_keyboard_set_unicode(CGEventRef event, NSString* text) noexcept {
    std::array<UniChar, max_cg_unicode_length> units{};
    const NSUInteger count = std::min<NSUInteger>(text.length, max_cg_unicode_length);
    if (count > 0U) {
        [text getCharacters:units.data() range:NSMakeRange(0U, count)];
    }
    CGEventKeyboardSetUnicodeString(event, static_cast<UniCharCount>(count), units.data());
}

extern "C" OSStatus ca_enumerate_symbolic_hot_keys(void(CF_NOESCAPE ^ visitor)(int32_t key_code, uint32_t modifiers)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> listed;
        const OSStatus status = CopySymbolicHotKeys(std::out_ptr(listed));
        if (status != noErr || !listed) {
            return status;
        }
        for (const CFTypeRef item : ca::elements(listed.get())) {
            if (CFGetTypeID(item) != CFDictionaryGetTypeID()) {
                continue;
            }
            const auto entry = static_cast<CFDictionaryRef>(item);
            const CFTypeRef enabled_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyEnabled);
            const CFTypeRef code_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyCode);
            const CFTypeRef modifiers_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyModifiers);
            if (enabled_ref == nullptr || code_ref == nullptr || modifiers_ref == nullptr) {
                continue;
            }
            if (CFGetTypeID(enabled_ref) != CFBooleanGetTypeID() || CFGetTypeID(code_ref) != CFNumberGetTypeID() || CFGetTypeID(modifiers_ref) != CFNumberGetTypeID()) {
                continue;
            }
            if (CFBooleanGetValue(static_cast<CFBooleanRef>(enabled_ref)) == 0U) {
                continue;
            }
            std::int32_t key_code = 0;
            std::int64_t raw_modifiers = 0;
            if (CFNumberGetValue(static_cast<CFNumberRef>(code_ref), kCFNumberSInt32Type, &key_code) == 0U
                || CFNumberGetValue(static_cast<CFNumberRef>(modifiers_ref), kCFNumberSInt64Type, &raw_modifiers) == 0U) {
                continue;
            }
            if (!std::in_range<std::uint32_t>(raw_modifiers)) {
                continue;
            }
            visitor(key_code, static_cast<std::uint32_t>(raw_modifiers));
        }
        return status;
    }
}
