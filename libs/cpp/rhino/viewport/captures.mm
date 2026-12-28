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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "graphics/scheduling/transients.hpp"
#include "passes.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/render/sessions.hpp"
#include "rhino/threads.hpp"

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
        : CRhinoDisplayConduit{CSupportChannels::SC_INITFRAMEBUFFER | CSupportChannels::SC_POSTPROCESSFRAMEBUFFER}, pipeline_{exact}, shot_{shot} {
        EnableConstantBinding(false);
        shot.conduits ? static_cast<void>(Bind(pipeline_)) : BindExclusive(pipeline_.VP(), true);
    }

    ~Frame_capture() override { Disable(); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) noexcept -> bool override {
        const bool outer = &pipeline == &pipeline_ && pipeline.NestLevel() == 0;
        const auto run = [&](const auto& work) { return work ? values::unpooled_catch(values::outcome_of, [&] { return work(pipeline); }) : all<values::Rhino_error>(); };
        begun_ = outer && channel == CSupportChannels::SC_INITFRAMEBUFFER ? run(shot_.before_frame) : begun_;
        captured_ = outer && channel == CSupportChannels::SC_POSTPROCESSFRAMEBUFFER ? run(shot_.in_frame) : captured_;
        return true;
    }

    auto outcome() const noexcept -> std::expected<void, values::Rhino_error> { return all(begun_, captured_); }

private:
    CRhinoDisplayPipeline& pipeline_;
    const Offscreen_shot& shot_;
    std::expected<void, values::Rhino_error> begun_{};
    std::expected<void, values::Rhino_error> captured_{std::unexpected{values::Rhino_error::missing}};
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

auto Offscreen::draw(CRhinoDoc& document, const CRhinoViewport& source, const Offscreen_shot& shot) -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error> {
    const auto& [camera, attributes, subjects, sections, focus, mask, conduits, before_frame, in_frame, after_frame] = shot;
    const auto size = camera.get().ScreenPortSize();
    const auto render = [&](const ON_ClassId& requested) {
        CDisplayPipelineAttributes style{attributes.get()};
        style.m_contextDrawToDC = CDisplayPipelineAttributes::ContextsForDrawToDC::kViewCapture;
        style.m_bDisableConduits = !conduits && !in_frame;
        style.m_bIgnoreHighlights = !subjects || style.m_bIgnoreHighlights;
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
        const auto parent = borrowed(source.DisplayPipeline());
        const bool clone = parent && parent->GetRhinoVP() == &source && parent->ClassId() == &requested;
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
            const auto bind = [&] {
                const auto window = borrowed(source.ParentView()).or_else([&] {
                    return borrowed(CRhinoDetailViewObject::Cast(CRhinoObject::FromId(document.RuntimeSerialNumber(), source.ViewportId()))).and_then([](const CRhinoDetailViewObject& detail) static {
                        return borrowed<CRhinoView>(detail.ParentPageView());
                    });
                });
                return window && drawing.SetRenderTarget(*window);
            };
            const auto* const prior = target_.DisplayPipeline() == &drawing ? &drawing : target_.AttachPipeline(&drawing);
            const ObjectArray all;
            const auto clear = boost::scope::make_scope_exit([&drawing, &all] noexcept {
                values::contain([&] { drawing.SetCustomDrawList(all); });
                values::contain([&drawing] { drawing.SetGeometrySource(nullptr); });
            });
            const bool ready = clone || bind();
            drawing.SetGeometrySource(&document);
            std::ranges::for_each(parent, [&drawing](const CRhinoDisplayPipeline& shown) { drawing.SetDpiScale(shown.DpiScale()); });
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
                        const auto resume =
                            boost::scope::make_scope_exit([saves = CRhinoDisplayPipeline::FrameBufferCaptureEnabled()] noexcept { CRhinoDisplayPipeline::EnableFrameBufferCapture(saves); });
                        CRhinoDisplayPipeline::EnableFrameBufferCapture(false);
                        Frame_capture observed{drawing, shot};
                        observed.Enable(document.RuntimeSerialNumber());
                        return require(drawing.DrawFrameBuffer(style, target_.VP(), true) && drawing.CopyBackBufferTo(bitmap_), values::Rhino_error::declined).and_then([&] {
                            return observed.outcome();
                        });
                    };
                    return in_frame ? record() : paint_frame();
                })
                .and_then([&] { return after_frame ? after_frame(drawing) : all<values::Rhino_error>(); });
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

