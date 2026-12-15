#include "rhino/modeling/proximity/trees.h"

#include <expected>
#include <optional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto build_tree(const ON_Object& geometry, std::optional<ON_Terminator&> stop) -> std::expected<void, values::Rhino_error> {
    auto* const cancel = stop ? &*stop : nullptr;
    return values::as<ON_Mesh>(geometry)
        .transform([cancel](const ON_Mesh& mesh) { return mesh.MeshTree(true, cancel) != nullptr; })
        .or_else([&](values::Rhino_error) {
            return values::as<ON_Curve>(geometry).transform([cancel](const ON_Curve& curve) { return !ON_Terminator::TerminationRequested(cancel) && curve.SharedCurveTree() != nullptr; });
        })
        .and_then([](bool built) static { return values::require(built, values::Rhino_error::declined); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_search_tree_build(const void* geometry, rasm_rhino_cancellation cancellation) noexcept {
    return values::boundary(
        [=](const ON_Object& lent) {
            values::Cancellation asked{cancellation};
            return build_tree(lent, asked.terminator());
        },
        values::borrowed(static_cast<const ON_Object*>(geometry)));
}

}
