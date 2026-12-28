#include "solids.hpp"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "fills.hpp"
#include "geometry.hpp"
#include "layers.hpp"
#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.hpp"
#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "strokes.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BUILDS]

namespace {

auto needs_render_mesh(const ON_BrepFace& face) -> bool { return face.Mesh(ON::render_mesh) == nullptr; }

auto meshed_form(const ON_Brep& source, const ON_MeshParameters& parameters) -> std::shared_ptr<const ON_Brep> {
    auto form = std::make_shared<ON_Brep>(source);
    ON_SimpleArray<ON_Mesh*> generated;
    const boost::scope::scope_exit release{[&generated] noexcept { std::ranges::for_each(generated, [](ON_Mesh* raw) { const std::unique_ptr<ON_Mesh> owned{raw}; }); }};
    const int faces = form->m_F.Count();
    const bool complete = form->CreateMesh(parameters, generated) == faces && generated.Count() == faces;
    auto missing = std::views::indices(faces) | std::views::filter([&](int index) { return needs_render_mesh(form->m_F[index]); });
    std::ranges::for_each(missing, [&](int index) {
        ON_BrepFace& face = form->m_F[index];
        const std::shared_ptr<const ON_Mesh> mesh{complete && generated[index] != nullptr ? std::exchange(generated[index], nullptr) : face.CreateMesh(parameters)};
        face.SetMesh(ON::render_mesh, mesh);
    });
    return form;
}

auto shows_edge(rhino_geometry_display display, std::invocable auto boundary, std::invocable auto feature) -> bool {
    return display == rhino_geometry_display_boundary ? std::invoke(boundary) : display != rhino_geometry_display_features || std::invoke(feature);
}

auto brep_edges(const ON_Brep& brep, const rhino_geometry_primitive& geometry) -> std::vector<Stroke> {
    const auto shown = [&](const ON_BrepEdge& edge) {
        return shows_edge(geometry.display, [&] { return edge.m_ti.Count() == 1; }, [&] { return !edge.IsSmoothManifoldEdge(geometry.feature_angle); });
    };
    return strokes_of(brep.m_E | std::views::filter(shown) | std::views::transform([](const ON_BrepEdge& edge) static { return std::unique_ptr<ON_Curve>{edge.DuplicateCurve()}; }));
}

auto mesh_edges(const ON_Mesh& mesh, const rhino_geometry_primitive& geometry) -> std::vector<Stroke> {
    const ON_MeshTopology& topology = mesh.Topology();
    const ON_3dPointListRef vertices{&mesh};
    const auto normal_of = [&](const ON_MeshFace& face) {
        ON_3dVector normal = ON_3dVector::ZeroVector;
        return face.ComputeFaceNormal(vertices, normal) && normal.Unitize() ? normal : ON_3dVector::UnsetVector;
    };
    const bool features = geometry.display == rhino_geometry_display_features;
    const auto normals = features ? mesh.m_F | std::views::transform(normal_of) | std::ranges::to<std::vector>() : std::vector<ON_3dVector>{};
    const double cosine = features ? std::cos(geometry.feature_angle) : 0.0;
    const auto exposed = [&](int index) {
        const ON_MeshTopologyEdge& edge = topology.m_tope[index];
        const auto crease = [&] {
            return values::elements_of(edge.m_topfi, 2U)
                .transform([&](std::span<const int> faces) {
                    const auto& first = normals[static_cast<std::size_t>(faces.front())];
                    const auto& last = normals[static_cast<std::size_t>(faces.back())];
                    return !first.IsValid() || !last.IsValid() || ON_DotProduct(first, last) <= cosine;
                })
                .value_or(true);
        };
        return shows_edge(geometry.display, [&] { return edge.m_topf_count == 1; }, [&] { return edge.m_topf_count != 2 || !topology.IsWeldedEdge(index) || crease(); });
    };
    return strokes_of(std::views::indices(topology.TopEdgeCount()) | std::views::filter(exposed) | std::views::transform([&](int index) -> std::unique_ptr<ON_Curve> {
        return std::make_unique<ON_LineCurve>(topology.TopEdgeLine(index));
    }));
}

auto subd_edges(const ON_SubD& subd, rhino_geometry_display display) -> std::vector<Stroke> {
    const auto shown = [display](const ON_SubDEdge& held) {
        return shows_edge(display, [&] { return held.FaceCount() == 1U; }, [&] { return held.FaceCount() != 2U || held.IsCrease() || held.IsSharp(); });
    };
    auto cursor = subd.EdgeIterator();
    std::vector<Stroke> strokes;
    std::ranges::for_each(std::views::indices(subd.EdgeCount()), [&](unsigned int) {
        const auto edge = borrowed(cursor++);
        strokes.append_range(stroke_of(std::unique_ptr<ON_Curve>{edge && shown(*edge) ? edge->EdgeSurfaceCurve(true) : nullptr}) | std::views::as_rvalue);
    });
    return strokes;
}

}

