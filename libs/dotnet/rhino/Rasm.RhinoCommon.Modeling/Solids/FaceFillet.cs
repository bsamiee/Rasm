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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FilletSection {
    public sealed record Chamfer : FilletSection;

    public sealed record Rational : FilletSection;

    public sealed record G2 : FilletSection;

    public sealed record NonRational(ArcDegree Degree) : FilletSection;

    public sealed record Cubic(double Tangent) : FilletSection;

    public sealed record Quartic(double Tangent, double Inner) : FilletSection;

    public sealed record Quintic(double Tangent, double Inner) : FilletSection;

    internal Fin<(int Degree, double Tangent, double Inner)> Arc
        => this switch {
            Rational => (2, 0d, 0d),
            NonRational { Degree.Degree: var degree } => (degree, 0d, 0d),
            Cubic { Tangent: var tangent } => (ArcDegree.Cubic.Degree, tangent, 0d),
            Quartic { Tangent: var tangent, Inner: var inner } => (ArcDegree.Quartic.Degree, tangent, inner),
            Quintic { Tangent: var tangent, Inner: var inner } => (ArcDegree.Quintic.Degree, tangent, inner),
            Chamfer or G2 => Fault.Of(RhinoReason.Unsupported, this),
        };

    internal Fin<Brep.FilletSurfaceSettings> Settings(double radius, Option<double> second, double tolerance, bool trim, bool extend)
        => this switch {
            Chamfer => Brep.FilletSurfaceSettings.CreateChamferSettings(radius, second.IfNone(radius), tolerance, trim, extend),
            Rational => Brep.FilletSurfaceSettings.CreateRationalArcSettings(radius, tolerance, trim, extend),
            G2 => Brep.FilletSurfaceSettings.CreateG2BlendSettings(radius, tolerance, trim, extend),
            NonRational or Cubic or Quartic or Quintic =>
                Arc.Map(shape => Brep.FilletSurfaceSettings.CreateNonRationalSettings(radius, tolerance, shape.Degree, shape.Tangent, shape.Inner, trim, extend)),
        };

    internal bool Emitted(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets)
        => this switch {
            Chamfer => engine.Lines(railDegree, extend, fillets),
            Rational => engine.RationalArcs(railDegree, extend, fillets),
            G2 => engine.G2ChordalQuintic(railDegree, extend, fillets),
            NonRational { Degree: var degree } => degree.Arcs(engine, railDegree, extend, fillets),
            Cubic { Tangent: var tangent } => engine.NonRationalCubic(railDegree, tangent, extend, fillets),
            Quartic { Tangent: var tangent, Inner: var inner } => engine.NonRationalQuartic(railDegree, tangent, inner, extend, fillets),
            Quintic { Tangent: var tangent, Inner: var inner } => engine.NonRationalQuintic(railDegree, tangent, inner, extend, fillets),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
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

[TypeShape(InferClosedTypePolymorphism = true)]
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
        => Products.OnGeometry([brep], IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, toSeq(Radii.Keys)))
            .Bind(edges => iff(
                toSeq(Radii.Values).ForAll(static law => law is Law.Constant or Law.Linear),
                Products.Many(() => Brep.CreateFilletEdges(
                    brep, edges, Radii.Values.Select(static law => law.At(0d)), Radii.Values.Select(static law => law.At(1d)),
                    Blend, Rail, Setback, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
                IO.lift(() => toSeq(Radii.AsIterable()).Traverse(row => row.Value.Sampled(Sampling).On(conditions.Tolerances, brep.Edges[row.Key])
                        .Map(parameters => (Edge: row.Key, Distances: parameters
                            .Map(parameter => new BrepEdgeFilletDistance(parameter, row.Value.At(Normalized(brep.Edges[row.Key], parameter))))
                            .Strict())))
                    .As())
                    .Bind(distances => Products.Many(() => Brep.CreateFilletEdgesVariableRadius(
                        brep, edges, distances.AsEnumerable().ToDictionary(static row => row.Edge, static IList<BrepEdgeFilletDistance> (row) => [.. row.Distances]),
                        Blend, Rail, Setback, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))).As()))
            .Map(static made => new Shapes<Brep>(made));

    private static double Normalized(Curve edge, double parameter)
        => edge.GetLength() switch {
            > 0d and var total => edge.GetLength(new Interval(edge.Domain.T0, parameter)) / total,
            _ => 0d,
        };
}

public sealed record FaceFillet(FilletSection Section) : IOperation<FilletContact, FilletShapes> {
    public int RailDegree { get; init; } = 3;

    public RailSpans Spans { get; init; } = new RailSpans.Free(0);

    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }

    public bool TangentChain { get; init; }

    public IO<FilletShapes> Run(Conditions conditions, FilletContact contact)
        => Products.OnGeometry(contact.Held, (contact, Section, Spans) switch {
            (FilletContact.Faces { AllowExtend: true }, _, _) when TangentChain => Refused((contact, Section)),
            (FilletContact.Faces { SecondRadius.IsSome: true }, not FilletSection.Chamfer, _) when TangentChain => Refused((contact, Section)),
            (FilletContact.Faces faces, _, _) when TangentChain => Settled(conditions, faces.Radius, faces.SecondRadius, settings =>
                (Brep.CreateFilletSurface(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, settings, out Brep.FilletSurfaceResults? results), results, None)),
            (FilletContact.Faces faces, _, _) => Engined(() => faces.SecondRadius
                .Map(second => new FilletEngine(faces, second, conditions.Tolerances.Absolute))
                .IfNone(() => new FilletEngine(faces, conditions.Tolerances.Absolute))),
            (FilletContact.FaceAndRail rail, FilletSection.Chamfer or FilletSection.G2, _) => Engined(() => new FilletEngine(rail, conditions.Tolerances.Absolute)),
            (FilletContact.FaceAndRail rail, _, RailSpans.Free { Beziers: var beziers }) => IO.lift(Section.Arc).Bind(arc => Filled((fillets, first, second) => (
                rail.Rail.FilletSurfaceToRail(
                    rail.RailFace, rail.Face.Face, rail.Face.At.X, rail.Face.At.Y, RailDegree, arc.Degree, [arc.Tangent, arc.Inner], beziers,
                    Extend, Split, conditions.Tolerances.Absolute, fillets, first, second, out double[]? fit),
                null,
                Fitted(faceAngles: 2, fit)))),
            (FilletContact.FaceAndRail, _, _) => Refused((Section, Spans)),
            (FilletContact.FaceAndCurve curve, FilletSection.Chamfer, _) => Engined(() => new FilletEngine(curve, conditions.Tolerances.Absolute)),
            (FilletContact.FaceAndCurve curve, not FilletSection.G2, { Parameters: var spans }) when Split is FilletSurfaceSplitType.Nothing =>
                IO.lift(Section.Arc).Bind(arc => Filled((fillets, _, _) => (
                    curve.Curve.FilletSurfaceToCurve(
                        curve.Face.Face, curve.At, curve.Face.At.X, curve.Face.At.Y, curve.Radius, spans.Align, RailDegree, arc.Degree, [arc.Tangent, arc.Inner], spans.Beziers,
                        conditions.Tolerances.Absolute, fillets, out double[]? fit),
                    null,
                    Fitted(faceAngles: 1, fit)))),
            (FilletContact.FaceAndCurve curve, _, _) => Settled(conditions, curve.Radius, None, settings =>
                (Brep.CreateFilletSurfaceCurve(curve.Face.Face, curve.Face.At, curve.Curve, curve.At, settings, out Brep.FilletSurfaceResults? results), results, None)),
        });

    private static IO<FilletShapes> Refused(object subject) => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, subject));

    private IO<FilletShapes> Settled(
        Conditions conditions, double radius, Option<double> second,
        Func<Brep.FilletSurfaceSettings, (bool Accepted, Brep.FilletSurfaceResults? Results, Option<Finding> Fit)> host)
        => IO.lift(Section.Settings(radius, second, conditions.Tolerances.Absolute, Split is FilletSurfaceSplitType.Trim, Extend))
            .Bind(settings => IO.lift(() => settings.ContinueAcrossTangentFaces = TangentChain).Bind(_ => Filled((_, _, _) => host(settings))));

    private IO<FilletShapes> Engined(Func<SurfaceFilletBase> make)
        => (from engine in use(make)
            from initialized in Products.Accepted(engine.IsInitialized)
            from shapes in Filled((fillets, first, second) => (
                Section.Emitted(engine, RailDegree, Extend, fillets) && (Split is not FilletSurfaceSplitType.Trim || engine.TrimBreps(Extend, first, second)),
                null,
                None))
            select shapes).Bracket();

    private IO<FilletShapes> Filled(Func<List<Brep>, List<Brep>, List<Brep>, (bool Accepted, Brep.FilletSurfaceResults? Results, Option<Finding> Fit)> host)
        => (from made in IO.lift(static () => (Fillets: new List<Brep>(), First: new List<Brep>(), Second: new List<Brep>()))
            from listed in Products.Released(() => Seq(made.Fillets, made.First, made.Second).Iter(static breps => breps.ForEach(static brep => brep.Dispose())))
            from answered in IO.lift(() => host(made.Fillets, made.First, made.Second))
            let returned = (
                Fillets: Conversions.Rows(answered.Results?.Fillets),
                First: Conversions.Rows(answered.Results?.OutBreps0),
                Second: Conversions.Rows(answered.Results?.OutBreps1))
            from held in Products.Released(() => (returned.Fillets + returned.First + returned.Second).Iter(static brep => brep.Dispose()))
            from accepted in IO.lift(Fault.Unless(answered.Accepted, RhinoReason.Declined, (Section, Split)))
            from fillets in Products.Many(() => toSeq(made.Fillets) + returned.Fillets, required: false)
            from first in Products.Many(() => toSeq(made.First) + returned.First, required: false)
            from second in Products.Many(() => toSeq(made.Second) + returned.Second, required: false)
            from trimmed in Split is FilletSurfaceSplitType.Nothing
                ? IO.lift(() => (first + second).Iter(static brep => brep.Dispose())).Map(static _ => (First: Seq<Brep>(), Second: Seq<Brep>()))
                : IO.pure((First: first, Second: second))
            select new FilletShapes(fillets) { TrimmedFirst = trimmed.First, TrimmedSecond = trimmed.Second, Findings = answered.Fit.ToSeq() }).BracketFail();

    private static Option<Finding> Fitted(int faceAngles, double[]? fit)
        => fit switch {
            { Length: var length } when length >= faceAngles + 4 =>
                new Finding.RailFit(toSeq(fit[..2]), toSeq(fit[2..(faceAngles + 2)]), fit[faceAngles + 2], fit[faceAngles + 3]),
            _ => None,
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
