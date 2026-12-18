#pragma once

#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>
#include <opennurbs.h>
#include <rhinoSdkDoc.h>

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <utility>

#include "rhino/geometry_kernel.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/session/library.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto with_geometry_kernel(benchmark::State& state, std::invocable auto work) -> void {
    const auto kernel = test::Geometry_kernel::open();
    kernel ? std::invoke(std::move(work)) : state.SkipWithError(std::format("TL_Begin returned {}", kernel.error()));
}

inline auto with_session(benchmark::State& state, std::invocable<const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>>&> auto work) -> void {
    const auto status_of = [](std::string_view entry, rhino_status status) static -> std::expected<void, std::string> {
        const auto name = magic_enum::enum_name(status);
        return status == rhino_status_done ? std::expected<void, std::string>{}
                                           : std::unexpected{std::format("{} returned {} ({})", entry, name.empty() ? "unknown status" : name, std::to_underlying(status))};
    };
    const auto open = [&] {
        std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>> session;
        ON_UUID identity{};
        const auto verified = status_of("rhino_interface_verify", rhino_interface_verify(RHINO_INTERFACE_DIGEST));
        const auto open_session = [&] -> std::expected<void, std::string> {
            return ON_CreateUuid(identity) ? status_of("rhino_open", rhino_open(std::bit_cast<rhino_uuid>(identity), std::out_ptr(session)))
                                           : std::unexpected{std::string{"ON_CreateUuid could not create the benchmark product identity"}};
        };
        const auto opened = [&] -> std::expected<void, std::string> {
            return rhino::values::on_main_thread() ? open_session() : std::unexpected{std::string{"Rhino session creation requires the Rhino main thread"}};
        };
        const auto present = [&] { session ? std::invoke(std::move(work), std::as_const(session)) : state.SkipWithError("rhino_open returned rhino_status_done without a session handle"); };
        const auto result = verified ? opened() : verified;
        result ? present() : state.SkipWithError(result.error());
    };
    state.skipped() ? void() : open();
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    const auto run_document = [&] {
        const test::Headless_document opened;
        const auto serial = opened.serial();
        const auto document = opened.document();
        const auto failure = serial == CRhinoDoc::NullRuntimeSerialNumber ? std::string{"CRhinoDoc::CreateDocument returned no document runtime serial"}
                             : !document                                  ? std::format("CRhinoDoc::FromRuntimeSerialNumber could not find document {}", serial)
                             : !document->IsHeadless()                    ? std::format("Rhino created document {} without headless mode", serial)
                                                                          : std::string{};
        const auto run = [&] { std::invoke(std::move(work), *document, auto{serial}); };
        failure.empty() ? run() : state.SkipWithError(failure);
    };
    const auto begin = [&] { rhino::values::on_main_thread() ? with_geometry_kernel(state, run_document) : state.SkipWithError("Headless document creation requires the Rhino main thread"); };
    state.skipped() ? void() : begin();
}

}
