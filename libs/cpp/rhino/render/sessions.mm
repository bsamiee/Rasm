#include <RhRdkPlugIn.h>
#include <RhRdkSdkRender.h>
#include <RhinoSdkRenderFrame.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/render/holds.hpp"
#include "rhino/render/windows.h"
#include "rhino/render/windows.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto session_statuses = values::Correspondence{
    values::Row{.encoded = rhino_render_session_status_quiescent, .decoded = IRhRdkRenderSession::Status::Quiescent},
    values::Row{.encoded = rhino_render_session_status_initializing, .decoded = IRhRdkRenderSession::Status::Initializing},
    values::Row{.encoded = rhino_render_session_status_rendering, .decoded = IRhRdkRenderSession::Status::Rendering},
    values::Row{.encoded = rhino_render_session_status_paused, .decoded = IRhRdkRenderSession::Status::Paused},
    values::Row{.encoded = rhino_render_session_status_completed, .decoded = IRhRdkRenderSession::Status::Completed},
    values::Row{.encoded = rhino_render_session_status_canceled, .decoded = IRhRdkRenderSession::Status::Canceled},
    values::Row{.encoded = rhino_render_session_status_aborted, .decoded = IRhRdkRenderSession::Status::Aborted},
    values::Row{.encoded = rhino_render_session_status_failed, .decoded = IRhRdkRenderSession::Status::Failed},
    values::Row{.encoded = rhino_render_session_status_reusing, .decoded = IRhRdkRenderSession::Status::Reusing},
    values::Row{.encoded = rhino_render_session_status_disposed, .decoded = IRhRdkRenderSession::Status::Disposed},
    values::Row{.encoded = rhino_render_session_status_deleted, .decoded = IRhRdkRenderSession::Status::Deleted},
    values::Row{.encoded = rhino_render_session_status_waiting, .decoded = IRhRdkRenderSession::Status::Waiting}
};

constexpr auto session_orders = values::Correspondence{
    values::Row{.encoded = rhino_render_session_order_most_recent, .decoded = frs_most_recent}, values::Row{.encoded = rhino_render_session_order_oldest, .decoded = frs_oldest}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

auto host_session(const rhino_uuid& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return values::require_main_thread().and_then([&id] { return session_of(id); });
}

auto kept(std::optional<IRhRdkRenderSession&> found, auto matches) -> std::optional<IRhRdkRenderSession&> { return found && matches(*found) ? found : std::nullopt; }

auto frame_session(IRhinoSdkRenderFrame* const frame) -> std::optional<IRhRdkRenderSession&> {
    return values::borrowed(dynamic_cast<IRhinoSdkRenderFrameEx*>(frame)).and_then([](IRhinoSdkRenderFrameEx& held) static { return values::borrowed(held.RenderSession()); });
}

auto shown_sessions(const CRhinoDoc& document, auto matches) {
    return IRhinoSdkRenderFrame::RenderFrames(document) | std::views::transform(frame_session) | std::views::join | std::views::filter(std::move(matches));
}

auto unique_session(const CRhinoDoc& document, auto matches) -> std::optional<IRhRdkRenderSession&> {
    auto shown = shown_sessions(document, std::move(matches));
    auto first = shown.begin();
    return first == shown.end() ? std::nullopt : kept(*first, [&](const IRhRdkRenderSession& candidate) {
        return std::ranges::all_of(std::move(first), shown.end(), [id = candidate.RenderSessionId()](const ON_UUID& other) { return other == id; }, &IRhRdkRenderSession::RenderSessionId);
    });
}

constexpr auto session_flags(unsigned int order, bool quiescent, bool initializing) noexcept -> unsigned int {
    return order | (quiescent ? frs_quiescent_ok : 0U) | (initializing ? frs_initializing_ok : 0U);
}

auto renderer_session(const ON_UUID& renderer, unsigned int document, unsigned int flags) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    const auto related = [document](const IRhRdkRenderSession& held) { return document == 0U || held.RhinoDocSerialNumber() == document; };
    const auto eligible = [&](const IRhRdkRenderSession& held) {
        using enum IRhRdkRenderSession::Status;
        const auto phase = held.GetStatus();
        return held.RenderEngineId() == renderer && related(held) && phase != Disposed && phase != Deleted && (phase != Quiescent || (flags & frs_quiescent_ok) != 0U)
               && (phase != Initializing || (flags & frs_initializing_ok) != 0U);
    };
    const auto shown = [&] {
        return values::borrowed(document == 0U ? nullptr : CRhinoDoc::FromRuntimeSerialNumber(document)).and_then([&](const CRhinoDoc& doc) {
            const auto top = (flags & frs_most_recent) != 0U ? frame_session(IRhinoSdkRenderFrame::TopRenderFrame(doc)) : std::nullopt;
            return kept(top, eligible).or_else([&] { return unique_session(doc, eligible); });
        });
    };
    return require_rdk(values::Rhino_error::missing).and_then([&] {
        return values::present(kept(values::borrowed(RhRdkFindRenderSession(renderer, flags)), eligible).or_else(shown), values::Rhino_error::missing);
    });
}

