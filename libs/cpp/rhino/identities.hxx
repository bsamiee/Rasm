#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <ranges>
#include <type_traits>
#include <utility>

#include "arguments.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "errors.hxx"
#include "identities.h"
#include "threads.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(Same_layout<rhino_uuid, ON_UUID> && offsetof(rhino_uuid, data2) == offsetof(ON_UUID, Data2) && offsetof(rhino_uuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(rhino_uuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Same_layout<rhino_component_index, ON_COMPONENT_INDEX> && offsetof(rhino_component_index, index) == offsetof(ON_COMPONENT_INDEX, m_index));

class Object_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = CRhinoObject;

    explicit Object_cursor(CRhinoObjectIterator& source [[clang::lifetimebound]])
        : source_{source}, current_{source.First()} {}

    auto operator*() const noexcept -> const CRhinoObject& { return *current_; }

    auto operator++() -> Object_cursor& {
        current_ = source_.get().Next();
        return *this;
    }

    auto operator++(int) -> void { ++*this; }

    friend auto operator==(const Object_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return cursor.current_ == nullptr; }

private:
    std::reference_wrapper<CRhinoObjectIterator> source_;
    const CRhinoObject* _Nullable current_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> {
    return require_main_thread().and_then([serial] { return data::outcomes::present(CRhinoDoc::FromRuntimeSerialNumber(serial), Rhino_error::missing); });
}

inline auto open_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> {
    return document_of(serial).and_then([](CRhinoDoc& found) static { return data::outcomes::present(found.IsClosing() ? nullptr : &found, Rhino_error::missing); });
}

inline auto view_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoView>, Rhino_error> {
    return require_main_thread().and_then([serial] { return data::outcomes::present(CRhinoView::FromRuntimeSerialNumber(serial), Rhino_error::missing); });
}

inline auto display_attributes_of(const rhino_uuid& mode) -> std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, Rhino_error> {
    return require_main_thread().and_then([&mode] { return data::outcomes::present(CRhinoDisplayAttrsMgr::FindDisplayAttrs(std::bit_cast<ON_UUID>(mode)), Rhino_error::missing); });
}

inline auto display_attributes_of(const DisplayAttrsMgrListDesc& description) -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Rhino_error> {
    return require_main_thread().and_then([&description] { return data::outcomes::present(description.m_pAttrs, Rhino_error::missing); });
}

inline auto object_of(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Rhino_error> {
    return require_main_thread().and_then([&object] {
        return data::outcomes::present(
            object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Rhino_error::missing);
    });
}

inline auto identity_of(const CRhinoObject& object) -> rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rhino_uuid>(object.ModelObjectId())}; }

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

inline constexpr auto present_objects = std::views::transform([](const CRhinoObject* _Nullable object) static { return data::outcomes::borrowed(object); }) | std::views::join;

template <auto Count, typename Table, typename Row = std::remove_cvref_t<decltype(std::declval<const Table&>()[0])>>
    requires std::is_invocable_r_v<int, decltype(Count), const Table&> && requires(const Row& row) {
        { row.IsDeleted() } -> std::convertible_to<bool>;
    }
auto live_rows(const Table& table [[clang::lifetimebound]]) {
    return std::views::indices(std::max(0, std::invoke(Count, table)))
           | std::views::transform([&table](int index) -> const Row& { return table[index]; })
           | std::views::filter([](const Row& row) static { return !row.IsDeleted(); });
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
