#pragma once

#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkDoc.h>

#include <concepts>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <utility>

#include "rhino/errors.h"
#include "rhino/session.h"
#include "rhino_host/geometry_kernel.hpp"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto with_geometry_kernel(benchmark::State& state, std::invocable auto work) -> void {
    const auto kernel = test::Geometry_kernel::open();
    return kernel ? std::invoke_r<void>(std::move(work)) : state.SkipWithError(std::format("TL_Begin returned {}", kernel.error()));
}

inline auto with_session(benchmark::State& state, std::invocable<const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_session_close>>&> auto work) -> void {
    const test::Library_session library;
    return library.opened == rhino_status_done ? std::invoke_r<void>(std::move(work), library.ownership)
                                               : state.SkipWithError(std::format("rhino_session_open returned {}", magic_enum::enum_name(library.opened)));
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    const test::Headless_document opened;
    return opened.ready() ? std::invoke_r<void>(std::move(work), *opened.document(), opened.serial()) : state.SkipWithError("Rhino opened no headless document");
}

}
