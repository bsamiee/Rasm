#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <type_traits>

#include "graphics/shading/fields/lowering.h"
#include "types.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Record>
inline constexpr std::array<field_member, 0U> surface_field_members{};

template <typename Record>
    requires requires { &Record::surface; }
inline constexpr std::array surface_field_members<Record>{field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(Record, surface), .size = 0U}};

template <>
inline constexpr std::array surface_field_members<material_setting>{
    field_member{.kind = field_member_kind_authored, .offset = __builtin_offsetof(material_setting, places), .size = sizeof(material_place)},
    field_member{.kind = field_member_kind_made, .offset = __builtin_offsetof(material_setting, standings), .size = sizeof(material_standing)},
    field_member{.kind = field_member_kind_surface, .offset = __builtin_offsetof(material_setting, surface), .size = 0U}
};

template <typename Record>
constexpr auto surface_field_type(const char* name) -> field_type {
    return {
        .name = name,
        .size = static_cast<std::uint32_t>(sizeof(Record)),
        .derived = 0U,
        .members = surface_field_members<Record>.data(),
        .member_count = surface_field_members<Record>.size(),
        .constant = std::is_same_v<Record, material_setting> ? material_setting_constant : nullptr,
        .moving = nullptr,
        .reach = nullptr,
        .made = std::is_same_v<Record, material_setting> ? material_setting_made : nullptr
    };
}

#define SURFACE_FIELD_TYPE(type) surface_field_type<type>(#type),
inline constexpr std::array surface_field_types{SURFACE_FIELDS(SURFACE_FIELD_TYPE)};
#undef SURFACE_FIELD_TYPE

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto measures_relief(const field_type& type) -> bool {
    return std::equal_to{}(type.members, surface_field_members<material_shelter>.data()) || std::equal_to{}(type.members, surface_field_members<material_curvature>.data());
}

}

#pragma clang assume_nonnull end
