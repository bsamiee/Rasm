#include "sessions.h"

#include <IRhRdkRenderWindow.h>
#include <RhRdkNewPostEffectPlugIn.h>
#include <RhRdkPlugIn.h>
#include <RhRdkSdkRender.h>
#include <RhinoSdkRenderFrame.h>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"
#include "rhino/views.h"
#include "sessions.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::render {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Session_filter {
    std::optional<ON_UUID> renderer;
    std::uint32_t document{};
    bool quiescent{};
    bool initializing{};

    auto operator()(const IRhRdkRenderSession& session) const -> bool {
        using enum IRhRdkRenderSession::Status;
        const auto state = session.GetStatus();
        return (document == 0U || session.RhinoDocSerialNumber() == document) && (!renderer || session.RenderEngineId() == *renderer) && state != Disposed && state != Deleted
               && (state != Quiescent || quiescent) && (state != Initializing || initializing);
    }

    auto ordered(unsigned int order) const -> std::optional<ON_UUID> {
        const auto flags = order | (quiescent ? frs_quiescent_ok : 0U) | (initializing ? frs_initializing_ok : 0U);
        return renderer.and_then([flags](const ON_UUID& id) { return borrowed(RhRdkFindRenderSession(id, flags)); }).and_then([this](const IRhRdkRenderSession& found) {
            return (*this)(found) ? std::optional{found.RenderSessionId()} : std::nullopt;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Code>
constexpr auto encoded(auto native) {
    return present(magic_enum::enum_cast<Code>(std::to_underlying(native)), values::Rhino_error::unsupported);
}

constexpr auto present_frames = std::views::transform([](IRhinoSdkRenderFrame* _Nullable frame) static { return borrowed(frame); }) | std::views::join;

auto frame_session(const IRhinoSdkRenderFrame& frame) -> std::optional<const IRhRdkRenderSession&> {
    return borrowed(dynamic_cast<const IRhinoSdkRenderFrameEx*>(&frame)).and_then([](const IRhinoSdkRenderFrameEx& held) static { return borrowed(held.RenderSession()); });
}

auto session_ids(const Session_filter& filter, std::optional<const CRhinoDoc&> document, std::optional<ON_UUID> newest, std::optional<ON_UUID> oldest = {}) {
    const auto candidates = std::views::transform(&IRhinoSdkRenderFrame::RenderFrames)
                            | std::views::join
                            | present_frames
                            | std::views::transform(frame_session)
                            | std::views::join
                            | std::views::filter(filter)
                            | std::views::transform(&IRhRdkRenderSession::RenderSessionId);
    const auto less = [](const ON_UUID& left, const ON_UUID& right) static { return ON_UuidList::CompareUuid(&left, &right) < 0; };
    return std::flat_set{std::from_range, std::views::concat(document | candidates, newest, oldest), less};
}

// --- [STARTS]

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    const auto load = [&](values::Rhino_error) {
        return require(CRhinoPlugIn::LoadPlugIn(id, true, false) >= 0, values::Rhino_error::declined).and_then([&] {
            return present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing);
        });
    };
    return ON_UuidIsNil(id) ? present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing).or_else(load).and_then([](const CRhinoPlugInRecord& record) static {
                                  return present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::unsupported);
                              });
}

auto start(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& asked) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    const auto [left, top, width, height] = asked.area;
    CRhinoCommandContext context{doc};
    context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
    return asked.view == 0U
               ? require(left == 0 && top == 0 && width == 0 && height == 0 && output == rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
                     return renderer.Render(context, asked.preview);
                 })
               : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                     return all(require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                         require(values::fits(asked.area, view.ActiveViewport().VP().ScreenPortSize()), values::Rhino_error::out_of_range))
                         .transform([&] {
                             RECT rectangle{.left = left, .top = top, .right = left + width, .bottom = top + height};
                             return renderer.RenderWindow(context, asked.preview, &view, &rectangle, output == rhino_render_region_output_viewport, output == rhino_render_region_output_enlarged);
                         });
                 });
}

