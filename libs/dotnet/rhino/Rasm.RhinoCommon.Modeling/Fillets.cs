using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ArcDegree {
    public static readonly ArcDegree Cubic = new(3, static (engine, rail, extend, fillets) => engine.NonRationalCubicArcs(rail, extend, fillets));
    public static readonly ArcDegree Quartic = new(4, static (engine, rail, extend, fillets) => engine.NonRationalQuarticArcs(rail, extend, fillets));
    public static readonly ArcDegree Quintic = new(5, static (engine, rail, extend, fillets) => engine.NonRationalQuinticArcs(rail, extend, fillets));

    internal int Degree { get; }

    [UseDelegateFromConstructor]
    internal partial bool Arcs(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets);
}

public abstract record FilletSection {
    private FilletSection() { }

    internal abstract bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets);

    internal abstract Brep.FilletSurfaceSettings Settings(double radius, double tolerance, FilletCut cut);

    public sealed record Lines : FilletSection {
        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.Lines(options.RailDegree, options.Extend, fillets);

        internal override Brep.FilletSurfaceSettings Settings(double radius, double tolerance, FilletCut cut) => Brep.FilletSurfaceSettings.CreateChamferSettings(radius, radius, tolerance, cut.Trim, cut.Extend);
    }

    public abstract record Curved : FilletSection {
        private protected Curved() { }
    }

    public sealed record G2 : Curved {
        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.G2ChordalQuintic(options.RailDegree, options.Extend, fillets);

        internal override Brep.FilletSurfaceSettings Settings(double radius, double tolerance, FilletCut cut) => Brep.FilletSurfaceSettings.CreateG2BlendSettings(radius, tolerance, cut.Trim, cut.Extend);
    }

    public abstract record Arc : Curved {
        private protected Arc() { }

        internal abstract (int Degree, double Tangent, double Inner) Shape { get; }

        internal override Brep.FilletSurfaceSettings Settings(double radius, double tolerance, FilletCut cut)
            => Brep.FilletSurfaceSettings.CreateNonRationalSettings(radius, tolerance, Shape.Degree, Shape.Tangent, Shape.Inner, cut.Trim, cut.Extend);
    }

    public sealed record Rational : Arc {
        internal override (int Degree, double Tangent, double Inner) Shape => (2, 0d, 0d);

        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.RationalArcs(options.RailDegree, options.Extend, fillets);

        internal override Brep.FilletSurfaceSettings Settings(double radius, double tolerance, FilletCut cut) => Brep.FilletSurfaceSettings.CreateRationalArcSettings(radius, tolerance, cut.Trim, cut.Extend);
    }

    public sealed record NonRational(ArcDegree Degree) : Arc {
        internal override (int Degree, double Tangent, double Inner) Shape => (Degree.Degree, 0d, 0d);

        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => Degree.Arcs(engine, options.RailDegree, options.Extend, fillets);
    }

    public sealed record Cubic(double Tangent) : Arc {
        internal override (int Degree, double Tangent, double Inner) Shape => (3, Tangent, 0d);

        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.NonRationalCubic(options.RailDegree, Tangent, options.Extend, fillets);
    }

    public sealed record Quartic(double Tangent, double Inner) : Arc {
        internal override (int Degree, double Tangent, double Inner) Shape => (4, Tangent, Inner);

        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.NonRationalQuartic(options.RailDegree, Tangent, Inner, options.Extend, fillets);
    }

    public sealed record Quintic(double Tangent, double Inner) : Arc {
        internal override (int Degree, double Tangent, double Inner) Shape => (5, Tangent, Inner);

        internal override bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) => engine.NonRationalQuintic(options.RailDegree, Tangent, Inner, options.Extend, fillets);
    }
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record RailSpans {
    internal (int Align, int Beziers) Parameters => Switch(free: static free => (0, free.Beziers), matched: static _ => (1, 0), matchedToTolerance: static _ => (2, 0));

    public sealed record Free(int Beziers) : RailSpans;

    public sealed record Matched : RailSpans;

    public sealed record MatchedToTolerance : RailSpans;
}

public sealed record FilletOptions {
    public int RailDegree { get; init; } = 3;

    public bool Extend { get; init; }

    public bool Trim { get; init; }
}

public sealed record FilletCut {
    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }

    internal bool Trim => Split is FilletSurfaceSplitType.Trim;
}

public sealed record RailFitting {
    public int RailDegree { get; init; } = 3;

    public int Beziers { get; init; }

    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }
}

public sealed record CurveFitting {
    public int RailDegree { get; init; } = 3;

