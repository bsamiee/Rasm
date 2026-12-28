#include "captures.h"

#import <Metal/Metal.h>
#include <RhRdkPlugIn.h>
#include <RhinoSdkRenderOverlays.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <limits>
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
#include "displays.hxx"
#include "graphics/scheduling/transients.hxx"
#include "passes.hxx"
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

constexpr int half_float_range = 1;
constexpr int line_depth = sizeof(std::uint32_t) * CHAR_BIT;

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

    explicit Light_sum(id<MTLLibrary> library)
        : stage{.vertex = [library newFunctionWithName:@"rhino_light_vertex"], .fragment = [library newFunctionWithName:@"rhino_light_fragment"], .destination = MTLBlendFactorOne},
          pipelines{library.device} {}

    static auto on(id<MTLDevice> device) -> std::expected<std::reference_wrapper<Light_sum>, values::Rhino_error> {
        [[clang::no_destroy]] static std::optional<Light_sum> held;
        const bool ready = held && held->pipelines.device() == device;
        return (ready ? all<values::Rhino_error>() : library_of(device).transform([](id<MTLLibrary> library) static { held.emplace(library); })).transform([] static { return std::ref(*held); });
    }

    auto add(const Pass& pass, id<MTLBuffer> sums, std::uint32_t width) -> std::expected<void, values::Rhino_error> {
        const float share = 1.0F / static_cast<float>(pass.format.samples);
        return pipelines.bind(pass, stage).transform([&] {
            [pass.encoder setFragmentBuffer:sums offset:0U atIndex:0U];
            [pass.encoder setFragmentBytes:&width length:sizeof(width) atIndex:1U];
            [pass.encoder setFragmentBytes:&share length:sizeof(share) atIndex:2U];
            [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:3U];
        });
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OFFSCREEN]

namespace {

auto scale_items(CDisplayPipelineAttributes& style, const CRhinoViewport& source, float scale) -> void {
    std::ranges::for_each(borrowed(source.DisplayPipeline()), [&](const CRhinoDisplayPipeline& shown) { style.m_dpi_scale_override = shown.DpiScale() * scale; });
}

auto bind_window(CRhinoDisplayPipeline& drawing, CRhinoDoc& document, const CRhinoViewport& source) -> bool {
    const auto window = borrowed(source.ParentView()).or_else([&] {
        return borrowed(CRhinoDetailViewObject::Cast(CRhinoObject::FromId(document.RuntimeSerialNumber(), source.ViewportId()))).and_then([](const CRhinoDetailViewObject& detail) static {
            return borrowed<CRhinoView>(detail.ParentPageView());
        });
    });
    return window && drawing.SetRenderTarget(*window);
}

auto scale_of(const rhino_view_capture& request) -> float { return request.screen_scale > 0.0F ? request.screen_scale : 1.0F; }

}

