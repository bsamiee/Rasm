using Arches.Modeling;
using Arches.Placement;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.Display;

namespace Arches.Viewport.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchPreview {
    internal static WidgetStyle Previous { get; } = new() {
        Width = Some<Scalar>(1d), Dash = DashPattern.Of(3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        Depth = WidgetDepth.XRay, OccludedOpacity = 0.32d,
        Leave = ArchMotion.Leaving,
    };

    private static readonly WidgetStyle s_live = new() {
        Stroke = Some<WidgetPaint>(GuideDrawing.Active), Width = Some<Scalar>(1.7d), Depth = WidgetDepth.XRay,
        OccludedDash = DashPattern.Of(2d, 3d), OccludedOpacity = 0.38d, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_beds = new() {
        Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.74d), Depth = WidgetDepth.Visible, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_rear = s_beds with {
        Depth = WidgetDepth.XRay,
        Width = Some<Scalar>(0.85d),
        Opacity = Some<Scalar>(0.49d),
        Dash = DashPattern.Of(4d, 3d),
        OccludedDash = DashPattern.Of(2d, 4d),
        OccludedOpacity = 0.32d,
        HaloWidth = 0d,
    };

    internal static WireframePreview Relief { get; } = new() {
        Edges = new WireframeEdges.None(),
        Silhouette = s_beds with { Stroke = Some<WidgetPaint>(GuideDrawing.Ink), HaloWidth = 0d },
        Material = Some(WidgetMaterial.Shaded),
        Pattern = Some(new GrasshopperDisplayMaterial(System.Drawing.Color.FromArgb(51, 151, 161, 171))),
    };

    private static readonly WireframePreview s_section = Relief with {
        Face = GuideDrawing.Wash(GuideDrawing.Ink, 0.055d, 0.085d),
        Silhouette = None,
    };

    internal static Widget XRay(Arch arch) {
        WidgetStyle ink = s_beds with { Stroke = Some<WidgetPaint>(GuideDrawing.Ink), HaloWidth = 0d, Depth = WidgetDepth.XRay, OccludedOpacity = 0.3d };
        WidgetStyle faint = ink with { Opacity = Some<Scalar>(0.22d), Width = Some<Scalar>(0.85d) };
        return Shaded(arch, s_section, settled: true)
            + Contour(arch, ink with { Opacity = Some<Scalar>(0.62d) })
            + new Widget(arch.Stood.Filter(static bay => bay.Ring.IsSome).Map(bay => {
                double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(0d);
                Seq<Primitive> joints = Joints(bay);
                return Linework(faint, double.Abs(depth) > Rhino.RhinoMath.ZeroTolerance
                    ? joints.Add(Outline(bay.Contour.Map(bay.AtDepth(depth)))) : joints);
            }));
    }

    internal static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => Linework(style, Outline(bay.Contour, bay.Ring.IsSome))));

    internal static Widget Seams(Arch arch, WidgetStyle style)
        => new(arch.Stood.Filter(static bay => bay.Ring.IsSome).Map(bay => Linework(style, Joints(bay))));

    private static Seq<Primitive> Joints(Arch bay)
        => ArchStone.Shown(bay).Bind(static stone => stone.Beds).Distinct().Map<Primitive>(joint => new Primitive.Path(bay.At(joint.Intrados), bay.At(joint.Extrados))).Strict();

    private static Primitive.Path Outline(Seq<Point3d> points, bool closed = true)
        => new(points.Map(static at => (ScalarPoint)at).Strict()) { Closed = closed };

    private static WidgetPart Linework(WidgetStyle style, params Seq<Primitive> paths) => new(paths) { Role = WidgetRole.Line, Style = style };

