#include "frames.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#import <Metal/Metal.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <rhinoSdkChannelAttributes.h>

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
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/threads.hxx"
#include "rhino/views.h"

#include "displays.hxx"
#include "passes.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

// --- [TYPES] ---------------------------------------------------------------------------

struct rhino_prior_frame {
    static inline thread_local rhino_prior_frame* current{};
    CRhinoDisplayPipeline* pipeline;
    rhino::viewport::Frame_pass pass;
    rhino_prior_frame* outer{};
    rhino_frame_push_flags flags;
    std::vector<std::function<std::expected<void, rhino::values::Rhino_error>()>> actions{};

    rhino_prior_frame(CRhinoDisplayPipeline& target, rhino_frame_push_flags requested)
        : pipeline{&target}, pass{target}, flags{requested} {}

    auto remember(auto reverse) -> void {
        actions.emplace_back([undo = std::move(reverse)] { return build_from<rhino::values::Rhino_error>(std::cref(undo)); });
    }

    auto acquire(auto operation, auto reverse) -> std::expected<void, rhino::values::Rhino_error> {
        remember(std::move(reverse));
        auto unclaimed = boost::scope::make_scope_exit([this] noexcept { actions.pop_back(); });
        return build_from<rhino::values::Rhino_error>(std::move(operation)).transform([&] { unclaimed.set_active(false); });
    }

    static auto saved(const CRhinoDisplayEngine& engine, rhino_frame_push_flags flag) noexcept -> bool {
        return std::ranges::any_of(rhino::values::linked(borrowed(current), &rhino_prior_frame::outer),
            [&](const rhino_prior_frame& scope) { return scope.pass.engine == &engine && magic_enum::enum_flags_test(scope.flags, flag); });
    }

    auto restore() noexcept -> std::expected<void, rhino::values::Rhino_error> {
        return std::ranges::fold_left(std::exchange(actions, {}) | std::views::reverse, all<rhino::values::Rhino_error>(), [](auto first, auto& undo) static {
            const auto result = rhino::values::unpooled_catch(rhino::values::outcome_of, undo);
            return first ? result : first;
        });
    }
};

namespace rhino::viewport {

namespace {

struct Layout {
    ON_2iSize full;
    ON_4iRect tile;

    static auto tiled(const CRhinoDisplayPipeline& pipeline, ON_2iSize size) -> std::optional<Layout> {
        const auto read = [&] {
            Layout layout{.full = size, .tile = ON_4iRect::Zero};
            pipeline.GetTiledFrameInfo(layout.full, layout.tile);
            return layout;
        };
        return pipeline.m_nLayoutWidth > 0 && pipeline.m_nLayoutHeight > 0 ? std::optional{read()} : std::nullopt;
    }
};

struct Scale {
    double density;
    double dpi;
    double pixels;
    std::optional<double> print_width;

