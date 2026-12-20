#include <RhRdkPlugIn.h>
#include <RhRdkSdkRender.h>
#include <RhinoSdkRenderFrame.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/render/holds.hpp"
#include "rhino/render/windows.h"
#include "rhino/render/windows.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto session_orders = values::Correspondence{
    values::Row{.encoded = rhino_render_session_order_most_recent, .decoded = frs_most_recent}, values::Row{.encoded = rhino_render_session_order_oldest, .decoded = frs_oldest}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Session_filter {
    std::optional<ON_UUID> renderer;
    std::uint32_t document;
    bool quiescent;
    bool initializing;

    auto operator()(const IRhRdkRenderSession& session) const -> bool {
        using enum IRhRdkRenderSession::Status;
        const auto state = session.GetStatus();
        return (document == 0U || session.RhinoDocSerialNumber() == document) && (!renderer || session.RenderEngineId() == *renderer) && state != Disposed && state != Deleted
               && (state != Quiescent || quiescent) && (state != Initializing || initializing);
    }

    auto ordered(unsigned int order) const -> std::optional<IRhRdkRenderSession&> {
        const auto flags = order | (quiescent ? frs_quiescent_ok : 0U) | (initializing ? frs_initializing_ok : 0U);
        return renderer.and_then([&](const ON_UUID& id) {
            const auto found = values::borrowed(RhRdkFindRenderSession(id, flags));
            return found && (*this)(*found) ? found : std::nullopt;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

auto host_session(const rhino_uuid& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return values::require_main_thread().and_then([&id] { return session_of(id); });
}

auto frame_session(const IRhinoSdkRenderFrame& frame) -> std::optional<const IRhRdkRenderSession&> {
    return values::borrowed(dynamic_cast<const IRhinoSdkRenderFrameEx*>(&frame)).and_then([](const IRhinoSdkRenderFrameEx& held) static { return values::borrowed(held.RenderSession()); });
}

auto document_sessions(const CRhinoDoc& doc, const Session_filter& filter) -> ON_UuidList {
    ON_UuidList ids;
    const auto frames = IRhinoSdkRenderFrame::RenderFrames(doc);
    ids.Reserve(static_cast<std::size_t>(frames.Count()));
    const auto sessions = frames | std::views::transform([](auto frame) static { return values::borrowed(frame).and_then(frame_session); });
    auto matching = sessions | std::views::join | std::views::filter(filter);
    std::ranges::for_each(matching, [&ids](const IRhRdkRenderSession& session) { return ids.AddUuid(session.RenderSessionId()); });
    return ids;
}

auto session_ids(const ON_UuidList& ids [[clang::lifetimebound]]) { return values::elements_of(ids.Array(), static_cast<std::size_t>(ids.Count())); }

auto renderer_session(const Session_filter& filter, unsigned int order) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([&] {
        const auto ordered = [&] { return values::present(filter.ordered(order), values::Rhino_error::missing); };
        return filter.document == 0U ? ordered() : values::document_of(filter.document).and_then([&](const CRhinoDoc& doc) {
            return ordered().or_else([&](values::Rhino_error refusal) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
                const auto ids = document_sessions(doc, filter);
                const auto opposite = filter.ordered(order == frs_oldest ? frs_most_recent : frs_oldest);
                return session_ids(ids).and_then([&](std::span<const ON_UUID> visible) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
                    auto candidates = visible | std::views::filter([&](const ON_UUID& id) {
                        return visible.size() != 2UZ || !opposite || id != opposite->RenderSessionId();
                    });
                    const auto first = candidates.begin();
                    return first == candidates.end() ? std::unexpected{refusal}
                           : std::ranges::next(first) == candidates.end() ? session_of(std::bit_cast<rhino_uuid>(*first))
                                                                         : std::unexpected{values::Rhino_error::unsupported};
                });
            });
        });
    });
}

auto playback(const IRhRdkRenderSession& session, IRhRdkRenderSession::Status status, auto operate) -> bool {
    using enum IRhRdkRenderSession::Status;
    const auto apply = [&](auto& renderer) { return renderer.SupportsPause() && std::invoke(operate, renderer); };
    return (status == Rendering || status == Paused)
           && values::borrowed(session.AsyncRenderContext()).transform(apply).or_else([&] { return values::borrowed(session.SdkRender()).transform(apply); }).value_or(false);
}

auto read_session(const IRhRdkRenderSession& session) -> std::expected<rhino_render_session, values::Rhino_error> {
    const auto state = session.GetStatus();
    return encoded<rhino_render_session_status>(state).transform([&](rhino_render_session_status status) {
        return rhino_render_session{
            .id = std::bit_cast<rhino_uuid>(session.RenderSessionId()),
            .renderer = std::bit_cast<rhino_uuid>(session.RenderEngineId()),
            .document = session.RhinoDocSerialNumber(),
            .status = status,
            .elapsed_seconds = session.ElapsedSeconds(),
            .valuable = session.IsLastRenderingValuable(),
            .canceled = session.WasCanceled(),
            .can_pause = playback(session, state, [](const auto&) static { return true; }),
            .reserved = {}
        };
    });
}

// --- [STARTS]

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    const auto load = [&](values::Rhino_error) {
        return values::require(CRhinoPlugIn::LoadPlugIn(id, true, false) >= 0, values::Rhino_error::declined).and_then([&] {
            return values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing);
        });
    };
    return ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing).or_else(load).and_then([](const CRhinoPlugInRecord& record) static {
                                  return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::unsupported);
                              });
}