    internal static Widget Drafted(Arch arch, ArchDraft draft)
        => Preview(arch)
            + new WidgetPart(new Primitive.Path(arch.Span.Start, arch.Span.End)) {
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Width = Some<Scalar>(1d), Dash = DashPattern.Of(4d, 4d), Opacity = Some<Scalar>(0.75), Reveal = WidgetReveal.Always },
            }
            + new Widget(draft.Picks.Map(static at => new WidgetPart(new Primitive.Path(at)) {
                Role = WidgetRole.Handle,
                Style = new WidgetStyle { Point = PointStyle.ControlPoint, Extent = Some<Scalar>(6.4d), Width = Some<Scalar>(1.4d), Reveal = WidgetReveal.Always },
            }).Strict())
            + SettingOutWitnesses(arch, draft);

    private static Widget SettingOutWitnesses(Arch arch, ArchDraft draft) {
        Plane face = arch.Facing;
        Point3d foot = face.Origin;
        double half = arch.Length / 2d;
        WidgetStyle style = Previous with { Opacity = Some<Scalar>(0.67d) };
        WidgetPart Trace(params Seq<ScalarPoint> through) => new(new Primitive.Path(through)) { Style = style, Role = WidgetRole.Trace };
        return (draft.SpanPicked
            ? (Widget)Trace(foot, arch.Top) + Trace(face.PointAt(-0.7d * arch.Length, arch.Shape.Profile.Rise * arch.Length),
                face.PointAt(0.7d * arch.Length, arch.Shape.Profile.Rise * arch.Length)) : Widget.Empty)
            + (draft.Centered ? (Widget)Trace(face.PointAt(-half, 0d), foot, face.PointAt(half, 0d)) : Widget.Empty);
    }

    internal static Widget Preview(Arch arch, bool settled = false) => Preview(arch, s_live, s_beds, s_rear, Relief, settled);

    internal static Widget Preview(Arch arch, WidgetStyle contour, WidgetStyle seams, WidgetStyle rear, WireframePreview? relief = null, bool settled = false)
        => Optional(relief).Filter(_ => arch.Ring.IsSome).Map(style => Shaded(arch, style, settled)).IfNone(Widget.Empty)
            + new Widget(arch.Stood.Bind(bay => OutlineStones(ArchStone.Shown(bay), seams, rear)
                .Add(Linework(contour, Outline(bay.Contour, bay.Ring.IsSome)))).Strict());

    private static Widget Shaded(Arch arch, WireframePreview style, bool settled)
        => Monoid.combine(arch.Stood.Map(placed => ReliefFor(placed, style, settled).In(new PartFrame.Model(placed.Span.Frame))));

    private static Widget ReliefFor(Arch arch, WireframePreview style, bool settled) {
        double half = arch.Length / 2d;
        Arch bay = new(arch.Shape, ArchSpan.Create(new Point3d(-half, 0d, 0d), new Point3d(half, 0d, 0d), Vector3d.ZAxis)) {
            Stilt = arch.Stilt, Ring = arch.Ring, OutwardDepth = arch.OutwardDepth,
        };
        return style.Of(new Primitive.Built(bay, conditions => conditions.Fidelity == Fidelity.Draft
            ? DraftMesh(bay)
            : (from stones in Scopes.Acquired(ArchGeometry.Stones(conditions, bay))
               from meshes in Scopes.Acquired(Scopes.Transfer(stones.Values.Map(piece => new Tessellation.Meshed().Run(conditions, piece))))
               from joined in new MeshCombination.Joined().Single(conditions, meshes.Bind(static batch => batch.Values))
               select Seq<GeometryBase>(joined)).Bracket()) {
            Fidelity = settled ? Fidelity.Final : Fidelity.Draft, RequiredForPresentation = false,
        });
    }

    private static IO<Seq<GeometryBase>> DraftMesh(Arch bay)
        => Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() => {
            ArchStone.Shown(bay).Iter(stone => Append(mesh, stone.Outline, bay.Inward));
            mesh.Unweld(Rhino.RhinoMath.DefaultAngleTolerance, modifyNormals: true);
            mesh.Normals.ComputeNormals();
            return Seq<GeometryBase>(mesh);
        }));

    private static void Append(Mesh mesh, (Seq<Point3d> Front, Seq<Point3d> Back) stone, Vector3d inward) {
        Point3d origin = stone.Front[0];
        bool turned = stone.Front.Zip(stone.Front.Tail).Sum(pair => inward * Vector3d.CrossProduct(pair.First - origin, pair.Second - origin)) > 0d;
        (Seq<Point3d> front, Seq<Point3d> back) = turned ? (stone.Front.Rev(), stone.Back.Rev()) : stone;
        Polyline closed = [.. front];
        int first = mesh.Vertices.Count;
        int count = closed.Count - 1;
        mesh.Vertices.AddVertices(front.Take(count) + back.Take(count));
        Seq<MeshFace> caps = toSeq(closed.TriangulateClosedPolyline()).Bind(face => Seq(
            new MeshFace(first + face.A, first + face.B, first + face.C),
            new MeshFace(first + count + face.C, first + count + face.B, first + count + face.A)));
        mesh.Faces.AddFaces(caps + toSeq(Range(0, count)).Map(index => {
            int a = first + index;
            int b = first + (index + 1) % count;
            return new MeshFace(a, a + count, b + count, b);
        }));
    }

    private static Seq<WidgetPart> OutlineStones(Seq<ArchStone> stones, WidgetStyle seams, WidgetStyle rear)
        => stones.IsEmpty ? [] : [
            Linework(rear, stones.Map(static stone => (Primitive)Outline(stone.Outline.Back))
                + stones.Bind(static stone => stone.Corners).Distinct().Map<Primitive>(static edge => new Primitive.Path(edge.Front, edge.Back))),
            Linework(seams, stones.Map(static stone => (Primitive)Outline(stone.Outline.Front))),
        ];
}
