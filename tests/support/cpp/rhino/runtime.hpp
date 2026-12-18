#pragma once

#include <benchmark/state.h>
#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkApp.h>

#include <bit>
#include <concepts>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <string_view>
#include <utility>

#include "rhino/geometry_kernel.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Close>
struct Releases {
    static auto operator()(auto* held) noexcept -> void { Close(held); }
};

struct Session {
    test::Geometry_kernel kernel;
    std::unique_ptr<rhino_session, Releases<rhino_close>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto open_session(benchmark::State& state) -> std::optional<Session> {
    if (state.skipped()) {
        return std::nullopt;
    }
    const auto refused = [&state](std::string_view entry, rhino_status status) {
        const auto name = magic_enum::enum_name(status);
        state.SkipWithError(std::format("{} returned {} ({})", entry, name.empty() ? "unknown status" : name, std::to_underlying(status)));
        return std::nullopt;
    };
    if (const auto status = rhino_interface_verify(RHINO_INTERFACE_DIGEST); status != rhino_status_done) {
        return refused("rhino_interface_verify", status);
    }
    if (!rhino::values::on_main_thread()) {
        state.SkipWithError("Rhino session creation requires the Rhino main thread");
        return std::nullopt;
    }
    static std::optional<rhino_uuid> product;
    if (!product) {
        ON_UUID id{};
        if (!ON_CreateUuid(id)) {
            state.SkipWithError("ON_CreateUuid could not create the benchmark product identity");
            return std::nullopt;
        }
        product.emplace(std::bit_cast<rhino_uuid>(id));
    }
    Session session;
    if (const auto status = rhino_open(*product, std::out_ptr(session.held)); status != rhino_status_done) {
        return refused("rhino_open", status);
    }
    if (!session.held) {
        state.SkipWithError("rhino_open returned rhino_status_done without a session handle");
        return std::nullopt;
    }
    return session;
}

inline auto with_document(benchmark::State& state, std::invocable<CRhinoDoc&, std::uint32_t> auto work) -> void {
    if (state.skipped()) {
        return;
    }
    if (!rhino::values::on_main_thread()) {
        state.SkipWithError("Headless document creation requires the Rhino main thread");
        return;
    }
    const test::Headless_document opened;
    const auto serial = opened.serial();
    if (serial == CRhinoDoc::NullRuntimeSerialNumber) {
        state.SkipWithError("CRhinoDoc::CreateDocument returned no document runtime serial");
        return;
    }
    auto* const document = opened.document();
    if (document == nullptr || !document->IsHeadless()) {
        state.SkipWithError(document == nullptr ? std::format("CRhinoDoc::FromRuntimeSerialNumber could not find document {}", serial)
                                               : std::format("Rhino created document {} without headless mode", serial));
        return;
    }
    std::invoke(std::move(work), *document, auto{serial});
}

}
