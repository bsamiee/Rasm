using MathNet.Numerics.Interpolation;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Modeling.Curves;
using Rhino;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Alignment {
    internal Option<(SweepFrame Frame, Vector3d Normal)> Host => Switch(
        freeform: static _ => Some((SweepFrame.Freeform, Vector3d.Unset)),
        frenet: static _ => Option<(SweepFrame, Vector3d)>.None,
        roadlike: static alignment => Some((SweepFrame.Roadlike, alignment.Up)),
        surface: static _ => Some((SweepFrame.AlignWithSurface, Vector3d.Unset)));

    internal Fin<Seq<Plane>> Frames(Curve path, Seq<double> at) => Switch(
        (Path: path, At: at),
        freeform: static (of, _) => Minimized(of.Path, of.At),
        frenet: static (of, _) => Products.Each(of.At, (t, index) =>
            Fault.Unless(of.Path.FrameAt(t, out Plane frame), RhinoReason.Declined, t, index).Map(_ => new Plane(frame.Origin, frame.YAxis, frame.ZAxis))),
        roadlike: static (of, alignment) => Railed(of.Path, of.At, alignment.Up),
        surface: static (of, alignment) => Products.Each(of.At, (t, index) =>
            from normal in Fault.Unless(alignment.Trim.Face.ClosestPoint(of.Path.PointAt(t), out double u, out double v), RhinoReason.Declined, t, index).Map(_ => alignment.Trim.Face.NormalAt(u, v))
            let side = Vector3d.CrossProduct(of.Path.TangentAt(t), normal)
            from crossed in Fault.Unless(side.IsValid && !side.IsTiny(), RhinoReason.Invalid, side, index)
            select new Plane(of.Path.PointAt(t), normal, side)));

    public sealed record Freeform : Alignment;

    public sealed record Frenet : Alignment;

    public sealed record Roadlike(Vector3d Up) : Alignment;

    public sealed record Surface(BrepTrim Trim) : Alignment;

    private static Fin<Seq<Plane>> Minimized(Curve path, Seq<double> at) =>
        at switch {
            [] => Seq<Plane>(),
            _ when path.IsClosed && at[^1] < path.Domain.T1 => Looped(path, at, at[0] > path.Domain.T0 ? path.Domain.T0.Cons(at) : at),
            [var only] => Fault.Unless(path.PerpendicularFrameAt(only, out Plane frame), RhinoReason.Declined, only).Map(_ => Seq(frame)),
            _ => Whole(path.GetPerpendicularFrames(at), at.Count),
        };

    private static Fin<Seq<Plane>> Looped(Curve path, Seq<double> at, Seq<double> loop) =>
        from frames in Whole(path.GetPerpendicularFrames(loop.Add(path.Domain.T1)), loop.Count + 1)
        let residual = Vector3d.VectorAngle(frames[^1].XAxis, frames[0].XAxis, new Plane(frames[0].Origin, frames[0].ZAxis))
        select frames.Init.Skip(loop.Count - at.Count).Map((frame, index) => Transform.Rotation(residual * path.Domain.NormalizedParameterAt(at[index]), frame.ZAxis, frame.Origin) switch {
            var turn => new Plane(frame.Origin, turn * frame.XAxis, turn * frame.YAxis),
        }).Strict();

    private static Fin<Seq<Plane>> Railed(Curve path, Seq<double> at, Vector3d up) {
        using NurbsCurve? converted = path is NurbsCurve ? null : path.ToNurbsCurve();
        return from nurbs in Conversions.Required(path as NurbsCurve ?? converted)
               from parameters in Products.Each(at, (t, index) => Fault.Unless(path.GetNurbsFormParameterFromCurveParameter(t, out double parameter), RhinoReason.Declined, t, index).Map(_ => parameter))
               from frames in Whole(nurbs.CreatePlanarRailFrames(parameters, up), at.Count)
               select frames;
    }

    private static Fin<Seq<Plane>> Whole(Plane[]? frames, int count) =>
        frames?.Length == count ? toSeq(frames) : Fault.Of(RhinoReason.Declined, (Frames: frames?.Length, Stations: count));
}

public sealed record SweepRail(Curve Path) {
    public Alignment Alignment { get; init; } = new Alignment.Freeform();

    public static SweepRail Along(BrepTrim trim) => new(trim.Edge) { Alignment = new Alignment.Surface(trim) };

