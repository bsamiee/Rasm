#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"

#include "arguments.hxx"
#include "errors.hxx"
#include "identities.h"
#include "threads.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(Same_layout<rhino_uuid, ON_UUID> && offsetof(rhino_uuid, data2) == offsetof(ON_UUID, Data2) && offsetof(rhino_uuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(rhino_uuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Same_layout<rhino_component_index, ON_COMPONENT_INDEX> && offsetof(rhino_component_index, index) == offsetof(ON_COMPONENT_INDEX, m_index));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

template <typename... Args, std::invocable<Args...> Lookup>
auto host_lookup(Lookup lookup, Args&&... args) {
    return require_main_thread().and_then([&] { return data::outcomes::present(std::invoke(lookup, std::forward<Args>(args)...), Rhino_error::missing); });
}

inline auto document_of(std::uint32_t serial) { return host_lookup(CRhinoDoc::FromRuntimeSerialNumber, serial); }

inline auto open_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> {
    return document_of(serial).and_then([](CRhinoDoc& found) static { return data::outcomes::present(found.IsClosing() ? nullptr : &found, Rhino_error::missing); });
}

inline auto view_of(std::uint32_t serial) { return host_lookup(CRhinoView::FromRuntimeSerialNumber, serial); }

inline auto display_attributes_of(const rhino_uuid& mode) { return host_lookup(CRhinoDisplayAttrsMgr::FindDisplayAttrs, std::bit_cast<ON_UUID>(mode)); }

inline auto display_attributes_of(const DisplayAttrsMgrListDesc& description) { return host_lookup(&DisplayAttrsMgrListDesc::m_pAttrs, description); }

inline auto object_of(const rhino_object& object) {
    return host_lookup(
        [&object] { return data::outcomes::borrowed(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id))); });
}

inline auto identity_of(const CRhinoObject& object) -> rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rhino_uuid>(object.ModelObjectId())}; }

template <typename Node, std::invocable<Node*> Next, std::unsigned_integral... Count>
auto linked(std::optional<Node&> first [[clang::lifetimebound]], Next next, Count... count) {
    struct Cursor {
        using difference_type = std::ptrdiff_t;
        using value_type = std::remove_cv_t<Node>;

        std::optional<Node&> current;
        [[no_unique_address]] Next advance;

        auto operator*() const noexcept -> Node& { return *current; }

        auto operator++() -> Cursor& {
            current = data::outcomes::borrowed(std::invoke(advance, &*current));
            return *this;
        }

        auto operator++(int) -> void { ++*this; }

        auto operator==(std::default_sentinel_t) const noexcept -> bool { return !current; }
    };

    return std::ranges::subrange{Cursor{.current = first, .advance = std::move(next)}, std::default_sentinel, count...};
}

template <typename Iterator>
auto objects_in(Iterator& source [[clang::lifetimebound]]) {
    return linked(data::outcomes::borrowed(source.First()), std::bind_front([](Iterator& objects, const auto*) static { return objects.Next(); }, std::ref(source)));
}

inline constexpr auto present_objects = std::views::transform([](const CRhinoObject* _Nullable object) static { return data::outcomes::borrowed(object); }) | std::views::join;

template <auto Count, auto Index = [](const ON_ModelComponent& row) static { return row.Index(); }, typename Table>
auto table_rows(const Table& table [[clang::lifetimebound]]) {
    return std::views::indices(std::max(0, std::invoke(Count, table))) | std::views::transform([&table](int index) {
        const auto& row = table[index];
        return data::outcomes::borrowed(std::invoke(Index, row) == index && !row.IsDeleted() ? &row : nullptr);
    });
}

template <auto Count, auto... Index, typename Table>
auto live_row(const Table& table [[clang::lifetimebound]], int index) {
    const auto rows = table_rows<Count, Index...>(table);
    return index >= 0 && index < std::ranges::ssize(rows) ? rows[index] : std::nullopt;
}

template <auto Count, auto... Index, typename Table>
auto live_rows(const Table& table [[clang::lifetimebound]]) {
    return table_rows<Count, Index...>(table) | std::views::join;
}

inline auto units_in(const CRhinoDoc& document, ON::active_space space) -> const ON_3dmUnitsAndTolerances& {
    const auto& properties = document.Properties();
    return space == ON::active_space::page_space ? properties.PageUnitsAndTolerances() : properties.ModelUnitsAndTolerances();
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept { return ON_UuidCompare(left, right) < 0; };

// --- [COMPONENTS]

inline auto component_index_of(const rhino_component_index& component) -> std::expected<ON_COMPONENT_INDEX, Rhino_error> {
    const auto type = ON_COMPONENT_INDEX::Type(component.type);
    return data::outcomes::require(static_cast<std::int32_t>(type) == component.type, Rhino_error::invalid).transform([&] { return ON_COMPONENT_INDEX{type, component.index}; });
}

inline auto reference_to(const CRhinoObject& object, ON_COMPONENT_INDEX component) -> CRhinoObjRef {
    CRhinoObjRef reference{object.DocumentRuntimeSerialNumber(), object.ModelObjectId()};
    reference.m_runtime_sn = object.RuntimeSerialNumber();
    reference.SetSelectionComponent(component);
    return reference;
}

inline auto reference_of(const rhino_object_component& stated) -> std::expected<CRhinoObjRef, Rhino_error> {
    return data::outcomes::require(!ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.object.id)), Rhino_error::invalid)
        .and_then([&stated] { return component_index_of(stated.component); })
        .and_then([&stated](ON_COMPONENT_INDEX index) { return object_of(stated.object).transform([index](const CRhinoObject& object) { return reference_to(object, index); }); });
}

inline auto component_of(const CRhinoObjRef& reference) -> rhino_object_component {
    return {
        .object = {.document = reference.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rhino_uuid>(reference.ObjectUuid())},
        .component = std::bit_cast<rhino_component_index>(reference.GeometryComponentIndex())
    };
}

}
