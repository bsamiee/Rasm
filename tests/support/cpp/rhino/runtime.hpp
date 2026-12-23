#pragma once

#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>
#include <opennurbs.h>
#include <rhinoSdkDoc.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "rhino/geometry_kernel.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/session/interface.h"
#include "rhino/session/interface_digest.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto with_geometry_kernel(benchmark::State& state, std::invocable auto work) -> void {
    const auto kernel = test::Geometry_kernel::open();
    return kernel ? std::invoke_r<void>(std::move(work)) : state.SkipWithError(std::format("TL_Begin returned {}", kernel.error()));
}

inline auto with_session(benchmark::State& state, std::invocable<const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>>&> auto work) -> void {
    const auto open = [] static -> std::expected<std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>>, std::string> {
        const auto status_of = [](std::string_view entry, rhino_status status) static -> std::expected<void, std::string> {
            const auto name = magic_enum::enum_name(status);
            return status == rhino_status_done ? std::expected<void, std::string>{}
                                               : std::unexpected{std::format("{} returned {} ({})", entry, name.empty() ? "unknown status" : name, std::to_underlying(status))};
        };
        std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>> session;
        const auto open_session = [&] -> std::expected<void, std::string> {
            ON_UUID identity{};
            return ON_CreateUuid(identity) ? status_of("rhino_open", rhino_open(std::bit_cast<rhino_uuid>(identity), std::out_ptr(session)))
                                           : std::unexpected{std::string{"ON_CreateUuid could not create the benchmark product identity"}};
        };
        auto opened = status_of("rhino_interface_verify", rhino_interface_verify(RHINO_INTERFACE_DIGEST)).and_then([&] -> std::expected<void, std::string> {
            return rhino::values::on_main_thread() ? open_session() : std::unexpected{std::string{"Rhino session creation requires the Rhino main thread"}};
        });
        return std::move(opened).and_then([&] -> std::expected<decltype(session), std::string> {
            return session ? std::expected<decltype(session), std::string>{std::move(session)} : std::unexpected{std::string{"rhino_open returned rhino_status_done without a session handle"}};
        });
    };
    const auto acquired = state.skipped() ? std::nullopt : std::optional{open()};
    std::ranges::for_each(acquired, [&](const auto& session) { return session ? std::invoke_r<void>(std::move(work), *session) : state.SkipWithError(session.error()); });
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    const auto run = [&] {
        const test::Headless_document opened;
        const auto serial = opened.serial();
        const auto document = opened.document();
        const auto failure = [&] {
            return serial == CRhinoDoc::NullRuntimeSerialNumber ? std::string{"CRhinoDoc::CreateDocument returned no document runtime serial"}
                   : !document                                  ? std::format("CRhinoDoc::FromRuntimeSerialNumber could not find document {}", serial)
                                                                : std::format("Rhino created document {} without headless mode", serial);
        };
        return document && document->IsHeadless() ? std::invoke_r<void>(std::move(work), *document, auto{serial}) : state.SkipWithError(failure());
    };
    const auto ready = state.skipped() ? std::nullopt : std::optional{rhino::values::require_main_thread()};
    std::ranges::for_each(ready, [&](const auto& main) { return main ? with_geometry_kernel(state, run) : state.SkipWithError("Headless document creation requires the Rhino main thread"); });
}

}