auto Offscreen::draw(CRhinoDoc& document, const CRhinoViewport& source, const Offscreen_shot& shot) -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error> {
    const auto& [camera, attributes, host, subjects, sections, focus, mask, context, scale, conduits, before_frame, in_frame] = shot;
    const auto size = camera.get().ScreenPortSize();
    const auto render = [&](const ON_ClassId& requested) {
        CDisplayPipelineAttributes style{attributes.get()};
        style.m_contextDrawToDC = context;
        style.m_bDisableConduits = !conduits && !in_frame;
        style.m_bIgnoreHighlights = !subjects || style.m_bIgnoreHighlights;
        scale_items(style, source, scale);
        CRhinoViewport posed;
        posed.CopyFrom(source, true, false);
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
        const auto release = boost::scope::make_scope_exit([this] noexcept {
            values::contain([this] { target_.AttachPipeline(nullptr); });
            values::contain([this] { target_.CopyFrom(CRhinoViewport{}, true, true); });
        });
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
                        return mask ? draw_mask(drawing, bitmap_, style, size, *mask)
                                    : require(bitmap_.ReuseDib(size.cx, size.cy, std::numeric_limits<std::uint32_t>::digits, false) && drawing.DrawToDib(bitmap_, size.cx, size.cy, style),
                                          values::Rhino_error::declined);
                    };
                    const auto record = [&] {
                        const auto resume = boost::scope::make_scope_exit([&drawing, saves = CRhinoDisplayPipeline::FrameBufferCaptureEnabled(), prints = drawing.IsPrinting()] noexcept {
                            CRhinoDisplayPipeline::EnableFrameBufferCapture(saves);
                            drawing.SetPrintingMode(prints);
                        });
                        CRhinoDisplayPipeline::EnableFrameBufferCapture(false);
                        drawing.SetPrintingMode(context == CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset);
                        Frame_capture observed{drawing, shot};
                        observed.Enable(document.RuntimeSerialNumber());
                        return require(drawing.DrawFrameBuffer(style, target_.VP(), true) && drawing.CopyBackBufferTo(bitmap_), values::Rhino_error::declined).and_then([&] {
                            return observed.outcome();
                        });
                    };
                    return before_frame || in_frame ? record() : paint_frame();
                });
        };
        return (sections.empty() && !focus ? all<values::Rhino_error>() : arrange())
            .and_then([&] { return set_camera(posed, camera, source.ViewportId(), point.IsValid() ? point : source.Target(), false); })
            .and_then(prepare)
            .and_then(paint)
            .transform([&] {
                pipeline_ = clone ? std::move(active) : nullptr;
                return std::ref(bitmap_);
            });
    };
    return require(drawable(size), values::Rhino_error::out_of_range).and_then([&] { return present(attributes.get().Pipeline(), values::Rhino_error::unsupported); }).and_then(render);
}

// --- [LINES]

namespace {

auto with_lines(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags features, auto use)
    -> std::expected<void, values::Rhino_error> {
    constexpr auto sections = std::to_underlying(rhino_overlay_features_flags_section_fill) | std::to_underlying(rhino_overlay_features_flags_section_boundary);
    const auto extent = view.m_vp.ScreenPortSize();
    const auto flags = std::to_underlying(features);
    const bool combine = (flags & std::to_underlying(rhino_overlay_features_flags_edges)) == 0U || (flags & sections) != 0U;
    CRhinoRenderOverlays overlays{document};
    CRhinoDib lines;
    return require(overlays.CreateOverlays(view, attributes, extent.cx, extent.cy, flags, combine), values::Rhino_error::failed)
        .and_then([&] { return require(overlays.GetOverlay(lines, flags) && lines.IsAllocated(), values::Rhino_error::missing); })
        .and_then([&] { return require(lines.Width() == extent.cx && (lines.Height() == extent.cy || lines.Height() == -extent.cy), values::Rhino_error::mismatched); })
        .and_then([&] { return require(lines.ColorDepth() == line_depth, values::Rhino_error::unsupported); })
        .and_then([&] { return use(overlays, std::as_const(lines)); });
}

auto combine_lines(CRhinoRenderOverlays& overlays, const CRhinoDib& lines, const rhino_pixels& picture) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = picture.region;
    const auto lay = [&](const CRhinoDib& source) {
        CRhinoDib image{width, height, line_depth};
        return values::write_dib_pixels(image, std::bind_front(values::copy_pixels, std::cref(picture)))
            .and_then([&] { return require(overlays.CombineOverlays(source, image), values::Rhino_error::declined); })
            .and_then([&] { return values::read_dib_pixels(image, std::nullopt, std::bind_back(values::copy_pixels, std::cref(picture))); });
    };
    const auto lay_part = [&] {
        CRhinoDib part{width, height, line_depth};
        return require(part.BitBlt({0, 0, width, height}, lines, {left, top}), values::Rhino_error::declined).and_then([&] { return lay(part); });
    };
    return lines.Width() == width && std::abs(lines.Height()) == height ? lay(lines) : lay_part();
}

