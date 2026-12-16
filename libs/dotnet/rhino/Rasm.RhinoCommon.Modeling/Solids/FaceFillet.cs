using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Solids;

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

public closed record FilletSection {
    public closed record Arc : FilletSection {
        internal (int Degree, double Tangent, double Inner) Parameters
            => this switch {
                Rational => (2, 0d, 0d),
                NonRational arc => (arc.Degree.Degree, 0d, 0d),
                Cubic arc => (ArcDegree.Cubic.Degree, arc.Tangent, 0d),
                Quartic arc => (ArcDegree.Quartic.Degree, arc.Tangent, arc.Inner),
                Quintic arc => (ArcDegree.Quintic.Degree, arc.Tangent, arc.Inner),
            };
    }

    public sealed record Chamfer : FilletSection;

    public sealed record G2 : FilletSection;

    public sealed record Rational : Arc;

    public sealed record NonRational(ArcDegree Degree) : Arc;

    public sealed record Cubic(double Tangent) : Arc;

    public sealed record Quartic(double Tangent, double Inner) : Arc;

    public sealed record Quintic(double Tangent, double Inner) : Arc;
}

public closed record RailSpans {
    public sealed record Free(int Beziers) : RailSpans;

    public sealed record Matched : RailSpans;

    public sealed record MatchedToTolerance : RailSpans;

    internal (int Align, int Beziers) Parameters
        => this switch {
            Free { Beziers: var beziers } => (0, beziers),
            Matched => (1, 0),
            MatchedToTolerance => (2, 0),
        };
}

public closed record FilletContact {
    public sealed record Faces((BrepFace Face, Point2d At) First, (BrepFace Face, Point2d At) Second, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius)
        : FilletContact {
        public Option<double> SecondRadius { get; init; }

        public bool AllowExtend { get; init; }
    }

    public sealed record FaceAndRail((BrepFace Face, Point2d At) Face, BrepFace RailFace, Curve Rail) : FilletContact;

    public sealed record FaceAndCurve((BrepFace Face, Point2d At) Face, Curve Curve, double At, [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius)
        : FilletContact;

    internal Seq<GeometryBase> Held
        => this switch {
            Faces { First.Face.Brep: var first, Second.Face.Brep: var second } => [first, second],
            FaceAndRail { Face.Face.Brep: var face, RailFace.Brep: var rail, Rail: var curve } => [face, rail, curve],
            FaceAndCurve { Face.Face.Brep: var face, Curve: var curve } => [face, curve],
        };
}

public sealed record FilletShapes(params Seq<Brep> Values) : Shapes<Brep>(Values) {
    public Seq<Brep> TrimmedFirst { get; init; }

    public Seq<Brep> TrimmedSecond { get; init; }

    public override Seq<GeometryBase> Geometry => (base.Geometry + (TrimmedFirst + TrimmedSecond).Map(static GeometryBase (piece) => piece)).Strict();
}

public sealed record EdgeFillet(Map<int, Law> Radii) : IOperation<Brep, Shapes<Brep>> {
    public Spacing Sampling { get; init; } = new Spacing.Count(2);

    public BlendType Blend { get; init; } = BlendType.Fillet;

    public RailType Rail { get; init; } = RailType.RollingBall;

    public bool Setback { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Brep brep)
        => Products.OnGeometry([brep],
            from rows in IO.lift(() => toSeq(Radii.AsIterable()).Strict())
            from present in IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, Radii))
            from edges in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, rows.Map(static row => row.Key)))
            let tolerance = conditions.Tolerances
            from pieces in rows.ForAll(static row => row.Value is Law.Constant or Law.Linear)
                ? IO.lift(() => Products.Each(rows, static ((int Key, Law Value) row, int _) => Ends(row.Key, row.Value)))
                    .Bind(ends => Products.Many(() => Brep.CreateFilletEdges(
                        brep, edges, ends.Map(static pair => pair.Start), ends.Map(static pair => pair.End),
                        Blend, Rail, Setback, tolerance.Absolute, tolerance.Angle)))
                : IO.lift(() => Products.Each(rows, ((int Key, Law Value) row, int _) =>
                    Distances(tolerance, brep.Edges[row.Key], row.Value).Map(distances => (Edge: row.Key, Distances: distances))))
                    .Bind(samples => Products.Many(() => Brep.CreateFilletEdgesVariableRadius(
                        brep, edges, samples.AsEnumerable().ToDictionary(static row => row.Edge, static IList<BrepEdgeFilletDistance> (row) => [.. row.Distances]),
                        Blend, Rail, Setback, tolerance.Absolute, tolerance.Angle)))
            select new Shapes<Brep>(pieces));

    private Fin<Seq<BrepEdgeFilletDistance>> Distances(Tolerances tolerances, BrepEdge edge, Law law)
        => from parameters in law.Sampled(Sampling).On(tolerances, edge)
           from present in Fault.Unless(!parameters.IsEmpty, RhinoReason.Missing, edge.EdgeIndex)
           from measured in Spacing.Reached(edge, parameters.Add(edge.Domain.T1))
           let total = measured[^1].Length
           from extended in Fault.Unless(total is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, edge.EdgeIndex)
           from distances in Products.Each(measured.Init, (station, _) =>
               Radius(edge.EdgeIndex, station.Parameter, law.At(station.Length / total))
                   .Map(radius => new BrepEdgeFilletDistance(station.Parameter, radius)))
           select distances;

    private static Fin<(double Start, double End)> Ends(int edge, Law law)
        => from start in Radius(edge, 0d, law.At(0d))
           from end in Radius(edge, 1d, law.At(1d))
           select (Start: start, End: end);

    private static Fin<double> Radius(int edge, double at, double radius)
        => radius is > 0d and < double.PositiveInfinity ? radius : Fault.Of(RhinoReason.OutOfRange, (at, radius), edge);
}