    public static Fin<SweepRail> Along(BrepEdge edge) =>
        Conversions.Required(toSeq(edge.TrimIndices()).Head, edge.EdgeIndex).Map(trim => Along(edge.Brep.Trims[trim]));
}

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Spacing {
    public sealed record Count(int Stations) : Spacing;

    public sealed record Distance(double Step) : Spacing {
        public bool FromEnd { get; init; }
    }

    public sealed record Equidistant(double Chord) : Spacing;

    public sealed record Lengths(Seq<double> Normalized) : Spacing;

    public sealed record Parameters(Seq<double> Values) : Spacing;

    public sealed record Inflections : Spacing;

    public sealed record CurvatureMaxima : Spacing;

    public sealed record Extremes(Vector3d Direction) : Spacing;

    public sealed record Discontinuities(Continuity Kind) : Spacing;

    internal Fin<Seq<(double Parameter, double Normalized)>> Along(Tolerances tolerances, Curve path) =>
        Switch(
            (Path: path, Tolerances: tolerances),
            count: static (at, count) => Conversions.Required(at.Path.DivideByCount(at.Path.IsClosed ? count.Stations : count.Stations - 1, includeEnds: true)).Map(static found => toSeq(found)),
            distance: static (at, distance) => Conversions.Required(at.Path.DivideByLength(distance.Step, includeEnds: true, distance.FromEnd)).Map(static found => toSeq(found)),
            equidistant: static (at, equidistant) =>
                Conversions.Required(at.Path.DivideEquidistant(equidistant.Chord, out double[] parameters)).Map(_ => toSeq(parameters)),
            lengths: static (at, lengths) =>
                Conversions.Required(at.Path.NormalizedLengthParameters([.. lengths.Normalized], at.Tolerances.Absolute, at.Tolerances.Relative)).Map(static found => toSeq(found)),
            parameters: static (at, parameters) => Products.Each(parameters.Values, (t, index) => Fault.Unless(at.Path.Domain.IncludesParameter(t), RhinoReason.Outside, t, index).Map(_ => t)),
            inflections: static (at, _) => at.Path.InflectionPoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters),
            curvatureMaxima: static (at, _) => at.Path.MaxCurvaturePoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters),
            extremes: static (at, extremes) => toSeq(at.Path.ExtremeParameters(extremes.Direction)) switch {
                var found => Fault.Unless(!found.IsEmpty || at.Path.IsPeriodic, RhinoReason.Missing, extremes.Direction).Map(_ => found),
            },
            discontinuities: static (at, discontinuities) => CurveEvaluation.Kinks(at.Tolerances, at.Path, discontinuities.Kind))
        .Map(found => path.GetLength() switch {
            var length => toSeq(found.Distinct().Order()).Map(t => (Parameter: t, Normalized: length > 0d ? path.GetLength(new Interval(path.Domain.T0, t)) / length : 0d)).Strict(),
        });
}

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Law {
    public abstract double At(double t);

    internal virtual Spacing Sampling(Spacing sampling) => sampling;

    public sealed record Constant(double Value) : Law {
        public override double At(double t) => Value;
    }

    public sealed record Linear(double Start, double End) : Law {
        public override double At(double t) => double.Lerp(Start, End, t);
    }

    public sealed record Function(Func<double, double> Map) : Law {
        public override double At(double t) => Map(t);
    }

    public sealed record Through : Law {
        private readonly IInterpolation spline;

        private Through(Seq<(double At, double Value)> keys, IInterpolation spline) => (Keys, this.spline) = (keys, spline);

        public Seq<(double At, double Value)> Keys { get; }

        public override double At(double t) => spline.Interpolate(t);

        internal override Spacing Sampling(Spacing sampling) => new Spacing.Lengths(Keys.Map(static key => key.At));

        public static Fin<Through> Validated(Seq<(double At, double Value)> keys) =>
            toSeq(keys.DistinctBy(static key => key.At).OrderBy(static key => key.At)) switch {
                var sorted => Fault.Unless(sorted.Count >= 2 && sorted.ForAll(static key => double.IsFinite(key.At) && double.IsFinite(key.Value)), RhinoReason.Outside, sorted.Count)
                    .Map(_ => new Through(sorted, CubicSpline.InterpolatePchipSorted([.. sorted.Map(static key => key.At)], [.. sorted.Map(static key => key.Value)]))),
            };
    }
}

