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
constexpr std::size_t stack_lookup_units = 32U;

constexpr CAKeystroke empty_keystroke{.eventFlags = 0U, .leadEventFlags = 0U, .keyCode = 0U, .leadKeyCode = 0U, .hasLead = 0U, .found = 0U};

// --- [MODELS] --------------------------------------------------------------------------

struct ModifierCombo {
    std::uint64_t event_flags;
    std::uint32_t carbon_state;
    std::uint32_t reserved;
};

struct KeyPress {
    std::uint64_t event_flags;
    std::uint32_t carbon_state;
    std::uint16_t key_code;
    std::uint16_t reserved;
};

struct TranslationOutput {
    std::u16string text;
    std::uint32_t dead_state;
    std::uint32_t reserved;
};

struct DeadKeyLead {
    std::uint64_t event_flags;
    std::uint32_t dead_state;
    std::uint16_t key_code;
    std::uint16_t reserved;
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

    auto mark_dirty() noexcept -> void { epoch_.fetch_add(1U, std::memory_order_release); }

    __attribute__((locks_excluded(mutex_))) auto snapshot(std::uint32_t keyboard_type) const noexcept -> LayoutSnapshot {
        const std::uint64_t current_epoch = epoch_.load(std::memory_order_acquire);
        const std::scoped_lock lock{mutex_};
        const bool fresh = loaded_epoch_ == current_epoch && tables_ != nullptr && tables_->keyboard_type == keyboard_type;
        return LayoutSnapshot{.tables = tables_, .epoch = current_epoch, .fresh = fresh};
    }

    __attribute__((locks_excluded(mutex_))) auto confirm_epoch(std::uint64_t seen_epoch) noexcept -> void {
        const std::scoped_lock lock{mutex_};
        if (seen_epoch > loaded_epoch_) {
            loaded_epoch_ = seen_epoch;
        }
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
};

constinit dispatch_once_t store_once = 0;
constinit LayoutStore* _Nullable shared_store = nullptr;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto typing_combos = std::to_array<ModifierCombo>({
    ModifierCombo{.event_flags = 0U, .carbon_state = 0U, .reserved = 0U},
    ModifierCombo{.event_flags = shift_event_flag, .carbon_state = shift_carbon_state, .reserved = 0U},
    ModifierCombo{.event_flags = option_event_flag, .carbon_state = option_carbon_state, .reserved = 0U},
    ModifierCombo{.event_flags = shift_event_flag | option_event_flag, .carbon_state = shift_carbon_state | option_carbon_state, .reserved = 0U},
});

auto on_input_source_changed(CFNotificationCenterRef, void* _Nullable observer, CFNotificationName, const void* _Nullable, CFDictionaryRef _Nullable) noexcept -> void {
    if (observer != nullptr) {
        static_cast<LayoutStore*>(observer)->mark_dirty();
    }
}

auto layout_store() noexcept -> LayoutStore& {
    dispatch_once(&store_once, ^{
        auto created = std::make_unique<LayoutStore>();
        LayoutStore* const raw = created.release();
        shared_store = raw;
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDistributedCenter(), raw, on_input_source_changed, kTISNotifySelectedKeyboardInputSourceChanged, nullptr, CFNotificationSuspensionBehaviorDeliverImmediately);
    });
    return *shared_store;
}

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

auto translate_key(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t key_code, std::uint32_t modifier_state, std::uint32_t dead_key_state) noexcept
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
    return TranslationOutput{.text = std::move(text), .dead_state = next_dead, .reserved = 0U};
}

