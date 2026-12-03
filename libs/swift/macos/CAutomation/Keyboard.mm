#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

// --- [MODELS] --------------------------------------------------------------------------

@interface CAKeystrokeMapping ()
- (instancetype)initWithText:(NSString*)text
                  eventFlags:(uint64_t)event_flags
              leadEventFlags:(uint64_t)lead_event_flags
                     keyCode:(uint16_t)key_code
                 leadKeyCode:(uint16_t)lead_key_code
               hasLeadStroke:(BOOL)has_lead_stroke
             requiresCommand:(BOOL)requires_command NS_DESIGNATED_INITIALIZER;
@end

@implementation CAKeystrokeMapping

- (instancetype)initWithText:(NSString*)text
                  eventFlags:(uint64_t)event_flags
              leadEventFlags:(uint64_t)lead_event_flags
                     keyCode:(uint16_t)key_code
                 leadKeyCode:(uint16_t)lead_key_code
               hasLeadStroke:(BOOL)has_lead_stroke
             requiresCommand:(BOOL)requires_command {
    self = [super init];
    if (self != nil) {
        _text = [text copy];
        _eventFlags = event_flags;
        _leadEventFlags = lead_event_flags;
        _keyCode = key_code;
        _leadKeyCode = lead_key_code;
        _hasLeadStroke = has_lead_stroke;
        _requiresCommand = requires_command;
    }
    return self;
}

@end

@interface CASymbolicHotKey ()
- (instancetype)initWithKeyCode:(int32_t)key_code modifiers:(uint32_t)modifiers enabled:(BOOL)enabled NS_DESIGNATED_INITIALIZER;
@end

@implementation CASymbolicHotKey

- (instancetype)initWithKeyCode:(int32_t)key_code modifiers:(uint32_t)modifiers enabled:(BOOL)enabled {
    self = [super init];
    if (self != nil) {
        _keyCode = key_code;
        _modifiers = modifiers;
        _enabled = enabled;
    }
    return self;
}

@end

@interface CASymbolicHotKeysResult ()
- (instancetype)initWithStatus:(OSStatus)status hotKeys:(NSArray<CASymbolicHotKey*>*)hot_keys NS_DESIGNATED_INITIALIZER;
@end

@implementation CASymbolicHotKeysResult

- (instancetype)initWithStatus:(OSStatus)status hotKeys:(NSArray<CASymbolicHotKey*>*)hot_keys {
    self = [super init];
    if (self != nil) {
        _status = status;
        _hotKeys = [hot_keys copy];
    }
    return self;
}

@end

@interface CAKeyboardLayout ()
- (instancetype)initWithSourceID:(nullable NSString*)source_id mappings:(NSArray<CAKeystrokeMapping*>*)mappings NS_DESIGNATED_INITIALIZER;
@end

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint64_t shift_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskShift) | static_cast<std::uint64_t>(NX_DEVICELSHIFTKEYMASK);
constexpr std::uint64_t option_event_flag = static_cast<std::uint64_t>(kCGEventFlagMaskAlternate) | static_cast<std::uint64_t>(NX_DEVICELALTKEYMASK);
constexpr std::uint32_t command_carbon_state = static_cast<std::uint32_t>(cmdKey) >> 8U;
constexpr std::uint32_t shift_carbon_state = static_cast<std::uint32_t>(shiftKey) >> 8U;
constexpr std::uint32_t option_carbon_state = static_cast<std::uint32_t>(optionKey) >> 8U;
constexpr std::size_t max_unicode_output = 255U;

// --- [MODELS] --------------------------------------------------------------------------

struct ModifierCombo {
    std::uint64_t event_flags;
    std::uint32_t carbon_state;
};