auto launched(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& request) -> std::expected<rhino_render_launch, values::Rhino_error> {
    const auto serial = doc.RuntimeSerialNumber();
    const Session_filter filter{.renderer = renderer.PlugInID(), .document = serial, .quiescent = true, .initializing = true};
    const auto candidates = [&](const CRhinoDoc& document) { return session_ids(filter, document, filter.ordered(frs_most_recent)); };
    const auto before = candidates(doc);
    return start(renderer, doc, output, request).transform([&](CRhinoCommand::result code) {
        const auto identify = [&](const CRhinoDoc& related) {
            const auto after = candidates(related);
            auto fresh = after | std::views::filter([&before](const ON_UUID& id) { return !before.contains(id); });
            const auto first = fresh.begin();
            return first != fresh.end() && std::ranges::next(first) == fresh.end() ? *first : ON_nil_uuid;
        };
        const auto reference = code == CRhinoCommand::success ? borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)) : std::nullopt;
        return rhino_render_launch{.session = std::bit_cast<rhino_uuid>(reference.transform(identify).value_or(ON_nil_uuid)), .command_result = static_cast<std::uint32_t>(code)};
    });
}

}

extern "C" rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result) noexcept {
    return values::boundary(borrowed(result),
        values::main_thread_only([document](const rhino_render_request& asked) {
            return require_rdk(values::Rhino_error::missing).and_then([&] {
                const auto output = values::enumerator_of(asked.output);
                return all(values::document_of(document), output).and_then([&] { return renderer_of(std::bit_cast<ON_UUID>(asked.renderer)); }).and_then([&](CRhinoRenderPlugIn& renderer) {
                    return values::document_of(document).and_then([&](CRhinoDoc& doc) { return launched(renderer, doc, *output, asked); });
                });
            });
        }),
        borrowed(request));
}

// --- [SESSIONS]

namespace {

auto session_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([&id] { return present(RhRdkFindRenderSession(id), values::Rhino_error::missing); });
}

auto playback(const IRhRdkRenderSession& session, IRhRdkRenderSession::Status current, std::optional<IRhRdkRenderSession::Status> target = {}) -> bool {
    using enum IRhRdkRenderSession::Status;
    const auto toggle = [target]<typename Renderer>(Renderer& renderer) { std::invoke(target == Paused ? &Renderer::PauseRendering : &Renderer::ResumeRendering, renderer); };
    const Overloaded change{
        [&](IRhRdkAsyncRenderContext& renderer) {
            toggle(renderer);
            return true;
        },
        [&](CRhRdkSdkRender& renderer) {
            const auto id = session.RenderSessionId();
            toggle(renderer);
            return session_of(id)
                .transform([&](IRhRdkRenderSession& live) {
                    const auto requested = live.GetStatus() == current ? target : std::nullopt;
                    std::ranges::for_each(requested, std::bind_front(&IRhRdkRenderSession::SetStatus, std::ref(live)));
                })
                .has_value();
        }
    };
    const auto apply = [&](auto& renderer) { return renderer.SupportsPause() && (!target || change(renderer)); };
    return target == current
           || ((current == Rendering || current == Paused)
               && borrowed(session.AsyncRenderContext()).transform(apply).or_else([&] { return borrowed(session.SdkRender()).transform(apply); }).value_or(false));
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
            .can_pause = playback(session, state)
        };
    });
}

auto listed_sessions(const Session_filter& filter) -> std::expected<std::vector<rhino_render_session>, values::Rhino_error> {
    const auto newest = filter.ordered(frs_most_recent);
    const auto oldest = filter.ordered(frs_oldest);
    const auto read = [&](const ON_UUID& id) {
        return present(RhRdkFindRenderSession(id), values::Rhino_error::missing).and_then(read_session).transform([&](rhino_render_session row) {
            row.newest = newest == id;
            row.oldest = oldest == id;
            return row;
        });
    };
    const auto rows = [&](std::optional<const CRhinoDoc&> document) { return traverse(session_ids(filter, document, newest, oldest), read); };
    return filter.document == 0U ? require(filter.renderer.has_value(), values::Rhino_error::invalid).and_then([&] { return rows(std::nullopt); })
                                 : values::document_of(filter.document).and_then([&](const CRhinoDoc& doc) { return rows(doc); });
}

auto close_session(const IRhRdkRenderSession& held) -> std::expected<void, values::Rhino_error> {
    const auto identified = [session = held.RenderSessionId()](const auto& candidate) { return candidate.RenderSessionId() == session; };
    const auto close_frame = [&] {
        return values::document_of(held.RhinoDocSerialNumber()).and_then([&identified](const CRhinoDoc& doc) {
            auto frames = IRhinoSdkRenderFrame::RenderFrames(doc) | present_frames;
            const auto match = std::ranges::find_if(frames, [&identified](const IRhinoSdkRenderFrame& frame) { return frame_session(frame).transform(identified).value_or(false); });
            return require(match == frames.end() || (*match).Destroy(), values::Rhino_error::declined);
        });
    };
    const auto render = borrowed(held.SdkRender());
    return render && identified(*render) ? require(render->CloseWindow(), values::Rhino_error::declined) : close_frame();
}

