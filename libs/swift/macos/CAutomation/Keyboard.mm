#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <memory>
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

struct Keystroke {
    std::optional<KeyPress> lead;
    KeyPress press;
};

struct KeyEntry {
    std::u16string text;
    Keystroke stroke;
};

using KeyTable = std::flat_map<std::u16string, Keystroke, std::less<>>;

struct KeyTables {
    KeyTable plain;
    KeyTable command;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto typing_combos = std::to_array<ModifierCombo>({
    ModifierCombo{.event_flags = 0U, .carbon_state = 0U},
    ModifierCombo{.event_flags = shift_event_flag, .carbon_state = shift_carbon_state},
    ModifierCombo{.event_flags = option_event_flag, .carbon_state = option_carbon_state},
    ModifierCombo{.event_flags = shift_event_flag | option_event_flag, .carbon_state = shift_carbon_state | option_carbon_state},
});

auto key_table_size(std::span<const std::byte> bytes, std::uint32_t keyboard_type) noexcept -> std::optional<std::uint16_t> {
    const auto headers = std::views::iota(UInt32{0U}, ca::read_pod<UInt32>(bytes, offsetof(UCKeyboardLayout, keyboardTypeCount)).value_or(0U))
                         | std::views::transform([bytes](UInt32 index) noexcept {
                               return ca::read_pod<UCKeyboardTypeHeader>(bytes, offsetof(UCKeyboardLayout, keyboardTypeList) + (std::size_t{index} * sizeof(UCKeyboardTypeHeader)));
                           })
                         | std::views::take_while([](const std::optional<UCKeyboardTypeHeader>& header) noexcept { return header.has_value(); });
    const auto matched = std::ranges::find_if(
        headers, [keyboard_type](const std::optional<UCKeyboardTypeHeader>& header) noexcept { return header->keyboardTypeFirst <= keyboard_type && keyboard_type <= header->keyboardTypeLast; });
    const std::optional<UCKeyboardTypeHeader> selected = matched != headers.end() ? *matched : headers.empty() ? std::nullopt : *headers.begin();
    return selected.and_then([bytes](const UCKeyboardTypeHeader& header) noexcept { return ca::read_pod<UCKeyToCharTableIndex>(bytes, header.keyToCharTableIndexOffset); })
        .transform([](const UCKeyToCharTableIndex& index) noexcept { return static_cast<std::uint16_t>(index.keyToCharTableSize); });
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
    const auto entries_after = [](std::optional<KeyPress> lead) noexcept {
        return std::views::filter([](const Translation& typed) noexcept { return !typed.text.empty(); })
               | std::views::transform([lead](const Translation& typed) noexcept { return KeyEntry{.text = typed.text, .stroke = Keystroke{.lead = lead, .press = typed.press}}; });
    };
    const auto direct = presses | translations(0U) | std::ranges::to<std::vector>();
    auto entries = direct | entries_after(std::nullopt) | std::ranges::to<std::vector>();
    entries.append_range(
        direct
        | std::views::filter([](const Translation& typed) noexcept { return typed.text.empty() && typed.dead_state != 0U; })
        | std::views::transform([&presses, &translations, &entries_after](const Translation& lead) noexcept { return presses | translations(lead.dead_state) | entries_after(lead.press); })
        | std::views::join);
    std::ranges::stable_sort(entries, {}, &KeyEntry::text);
    const auto duplicate = std::ranges::unique(entries, {}, &KeyEntry::text);
    entries.erase(duplicate.begin(), duplicate.end());
    return KeyTable{std::sorted_unique,
                    entries | std::views::transform(&KeyEntry::text) | std::views::as_rvalue | std::ranges::to<std::vector>(),
                    entries | std::views::transform(&KeyEntry::stroke) | std::ranges::to<std::vector>()};
}

auto parse_layout(NSData* data, std::uint32_t keyboard_type) noexcept -> std::optional<KeyTables> {
    return key_table_size(ca::bytes_of(data.bytes, data.length), keyboard_type).transform([data, keyboard_type](std::uint16_t table_size) noexcept {
        const auto& layout = *static_cast<const UCKeyboardLayout*>(data.bytes);
        return KeyTables{
            .plain = build_table(layout, keyboard_type, table_size, 0U),
            .command = build_table(layout, keyboard_type, table_size, command_carbon_state),
        };
    });
}

auto find_keystroke(const KeyTable& table, std::u16string_view text) noexcept -> std::optional<Keystroke> {
    const auto hit = table.find(text);
    return hit != table.end() ? std::optional{hit->second} : std::nullopt;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

@interface CAUnicodeKeyLayout ()
@property (nonatomic, readonly) std::shared_ptr<const KeyTables> tables;
@end

@implementation CAUnicodeKeyLayout

- (nullable instancetype)initWithData:(NSData*)data keyboardType:(CGEventSourceKeyboardType)keyboard_type {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    std::optional<KeyTables> parsed = parse_layout(data, keyboard_type);
    if (!parsed) {
        return nil;
    }
    _tables = std::make_shared<const KeyTables>(*std::move(parsed));
    return self;
}

- (void)enumerateKeystrokesTypingText:(NSString*)text command:(BOOL)command visitor:(void(CF_NOESCAPE ^)(CGKeyCode key_code, CGEventFlags flags))visitor {
    const std::shared_ptr<const KeyTables> tables = self.tables;
    const auto query = std::views::iota(NSUInteger{0U}, text.length)
                       | std::views::transform([text](NSUInteger index) noexcept { return static_cast<char16_t>([text characterAtIndex:index]); })
                       | std::ranges::to<std::u16string>();
    const std::optional<Keystroke> found = (command ? find_keystroke(tables->command, query) : std::nullopt).or_else([&tables, &query] noexcept { return find_keystroke(tables->plain, query); });
    if (!found) {
        return;
    }
    if (const std::optional<KeyPress>& lead = found->lead) {
        visitor(lead->key_code, static_cast<CGEventFlags>(lead->event_flags));
    }
    visitor(found->press.key_code, static_cast<CGEventFlags>(found->press.event_flags));
}

@end