struct HeldGroup {
    std::uint32_t carbon_state;
    bool requires_command;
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

struct TranslatedPress {
    KeyPress press;
    TranslationOutput output;
};

struct DeadKeyLead {
    std::uint64_t event_flags;
    std::uint32_t dead_state;
    std::uint16_t key_code;
};

struct StrokeEntry {
    std::u16string text;
    std::uint64_t event_flags;
    std::uint64_t lead_event_flags;
    std::uint16_t key_code;
    std::uint16_t lead_key_code;
    bool has_lead_stroke;
    bool requires_command;
};

struct ParsedHotKey {
    std::int32_t key_code;
    std::uint32_t modifiers;
    bool enabled;
};

class StrokeTable {
public:
    auto record(StrokeEntry entry) -> void {
        if (seen_.try_emplace(entry.text, entries_.size()).second) {
            entries_.push_back(std::move(entry));
        }
    }

    auto take() && noexcept -> std::vector<StrokeEntry> { return std::move(entries_); }

private:
    std::vector<StrokeEntry> entries_;
    std::unordered_map<std::u16string, std::size_t> seen_;
};

constexpr auto typing_combos = std::to_array<ModifierCombo>({
    ModifierCombo{.event_flags = 0U, .carbon_state = 0U},
    ModifierCombo{.event_flags = shift_event_flag, .carbon_state = shift_carbon_state},
    ModifierCombo{.event_flags = option_event_flag, .carbon_state = option_carbon_state},
    ModifierCombo{.event_flags = shift_event_flag | option_event_flag, .carbon_state = shift_carbon_state | option_carbon_state},
});

constexpr auto held_groups = std::to_array<HeldGroup>({
    HeldGroup{.carbon_state = 0U, .requires_command = false},
    HeldGroup{.carbon_state = command_carbon_state, .requires_command = true},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_table_size(std::span<const std::byte> bytes, std::uint32_t keyboard_type) noexcept -> std::uint16_t {
    const auto header_count = ca::read_pod<UInt32>(bytes, offsetof(UCKeyboardLayout, keyboardTypeCount));
    if (!header_count || *header_count == 0U) {
        return 0U;
    }
    constexpr std::size_t list_offset = offsetof(UCKeyboardLayout, keyboardTypeList);
    constexpr std::size_t entry_stride = sizeof(UCKeyboardTypeHeader);
    std::optional<UCKeyboardTypeHeader> matched;
    std::optional<UCKeyboardTypeHeader> fallback;
    for (const UInt32 index : std::views::iota(UInt32{0U}, *header_count)) {
        const auto stride_index = static_cast<std::size_t>(index);
        if (stride_index > (std::numeric_limits<std::size_t>::max() - list_offset) / entry_stride) {
            break;
        }
        const auto entry = ca::read_pod<UCKeyboardTypeHeader>(bytes, list_offset + (stride_index * entry_stride));
        if (!entry) {
            break;
        }
        if (!fallback) {
            fallback = *entry;
        }
        if (entry->keyboardTypeFirst <= keyboard_type && keyboard_type <= entry->keyboardTypeLast) {
            matched = *entry;
            break;
        }
    }
    const auto selected = matched ? matched : fallback;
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
    return TranslationOutput{
        .text = std::span{buffer}.first(count) | std::views::transform([](UniChar unit) noexcept { return static_cast<char16_t>(unit); }) | std::ranges::to<std::u16string>(),
        .dead_state = next_dead,
    };
}

auto presses_for_group(std::uint16_t table_size, HeldGroup group) -> std::vector<KeyPress> {
    return typing_combos | std::views::transform([group, table_size](ModifierCombo combo) {
               return std::views::iota(std::uint16_t{0U}, table_size) | std::views::transform([group, combo](std::uint16_t key_code) noexcept {
                          return KeyPress{.event_flags = combo.event_flags, .carbon_state = group.carbon_state | combo.carbon_state, .key_code = key_code};
                      });
           })
           | std::views::join | std::ranges::to<std::vector>();
}

auto build_group_entries(const UCKeyboardLayout& layout, std::uint32_t keyboard_type, std::uint16_t table_size, HeldGroup group) -> std::vector<StrokeEntry> {
    const auto presses = presses_for_group(table_size, group);
    const auto translated = presses | std::views::transform([&layout, keyboard_type](KeyPress press) {
                                return translate_key(layout, keyboard_type, press.key_code, press.carbon_state, 0U).transform([press](TranslationOutput output) {
                                    return TranslatedPress{.press = press, .output = std::move(output)};
                                });
                            })
                            | std::views::filter([](const auto& item) noexcept { return item.has_value(); }) | std::views::transform([](auto&& item) { return std::move(*item); })
                            | std::ranges::to<std::vector>();
    const auto dead_leads = translated | std::views::filter([](const TranslatedPress& row) noexcept { return row.output.text.empty() && row.output.dead_state != 0U; })
                            | std::views::transform([](const TranslatedPress& row) noexcept {
                                  return DeadKeyLead{.event_flags = row.press.event_flags, .dead_state = row.output.dead_state, .key_code = row.press.key_code};
                              })
                            | std::ranges::to<std::vector>();
    StrokeTable table;
    for (const TranslatedPress& row : translated) {
        if (row.output.text.empty()) {
            continue;
        }
        table.record(StrokeEntry{
            .text = row.output.text,
            .event_flags = row.press.event_flags,
            .lead_event_flags = 0U,
            .key_code = row.press.key_code,
            .lead_key_code = 0U,
            .has_lead_stroke = false,
            .requires_command = group.requires_command,
        });
    }
    for (const DeadKeyLead lead : dead_leads) {
        for (const KeyPress press : presses) {
            const auto output = translate_key(layout, keyboard_type, press.key_code, press.carbon_state, lead.dead_state);
            if (!output || output->text.empty()) {
                continue;
            }
            table.record(StrokeEntry{
                .text = output->text,
                .event_flags = press.event_flags,
                .lead_event_flags = lead.event_flags,
                .key_code = press.key_code,
                .lead_key_code = lead.key_code,
                .has_lead_stroke = true,
                .requires_command = group.requires_command,
            });
        }
    }
    return std::move(table).take();
}

auto build_mappings(NSData* layout_data, std::uint32_t keyboard_type) -> NSArray<CAKeystrokeMapping*>* {
    const auto bytes = ca::bytes_of(layout_data.bytes, layout_data.length);
    if (bytes.size() < sizeof(UCKeyboardLayout)) {
        return @[];
    }
    const std::uint16_t table_size = key_table_size(bytes, keyboard_type);
    if (table_size == 0U) {
        return @[];
    }
    const auto& layout = *static_cast<const UCKeyboardLayout*>(layout_data.bytes);
    NSMutableArray<CAKeystrokeMapping*>* const mappings = [[NSMutableArray alloc] init];
    for (const HeldGroup group : held_groups) {
        const auto entries = build_group_entries(layout, keyboard_type, table_size, group);
        for (const StrokeEntry& entry : entries) {
            NSString* const text = [[NSString alloc] initWithBytes:entry.text.data() length:entry.text.size() * sizeof(char16_t) encoding:NSUTF16LittleEndianStringEncoding];
            if (text == nil || text.length == 0U) {
                continue;
            }
            CAKeystrokeMapping* const mapping = [[CAKeystrokeMapping alloc] initWithText:text
                                                                              eventFlags:entry.event_flags
                                                                          leadEventFlags:entry.lead_event_flags
                                                                                 keyCode:entry.key_code
                                                                             leadKeyCode:entry.lead_key_code
                                                                           hasLeadStroke:entry.has_lead_stroke ? YES : NO
                                                                         requiresCommand:entry.requires_command ? YES : NO];
            [mappings addObject:mapping];
        }
    }
    return [mappings copy];
}

auto parse_symbolic_hot_key(CFDictionaryRef entry) noexcept -> std::optional<ParsedHotKey> {
    const CFTypeRef enabled_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyEnabled);
    const CFTypeRef code_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyCode);
    const CFTypeRef modifiers_ref = CFDictionaryGetValue(entry, kHISymbolicHotKeyModifiers);
    if (enabled_ref == nullptr || code_ref == nullptr || modifiers_ref == nullptr) {
        return std::nullopt;
    }
    if (CFGetTypeID(enabled_ref) != CFBooleanGetTypeID() || CFGetTypeID(code_ref) != CFNumberGetTypeID() || CFGetTypeID(modifiers_ref) != CFNumberGetTypeID()) {
        return std::nullopt;
    }
    std::int32_t key_code = 0;
    std::int64_t raw_modifiers = 0;
    if (CFNumberGetValue(static_cast<CFNumberRef>(code_ref), kCFNumberSInt32Type, &key_code) == 0U
        || CFNumberGetValue(static_cast<CFNumberRef>(modifiers_ref), kCFNumberSInt64Type, &raw_modifiers) == 0U) {
        return std::nullopt;
    }
    if (raw_modifiers < 0 || !std::in_range<std::uint32_t>(raw_modifiers)) {
        return std::nullopt;
    }
    return ParsedHotKey{
        .key_code = key_code,
        .modifiers = static_cast<std::uint32_t>(raw_modifiers),
        .enabled = CFBooleanGetValue(static_cast<CFBooleanRef>(enabled_ref)) != 0U,
    };
}

}