    public RailSpans Spans { get; init; } = new RailSpans.Free(0);
}

public sealed record FilletFaces(BrepFace A, Point2d UvA, BrepFace B, Point2d UvB);

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record FilletContact {
    public sealed record Faces(FilletFaces Pair, double Radius) : FilletContact {
        public Option<double> SecondRadius { get; init; }

        public bool AllowExtend { get; init; }
    }

    public sealed record Rail(BrepFace RailFace, Curve Rail3d, BrepFace Face, Point2d Uv) : FilletContact;

    public sealed record FaceCurve(BrepFace Face, Point2d Uv, Curve Rail3d, double T, double Radius) : FilletContact;
}

public sealed record FilletFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature);

public sealed record FilletResult(Seq<Brep> Fillets, Seq<Brep> Trimmed0, Seq<Brep> Trimmed1);

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FilletEngine : SurfaceFilletBase {
    internal FilletEngine(FilletContact.Faces faces, double tolerance)
        : base(faces.Pair.A, faces.Pair.UvA, faces.Pair.B, faces.Pair.UvB, faces.Radius, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.Faces faces, double second, double tolerance)
        : base(faces.Pair.A, faces.Pair.UvA, faces.Pair.B, faces.Pair.UvB, faces.Radius, second, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.Rail rail, double tolerance)
        : base(rail.RailFace, rail.Rail3d, rail.Face, rail.Uv, tolerance) { }

    internal FilletEngine(FilletContact.FaceCurve curve, double tolerance)
        : base(curve.Face, curve.Uv, curve.Rail3d, curve.T, curve.Radius, tolerance) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fillets {

    // --- [EDGES]

    public static IO<Seq<Brep>> Edges(Tolerances tolerances, Brep brep, Map<int, Law> radii, Spacing sampling, BlendType blendType, RailType railType, bool setbackFillets) {
        Seq<Law> laws = toSeq(radii.Values).Strict();
        return IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, toSeq(radii.Keys))).Bind(held =>
            laws.ForAll(static radius => radius is Law.Constant or Law.Linear)
                ? Products.Many(() => Brep.CreateFilletEdges(brep, held, laws.Map(static radius => radius.At(0d)), laws.Map(static radius => radius.At(1d)),
                    blendType, railType, setbackFillets, tolerances.Absolute, tolerances.Angle))
                : IO.lift(() => held.Zip(laws).Traverse(row => row.Second.Sampling(sampling).Along(tolerances, brep.Edges[row.First])
                    .Map(stations => (Edge: row.First, Distances: stations.Map(station => new BrepEdgeFilletDistance(station.Parameter, row.Second.At(station.Normalized)))))).As())
                    .Bind(distances => Products.Many(() => Brep.CreateFilletEdgesVariableRadius(brep, held,
                        distances.AsEnumerable().ToDictionary(static row => row.Edge, static IList<BrepEdgeFilletDistance> (row) => [.. row.Distances]),
                        blendType, railType, setbackFillets, tolerances.Absolute, tolerances.Angle))));
    }

    // --- [SURFACES]

    public static IO<FilletResult> Surface(Tolerances tolerances, FilletContact contact, FilletSection section, FilletOptions options)
        => (from engine in use(() => contact.Switch(
                tolerances.Absolute,
                faces: static (tolerance, faces) => faces.SecondRadius.Match(Some: second => new FilletEngine(faces, second, tolerance), None: () => new FilletEngine(faces, tolerance)),
                rail: static (tolerance, rail) => new FilletEngine(rail, tolerance),
                faceCurve: static (tolerance, curve) => new FilletEngine(curve, tolerance)))
            from initialized in Products.Accepted(engine.IsInitialized)
            from emitted in Filled((fillets, first, second) => Conversions.Present(section.Emit(engine, options, fillets) && (!options.Trim || engine.TrimBreps(options.Extend, first, second)), unit))
            select emitted.Result).Bracket();

    public static IO<FilletResult> Surface(Tolerances tolerances, FilletFaces faces, double radius, FilletSection section, FilletCut cut, bool tangentChain)
        => Faced(faces, section.Settings(radius, tolerances.Absolute, cut), cut, tangentChain);

    public static IO<FilletResult> Chamfer(Tolerances tolerances, FilletFaces faces, double first, double second, FilletCut cut, bool tangentChain)
        => Faced(faces, Brep.FilletSurfaceSettings.CreateChamferSettings(first, second, tolerances.Absolute, cut.Trim, cut.Extend), cut, tangentChain);

    public static IO<FilletResult> Surface(Tolerances tolerances, FilletContact.FaceCurve curve, FilletSection.Curved section, FilletCut cut)
        => IO.lift(() => section.Settings(curve.Radius, tolerances.Absolute, cut)).Bind(settings => Configured(cut, () =>
            (Brep.CreateFilletSurfaceCurve(curve.Face, curve.Uv, curve.Rail3d, curve.T, settings, out Brep.FilletSurfaceResults? results), results)));

    public static IO<(FilletResult Result, FilletFit Fit)> Surface(Tolerances tolerances, FilletContact.Rail rail, FilletSection.Arc section, RailFitting fitting)
        => Fitted(faceAngles: 2, (fillets, first, second) => (
            rail.Rail3d.FilletSurfaceToRail(rail.RailFace, rail.Face, rail.Uv.X, rail.Uv.Y, fitting.RailDegree, section.Shape.Degree, [section.Shape.Tangent, section.Shape.Inner], fitting.Beziers,
                fitting.Extend, fitting.Split, tolerances.Absolute, fillets, first, second, out double[]? fit), fit));

    public static IO<(FilletResult Result, FilletFit Fit)> Surface(Tolerances tolerances, FilletContact.FaceCurve curve, FilletSection.Arc section, CurveFitting fitting)
        => Fitted(faceAngles: 1, (fillets, _, _) => (
            curve.Rail3d.FilletSurfaceToCurve(curve.Face, curve.T, curve.Uv.X, curve.Uv.Y, curve.Radius, fitting.Spans.Parameters.Align, fitting.RailDegree, section.Shape.Degree,
                [section.Shape.Tangent, section.Shape.Inner], fitting.Spans.Parameters.Beziers, tolerances.Absolute, fillets, out double[]? fit), fit));

    private static IO<FilletResult> Faced(FilletFaces faces, Brep.FilletSurfaceSettings settings, FilletCut cut, bool tangentChain, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => IO.lift(() => settings.ContinueAcrossTangentFaces = tangentChain).Bind(_ => Configured(cut, () =>
            (Brep.CreateFilletSurface(faces.A, faces.UvA, faces.B, faces.UvB, settings, out Brep.FilletSurfaceResults? results), results), member, line));

    private static IO<FilletResult> Configured(FilletCut cut, Func<(bool Accepted, Brep.FilletSurfaceResults? Results)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Filled((fillets, first, second) => {
            (bool accepted, Brep.FilletSurfaceResults? results) = host();
            fillets.AddRange(results?.Fillets ?? []);
            first.AddRange(results?.OutBreps0 ?? []);
            second.AddRange(results?.OutBreps1 ?? []);
            return Conversions.Present(accepted, unit);
        }, member, line)
            .Bind(filled => cut.Split is FilletSurfaceSplitType.Nothing
                ? IO.lift(() => (filled.Result.Trimmed0 + filled.Result.Trimmed1).Iter(static brep => brep.Dispose())).Map(_ => filled.Result with { Trimmed0 = [], Trimmed1 = [] })
                : IO.pure(filled.Result));

    private static IO<(FilletResult Result, FilletFit Fit)> Fitted(
        int faceAngles, Func<List<Brep>, List<Brep>, List<Brep>, (bool Accepted, double[]? Fit)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Filled((fillets, first, second) => host(fillets, first, second) switch {
            (true, { } fit) when fit.Length >= faceAngles + 4 => Some(new FilletFit(toSeq(fit[..2]), toSeq(fit[2..(faceAngles + 2)]), fit[faceAngles + 2], fit[faceAngles + 3])),
            _ => Option<FilletFit>.None,
        }, member, line);

    private static IO<(FilletResult Result, TFit Fit)> Filled<TFit>(
        Func<List<Brep>, List<Brep>, List<Brep>, Option<TFit>> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from made in IO.lift(static () => (Fillets: new List<Brep>(), First: new List<Brep>(), Second: new List<Brep>()))
            from registered in Products.Released(() => Seq(made.Fillets, made.First, made.Second).Iter(static breps => breps.ForEach(static brep => brep?.Dispose())))
            from fit in IO.lift(() => host(made.Fillets, made.First, made.Second).ToFin(Fault.Of(RhinoReason.Declined, (member, line))))
            from fillets in Products.Many(() => made.Fillets, required: false, member, line)
            from first in Products.Many(() => made.First, required: false, member, line)
            from second in Products.Many(() => made.Second, required: false, member, line)
            select (Result: new FilletResult(fillets, first, second), Fit: fit)).BracketFail();
}
