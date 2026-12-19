#pragma once

#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Object> Derived>
auto as_mutable(void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<Derived>, values::Rhino_error> {
    return values::present(static_cast<ON_Object*>(lent), values::Rhino_error::invalid).and_then([](ON_Object& object) static {
        return values::present(Derived::Cast(&object), values::Rhino_error::mismatched);
    });
}

inline auto is_editable(const CRhinoObject& object) -> bool { return !object.IsReference() && object.IsNormal(); }

inline auto is_grip_replaceable(const CRhinoObject& object) -> bool { return object.GripsOn() == 0 || object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(); }

auto attributes_crc(const ON_3dmObjectAttributes& attributes, std::uint32_t seed) -> std::uint32_t;

}