auto playback(const IRhRdkRenderSession& session, IRhRdkRenderSession::Status status, auto operate) -> bool {
    using enum IRhRdkRenderSession::Status;
    const auto apply = [&](auto& renderer) { return renderer.SupportsPause() && std::invoke(operate, renderer); };
    return (status == Rendering || status == Paused)
           && values::borrowed(session.AsyncRenderContext()).transform(apply).or_else([&] { return values::borrowed(session.SdkRender()).transform(apply); }).value_or(false);
}

// --- [STARTS]

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    return ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : values::require(CRhinoPlugIn::LoadPlugIn(id, true, false) >= 0, values::Rhino_error::declined)
                                  .and_then([&] { return values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing); })
                                  .and_then([](const CRhinoPlugInRecord& record) static { return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::unsupported); });
}

auto start(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& asked) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    constexpr int minimum{16};
    const auto [left, top, width, height] = asked.area;
    CRhinoCommandContext context{doc};
    context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
    return asked.view == 0U
               ? values::require(left == 0 && top == 0 && width == 0 && height == 0 && output == rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
                     return renderer.Render(context, asked.preview);
                 })
               : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                     return values::all(values::require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                         values::require(fits(asked.area, view.ActiveViewport().VP().ScreenPortSize(), minimum), values::Rhino_error::out_of_range))
                         .transform([&] {
                             RECT rectangle{.left = left, .top = top, .right = left + width, .bottom = top + height};
                             return renderer.RenderWindow(context, asked.preview, &view, &rectangle, output == rhino_render_region_output_viewport, output == rhino_render_region_output_enlarged);
                         });
                 });
}

auto launched(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& request) -> std::expected<rhino_render_launch, values::Rhino_error> {
    constexpr auto flags = session_flags(frs_most_recent, true, true);
    const auto engine = renderer.PlugInID();
    const auto serial = doc.RuntimeSerialNumber();
    const auto matches = [&](const IRhRdkRenderSession& candidate) { return candidate.RhinoDocSerialNumber() == serial && candidate.RenderEngineId() == engine; };
    const auto latest = [&] { return values::borrowed(RhRdkFindRenderSession(engine, flags)); };
    auto before = shown_sessions(doc, matches) | std::views::transform(&IRhRdkRenderSession::RenderSessionId) | std::ranges::to<std::vector>();
    before.append_range(latest().transform(&IRhRdkRenderSession::RenderSessionId));
    return start(renderer, doc, output, request).transform([&](CRhinoCommand::result code) {
        const auto eligible = [&](const IRhRdkRenderSession& candidate) { return matches(candidate) && !std::ranges::contains(before, candidate.RenderSessionId()); };
        const auto found = [&] {
            return kept(latest(), eligible).or_else([&] {
                return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).and_then([&](const CRhinoDoc& related) { return unique_session(related, eligible); });
            });
        };
        const auto id = code == CRhinoCommand::success ? found().transform(&IRhRdkRenderSession::RenderSessionId).value_or(ON_nil_uuid) : ON_nil_uuid;
        return rhino_render_launch{.session = std::bit_cast<rhino_uuid>(id), .command_result = static_cast<std::uint32_t>(code)};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [STARTS]

extern "C" rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [document](const rhino_render_request& asked) {
            return values::require_main_thread().and_then([] static { return require_rdk(values::Rhino_error::missing); }).and_then([&] {
                return values::build_from(
                    std::bind_back(launched, std::cref(asked)), renderer_of(std::bit_cast<ON_UUID>(asked.renderer)), values::document_of(document), values::enumerator_of(asked.output));
            });
        },
        values::borrowed(request));
}

