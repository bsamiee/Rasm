#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

#include "data/outcomes/borrowed.hxx"

#include "control.h"
#include "lowering.h"
#include "pictures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto field_members() -> std::span<const field_member>;

namespace graphics::shading {

struct Field_rows {
    std::byte* _Nullable first;
    std::uint32_t count;
    std::uint32_t offset;
};

static_assert(sizeof(Field_rows) == sizeof(field_knot_rows) && offsetof(Field_rows, offset) == offsetof(field_knot_rows, offset));

template <typename Value>
auto stored_at(std::span<const std::byte> bytes, std::size_t offset = 0UZ) -> Value {
    Value held{};
    std::ranges::copy(bytes.subspan(offset, sizeof(Value)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
    return held;
}

inline auto bytes_in(const auto& value [[clang::lifetimebound]]) -> std::span<const std::byte> { return std::as_bytes(std::span{&value, 1UZ}); }

inline auto store(std::span<std::byte> bytes, std::size_t offset, const auto& value) -> void { std::ranges::copy(bytes_in(value), bytes.subspan(offset).begin()); }

inline auto field_layout(std::uint32_t type, std::span<const field_type> added) -> std::optional<const field_type&> {
    return type < field_kind_added ? data::outcomes::borrowed(field_kind_type(static_cast<field_kind>(type))) : data::outcomes::at(added, type - field_kind_added);
}

inline auto picture_index(std::span<const field_picture_slot> pictures, const field_picture_slot& slot) -> std::size_t {
    const auto named = data::outcomes::text_of(slot.path);
    const auto same = [&](const field_picture_slot& held) {
        return slot.texture == held.texture && slot.content == held.content && slot.form == held.form && named == data::outcomes::text_of(held.path);
    };
    return static_cast<std::size_t>(std::ranges::find_if(pictures, same) - pictures.begin());
}

}