auto dispose_session(const ON_UUID& id) -> std::expected<void, values::Rhino_error> {
    const auto dispose = [id] { return session_of(id).transform([](IRhRdkRenderSession& session) static { session.Dispose(); }); };
    return values::on_main_thread() ? dispose() : build_from<values::Rhino_error>([&] { values::post(dispose); });
}

auto control(const ON_UUID& id, rhino_render_session_command command) -> std::expected<void, values::Rhino_error> {
    const auto interactive = [&] { return values::require_main_thread().and_then([&] { return session_of(id); }); };
    switch (command) {
    case rhino_render_session_command_pause:
    case rhino_render_session_command_resume:
        return interactive().and_then([command](IRhRdkRenderSession& session) {
            using enum IRhRdkRenderSession::Status;
            return require(playback(session, session.GetStatus(), command == rhino_render_session_command_pause ? Paused : Rendering), values::Rhino_error::declined);
        });
    case rhino_render_session_command_stop:
        return interactive().transform([](IRhRdkRenderSession& session) static { session.StopRendering(); });
    case rhino_render_session_command_close:
        return interactive().and_then(close_session);
    case rhino_render_session_command_cancel:
        return session_of(id).transform([](IRhRdkRenderSession& session) static {
            session.SetWasCanceled();
            session.RenderWindow().EndAsyncRender(IRhRdkRenderWindow::RenderResult::Completed);
        });
    case rhino_render_session_command_complete:
    case rhino_render_session_command_fail:
        return session_of(id).transform([command](IRhRdkRenderSession& session) {
            using enum IRhRdkRenderWindow::RenderResult;
            session.RenderWindow().EndAsyncRender(command == rhino_render_session_command_fail ? Failed : Completed);
        });
    case rhino_render_session_command_dispose:
        return dispose_session(id);
    }
    __builtin_verbose_trap("rhino", "session command outside its enumeration");
}

}

auto Dispose_session::operator()(const ON_UUID& session) noexcept -> void {
    values::contain([&session] { return dispose_session(session); });
}

extern "C" rhino_status rhino_render_sessions_read(const rhino_render_session_request* request, rhino_rows sessions) noexcept {
    return values::boundary(sessions,
        values::main_thread_only([](const rhino_render_session_request& asked) static {
            return require_rdk(values::Rhino_error::missing).and_then([&asked] {
                const auto id = std::bit_cast<ON_UUID>(asked.id);
                const auto engine = std::bit_cast<ON_UUID>(asked.renderer);
                return ON_UuidIsNil(id) ? listed_sessions(
                                              {.renderer = ON_UuidIsNil(engine) ? std::nullopt : std::optional{engine},
                                                  .document = asked.document,
                                                  .quiescent = asked.quiescent,
                                                  .initializing = asked.initializing})
                                        : traverse(borrowed(RhRdkFindRenderSession(id)), read_session);
            });
        }),
        borrowed(request));
}

extern "C" rhino_status rhino_render_session_control(rhino_uuid id, rhino_render_session_command command) noexcept {
    return values::boundary([&id, command] { return values::enumerator_of(command).and_then([&id](rhino_render_session_command known) { return control(std::bit_cast<ON_UUID>(id), known); }); });
}

// --- [WINDOWS]

namespace {

auto window_of(rhino_uuid session) -> std::expected<std::reference_wrapper<IRhRdkRenderWindow>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([session] { return present(RhRdkFindRenderWindow(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing); });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held =
        std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static noexcept { values::contain([opened] { opened->Close(); }); })>{window.OpenChannel(id)};
    return present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

}

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::declined)
        .and_then([&] { return present(RhRdkNewRenderSession(document, engine), values::Rhino_error::declined); })
        .and_then([&](IRhRdkRenderSession& opened) {
            boost::scope::unique_resource owned{opened.RenderSessionId(), Dispose_session{}};
            auto& window = opened.RenderWindow();
            window.SetView(camera);
            return require(window.SetSize(size), values::Rhino_error::declined).transform([&] { return std::move(owned); });
        });
}

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error> {
    return build_from(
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
        present(given.viewport, values::Rhino_error::invalid),
        values::enumerator_of(static_cast<ON_FocalBlurModes>(given.blur)));
}

