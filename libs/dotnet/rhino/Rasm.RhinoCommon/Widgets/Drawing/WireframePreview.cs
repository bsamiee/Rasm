using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WireframeEdges {
    public static WireframeEdges None { get; } = new(rhino_geometry_display.@default);
    public static WireframeEdges All { get; } = new(rhino_geometry_display.edges);
    public static WireframeEdges Boundary { get; } = new(rhino_geometry_display.boundary);

    internal rhino_geometry_display Display { get; }
    internal double Angle { get; }

    private WireframeEdges(rhino_geometry_display display, double angle = 0d) => (Display, Angle) = (display, angle);

    public static WireframeEdges Features(double angle)
        => Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle).Map(_ => new WireframeEdges(rhino_geometry_display.features, angle)).ThrowIfFail();
}

public sealed record WireframePreview {
    private static readonly WidgetStyle s_faces = new() {
        Stroke = Some(WidgetPaint.Transparent), Width = Some<Scalar>(0d), HaloWidth = 0d, Reveal = WidgetReveal.Always, Depth = WidgetDepth.Visible,
    };

    private static readonly HashSet<WidgetRole> s_drawn = [
        WidgetRole.Preview, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Sweep, WidgetRole.Falloff,
    ];

    public WireframeEdges Edges { get; init; } = WireframeEdges.All;

