#include "sessions.h"

#include <RhRdkPlugIn.h>
#include <RhRdkSdkRender.h>
#include <RhinoSdkRenderFrame.h>
#include <boost/scope/unique_resource.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"
#include "rhino/views.h"
#include "sessions.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::render {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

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
            const auto found = borrowed(RhRdkFindRenderSession(id, flags));
            return found && (*this)(*found) ? found : std::nullopt;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_session(const IRhinoSdkRenderFrame& frame) -> std::optional<const IRhRdkRenderSession&> {
    return borrowed(dynamic_cast<const IRhinoSdkRenderFrameEx*>(&frame)).and_then([](const IRhinoSdkRenderFrameEx& held) static { return borrowed(held.RenderSession()); });
}

auto document_sessions(const CRhinoDoc& doc, const Session_filter& filter) -> ON_UuidList {
    ON_UuidList ids;
    const auto frames = IRhinoSdkRenderFrame::RenderFrames(doc);
    ids.Reserve(static_cast<std::size_t>(frames.Count()));
    const auto sessions = frames | std::views::transform([](auto frame) static { return borrowed(frame).and_then(frame_session); });
    auto matching = sessions | std::views::join | std::views::filter(filter);
    std::ranges::for_each(matching, [&ids](const IRhRdkRenderSession& session) { return ids.AddUuid(session.RenderSessionId()); });
    return ids;
}

auto session_ids(const ON_UuidList& ids [[clang::lifetimebound]]) { return values::elements_of(ids.Array(), static_cast<std::size_t>(ids.Count())); }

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
        const auto reference = code == CRhinoCommand::success ? borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)) : std::nullopt;
        const auto id = reference.transform(identify).value_or(ON_nil_uuid);
        return rhino_render_launch{.session = std::bit_cast<rhino_uuid>(id), .command_result = static_cast<std::uint32_t>(code)};
    });
}

}

extern "C" rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result) noexcept {
    return values::boundary(
        borrowed(result),
        [document](const rhino_render_request& asked) {
            return values::require_main_thread().and_then([] static { return require_rdk(values::Rhino_error::missing); }).and_then([&] {
                const auto output = values::enumerator_of(asked.output);
                return values::all(values::document_of(document), output).and_then([&] { return renderer_of(std::bit_cast<ON_UUID>(asked.renderer)); }).and_then([&](CRhinoRenderPlugIn& renderer) {
                    return values::document_of(document).and_then([&](CRhinoDoc& doc) { return launched(renderer, doc, *output, asked); });
                });
            });
        },
        borrowed(request));
}

// --- [SESSIONS]

namespace {

auto playback(const IRhRdkRenderSession& session, IRhRdkRenderSession::Status status, auto operate) -> bool {
    using enum IRhRdkRenderSession::Status;
    const auto apply = [&](auto& renderer) { return renderer.SupportsPause() && std::invoke(operate, renderer); };
    return (status == Rendering || status == Paused) && borrowed(session.AsyncRenderContext()).transform(apply).or_else([&] { return borrowed(session.SdkRender()).transform(apply); }).value_or(false);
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
            .newest = false,
            .oldest = false,
            .reserved = {}
        };
    });
}

auto listed_sessions(const Session_filter& filter) -> std::expected<std::vector<rhino_render_session>, values::Rhino_error> {
    const auto identify = [](const IRhRdkRenderSession& session) static { return session.RenderSessionId(); };
    const auto newest = filter.ordered(frs_most_recent).transform(identify);
    const auto oldest = filter.ordered(frs_oldest).transform(identify);
    const auto read = [&](const ON_UUID& id) {
        return session_of(std::bit_cast<rhino_uuid>(id)).and_then(read_session).transform([&](rhino_render_session row) {
            row.newest = newest == id;
            row.oldest = oldest == id;
            return row;
        });
    };
    const auto visible = filter.document == 0U ? values::require(filter.renderer.has_value(), values::Rhino_error::invalid).transform([] static { return ON_UuidList{}; })
                                               : values::document_of(filter.document).transform([&filter](const CRhinoDoc& doc) { return document_sessions(doc, filter); });
    return visible.and_then([&](ON_UuidList ids) {
        std::ranges::for_each(std::array{newest, oldest} | std::views::join, [&ids](const ON_UUID& id) { return ids.AddUuid(id); });
        return session_ids(ids).and_then([&read](std::span<const ON_UUID> found) { return traverse(found, read); });
    });
}

