using Rasm.RhinoCommon.Documents.Host;
using Rhino.Geometry.Collections;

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

    private static Primitive Wire(GeometryBase geometry)
        => geometry switch {
            Brep or Surface or Extrusion or Mesh or SubD => new Primitive.Built((nameof(Wire), geometry),
                _ => IO.lift(() => Edges(geometry)).OnMainThread),
            _ => new Primitive.Geometry(geometry),
        };

    private static Seq<GeometryBase> Edges(GeometryBase geometry)
        => geometry switch {
            Brep brep => [.. brep.DuplicateEdgeCurves()],
            Extrusion extrusion => WithBrep(extrusion.ToBrep(splitKinkyFaces: true)),
            Surface surface => WithBrep(surface.ToBrep()),
            Mesh mesh => MeshWires(mesh.TopologyEdges),
            SubD subd => [.. subd.DuplicateEdgeCurves()],
            _ => [],
        };

    private static Seq<GeometryBase> WithBrep(Brep? converted) {
        using Brep? brep = converted;
        return brep is null ? [] : [.. brep.DuplicateEdgeCurves()];
    }

    private static Seq<GeometryBase> MeshWires(MeshTopologyEdgeList edges)
        => toSeq(Range(0, edges.Count)).Map(index => (GeometryBase)new LineCurve(edges.EdgeLine(index))).Strict();
}
