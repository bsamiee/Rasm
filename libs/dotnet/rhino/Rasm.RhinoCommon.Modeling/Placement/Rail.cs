using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Alignment {
    public sealed record Freeform : Alignment;

    public sealed record Frenet : Alignment;

    public sealed record Roadlike(Vector3d Up) : Alignment;

    public sealed record Surface(BrepTrim Trim) : Alignment;

    // --- [FRAMES]

    internal Fin<Seq<Plane>> Frames(Curve path, Seq<double> at)
        => this switch {
            Freeform => at switch {
                [] => Seq<Plane>(),
                [var only] => Fault.Unless(path.PerpendicularFrameAt(only, out Plane frame), RhinoReason.Declined, only).Map(_ => Seq(frame)),
                _ when path.IsClosed => Looped(path, at),
                _ => Railed(path, at, None),
            },
            Frenet => Calls.Each(at, (t, index) =>
                Fault.Unless(path.FrameAt(t, out Plane frame), RhinoReason.Declined, t, index).Map(_ => new Plane(frame.Origin, frame.YAxis, frame.ZAxis))),
            Roadlike { Up: var up } => Fault.Unless(up.Unitize(), RhinoReason.Invalid, up).Bind(_ => Railed(path, at, up)),
            Surface { Trim.Face: null } surface => Fault.Of(RhinoReason.Missing, surface.Trim.ComponentIndex()),
            Surface { Trim: { Face: var face } trim } => Calls.Each(at.Map(t => (Parameter: t, Point: path.PointAt(t), Tangent: path.TangentAt(t))), (ray, index) =>
                from normal in path is BrepEdge edge && ReferenceEquals(edge.Brep, trim.Brep) && edge.EdgeIndex == trim.Edge?.EdgeIndex
                    ? Fault.Unless(trim.GetTrimParameter(ray.Parameter, out double parameter), RhinoReason.Declined, ray.Parameter, index)
                        .Map(_ => trim.PointAt(parameter)).Map(uv => face.OrientedNormalAt(uv.X, uv.Y))
                    : Fault.Unless(face.ClosestPoint(ray.Point, out double u, out double v), RhinoReason.Declined, ray.Point, index)
                        .Map(_ => face.OrientedNormalAt(u, v))
                let side = Vector3d.CrossProduct(ray.Tangent, normal)
                from crossed in Fault.Unless(side.IsValid && !side.IsTiny(), RhinoReason.Invalid, side, index)
                select new Plane(ray.Point, normal, side)),
        };

    private static Fin<Seq<Plane>> Looped(Curve path, Seq<double> at) {
        Interval domain = path.Domain;
        int skip = at[0] > domain.T0 ? 1 : 0;
        Seq<double> loop = skip is 0 ? at : domain.T0.Cons(at);
        return from frames in Railed(path, at[^1] < domain.T1 ? loop.Add(domain.T1) : loop, None)
               from stations in Spacing.Normalized(path, domain, at)
               let residual = Turn(frames[^1], frames[0])
               select stations.Map((station, index) => Spun(frames[index + skip], residual * station.Normalized)).Strict();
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

public sealed record Rail(Curve Path) {
    public Alignment Alignment { get; init; } = new Alignment.Freeform();

    internal Seq<GeometryBase> Guides => Alignment is Alignment.Surface surface ? [Path, surface.Trim] : [Path];

    internal Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> ForSweep
        => Alignment switch {
            Alignment.Freeform => (Path, SweepFrame.Freeform, Vector3d.Unset),
            Alignment.Roadlike { Up: var up } => Fault.Unless(up.IsValid && !up.IsZero, RhinoReason.Invalid, up).Map(_ => (Path, SweepFrame.Roadlike, up)),
            Alignment.Surface { Trim.Edge: null } surface => Fault.Of(RhinoReason.Mismatched, surface.Trim.TrimIndex),
            Alignment.Surface { Trim: var trim } => (trim, SweepFrame.AlignWithSurface, Vector3d.Unset),
            Alignment.Frenet => Fault.Of(RhinoReason.Unsupported, Alignment),
        };

    public static Fin<Rail> Along(BrepEdge edge)
        => edge.TrimIndices() switch {
            [int only] => Along(edge.Brep.Trims[only]),
            [] => Fault.Of(RhinoReason.Missing, edge.ComponentIndex()),
            var choices => Fault.Of(RhinoReason.Mismatched, (edge.ComponentIndex(), choices)),
        };

    public static Fin<Rail> Along(BrepTrim trim) => Conversions.Required(trim.Edge, subject: trim.ComponentIndex()).Map(edge => new Rail(edge) { Alignment = new Alignment.Surface(trim) });
}
