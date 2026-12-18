namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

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
    private static readonly WidgetPaint s_clear = new WidgetPaint.Hsv(0d, 0d, 0d, 0d);
    private static readonly WidgetStyle s_faces = new() { HaloWidth = 0d, Reveal = WidgetReveal.Always, Depth = WidgetDepth.Visible };

    public WireframeEdges Edges { get; init; } = new WireframeEdges.All();

    public WidgetStyle Wires { get; init; } = new() {
        Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.7d),
        Width = Some<Scalar>(1d),
        HaloWidth = 0d,
        Depth = WidgetDepth.XRay,
        OccludedOpacity = 0.28d,
        OccludedDash = (2d, 3d),
        Reveal = WidgetReveal.Always,
    };

    public Option<WidgetPaint> Face { get; init; }
    public WidgetStyle Faces { get; init; } = WidgetStyle.Empty;
    public Option<WidgetMaterial> Material { get; init; }
    public Option<WidgetStyle> Silhouette { get; init; }

    public Widget Of(params Seq<GeometryBase> geometry) {
        Seq<GeometryBase> parts = geometry.Strict();
        Seq<GeometryBase> surfaces = parts.Filter(static shape => shape is Brep or Extrusion or Surface or Mesh or SubD).Strict();
        (rhino_geometry_display display, double angle) = Edges switch {
            WireframeEdges.None or WireframeEdges.All => (rhino_geometry_display.edges, 0d),
            WireframeEdges.Boundary => (rhino_geometry_display.boundary, 0d),
            WireframeEdges.Features feature => (rhino_geometry_display.features, feature.Angle),
        };
        Seq<WidgetPart> faces = Face.Map(fill => Layer(surfaces.Map<Primitive>(shape => new Primitive.Geometry(shape) {
            Display = rhino_geometry_display.faces, Material = Material,
        }), (s_faces with { Fill = Some(fill) }).Combine(Faces))).ToSeq();
        Seq<WidgetPart> edges = Edges is WireframeEdges.None ? [] : Seq(Layer(parts.Map<Primitive>(shape => new Primitive.Geometry(shape) {
            Display = shape is Brep or Extrusion or Surface or Mesh or SubD or Curve or Hatch ? display : default, FeatureAngle = angle,
        }), Wires with { Fill = Some(s_clear) }));
        Seq<WidgetPart> silhouette = Silhouette.Map(style => Layer(surfaces.Map<Primitive>(static shape => new Primitive.Geometry(shape) {
            Display = rhino_geometry_display.silhouette,
        }), (Wires with { Depth = WidgetDepth.Visible }).Combine(style))).ToSeq();
        return new Widget(faces + edges + silhouette);
    }

    private static WidgetPart Layer(Seq<Primitive> primitives, WidgetStyle style)
        => new(primitives) { Role = WidgetRole.Preview, Style = style };
}