auto matching_sessions(const rhino_render_session_request& asked) -> std::expected<std::vector<rhino_render_session>, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(asked.id);
    const auto engine = std::bit_cast<ON_UUID>(asked.renderer);
    return ON_UuidIsNil(id)
               ? listed_sessions(
                     {.renderer = ON_UuidIsNil(engine) ? std::nullopt : std::optional{engine}, .document = asked.document, .quiescent = asked.quiescent, .initializing = asked.initializing})
               : traverse(borrowed(RhRdkFindRenderSession(id)), read_session);
}

auto set_paused(const rhino_uuid& id, const IRhRdkRenderSession& session, bool paused) -> std::expected<void, values::Rhino_error> {
    using enum IRhRdkRenderSession::Status;
    const auto current = session.GetStatus();
    const auto target = paused ? Paused : Rendering;
    const auto toggle = [paused]<typename Renderer>(Renderer& renderer) { std::invoke(paused ? &Renderer::PauseRendering : &Renderer::ResumeRendering, renderer); };
    const auto transition = [current, target](IRhRdkRenderSession::Status actual) { return actual == current ? std::optional{target} : std::nullopt; };
    const Overloaded synchronize{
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
}

auto close_session(const rhino_uuid& id, const IRhRdkRenderSession& held) -> std::expected<void, values::Rhino_error> {
    const auto identified = [session = std::bit_cast<ON_UUID>(id)](const auto& candidate) { return candidate.RenderSessionId() == session; };
    const auto close_frame = [&] {
        return values::document_of(held.RhinoDocSerialNumber()).and_then([&identified](const CRhinoDoc& doc) {
            const auto frames = IRhinoSdkRenderFrame::RenderFrames(doc);
            const auto match = std::ranges::find_if(frames, [&identified](auto frame) { return borrowed(frame).and_then(frame_session).transform(identified).value_or(false); });
            return values::require(match == frames.end() || (*match)->Destroy(), values::Rhino_error::declined);
        });
    };
    const auto render = borrowed(held.SdkRender());
    return render && identified(*render) ? values::require(render->CloseWindow(), values::Rhino_error::declined) : close_frame();
}

auto finish(IRhRdkRenderSession& session, IRhRdkRenderWindow::RenderResult result) -> std::expected<void, values::Rhino_error> {
    return values::build_from([&] { session.RenderWindow().EndAsyncRender(result); });
}

auto control(const rhino_uuid& id, IRhRdkRenderSession& session, rhino_render_session_command command) -> std::expected<void, values::Rhino_error> {
    switch (command) {
    case rhino_render_session_command_pause:
        return set_paused(id, session, true);
    case rhino_render_session_command_resume:
        return set_paused(id, session, false);
    case rhino_render_session_command_stop:
        return values::build_from([&session] { session.StopRendering(); });
    case rhino_render_session_command_close:
        return close_session(id, session);
    case rhino_render_session_command_complete:
        return finish(session, IRhRdkRenderWindow::RenderResult::Completed);
    case rhino_render_session_command_cancel:
        session.SetWasCanceled();
        return finish(session, IRhRdkRenderWindow::RenderResult::Completed);
    case rhino_render_session_command_fail:
        return finish(session, IRhRdkRenderWindow::RenderResult::Failed);
    case rhino_render_session_command_dispose:
        return values::build_from([&session] { session.Dispose(); });
    }
    __builtin_verbose_trap("rhino", "session command outside its enumeration");
}

}

extern "C" rhino_status rhino_render_sessions_read(const rhino_render_session_request* request, rhino_rows sessions) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const rhino_render_session_request& asked) static {
            return values::require_main_thread()
                .and_then([] static { return require_rdk(values::Rhino_error::missing); })
                .and_then([&asked] { return matching_sessions(asked); })
                .transform([&receiver](const auto& rows) { values::deliver(receiver, rows); });
        },
        values::receiver_of(sessions),
        borrowed(request));
}

extern "C" rhino_status rhino_render_session_control(rhino_uuid id, rhino_render_session_command command) noexcept {
    return values::boundary([id, command] {
        const auto run = [id](rhino_render_session_command known) { return session_of(id).and_then([&](IRhRdkRenderSession& session) { return control(id, session, known); }); };
        const auto dispose = [run] { return run(rhino_render_session_command_dispose); };
        return values::enumerator_of(command).and_then([&](rhino_render_session_command known) {
            const bool ends = known >= rhino_render_session_command_complete && known <= rhino_render_session_command_fail;
            const bool disposes_later = known == rhino_render_session_command_dispose && !values::on_main_thread();
            return disposes_later ? values::build_from([&] { values::post(dispose); })
                                  : values::require(ends || values::on_main_thread(), values::Rhino_error::declined).and_then([&] { return run(known); });
        });
    });
}