// --- [SERVICES] ------------------------------------------------------------------------

@implementation CAKeyboardLayout

+ (nullable NSString*)currentSourceID {
    @autoreleasepool {
        const ca::CfRef<TISInputSourceRef> source{TISCopyCurrentKeyboardLayoutInputSource()};
        if (!source) {
            return nil;
        }
        const auto raw_id = static_cast<CFStringRef>(TISGetInputSourceProperty(source.get(), kTISPropertyInputSourceID));
        return raw_id != nullptr ? [(__bridge NSString*)raw_id copy] : nil;
    }
}

+ (instancetype)currentForKeyboardType:(uint32_t)keyboard_type {
    @autoreleasepool {
        const ca::CfRef<TISInputSourceRef> source{TISCopyCurrentKeyboardLayoutInputSource()};
        if (!source) {
            return [[self alloc] initWithSourceID:nil mappings:@[]];
        }
        const auto raw_id = static_cast<CFStringRef>(TISGetInputSourceProperty(source.get(), kTISPropertyInputSourceID));
        NSString* const _Nullable source_id = raw_id != nullptr ? [(__bridge NSString*)raw_id copy] : nil;
        const auto raw_data = static_cast<CFDataRef>(TISGetInputSourceProperty(source.get(), kTISPropertyUnicodeKeyLayoutData));
        NSData* const _Nullable layout_data = raw_data != nullptr ? [(__bridge NSData*)raw_data copy] : nil;
        NSArray<CAKeystrokeMapping*>* const mappings = layout_data != nil ? build_mappings(layout_data, keyboard_type) : @[];
        return [[self alloc] initWithSourceID:source_id mappings:mappings];
    }
}