auto draw_lines(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, const auto& publish)
    -> std::expected<void, values::Rhino_error> {
    const auto extent = view.m_vp.ScreenPortSize();
    const auto over = [&](const rhino_pixels& picture, rhino_overlay_features_flags features) {
        return require(render::fits(picture.region, extent), values::Rhino_error::out_of_range)
            .and_then([&] {
                return features == rhino_overlay_features_flags_none
                           ? all<values::Rhino_error>()
                           : with_lines(document, view, style, features, [&](CRhinoRenderOverlays& overlays, const CRhinoDib& lines) { return combine_lines(overlays, lines, picture); });
            })
            .and_then([&] { return publish(picture); });
    };
    const auto blank = [&] {
        const auto clear = [](const rhino_pixels& pixels) static {
            return values::rows_of(pixels).transform([](auto rows) static { std::ranges::for_each(rows, [](std::span<std::byte> row) static { std::ranges::fill(row, std::byte{}); }); });
        };
        CRhinoDib lines{extent.cx, extent.cy, line_depth};
        return values::write_dib_pixels(lines, clear).and_then([&] { return values::read_dib_pixels(lines, std::nullopt, publish); });
    };
    const auto alone = [&](rhino_overlay_features_flags features) {
        const auto drawn = [&](const CRhinoRenderOverlays&, const CRhinoDib& lines) { return values::read_dib_pixels(lines, std::nullopt, publish); };
        return features == rhino_overlay_features_flags_none ? blank() : with_lines(document, view, style, features, drawn);
    };
    return require(extent.cx > 0 && extent.cy > 0, values::Rhino_error::out_of_range)
        .and_then([&] { return values::flag_set_of(request.features); })
        .and_then([&](rhino_overlay_features_flags features) { return request.lines_over != nullptr ? over(*request.lines_over, features) : alone(features); });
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

auto hosts_renderer(const CDisplayPipelineAttributes& style) -> bool { return !ON_UuidIsNil(style.RealtimeDisplayId()) || style.Id() == CRhinoDisplayAttrsMgr::RaytracedModeId(); }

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

class View_render {
public:
    View_render(const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request)
        : view_{view},
          style_{style},
          viewport_{request.viewport},
          document_{request.document},
          samples_{request.samples > 0 ? request.samples : style.RealtimeRenderPasses()},
          scale_{scale_of(request)},
          conduits_{request.conduits} {
        style_.SetRealtimeRenderPasses(samples_);
        style_.SetShowRealtimeRenderProgressBar(samples_ > 0);
    }

    ~View_render() { stop(); }

    View_render(View_render&&) = delete("a render owns the pipeline its renderer draws for");
    auto operator=(View_render&&) -> View_render& = delete("a render owns the pipeline its renderer draws for");

    auto start(CDisplayPipelineAttributes::ContextsForDrawToDC context) -> std::expected<void, values::Rhino_error> {
        CDisplayPipelineAttributes unshared{style_};
        unshared.SetRealtimeRenderPasses(std::numeric_limits<int>::max());
        const auto state_samples = [samples = samples_](CRhinoDisplayPipeline& drawn) {
            return present(drawn.m_pDisplayAttrs, values::Rhino_error::missing).transform([samples](CDisplayPipelineAttributes& used) { used.SetRealtimeRenderPasses(samples); });
        };
        const auto draw = [&](CRhinoDoc& document, const CRhinoViewport& source) {
            return host(document, source).and_then([&] {
                return target_.draw(document,
                    source,
                    {.camera = view_.m_vp,
                        .attributes = unshared,
                        .parent = borrowed(root_.get()),
                        .focus = view_,
                        .context = context,
                        .scale = scale_,
                        .conduits = true,
                        .before_frame = state_samples});
            });
        };
        return events::on_close_document([this](CRhinoDoc&) { stop(); }, document_)
            .and_then([&](events::Close_listener listener) {
                closing_ = std::move(listener);
                return with_viewport(document_, viewport_, draw);
            })
            .and_then([this](const CRhinoDib&) { return values::open_document(document_); })
            .and_then([this](const CRhinoDoc&) {
                const auto renderer = target_.renderer();
                return require(
                    renderer != nullptr && renderer->Parent() != nullptr && renderer->Parent()->PipelineRuntimeSerialNumber() == root_->RuntimeSerialNumber() && renderer->IsRendererStarted(),
                    values::Rhino_error::failed);
            });
    }

    auto read(rhino_view_layer layer, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
        const auto renderer = target_.renderer();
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

private:
    auto host(CRhinoDoc& document, const CRhinoViewport& source) -> std::expected<void, values::Rhino_error> {
        parent_.CopyFrom(source, source.View().m_view_type == ON::nested_view_type, false);
        root_.reset(style_.NewDisplayPipeline());
        return present(root_.get(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& pipeline) {
            return require(bind_window(pipeline, document, source) && parent_.AttachPipeline(&pipeline) == nullptr && pipeline.GetRhinoVP() == &parent_, values::Rhino_error::mismatched)
                .and_then([&] {
                    std::ranges::for_each(borrowed(source.DisplayPipeline()), [&](const CRhinoDisplayPipeline& shown) { pipeline.CopyBindingsFrom(shown); });
                    pipeline.SetGeometrySource(&document);
                    CDisplayPipelineAttributes opening{style_};
                    opening.m_contextDrawToDC = CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset;
                    opening.m_bDisableConduits = false;
                    opening.SetRealtimeRenderPasses(1);
                    opening.SetShowRealtimeRenderProgressBar(false);
                    return require(pipeline.DrawFrameBuffer(opening, parent_.VP(), true, false), values::Rhino_error::declined);
                })
                .and_then([&] {
                    const auto renderer = pipeline.RealtimeDisplayMode();
                    return require(renderer != nullptr && (ON_UuidIsNil(style_.RealtimeDisplayId()) || renderer->ClassId() == style_.RealtimeDisplayId()), values::Rhino_error::missing);
                });
        });
    }

    auto stop() noexcept -> void {
        const auto shutdown = [](const std::shared_ptr<RhRdk::Realtime::DisplayMode>& renderer) static {
            std::ranges::for_each(borrowed(renderer.get()), &RhRdk::Realtime::DisplayMode::ShutdownRenderer);
        };
        values::contain([&] { shutdown(target_.renderer()); });
        values::contain([this] { target_.close(); });
        values::contain([&] { std::ranges::for_each(borrowed(root_.get()), [&](const CRhinoDisplayPipeline& pipeline) { shutdown(pipeline.RealtimeDisplayMode()); }); });
        values::contain([this] { parent_.AttachPipeline(nullptr); });
        values::contain([this] { root_.reset(); });
    }

    auto answer(const rhino_rows& receiver, const rhino_pixels& pixels, bool post_processed) const -> std::expected<void, values::Rhino_error> {
        return values::answer(receiver, rhino_view_image{.pixels = pixels, .gamma = 1.0, .samples = samples_, .post_processed = post_processed});
    }

    auto read_drawn(const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
        return with_viewport(document_, viewport_, [&](CRhinoDoc& document, const CRhinoViewport& source) {
            return require(target_.follows(parent_), values::Rhino_error::mismatched).and_then([&] {
                return target_.draw(document, source, {.camera = view_.m_vp, .attributes = style_, .parent = borrowed(root_.get()), .focus = view_, .scale = scale_, .conduits = true});
            });
        }).and_then([&](const CRhinoDib& picture) { return read_picture(picture, view_.m_vp.ScreenPortSize(), [&](const rhino_pixels& pixels) { return answer(receiver, pixels, true); }); });
    }

    auto read_light(RhRdk::Realtime::DisplayMode& drawn, const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error> {
        const auto size = view_.m_vp.ScreenPortSize();
        return values::product_of(std::array{static_cast<std::size_t>(size.cx), static_cast<std::size_t>(size.cy)}).and_then([&](std::size_t count) {
            std::vector<std::array<float, 4>> radiance(count);
            const auto light = light_in(size, radiance.data());
            const auto lit = [](const std::array<float, 4>& pixel) static { return std::ranges::any_of(pixel, [](float sample) static { return sample > 0.0F; }); };
            return present(drawn.RenderWindow(), values::Rhino_error::unsupported)
                .and_then([&](IRhRdkRenderWindow& window) { return render::read_channel(window, IRhRdkRenderWindow::chanRGBA, light); })
                .and_then([&] { return require(std::ranges::any_of(radiance, lit), values::Rhino_error::failed); })
                .and_then([&] { return answer(receiver, light, false); });
        });
    }

    ON_3dmView view_;
    CDisplayPipelineAttributes style_;
    rhino_uuid viewport_;
    std::uint32_t document_;
    int samples_;
    float scale_;
    bool conduits_;
    CRhinoViewport parent_{};
    std::unique_ptr<CRhinoDisplayPipeline> root_{};
    Offscreen target_{};
    events::Close_listener closing_{};
};

namespace {

auto capture_layer(CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, const rhino_rows& receiver)
    -> std::expected<void, values::Rhino_error> {
    const auto size = view.m_vp.ScreenPortSize();
    const rhino_region whole{.x = 0, .y = 0, .width = size.cx, .height = size.cy};
    const bool renders = hosts_renderer(style);
    const auto publish = [&receiver](const rhino_view_image& image) { return values::answer(receiver, image); };
    const auto shaded = [&] {
        return renders ? values::display_attributes_of(std::bit_cast<rhino_uuid>(CRhinoDisplayAttrsMgr::RenderedModeId()))
                       : std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, values::Rhino_error>{std::cref(style)};
    };
    const auto shoot = [&](const Offscreen_shot& shot, auto take) {
        return viewport_in(document, request.viewport).and_then([&](const CRhinoViewport& source) {
            Offscreen target;
            return target.draw(document, source, shot).and_then([&](const CRhinoDib& picture) { return take(picture); });
        });
    };
    const auto picture_with = [&](double gamma) {
        return [&, gamma](const CRhinoDib& picture) { return read_picture(picture, size, [&](const rhino_pixels& pixels) { return publish({.pixels = pixels, .gamma = gamma}); }); };
    };
    const auto draw_picture = [&] {
        return shoot({.camera = view.m_vp, .attributes = style, .focus = view, .scale = scale_of(request), .conduits = request.conduits}, picture_with(gamma_of(document, style)));
    };
    const auto draw_light = [&] {
        CDisplayPipelineAttributes deep{style};
        deep.SetDynamicRangeQuality(half_float_range);
        id<MTLBuffer> sums = nil;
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
                    return Light_sum::on(device);
                })
                .and_then([&](Light_sum& light) { return light.add(pass, sums, static_cast<std::uint32_t>(size.cx)); });
        };
        const auto gather = [&](CRhinoDisplayPipeline& drawn) { return draw_in_pass(drawn, sum); };
        return shoot({.camera = view.m_vp, .attributes = deep, .focus = view, .scale = scale_of(request), .conduits = request.conduits, .before_frame = keep_linear, .in_frame = gather},
            [&](const CRhinoDib&) { return publish({.pixels = light_in(size, sums.contents), .gamma = 1.0}); });
    };
    const auto render_view = [&] {
        View_render render{view, style, request};
        return render.start(CDisplayPipelineAttributes::ContextsForDrawToDC::kViewCapture).and_then([&] { return render.read(request.layer, receiver); });
    };
    const auto draw_masked = [&] {
        return shaded().and_then([&](const CDisplayPipelineAttributes& solid) {
            return shoot({.camera = view.m_vp, .attributes = solid, .mask = request.mask, .scale = scale_of(request), .conduits = request.conduits}, picture_with(1.0));
        });
    };
    const auto measure = [&] {
        return shaded().and_then([&](const CDisplayPipelineAttributes& solid) {
            std::vector<float> distances;
            const auto collect = [&](CRhinoDisplayPipeline& drawn) { return camera_distances(drawn, size).transform([&](std::vector<float> found) { distances = std::move(found); }); };
            return shoot({.camera = view.m_vp, .attributes = solid, .conduits = request.conduits, .in_frame = collect},
                [&](const CRhinoDib&) { return publish({.pixels = {.region = whole}, .distances = distances.data(), .gamma = 1.0}); });
        });
    };
    return values::visit_enumerator(request.layer,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_view_layer_picture>) { return renders ? require(request.conduits, values::Rhino_error::unsupported).and_then(render_view) : draw_picture(); },
            [&](magic_enum::enum_constant<rhino_view_layer_light>) { return renders ? render_view() : require(shades_linear(document, style), values::Rhino_error::unsupported).and_then(draw_light); },
            [&](magic_enum::enum_constant<rhino_view_layer_mask>) { return draw_masked(); },
            [&](magic_enum::enum_constant<rhino_view_layer_lines>) {
                CDisplayPipelineAttributes used{style};
                const auto found = viewport_in(document, request.viewport);
                const auto shown = borrowed(found ? &found->get() : nullptr);
                std::ranges::for_each(shown, [&](const CRhinoViewport& source) { scale_items(used, source, scale_of(request)); });
                return draw_lines(document, view, used, request, [&](const rhino_pixels& pixels) { return publish({.pixels = pixels, .gamma = 1.0}); });
            },
            [&](magic_enum::enum_constant<rhino_view_layer_depth>) { return measure(); }
        });
}