    public WidgetStyle Wires { get; init; } = new() {
        Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.7d),
        Width = Some<Scalar>(1d),
        HaloWidth = 0d,
        Depth = WidgetDepth.XRay,
        OccludedOpacity = 0.28d,
        OccludedDash = DashPattern.Of(2d, 3d),
        Reveal = WidgetReveal.Always,
    };

    public Option<WidgetPaint> Face { get; init; }
    public WidgetStyle Faces { get; init; } = WidgetStyle.Empty;
    public Option<WidgetMaterial> Material { get; init; }
    public Option<GrasshopperDisplayMaterial> Pattern { get; init; }
    public Option<WidgetStyle> SilhouetteStyle { get; init; }

    // --- [PREVIEW]

    public Widget Of(params Seq<GeometryBase> geometry)
        => Of(new WidgetPart(geometry.Map<Primitive>(static shape => new Primitive.Geometry(shape)).Strict()));

    public Widget Of(Primitive.Built geometry) => Of(new WidgetPart(geometry));

    public Widget Of(Widget source) {
        Option<WidgetPaint> face = Faces.Fill | Face | Pattern.Map(static pattern => (WidgetPaint)RhinoTheme.ToUnicolour(pattern.Diffuse))
            | Material.Bind(static _ => WidgetStyleSheet.Tint(ColorBinding.Ground, 1d));
        Seq<(rhino_geometry_display Channel, WidgetStyle Style)> layers = Seq(
            face.Map(fill => (rhino_geometry_display.faces, s_faces.Combine(Faces) with { Fill = Some(fill) })),
            Conversions.Present(Edges != WireframeEdges.None, (Edges.Display, Wires with { Fill = Some(WidgetPaint.Transparent) })),
            SilhouetteStyle.Map(style => (rhino_geometry_display.silhouette, (Wires with { Depth = WidgetDepth.Visible, Fill = Some(WidgetPaint.Transparent) }).Combine(style)))).Somes();
        return layers.IsEmpty ? Widget.Empty : source.Scoped().Project(widget => {
            Seq<WidgetPart> projected = widget.Parts.Bind(Layers).Strict();
            return new Widget(projected.Exists(static part => !part.Primitives.IsEmpty) || !widget.Samples.IsEmpty ? projected : []) {
                AwaitingSamples = widget.AwaitingSamples,
            };
        });

        Seq<WidgetPart> Layers(WidgetPart part) {
            bool drawn = !part.IsMenu && part.Frame is PartFrame.Model && s_drawn.Contains(part.Role);
            bool filled = drawn && WidgetStyleSheet.Base.Combine(part.StyleScope).For(part).Fill.Exists(static paint => paint != WidgetPaint.Transparent);
            WidgetPart anchor = new() {
                Frame = part.Frame,
                Motions = part.Motions,
                Shown = part.Shown,
                Repeat = part.Repeat,
                Viewport = part.Viewport,
                Output = part.Output,
                StyleScope = part.StyleScope,
                Series = part.Series,
                HoverInstance = part.HoverInstance || part.Group.Bind(static group => group.HoverInstance),
                Identity = part.Identity,
                Role = WidgetRole.Preview,
            };
            Seq<WidgetPart> emitted = part.IsMenu ? [] : layers.Choose(layer => {
                Seq<Primitive> primitives = part.Primitives.Choose(primitive => Projected(primitive, layer.Channel, drawn, filled)).Strict();
                return Conversions.Present(!primitives.IsEmpty, anchor with { Primitives = primitives, Style = layer.Style });
            }).Strict();
            return emitted.IsEmpty ? [anchor with { Enabled = false }] : emitted.Map(static (row, index) => index is 0 ? row : row with { Identity = new object() });
        }

        Option<Primitive> Projected(Primitive primitive, rhino_geometry_display channel, bool drawn, bool filled) => primitive switch {
            Primitive.Geometry shape => Geometry(shape, channel),
            Primitive.Built built => built with { Project = shape => built.Project(shape).Bind(ready => Projected(ready, channel, drawn, filled)) },
            Primitive.Path { ScreenRectangle: false } path when drawn && (path.Through.Count > 1 || path.Sampled.IsSome) => channel switch {
                rhino_geometry_display.faces => Conversions.Present<Primitive>(path.Closed && (filled || path.Fill.IsSome || path.Hatch.IsSome),
                    path with { Fill = None, Hatch = None, Start = DimensionStyle.ArrowType.None, End = DimensionStyle.ArrowType.None }),
                rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features => path with { Fill = None, Hatch = None },
                rhino_geometry_display.@default or rhino_geometry_display.silhouette => None,
            },
            Primitive.Sector sector when drawn => channel switch {
                rhino_geometry_display.faces => Conversions.Present<Primitive>(sector.Inner != sector.Outer && (filled || sector.Fill.IsSome || sector.Hatch.IsSome),
                    sector with { Fill = None, Hatch = None, Start = DimensionStyle.ArrowType.None, End = DimensionStyle.ArrowType.None }),
                rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features => sector with { Fill = None, Hatch = None },
                rhino_geometry_display.@default or rhino_geometry_display.silhouette => None,
            },
            Primitive.Shape shape when drawn => Conversions.Present<Primitive>(
                channel is rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features, shape),
            Primitive.Path or Primitive.Sector or Primitive.Shape or Primitive.Ruler or Primitive.Label or Primitive.Field
                or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => None,
        };

        Option<Primitive> Geometry(Primitive.Geometry shape, rhino_geometry_display channel) => channel switch {
            rhino_geometry_display.faces => Conversions.Present<Primitive>(
                shape.HasFaces && shape.Display is rhino_geometry_display.@default or rhino_geometry_display.faces,
                shape with {
                    Display = channel,
                    Material = Material | shape.Material,
                    Pattern = Pattern | (Material.IsSome ? None : shape.Pattern),
                }),
            rhino_geometry_display.silhouette => Conversions.Present<Primitive>(
                shape.HasFaces && shape.Display is rhino_geometry_display.@default or rhino_geometry_display.silhouette,
                shape with { Display = channel, Fill = None, Texture = None, Material = None, Pattern = None }),
            rhino_geometry_display.@default or rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features
                => Conversions.Present<Primitive>(
                    shape.Display is rhino_geometry_display.@default or rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features,
                    shape with {
                        Display = shape.HasFaces || shape.Value is Curve or Hatch ? channel : rhino_geometry_display.@default,
                        FeatureAngle = Edges.Angle,
                        Fill = None,
                        Texture = None,
                        Material = None,
                        Pattern = None,
                    }),
        };
    }

    // --- [EDGES]

    internal static T WithEdges<T>(Primitive.Geometry shape, RhinoViewport viewport, Transform model, Tolerances tolerances, Func<Line[], T> lines, Func<Seq<Curve>, T> curves) {
        return shape.Value.Disposed ? curves([]) : (shape.Display, shape.Value) switch {
            (rhino_geometry_display.silhouette, _) => Owned(Silhouettes(shape.Value, viewport, model, tolerances)),
            (_, Mesh mesh) => lines(MeshEdges(mesh, shape)),
            (_, Curve curve) => curves([curve]),
            (_, Brep brep) => Owned(BrepEdges(brep, shape)),
            (_, BrepFace face) => Owned(Converted(() => face.DuplicateFace(duplicateMeshes: false), brep => BrepEdges(brep, shape))),
            (_, Extrusion extrusion) => Owned(Converted(() => extrusion.ToBrep(splitKinkyFaces: true), brep => BrepEdges(brep, shape))),
            (_, Surface surface) => Owned(Converted(surface.ToBrep, brep => BrepEdges(brep, shape))),
            (_, SubD subd) => Owned(toSeq(subd.Edges).Filter(edge => Shown(shape.Display, edge.FaceCount,
                () => edge.FaceCount is not 2 || edge.IsCrease || edge.IsSharp)).Choose(static edge => Optional<Curve>(edge.ToNurbsCurve(clampEnds: true))).Strict()),
            (_, Hatch hatch) => Owned(toSeq(hatch.Get3dCurves(outer: true)) + toSeq(hatch.Get3dCurves(outer: false))),
            _ => curves([]),
        };

        T Owned(Seq<Curve> edges) {
            try {
                return curves(edges);
            } finally {
                edges.Iter(static edge => edge.Dispose());
            }
        }
    }

    private static Seq<Curve> BrepEdges(Brep brep, Primitive.Geometry shape)
        => toSeq(brep.Edges).Filter(edge => Shown(shape.Display, edge.TrimCount, () => !edge.IsSmoothManifoldEdge(shape.FeatureAngle)))
            .Choose(static edge => Optional(edge.DuplicateCurve())).Strict();

    private static Line[] MeshEdges(Mesh mesh, Primitive.Geometry shape) {
        Rhino.Geometry.Collections.MeshTopologyEdgeList edges = mesh.TopologyEdges;
        Vector3d[] normals = shape.Display is rhino_geometry_display.features
            ? [.. MeshFacets.AreaVectors(mesh).Select(static area => area.Unitize() ? area : Vector3d.Unset)] : [];
        double threshold = double.Cos(shape.FeatureAngle);
        return [.. Enumerable.Range(0, edges.Count).Where(index => shape.Display switch {
            rhino_geometry_display.boundary => edges.GetConnectedFaces(index) is [_],
            rhino_geometry_display.features => edges.GetConnectedFaces(index) is not [var left, var right] || edges.IsEdgeUnwelded(index)
                || !normals[left].IsValid || !normals[right].IsValid || normals[left] * normals[right] <= threshold,
            rhino_geometry_display.@default or rhino_geometry_display.faces or rhino_geometry_display.edges or rhino_geometry_display.silhouette => true,
        }).Select(edges.EdgeLine)];
    }

    private static bool Shown(rhino_geometry_display display, int sides, Func<bool> sharp)
        => display switch {
            rhino_geometry_display.boundary => sides is 1,
            rhino_geometry_display.features => sharp(),
            rhino_geometry_display.@default or rhino_geometry_display.faces or rhino_geometry_display.edges or rhino_geometry_display.silhouette => true,
        };

    private static Seq<Curve> Silhouettes(GeometryBase shape, RhinoViewport viewport, Transform model, Tolerances tolerances) {
        using ViewportInfo eye = new(viewport);
        return model.TryGetInverse(out Transform inverse) && (model.IsIdentity || eye.TransformCamera(inverse)) ? shape switch {
            Brep or BrepFace or Extrusion or Mesh => Projected(shape),
            Surface surface => Converted(surface.ToBrep, Projected),
            SubD subd => Converted(subd.ToBrep, Projected),
            _ => [],
        } : [];

        Seq<Curve> Projected(GeometryBase geometry) => toSeq(Silhouette.Compute(geometry,
                SilhouetteType.Projecting | SilhouetteType.Tangent | SilhouetteType.TangentProjects | SilhouetteType.Crease | SilhouetteType.Boundary,
                eye, tolerances.Absolute, tolerances.Angle)).Choose(static result => Optional(result.Curve)).Strict();
    }

    private static Seq<Curve> Converted(Func<Brep?> convert, Func<Brep, Seq<Curve>> use) {
        using Brep? brep = convert();
        return Optional(brep).Map(use).IfNone([]);
    }
}