auto build_geometry(const Reader& reader, const rhino_geometry_primitive& geometry) -> Primitive_cache {
    const auto material = [&] {
        const ON_wString& texture = text_of(reader.rows(), geometry.texture);
        ON_Material finish;
        const bool textured = !texture.IsEmpty() && finish.AddTexture(static_cast<const wchar_t*>(texture), ON_Texture::TYPE::bitmap_texture) >= 0;
        finish.SetDisableLighting(geometry.lighting == rhino_preview_lighting_unlit || (geometry.lighting == rhino_preview_lighting_automatic && textured));
        finish.SetShine(static_cast<double>(geometry.gloss) * ON_Material::MaxShine);
        return CDisplayPipelineMaterial{finish};
    };
    const auto display = geometry.display;
    const bool wires = display == rhino_geometry_display_edges || display == rhino_geometry_display_boundary || display == rhino_geometry_display_features;
    const bool silhouette = display == rhino_geometry_display_silhouette;
    const auto built = [&](std::invocable auto edges, std::invocable auto contour, std::invocable auto surface) {
        const auto solid = [&] { return Primitive_cache{.solid = std::make_unique<Solid>(silhouette ? std::invoke(contour) : std::invoke(surface))}; };
        return wires ? Primitive_cache{.strokes = std::invoke(edges)} : solid();
    };
    const auto with_brep = [&](const std::shared_ptr<const ON_Brep>& form) {
        const auto surface = [&] {
            auto edges = display == rhino_geometry_display_default ? form->m_E | std::views::transform(nurbs_of) | std::views::join | std::ranges::to<std::vector>() : std::vector<ON_NurbsCurve>{};
            return Solid{.form = form, .edges = std::move(edges), .material = material()};
        };
        return form ? built([&] { return brep_edges(*form, geometry); }, [&] { return Solid{.form = form}; }, surface) : Primitive_cache{};
    };
    return reader.rows().geometries[geometry.geometry].visit(Overloaded{
        [&](const std::shared_ptr<const ON_Curve>& curve) {
            auto stroke = stroke_of(std::unique_ptr<ON_Curve>{curve->DuplicateCurve()});
            return wires ? Primitive_cache{.strokes = gathered(std::move(stroke))} : outlined(std::move(stroke));
        },
        [&](const std::shared_ptr<const ON_Hatch>& hatch) {
            decltype(Primitive_cache::fill) copy{wires ? nullptr : hatch->Duplicate()};
            return Primitive_cache{
                .strokes = strokes_of(std::views::indices(hatch->LoopCount()) | std::views::transform([&hatch](int loop) { return std::unique_ptr<ON_Curve>{hatch->LoopCurve3d(loop)}; })),
                .fill = std::move(copy)
            };
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            const auto contour = [&] {
                auto object = std::make_unique<CRhinoMeshObject>();
                object->SetMesh(mesh);
                return Solid{.silhouette = std::move(object)};
            };
            return built([&] { return mesh_edges(*mesh, geometry); }, contour, [&] { return Solid{.material = material()}; });
        },
        with_brep,
        [&](const std::shared_ptr<const ON_Surface>& surface) { return with_brep(std::shared_ptr<const ON_Brep>{surface->BrepForm()}); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            return built([&] { return subd_edges(*subd, display); },
                [&] { return Solid{.form = std::shared_ptr<const ON_Brep>{subd->BrepForm()}}; },
                [&] { return Solid{.subd = CRhinoSubDDisplay::Create(*subd), .material = material()}; });
        },
        [](const std::shared_ptr<const ON_Annotation>& annotation) {
            decltype(Solid::annotation) copy{annotation->Duplicate()};
            return Primitive_cache{.solid = copy ? std::make_unique<Solid>(Solid{.annotation = std::move(copy)}) : nullptr};
        },
        [](const values::One_of<std::shared_ptr<const ON_PointCloud>, std::shared_ptr<const ON_TextDot>, std::shared_ptr<const ON_Light>, std::shared_ptr<const ON_NurbsCage>> auto&) static {
            return Primitive_cache{};
        }
    });
}

