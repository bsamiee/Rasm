using Arches.Commands;
using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Rasm.Geometry.Statics;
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
            + new Widget(arch.Stood.Choose(bay => bay.Section.Map(section => {
                double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(0d);
                Seq<Primitive> joints = section.Beds.Map(section.Across)
                    .Map<Primitive>(joint => new Primitive.Path(bay.At(joint.Intrados), bay.At(joint.Extrados)));
                return Linework(faint, double.Abs(depth) > Rhino.RhinoMath.ZeroTolerance
                    ? joints.Add(Outline(bay.Contour.Map(bay.AtDepth(depth)))) : joints);
            })));
    }

    internal static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => Linework(style, Outline(bay.Contour, bay.Ring.IsSome))));

    internal static Widget Seams(Arch arch, WidgetStyle style)
        => new(arch.Stood.Choose(bay => bay.Section.Map(section => Linework(style, Beds(section)
            .Map<Primitive>(ends => new Primitive.Path(bay.At(ends.Intrados), bay.At(ends.Extrados)))))));

    private static Seq<Joint> Beds(RingSection section)
        => toSeq(Range(0, section.Ring.Count)).Map(section.StoneEnds).Bind(static pair => Seq(pair.Start, pair.End)).Distinct();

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
            + new Widget(arch.Stood.Bind(bay => bay.Section.ToSeq().Bind(section => OutlineStones(bay, section, seams, rear))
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
            bay.Section.Iter(section => {
                Func<Point3d, Point3d> back = bay.AtDepth(bay.Ring.Map(static ring => ring.Depth).IfNone(0d));
                ArchGeometry.Faces(bay, section).Iter(face => Append(mesh, bay.At(face), bay.Inward, back));
            });
            mesh.Unweld(Rhino.RhinoMath.DefaultAngleTolerance, modifyNormals: true);
            mesh.Normals.ComputeNormals();
            return Seq<GeometryBase>(mesh);
        }));

    private static void Append(Mesh mesh, Seq<Point3d> perimeter, Vector3d inward, Func<Point3d, Point3d> back) {
        Point3d origin = perimeter[0];
        double winding = perimeter.Zip(perimeter.Tail).Sum(pair => inward * Vector3d.CrossProduct(pair.First - origin, pair.Second - origin));
        Seq<Point3d> ordered = winding > 0d ? perimeter.Rev() : perimeter;
        Polyline closed = [.. ordered];
        int first = mesh.Vertices.Count;
        int count = closed.Count - 1;
        Seq<Point3d> front = ordered.Take(count).Strict();
        mesh.Vertices.AddVertices(front + front.Map(back));
        Seq<MeshFace> caps = toSeq(closed.TriangulateClosedPolyline()).Bind(face => Seq(
            new MeshFace(first + face.A, first + face.B, first + face.C),
            new MeshFace(first + count + face.C, first + count + face.B, first + count + face.A)));
        mesh.Faces.AddFaces(caps + toSeq(Range(0, count)).Map(index => {
            int a = first + index;
            int b = first + (index + 1) % count;
            return new MeshFace(a, a + count, b + count, b);
        }));
    }

    private static Seq<WidgetPart> OutlineStones(Arch bay, RingSection section, WidgetStyle seams, WidgetStyle rear) {
        Seq<Seq<Point3d>> faces = ArchGeometry.Faces(bay, section).Map(bay.At).Strict();
        double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(0d);
        return (double.Abs(depth) > Rhino.RhinoMath.ZeroTolerance ? Seq(Back()) : [])
            .Add(Linework(seams, faces.Map(static face => (Primitive)Outline(face))));

        WidgetPart Back() {
            Func<Point3d, Point3d> moved = bay.AtDepth(depth);
            Seq<Point3d> junctions = Seq(bay.Span.Start, bay.Span.End)
                + Beds(section).Bind(ends => Seq(bay.At(ends.Intrados), bay.At(ends.Extrados)));
            return Linework(rear, faces.Map(face => (Primitive)Outline(face.Map(moved)))
                + junctions.Distinct().Map<Primitive>(point => new Primitive.Path(point, moved(point))));
        }
    }
}
