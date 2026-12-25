#include "graphics/scheduling/records.hpp"

#include <functional>
#include <ranges>

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lane_of(MTLDataType type) -> Lane { return type < MTLDataTypeFloat || type > MTLDataTypeBool4 ? Lane::other : type < MTLDataTypeInt ? Lane::real : Lane::whole; }

auto agrees(const Layout::Field& field, MTLStructMember* member) -> bool {
    MTLArrayType* const row = member.arrayType;
    MTLStructType* const inner = row != nil ? row.elementStructType : member.structType;
    const auto held = lane_of(row != nil ? row.elementType : member.dataType);
    const auto& [offset, content] = field;
    return member.offset == offset && (inner != nil ? agrees(*content, inner) : held == Lane::other || content->lane == Lane::other || held == content->lane);
}

}

auto agrees(const Layout& layout, MTLStructType* type) -> bool {
    const auto index = std::views::indices(layout.fields.size());
    return layout.fields.empty() || (type.members.count == layout.fields.size() && std::ranges::all_of(index, [&](std::size_t at) { return agrees(layout.fields[at], type.members[at]); }));
}

}

#pragma clang assume_nonnull end
