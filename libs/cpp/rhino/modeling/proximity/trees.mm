#include "rhino/modeling/proximity/trees.h"

#include <expected>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto build_tree(const ON_Object& geometry, ON_Terminator* _Nullable terminator) -> std::expected<void, values::Rhino_error> {
    return values::as<ON_Mesh>(geometry)
        .transform([terminator](const ON_Mesh& mesh) { return mesh.MeshTree(true, terminator) != nullptr; })
        .or_else([&](values::Rhino_error) {
            return values::as<ON_Curve>(geometry).transform([terminator](const ON_Curve& curve) { return !ON_Terminator::TerminationRequested(terminator) && curve.SharedCurveTree() != nullptr; });
        })
        .and_then([](bool built) static { return values::require(built, values::Rhino_error::declined); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_search_tree_build(const void* geometry, rasm_rhino_cancellation cancellation) noexcept {
    return values::boundary(
        [=](const ON_Object& lent) {
            values::Cancellation asked{cancellation};
            return build_tree(lent, asked.terminator().transform([](ON_Terminator& held) static { return &held; }).value_or(nullptr));
        },
        values::borrowed(static_cast<const ON_Object*>(geometry)));
}

}