auto show_renderer(const CRhinoViewport& source, const CDisplayPipelineAttributes& style) -> std::expected<void, values::Rhino_error> {
    return pipeline_of(source).and_then([&](CRhinoDisplayPipeline& shown) {
        const auto hosted = [&] {
            const auto renderer = shown.RealtimeDisplayMode();
            return renderer != nullptr && (ON_UuidIsNil(style.RealtimeDisplayId()) || renderer->ClassId() == style.RealtimeDisplayId());
        };
        return require(hosted() || (shown.DrawFrameBuffer(style, source.VP(), true) && hosted()), values::Rhino_error::missing);
    });
}

auto rendered_light(const CRhinoDisplayPipeline& drawn, const rhino_pixels& light) -> std::expected<void, values::Rhino_error> {
    const auto renderer = drawn.RealtimeDisplayMode();
    return require(renderer != nullptr && renderer->Parent() != nullptr, values::Rhino_error::missing)
        .and_then([&] { return require(renderer->IsCompleted(), values::Rhino_error::declined); })
        .and_then([&] { return present(renderer->RenderWindow(), values::Rhino_error::unsupported); })
        .and_then([&](IRhRdkRenderWindow& window) { return render::read_channel(window, IRhRdkRenderWindow::chanRGBA, light); })
        .and_then([&] { return values::elements_of(static_cast<const float*>(light.data), light.length / sizeof(float)); })
        .and_then([](std::span<const float> samples) static { return require(std::ranges::any_of(samples, [](float sample) static { return sample > 0.0F; }), values::Rhino_error::failed); });
}