// --- [WINDOWS]

namespace {

auto window_of(rhino_uuid session) -> std::expected<std::reference_wrapper<IRhRdkRenderWindow>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([session] { return values::present(RhRdkFindRenderWindow(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing); });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held =
        std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static noexcept { values::contain([opened] { opened->Close(); }); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

}

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::declined)
        .and_then([&] { return values::present(RhRdkNewRenderSession(document, engine), values::Rhino_error::declined); })
        .and_then([&](IRhRdkRenderSession& opened) {
            boost::scope::unique_resource owned{opened.RenderSessionId(), Dispose_session{}};
            auto& window = opened.RenderWindow();
            window.SetView(camera);
            return values::require(window.SetSize(size), values::Rhino_error::declined).transform([&] { return std::move(owned); });
        });
}

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Viewport& viewport, ON_FocalBlurModes blur) {
            ON_3dmView view;
            view.m_vp = viewport;
            view.SetFocalBlurMode(blur);
            view.SetFocalBlurDistance(given.blur_distance);
            view.SetFocalBlurAperture(given.blur_aperture);
            view.SetFocalBlurJitter(given.blur_jitter);
            view.SetFocalBlurSampleCount(given.blur_samples);
            return view;
        },
        values::present(given.viewport, values::Rhino_error::invalid),
        values::enumerator_of(static_cast<ON_FocalBlurModes>(given.blur)));
}

extern "C" rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session) noexcept {
    return values::boundary(
        borrowed(session),
        [=](const rhino_render_view& given) {
            return values::all(values::require_main_thread(), values::require(width > 0 && height > 0, values::Rhino_error::out_of_range)).and_then([&] {
                return values::build_from(
                    [&](const CRhinoDoc& doc, const ON_3dmView& camera) {
                        return open_session(doc, ON_nil_uuid, camera, {width, height}).transform([](auto owned) static {
                            const auto id = owned.get();
                            owned.release();
                            return std::bit_cast<rhino_uuid>(id);
                        });
                    },
                    values::document_of(document),
                    view_of(given));
            });
        },
        borrowed(view));
}

extern "C" rhino_status rhino_render_window_read(rhino_uuid session, rhino_render_window* window) noexcept {
    return values::boundary(
        [&session](rhino_render_window& target) {
            return window_of(session).and_then([&](const IRhRdkRenderWindow& shown) {
                target.shown_channel = std::bit_cast<rhino_uuid>(shown.ShowingChannel());
                return target.view.viewport == nullptr ? values::all() : read_camera(shown.View(), *target.view.viewport, target.view);
            });
        },
        borrowed(window));
}

extern "C" rhino_status rhino_render_window_channel_set(rhino_uuid session, const rhino_render_channel* channel) noexcept {
    return values::boundary(
        [&session](const rhino_render_channel& stated) {
            const auto id = std::bit_cast<ON_UUID>(stated.id);
            return values::require(!ON_UuidIsNil(id) || stated.pixel_size == 0U, values::Rhino_error::invalid).and_then([&] { return window_of(session); }).and_then([&](IRhRdkRenderWindow& window) {
                const auto matches = [&](const IRhRdkRenderWindow::IChannelEx& held) { return values::require(held.PixelSize() == stated.pixel_size, values::Rhino_error::mismatched); };
                const auto add = [&] {
                    return (window.IsChannelAvailable(id) ? use_channel(window, id, matches) : values::require(window.AddChannel(id, stated.pixel_size), values::Rhino_error::declined)).and_then([&] {
                        return values::require(window.PreAllocateChannel(id), values::Rhino_error::declined);
                    });
                };
                return (stated.pixel_size != 0U ? add() : values::all()).and_then([&] { return values::require(!stated.shows || window.ShowChannel(id), values::Rhino_error::declined); });
            });
        },
        borrowed(channel));
}

