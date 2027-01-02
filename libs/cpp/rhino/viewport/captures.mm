#include "captures.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <RhRdkPlugIn.h>
#include <RhinoSdkRenderOverlays.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/transients.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/events/watchers.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/render/sessions.hxx"
#include "rhino/threads.hxx"

#include "displays.hxx"
#include "passes.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::viewport {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

static_assert(render::matching_flags<rhino_overlay_features_flags, ERenderOverlayFeatures>);

constexpr int color_depth = sizeof(rhino_color::argb) * CHAR_BIT;

// --- [TYPES] ---------------------------------------------------------------------------

class Frame_capture final : public CRhinoDisplayConduit {
public:
    Frame_capture(CRhinoDisplayPipeline& exact, const Offscreen_shot& shot)
        : CRhinoDisplayConduit{CSupportChannels::SC_DRAWBACKGROUND | CSupportChannels::SC_POSTPROCESSFRAMEBUFFER}, pipeline_{exact}, shot_{shot} {
        EnableConstantBinding(false);
        shot.conduits ? static_cast<void>(Bind(pipeline_)) : BindExclusive(pipeline_.VP(), true);
    }

    ~Frame_capture() override { Disable(); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) noexcept -> bool override {
        const bool outer = &pipeline == &pipeline_ && pipeline.NestLevel() == 0;
        const bool begins = channel == CSupportChannels::SC_DRAWBACKGROUND;
        const auto& work = begins ? shot_.before_frame : shot_.in_frame;
        auto* const reached = !outer ? nullptr : begins ? &begun_ : &captured_;
        std::ranges::for_each(borrowed(reached),
            [&](std::expected<void, values::Rhino_error>& result) { result = work ? values::unpooled_catch(values::outcome_of, [&] { return work(pipeline); }) : all<values::Rhino_error>(); });
        return true;
    }

    auto outcome() const noexcept -> std::expected<void, values::Rhino_error> { return all(begun_, captured_); }

private:
    CRhinoDisplayPipeline& pipeline_;
    const Offscreen_shot& shot_;
    std::expected<void, values::Rhino_error> begun_{require(!shot_.before_frame, values::Rhino_error::missing)};
    std::expected<void, values::Rhino_error> captured_{require(!shot_.in_frame, values::Rhino_error::missing)};
};

struct Light_sum {
    Stage stage;
    Pass_pipelines pipelines;

    Light_sum(id<MTLFunction> vertex, id<MTLFunction> fragment)
        : stage{.vertex = vertex, .fragment = fragment, .destination = MTLBlendFactorOne}, pipelines{vertex.device} {}

    static auto add(const Pass& pass, id<MTLBuffer> sums, std::uint32_t width) -> std::expected<void, values::Rhino_error> {
        [[clang::no_destroy]] static std::optional<Light_sum> held;
        const auto open = [](id<MTLLibrary> library) static {
            MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
            return build_from([](id<MTLFunction> vertex, id<MTLFunction> fragment) static { held.emplace(vertex, fragment); },
                function_of(library, @"rhino_light_vertex", constants),
                function_of(library, @"rhino_light_fragment", constants));
        };
        const id<MTLDevice> device = pass.encoder.device;
        return (held && held->pipelines.device() == device ? all<values::Rhino_error>() : library_of(device).and_then(open))
            .and_then([&] { return held->pipelines.bind(pass, held->stage); })
            .and_then([&] { return pass.bind(width, MTLRenderStageFragment, 1U); })
            .transform([&] {
                [pass.encoder setFragmentBuffer:sums offset:0U atIndex:0U];
                [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:3U];
            });
    }
};

}

class View_render {
public:
    ~View_render();

    View_render(View_render&&) = delete("a render owns the pipeline its renderer draws for");
    auto operator=(View_render&&) -> View_render& = delete("a render owns the pipeline its renderer draws for");

    static auto start(const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, CDisplayPipelineAttributes::ContextsForDrawToDC context)
        -> std::expected<std::shared_ptr<View_render>, values::Rhino_error>;

