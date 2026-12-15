#include "rhino/modeling/proximity/trees.h"

#include <expected>

#include "rhino/values/cancellation.h"
#include "rhino/values/cancellation.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto build_tree(const ON_Object& geometry, values::Cancellation& asked) -> std::expected<void, values::Rhino_error> {
    return values::as<ON_Mesh>(geometry)
        .transform([&asked](const ON_Mesh& mesh) { return mesh.MeshTree(true, asked.terminator()) != nullptr; })
        .or_else([&](values::Rhino_error) {
            return values::as<ON_Curve>(geometry).transform([&asked](const ON_Curve& curve) { return !ON_Terminator::TerminationRequested(asked.terminator()) && curve.SharedCurveTree() != nullptr; });
        })
        .and_then([](bool built) static { return values::require(built, values::Rhino_error::declined); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_search_tree_build(const void* geometry, rasm_rhino_cancellation cancellation) noexcept {
    return values::boundary(
        [=](const ON_Object& lent) {
            values::Cancellation asked{cancellation};
            return build_tree(lent, asked);
        },
        values::borrowed(static_cast<const ON_Object*>(geometry)));
}

}