- (instancetype)initWithSourceID:(nullable NSString*)source_id mappings:(NSArray<CAKeystrokeMapping*>*)mappings {
    self = [super init];
    if (self != nil) {
        _sourceID = [source_id copy];
        _mappings = [mappings copy];
    }
    return self;
}

@end

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" CASymbolicHotKeysResult* ca_copy_symbolic_hot_keys(void) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> listed;
        const OSStatus status = CopySymbolicHotKeys(std::out_ptr(listed));
        if (status != noErr || !listed) {
            return [[CASymbolicHotKeysResult alloc] initWithStatus:status hotKeys:@[]];
        }
        const CFIndex count = CFArrayGetCount(listed.get());
        NSMutableArray<CASymbolicHotKey*>* const hot_keys = [NSMutableArray arrayWithCapacity:static_cast<NSUInteger>(count)];
        for (const CFIndex index : std::views::iota(CFIndex{0}, count)) {
            const CFTypeRef item = CFArrayGetValueAtIndex(listed.get(), index);
            if (item == nullptr || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
                continue;
            }
            const auto parsed = parse_symbolic_hot_key(static_cast<CFDictionaryRef>(item));
            if (!parsed) {
                continue;
            }
            [hot_keys addObject:[[CASymbolicHotKey alloc] initWithKeyCode:parsed->key_code modifiers:parsed->modifiers enabled:parsed->enabled ? YES : NO]];
        }
        return [[CASymbolicHotKeysResult alloc] initWithStatus:status hotKeys:hot_keys];
    }
}