extern "C" rhino_status rhino_render_window_save(rhino_uuid session, const rhino_render_file* file, rhino_render_file_result* result) noexcept {
    return values::boundary(
        borrowed(result),
        [session](const rhino_render_file& target) {
            return values::terminated_text(target.filename).and_then([&](const ON_wString& path) {
                return values::require(!path.IsEmpty(), values::Rhino_error::invalid).and_then([session] { return window_of(session); }).and_then([&](const IRhRdkRenderWindow& window) {
                    return target.frame_buffer ? encoded<rhino_render_file_result>(window.WriteFrameBufferFile(path.Array()))
                                               : encoded<rhino_render_file_result>(window.SaveRenderImageAs(path.Array(), std::bit_cast<ON_UUID>(target.renderer), target.saves_alpha));
                });
            });
        },
        borrowed(file));
}

// --- [CHANNELS]

namespace {

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    const auto among = [&channel](const auto&... ids) { return ((channel == ids) || ...); };
    return among(IRhRdkRenderWindow::chanRGBA,
               IRhRdkRenderWindow::chanWireframeRGBA,
               IRhRdkRenderWindow::chanWireframePointsRGBA,
               IRhRdkRenderWindow::chanWireframeIsocurvesRGBA,
               IRhRdkRenderWindow::chanWireframeCurvesRGBA,
               IRhRdkRenderWindow::chanWireframeAnnotationsRGBA)
               ? ComponentOrder::RGBA
           : among(IRhRdkRenderWindow::chanRGB, IRhRdkRenderWindow::chanAlbedoRGB, IRhRdkRenderWindow::chanNormalXYZ) ? ComponentOrder::RGB
                                                                                                                      : ComponentOrder::Irrelevant;
}

auto layout(const rhino_pixels& block, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error> {
    return values::all(
        values::require(block.pixel_size == pixel_size && pixel_size != 0U, values::Rhino_error::mismatched), values::require(fits(block.region, extent), values::Rhino_error::out_of_range))
        .and_then([&] {
            const auto row = static_cast<std::size_t>(block.region.width) * pixel_size;
            const auto stride = block.stride == 0UZ ? row : block.stride;
            std::size_t prefix{};
            const auto prior_rows = static_cast<std::size_t>(block.region.height - 1);
            return values::require(stride >= row && row <= block.length && !ckd_mul(&prefix, prior_rows, stride) && prefix <= block.length - row, values::Rhino_error::out_of_range).and_then([stride] {
                return values::bounded_count<int>(stride);
            });
        });
}

auto transfer_pixels(values::One_of<IRhRdkRenderWindow::IChannelEx> auto& channel, const rhino_pixels& block, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return layout(block, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) {
        const auto order = pixel_order(channel.Id());
        const auto exchange = Overloaded{
            [](const IRhRdkRenderWindow::IChannelEx& source, auto... destination) static { return source.GetValueRect(destination...); },
            [](IRhRdkRenderWindow::IChannelEx& target, auto... source) static { return target.SetValueRect(source...); }
        };
        const auto [x, y, width, height] = block.region;
        const auto transfer = [&](int top, int rows, int offset) {
            const auto data = pixels.subspan(static_cast<std::size_t>(offset) * static_cast<std::size_t>(stride));
            return values::require(exchange(channel, x, top, width, rows, stride, order, data.data()), values::Rhino_error::declined);
        };
        return block.bottom_up ? each(std::views::indices(height), [&](int row) { return transfer(y + row, 1, height - row - 1); }) : transfer(y, height, 0);
    });
}

template <values::One_of<IRhRdkRenderWindow::IChannelEx> Channel>
auto transfer_channel(const rhino_channel_source& from, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<std::uint8_t*>(block.data), block.length).and_then([&](std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
        const auto transfer = [&](Channel& channel) { return transfer_pixels(channel, block, pixels); };
        switch (from.kind) {
        case rhino_channel_source_kind_window:
            return window_of(from.session).and_then([&](IRhRdkRenderWindow& window) { return use_channel(window, std::bit_cast<ON_UUID>(from.channel), transfer); });
        case rhino_channel_source_kind_channel:
            return values::present(
                dynamic_cast<Channel*>(static_cast<IRhRdkRenderWindow::IChannel*>(from.source)), from.source == nullptr ? values::Rhino_error::invalid : values::Rhino_error::mismatched)
                .and_then(transfer);
        case rhino_channel_source_kind_effect:
            return values::present(static_cast<IRhRdkPostEffectPipeline::IChannel*>(from.source), values::Rhino_error::invalid)
                .and_then([](IRhRdkPostEffectPipeline::IChannel& held) static { return values::present(std::forward_like<Channel&>(held).CPU(), values::Rhino_error::unsupported); })
                .and_then(transfer);
        }
        return std::unexpected{values::Rhino_error::invalid};
    });
}

}