// --- [SESSIONS]

extern "C" rhino_status rhino_render_session_read(const rhino_render_session_request* request, rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rhino_render_session_request& asked) static {
            return session_orders.decode(asked.order)
                .and_then([&](auto order) {
                    const auto flags = session_flags(order, asked.quiescent, asked.initializing);
                    return values::require_main_thread().and_then([&] { return asked.by_renderer ? renderer_session(std::bit_cast<ON_UUID>(asked.id), asked.document, flags) : session_of(asked.id); });
                })
                .and_then([&](const IRhRdkRenderSession& held) {
                    const auto current = held.GetStatus();
                    return values::require(asked.document == 0U || held.RhinoDocSerialNumber() == asked.document, values::Rhino_error::missing)
                        .and_then([&] { return values::present(session_statuses.encode(current), values::Rhino_error::unsupported); })
                        .transform([&](rhino_render_session_status status) {
                            return rhino_render_session{
                                .id = std::bit_cast<rhino_uuid>(held.RenderSessionId()),
                                .renderer = std::bit_cast<rhino_uuid>(held.RenderEngineId()),
                                .document = held.RhinoDocSerialNumber(),
                                .status = status,
                                .elapsed_seconds = held.ElapsedSeconds(),
                                .valuable = held.IsLastRenderingValuable(),
                                .canceled = held.WasCanceled(),
                                .can_pause = playback(held, current, [](const auto&) static { return true; }),
                                .reserved = {}
                            };
                        });
                });
        },
        values::borrowed(request));
}

extern "C" rhino_status rhino_render_session_pause(rhino_uuid id, bool paused) noexcept {
    return values::boundary([&id, paused] {
        return host_session(id).and_then([&id, paused](IRhRdkRenderSession& session) {
            using enum IRhRdkRenderSession::Status;
            const auto current = session.GetStatus();
            const auto target = paused ? Paused : Rendering;
            const auto toggle = [paused]<typename Renderer>(Renderer& renderer) { std::invoke(paused ? &Renderer::PauseRendering : &Renderer::ResumeRendering, renderer); };
            const auto transition = [current, target](IRhRdkRenderSession::Status actual) { return actual == current ? std::optional{target} : std::nullopt; };
            const values::Overloaded synchronize{
                [&](IRhRdkAsyncRenderContext& renderer) {
                    toggle(renderer);
                    return true;
                },
                [&](CRhRdkSdkRender& renderer) {
                    toggle(renderer);
                    return session_of(id)
                        .transform([&](IRhRdkRenderSession& live) { std::ranges::for_each(transition(live.GetStatus()), std::bind_front(&IRhRdkRenderSession::SetStatus, std::ref(live))); })
                        .has_value();
                }
            };
            return values::require(current == target || playback(session, current, synchronize), values::Rhino_error::declined);
        });
    });
}

extern "C" rhino_status rhino_render_session_stop(rhino_uuid id) noexcept {
    return values::boundary([&id] { return host_session(id).transform([](IRhRdkRenderSession& held) static { held.StopRendering(); }); });
}

extern "C" rhino_status rhino_render_session_close(rhino_uuid id) noexcept {
    return values::boundary([&id] {
        return host_session(id).and_then([&id](const IRhRdkRenderSession& held) {
            const auto identified = [session = std::bit_cast<ON_UUID>(id)](const auto& candidate) { return candidate.RenderSessionId() == session; };
            const auto close_frame = [&] {
                return values::document_of(held.RhinoDocSerialNumber()).and_then([&identified](const CRhinoDoc& doc) {
                    const auto frames = IRhinoSdkRenderFrame::RenderFrames(doc);
                    const auto shown = std::span{frames};
                    const auto match = std::ranges::find_if(shown, [&identified](IRhinoSdkRenderFrame* frame) { return kept(frame_session(frame), identified).has_value(); });
                    return values::require(match != shown.end(), values::Rhino_error::unsupported).and_then([&] { return values::require((*match)->Destroy(), values::Rhino_error::declined); });
                });
            };
            const auto render = values::borrowed(held.SdkRender());
            return render && identified(*render) ? values::require(render->CloseWindow(), values::Rhino_error::declined) : close_frame();
        });
    });
}

}
