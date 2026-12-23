using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.Display;
using Rhino.DocObjects;
using static Rhino.Geometry.Silhouette;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record WireframeEdges {
    public sealed record None : WireframeEdges;

    public sealed record All : WireframeEdges;

    public sealed record Boundary : WireframeEdges;

    public sealed record Features : WireframeEdges {
        public Features(double angle)
            => Angle = angle is > 0d and <= double.Pi ? angle : throw new ArgumentOutOfRangeException(nameof(angle));

        public double Angle { get; }
    }
}

public sealed record WireframePreview {
    private static readonly WidgetStyle s_faces = new() {
        Stroke = Some(WidgetPaint.Transparent), Width = Some<Scalar>(0d), HaloWidth = 0d, Reveal = WidgetReveal.Always, Depth = WidgetDepth.Visible,
    };

    private static readonly HashSet<WidgetRole> s_drawn = [
        WidgetRole.Preview, WidgetRole.Line, WidgetRole.Trace, WidgetRole.Guide, WidgetRole.Sweep, WidgetRole.Falloff,
    ];

    public WireframeEdges Edges { get; init; } = new WireframeEdges.All();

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
    public Option<WidgetStyle> Silhouette { get; init; }

    public Widget Of(params Seq<GeometryBase> geometry)
        => Of(new WidgetPart(geometry.Map<Primitive>(static shape => new Primitive.Geometry(shape)).Strict()));

    public Widget Of(Primitive.Built geometry) => Of(new WidgetPart(geometry));

    public Widget Of(Widget source) {
        (rhino_geometry_display display, double angle) = Edges switch {
            WireframeEdges.None or WireframeEdges.All => (rhino_geometry_display.edges, 0d),
            WireframeEdges.Boundary => (rhino_geometry_display.boundary, 0d),
            WireframeEdges.Features feature => (rhino_geometry_display.features, feature.Angle),
        };
        Option<WidgetPaint> face = Faces.Fill | Face | Pattern.Map(static pattern => (WidgetPaint)RhinoTheme.ToUnicolour(pattern.Diffuse))
            | Material.Bind(static _ => WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 1d));
        Seq<(rhino_geometry_display Channel, WidgetStyle Style)> layers = Seq(
            face.Map(fill => (rhino_geometry_display.faces, s_faces.Combine(Faces) with { Fill = Some(fill) })),
            Conversions.Present(Edges is not WireframeEdges.None, (display, Wires with { Fill = Some(WidgetPaint.Transparent) })),
            Silhouette.Map(style => (rhino_geometry_display.silhouette, (Wires with { Depth = WidgetDepth.Visible, Fill = Some(WidgetPaint.Transparent) }).Combine(style)))).Somes();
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
            Primitive.Path { ScreenRectangle: false, Through.Count: >= 2 } path when drawn => channel switch {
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
            Primitive.Samples { Values.Count: >= 2 } samples when drawn => Conversions.Present<Primitive>(
                channel is rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features, samples),
            Primitive.Path or Primitive.Sector or Primitive.Shape or Primitive.Samples or Primitive.Ruler or Primitive.Label or Primitive.Field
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
                        FeatureAngle = angle,
                        Fill = None,
                        Texture = None,
                        Material = None,
                        Pattern = None,
                    }),
        };
    }

    internal static Seq<Curve> EdgesAt(Primitive.Geometry shape, RhinoViewport viewport, Transform model, Tolerances tolerances)
        => shape.Value.Disposed ? [] : (shape.Display, shape.Value) switch {
            (rhino_geometry_display.silhouette, _) => Silhouettes(shape.Value, viewport, model, tolerances),
            (_, Brep brep) => BrepEdges(brep, shape),
            (_, BrepFace face) => Converted(() => face.DuplicateFace(duplicateMeshes: false), brep => BrepEdges(brep, shape)),
            (_, Extrusion extrusion) => Converted(() => extrusion.ToBrep(splitKinkyFaces: true), brep => BrepEdges(brep, shape)),
            (_, Surface surface) => Converted(surface.ToBrep, brep => BrepEdges(brep, shape)),
            (_, Mesh mesh) => MeshEdges(mesh, shape).Map<Curve>(static edge => new LineCurve(edge)).Strict(),
            (_, SubD subd) => toSeq(subd.Edges).Choose(edge => Conversions.Present(Shown(shape.Display, edge.FaceCount,
                () => edge.FaceCount is not 2 || edge.IsCrease || edge.IsSharp), edge)).Choose(static edge => Optional<Curve>(edge.ToNurbsCurve(clampEnds: true))).Strict(),
            (_, Hatch hatch) => toSeq(hatch.Get3dCurves(outer: true)) + toSeq(hatch.Get3dCurves(outer: false)),
            (_, Curve curve) => Optional(curve.DuplicateCurve()).ToSeq(),
            _ => [],
        };

    private static Seq<Curve> BrepEdges(Brep brep, Primitive.Geometry shape)
        => toSeq(brep.Edges).Filter(edge => Shown(shape.Display, edge.TrimCount, () => !edge.IsSmoothManifoldEdge(shape.FeatureAngle)))
            .Choose(static edge => Optional(edge.DuplicateCurve())).Strict();

    internal static Seq<Line> MeshEdges(Mesh mesh, Primitive.Geometry shape) => mesh.Disposed ? [] : MeshTopologyEdges(mesh, shape);

    private static Seq<Line> MeshTopologyEdges(Mesh mesh, Primitive.Geometry shape) {
        Rhino.Geometry.Collections.MeshTopologyEdgeList edges = mesh.TopologyEdges;
        Seq<Vector3d> normals = shape.Display is rhino_geometry_display.features
            ? toSeq(mesh.Faces).Map(face => Normal(face, mesh)).Strict() : [];
        double threshold = double.Cos(shape.FeatureAngle);
        return toSeq(Enumerable.Range(0, edges.Count)).Filter(index => shape.Display switch {
            rhino_geometry_display.boundary => edges.GetConnectedFaces(index) is [_],
            rhino_geometry_display.features => edges.GetConnectedFaces(index) is not [var left, var right] || edges.IsEdgeUnwelded(index)
                || !normals[left].IsValid || !normals[right].IsValid || normals[left] * normals[right] <= threshold,
            rhino_geometry_display.@default or rhino_geometry_display.faces or rhino_geometry_display.edges or rhino_geometry_display.silhouette => true,
        }).Map(edges.EdgeLine);

        static Vector3d Normal(MeshFace face, Mesh source) {
            Vector3d forward = source.Vertices.Point3dAt(face.C) - source.Vertices.Point3dAt(face.A);
            Vector3d across = (face.IsTriangle ? source.Vertices.Point3dAt(face.A) : source.Vertices.Point3dAt(face.D)) - source.Vertices.Point3dAt(face.B);
            Vector3d normal = Vector3d.CrossProduct(forward, across);
            return normal.Unitize() ? normal : Vector3d.Unset;
        }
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

        Seq<Curve> Projected(GeometryBase geometry) => toSeq(Compute(geometry,
                SilhouetteType.Projecting | SilhouetteType.Tangent | SilhouetteType.TangentProjects | SilhouetteType.Crease | SilhouetteType.Boundary,
                eye, tolerances.Absolute, tolerances.Angle)).Choose(static result => Optional(result.Curve)).Strict();
    }

    private static Seq<Curve> Converted(Func<Brep?> convert, Func<Brep, Seq<Curve>> use) {
        using Brep? brep = convert();
        return Optional(brep).Map(use).IfNone([]);
    }
}