auto read_channel(IRhRdkRenderWindow& window, const ON_UUID& channel, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<std::uint8_t*>(block.data), block.length).and_then([&](std::span<std::uint8_t> pixels) {
        return use_channel(window, channel, [&](const IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, block, pixels); });
    });
}

extern "C" rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<const IRhRdkRenderWindow::IChannelEx>, borrowed(source), borrowed(pixels));
}

extern "C" rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<IRhRdkRenderWindow::IChannelEx>, borrowed(source), borrowed(pixels));
}

// --- [EFFECTS]

namespace {

auto each_parameter(const ON_XMLParameters& parameters, auto use) -> std::expected<void, values::Rhino_error> {
    const ON_XMLParameters::CIterator entries{parameters};
    ON_wString name;
    ON_XMLVariant value;
    std::expected<void, values::Rhino_error> outcome;
    while (outcome && entries.Next(name, value)) {
        outcome = use(name, value);
    }
    return outcome;
}

auto restore_parameters(ON_PostEffect& current, const ON_PostEffect& prior, const ON_PostEffect& applied) -> std::expected<void, values::Rhino_error> {
    ON_PostEffectParams live;
    ON_PostEffectParams before;
    ON_PostEffectParams written;
    return values::require(current.GetAllParameters(live) && prior.GetAllParameters(before) && applied.GetAllParameters(written), values::Rhino_error::declined).and_then([&] {
        const auto& live_parameters = live.AsXMLParameters();
        const auto& prior_parameters = before.AsXMLParameters();
        const auto& applied_parameters = written.AsXMLParameters();
        const auto parameter = [](const ON_XMLParameters& parameters, const ON_wString& name) static -> std::optional<ON_XMLVariant> {
            ON_XMLVariant value;
            return parameters.GetParam(name.Array(), value) ? std::optional{value} : std::nullopt;
        };
        const auto equal = [](const std::optional<ON_XMLVariant>& left, const std::optional<ON_XMLVariant>& right) static {
            return left && right ? left->Type() == right->Type() && left->Units() == right->Units()
                                       && (left->Type() == ON_XMLVariant::Types::Buffer ? ON_Buffer::Compare(left->GetBuffer(), right->GetBuffer()) == 0 : *left == *right)
                                 : !left && !right;
        };
        std::optional<ON_XMLNode> merged;
        const auto restore = [&](const ON_wString& name, const std::optional<ON_XMLVariant>& original, const std::optional<ON_XMLVariant>& replacement) -> std::expected<void, values::Rhino_error> {
            const auto edit = [&] {
                auto& node = merged ? *merged : merged.emplace(live_parameters.Node());
                return values::require(
                    original ? ON_XMLParameters{node}.SetParam(name.Array(), *original) != nullptr : node.RemoveChild(node.GetNamedChild(name.Array())), values::Rhino_error::declined);
            };
            return !equal(original, replacement) && equal(parameter(live_parameters, name), replacement) ? edit() : std::expected<void, values::Rhino_error>{};
        };
        return each_parameter(applied_parameters, [&](const ON_wString& name, const ON_XMLVariant& value) { return restore(name, parameter(prior_parameters, name), value); })
            .and_then([&] {
                return each_parameter(prior_parameters, [&](const ON_wString& name, const ON_XMLVariant& value) {
                    return parameter(applied_parameters, name) ? std::expected<void, values::Rhino_error>{} : restore(name, value, std::nullopt);
                });
            })
            .and_then([&] { return values::require(!merged || current.SetAllParameters(ON_PostEffectParams{*merged}), values::Rhino_error::declined); });
    });
}

static_assert(std::to_underlying(rhino_render_stage_flags_early) == IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_tone_mapping) == IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_late) == IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_gamma) == IRhRdkPostEffectPipeline::CreationFlags_DisableGamma);

static_assert(matching_flags<rhino_effect_histogram_flags, IRhRdkPostEffectPipeline::Histograms>);