    static auto of(float factor) -> Scale {
        const double density = factor > 0.0F ? static_cast<double>(factor) : 1.0;
        const double screen = 96.0 * density;
        const auto print = borrowed(CRhinoPrintInfo::GetActiveDrawPrintInfo());
        const double dpi = print.transform(&CRhinoPrintInfo::ScaledDPI).value_or(screen);
        return {.density = density, .dpi = dpi, .pixels = dpi / screen, .print_width = print.transform([](const CRhinoPrintInfo& info) static { return info.m_print_width_scale; })};
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

auto drawable(ON_2iSize size) -> bool {
    constexpr auto max_pixels = std::numeric_limits<DWORD>::max() / sizeof(std::uint32_t);
    return size.cx > 0 && size.cy > 0 && static_cast<std::uint64_t>(size.cx) * static_cast<std::uint64_t>(size.cy) <= max_pixels;
}

auto deliver_image(const CRhinoDib& image, const rhino_rows& receiver, std::optional<ON_2iSize> size) -> std::expected<void, values::Rhino_error> {
    return values::read_dib_pixels(image, [&receiver](const rhino_pixels& block) { return values::answer(receiver, block); }, size);
}

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error> {
    const bool wires = request.kind == rhino_frame_mask_kind_wires_alpha || request.kind == rhino_frame_mask_kind_wires;
    return require(drawable(size) && (!wires || request.scale > 0), values::Rhino_error::out_of_range).and_then([&] {
        const auto mask = values::color_of(request.mask);
        const auto background = values::color_of(request.background);
        const auto rendered = [](bool ok) static { return require(ok, values::Rhino_error::declined); };
        return values::visit_enumerator(request.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_frame_mask_kind_wires_alpha>) {
                    return rendered(pipeline.GetWiresAlphaMask(drawn, size.cx, size.cy, attributes, request.scale, mask, background));
                },
                [&](magic_enum::enum_constant<rhino_frame_mask_kind_objects_alpha>) { return rendered(pipeline.GetObjectsAlphaMask(drawn, size.cx, size.cy, attributes, mask, background)); },
                [&](magic_enum::enum_constant<rhino_frame_mask_kind_wires>) { return rendered(pipeline.GetWiresMask(drawn, size.cx, size.cy, attributes, request.scale, background)); },
                [&](magic_enum::enum_constant<rhino_frame_mask_kind_specular>) { return rendered(pipeline.GetSpecularMask(drawn, size.cx, size.cy, attributes, request.ignores_transparency)); }
            });
    });
}

auto whole_port_of(const CRhinoDisplayPipeline& pipeline, const ON_4iRect& port) -> ON_4iRect {
    const auto tiled = pipeline.InDetailViewDraw() == nullptr ? Layout::tiled(pipeline, pipeline.GetFrameSize()) : std::nullopt;
    return tiled
        .transform([](const Layout& layout) static {
            const auto& [full, tile] = layout;
            return ON_4iRect{-tile.left, -tile.top, full.cx - tile.left, full.cy - tile.top};
        })
        .value_or(port);
}

auto pass_of(const CRhinoDisplayPipeline& pipeline) -> rhino_frame_pass {
    const auto size = pipeline.GetFrameSize();
    const auto& view = pipeline.VP();
    const auto port = screen_port_of(view);
    const auto [full, tile] = Layout::tiled(pipeline, size).value_or(Layout{.full = size, .tile = ON_4iRect::Zero});
    ON_Xform world_to_clip;
    const bool projected = view.GetXform(ON::world_cs, ON::clip_cs, world_to_clip);
    return {
        .viewport = std::bit_cast<rhino_uuid>(drawn_viewport_of(pipeline)),
        .frame_width = size.cx,
        .frame_height = size.cy,
        .channel = borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel).value_or(0U),
        .render_pass = pipeline.RenderPass(),
        .nest_level = pipeline.NestLevel(),
        .attachments = rhino_frame_attachment_source_unavailable,
        .viewport_port =
            port ? rhino_region{.x = std::min(port->left, port->right), .y = std::min(port->top, port->bottom), .width = view.ScreenPortWidth(), .height = view.ScreenPortHeight()} : rhino_region{},
        .world_to_clip = std::bit_cast<rhino_xform>(projected ? world_to_clip : ON_Xform::Unset),
        .screen_port = port.value_or(rhino_frame_screen_port{}),
        .framebuffer_origin = {.x = tile.left, .y = tile.top},
        .framebuffer_width = full.cx,
        .framebuffer_height = full.cy,
        .dpi_scale = static_cast<double>(pipeline.DpiScale())
    };
}

namespace {

auto dots_per_page_unit(const CRhinoDisplayPipeline& pipeline) -> std::optional<double> {
    const ON_Viewport& camera = pipeline.VP();
    const auto across = [&camera](const CRhinoDetailViewObject& detail) -> std::optional<double> {
        const double width = detail.BoundingBox().Diagonal().x;
        return width > 0.0 ? std::optional{camera.ScreenPortWidth() / width} : std::nullopt;
    };
    const auto on_page = [&camera](const CRhinoViewport& viewport) -> std::optional<double> {
        double dots = 0.0;
        return viewport.View().m_view_type == ON::page_view_type && camera.GetWorldToScreenScale(ON_3dPoint::Origin, &dots) && dots > 0.0 ? std::optional{dots} : std::nullopt;
    };
    const auto detail = borrowed(pipeline.InDetailViewDraw());
    return detail ? detail.and_then(across) : active_viewport_of(pipeline).and_then(on_page);
}

auto dots_per_millimeter(const CRhinoDisplayPipeline& pipeline) -> std::optional<double> {
    const auto unit = borrowed(pipeline.GeometrySource()).transform([](const CRhinoDoc& document) static {
        return ON::UnitScale(document.Properties().PageUnitsAndTolerances().m_unit_system, ON::LengthUnitSystem::Millimeters);
    });
    return unit.and_then([&](double millimeters) { return dots_per_page_unit(pipeline).transform([millimeters](double dots) { return dots / millimeters; }); });
}

}

auto pixel_scale_of(const CRhinoDisplayPipeline& pipeline) -> double { return Scale::of(pipeline.DpiScale()).pixels; }

namespace {

auto frame_of(const CRhinoDisplayPipeline& pipeline, double tolerance) -> rhino_frame {
    const auto thickness = active_viewport_of(pipeline).and_then([](const CRhinoViewport& viewport) static {
        double scale = 0.0;
        return viewport.IsThickDisplayActive(&scale) ? std::optional{scale} : std::nullopt;
    });
    const auto scale = Scale::of(pipeline.DpiScale());
    const double physical = scale.dpi * ON::UnitScale(ON::LengthUnitSystem::Millimeters, ON::LengthUnitSystem::Inches);
    const double paper = dots_per_millimeter(pipeline).value_or(physical);
    const double width = scale.print_width ? physical * *scale.print_width : thickness.value_or(paper);
    const auto channel = borrowed(pipeline.ChannelAttrs());
    const bool auxiliary = pipeline.InQuickDrawSurface();
    const bool overlay = channel && !channel->m_bFramebufferCleared;
    return {
        .thickness_scale = thickness.value_or(0.0),
        .pixel_scale = scale.pixels,
        .paper_scale = paper / scale.density,
        .width_scale = width / scale.density,
        .device = nullptr,
        .command_queue = nullptr,
        .render_encoder = nullptr,
        .color_pixel_formats = {},
        .depth_pixel_format = 0U,
        .stencil_pixel_format = 0U,
        .raster_sample_count = 0U,
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .stereo_eye = static_cast<std::uint32_t>(pipeline.ActiveStereoProjection()),
        .frames_per_second = pipeline.GetFramesPerSecond(),
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_frame_flags_thick_display_active, .decoded = thickness.has_value()},
            values::Row{.encoded = rhino_frame_flags_display_precision_error_greater, .decoded = pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance)},
            values::Row{.encoded = rhino_frame_flags_requires_complete_draw, .decoded = pipeline.RequiresCompleteDraw()},
            values::Row{.encoded = rhino_frame_flags_auxiliary_pass, .decoded = auxiliary},
            values::Row{.encoded = rhino_frame_flags_overlay_redraw, .decoded = !auxiliary && overlay},
            values::Row{.encoded = rhino_frame_flags_printing, .decoded = scale.print_width.has_value()},
            values::Row{.encoded = rhino_frame_flags_view_capture, .decoded = pipeline.InViewCapture()}
        }),
        .reserved = 0U
    };
}

