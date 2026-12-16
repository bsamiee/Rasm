using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Alignment {
    public sealed record Freeform : Alignment;

    public sealed record Frenet : Alignment;

    public sealed record Roadlike(Vector3d Up) : Alignment;

    public sealed record Surface(BrepTrim Trim) : Alignment;

    // --- [FRAMES]

    internal Fin<Seq<Plane>> Frames(Curve path, Seq<double> at)
        => this switch {
            Freeform => Minimized(path, at),
            Frenet => Products.Each(at, (t, index) =>
                Fault.Unless(path.FrameAt(t, out Plane frame), RhinoReason.Declined, t, index).Map(_ => new Plane(frame.Origin, frame.YAxis, frame.ZAxis))),
            Roadlike { Up: var up } => Railed(path, at, up),
            Surface { Trim.Face: var face } => Products.Each(at.Map(t => (Point: path.PointAt(t), Tangent: path.TangentAt(t))), (ray, index) =>
                from normal in Fault.Unless(face.ClosestPoint(ray.Point, out double u, out double v), RhinoReason.Declined, ray.Point, index).Map(_ => face.NormalAt(u, v))
                let side = Vector3d.CrossProduct(ray.Tangent, normal)
                from crossed in Fault.Unless(side.IsValid && !side.IsTiny(), RhinoReason.Invalid, side, index)
                select new Plane(ray.Point, normal, side)),
        };

    private static Fin<Seq<Plane>> Minimized(Curve path, Seq<double> at)
        => at switch {
            [] => Seq<Plane>(),
            _ when path.IsClosed && at[^1] < path.Domain.T1 => Looped(path, at, at[0] > path.Domain.T0 ? path.Domain.T0.Cons(at) : at),
            [var only] => Fault.Unless(path.PerpendicularFrameAt(only, out Plane frame), RhinoReason.Declined, only).Map(_ => Seq(frame)),
            _ => Railed(path, at, None),
        };

    private static Fin<Seq<Plane>> Looped(Curve path, Seq<double> at, Seq<double> loop)
        => from frames in Railed(path, loop.Add(path.Domain.T1), None)
           let residual = Turn(frames[^1], frames[0])
           select frames.Init.Skip(loop.Count - at.Count).Map((frame, index) => Spun(frame, residual * path.Domain.NormalizedParameterAt(at[index]))).Strict();

    private static Fin<Seq<Plane>> Railed(Curve path, Seq<double> at, Option<Vector3d> up) {
        using NurbsCurve? converted = path is NurbsCurve ? null : path.ToNurbsCurve();
        return from nurbs in Conversions.Required(path as NurbsCurve ?? converted)
               from parameters in Products.Each(at, (t, index) =>
                   Fault.Unless(path.GetNurbsFormParameterFromCurveParameter(t, out double parameter), RhinoReason.Declined, t, index).Map(_ => parameter))
               let frames = up.Match(Some: normal => nurbs.CreatePlanarRailFrames(parameters, normal), None: () => nurbs.CreateRailFrames(parameters))
               from whole in Fault.Unless(frames.Length == at.Count, RhinoReason.Declined, (Frames: frames.Length, Stations: at.Count))
               select toSeq(frames);
    }

    // --- [TURNS]

    internal static double Turn(Plane from, Plane to) => Math.Atan2(to.ZAxis * Vector3d.CrossProduct(from.XAxis, to.XAxis), from.XAxis * to.XAxis);

    internal static Plane Spun(Plane frame, double angle) {
        (double sin, double cos) = double.SinCos(angle);
        return frame with { XAxis = cos * frame.XAxis + sin * frame.YAxis, YAxis = cos * frame.YAxis - sin * frame.XAxis };
    }
}

public sealed record Rail(Curve Path) {
    public Alignment Alignment { get; init; } = new Alignment.Freeform();

    public static Fin<Rail> Along(BrepEdge edge) => Conversions.Required(toSeq(edge.TrimIndices()).Head, subject: edge.ComponentIndex()).Map(trim => Along(edge.Brep.Trims[trim]));

    public static Rail Along(BrepTrim trim) => new(trim.Edge) { Alignment = new Alignment.Surface(trim) };
}