auto run_effects(IRhRdkRenderWindow& window, const rhino_effect_run& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](IRhRdkPostEffectPipeline::ExecuteContexts context, std::span<std::uint8_t> pixels) {
            const auto [left, top, width, height] = output.region;
            const auto region = ON_4iRect{left, top, left + width, top + height};
            const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
            const auto disabled = flag_mask<rhino_render_stage_flags> & ~std::to_underlying(spec.stages);
            const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, std::bit_cast<ON_UUID>(spec.showing_channel), static_cast<int>(disabled))};
            return values::present(pipeline.get(), values::Rhino_error::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return values::require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                .and_then([&] { return values::present(pipeline->GetChannelForRead(std::bit_cast<ON_UUID>(spec.output_channel), 0U), values::Rhino_error::missing); })
                .and_then([](const IRhRdkPostEffectPipeline::IChannel& read) static { return values::present(read.CPU(), values::Rhino_error::unsupported); })
                .and_then([&](const IRhRdkRenderWindow::IChannelEx& read) { return transfer_pixels(read, output, pixels); });
        },
        values::all(values::flag_set_of(spec.stages), values::flag_set_of(spec.histograms), layout(output, window.Size(), output.pixel_size)).and_then([&] {
            return values::enumerator_of(static_cast<IRhRdkPostEffectPipeline::ExecuteContexts>(spec.context));
        }),
        values::elements_of(static_cast<std::uint8_t*>(output.data), output.length));
}

}

extern "C" rhino_status rhino_post_effect_parameter_write(ON_PostEffects* collection, const rhino_post_effect_parameter* parameter) noexcept {
    return values::boundary(
        [](ON_PostEffects& effects, const rhino_post_effect_parameter& stated) static {
            const auto id = std::bit_cast<ON_UUID>(stated.effect);
            const auto write = [&](rhino_post_effect_stage stage, const ON_wString& key, const ON_wString& text) {
                const auto type = static_cast<ON_PostEffect::Types>(stage);
                const ON_XMLVariant value{text.Array()};
                ON_PostEffectParams parameters;
                const auto update = [&](ON_PostEffect& effect) {
                    const auto insert = [&] { return effect.GetAllParameters(parameters) && parameters.SetParam(key, value) && effect.SetAllParameters(parameters); };
                    return values::require(effect.Type() == type, values::Rhino_error::mismatched).and_then([&] {
                        return values::require(effect.SetParameter(key, value) || insert(), values::Rhino_error::declined);
                    });
                };
                const auto create = [&] {
                    return values::terminated_text(stated.effect_name).and_then([&](const ON_wString& name) {
                        const bool named = parameters.SetParam(key, value);
                        return values::require(
                            named && effects.AddPostEffect(type, id, name, parameters, type != ON_PostEffect::Types::ToneMapping, stated.on, stated.shown), values::Rhino_error::declined);
                    });
                };
                const auto effect = borrowed(effects.PostEffectFromId(id));
                return effect ? update(*effect) : create();
            };
            return values::build_from(write, values::enumerator_of(stated.stage), values::terminated_text(stated.name), values::terminated_text(stated.value));
        },
        borrowed(collection),
        borrowed(parameter));
}

extern "C" rhino_status rhino_post_effect_parameters_restore(ON_PostEffects* current, const ON_PostEffects* prior, const ON_PostEffects* applied, rhino_uuid id) noexcept {
    return values::boundary(
        [identifier = std::bit_cast<ON_UUID>(id)](ON_PostEffects& live, const ON_PostEffects& before, const ON_PostEffects& written) {
            return values::build_from(restore_parameters,
                values::present(live.PostEffectFromId(identifier), values::Rhino_error::missing),
                values::present(before.PostEffectFromId(identifier), values::Rhino_error::missing),
                values::present(written.PostEffectFromId(identifier), values::Rhino_error::missing));
        },
        borrowed(current),
        borrowed(prior),
        borrowed(applied));
}

extern "C" rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        [session](const rhino_effect_run& spec, const rhino_pixels& output) { return window_of(session).and_then([&](IRhRdkRenderWindow& window) { return run_effects(window, spec, output); }); },
        borrowed(run),
        borrowed(pixels));
}

extern "C" rhino_status rhino_post_effect_report(IRhRdkPostEffectPipeline* pipeline, int32_t rows, bool* proceed) noexcept {
    return values::boundary(
        borrowed(proceed),
        [rows](IRhRdkPostEffectPipeline& running) { return values::require(rows >= 0, values::Rhino_error::out_of_range).transform([&] { return running.ReportProgress(rows); }); },
        borrowed(pipeline));
}

}