constexpr values::Correspondence color_formats{
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .decoded = MTLPixelFormatRGBA8Unorm},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .decoded = MTLPixelFormatRGBA16Float},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .decoded = MTLPixelFormatRGBA32Float}
};

auto drawing_frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> std::expected<rhino_frame, values::Rhino_error> {
    auto frame = frame_of(pipeline, tolerance);
    const CSupportChannels channel{borrowed(pipeline.ChannelAttrs()).transform(&CChannelAttributes::m_nActiveChannel).value_or(0U)};
    const auto size = pipeline.GetFrameSize();
    const bool overlay = magic_enum::enum_flags_test(frame.flags, rhino_frame_flags_overlay_redraw);
    const bool auxiliary = magic_enum::enum_flags_test(frame.flags, rhino_frame_flags_auxiliary_pass);
    constexpr auto objects = CSupportChannels::SC_PREDRAWOBJECTS | CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS;
    constexpr auto after = CSupportChannels::SC_POSTPROCESSFRAMEBUFFER | CSupportChannels::SC_DRAWOVERLAY;
    constexpr auto drawn = objects | CSupportChannels::SC_POSTDRAWOBJECTS | CSupportChannels::SC_DRAWFOREGROUND | after;
    const auto lend = [&](const CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes) {
        const auto color = color_formats.decode(engine.DynamicRangeQuality());
        const bool resolved = !overlay && channel.Supports(after) && std::is_neq(engine.LinearWorkflow().GammaAdjustmentForPostProcessingFrameBuffer() <=> 1.0F);
        const bool technical = (overlay || channel.Supports(objects)) && CRhinoDisplayAttrsMgr::IsTechnicalMode(&attributes);
        const __unsafe_unretained id<MTLCommandQueue> queue = pipeline.GetMetalCommandQueue();
        const __unsafe_unretained id<MTLDevice> device = queue.device;
        const std::array counts{resolved ? 1U : static_cast<std::uint32_t>(std::max(0, RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount)), 4U, 2U, 1U};
        const auto samples = std::ranges::find_if(counts, [device](std::uint32_t count) { return static_cast<bool>([device supportsTextureSampleCount:count]); });
        return require(color && samples != counts.end(), values::Rhino_error::unsupported).and_then([&] {
            const __unsafe_unretained id<MTLRenderCommandEncoder> encoder = pipeline.GetMetalRenderCommandEncoder();
            return require(encoder != nil && encoder.device == device, values::Rhino_error::unsupported).transform([&] {
                frame.device = (__bridge void*)device;
                frame.command_queue = (__bridge void*)queue;
                frame.render_encoder = (__bridge void*)encoder;
                frame.color_pixel_formats[0] = static_cast<std::uint32_t>(*color);
                frame.color_pixel_formats[1] = technical ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid;
                frame.depth_pixel_format = MTLPixelFormatDepth32Float_Stencil8;
                frame.stencil_pixel_format = resolved ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
                frame.raster_sample_count = *samples;
                return frame;
            });
        });
    };
    return require(!auxiliary && size.cx > 0 && size.cy > 0 && channel.Supports(overlay ? CSupportChannels::SC_DRAWOVERLAY : drawn), values::Rhino_error::unsupported).and_then([&] {
        return build_from(lend, present(pipeline.Engine(), values::Rhino_error::unsupported), present(pipeline.DisplayAttrs(), values::Rhino_error::unsupported));
    });
}

