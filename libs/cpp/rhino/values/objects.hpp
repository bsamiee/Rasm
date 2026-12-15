#pragma once

#include <pthread.h>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"

namespace rhino::values {

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [THREADS]

inline auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

// --- [LOOKUPS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> { return present(CRhinoDoc::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto view_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoView>, Rhino_error> { return present(CRhinoView::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto viewport_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoViewport>, Rhino_error> {
    return present(CRhinoViewport::FromRuntimeSerialNumber(serial), Rhino_error::missing);
}

inline auto object_of(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Rhino_error> {
    return present(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Rhino_error::missing);
}

inline auto identity_of(const CRhinoObject& object) -> rasm_rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId())}; }

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept {
    return std::bit_cast<std::array<std::uint64_t, 2>>(left) < std::bit_cast<std::array<std::uint64_t, 2>>(right);
};

// --- [COMPONENTS]

inline auto reference_of(const rasm_rhino_object_component& stated) -> std::expected<std::optional<CRhinoObjRef>, Rhino_error> {
    return decode_optional(
        ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.object.id)) ? std::nullopt : std::optional<const rasm_rhino_object_component&>{stated}, [](const rasm_rhino_object_component& held) static {
            return object_of(held.object).transform([&held](const CRhinoObject& object) {
                CRhinoObjRef reference{&object};
                reference.SetSelectionComponent(ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(held.component.type), held.component.index});
                return reference;
            });
        });
}

inline auto component_of(const CRhinoObjRef& reference) -> rasm_rhino_object_component {
    return {
        .object = {.document = reference.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(reference.ObjectUuid())},
        .component = std::bit_cast<rasm_rhino_component_index>(reference.GeometryComponentIndex())
    };
}

}