auto read_camera(const ON_3dmView& source, ON_Viewport& destination [[clang::lifetimebound]]) -> std::expected<rhino_render_view, values::Rhino_error> {
    return encoded<rhino_focal_blur>(source.FocalBlurMode()).transform([&](rhino_focal_blur mode) {
        destination = source.m_vp;
        return rhino_render_view{
            .viewport = &destination,
            .blur_distance = source.FocalBlurDistance(),
            .blur_aperture = source.FocalBlurAperture(),
            .blur_jitter = source.FocalBlurJitter(),
            .blur_samples = source.FocalBlurSampleCount(),
            .blur = mode
        };
    });
}

extern "C" rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session) noexcept {
    return values::boundary(
        borrowed(session),
        [=](const rhino_render_view& given) {
            return build_from(
                [width, height](const CRhinoDoc& doc, const ON_3dmView& camera) {
                    return open_session(doc, ON_nil_uuid, camera, {width, height}).transform([](auto owned) static {
                        const auto id = owned.get();
                        owned.release();
                        return std::bit_cast<rhino_uuid>(id);
                    });
                },
                values::document_of(document),
                require(width > 0 && height > 0, values::Rhino_error::out_of_range).and_then([&given] { return view_of(given); }));
        },
        borrowed(view));
}

extern "C" rhino_status rhino_render_window_read(rhino_uuid session, rhino_render_window* window) noexcept {
    return values::boundary(
        [&session](rhino_render_window& target) {
            return window_of(session).and_then([&](const IRhRdkRenderWindow& shown) {
                target.shown_channel = std::bit_cast<rhino_uuid>(shown.ShowingChannel());
                return each(
                    borrowed(target.view.viewport), [&](ON_Viewport& port) { return read_camera(shown.View(), port).transform([&target](rhino_render_view camera) { target.view = camera; }); });
            });
        },
        borrowed(window));
}

extern "C" rhino_status rhino_render_window_channel_set(rhino_uuid session, const rhino_render_channel* channel) noexcept {
    return values::boundary(
        [&session](const rhino_render_channel& stated) {
            const auto id = std::bit_cast<ON_UUID>(stated.id);
            return require(!ON_UuidIsNil(id) || stated.pixel_size == 0U, values::Rhino_error::invalid).and_then([&] { return window_of(session); }).and_then([&](IRhRdkRenderWindow& window) {
                const auto matches = [&](const IRhRdkRenderWindow::IChannelEx& held) { return require(held.PixelSize() == stated.pixel_size, values::Rhino_error::mismatched); };
                const auto add = [&] {
                    return (window.IsChannelAvailable(id) ? use_channel(window, id, matches) : require(window.AddChannel(id, stated.pixel_size), values::Rhino_error::declined)).and_then([&] {
                        return require(window.PreAllocateChannel(id), values::Rhino_error::declined);
                    });
                };
                return (stated.pixel_size != 0U ? add() : all<values::Rhino_error>()).and_then([&] { return require(!stated.shows || window.ShowChannel(id), values::Rhino_error::declined); });
            });
        },
        borrowed(channel));
}