auto attributes_in(const CRhinoDisplayPipeline& pipeline, std::optional<const rhino_uuid&> mode) -> std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, values::Rhino_error> {
    return mode ? values::display_attributes_of(*mode) : present(pipeline.DisplayAttrs(), values::Rhino_error::declined);
}

auto read_image(CRhinoDisplayPipeline& pipeline, const rhino_frame_image& image, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    return values::visit_enumerator(image.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_frame_image_kind_depth>) {
                return require(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth), values::Rhino_error::declined).and_then([&] { return deliver_image(drawn, receiver); });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_selection>) {
                return selection_map_of(pipeline).and_then([&](const CRhinoDib& map) {
                    drawn = map;
                    return deliver_image(drawn, receiver);
                });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_mask>) {
                const ON_2iSize size{image.width, image.height};
                return attributes_in(pipeline, borrowed(image.mode))
                    .and_then([&](const CDisplayPipelineAttributes& attributes) { return draw_mask(pipeline, drawn, attributes, size, image.mask); })
                    .and_then([&] { return deliver_image(drawn, receiver, size); });
            }
        });
}

}

auto read_frame(CRhinoDisplayPipeline& pipeline, double tolerance, bool draws, std::optional<rhino_frame_pass&> pass) -> std::expected<rhino_frame, values::Rhino_error> {
    return all(values::require_main_thread(), values::positive(tolerance))
        .and_then([&] { return draws ? drawing_frame_of(pipeline, tolerance) : std::expected<rhino_frame, values::Rhino_error>{frame_of(pipeline, tolerance)}; })
        .transform([&](const rhino_frame& read) {
            std::ranges::for_each(pass, [&](rhino_frame_pass& out) {
                out = pass_of(pipeline);
                out.attachments = draws ? rhino_frame_attachment_source_inferred : rhino_frame_attachment_source_unavailable;
            });
            return read;
        });
}

extern "C" rhino_status rhino_frame_read(CRhinoDisplayPipeline* pipeline, double tolerance, bool draws, rhino_frame* frame, rhino_frame_pass* _Nullable pass, rhino_rows clip_planes) noexcept {
    std::ranges::fill(borrowed(pass), rhino_frame_pass{});
    return values::boundary(
        borrowed(frame),
        [=](CRhinoDisplayPipeline& target) {
            return read_frame(target, tolerance, draws, borrowed(pass)).and_then([&](const rhino_frame& read) {
                return each(values::receiver_of(clip_planes), [&target](const rhino_rows& receiver) {
                    const auto record = [](const ON_PlaneEquation& plane) static { return std::bit_cast<rhino_frame_plane>(plane); };
                    return values::answer(receiver, viewport::clip_planes(target) | std::views::transform(record) | std::ranges::to<std::vector>());
                }).transform([&read] { return read; });
            });
        },
        borrowed(pipeline));
}

extern "C" rhino_status rhino_frame_print_read(uint32_t serial, rhino_rows settings) noexcept {
    return values::boundary(values::main_thread_only([serial](const rhino_rows& receiver) {
        return require(serial == CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(), values::Rhino_error::mismatched).and_then([&] {
            const auto* const print = CRhinoPrintInfo::GetActiveDrawPrintInfo();
            return require(print != nullptr, values::Rhino_error::missing).and_then([&] { return values::answer(receiver, std::bit_cast<std::uintptr_t>(print)); });
        });
    }),
        values::receiver_of(settings));
}

extern "C" rhino_status rhino_frame_image_read(CRhinoDisplayPipeline* pipeline, const rhino_frame_image* image, rhino_rows pixels) noexcept {
    return values::boundary(values::main_thread_only(read_image), borrowed(pipeline), borrowed(image), values::receiver_of(pixels));
}

// --- [DRAWING]