auto start(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& asked) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    const auto [left, top, width, height] = asked.area;
    CRhinoCommandContext context{doc};
    context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
    return asked.view == 0U
               ? values::require(left == 0 && top == 0 && width == 0 && height == 0 && output == rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
                     return renderer.Render(context, asked.preview);
                 })
               : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                     return values::all(values::require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                         values::require(fits(asked.area, view.ActiveViewport().VP().ScreenPortSize()), values::Rhino_error::out_of_range))
                         .transform([&] {
                             RECT rectangle{.left = left, .top = top, .right = left + width, .bottom = top + height};
                             return renderer.RenderWindow(context, asked.preview, &view, &rectangle, output == rhino_render_region_output_viewport, output == rhino_render_region_output_enlarged);
                         });
                 });
}

auto launched(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& request) -> std::expected<rhino_render_launch, values::Rhino_error> {
    const auto serial = doc.RuntimeSerialNumber();
    const Session_filter filter{.renderer = renderer.PlugInID(), .document = serial, .quiescent = true, .initializing = true};
    const auto candidates = [&](const CRhinoDoc& document) {
        auto ids = document_sessions(document, filter);
        std::ranges::for_each(filter.ordered(frs_most_recent), [&ids](const IRhRdkRenderSession& session) { return ids.AddUuid(session.RenderSessionId()); });
        return ids;
    };
    const auto before = candidates(doc);
    return start(renderer, doc, output, request).transform([&](CRhinoCommand::result code) {
        const auto identify = [&](const CRhinoDoc& related) {
            const auto after = candidates(related);
            return session_ids(after)
                .transform([&](std::span<const ON_UUID> ids) {
                    auto fresh = ids | std::views::filter([&](const ON_UUID& id) { return !before.FindUuid(id); });
                    const auto first = fresh.begin();
                    return first != fresh.end() && std::ranges::next(first) == fresh.end() ? *first : ON_nil_uuid;
                })
                .value_or(ON_nil_uuid);
        };
        const auto reference = code == CRhinoCommand::success ? values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)) : std::nullopt;
        const auto id = reference.transform(identify).value_or(ON_nil_uuid);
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
                const auto output = values::enumerator_of(asked.output);
                return values::all(values::document_of(document), output).and_then([&] { return renderer_of(std::bit_cast<ON_UUID>(asked.renderer)); }).and_then([&](CRhinoRenderPlugIn& renderer) {
                    return values::document_of(document).and_then([&](CRhinoDoc& doc) { return launched(renderer, doc, *output, asked); });
                });
            });
        },
        values::borrowed(request));
}

// --- [SESSIONS]

extern "C" rhino_status rhino_render_session_read(const rhino_render_session_request* request, rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rhino_render_session_request& asked) static {
            return values::require_main_thread().and_then([&] {
                const auto found = asked.by_renderer ? session_orders.decode(asked.order).and_then([&](auto order) {
                    return renderer_session({.renderer = std::bit_cast<ON_UUID>(asked.id), .document = asked.document, .quiescent = asked.quiescent, .initializing = asked.initializing}, order);
                })
                                                     : session_of(asked.id);
                return found.and_then([&](const IRhRdkRenderSession& held) {
                    return values::require(asked.document == 0U || held.RhinoDocSerialNumber() == asked.document, values::Rhino_error::missing).and_then([&] { return read_session(held); });
                });
            });
        },
        values::borrowed(request));
}

extern "C" rhino_status rhino_render_sessions_read(uint32_t document, rhino_uuid renderer, bool quiescent, bool initializing, rhino_rows sessions) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([] static { return require_rdk(values::Rhino_error::missing); })
                .and_then([&] { return values::document_of(document); })
                .and_then([&](const CRhinoDoc& doc) {
                    const auto engine = std::bit_cast<ON_UUID>(renderer);
                    const auto ids =
                        document_sessions(doc, {.renderer = ON_UuidIsNil(engine) ? std::nullopt : std::optional{engine}, .document = document, .quiescent = quiescent, .initializing = initializing});
                    return session_ids(ids)
                        .and_then([](std::span<const ON_UUID> visible) static {
                            return values::traverse(visible, [](const ON_UUID& id) static { return session_of(std::bit_cast<rhino_uuid>(id)).and_then(read_session); });
                        })
                        .transform([&](const auto& rows) { values::deliver(receiver, rows); });
                });
        },
        values::receiver_of(sessions));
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
                    const auto match = std::ranges::find_if(frames, [&identified](auto frame) { return values::borrowed(frame).and_then(frame_session).transform(identified).value_or(false); });
                    return values::present(match == frames.end() ? nullptr : *match, values::Rhino_error::unsupported)
                        .and_then([](IRhinoSdkRenderFrame& frame) static { return values::require(frame.Destroy(), values::Rhino_error::declined); });
                });
            };
            const auto render = values::borrowed(held.SdkRender());
            return render && identified(*render) ? values::require(render->CloseWindow(), values::Rhino_error::declined) : close_frame();
        });
    });
}

}
