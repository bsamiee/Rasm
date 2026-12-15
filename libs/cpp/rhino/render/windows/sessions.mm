#include "rhino/render/windows/sessions.h"

#include <bit>
#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int region_minimum{16};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    return ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing).and_then([](const CRhinoPlugInRecord& record) static {
                                  return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::missing);
                              });
}

auto started(CRhinoRenderPlugIn& renderer, const CRhinoCommandContext& context, const rasm_rhino_render_request& asked, rasm_rhino_render_region_output output)
    -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    const auto [x, y, width, height] = asked.area;
    return asked.view == 0U
               ? values::require(x == 0 && y == 0 && width == 0 && height == 0 && output == rasm_rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
                     return renderer.Render(context, asked.preview);
                 })
               : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                     const auto port = view.ActiveViewport().VP().ScreenPortSize();
                     RECT rectangle{.left = x, .top = y, .right = long{x} + width, .bottom = long{y} + height};
                     return values::all(values::require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                         values::require(x >= 0 && y >= 0 && width >= region_minimum && height >= region_minimum && width <= port.cx - x && height <= port.cy - y, values::Rhino_error::out_of_range))
                         .transform([&] {
                             return renderer.RenderWindow(
                                 context, asked.preview, &view, &rectangle, output == rasm_rhino_render_region_output_viewport, output == rasm_rhino_render_region_output_enlarged);
                         });
                 });
}

auto session_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&] { return values::present(RhRdkFindRenderSession(id), values::Rhino_error::missing); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result) noexcept {
    return values::boundary(
        values::borrowed(command_result),
        [document](const rasm_rhino_render_request& asked) {
            return values::require(values::on_main_thread(), values::Rhino_error::declined)
                .and_then([&] {
                    return values::build_from(
                        [&](CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rasm_rhino_render_region_output output) {
                            CRhinoCommandContext context{doc};
                            context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
                            return started(renderer, context, asked, output);
                        },
                        renderer_of(std::bit_cast<ON_UUID>(asked.renderer)),
                        values::document_of(document),
                        values::enumerator_of(asked.output));
                })
                .transform([](CRhinoCommand::result ended) static { return static_cast<std::uint32_t>(ended); });
        },
        values::borrowed(request));
}

extern "C" rasm_rhino_status rasm_rhino_render_session_read(const rasm_rhino_render_session_request* request, rasm_rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rasm_rhino_render_session_request& asked) {
            const auto id = std::bit_cast<ON_UUID>(asked.id);
            return session_orders.decode(asked.order)
                .and_then([&](auto order) {
                    const auto flags = static_cast<unsigned int>(order)
                                       | (asked.quiescent ? static_cast<unsigned int>(frs_quiescent_ok) : 0U)
                                       | (asked.initializing ? static_cast<unsigned int>(frs_initializing_ok) : 0U);
                    return values::present(asked.by_renderer ? RhRdkFindRenderSession(id, flags) : RhRdkFindRenderSession(id), values::Rhino_error::missing);
                })
                .and_then([](const IRhRdkRenderSession& held) {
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
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] { return session_of(session).transform([](IRhRdkRenderSession& held) static { held.StopRendering(); }); });
}

extern "C" rasm_rhino_status rasm_rhino_render_session_close(rasm_rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] {
        return session_of(session).and_then([](const IRhRdkRenderSession& held) static { return renderer_of(held.RenderEngineId()); }).and_then([](CRhinoRenderPlugIn& renderer) static {
            return values::require(renderer.CloseRenderWindow() != 0, values::Rhino_error::declined);
        });
    });
}

}