namespace {

auto draw_nested(CRhinoDisplayPipeline& pipeline, const rhino_frame_nested& nested) -> std::expected<void, values::Rhino_error> {
    return attributes_in(pipeline, borrowed(nested.mode)).and_then([&](const CDisplayPipelineAttributes& found) {
        CDisplayPipelineAttributes stated{found};
        return require(pipeline.DrawNestedFrame(&stated, pipeline.m_pChannelAttrs, CSupportChannels{nested.channels}, nested.level, nested.active), values::Rhino_error::declined);
    });
}

auto draw_captured(CRhinoDisplayPipeline& pipeline, const ON_Viewport& destination, bool refresh) -> std::expected<void, values::Rhino_error> {
    return present(pipeline.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
        return require(refresh ? engine.CaptureFrame(pipeline.VP()) : engine.GetCapturedFrame() != nullptr, refresh ? values::Rhino_error::unsupported : values::Rhino_error::missing).and_then([&] {
            return require(engine.DrawCapturedFrame(destination), values::Rhino_error::unsupported);
        });
    });
}

}

extern "C" rhino_status rhino_frame_draw_nested(CRhinoDisplayPipeline* pipeline, const rhino_frame_nested* nested) noexcept {
    return values::boundary(values::main_thread_only(draw_nested), borrowed(pipeline), borrowed(nested));
}

extern "C" rhino_status rhino_frame_draw_captured(CRhinoDisplayPipeline* pipeline, const ON_Viewport* destination, bool refresh) noexcept {
    return values::boundary(values::main_thread_only(std::bind_back(draw_captured, refresh)), borrowed(pipeline), borrowed(destination));
}

// --- [CLIPPING]

auto Clipping::of(const CRhinoDisplayPipeline& pipeline) -> Clipping {
    return borrowed(pipeline.Engine())
        .transform([](const CRhinoDisplayEngine& engine) static { return Clipping{.planes = engine.ClippingPlanes(), .enabled = engine.UseClipPlanes() || engine.ClipPlaneCount() == 0}; })
        .value_or(Clipping{});
}

auto Clipping::with(const ON_UUID& id, const ON_PlaneEquation& removed) const -> Clipping {
    ON_ClippingPlaneInfo added;
    added.m_plane_equation = removed;
    added.m_plane_id = id;
    added.m_bEnabled = true;
    Clipping next{.planes = ON_SimpleArray<ON_ClippingPlaneInfo>{planes.UnsignedCount() + 1UZ}};
    next.planes.Append(added);
    next.planes.Append(planes.Count(), planes.Array());
    const auto disabled = enabled ? std::span<ON_ClippingPlaneInfo>{} : std::span{next.planes}.subspan(1UZ);
    std::ranges::for_each(disabled, [](ON_ClippingPlaneInfo& plane) static { plane.m_bEnabled = false; });
    return next;
}

auto Clipping::reaching(const CRhinoDisplayPipeline& pipeline, const ON_BoundingBox& box) const -> Clipping {
    const auto reaches = [&box](const ON_ClippingPlaneInfo& plane) {
        return plane.m_bEnabled && plane.m_plane_equation.MaximumValueAt(box) > 0.0 && plane.m_plane_equation.MinimumValueAt(box) < depth_of(plane);
    };
    const auto rows = std::ranges::fold_left(planes, 0, [](int held, const ON_ClippingPlaneInfo& plane) static { return held + (!plane.m_bEnabled ? 0 : plane.DepthEnabled() ? 2 : 1); });
    const auto limit = borrowed(pipeline.Engine()).transform([](const CRhinoDisplayEngine& engine) static { return engine.MaxClipPlanesSupported(); }).value_or(0);
    const auto ordered = [&] {
        auto next = *this;
        const auto _ = std::ranges::stable_partition(next.planes, reaches);
        return next;
    };
    return rows < limit ? *this : ordered();
}

auto Clipping::apply(CRhinoDisplayPipeline& pipeline) const -> void {
    std::ranges::for_each(borrowed(pipeline.Engine()), [&](CRhinoDisplayEngine& engine) {
        pipeline.FlushPipeline();
        engine.SetClippingPlanes(planes);
        pipeline.EnableClippingPlanes(enabled);
    });
    std::ranges::for_each(borrowed(pipeline.m_pChannelAttrs), [this](CChannelAttributes& attributes) { attributes.m_ClippingPlanes = planes; });
}

auto Object_clipping::of(const Clipping& clipping, const CRhinoObject& object) -> Object_clipping {
    const auto participating = [&object, document = object.DocumentRuntimeSerialNumber()](const ON_ClippingPlaneInfo& plane) {
        const auto held = borrowed(CRhinoClippingPlaneObject::Cast(CRhinoObject::FromId(document, plane.m_plane_id)));
        return !held || held->ObjectParticipatesWithClippingPlane(&object) ? std::optional{std::pair{std::cref(plane), held}} : std::nullopt;
    };
    const auto spares = [](const CRhinoClippingPlaneObject& held) static {
        const auto plane = held.ClippingPlane();
        return plane.ParticipationListsEnabled() && plane.ClipParticipationListsAreExclusionLists();
    };
    Object_clipping result{.clipping = {.enabled = clipping.enabled}, .sparing = {}};
    std::ranges::for_each(clipping.planes | std::views::transform(participating) | std::views::join, [&](const auto& entry) {
        result.clipping.planes.Append(entry.first.get());
        result.sparing.append_range(entry.second | std::views::filter(spares));
    });
    return result;
}