extern "C" rhino_status rhino_render_window_save(rhino_uuid session, const rhino_render_file* file, rhino_render_file_result* result) noexcept {
    return values::boundary(
        borrowed(result),
        [session](const rhino_render_file& target) {
            return values::terminated_text(target.filename).and_then([&](const ON_wString& path) {
                return require(!path.IsEmpty(), values::Rhino_error::invalid).and_then([session] { return window_of(session); }).and_then([&](const IRhRdkRenderWindow& window) {
                    return encoded<rhino_render_file_result>(
                        target.frame_buffer ? window.WriteFrameBufferFile(path.Array()) : window.SaveRenderImageAs(path.Array(), std::bit_cast<ON_UUID>(target.renderer), target.saves_alpha));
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

auto transfer_pixels(One_of<IRhRdkRenderWindow::IChannelEx> auto& channel, const rhino_pixels& block, std::optional<values::Pixel_buffer> decoded = std::nullopt)
    -> std::expected<void, values::Rhino_error> {
    return all(
        require(block.pixel_size == channel.PixelSize(), values::Rhino_error::mismatched), require(values::fits(block.region, {channel.Width(), channel.Height()}), values::Rhino_error::out_of_range))
        .and_then([&] { return present(decoded, [&] { return values::pixel_buffer(block); }); })
        .and_then([&](const values::Pixel_buffer& buffer) {
            return values::bounded_count<int>(buffer.stride).and_then([&](int stride) {
                const auto exchange = Overloaded{
                    [](const IRhRdkRenderWindow::IChannelEx& source, auto... destination) static { return source.GetValueRect(destination...); },
                    [](IRhRdkRenderWindow::IChannelEx& target, auto... source) static { return target.SetValueRect(source...); }
                };
                const auto [x, y, width, height] = block.region;
                const auto transfer = [&, order = pixel_order(channel.Id())](int top, int rows, std::span<std::byte> pixels) {
                    return require(exchange(channel, x, top, width, rows, stride, order, pixels.data()), values::Rhino_error::declined);
                };
                const auto by_row = [&](const auto& line) {
                    const auto& [top, pixels] = line;
                    return transfer(top, 1, pixels);
                };
                return buffer.bottom_up ? each(std::views::zip(std::views::iota(y), buffer.rows()), by_row) : transfer(y, height, buffer.bytes);
            });
        });
}

template <One_of<IRhRdkRenderWindow::IChannelEx> Channel>
auto transfer_channel(const rhino_channel_source& from, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    const auto transfer = [&block](Channel& channel) { return transfer_pixels(channel, block); };
    switch (from.kind) {
    case rhino_channel_source_kind_window:
        return window_of(from.session).and_then([&](IRhRdkRenderWindow& window) { return use_channel(window, std::bit_cast<ON_UUID>(from.channel), transfer); });
    case rhino_channel_source_kind_channel:
        return present(dynamic_cast<Channel*>(static_cast<IRhRdkRenderWindow::IChannel*>(from.source)), from.source == nullptr ? values::Rhino_error::invalid : values::Rhino_error::mismatched)
            .and_then(transfer);
    case rhino_channel_source_kind_effect:
        return present(static_cast<IRhRdkPostEffectPipeline::IChannel*>(from.source), values::Rhino_error::invalid)
            .and_then([](IRhRdkPostEffectPipeline::IChannel& held) static { return present(std::forward_like<Channel&>(held).CPU(), values::Rhino_error::unsupported); })
            .and_then(transfer);
    }
    return std::unexpected{values::Rhino_error::invalid};
}

}

auto read_channel(IRhRdkRenderWindow& window, const ON_UUID& channel, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return use_channel(window, channel, [&block](const IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, block); });
}

extern "C" rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<const IRhRdkRenderWindow::IChannelEx>, borrowed(source), borrowed(pixels));
}

extern "C" rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<IRhRdkRenderWindow::IChannelEx>, borrowed(source), borrowed(pixels));
}

// --- [EFFECTS]

namespace {

auto each_parameter(const ON_PostEffectParams& parameters, auto use) -> std::expected<void, values::Rhino_error> {
    const ON_XMLParameters::CIterator entries{parameters.AsXMLParameters()};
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
    return require(current.GetAllParameters(live) && prior.GetAllParameters(before) && applied.GetAllParameters(written), values::Rhino_error::declined).and_then([&] {
        const auto equal = [](const ON_XMLVariant& left, const ON_XMLVariant& right) static {
            return left.Type() == right.Type() && left.Units() == right.Units()
                   && (left.Type() == ON_XMLVariant::Types::Buffer ? ON_Buffer::Compare(left.GetBuffer(), right.GetBuffer()) == 0 : left == right);
        };
        std::optional<ON_XMLNode> merged;
        const auto edit = [&](const ON_wString& name, std::optional<const ON_XMLVariant&> original) {
            auto& node = merged ? *merged : merged.emplace(live.AsXMLParameters().Node());
            return require(original ? ON_XMLParameters{node}.SetParam(name.Array(), *original) != nullptr : node.RemoveChild(node.GetNamedChild(name.Array())), values::Rhino_error::declined);
        };
        const auto restore = [&](const ON_wString& name, const ON_XMLVariant& replacement) {
            ON_XMLVariant original;
            ON_XMLVariant actual;
            const bool existed = before.GetParam(name.Array(), original);
            const bool unchanged = (!existed || !equal(original, replacement)) && live.GetParam(name.Array(), actual) && equal(actual, replacement);
            return unchanged ? edit(name, borrowed(existed ? &original : nullptr)) : all<values::Rhino_error>();
        };
        const auto reinstate = [&](const ON_wString& name, const ON_XMLVariant& original) {
            ON_XMLVariant value;
            return written.GetParam(name.Array(), value) || live.GetParam(name.Array(), value) ? all<values::Rhino_error>() : edit(name, original);
        };
        return each_parameter(written, restore).and_then([&] { return each_parameter(before, reinstate); }).and_then([&] {
            return require(!merged || current.SetAllParameters(ON_PostEffectParams{*merged}), values::Rhino_error::declined);
        });
    });
}

static_assert(std::to_underlying(rhino_render_stage_flags_early) == IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_tone_mapping) == IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_late) == IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_gamma) == IRhRdkPostEffectPipeline::CreationFlags_DisableGamma);

