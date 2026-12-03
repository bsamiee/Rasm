#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint64_t shift_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskShift) | static_cast<std::uint64_t>(NX_DEVICELSHIFTKEYMASK);
constexpr std::uint64_t option_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskAlternate) | static_cast<std::uint64_t>(NX_DEVICELALTKEYMASK);
constexpr std::uint32_t command_carbon_state = static_cast<std::uint32_t>(cmdKey) >> 8U;
constexpr std::uint32_t shift_carbon_state = static_cast<std::uint32_t>(shiftKey) >> 8U;
constexpr std::uint32_t option_carbon_state = static_cast<std::uint32_t>(optionKey) >> 8U;
constexpr std::size_t max_unicode_output = 255U;
constexpr std::size_t max_cg_unicode_length = 20U;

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

struct TranslationOutput {
    std::u16string text;
    std::uint32_t dead_state;
};

struct DeadKeyLead {
    std::uint64_t event_flags;
    std::uint32_t dead_state;
    std::uint16_t key_code;
};

struct LayoutTables {
    std::string source_id;
    std::unordered_map<std::u16string, CAKeystroke> plain;
    std::unordered_map<std::u16string, CAKeystroke> command;
    std::uint32_t keyboard_type = 0U;
    bool loaded = false;
};

constexpr auto typing_combos = std::to_array<ModifierCombo>({
    ModifierCombo{.event_flags = 0U, .carbon_state = 0U},
    ModifierCombo{.event_flags = shift_event_flag, .carbon_state = shift_carbon_state},
    ModifierCombo{.event_flags = option_event_flag, .carbon_state = option_carbon_state},
    ModifierCombo{.event_flags = shift_event_flag | option_event_flag, .carbon_state = shift_carbon_state | option_carbon_state},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_table_size(std::span<const std::byte> bytes, std::uint32_t keyboard_type) noexcept -> std::uint16_t {
    const auto header_count = ca::read_pod<UInt32>(bytes, offsetof(UCKeyboardLayout, keyboardTypeCount));
    if (!header_count || *header_count == 0U) {
        return 0U;
    }
    constexpr std::size_t list_offset = offsetof(UCKeyboardLayout, keyboardTypeList);
    constexpr std::size_t entry_stride = sizeof(UCKeyboardTypeHeader);
    std::optional<UCKeyboardTypeHeader> selected;
    for (const UInt32 index : std::views::iota(UInt32{0U}, *header_count)) {
        const auto stride_index = static_cast<std::size_t>(index);
        if (stride_index > (std::numeric_limits<std::size_t>::max() - list_offset) / entry_stride) {
            break;
        }
        const auto entry = ca::read_pod<UCKeyboardTypeHeader>(bytes, list_offset + (stride_index * entry_stride));
        if (!entry) {
            break;
        }
        if (!selected) {
            selected = *entry;
        }
        if (entry->keyboardTypeFirst <= keyboard_type && keyboard_type <= entry->keyboardTypeLast) {
            selected = *entry;
            break;
        }
    }
    if (!selected) {
        return 0U;
    }
    const auto table_index = ca::read_pod<UCKeyToCharTableIndex>(bytes, static_cast<std::size_t>(selected->keyToCharTableIndexOffset));
    return table_index ? static_cast<std::uint16_t>(table_index->keyToCharTableSize) : std::uint16_t{0U};
}

auto translate_key(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t key_code, std::uint32_t modifier_state, std::uint32_t dead_key_state)
    -> std::optional<TranslationOutput> {
    std::array<UniChar, max_unicode_output> buffer{};
    UniCharCount length = 0U;
    UInt32 next_dead = dead_key_state;
    const OSStatus status = UCKeyTranslate(&layout, key_code, kUCKeyActionDown, modifier_state, keyboard_type, 0U, &next_dead, buffer.size(), &length, buffer.data());
    if (status != noErr) {
        return std::nullopt;
    }
    const auto count = std::min(static_cast<std::size_t>(length), buffer.size());
    std::u16string text;
    text.reserve(count);
    for (const std::size_t index : std::views::iota(std::size_t{0U}, count)) {
        text.push_back(static_cast<char16_t>(buffer[index]));
    }
    return TranslationOutput{.text = std::move(text), .dead_state = next_dead};
}

auto build_table(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t table_size, std::uint32_t held_carbon) -> std::unordered_map<std::u16string, CAKeystroke> {
    std::vector<KeyPress> presses;
    presses.reserve(typing_combos.size() * table_size);
    for (const ModifierCombo combo : typing_combos) {
        for (const std::uint16_t key_code : std::views::iota(std::uint16_t{0U}, table_size)) {
            presses.push_back(KeyPress{.event_flags = combo.event_flags, .carbon_state = held_carbon | combo.carbon_state, .key_code = key_code});
        }
    }
    std::unordered_map<std::u16string, CAKeystroke> table;
    std::vector<DeadKeyLead> dead_leads;
    for (const KeyPress press : presses) {
        const auto output = translate_key(layout, keyboard_type, press.key_code, press.carbon_state, 0U);
        if (!output) {
            continue;
        }
        if (output->text.empty()) {
            if (output->dead_state != 0U) {
                dead_leads.push_back(DeadKeyLead{.event_flags = press.event_flags, .dead_state = output->dead_state, .key_code = press.key_code});
            }
            continue;
        }
        table.try_emplace(output->text,
                          CAKeystroke{
                              .eventFlags = press.event_flags,
                              .leadEventFlags = 0U,
                              .keyCode = press.key_code,
                              .leadKeyCode = 0U,
                              .hasLead = 0U,
                              .found = 1U,
                          });
    }
    for (const DeadKeyLead lead : dead_leads) {
        for (const KeyPress press : presses) {
            const auto output = translate_key(layout, keyboard_type, press.key_code, press.carbon_state, lead.dead_state);
            if (!output || output->text.empty()) {
                continue;
            }
            table.try_emplace(output->text,
                              CAKeystroke{
                                  .eventFlags = press.event_flags,
                                  .leadEventFlags = lead.event_flags,
                                  .keyCode = press.key_code,
                                  .leadKeyCode = lead.key_code,
                                  .hasLead = 1U,
                                  .found = 1U,
                              });
        }
    }
    return table;
}

auto read_current_layout(std::uint32_t keyboard_type, LayoutTables& cache) -> void {
    const ca::CfRef<TISInputSourceRef> source{TISCopyCurrentKeyboardLayoutInputSource()};
    if (!source) {
        cache = LayoutTables{.source_id = {}, .plain = {}, .command = {}, .keyboard_type = keyboard_type, .loaded = true};
        return;
    }
    const auto raw_id = static_cast<CFStringRef>(TISGetInputSourceProperty(source.get(), kTISPropertyInputSourceID));
    const char* const _Nullable utf8_id = raw_id != nullptr ? ((__bridge NSString*)raw_id).UTF8String : nullptr;
    std::string source_id;
    if (utf8_id != nullptr) {
        const char* const nonnull_id = utf8_id;
        source_id = nonnull_id;
    }
    if (cache.loaded && cache.keyboard_type == keyboard_type && cache.source_id == source_id) {
        return;
    }
    cache = LayoutTables{.source_id = source_id, .plain = {}, .command = {}, .keyboard_type = keyboard_type, .loaded = true};
    const auto raw_data = static_cast<CFDataRef>(TISGetInputSourceProperty(source.get(), kTISPropertyUnicodeKeyLayoutData));
    if (raw_data == nullptr) {
        return;
    }
    const auto bytes = ca::bytes_of(CFDataGetBytePtr(raw_data), static_cast<std::size_t>(std::max<CFIndex>(CFDataGetLength(raw_data), 0)));
    if (bytes.size() < sizeof(UCKeyboardLayout)) {
        return;
    }
    const std::uint16_t table_size = key_table_size(bytes, keyboard_type);
    if (table_size == 0U) {
        return;
    }
    const auto& layout = *reinterpret_cast<const UCKeyboardLayout*>(bytes.data());
    cache.plain = build_table(layout, keyboard_type, table_size, 0U);
    cache.command = build_table(layout, keyboard_type, table_size, command_carbon_state);
}

auto to_u16string(NSString* text) -> std::u16string {
    const NSUInteger length = text.length;
    std::u16string result(length, u'\0');
    if (length > 0U) {
        [text getCharacters:reinterpret_cast<unichar*>(result.data()) range:NSMakeRange(0U, length)];
    }
    return result;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

namespace {

struct LayoutStore {
    std::mutex mutex;
    LayoutTables tables;
};

auto layout_store() noexcept -> LayoutStore& {
    static LayoutStore& store = *new LayoutStore();
    return store;
}

}

extern "C" void ca_keyboard_refresh(uint32_t keyboard_type) noexcept {
    try {
        auto& store = layout_store();
        const std::scoped_lock lock{store.mutex};
        read_current_layout(keyboard_type, store.tables);
    } catch (...) {
    }
}

extern "C" CAKeystroke ca_keyboard_lookup(uint32_t keyboard_type, NSString* text, bool command_held) noexcept {
    if (text.length == 0U) {
        return CAKeystroke{.eventFlags = 0U, .leadEventFlags = 0U, .keyCode = 0U, .leadKeyCode = 0U, .hasLead = 0U, .found = 0U};
    }
    try {
        const std::u16string query = to_u16string(text);
        auto& store = layout_store();
        const std::scoped_lock lock{store.mutex};
        if (!store.tables.loaded || store.tables.keyboard_type != keyboard_type) {
            if (NSThread.isMainThread) {
                read_current_layout(keyboard_type, store.tables);
            } else {
                dispatch_sync(dispatch_get_main_queue(), ^{
                    read_current_layout(keyboard_type, store.tables);
                });
            }
        }
        if (command_held) {
            if (const auto hit = store.tables.command.find(query); hit != store.tables.command.end()) {
                return hit->second;
            }
        }
        if (const auto hit = store.tables.plain.find(query); hit != store.tables.plain.end()) {
            return hit->second;
        }
        return CAKeystroke{.eventFlags = 0U, .leadEventFlags = 0U, .keyCode = 0U, .leadKeyCode = 0U, .hasLead = 0U, .found = 0U};
    } catch (...) {
        return CAKeystroke{.eventFlags = 0U, .leadEventFlags = 0U, .keyCode = 0U, .leadKeyCode = 0U, .hasLead = 0U, .found = 0U};
    }
}

extern "C" void ca_keyboard_set_unicode(CGEventRef event, NSString* text) noexcept {
    std::array<UniChar, max_cg_unicode_length> units{};
    const NSUInteger count = std::min<NSUInteger>(text.length, max_cg_unicode_length);
    if (count > 0U) {
        [text getCharacters:units.data() range:NSMakeRange(0U, count)];
    }
    CGEventKeyboardSetUnicodeString(event, static_cast<UniCharCount>(count), units.data());
}

extern "C" OSStatus ca_enumerate_symbolic_hot_keys(void (CF_NOESCAPE ^visitor)(int32_t key_code, uint32_t modifiers)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> listed;
        const OSStatus status = CopySymbolicHotKeys(std::out_ptr(listed));
        if (status != noErr || !listed) {
            return status;
        }
        const CFIndex count = CFArrayGetCount(listed.get());
        for (const CFIndex index : std::views::iota(CFIndex{0}, count)) {
            const CFTypeRef item = CFArrayGetValueAtIndex(listed.get(), index);
            if (item == nullptr || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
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
            if (raw_modifiers < 0 || !std::in_range<std::uint32_t>(raw_modifiers)) {
                continue;
            }
            visitor(key_code, static_cast<std::uint32_t>(raw_modifiers));
        }
        return status;
    }
}