auto Object_clipping::within(const CRhinoObject& member) const -> Object_clipping {
    const auto cuts = [&member](const CRhinoClippingPlaneObject& held) { return held.ObjectParticipatesWithClippingPlane(&member); };
    auto kept = sparing | std::views::filter(cuts) | std::ranges::to<std::vector>();
    const auto subset = [&] {
        const auto id = [](const CRhinoObject& held) static { return held.ModelObjectId(); };
        const auto participates = [&](const ON_ClippingPlaneInfo& plane) { return std::ranges::contains(kept, plane.m_plane_id, id) || !std::ranges::contains(sparing, plane.m_plane_id, id); };
        Clipping cutting{.enabled = clipping.enabled};
        std::ranges::for_each(clipping.planes | std::views::filter(participates), [&cutting](const ON_ClippingPlaneInfo& plane) { cutting.planes.Append(plane); });
        return cutting;
    };
    return {.clipping = kept.size() == sparing.size() ? clipping : subset(), .sparing = std::move(kept)};
}

auto Object_clipping::divisions(const CRhinoObject& object) const -> std::vector<Clipping> {
    std::vector<Clipping> found;
    const auto visit = [&found](this const auto& self, const Object_clipping& region, const CRhinoObject& item) -> void {
        const bool divides = !region.sparing.empty() && CRhinoInstanceObject::Cast(&item) != nullptr;
        const auto same = [&](const Clipping& prior) { return prior.same_planes(region.clipping); };
        const auto descend = [&](const CRhinoObject& member) { self(region.within(member), member); };
        divides ? for_each_member(item, descend) : found.append_range(borrowed(std::ranges::any_of(found, same) ? nullptr : &region.clipping));
    };
    visit(*this, object);
    return found;
}

auto Side::of(const rhino_view_side& side) -> std::expected<Side, values::Rhino_error> {
    Side decoded{.viewport = std::bit_cast<ON_UUID>(side.viewport), .through = ON_2dPoint{side.through.x, side.through.y}, .toward = ON_2dVector{side.toward.x, side.toward.y}};
    return require(decoded.through.IsValid() && decoded.toward.IsValid() && decoded.toward.Unitize(), values::Rhino_error::invalid).transform([&] { return decoded; });
}

auto Side::splits(const CRhinoDisplayPipeline& pipeline) const -> bool { return viewport == ON_nil_uuid || drawn_viewport_of(pipeline) == viewport; }