auto with_view(const rhino_view_capture& request, auto use) {
    return build_from(std::move(use),
        values::document_of(request.document),
        render::view_of(request.view),
        request.description == nullptr ? values::display_attributes_of(request.mode)
                                       : values::display_attributes_of(*request.description).transform([](const CDisplayPipelineAttributes& stated) static { return std::cref(stated); }));
}

auto capture_view(const rhino_view_capture& request, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const bool over = request.lines_over != nullptr;
    return require(over ? request.layer == rhino_view_layer_lines : receiver.receive != nullptr, values::Rhino_error::invalid).and_then([&] {
        return with_view(request, [&](CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style) { return capture_layer(document, view, style, request, receiver); });
    });
}

}

auto start_render(Displays& displays, const rhino_view_capture& request) -> std::expected<rhino_handle, values::Rhino_error> {
    return with_view(request, [&](const CRhinoDoc&, const ON_3dmView& view, const CDisplayPipelineAttributes& style) {
        return require(hosts_renderer(style), values::Rhino_error::unsupported).and_then([&] {
            auto render = std::make_shared<View_render>(view, style, request);
            return render->start(CDisplayPipelineAttributes::ContextsForDrawToDC::kUnset).and_then([&] { return displays.renders.emplace(std::move(render)); });
        });
    });
}

auto read_render(const Displays& displays, const rhino_rows& receiver, rhino_handle render, rhino_view_layer layer) -> std::expected<void, values::Rhino_error> {
    return displays.renders.copy(render).and_then([&](const std::shared_ptr<View_render>& held) { return held->read(layer, receiver); });
}

extern "C" rhino_status rhino_view_capture_read(const rhino_view_capture* capture, rhino_rows images) noexcept {
    return values::boundary([&images](const rhino_view_capture& request) { return capture_view(request, images); }, borrowed(capture));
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