auto capture_layer(CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style, const rhino_view_capture& request, const rhino_rows& receiver)
    -> std::expected<void, values::Rhino_error> {
    const auto size = view.m_vp.ScreenPortSize();
    const rhino_region whole{.x = 0, .y = 0, .width = size.cx, .height = size.cy};
    const bool renders = hosts_renderer(style);
    const auto publish = [&receiver](const rhino_view_image& image) { values::deliver(receiver, std::views::single(image)); };
    const auto publish_pixels = [&](rhino_view_image image) {
        return [&, image](const rhino_pixels& pixels) mutable {
            return require(pixels.region.width == size.cx && pixels.region.height == size.cy, values::Rhino_error::mismatched).transform([&] {
                image.pixels = pixels;
                publish(image);
            });
        };
    };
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
    const auto picture_as = [&](rhino_view_image image) { return [&, image](const CRhinoDib& picture) { return values::read_dib_pixels(picture, std::nullopt, publish_pixels(image)); }; };
    const auto draw_picture = [&] { return shoot({.camera = view.m_vp, .attributes = style, .focus = view, .conduits = request.conduits}, picture_as({.gamma = gamma_of(document, style)})); };
    const auto light_in = [&](void* data) {
        constexpr auto pixel = sizeof(std::array<float, 4>);
        const auto row = static_cast<std::size_t>(size.cx) * pixel;
        return rhino_pixels{
            .data = data,
            .length = static_cast<std::size_t>(size.cy) * row,
            .stride = row,
            .region = whole,
            .format = rhino_pixel_format_rgba32f,
            .pixel_size = pixel,
            .bottom_up = false,
            .reserved = {}
        };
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
                .and_then([&] { return graphics::scheduling::buffer({.device = device}, light_in(nullptr).length, MTLResourceStorageModeShared).transform_error(refusal_of); })
                .and_then([&](id<MTLBuffer> made) {
                    sums = made;
                    return Light_sum::on(device);
                })
                .and_then([&](Light_sum& light) { return light.add(pass, sums, static_cast<std::uint32_t>(size.cx)); });
        };
        const auto gather = [&](CRhinoDisplayPipeline& drawn) { return draw_in_pass(drawn, sum); };
        return shoot({.camera = view.m_vp, .attributes = deep, .focus = view, .conduits = request.conduits, .before_frame = keep_linear, .in_frame = gather},
            [&](const CRhinoDib&) { return build_from<values::Rhino_error>([&] { publish({.pixels = light_in(sums.contents), .gamma = 1.0}); }); });
    };
    const auto render_picture = [&] {
        const auto samples = request.samples > 0 ? request.samples : style.RealtimeRenderPasses();
        CDisplayPipelineAttributes sampled{style};
        sampled.SetRealtimeRenderPasses(samples);
        sampled.SetShowRealtimeRenderProgressBar(samples > 0);
        std::vector<std::array<float, 4>> radiance;
        return values::product_of(std::array{static_cast<std::size_t>(size.cx), static_cast<std::size_t>(size.cy)}).and_then([&](std::size_t count) {
            radiance.resize(count);
            const auto light = light_in(radiance.data());
            const auto rendered = [&](const CRhinoDib& picture) {
                return request.layer == rhino_view_layer_light ? build_from<values::Rhino_error>([&] { publish({.pixels = light, .gamma = 1.0, .samples = samples}); })
                                                               : std::invoke(picture_as({.gamma = 1.0, .samples = samples, .post_processed = true}), picture);
            };
            const auto keep_light = [&](CRhinoDisplayPipeline& drawn) { return rendered_light(drawn, light); };
            return viewport_in(document, request.viewport).and_then([&](const CRhinoViewport& source) { return show_renderer(source, sampled); }).and_then([&] {
                return shoot({.camera = view.m_vp, .attributes = sampled, .focus = view, .conduits = true, .after_frame = keep_light}, rendered);
            });
        });
    };
    const auto draw_masked = [&] {
        return shaded().and_then(
            [&](const CDisplayPipelineAttributes& solid) { return shoot({.camera = view.m_vp, .attributes = solid, .mask = request.mask, .conduits = request.conduits}, picture_as({.gamma = 1.0})); });
    };
    const auto measure = [&] {
        return shaded().and_then([&](const CDisplayPipelineAttributes& solid) {
            std::vector<float> distances;
            const auto collect = [&](CRhinoDisplayPipeline& drawn) { return camera_distances(drawn, size).transform([&](std::vector<float> found) { distances = std::move(found); }); };
            return shoot({.camera = view.m_vp, .attributes = solid, .conduits = request.conduits, .in_frame = collect},
                [&](const CRhinoDib&) { return build_from<values::Rhino_error>([&] { publish({.pixels = {.region = whole}, .distances = distances.data(), .gamma = 1.0}); }); });
        });
    };
    return values::visit_enumerator(request.layer,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_view_layer_picture>) { return renders ? require(request.conduits, values::Rhino_error::unsupported).and_then(render_picture) : draw_picture(); },
            [&](magic_enum::enum_constant<rhino_view_layer_light>) {
                return renders ? render_picture() : require(shades_linear(document, style), values::Rhino_error::unsupported).and_then(draw_light);
            },
            [&](magic_enum::enum_constant<rhino_view_layer_mask>) { return draw_masked(); },
            [&](magic_enum::enum_constant<rhino_view_layer_lines>) {
                return draw_lines(document, view, style, request, [&](const rhino_pixels& pixels) { return build_from<values::Rhino_error>([&] { publish({.pixels = pixels, .gamma = 1.0}); }); });
            },
            [&](magic_enum::enum_constant<rhino_view_layer_depth>) { return measure(); }
        });
}

auto capture_view(const rhino_view_capture& request, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const bool over = request.lines_over != nullptr;
    return all(values::require_main_thread(), require(over ? request.layer == rhino_view_layer_lines : receiver.receive != nullptr, values::Rhino_error::invalid)).and_then([&] {
        return build_from([&](CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& style) { return capture_layer(document, view, style, request, receiver); },
            values::document_of(request.document),
            render::view_of(request.view),
            request.description == nullptr ? values::display_attributes_of(request.mode) : present<const CDisplayPipelineAttributes>(request.description->m_pAttrs, values::Rhino_error::missing));
    });
}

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
    return values::boundary(
        [mode, &tile](const CRhinoPrintInfo& info, const rhino_rows& receiver) {
            return values::require_main_thread().and_then([&tile] { return rectangle_of(tile); }).and_then([&](const ON_4iRect& area) {
                return mode == nullptr ? draw_tile(info, info.DisplayAttributes(), area, receiver)
                                       : values::display_attributes_of(*mode).and_then([&](const CDisplayPipelineAttributes& style) { return draw_tile(info, style, area, receiver); });
            });
        },
        borrowed(print_info),
        values::receiver_of(pixels));
}

}