auto Side::kept(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_PlaneEquation> {
    const auto* const detail = pipeline.InDetailViewDraw();
    const ON_Viewport& camera = detail != nullptr ? detail->Viewport().VP() : pipeline.VP();
    const auto divided = [&](const rhino_frame_screen_port& port) -> std::optional<ON_PlaneEquation> {
        const ON_4iRect whole = whole_port_of(pipeline, ON_4iRect{port.left, port.top, port.right, port.bottom});
        const ON_2dPoint place{std::lerp(whole.left, whole.right, through.x), std::lerp(whole.top, whole.bottom, through.y)};
        const double reach = std::max(std::abs(whole.Width()), std::abs(whole.Height()));
        const auto ray = [&](const ON_2dVector& shift) {
            ON_Line line = ON_Line::NanLine;
            camera.GetFrustumLine(place.x + (shift.x * reach), place.y + (shift.y * reach), line);
            return line;
        };
        const ON_Line on = ray(ON_2dVector::ZeroVector);
        const auto plane = ON_PlaneEquation::CreateFromPointAndNormal(on.from, ON_CrossProduct(on.Direction(), ray(ON_2dVector{-toward.y, toward.x}).from - on.from));
        const double inside = plane.ValueAt(ray(toward).from);
        return plane.IsValid() && ON_IsValid(inside) && inside != 0.0 ? std::optional{inside > 0.0 ? plane : plane.NegatedPlaneEquation()} : std::nullopt;
    };
    return splits(pipeline) ? screen_port_of(camera).and_then(divided) : std::nullopt;
}

// --- [SCOPES]

namespace {

auto replace_lights(CRhinoDisplayEngine& engine, const std::ranges::sized_range auto& lights) -> std::expected<void, values::Rhino_error> {
    engine.ClearLights();
    std::ranges::for_each(lights, [&engine](const ON_Light& light) { engine.AddLight(light); });
    return require(std::cmp_equal(engine.LightCount(), std::ranges::size(lights)), values::Rhino_error::unsupported);
}

auto replace_clipping(rhino_prior_frame& frame, CRhinoDisplayPipeline& pipeline, std::invocable<const Clipping&> auto next) -> void {
    const auto prior = Clipping::of(pipeline);
    const Clipping clipping = std::invoke(next, prior);
    const auto changed = borrowed(clipping.same_planes(prior) ? nullptr : &clipping);
    std::ranges::for_each(changed, [&](const Clipping& held) {
        frame.remember([&pipeline, prior] { prior.apply(pipeline); });
        held.apply(pipeline);
    });
}

auto clip_as(rhino_prior_frame& frame, CRhinoDisplayPipeline& pipeline, std::span<const rhino_uuid> path) -> void {
    const auto document = borrowed(pipeline.GeometrySource()).transform([](const CRhinoDoc& held) static { return held.RuntimeSerialNumber(); }).value_or(CRhinoDoc::NullRuntimeSerialNumber);
    const auto resolve = [document](const rhino_uuid& id) { return borrowed(CRhinoObject::FromId(document, std::bit_cast<ON_UUID>(id))); };
    std::ranges::for_each(resolve(path.front()), [&](const CRhinoObject& outer) {
        replace_clipping(frame, pipeline, [&](const Clipping& prior) {
            const auto descend = [&](const Object_clipping& held, const rhino_uuid& id) {
                return present(resolve(id), values::Rhino_error::missing).transform([&](const CRhinoObject& member) { return held.within(member); });
            };
            auto nested = data::outcomes::fold(path.subspan(1UZ), Object_clipping::of(prior, outer), descend);
            return nested ? nested->clipping : prior;
        });
    });
}

auto keep_side(rhino_prior_frame& frame, CRhinoDisplayPipeline& pipeline, const Side& side) -> void {
    std::ranges::for_each(side.kept(pipeline),
        [&](const ON_PlaneEquation& kept) { replace_clipping(frame, pipeline, [&](const Clipping& prior) { return prior.with(drawn_viewport_of(pipeline), kept.NegatedPlaneEquation()); }); });
}

auto set_clipping(CRhinoDisplayPipeline& pipeline, const CRhinoDisplayEngine& engine, bool enabled) -> std::expected<void, values::Rhino_error> {
    pipeline.EnableClippingPlanes(enabled);
    return require(engine.UseClipPlanes() == enabled || engine.ClipPlaneCount() == 0, values::Rhino_error::declined);
}

auto push_frame(CRhinoDisplayPipeline& pipeline, const rhino_frame_projection& change) -> std::expected<std::unique_ptr<rhino_prior_frame>, values::Rhino_error> {
    const auto apply_when = [](bool active, auto action) static { return active ? build_from<values::Rhino_error>(std::move(action)) : all<values::Rhino_error>(); };
    const auto set = [&change](rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(change.flags, flag); };
    const bool saves_back = set(rhino_frame_push_flags_saves_back_buffer);
    const bool saves_depth = set(rhino_frame_push_flags_clears_depth);
    const bool clears_in_place = set(rhino_frame_push_flags_clears_depth_in_place);
    return build_from(
        [&](CRhinoDisplayEngine& engine, const auto& replacement, const std::optional<Side>& side, std::span<const rhino_uuid> path) {
            auto frame = std::make_unique<rhino_prior_frame>(pipeline, change.flags);
            const bool metal = CRhinoDisplayPipeline::EngineTechnology(&engine) == CRhinoDisplayPipeline::DisplayTechnologies::Metal;
            const bool nested_back = metal && saves_back && rhino_prior_frame::saved(engine, rhino_frame_push_flags_saves_back_buffer);
            const bool nested_depth = metal && saves_depth && rhino_prior_frame::saved(engine, rhino_frame_push_flags_clears_depth);
            const auto save = [&](bool requested, auto acquire, auto restore) {
                return apply_when(requested, [&] {
                    return frame->acquire([&] { return require(std::invoke(acquire, pipeline), values::Rhino_error::unsupported); },
                        [&pipeline, restore] { return require(std::invoke(restore, pipeline), values::Rhino_error::declined); });
                });
            };
            const auto save_back = [&] {
                const auto copy = [&] {
                    const auto held = std::make_shared<CRhinoDib>();
                    return frame->acquire([&] { return require(pipeline.CopyBackBufferTo(*held) && held->ColorDepth() == engine.FrameBufferBitDepth(), values::Rhino_error::unsupported); },
                        [&pipeline, held] { return require(pipeline.CopyToBackBuffer(*held), values::Rhino_error::declined); });
                };
                return nested_back ? copy() : save(saves_back, &CRhinoDisplayPipeline::SaveBackBuffer, &CRhinoDisplayPipeline::RestoreBackBuffer);
            };
            const bool matches_dib =
                !nested_back || (engine.DynamicRangeQuality() == CRhinoDisplayEngine::EDynamicRange::DR_STANDARD && RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount <= 1);
            return values::unpooled_catch(values::outcome_of, [&] {
                return require(!nested_depth && matches_dib, values::Rhino_error::unsupported)
                    .and_then([&] {
                        return apply_when(set(rhino_frame_push_flags_saves_attributes), [&] {
                            return present(pipeline.DisplayAttrs(), values::Rhino_error::declined).transform([&](const CDisplayPipelineAttributes& attributes) {
                                frame->remember([&pipeline, saved = std::make_shared<const CDisplayPipelineAttributes>(attributes)] {
                                    return present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).transform([&](CDisplayPipelineAttributes& target) { target = *saved; });
                                });
                            });
                        });
                    })
                    .and_then(save_back)
                    .and_then([&] { return save(saves_depth, &CRhinoDisplayPipeline::SaveDepthBuffer, &CRhinoDisplayPipeline::RestoreDepthBuffer); })
                    .and_then([&] {
                        return each(borrowed(change.projection),
                            [&](const ON_Viewport& viewport) { return frame->acquire([&] { pipeline.PushProjection(viewport); }, [&pipeline] { pipeline.PopProjection(); }); });
                    })
                    .and_then([&] {
                        return each(replacement, [&](const auto& held) {
                            const int limit = engine.MaxLightsSupported();
                            const auto prior = [&engine](
                                                   int index) { return present(engine.GetLight(index), values::Rhino_error::missing).transform([](const ON_Light& light) static { return light; }); };
                            return require(limit <= 0 || std::cmp_less_equal(held.size(), limit), values::Rhino_error::unsupported)
                                .and_then([&] { return traverse(std::views::indices(engine.LightCount()), prior); })
                                .and_then([&](std::vector<ON_Light> original) {
                                    frame->remember([&engine, saved = std::move(original)] { return replace_lights(engine, saved); });
                                    return replace_lights(engine, held);
                                });
                        });
                    })
                    .and_then([&] {
                        return each(borrowed(change.clipping), [&](bool enabled) {
                            frame->remember([&pipeline, &engine, prior = engine.UseClipPlanes()] { return set_clipping(pipeline, engine, prior); });
                            return set_clipping(pipeline, engine, enabled);
                        });
                    })
                    .and_then([&] { return apply_when(!path.empty(), [&] { clip_as(*frame, pipeline, path); }); })
                    .transform([&] { std::ranges::for_each(side, [&](const Side& stated) { keep_side(*frame, pipeline, stated); }); })
                    .and_then([&] {
                        return apply_when(
                            set(rhino_frame_push_flags_disables_color_write), [&] { return frame->acquire([&engine] { engine.PushColorWriting(false); }, [&engine] { engine.PopColorWriting(); }); });
                    })
                    .and_then([&] { return apply_when(saves_depth || clears_in_place, [&] { engine.ClearDepthBuffer(); }); });
            }).or_else([&](values::Rhino_error reason) {
                  return frame->restore().and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; });
              }).transform([&] {
                frame->outer = std::exchange(rhino_prior_frame::current, frame.get());
                return std::move(frame);
            });
        },
        all(values::flag_set_of(change.flags), require(!saves_depth || !clears_in_place, values::Rhino_error::invalid))
            .and_then([&] { return require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported); })
            .and_then([&] { return present(pipeline.Engine(), values::Rhino_error::declined); }),
        decode_optional(borrowed(change.lights), [&change](const auto&) { return values::elements_of(change.lights, change.light_count).and_then(values::light_list_of); }),
        decode_optional(borrowed(change.side), &Side::of),
        values::elements_of(change.stands_for_outermost_first, change.stands_for_count));
}

}

extern "C" rhino_status rhino_frame_push(CRhinoDisplayPipeline* pipeline, const rhino_frame_projection* projection, rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    return values::boundary(borrowed(prior), values::main_thread_only(push_frame), borrowed(pipeline), borrowed(projection));
}

extern "C" rhino_status rhino_frame_pop(CRhinoDisplayPipeline* pipeline, rhino_prior_frame* _Nullable prior) noexcept {
    return values::boundary([pipeline, prior] {
        const auto pop = [&] {
            return require(prior == rhino_prior_frame::current && prior->pipeline == pipeline, values::Rhino_error::mismatched).and_then([&] {
                const std::unique_ptr<rhino_prior_frame> owned{prior};
                rhino_prior_frame::current = owned->outer;
                const auto* const live = CRhinoDisplayPipeline::FromRuntimeSerialNumber(owned->pass.serial);
                return require(live == owned->pipeline && owned->pass == Frame_pass{*owned->pipeline}, values::Rhino_error::mismatched).and_then([&] { return owned->restore(); });
            });
        };
        return prior == nullptr ? all<values::Rhino_error>() : values::require_main_thread().and_then(pop);
    });
}

}
