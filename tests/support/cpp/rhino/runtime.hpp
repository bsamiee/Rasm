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
#include "rhino/session/library.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Session {
    test::Geometry_kernel kernel;
    std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session(benchmark::State& state) -> std::optional<Session> {
    const auto open = [&] -> std::optional<Session> {
        const auto status_of = [](std::string_view entry, rhino_status status) static -> std::expected<void, std::string> {
            const auto name = magic_enum::enum_name(status);
            return status == rhino_status_done ? std::expected<void, std::string>{}
                                              : std::unexpected{std::format("{} returned {} ({})", entry, name.empty() ? "unknown status" : name, std::to_underlying(status))};
        };
        const auto product_of = [] static -> std::expected<rhino_uuid, std::string> {
            static std::optional<rhino_uuid> product;
            const auto create = [] static -> std::expected<rhino_uuid, std::string> {
                ON_UUID id{};
                return ON_CreateUuid(id) ? std::expected<rhino_uuid, std::string>{product.emplace(std::bit_cast<rhino_uuid>(id))}
                                         : std::unexpected{std::string{"ON_CreateUuid could not create the benchmark product identity"}};
            };
            return product ? std::expected<rhino_uuid, std::string>{*product} : create();
        };
        auto opened = status_of("rhino_interface_verify", rhino_interface_verify(RHINO_INTERFACE_DIGEST))
                          .and_then([&] { return rhino::values::on_main_thread() ? product_of() : std::unexpected{std::string{"Rhino session creation requires the Rhino main thread"}}; })
                          .and_then([&](rhino_uuid product) {
                              Session session;
                              return status_of("rhino_open", rhino_open(product, std::out_ptr(session.held))).and_then([&]() -> std::expected<Session, std::string> {
                                  return session.held ? std::expected<Session, std::string>{std::move(session)}
                                                      : std::unexpected{std::string{"rhino_open returned rhino_status_done without a session handle"}};
                              });
                          });
        std::ranges::for_each(opened ? std::nullopt : std::optional<const std::string&>{opened.error()}, [&](const std::string& error) { state.SkipWithError(error); });
        return opened ? std::optional<Session>{std::move(*opened)} : std::nullopt;
    };
    return state.skipped() ? std::nullopt : open();
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    std::ranges::for_each(rhino::values::borrowed(state.skipped() ? nullptr : &state), [&](benchmark::State& active) {
        const bool main_thread = rhino::values::on_main_thread();
        const auto kernel = main_thread ? std::optional<test::Geometry_kernel>{std::in_place} : std::nullopt;
        const test::Headless_document opened;
        const auto serial = opened.serial();
        auto* const document = opened.document();
        const auto failure = !main_thread                                    ? std::string{"Headless document creation requires the Rhino main thread"}
                             : serial == CRhinoDoc::NullRuntimeSerialNumber ? std::string{"CRhinoDoc::CreateDocument returned no document runtime serial"}
                             : document == nullptr                          ? std::format("CRhinoDoc::FromRuntimeSerialNumber could not find document {}", serial)
                             : !document->IsHeadless()                      ? std::format("Rhino created document {} without headless mode", serial)
                                                                            : std::string{};
        std::ranges::for_each(rhino::values::borrowed(failure.empty() ? document : nullptr), [&](CRhinoDoc& ready) { std::invoke(std::move(work), ready, auto{serial}); });
        std::ranges::for_each(rhino::values::borrowed(failure.empty() ? nullptr : &failure), [&](const std::string& error) { active.SkipWithError(error); });
    });
}

}