static_assert(matching_flags<rhino_effect_histogram_flags, IRhRdkPostEffectPipeline::Histograms>);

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
                    return require(effect.Type() == type, values::Rhino_error::mismatched).and_then([&] {
                        return require(effect.SetParameter(key, value) || insert(), values::Rhino_error::declined);
                    });
                };
                const auto create = [&] {
                    return values::terminated_text(stated.effect_name).and_then([&](const ON_wString& name) {
                        return require(parameters.SetParam(key, value) && effects.AddPostEffect(type, id, name, parameters, type != ON_PostEffect::Types::ToneMapping, stated.on, stated.shown),
                            values::Rhino_error::declined);
                    });
                };
                const auto effect = borrowed(effects.PostEffectFromId(id));
                return effect ? update(*effect) : create();
            };
            return build_from(write, values::enumerator_of(stated.stage), values::terminated_text(stated.name), values::terminated_text(stated.value));
        },
        borrowed(collection),
        borrowed(parameter));
}

extern "C" rhino_status rhino_post_effect_parameters_restore(ON_PostEffects* current, const ON_PostEffects* prior, const ON_PostEffects* applied, rhino_uuid id) noexcept {
    return values::boundary(
        [identifier = std::bit_cast<ON_UUID>(id)](
            One_of<ON_PostEffects> auto&... collections) { return build_from(restore_parameters, present(collections.PostEffectFromId(identifier), values::Rhino_error::missing)...); },
        borrowed(current),
        borrowed(prior),
        borrowed(applied));
}

extern "C" rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        [session](const rhino_effect_run& spec, const rhino_pixels& output) {
            return window_of(session).and_then([&](IRhRdkRenderWindow& window) {
                return build_from(
                    [&](IRhRdkPostEffectPipeline::ExecuteContexts context, const values::Pixel_buffer& buffer) {
                        const auto [left, top, width, height] = output.region;
                        const auto region = ON_4iRect{left, top, left + width, top + height};
                        const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
                        const auto disabled = flag_mask<rhino_render_stage_flags> & ~std::to_underlying(spec.stages);
                        const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, std::bit_cast<ON_UUID>(spec.showing_channel), static_cast<int>(disabled))};
                        return present(pipeline.get(), values::Rhino_error::missing)
                            .and_then([&](IRhRdkPostEffectPipeline& held) { return require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                            .and_then([&] { return present(pipeline->GetChannelForRead(std::bit_cast<ON_UUID>(spec.output_channel), 0U), values::Rhino_error::missing); })
                            .and_then([](const IRhRdkPostEffectPipeline::IChannel& read) static { return present(read.CPU(), values::Rhino_error::unsupported); })
                            .and_then([&](const IRhRdkRenderWindow::IChannelEx& read) { return transfer_pixels(read, output, buffer); });
                    },
                    all(values::flag_set_of(spec.stages), values::flag_set_of(spec.histograms), require(values::fits(output.region, window.Size()), values::Rhino_error::out_of_range)).and_then([&] {
                        return values::enumerator_of(static_cast<IRhRdkPostEffectPipeline::ExecuteContexts>(spec.context));
                    }),
                    values::pixel_buffer(output));
            });
        },
        borrowed(run),
        borrowed(pixels));
}

extern "C" rhino_status rhino_post_effect_report(IRhRdkPostEffectPipeline* pipeline, int32_t rows, bool* proceed) noexcept {
    return values::boundary(
        borrowed(proceed),
        [rows](IRhRdkPostEffectPipeline& running) { return require(rows >= 0, values::Rhino_error::out_of_range).transform([&] { return running.ReportProgress(rows); }); },
        borrowed(pipeline));
}

}
