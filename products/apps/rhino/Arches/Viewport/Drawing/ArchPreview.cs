using Arches.Masonry;
using Arches.Placement;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.Display;

namespace Arches.Viewport;

// --- [DRAWING] -------------------------------------------------------------------------

internal static class ArchPreview {
    internal static readonly WidgetStyle Previous = new() {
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

    internal static Widget Preview(Arch arch) => Preview(arch, s_live, s_beds, s_rear);

    internal static Widget Preview(Arch arch, WidgetStyle contour, WidgetStyle seams, WidgetStyle rear)
        => new(arch.Stood.Bind(bay => bay.Section.ToSeq().Bind(section => OutlineStones(bay, section, seams, rear))
            .Add(Linework(contour, Outline(bay.Contour, bay.Ring.IsSome)))).Strict());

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
