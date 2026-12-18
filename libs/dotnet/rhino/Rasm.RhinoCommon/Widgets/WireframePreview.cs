using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WireframePreview {
    private static readonly WidgetPaint s_clear = new WidgetPaint.Hsv(0d, 0d, 0d, 0d);

    public WidgetStyle Wires { get; init; } = new() {
        Stroke = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.7d),
        Width = Some<Scalar>(1d),
        HaloWidth = 0d,
        OccludedOpacity = 0.28d,
        OccludedDash = (2d, 3d),
        Reveal = WidgetReveal.Always,
    };

    public Option<WidgetPaint> Face { get; init; }

    public Widget Of(params Seq<GeometryBase> geometry) {
        Seq<GeometryBase> parts = geometry.Strict();
        return new Widget(Face.ToSeq().Map(fill => new WidgetPart(parts.Choose(Shade)) {
            Role = WidgetRole.Preview,
            Style = new WidgetStyle { Fill = Some(fill), Stroke = Some(s_clear), HaloWidth = 0d, Reveal = WidgetReveal.Always },
        }).Add(new WidgetPart(parts.Map(Wire)) {
            Role = WidgetRole.Preview,
            Style = Wires with { Fill = Some(s_clear) },
        }));
    }

    private static Option<Primitive> Shade(GeometryBase geometry)
        => geometry switch {
            Extrusion extrusion => Some<Primitive>(new Primitive.Built((nameof(Shade), extrusion),
                _ => IO.lift(() => Optional(extrusion.ToBrep(splitKinkyFaces: true)).Map(static face => (GeometryBase)face).ToSeq()).OnMainThread)),
            Brep or Surface or Mesh or SubD => Some<Primitive>(new Primitive.Geometry(geometry)),
            _ => None,
        };

    private static Primitive Wire(GeometryBase geometry) {
        Option<Func<Seq<GeometryBase>>> traced = geometry switch {
            Brep brep => Some<Func<Seq<GeometryBase>>>(() => [.. brep.DuplicateEdgeCurves()]),
            Extrusion extrusion => Some<Func<Seq<GeometryBase>>>(() => WithBrep(extrusion.ToBrep(splitKinkyFaces: true))),
            Surface surface => Some<Func<Seq<GeometryBase>>>(() => WithBrep(surface.ToBrep())),
            Mesh { TopologyEdges: var edges } => Some<Func<Seq<GeometryBase>>>(() =>
                toSeq(Range(0, edges.Count)).Map(index => (GeometryBase)new LineCurve(edges.EdgeLine(index))).Strict()),
            SubD subd => Some<Func<Seq<GeometryBase>>>(() => [.. subd.DuplicateEdgeCurves()]),
            _ => None,
        };
        return traced.Map<Primitive>(make => new Primitive.Built((nameof(Wire), geometry), _ => IO.lift(make).OnMainThread))
            .IfNone(() => new Primitive.Geometry(geometry));
    }

    private static Seq<GeometryBase> WithBrep(Brep? converted) {
        using Brep? brep = converted;
        return brep is null ? [] : [.. brep.DuplicateEdgeCurves()];
    }
}
