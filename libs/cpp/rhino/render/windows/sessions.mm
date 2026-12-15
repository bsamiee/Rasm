#include "rhino/render/windows/sessions.h"

#include <bit>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto session_statuses = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_session_status_quiescent, .decoded = IRhRdkRenderSession::Status::Quiescent},
    values::Row{.encoded = rasm_rhino_render_session_status_initializing, .decoded = IRhRdkRenderSession::Status::Initializing},
    values::Row{.encoded = rasm_rhino_render_session_status_rendering, .decoded = IRhRdkRenderSession::Status::Rendering},
    values::Row{.encoded = rasm_rhino_render_session_status_paused, .decoded = IRhRdkRenderSession::Status::Paused},
    values::Row{.encoded = rasm_rhino_render_session_status_completed, .decoded = IRhRdkRenderSession::Status::Completed},
    values::Row{.encoded = rasm_rhino_render_session_status_canceled, .decoded = IRhRdkRenderSession::Status::Canceled},
    values::Row{.encoded = rasm_rhino_render_session_status_aborted, .decoded = IRhRdkRenderSession::Status::Aborted},
    values::Row{.encoded = rasm_rhino_render_session_status_failed, .decoded = IRhRdkRenderSession::Status::Failed},
    values::Row{.encoded = rasm_rhino_render_session_status_reusing, .decoded = IRhRdkRenderSession::Status::Reusing},
    values::Row{.encoded = rasm_rhino_render_session_status_disposed, .decoded = IRhRdkRenderSession::Status::Disposed},
    values::Row{.encoded = rasm_rhino_render_session_status_deleted, .decoded = IRhRdkRenderSession::Status::Deleted},
    values::Row{.encoded = rasm_rhino_render_session_status_waiting, .decoded = IRhRdkRenderSession::Status::Waiting}
};

constexpr auto session_orders = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_session_order_most_recent, .decoded = frs_most_recent}, values::Row{.encoded = rasm_rhino_render_session_order_oldest, .decoded = frs_oldest}
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_session_read(const rasm_rhino_render_session_request* request, rasm_rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rasm_rhino_render_session_request& asked) {
            const auto id = std::bit_cast<ON_UUID>(asked.id);
            const auto latest = [&] {
                return session_orders.decode(asked.order).and_then([&](auto order) {
                    const auto flags = static_cast<unsigned int>(order)
                                       | (asked.quiescent ? static_cast<unsigned int>(frs_quiescent_ok) : 0U)
                                       | (asked.initializing ? static_cast<unsigned int>(frs_initializing_ok) : 0U);
                    return values::present(RhRdkFindRenderSession(id, flags), values::Rhino_error::missing);
                });
            };
            return (asked.by_renderer ? latest() : values::present(RhRdkFindRenderSession(id), values::Rhino_error::missing)).and_then([](const IRhRdkRenderSession& held) {
                const auto status = session_statuses.encode(held.GetStatus());
                return values::require(status.has_value(), values::Rhino_error::unsupported).transform([&] {
                    return rasm_rhino_render_session{
                        .id = std::bit_cast<rasm_rhino_uuid>(held.RenderSessionId()),
                        .renderer = std::bit_cast<rasm_rhino_uuid>(held.RenderEngineId()),
                        .document = held.RhinoDocSerialNumber(),
                        .status = *status,
                        .elapsed_seconds = held.ElapsedSeconds(),
                        .valuable = held.IsLastRenderingValuable(),
                        .canceled = held.WasCanceled(),
                        .reserved = {}
                    };
                });
            });
        },
        values::borrowed(request));
}

extern "C" rasm_rhino_status rasm_rhino_render_session_stop(rasm_rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([&] { return values::present(RhRdkFindRenderSession(session), values::Rhino_error::missing); })
            .transform([](IRhRdkRenderSession& held) static { held.StopRendering(); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_render_session_close(rasm_rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] {
        return values::present(RhRdkFindRenderSession(session), values::Rhino_error::missing)
            .and_then([](const IRhRdkRenderSession& held) static { return values::present(CRhinoPlugIn::GetLoadedPlugIn(held.RenderEngineId()), values::Rhino_error::missing); })
            .and_then([](const CRhinoPlugInRecord& record) static { return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::missing); })
            .and_then([](CRhinoRenderPlugIn& renderer) static { return values::require(renderer.CloseRenderWindow() != 0, values::Rhino_error::declined); });
    });
}

}