public sealed record FaceFillet(FilletSection Section) : IOperation<FilletContact, FilletShapes> {
    public int RailDegree { get; init; } = ArcDegree.Cubic.Degree;

    public RailSpans Spans { get; init; } = new RailSpans.Free(0);

    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }

    public bool TangentChain { get; init; }

    public IO<FilletShapes> Run(Conditions conditions, FilletContact contact)
        => Products.OnGeometry(contact.Held, IO.lift(() => Validated(contact)).Bind(_ => Constructed(conditions.Tolerances.Absolute, contact)));

    private Fin<Unit> Validated(FilletContact contact)
        => from split in Conversions.Known(Split)
           from ranges in Fault.Unless(Validator.TryValidateObject(contact, new(contact), validationResults: null, validateAllProperties: true),
               RhinoReason.OutOfRange, contact)
           from radius in Fault.Unless(contact is not FilletContact.Faces faces || faces.SecondRadius.ForAll(static r => r is > 0d and < double.PositiveInfinity),
               RhinoReason.OutOfRange, contact)
           from rail in Fault.Unless(RailDegree is 3 or 5 && Spans is not RailSpans.Free { Beziers: < 0 }, RhinoReason.OutOfRange, (RailDegree, Spans))
           from sliders in Fault.Unless(Section is not FilletSection.Arc arc || arc.Parameters is { Tangent: >= -1d and <= 1d, Inner: >= -1d and <= 1d },
               RhinoReason.OutOfRange, Section)
           from point in contact is FilletContact.FaceAndCurve curve ? Conversions.Within(curve.Curve.Domain, curve.At).Map(static _ => unit) : Fin.Succ(unit)
           select unit;

    private IO<FilletShapes> Constructed(double tolerance, FilletContact contact)
        => (contact, Section, Spans) switch {
            (not FilletContact.Faces, _, _) when TangentChain => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, TangentChain))),
            (FilletContact.Faces faces, _, _) when TangentChain || Split is FilletSurfaceSplitType.Split =>
                faces.AllowExtend || (faces.SecondRadius.IsSome && Section is not FilletSection.Chamfer)
                    ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (faces, Section)))
                    : Configured(faces.Radius, faces.SecondRadius, tolerance, settings =>
                        (Brep.CreateFilletSurface(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, settings, out Brep.FilletSurfaceResults? results), results)),
            (FilletContact.Faces faces, _, _) => Engined(() => faces.SecondRadius
                .Map(second => new FilletEngine(faces, second, tolerance))
                .IfNone(() => new FilletEngine(faces, tolerance))),
            (FilletContact.FaceAndRail rail, FilletSection.Chamfer or FilletSection.G2, _) => Engined(() => new FilletEngine(rail, tolerance)),
            (FilletContact.FaceAndRail rail, FilletSection.Arc { Parameters: var arc }, RailSpans.Free spans) =>
                Listed((fillets, first, second) => (rail.Rail.FilletSurfaceToRail(
                    rail.RailFace, rail.Face.Face, rail.Face.At.X, rail.Face.At.Y, RailDegree, arc.Degree, [arc.Tangent, arc.Inner], spans.Beziers,
                    Extend, Split, tolerance, fillets, first, second, out double[]? fit), fit)),
            (FilletContact.FaceAndRail, _, _) => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, Section, Spans))),
            (FilletContact.FaceAndCurve curve, FilletSection.Chamfer, _) => Engined(() => new FilletEngine(curve, tolerance)),
            (FilletContact.FaceAndCurve curve, FilletSection.Arc { Parameters: var arc }, { Parameters: var spans }) when Split is FilletSurfaceSplitType.Nothing && !Extend =>
                Listed((fillets, _, _) => (curve.Curve.FilletSurfaceToCurve(
                    curve.Face.Face, curve.At, curve.Face.At.X, curve.Face.At.Y, curve.Radius, spans.Align, RailDegree, arc.Degree, [arc.Tangent, arc.Inner],
                    spans.Beziers, tolerance, fillets, out double[]? fit), fit)),
            (FilletContact.FaceAndCurve curve, _, _) => Configured(curve.Radius, None, tolerance, settings =>
                (Brep.CreateFilletSurfaceCurve(curve.Face.Face, curve.Face.At, curve.Curve, curve.At, settings, out Brep.FilletSurfaceResults? results), results)),
        };

    private IO<FilletShapes> Configured(double radius, Option<double> second, double tolerance,
        Func<Brep.FilletSurfaceSettings, (bool Accepted, Brep.FilletSurfaceResults? Results)> host) {
        bool trim = Split is FilletSurfaceSplitType.Trim;
        Fin<Brep.FilletSurfaceSettings> settings = Section switch {
            _ when Spans is not RailSpans.Free { Beziers: 0 } || RailDegree != ArcDegree.Cubic.Degree => Fault.Of(RhinoReason.Unsupported, (Section, RailDegree, Spans)),
            FilletSection.Chamfer => Brep.FilletSurfaceSettings.CreateChamferSettings(radius, second.IfNone(radius), tolerance, trim, Extend),
            FilletSection.Rational => Brep.FilletSurfaceSettings.CreateRationalArcSettings(radius, tolerance, trim, Extend),
            FilletSection.G2 => Brep.FilletSurfaceSettings.CreateG2BlendSettings(radius, tolerance, trim, Extend),
            FilletSection.Arc { Parameters: var arc } => Fault.Unless(arc is { Tangent: >= -0.95d and <= 0.95d, Inner: >= -0.95d and <= 0.95d },
                RhinoReason.OutOfRange, Section).Map(_ =>
                    Brep.FilletSurfaceSettings.CreateNonRationalSettings(radius, tolerance, arc.Degree, arc.Tangent, arc.Inner, trim, Extend)),
        };
        return from options in IO.lift(settings)
               from continued in IO.lift(() => options.ContinueAcrossTangentFaces = TangentChain)
               from response in Products.Accepted(() => host(options))
               from results in IO.lift(Conversions.Required(response, subject: (Section, Split)))
               from shapes in ShapesOf(results.Fillets, results.OutBreps0, results.OutBreps1, null)
               select shapes;
    }

    private IO<FilletShapes> Engined(Func<SurfaceFilletBase> make)
        => Split is FilletSurfaceSplitType.Split || Spans is not RailSpans.Free { Beziers: 0 }
            ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (Section, Split, Spans)))
            : (from engine in use(make)
               from initialized in Products.Accepted(engine.IsInitialized)
               from shapes in Listed((fillets, first, second) => {
                   bool emitted = Section switch {
                       FilletSection.Chamfer => engine.Lines(RailDegree, Extend, fillets),
                       FilletSection.Rational => engine.RationalArcs(RailDegree, Extend, fillets),
                       FilletSection.G2 => engine.G2ChordalQuintic(RailDegree, Extend, fillets),
                       FilletSection.NonRational arc => arc.Degree.Arcs(engine, RailDegree, Extend, fillets),
                       FilletSection.Cubic arc => engine.NonRationalCubic(RailDegree, arc.Tangent, Extend, fillets),
                       FilletSection.Quartic arc => engine.NonRationalQuartic(RailDegree, arc.Tangent, arc.Inner, Extend, fillets),
                       FilletSection.Quintic arc => engine.NonRationalQuintic(RailDegree, arc.Tangent, arc.Inner, Extend, fillets),
                   };
                   return (emitted && (Split is not FilletSurfaceSplitType.Trim || engine.TrimBreps(Extend, first, second)), null);
               })
               select shapes).Bracket();

    private IO<FilletShapes> Listed(Func<List<Brep>, List<Brep>, List<Brep>, (bool Accepted, double[]? Fit)> host)
        => (from lists in IO.lift(static () => (Fillets: new List<Brep>(), First: new List<Brep>(), Second: new List<Brep>()))
            from held in Products.Released(() => Seq(lists.Fillets, lists.First, lists.Second).Iter(static list => list.ForEach(static piece => piece?.Dispose())))
            from fit in Products.Accepted(() => host(lists.Fillets, lists.First, lists.Second))
            select (Lists: lists, Fit: fit)).BracketFail()
            .Bind(made => ShapesOf(made.Lists.Fillets, made.Lists.First, made.Lists.Second, made.Fit));

    private IO<FilletShapes> ShapesOf(IList<Brep>? fillets, IList<Brep>? first, IList<Brep>? second, double[]? fit)
        => from groups in Products.Transfer(Seq(
               Products.Many<Brep>(() => fillets),
               Products.Many<Brep>(() => first ?? [], minimum: 0),
               Products.Many<Brep>(() => second ?? [], minimum: 0)))
           let cuts = (First: groups[1], Second: groups[2])
           from trimmed in Split is FilletSurfaceSplitType.Nothing
               ? IO.lift(() => (cuts.First + cuts.Second).Iter(static piece => piece.Dispose())).Map(static _ => (First: Seq<Brep>(), Second: Seq<Brep>()))
               : IO.pure(cuts)
           select new FilletShapes(groups[0]) {
               TrimmedFirst = trimmed.First,
               TrimmedSecond = trimmed.Second,
               Findings = fit switch {
                   [var a, var b, var u, var v, var angle, var curvature, ..] => [new Finding.RailFit([a, b], [u, v], angle, curvature)],
                   [var a, var b, var u, var angle, var curvature] => [new Finding.RailFit([a, b], [u], angle, curvature)],
                   _ => [],
               },
           };
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FilletEngine : SurfaceFilletBase {
    internal FilletEngine(FilletContact.Faces faces, double tolerance)
        : base(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, faces.Radius, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.Faces faces, double secondRadius, double tolerance)
        : base(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, faces.Radius, secondRadius, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.FaceAndRail rail, double tolerance)
        : base(rail.RailFace, rail.Rail, rail.Face.Face, rail.Face.At, tolerance) { }

    internal FilletEngine(FilletContact.FaceAndCurve curve, double tolerance)
        : base(curve.Face.Face, curve.Face.At, curve.Curve, curve.At, curve.Radius, tolerance) { }
}