public sealed record LawPlacement {
    public Law Twist { get; init; } = new Law.Constant(0d);

    public Law Scale { get; init; } = new Law.Constant(1d);

    public Law OffsetX { get; init; } = new Law.Constant(0d);

    public Law OffsetY { get; init; } = new Law.Constant(0d);

    public Transform At(Plane basis, Plane frame, double t) =>
        Scale.At(t) switch {
            var scale => Transform.PlaneToPlane(basis, new Plane(frame.Origin + (frame.XAxis * OffsetX.At(t)) + (frame.YAxis * OffsetY.At(t)), frame.XAxis, frame.YAxis))
                * Transform.Rotation(Twist.At(t), basis.ZAxis, basis.Origin)
                * Transform.Scale(basis, scale, scale, 1d),
        };
}

public sealed record Station(double Parameter, double Normalized, Plane Frame);

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Frames {

    // --- [CASES]

    public sealed record Through(Seq<Plane> At) : Frames;

    public sealed record Linear(Plane Start, Vector3d Step, int Count) : Frames;

    public sealed record Polar(Plane Start, Line Axis, int Count, double Sweep) : Frames {
        internal double Step => Sweep / Math.Max(Math.Abs(Sweep) >= double.Tau - RhinoMath.ZeroTolerance ? Count : Count - 1, 1);
    }

    public sealed record Along(SweepRail Rail, Spacing Spacing) : Frames;

    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : Frames;

    // --- [STATIONS]

    public Fin<Seq<Station>> Stations(Tolerances tolerances) =>
        Switch(
            tolerances,
            through: static (_, through) => Indexed(through.At),
            linear: static (_, linear) => Fault.Unless(linear.Count >= 1, RhinoReason.Outside, linear.Count)
                .Map(_ => Indexed(toSeq(Range(0, linear.Count)).Map(at => linear.Start with { Origin = linear.Start.Origin + (linear.Step * at) }).Strict())),
            polar: static (_, polar) => Fault.Unless(polar.Count >= 1 && double.IsFinite(polar.Sweep), RhinoReason.Outside, (polar.Count, polar.Sweep))
                .Bind(_ => Products.Each(toSeq(Range(0, polar.Count)), (step, index) => polar.Start switch {
                    var plane => Fault.Unless(plane.Transform(Transform.Rotation(polar.Step * step, polar.Axis.Direction, polar.Axis.From)), RhinoReason.Declined, step, index).Map(_ => plane),
                }))
                .Map(Indexed),
            along: static (held, along) =>
                from at in along.Spacing.Along(held, along.Rail.Path)
                from frames in along.Rail.Alignment.Frames(along.Rail.Path, at.Map(static row => row.Parameter))
                select at.Zip(frames, static (row, frame) => new Station(row.Parameter, row.Normalized, frame)).Strict(),
            onSurface: static (_, onSurface) =>
                Products.Each(onSurface.At, (uv, index) => Fault.Unless(onSurface.Surface.FrameAt(uv.X, uv.Y, out Plane frame), RhinoReason.Declined, uv, index).Map(_ => frame)).Map(Indexed));

    internal Fin<Seq<Plane>> Planes(Tolerances tolerances) => Stations(tolerances).Map(static stations => stations.Map(static station => station.Frame).Strict());

    // --- [PLACEMENT]

    public Fin<Seq<(Station Station, Transform Xform)>> Placements(Tolerances tolerances, Plane basis, LawPlacement placement) =>
        Stations(tolerances).Map(stations => stations.Map(station => (Station: station, Xform: placement.At(basis, station.Frame, station.Normalized))).Strict());

    public IO<Seq<(Station Station, T Copy)>> Arrayed<T>(Tolerances tolerances, T geometry, Plane basis, LawPlacement placement) where T : GeometryBase =>
        IO.lift(() => Placements(tolerances, basis, placement)).Bind(placed => Products.Each(placed.Map(row =>
            from copy in Products.Copied(geometry)
            from moved in Transformations.Transformed(copy, row.Xform)
            select (row.Station, Copy: moved))));

    private static Seq<Station> Indexed(Seq<Plane> planes) =>
        planes.Map((plane, index) => new Station(index, planes.Count > 1 ? index / (planes.Count - 1d) : 0d, plane)).Strict();
}
