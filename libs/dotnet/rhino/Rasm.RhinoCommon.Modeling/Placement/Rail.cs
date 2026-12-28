using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Rail(Curve Path) {
    public sealed record Freeform(Curve Path) : Rail(Path);

    public sealed record Frenet(Curve Path) : Rail(Path);

    public sealed record Roadlike(Curve Path, Vector3d Up) : Rail(Path);

    [Description("Stands square to what the path runs on, whether that is a mesh, a surface or a solid. A sweep keeps to a surface beside a trim alone")]
    public sealed record Surface(Curve Path, GeometryBase On) : Rail(Path);

    public static implicit operator Rail(Curve path) => new Freeform(path);

    internal Seq<GeometryBase> Guides => this is Surface surface ? [Path, surface.On] : [Path];

    internal Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> ForSweep
        => this switch {
            Freeform => (Path, SweepFrame.Freeform, Vector3d.Unset),
            Roadlike { Up: var up } => Fault.Unless(up.IsValid && !up.IsZero, RhinoReason.Invalid, up).Map(_ => (Path, SweepFrame.Roadlike, up)),
            Surface { On: BrepTrim { Edge: not null } trim } => (trim, SweepFrame.AlignWithSurface, Vector3d.Unset),
            Surface surface => Fault.Of(RhinoReason.Mismatched, surface.On.ObjectType),
            Frenet => Fault.Of(RhinoReason.Unsupported, this),
        };

    public static Fin<Rail> Along(BrepEdge edge)
        => edge.TrimIndices() switch {
            [int only] => Along(edge.Brep.Trims[only]),
            [] => Fault.Of(RhinoReason.Missing, edge.ComponentIndex()),
            var choices => Fault.Of(RhinoReason.Mismatched, (edge.ComponentIndex(), choices)),
        };

    public static Fin<Rail> Along(BrepTrim trim) => Conversions.Required(trim.Edge, subject: trim.ComponentIndex()).Map<Rail>(edge => new Surface(edge, trim));

    // --- [FRAMES]

    internal Fin<Seq<Plane>> Frames(Seq<double> at)
        => this switch {
            Freeform => at switch {
                [] => Seq<Plane>(),
                [var only] => Fault.Unless(Path.PerpendicularFrameAt(only, out Plane frame), RhinoReason.Declined, only).Map(_ => Seq(frame)),
                _ when Path.IsClosed => Looped(Path, at),
                _ => Railed(Path, at, None),
            },
            Frenet => Calls.Each(at, (t, index) =>
                Fault.Unless(Path.FrameAt(t, out Plane frame), RhinoReason.Declined, t, index).Map(_ => new Plane(frame.Origin, frame.YAxis, frame.ZAxis))),
            Roadlike { Up: var up } => Fault.Unless(up.Unitize(), RhinoReason.Invalid, up).Bind(_ => Railed(Path, at, up)),
            Surface { On: BrepTrim { Face: null } trim } => Fault.Of(RhinoReason.Missing, trim.ComponentIndex()),
            Surface { On: var shape } => Calls.Each(at.Map(t => (Parameter: t, Point: Path.PointAt(t), Tangent: Path.TangentAt(t))), (ray, index) =>
                from normal in shape switch {
                    BrepTrim { Face: var face } trim when Path is BrepEdge edge && ReferenceEquals(edge.Brep, trim.Brep) && edge.EdgeIndex == trim.Edge?.EdgeIndex =>
                        Fault.Unless(trim.GetTrimParameter(ray.Parameter, out double parameter), RhinoReason.Declined, ray.Parameter, index)
                            .Map(_ => trim.PointAt(parameter)).Map(uv => face.OrientedNormalAt(uv.X, uv.Y)),
                    BrepTrim { Face: var face } => Fault.Unless(face.ClosestPoint(ray.Point, out double u, out double v), RhinoReason.Declined, ray.Point, index)
                        .Map(_ => face.OrientedNormalAt(u, v)),
                    _ => Closest.Foot(shape, ray.Point, None).Bind(foot => foot.Bind(static held => held.Normal).ToFin(Fault.Of(RhinoReason.Missing, (shape.ObjectType, ray.Point), index))),
                }
                let side = Vector3d.CrossProduct(ray.Tangent, normal)
                from crossed in Fault.Unless(side.IsValid && !side.IsTiny(), RhinoReason.Invalid, side, index)
                select new Plane(ray.Point, normal, side)),
        };

    private static Fin<Seq<Plane>> Looped(Curve path, Seq<double> at) {
        Interval domain = path.Domain;
        int skip = at[0] > domain.T0 ? 1 : 0;
        Seq<double> loop = skip is 0 ? at : domain.T0.Cons(at);
        return from frames in Railed(path, at[^1] < domain.T1 ? loop.Add(domain.T1) : loop, None)
               from shares in CurveMeasure.NormalizedLength.Coordinates(path, at)
               let residual = Turn(frames[^1], frames[0])
               select shares.Map((share, index) => Spun(frames[index + skip], residual * share)).Strict();
    }

    private static Fin<Seq<Plane>> Railed(Curve path, Seq<double> at, Option<Vector3d> up) {
        using NurbsCurve? converted = path is NurbsCurve ? null : path.ToNurbsCurve();
        return from nurbs in Conversions.Required(path as NurbsCurve ?? converted)
               from parameters in path is NurbsCurve ? at : Calls.Each(at, (t, index) =>
                   Fault.Unless(path.GetNurbsFormParameterFromCurveParameter(t, out double parameter), RhinoReason.Declined, t, index).Map(_ => parameter))
               let frames = up.Match(Some: normal => nurbs.CreatePlanarRailFrames(parameters, normal), None: () => nurbs.CreateRailFrames(parameters))
               from whole in Fault.Unless(frames.Length == at.Count, RhinoReason.Declined, (Frames: frames.Length, Stations: at.Count))
               select toSeq(frames);
    }

    // --- [TURNS]

    internal static double Turn(Plane from, Plane to) => double.Atan2(to.ZAxis * Vector3d.CrossProduct(from.XAxis, to.XAxis), from.XAxis * to.XAxis);

    internal static Plane Spun(Plane frame, double angle) => frame.Rotate(angle, frame.ZAxis) ? frame : Plane.Unset;
}