    auto read(rhino_view_layer layer, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error>;

private:
    View_render(const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request);

    auto begin(CDisplayPipelineAttributes::ContextsForDrawToDC context) -> std::expected<void, values::Rhino_error>;

    auto host(CRhinoDoc& document, const CRhinoViewport& source) -> std::expected<void, values::Rhino_error>;

    auto stop() noexcept -> void;

    auto answer(const rhino_rows& receiver, const rhino_pixels& pixels, bool post_processed) const -> std::expected<void, values::Rhino_error>;

    auto read_drawn(const rhino_rows& receiver) -> std::expected<void, values::Rhino_error>;

    auto read_light(RhRdk::Realtime::DisplayMode& drawn, const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error>;

    ON_3dmView view_;
    CDisplayPipelineAttributes style_;
    CDisplayPipelineAttributes opening_;
    rhino_uuid viewport_;
    std::uint32_t document_;
    int samples_;
    float scale_;
    bool conduits_;
    std::atomic_bool closed_{};
    unsigned active_{};
    CRhinoViewport parent_{};
    std::unique_ptr<CRhinoDisplayPipeline> root_{};
    Offscreen target_{};
    std::shared_ptr<const events::Close_observer> closing_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OFFSCREEN]

namespace {

auto scaled_style(const CDisplayPipelineAttributes& style, const CRhinoViewport& source, float scale) -> CDisplayPipelineAttributes {
    CDisplayPipelineAttributes scaled{style};
    const float dpi =
        style.m_dpi_scale_override > 0.0F ? style.m_dpi_scale_override : borrowed(source.DisplayPipeline()).transform(&CRhinoDisplayPipeline::DpiScale).value_or(style.m_dpi_scale_override);
    scaled.m_dpi_scale_override = dpi > 0.0F ? dpi * scale : dpi;
    return scaled;
}

auto bind_window(CRhinoDisplayPipeline& drawing, CRhinoDoc& document, const CRhinoViewport& source) -> bool {
    const auto window = borrowed(source.ParentView()).or_else([&] {
        return detail_in(document, source.ViewportId()).and_then([](const CRhinoDetailViewObject& detail) static { return borrowed<CRhinoView>(detail.ParentPageView()); });
    });
    return window && drawing.SetRenderTarget(*window);
}

auto scale_of(const rhino_view_capture& request) -> float { return request.screen_scale > 0.0F ? request.screen_scale : 1.0F; }

}

auto Offscreen::draw(CRhinoDoc& document, const CRhinoViewport& source, const Offscreen_shot& shot) -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error> {
    const auto& [camera, attributes, host, subjects, sections, focus, mask, context, scale, conduits, before_frame, in_frame, destination] = shot;
    auto& bitmap = destination ? *destination : bitmap_;
    const auto size = camera.get().ScreenPortSize();
    const bool starting = host && !pipeline_;
    const auto render = [&](const ON_ClassId& requested, const CDisplayPipelineAttributes& style) {
        CRhinoViewport posed;
        posed.CopyFrom(host ? *host->GetRhinoVP() : source, true, false);
        const auto arrange = [&] {
            ON_3dmView view = posed.View();
            std::ranges::for_each(focus, [&view](const ON_3dmView& stated) {
                view.SetFocalBlurMode(stated.FocalBlurMode());
                view.SetFocalBlurDistance(stated.FocalBlurDistance());
                view.SetFocalBlurAperture(stated.FocalBlurAperture());
                view.SetFocalBlurJitter(stated.FocalBlurJitter());
                view.SetFocalBlurSampleCount(stated.FocalBlurSampleCount());
            });
            return each(sections, [&view](const ON_PlaneEquation& equation) {
                auto& clip = view.m_clipping_planes.AppendNew();
                clip.m_plane_equation = equation;
                clip.m_bEnabled = true;
                return require(ON_CreateUuid(clip.m_plane_id), values::Rhino_error::failed);
            }).transform([&] { posed.SetView(view); });
        };
        const auto point = camera.get().TargetPoint();
        const auto parent = host.or_else([&] { return borrowed(source.DisplayPipeline()); });
        const bool clone = parent && (host || parent->GetRhinoVP() == &source) && parent->ClassId() == &requested;
        std::unique_ptr<CRhinoDisplayPipeline> active;
        auto release = boost::scope::make_scope_exit([this] noexcept { detach(); });
        const auto prepare = [&] {
            posed.SetScreenSize(size.cx, size.cy);
            target_.CopyFrom(source, true, true);
            target_.CopyFrom(posed, true, false);
            const bool reuse = clone && pipeline_ && pipeline_->ClassId() == &requested && pipeline_->ClonedFrom() == parent->RuntimeSerialNumber();
            const auto acquire = [&] {
                pipeline_.reset();
                return std::unique_ptr<CRhinoDisplayPipeline>{clone ? parent->ClonePipeline(target_) : style.NewDisplayPipeline()};
            };
            active = reuse ? std::move(pipeline_) : acquire();
            return present(active.get(), values::Rhino_error::missing);
        };
        const auto paint = [&](CRhinoDisplayPipeline& drawing) {
            const bool ready = clone || bind_window(drawing, document, source);
            const auto* const prior = target_.DisplayPipeline() == &drawing ? &drawing : target_.AttachPipeline(&drawing);
            const ObjectArray all;
            const auto clear = boost::scope::make_scope_exit([&drawing, &all] noexcept {
                values::contain([&] { drawing.SetCustomDrawList(all); });
                values::contain([&drawing] { drawing.SetGeometrySource(nullptr); });
            });
            drawing.SetGeometrySource(&document);
            drawing.SetCustomDrawList(subjects ? *subjects : all);
            drawing.ForceFrameBufferUpdate();
            return require(ready && drawing.GeometrySource() == &document && (prior == nullptr || prior == &drawing) && drawing.GetRhinoVP() == &target_ && drawing.ClassId() == &requested,
                values::Rhino_error::mismatched)
                .and_then([&] { return present(drawing.Engine(true), values::Rhino_error::unsupported); })
                .and_then([&](const CRhinoDisplayEngine& engine) {
                    return require(sections.empty() || std::ranges::count(target_.View().m_clipping_planes, true, &ON_ClippingPlaneInfo::m_bEnabled) <= engine.MaxClipPlanesSupported(),
                        values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    const auto paint_frame = [&] {
                        return mask ? draw_mask(drawing, bitmap, style, size, *mask)
                                    : require(bitmap.ReuseDib(size.cx, size.cy, color_depth, false) && drawing.DrawToDib(bitmap, size.cx, size.cy, style), values::Rhino_error::declined);
                    };
                    const auto observed_frame = [&] {
                        Frame_capture observed{drawing, shot};
                        observed.Enable(document.RuntimeSerialNumber());
                        return require(drawing.DrawFrameBuffer(style, target_.VP(), true) && drawing.CopyBackBufferTo(bitmap), values::Rhino_error::declined).and_then([&] {
                            return observed.outcome();
                        });
                    };
                    const auto record = [&] {
                        const auto resume = boost::scope::make_scope_exit([&drawing, saves = CRhinoDisplayPipeline::FrameBufferCaptureEnabled(), prints = drawing.IsPrinting()] noexcept {
                            CRhinoDisplayPipeline::EnableFrameBufferCapture(saves);
                            drawing.SetPrintingMode(prints);
                        });
                        CRhinoDisplayPipeline::EnableFrameBufferCapture(false);
                        drawing.SetPrintingMode(context == CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset);
                        return starting ? require(drawing.DrawFrameBuffer(style, target_.VP(), true), values::Rhino_error::declined) : observed_frame();
                    };
                    return starting || before_frame || in_frame ? record() : paint_frame();
                });
        };
        return (sections.empty() && !focus ? all<values::Rhino_error>() : arrange())
            .and_then([&] { return set_camera(posed, camera, source.ViewportId(), point.IsValid() ? point : source.Target(), false); })
            .and_then(prepare)
            .and_then(paint)
            .transform([&] {
                pipeline_ = clone ? std::move(active) : nullptr;
                release.set_active(!host || !pipeline_);
                return std::ref(bitmap);
            });
    };
    const auto configured = [&] {
        auto style = scaled_style(attributes.get(), source, scale);
        style.m_contextDrawToDC = context;
        style.m_bDisableConduits = !conduits && !before_frame && !in_frame;
        style.m_bIgnoreHighlights = !subjects || style.m_bIgnoreHighlights;
        return style;
    };
    return require(drawable(size), values::Rhino_error::out_of_range)
        .and_then([&] { return present(attributes.get().Pipeline(), values::Rhino_error::unsupported); })
        .and_then([&](const ON_ClassId& requested) { return starting ? render(requested, attributes.get()) : render(requested, configured()); });
}

auto Offscreen::detach() noexcept -> void {
    values::contain([this] { target_.AttachPipeline(nullptr); });
    values::contain([this] { target_.CopyFrom(CRhinoViewport{}, true, true); });
}

// --- [LINES]

namespace {

auto combine_lines(CRhinoRenderOverlays& overlays, const CRhinoDib& lines, const rhino_pixels& picture) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = picture.region;
    const auto lay = [&](const CRhinoDib& source) {
        CRhinoDib image{width, height, source.ColorDepth()};
        return values::write_dib_pixels(image, std::bind_front(values::copy_pixels, std::cref(picture)))
            .and_then([&] { return require(overlays.CombineOverlays(source, image), values::Rhino_error::declined); })
            .and_then([&] { return values::read_dib_pixels(image, std::bind_back(values::copy_pixels, std::cref(picture))); });
    };
    const auto lay_part = [&] {
        CRhinoDib part{width, height, lines.ColorDepth()};
        return require(part.BitBlt({0, 0, width, height}, lines, {left, top}), values::Rhino_error::declined).and_then([&] { return lay(part); });
    };
    return lines.Width() == width && std::abs(lines.Height()) == height ? lay(lines) : lay_part();
}

auto draw_lines(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, const auto& publish)
    -> std::expected<void, values::Rhino_error> {
    const auto extent = view.m_vp.ScreenPortSize();
    const auto picture = borrowed(request.lines_over);
    const auto blank = [&] {
        CRhinoDib lines{extent.cx, extent.cy, color_depth};
        return require(lines.FillSolid(ON_Color::Black), values::Rhino_error::failed).and_then([&] { return values::read_dib_pixels(lines, publish); });
    };
    const auto draw = [&](rhino_overlay_features_flags features) {
        constexpr auto sections = std::to_underlying(rhino_overlay_features_flags_section_fill) | std::to_underlying(rhino_overlay_features_flags_section_boundary);
        const auto flags = std::to_underlying(features);
        const bool combine = (flags & std::to_underlying(rhino_overlay_features_flags_edges)) == 0U || (flags & sections) != 0U;
        CRhinoRenderOverlays overlays{document};
        CRhinoDib lines;
        return require(overlays.CreateOverlays(view, style, extent.cx, extent.cy, flags, combine), values::Rhino_error::failed)
            .and_then([&] { return require(overlays.GetOverlay(lines, flags) && lines.IsAllocated(), values::Rhino_error::missing); })
            .and_then([&] { return require(lines.Width() == extent.cx && (lines.Height() == extent.cy || lines.Height() == -extent.cy), values::Rhino_error::mismatched); })
            .and_then([&] { return require(lines.ColorDepth() == color_depth, values::Rhino_error::unsupported); })
            .and_then([&] { return picture ? combine_lines(overlays, lines, *picture).and_then([&] { return publish(*picture); }) : values::read_dib_pixels(lines, publish); });
    };
    return require(extent.cx > 0 && extent.cy > 0, values::Rhino_error::out_of_range)
        .and_then([&] { return values::flag_set_of(request.features); })
        .and_then([&](rhino_overlay_features_flags features) {
            return require(!picture || values::fits(picture->region, extent), values::Rhino_error::out_of_range).and_then([&] {
                return features != rhino_overlay_features_flags_none ? draw(features) : picture ? publish(*picture) : blank();
            });
        });
}

// --- [VIEWS]

auto gamma_of(const CRhinoDoc& document, const CDisplayPipelineAttributes& style) -> double {
    const auto& shared = document.Properties().RenderSettings().LinearWorkflow();
    return style.m_linearWorkflowUsage == CDisplayPipelineAttributes::LinearWorkflowUsages::Custom ? 1.0 / double{style.m_customLinearWorkflowSettings.GammaAdjustmentForPostProcessingFrameBuffer()}
           : shared.PostProcessFrameBufferOn() && shared.PostProcessGammaOn()                      ? double{shared.PostProcessGamma()}
                                                                                                   : 1.0;
}

auto shades_linear(const CRhinoDoc& document, const CDisplayPipelineAttributes& style) -> bool {
    return style.m_linearWorkflowUsage == CDisplayPipelineAttributes::LinearWorkflowUsages::Custom ? style.m_customLinearWorkflowSettings.PreProcessColorsOn()
                                                                                                   : document.Properties().RenderSettings().LinearWorkflow().PreProcessColorsOn();
}

auto with_viewport(std::uint32_t serial, const rhino_uuid& viewport, auto use) {
    return values::document_of(serial).and_then([&](CRhinoDoc& document) { return viewport_in(document, viewport).and_then([&](const CRhinoViewport& source) { return use(document, source); }); });
}

constexpr auto light_in = [](ON_2iSize size, void* _Nullable data) static -> rhino_pixels {
    constexpr auto pixel = sizeof(std::array<float, 4>);
    const auto row = static_cast<std::size_t>(size.cx) * pixel;
    return {
        .data = data,
        .length = static_cast<std::size_t>(size.cy) * row,
        .stride = row,
        .region = {.x = 0, .y = 0, .width = size.cx, .height = size.cy},
        .format = rhino_pixel_format_rgba32f,
        .pixel_size = pixel,
        .bottom_up = false,
        .reserved = {}
    };
};

}

View_render::View_render(const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request)
    : view_{view},
      style_{style},
      opening_{style},
      viewport_{request.viewport},
      document_{request.document},
      samples_{request.samples > 0 ? request.samples : style.RealtimeRenderPasses()},
      scale_{scale_of(request)},
      conduits_{request.conduits} {
    const auto engine = ON_UuidIsNil(style.RealtimeDisplayId()) ? style.Id() : style.RealtimeDisplayId();
    opening_.SetRealtimeDisplayId(engine);
    opening_.m_contextDrawToDC = CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset;
    opening_.m_bDisableConduits = false;
    opening_.SetShowRealtimeRenderProgressBar(false);
    style_.SetRealtimeDisplayId(engine);
    style_.m_bDisableConduits = false;
    style_.m_bIgnoreHighlights = true;
    style_.SetRealtimeRenderPasses(samples_);
    style_.SetShowRealtimeRenderProgressBar(samples_ > 0);
}

View_render::~View_render() {
    closed_.store(true, std::memory_order_release);
    stop();
}

auto View_render::start(const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, CDisplayPipelineAttributes::ContextsForDrawToDC context)
    -> std::expected<std::shared_ptr<View_render>, values::Rhino_error> {
    std::shared_ptr<View_render> render{new View_render{view, style, request}, values::Release_on_main_thread<View_render>{}};
    const auto close = [weak = std::weak_ptr{render}](CRhinoDoc&) {
        const auto pin = weak.lock();
        std::ranges::for_each(borrowed(pin.get()), [&](View_render& held) {
            held.closed_.store(true, std::memory_order_release);
            values::on_main_thread() ? held.stop() : values::post([pin] { pin->stop(); });
        });
    };
    return events::on_close_document(close, request.document)
        .and_then([&](std::shared_ptr<const events::Close_observer> listener) {
            render->closing_ = std::move(listener);
            ++render->active_;
            const auto done = boost::scope::make_scope_exit([&] noexcept { --render->active_; });
            return render->begin(context);
        })
        .and_then([&] { return require(!render->closed_.load(std::memory_order_acquire), values::Rhino_error::missing); })
        .transform([&] { return std::move(render); });
}

auto View_render::begin(CDisplayPipelineAttributes::ContextsForDrawToDC context) -> std::expected<void, values::Rhino_error> {
    const auto draw = [&](CRhinoDoc& document, const CRhinoViewport& source) {
        return host(document, source).and_then([&] { return require(!closed_.load(std::memory_order_acquire), values::Rhino_error::missing); }).and_then([&] {
            style_ = scaled_style(style_, source, scale_);
            style_.m_contextDrawToDC = context;
            return target_.draw(document, source, {.camera = view_.m_vp, .attributes = style_, .parent = borrowed(root_.get()), .focus = view_, .context = context, .conduits = true});
        });
    };
    return with_viewport(document_, viewport_, draw).and_then([this](const CRhinoDib&) { return values::open_document(document_); }).and_then([this](const CRhinoDoc&) {
        const auto renderer = target_.renderer();
        return require(renderer != nullptr && renderer->Parent() != nullptr && renderer->Parent()->PipelineRuntimeSerialNumber() == root_->RuntimeSerialNumber(), values::Rhino_error::mismatched)
            .and_then([&] { return require(renderer->IsRendererStarted(), values::Rhino_error::failed); });
    });
}

auto View_render::read(rhino_view_layer layer, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    ++active_;
    const auto done = boost::scope::make_scope_exit([this] noexcept {
        --active_;
        stop();
    });
    const auto renderer = closed_.load(std::memory_order_acquire) ? nullptr : target_.renderer();
    const auto finished = [](values::Rhino_error refusal) static { return refusal == values::Rhino_error::declined ? values::Rhino_error::failed : refusal; };
    const bool pictured = layer == rhino_view_layer_picture;
    return values::enumerator_of(layer)
        .and_then([&](rhino_view_layer known) { return require(known == rhino_view_layer_light || (pictured && conduits_), values::Rhino_error::unsupported); })
        .and_then([&] { return present(renderer.get(), values::Rhino_error::missing); })
        .and_then([&](RhRdk::Realtime::DisplayMode& drawn) {
            return require(drawn.IsRendererStarted(), values::Rhino_error::failed).and_then([&] { return require(drawn.IsCompleted(), values::Rhino_error::declined); }).and_then([&] {
                return (pictured ? read_drawn(receiver) : read_light(drawn, receiver)).transform_error(finished);
            });
        });
}

auto View_render::host(CRhinoDoc& document, const CRhinoViewport& source) -> std::expected<void, values::Rhino_error> {
    parent_.CopyFrom(source, source.View().m_view_type == ON::nested_view_type, true);
    ON_3dmView parent_view = parent_.View();
    parent_view.m_display_mode_id = opening_.Id();
    parent_.SetView(parent_view);
    const auto size = parent_.VP().ScreenPortSize();
    parent_.SetScreenSize(size == view_.m_vp.ScreenPortSize() ? size.cx + 1 : size.cx, size.cy);
    root_.reset(opening_.NewDisplayPipeline());
    return present(root_.get(), values::Rhino_error::unsupported).and_then([&](CRhinoDisplayPipeline& pipeline) {
        return require(bind_window(pipeline, document, source) && parent_.AttachPipeline(&pipeline) == nullptr && pipeline.GetRhinoVP() == &parent_, values::Rhino_error::mismatched)
            .and_then([&] {
                std::ranges::for_each(borrowed(source.DisplayPipeline()), [&](const CRhinoDisplayPipeline& shown) { pipeline.CopyBindingsFrom(shown); });
                pipeline.SetGeometrySource(&document);
                return require(pipeline.DrawFrameBuffer(opening_, parent_.VP(), true, false), values::Rhino_error::declined);
            })
            .and_then([&] {
                const auto renderer = pipeline.RealtimeDisplayMode();
                return require(renderer != nullptr && renderer->ClassId() == opening_.RealtimeDisplayId(), values::Rhino_error::unsupported);
            });
    });
}

auto View_render::stop() noexcept -> void {
    const auto shutdown = [](const std::shared_ptr<RhRdk::Realtime::DisplayMode>& renderer) static {
        std::ranges::for_each(borrowed(renderer.get()), &RhRdk::Realtime::DisplayMode::ShutdownRenderer);
    };
    const auto root = active_ == 0U && closed_.load(std::memory_order_acquire) ? std::move(root_) : nullptr;
    std::ranges::for_each(borrowed(root.get()), [&](const CRhinoDisplayPipeline& pipeline) {
        closing_.reset();
        values::contain([&] { shutdown(target_.renderer()); });
        values::contain([this] { target_.close(); });
        values::contain([&] { shutdown(pipeline.RealtimeDisplayMode()); });
        values::contain([this] { parent_.AttachPipeline(nullptr); });
    });
}

auto View_render::answer(const rhino_rows& receiver, const rhino_pixels& pixels, bool post_processed) const -> std::expected<void, values::Rhino_error> {
    return require(!closed_.load(std::memory_order_acquire), values::Rhino_error::missing).and_then([&] {
        return values::answer(receiver, rhino_view_image{.pixels = pixels, .gamma = 1.0, .samples = samples_, .post_processed = post_processed});
    });
}

auto View_render::read_drawn(const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    std::optional<CRhinoDib> nested;
    return with_viewport(document_, viewport_, [&](CRhinoDoc& document, const CRhinoViewport& source) {
        return require(target_.follows(parent_), values::Rhino_error::mismatched).and_then([&] {
            return target_.draw(document,
                source,
                {.camera = view_.m_vp, .attributes = style_, .parent = borrowed(root_.get()), .focus = view_, .conduits = true, .destination = borrowed(active_ > 1U ? &nested.emplace() : nullptr)});
        });
    }).and_then([&](const CRhinoDib& picture) { return values::read_dib_pixels(picture, [&](const rhino_pixels& pixels) { return answer(receiver, pixels, true); }, view_.m_vp.ScreenPortSize()); });
}

auto View_render::read_light(RhRdk::Realtime::DisplayMode& drawn, const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error> {
    const auto size = view_.m_vp.ScreenPortSize();
    return values::product_of(std::array{static_cast<std::size_t>(size.cx), static_cast<std::size_t>(size.cy)}).and_then([&](std::size_t count) {
        std::vector<std::array<float, 4>> radiance(count);
        const auto light = light_in(size, radiance.data());
        return present(drawn.RenderWindow(), values::Rhino_error::unsupported)
            .and_then([&](IRhRdkRenderWindow& window) {
                return require(window.Size() == size, values::Rhino_error::mismatched).and_then([&] { return render::read_channel(window, IRhRdkRenderWindow::chanRGBA, light); });
            })
            .and_then([&] { return answer(receiver, light, false); });
    });
}

namespace {

auto capture_layer(CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, const rhino_rows& receiver)
    -> std::expected<void, values::Rhino_error> {
    const auto size = view.m_vp.ScreenPortSize();
    const auto scale = scale_of(request);
    const bool renders = hosts_renderer(style);
    const auto publish = [&receiver](const rhino_view_image& image) { return values::answer(receiver, image); };
    const auto shaded = [&] {
        return renders ? values::display_attributes_of(std::bit_cast<rhino_uuid>(CRhinoDisplayAttrsMgr::RenderedModeId()))
                       : std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, values::Rhino_error>{std::cref(style)};
    };
    const auto shoot = [&](const Offscreen_shot& shot, auto take) {
        return viewport_in(document, request.viewport).and_then([&](const CRhinoViewport& source) {
            Offscreen target;
            return target.draw(document, source, shot).and_then(std::move(take));
        });
    };
    const auto picture_with = [&](double gamma) {
        return [&, gamma](const CRhinoDib& picture) { return values::read_dib_pixels(picture, [&](const rhino_pixels& pixels) { return publish({.pixels = pixels, .gamma = gamma}); }, size); };
    };
    const auto draw_picture = [&] { return shoot({.camera = view.m_vp, .attributes = style, .focus = view, .scale = scale, .conduits = request.conduits}, picture_with(gamma_of(document, style))); };
    const auto draw_light = [&] {
        CDisplayPipelineAttributes deep{style};
        constexpr int half_float_range = 1;
        deep.SetDynamicRangeQuality(half_float_range);
        NS_VALID_UNTIL_END_OF_SCOPE id<MTLBuffer> sums = nil;
        const auto keep_linear = [](CRhinoDisplayPipeline& drawn) static {
            return present(drawn.Engine(), values::Rhino_error::unsupported).transform([](CRhinoDisplayEngine& engine) static {
                auto workflow = engine.LinearWorkflow();
                workflow.SetPostProcessFrameBufferOn(true);
                workflow.SetPostProcessGammaOn(false);
                engine.SetLinearWorkflow(workflow);
            });
        };
        const auto sum = [&](const Pass& pass) {
            const auto& frame = pass.metadata.get();
            const id<MTLDevice> device = pass.encoder.device;
            return require(frame.frame_width == size.cx && frame.frame_height == size.cy, values::Rhino_error::mismatched)
                .and_then([&] { return graphics::scheduling::buffer({.device = device}, light_in(size, nullptr).length, MTLResourceStorageModeShared).transform_error(refusal_of); })
                .and_then([&](id<MTLBuffer> made) {
                    sums = made;
                    return Light_sum::add(pass, sums, static_cast<std::uint32_t>(size.cx));
                });
        };
        const auto gather = [&](CRhinoDisplayPipeline& drawn) { return draw_in_pass(drawn, sum); };
        return shoot({.camera = view.m_vp, .attributes = deep, .focus = view, .scale = scale, .conduits = request.conduits, .before_frame = keep_linear, .in_frame = gather},
            [&](const CRhinoDib&) { return publish({.pixels = light_in(size, sums.contents), .gamma = 1.0}); });
    };
    const auto render_view = [&] {
        return View_render::start(view, style, request, CDisplayPipelineAttributes::ContextsForDrawToDC::kViewCapture).and_then([&](const std::shared_ptr<View_render>& render) {
            return render->read(request.layer, receiver);
        });
    };
    const auto draw_masked = [&] {
        return shaded().and_then([&](const CDisplayPipelineAttributes& solid) {
            return shoot({.camera = view.m_vp, .attributes = solid, .mask = request.mask, .scale = scale, .conduits = request.conduits}, picture_with(1.0));
        });
    };
    const auto measure = [&] {
        return shaded().and_then([&](const CDisplayPipelineAttributes& solid) {
            ON_SimpleArray<float> distances;
            const auto collect = [&](CRhinoDisplayPipeline& drawn) { return camera_distances(drawn, size).transform([&](ON_SimpleArray<float> found) { distances = std::move(found); }); };
            return shoot({.camera = view.m_vp, .attributes = solid, .conduits = request.conduits, .in_frame = collect},
                [&](const CRhinoDib&) { return publish({.pixels = {.region = {.width = size.cx, .height = size.cy}}, .distances = distances.Array(), .gamma = 1.0}); });
        });
    };
    return values::visit_enumerator(request.layer,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_view_layer_picture>) { return renders ? require(request.conduits, values::Rhino_error::unsupported).and_then(render_view) : draw_picture(); },
            [&](magic_enum::enum_constant<rhino_view_layer_light>) { return renders ? render_view() : require(shades_linear(document, style), values::Rhino_error::unsupported).and_then(draw_light); },
            [&](magic_enum::enum_constant<rhino_view_layer_mask>) { return draw_masked(); },
            [&](magic_enum::enum_constant<rhino_view_layer_lines>) {
                const auto source = viewport_in(document, request.viewport);
                return draw_lines(document, view, source ? scaled_style(style, *source, scale) : style, request, [&](const rhino_pixels& pixels) { return publish({.pixels = pixels, .gamma = 1.0}); });
            },
            [&](magic_enum::enum_constant<rhino_view_layer_depth>) { return measure(); }
        });
}

auto with_view(const rhino_view_capture& request, auto use) {
    return build_from(std::move(use),
        values::open_document(request.document),
        present(request.view, values::Rhino_error::invalid).and_then([](const ON_3dmView& view) static {
            return values::enumerator_of(view.FocalBlurMode()).transform([&view](ON_FocalBlurModes) { return view; });
        }),
        request.description == nullptr ? values::display_attributes_of(request.mode)
                                       : values::display_attributes_of(*request.description).transform([](const CDisplayPipelineAttributes& stated) static { return std::cref(stated); }));
}

}

auto start_render(Displays& displays, const rhino_view_capture& request) -> std::expected<rhino_handle, values::Rhino_error> {
    return with_view(request, [&](const CRhinoDoc&, const ON_3dmView& view, const CDisplayPipelineAttributes& style) {
        return require(hosts_renderer(style), values::Rhino_error::unsupported).and_then([&] {
            return displays.renders.add([&] { return View_render::start(view, style, request, CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset); });
        });
    });
}

auto read_render(const Displays& displays, const rhino_rows& receiver, rhino_handle render, rhino_view_layer layer) -> std::expected<void, values::Rhino_error> {
    return displays.renders.copy(render).and_then([&](const std::shared_ptr<View_render>& held) { return held->read(layer, receiver); });
}

extern "C" rhino_status rhino_view_capture_read(const rhino_view_capture* capture, rhino_rows images) noexcept {
    return values::boundary(
        [](const rhino_view_capture& request, const rhino_rows& receiver) static {
            return require(request.lines_over == nullptr || request.layer == rhino_view_layer_lines, values::Rhino_error::invalid).and_then([&] {
                return with_view(request, std::bind_back(capture_layer, std::cref(request), std::cref(receiver)));
            });
        },
        borrowed(capture),
        values::receiver_of(images));
}

// --- [TILES]

namespace {

auto draw_tile(const CRhinoPrintInfo& info, CDisplayPipelineAttributes used, const ON_4iRect& tile, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib dib{};
    const ON_4iRect scaled = info.GetScaledDrawRect();
    return require(tile.left >= 0 && tile.top >= 0 && tile.right <= scaled.Width() && tile.bottom <= scaled.Height(), values::Rhino_error::out_of_range)
        .and_then([&] { return present(info.GetRhinoViewport(), values::Rhino_error::missing); })
        .and_then(pipeline_of)
        .and_then([&](CRhinoDisplayPipeline& pipeline) {
            const std::unique_ptr<CRhinoViewport> page{info.CreateDeviceViewport()};
            return present(page.get(), values::Rhino_error::declined).and_then([&](const CRhinoViewport& viewport) {
                return require(info.DrawTileToDib(dib, tile, viewport, &pipeline, &used), values::Rhino_error::declined);
            });
        })
        .and_then([&] { return deliver_image(dib, receiver, ON_2iSize{tile.Width(), tile.Height()}); });
}

}

extern "C" rhino_status rhino_print_tile_read(const CRhinoPrintInfo* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels) noexcept {
    return values::boundary(values::main_thread_only([mode, &tile](const CRhinoPrintInfo& info, const rhino_rows& receiver) {
        return rectangle_of(tile).and_then([&](const ON_4iRect& area) {
            return mode == nullptr ? draw_tile(info, info.DisplayAttributes(), area, receiver)
                                   : values::display_attributes_of(*mode).and_then([&](const CDisplayPipelineAttributes& style) { return draw_tile(info, style, area, receiver); });
        });
    }),
        borrowed(print_info),
        values::receiver_of(pixels));
}

}
