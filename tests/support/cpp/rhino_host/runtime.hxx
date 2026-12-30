#pragma once

#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkDoc.h>

#include <concepts>
#include <format>
#include <functional>
#include <utility>

#include "rhino/errors.h"
#include "rhino_host/geometry_kernel.hxx"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto with_geometry_kernel(benchmark::State& state, std::invocable auto work) -> void {
    const auto kernel = test::Geometry_kernel::open();
    return kernel ? std::invoke_r<void>(std::move(work)) : state.SkipWithError(std::format("TL_Begin returned {}", kernel.error()));
}

inline auto with_session(benchmark::State& state, std::invocable<const test::Library_session&> auto work) -> void {
    const test::Library_session library;
    return library.opened == rhino_status_done ? std::invoke_r<void>(std::move(work), library)
                                               : state.SkipWithError(std::format("rhino_session_open returned {}", magic_enum::enum_name(library.opened)));
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&> auto work) -> void {
    const test::Headless_document opened;
    const auto document = opened.document();
    return document && document->IsHeadless() ? std::invoke_r<void>(std::move(work), *document) : state.SkipWithError("Rhino opened no headless document");
}

}