auto build_table(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t table_size, std::uint32_t held_carbon) noexcept -> KeyTable {
    std::vector<KeyPress> presses;
    presses.reserve(typing_combos.size() * table_size);
    for (const ModifierCombo combo : typing_combos) {
        for (const std::uint16_t key_code : std::views::iota(std::uint16_t{0U}, table_size)) {
            presses.push_back(KeyPress{.event_flags = combo.event_flags, .carbon_state = held_carbon | combo.carbon_state, .key_code = key_code, .reserved = 0U});
        }
    }
    std::vector<KeyEntry> entries;
    entries.reserve(presses.size());
    std::vector<DeadKeyLead> dead_leads;
    for (const KeyPress press : presses) {
        const auto output = translate_key(layout, keyboard_type, press.key_code, press.carbon_state, 0U);
        if (!output) {
            continue;
        }
        if (output->text.empty()) {
            if (output->dead_state != 0U) {
                dead_leads.push_back(DeadKeyLead{.event_flags = press.event_flags, .dead_state = output->dead_state, .key_code = press.key_code, .reserved = 0U});
            }
            continue;
        }
        entries.push_back(KeyEntry{
            .text = output->text,
            .stroke =
                CAKeystroke{
                    .eventFlags = press.event_flags,
                    .leadEventFlags = 0U,
                    .keyCode = press.key_code,
                    .leadKeyCode = 0U,
                    .hasLead = 0U,
                    .found = 1U,
                },
        });
    }
    for (const DeadKeyLead lead : dead_leads) {
        for (const KeyPress press : presses) {
            const auto output = translate_key(layout, keyboard_type, press.key_code, press.carbon_state, lead.dead_state);
            if (!output || output->text.empty()) {
                continue;
            }
            entries.push_back(KeyEntry{
                .text = output->text,
                .stroke =
                    CAKeystroke{
                        .eventFlags = press.event_flags,
                        .leadEventFlags = lead.event_flags,
                        .keyCode = press.key_code,
                        .leadKeyCode = lead.key_code,
                        .hasLead = 1U,
                        .found = 1U,
                    },
            });
        }
    }
    std::ranges::stable_sort(entries, {}, &KeyEntry::text);
    const auto duplicate = std::ranges::unique(entries, {}, &KeyEntry::text);
    entries.erase(duplicate.begin(), duplicate.end());
    std::vector<std::u16string> keys;
    std::vector<CAKeystroke> values;
    keys.reserve(entries.size());
    values.reserve(entries.size());
    for (KeyEntry& entry : entries) {
        keys.push_back(std::move(entry.text));
        values.push_back(entry.stroke);
    }
    return KeyTable{std::sorted_unique, std::move(keys), std::move(values)};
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

auto build_layout_tables(std::uint32_t keyboard_type, std::string source_id, CFDataRef _Nullable raw_data) noexcept -> std::shared_ptr<const LayoutTables> {
    auto built = std::make_shared<LayoutTables>(LayoutTables{.source_id = std::move(source_id), .plain = {}, .command = {}, .keyboard_type = keyboard_type});
    if (raw_data == nullptr) {
        return built;
    }
    const auto bytes = ca::bytes_of(CFDataGetBytePtr(raw_data), static_cast<std::size_t>(std::max<CFIndex>(CFDataGetLength(raw_data), 0)));
    if (bytes.size() < sizeof(UCKeyboardLayout)) {
        return built;
    }
    const std::uint16_t table_size = key_table_size(bytes, keyboard_type);
    if (table_size == 0U) {
        return built;
    }
    const auto& layout = *reinterpret_cast<const UCKeyboardLayout*>(bytes.data());
    built->plain = build_table(layout, keyboard_type, table_size, 0U);
    built->command = build_table(layout, keyboard_type, table_size, command_carbon_state);
    return built;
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
    auto next = build_layout_tables(keyboard_type, raw.source_id, raw.data.get());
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
    const NSUInteger length = text.length;
    if (length == 0U) {
        return empty_keystroke;
    }
    std::array<char16_t, stack_lookup_units> stack_units{};
    std::u16string heap_units;
    std::u16string_view query;
    if (length <= stack_lookup_units) {
        [text getCharacters:reinterpret_cast<unichar*>(stack_units.data()) range:NSMakeRange(0U, length)];
        query = std::u16string_view{stack_units.data(), length};
    } else {
        heap_units.resize(length);
        [text getCharacters:reinterpret_cast<unichar*>(heap_units.data()) range:NSMakeRange(0U, length)];
        query = heap_units;
    }
    const std::shared_ptr<const LayoutTables> tables = resolve_tables(layout_store(), keyboard_type);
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