auto render_form(Solid& solid, CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&> {
    const auto meshed = [&](const ON_Brep& source) -> const ON_Brep& {
        const ON_MeshParameters& parameters = document ? document->Properties().RenderMeshParameters() : ON_MeshParameters::FastRenderMesh;
        const ON_SHA1_Hash key = parameters.GeometrySettingsHash();
        const auto renewed = [&] -> const Render_form& {
            filled.Reset();
            solid.silhouette.reset();
            return solid.rendered.emplace(Render_form{.form = meshed_form(source, parameters), .parameters = key});
        };
        return *(solid.rendered && solid.rendered->parameters == key ? *solid.rendered : renewed()).form;
    };
    return borrowed(solid.form.get()).and_then([&](const ON_Brep& source [[clang::lifetimebound]]) -> std::optional<const ON_Brep&> {
        return solid.rendered || std::ranges::any_of(source.m_F, needs_render_mesh) ? meshed(source) : source;
    });
}

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&> {
    return document.and_then([&id](const CRhinoDoc& found) { return borrowed(CRhinoObject::FromId(found.RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id))); });
}

// --- [DRAWING]

auto draw_geometry(Scene& state,
    const Reader& reader,
    const rhino_geometry_primitive& row,
    std::uint32_t primitive,
    const Resolved_style& style,
    Occlusion occlusion,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> void {
    const Geometry& geometry = reader.rows().geometries[row.geometry];
    Primitive_cache& built = reader.cache(primitive);
    const ON_Color fill = with_opacity(style.fill, style.opacity);
    const ON_Color stroke = with_opacity(style.stroke, style.opacity);
    const ON_Color ink = with_opacity(style.ink, style.opacity);
    const auto outline = style.width > 0.0 ? painted(style.stroke, style.opacity) : std::nullopt;
    const auto solid = borrowed(built.solid.get());
    const auto draw_silhouette = [&](Solid& held, const ON_Color& color) {
        const auto form = render_form(held, built.filled, document_of(reader.evaluation().view));
        const auto created = [&held](const ON_Brep& source) {
            auto object = std::make_unique<CRhinoBrepObject>();
            object->SetBrep(std::make_unique<ON_Brep>(source).release());
            held.silhouette = std::move(object);
            return borrowed(held.silhouette.get());
        };
        const auto silhouette = held.silhouette ? borrowed(held.silhouette.get()) : form.and_then(created);
        std::ranges::for_each(silhouette, [&](const CRhinoObject& object) {
            auto lengths = style.dash.pixels<double>(1.0);
            auto spans = lengths | std::ranges::to<std::vector>();
            std::partial_sum(spans.begin(), spans.end(), spans.begin());
            const double cycle = spans.empty() ? 0.0 : spans.back();
            const auto rasterized = [&] {
                constexpr unsigned int width = std::numeric_limits<UINT>::digits;
                const auto period = static_cast<unsigned int>(std::clamp(std::round(cycle * style.dpi), 2.0, static_cast<double>(width)));
                const auto pixel = [&](double at) { return static_cast<UINT>(std::round(at / cycle * static_cast<double>(period))); };
                auto intervals = std::views::zip(lengths | std::views::stride(2), spans | std::views::stride(2));
                const UINT mask = std::ranges::fold_left(intervals, 0U, [&](UINT bits, const auto& interval) {
                    const auto& [span, end] = interval;
                    const UINT from = std::min(pixel(end - span), period - 1U);
                    const UINT to = std::clamp(pixel(end), from + 1U, period);
                    return bits | ((std::numeric_limits<UINT>::max() >> (width - (to - from))) << from);
                });
                return std::ranges::fold_left(std::views::indices(width) | std::views::stride(period), 0U, [mask](UINT bits, UINT index) { return bits | (mask << index); });
            };
            const UINT pattern = cycle > 0.0 ? rasterized() : std::numeric_limits<UINT>::max();
            draw_layers(pipeline, halo_of(style), Layer{.spread = 0.0F, .stroke = color, .accent = color}, [&](const Layer& layer) {
                pipeline.DrawSilhouette(&object, pixel_length(style, style.width) + layer.spread, *layer.stroke, pattern);
            });
        });
    };
    const bool faces = row.display == rhino_geometry_display_faces;
    const bool patterned = faces && solid && visible(fill) && magic_enum::enum_flags_test(row.flags, rhino_geometry_primitive_flags_pattern);
    const auto attached = [&](const List& list) { return state.lists.find(list.handle).transform([&list](const std::shared_ptr<List>& current) { return current.get() == &list; }).value_or(false); };
    const bool submitted = (patterned ? live : std::nullopt)
                               .transform([&](const List& list) {
                                   return attached(list) && draw_translucent(pipeline, [&] {
                                       return list.registration.ask(&rhino_display_callbacks::paint, reader.list().defined, reader.part(), primitive, values::argb_of(fill), &pipeline).has_value();
                                   });
                               })
                               .value_or(false);
    const auto material = solid.and_then([&](Solid& held) -> std::optional<CDisplayPipelineMaterial&> {
        return !submitted && held.material && shades(*held.material, fill, pipeline.ModelTransform()) ? std::optional<CDisplayPipelineMaterial&>{*held.material} : std::nullopt;
    });
    std::ranges::for_each(material, [&](CDisplayPipelineMaterial& prepared) {
        prepared.m_FrontMaterial.SetDiffuse(prepared.m_FrontMaterial.m_textures.Count() > 0 ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        prepared.m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    });
    const auto shaded = [&](std::invocable auto draw) { fill.FractionAlpha() > 0.0 ? draw_translucent(pipeline, draw) : std::invoke(draw); };
    const std::optional<ON_Color> wires = faces ? std::nullopt : outline;
    const auto draw_form = [&](Solid& held) {
        const auto rendered = material ? render_form(held, built.filled, document_of(reader.evaluation().view)) : std::nullopt;
        std::ranges::for_each(rendered, [&](const ON_Brep& brep) { shaded([&] { pipeline.DrawShadedBrep(&brep, &*material, &built.filled); }); });
        std::ranges::for_each(
            borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    const auto draw_model = [&] {
        geometry.visit(Overloaded{
            [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
                std::ranges::for_each(
                    point_style(style, outline.has_value()), [&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, pixel_length(style, style.extent), shape, stroke, &built.filled); });
            },
            [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                std::ranges::for_each(material,
                    [&](const CDisplayPipelineMaterial& prepared) { shaded([&] { pipeline.DrawShadedMeshes(std::array{mesh.get()}.data(), 1, &prepared, std::array{&built.filled}.data()); }); });
                std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawWireframeMesh(*mesh, wire, &held.wires); }); });
            },
            [&](const std::shared_ptr<const ON_SubD>&) {
                CRhinoSubDDisplayAttributes attributes;
                std::ranges::for_each(solid, [&](const Solid& held) {
                    const auto surface = [&](const CDisplayPipelineMaterial& prepared) {
                        attributes.m_bDrawEdges = false;
                        attributes.m_bDrawSurface = true;
                        attributes.SetMaterialOverride(&prepared);
                        shaded([&] { pipeline.DrawSubD(held.subd, attributes); });
                    };
                    const auto trace = [&](const ON_Color&) {
                        attributes.m_bDrawEdges = true;
                        attributes.m_bDrawSurface = false;
                        attributes.SetMaterialOverride(nullptr);
                        colored([&] { pipeline.DrawSubD(held.subd, attributes); });
                    };
                    std::ranges::for_each(material, surface);
                    std::ranges::for_each(wires, trace);
                });
            },
            [&](const std::shared_ptr<const ON_Annotation>&) {
                std::ranges::for_each(solid, [&](const Solid& held) {
                    std::ranges::for_each(painted(style.ink, style.opacity), [&](const ON_Color& written) { pipeline.DrawAnnotation(*held.annotation, written, nullptr, &built.filled); });
                });
            },
            [&](const std::shared_ptr<const ON_TextDot>& dot) { pipeline.DrawDot(*dot, fill, ink, stroke, &built.filled); },
            [&](const std::shared_ptr<const ON_Light>& light) { pipeline.DrawLight(*light, stroke); },
            [&](const std::shared_ptr<const ON_NurbsCage>& cage) { colored([&] { pipeline.DrawNurbsCage(*cage); }); },
            [&]<values::One_of<ON_Brep, ON_Surface> Built>(const std::shared_ptr<const Built>&) { std::ranges::for_each(solid, draw_form); },
            []<values::One_of<ON_Curve, ON_Hatch> Built>(const std::shared_ptr<const Built>&) {}
        });
    };
    const auto draw_edges = [&] {
        const int bias = pipeline.ZBiasMode();
        pipeline.SetZBiasMode(ZBM_TOWARDS_CAMERA);
        const boost::scope::scope_exit restored{[&pipeline, bias] noexcept { pipeline.SetZBiasMode(bias); }};
        std::ranges::for_each(outline, [&](const ON_Color& color) {
            const Ink pen{.color = color, .spread = 0.0F, .halo = halo_of(style)};
            std::ranges::for_each(built.strokes, [&](Stroke& edge) { draw_outline(state, edge, {.span = edge.curve->Domain()}, pen, style, occlusion, view, pipeline); });
        });
    };
    const auto silhouette = [&] { std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(outline, [&](const ON_Color& color) { draw_silhouette(held, color); }); }); };
    const bool standard = row.display == rhino_geometry_display_default;
    const bool cached = standard && (!built.strokes.empty() || built.fill);
    cached ? draw_cache(state, reader, primitive, style, occlusion, view, pipeline) : standard || faces ? draw_model() : row.display == rhino_geometry_display_silhouette ? silhouette() : draw_edges();
}

}
