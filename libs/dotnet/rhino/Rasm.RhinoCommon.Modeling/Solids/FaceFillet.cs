using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FilletProfile {
    public static readonly FilletProfile Chamfer = new(
        static (engine, railDegree, extend, fillets) => engine.Lines(railDegree, extend, fillets), Brep.FilletSurfaceSettings.CreateChamferSettings);
    public static readonly FilletProfile Arc = new(
        static (engine, railDegree, extend, fillets) => engine.RationalArcs(railDegree, extend, fillets),
        static (radius, _, tolerance, trim, extend) => Brep.FilletSurfaceSettings.CreateRationalArcSettings(radius, tolerance, trim, extend));
    public static readonly FilletProfile G2 = new(
        static (engine, railDegree, extend, fillets) => engine.G2ChordalQuintic(railDegree, extend, fillets),
        static (radius, _, tolerance, trim, extend) => Brep.FilletSurfaceSettings.CreateG2BlendSettings(radius, tolerance, trim, extend));

    [UseDelegateFromConstructor]
    internal partial bool Emitted(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets);

    [UseDelegateFromConstructor]
    internal partial Brep.FilletSurfaceSettings Settings(double radius, double second, double tolerance, bool trim, bool extend);
}

public sealed record PolynomialArc([property: Range(3, 5)] int Degree) {
    public Option<double> Tangent { get; init; }

    public Option<double> Inner { get; init; }

    internal double[] Sliders => [Tangent.IfNone(0d), Inner.IfNone(0d)];

    internal bool Emitted(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets)
        => (Degree, Shaped: Tangent.IsSome || Inner.IsSome, Sliders) switch {
            (3, false, _) => engine.NonRationalCubicArcs(railDegree, extend, fillets),
            (3, true, [var tangent, _]) => engine.NonRationalCubic(railDegree, tangent, extend, fillets),
            (4, false, _) => engine.NonRationalQuarticArcs(railDegree, extend, fillets),
            (4, true, [var tangent, var inner]) => engine.NonRationalQuartic(railDegree, tangent, inner, extend, fillets),
            (5, true, [var tangent, var inner]) => engine.NonRationalQuintic(railDegree, tangent, inner, extend, fillets),
            _ => engine.NonRationalQuinticArcs(railDegree, extend, fillets),
        };
}

public readonly union FilletSection(FilletProfile, PolynomialArc) {
    internal bool IsChamfer => this is FilletProfile profile && profile == FilletProfile.Chamfer;

    internal Seq<PolynomialArc> Arc
        => this switch {
            PolynomialArc arc => [arc],
            FilletProfile profile when profile == FilletProfile.Arc => [new PolynomialArc(2)],
            FilletProfile or null => [],
        };
}

public enum RailMatching {
    Structure,
    StructureToTolerance,
}

public readonly union RailSpans(int, RailMatching) {
    internal (int Align, int Beziers) Parameters
        => this switch {
            int beziers => (0, beziers),
            RailMatching matching => (1 + (int)matching, 0),
            null => (0, 0),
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

    public override Seq<GeometryBase> Geometry => [.. Values, .. TrimmedFirst, .. TrimmedSecond];
}

public sealed record FaceFillet(FilletSection Section) : IOperation<FilletContact, FilletShapes> {
    public int RailDegree { get; init; } = 3;

    public RailSpans Spans { get; init; } = 0;

    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }

    public bool TangentChain { get; init; }

    public IO<FilletShapes> Run(Conditions conditions, FilletContact contact)
        => Calls.OnGeometry(contact.Held, IO.lift(() => Validated(contact)).Bind(_ => Constructed(conditions.Tolerances.Absolute, contact)));

    private Fin<Unit> Validated(FilletContact contact)
        => from split in Conversions.Known(Split)
           from radius in Fault.Unless(contact switch {
               FilletContact.Faces faces => faces.Radius is > 0d and < double.PositiveInfinity && faces.SecondRadius.ForAll(static radius => radius is > 0d and < double.PositiveInfinity),
               FilletContact.FaceAndCurve curve => curve.Radius is > 0d and < double.PositiveInfinity,
               FilletContact.FaceAndRail => true,
           }, RhinoReason.OutOfRange, contact)
           from rail in Fault.Unless(RailDegree is 3 or 5 && Spans.Parameters is { Align: >= 0 and <= 2, Beziers: >= 0 }, RhinoReason.OutOfRange, (RailDegree, Spans.Parameters))
           from section in Section switch {
               FilletProfile => unit,
               PolynomialArc arc => Fault.Unless(arc is { Degree: 3, Inner.IsNone: true } or { Degree: 4 or 5 } && toSeq(arc.Sliders).ForAll(static slider => slider is >= -1d and <= 1d),
                   RhinoReason.OutOfRange, arc),
               null => Fault.Of(RhinoReason.Missing, nameof(Section)),
           }
           from point in contact is FilletContact.FaceAndCurve curve ? Conversions.Within(curve.Curve.Domain, curve.At).Map(static _ => unit) : unit
           select unit;

    private IO<FilletShapes> Constructed(double tolerance, FilletContact contact)
        => (contact, Section.Arc, Spans.Parameters) switch {
            (not FilletContact.Faces, _, _) when TangentChain => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, TangentChain))),
            (FilletContact.Faces faces, _, _) when TangentChain || Split is FilletSurfaceSplitType.Split =>
                faces.AllowExtend || (faces.SecondRadius.IsSome && !Section.IsChamfer)
                    ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (faces, Section)))
                    : Configured(faces.Radius, faces.SecondRadius, tolerance, settings =>
                        (Brep.CreateFilletSurface(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, settings, out Brep.FilletSurfaceResults? results), results)),
            (FilletContact.Faces faces, _, _) => Engined(() => faces.SecondRadius
                .Map(second => new FilletEngine(faces, second, tolerance))
                .IfNone(() => new FilletEngine(faces, tolerance))),
            (FilletContact.FaceAndRail rail, [], _) => Engined(() => new FilletEngine(rail, tolerance)),
            (FilletContact.FaceAndRail rail, [var arc, ..], (0, var beziers)) =>
                Listed((fillets, first, second) => (rail.Rail.FilletSurfaceToRail(
                    rail.RailFace, rail.Face.Face, rail.Face.At.X, rail.Face.At.Y, RailDegree, arc.Degree, arc.Sliders, beziers,
                    Extend, Split, tolerance, fillets, first, second, out double[]? fit), fit)),
            (FilletContact.FaceAndRail, _, _) => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, Section, Spans))),
            (FilletContact.FaceAndCurve curve, _, _) when Section.IsChamfer => Engined(() => new FilletEngine(curve, tolerance)),
            (FilletContact.FaceAndCurve curve, [var arc, ..], var (align, beziers)) when Split is FilletSurfaceSplitType.Nothing && !Extend =>
                Listed((fillets, _, _) => (curve.Curve.FilletSurfaceToCurve(
                    curve.Face.Face, curve.At, curve.Face.At.X, curve.Face.At.Y, curve.Radius, align, RailDegree, arc.Degree, arc.Sliders,
                    beziers, tolerance, fillets, out double[]? fit), fit)),
            (FilletContact.FaceAndCurve curve, _, _) => Configured(curve.Radius, None, tolerance, settings =>
                (Brep.CreateFilletSurfaceCurve(curve.Face.Face, curve.Face.At, curve.Curve, curve.At, settings, out Brep.FilletSurfaceResults? results), results)),
        };

    private IO<FilletShapes> Configured(double radius, Option<double> second, double tolerance,
        Func<Brep.FilletSurfaceSettings, (bool Accepted, Brep.FilletSurfaceResults? Results)> host) {
        bool trim = Split is FilletSurfaceSplitType.Trim;
        Fin<Brep.FilletSurfaceSettings> settings = Section switch {
            _ when Spans.Parameters is not (0, 0) || RailDegree is not 3 => Fault.Of(RhinoReason.Unsupported, (Section, RailDegree, Spans)),
            FilletProfile profile => profile.Settings(radius, second.IfNone(radius), tolerance, trim, Extend),
            PolynomialArc { Sliders: [>= -0.95d and <= 0.95d and var tangent, >= -0.95d and <= 0.95d and var inner], Degree: var degree } =>
                Brep.FilletSurfaceSettings.CreateNonRationalSettings(radius, tolerance, degree, tangent, inner, trim, Extend),
            PolynomialArc arc => Fault.Of(RhinoReason.OutOfRange, arc),
            null => Fault.Of(RhinoReason.Missing, nameof(Section)),
        };
        return (from options in IO.lift(settings)
                from continued in IO.lift(() => options.ContinueAcrossTangentFaces = TangentChain)
                from response in Scopes.Captured(() => host(options), static made =>
                    [.. made.Results?.Fillets ?? [], .. made.Results?.OutBreps0 ?? [], .. made.Results?.OutBreps1 ?? []])
                from accepted in IO.lift(Fault.Unless(response.Accepted, RhinoReason.Declined, (Section, Split)))
                from results in IO.lift(Conversions.Required(response.Results, subject: (Section, Split)))
                from shapes in ShapesOf(results.Fillets, results.OutBreps0, results.OutBreps1)
                select shapes).BracketFail();
    }

    private IO<FilletShapes> Engined(Func<SurfaceFilletBase> make)
        => Split is FilletSurfaceSplitType.Split || Spans.Parameters is not (0, 0)
            ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (Section, Split, Spans)))
            : (from engine in use(make)
               from initialized in Calls.Accepted(engine.IsInitialized)
               from shapes in Listed((fillets, first, second) =>
                   (Section switch {
                       FilletProfile profile => profile.Emitted(engine, RailDegree, Extend, fillets),
                       PolynomialArc arc => arc.Emitted(engine, RailDegree, Extend, fillets),
                       null => false,
                   } && (Split is not FilletSurfaceSplitType.Trim || engine.TrimBreps(Extend, first, second)), null))
               select shapes).Bracket();

    private IO<FilletShapes> Listed(Func<List<Brep>, List<Brep>, List<Brep>, (bool Accepted, double[]? Fit)> host)
        => (from lists in Scopes.Captured(static () => (Fillets: new List<Brep>(), First: new List<Brep>(), Second: new List<Brep>()),
                static made => [.. made.Fillets, .. made.First, .. made.Second])
            from fit in Calls.Accepted(() => host(lists.Fillets, lists.First, lists.Second))
            from shapes in ShapesOf(lists.Fillets, lists.First, lists.Second, fit)
            select shapes).BracketFail();

    private IO<FilletShapes> ShapesOf(IList<Brep>? fillets, IList<Brep>? first, IList<Brep>? second, double[]? fit = null)
        => from pieces in Calls.Many(() => fillets)
           from a in Calls.Many(() => first ?? [], minimum: 0)
           from b in Calls.Many(() => second ?? [], minimum: 0)
           from trimmed in Split is FilletSurfaceSplitType.Nothing
               ? Scopes.Acquired(IO.pure(a + b)).Map(static _ => (First: Seq<Brep>(), Second: Seq<Brep>())).Bracket()
               : IO.pure((First: a, Second: b))
           select new FilletShapes(pieces) {
               TrimmedFirst = trimmed.First,
               TrimmedSecond = trimmed.Second,
               Findings = fit switch {
                   [var d0, var d1, var u, var v, var angle, var curvature, ..] => [new Finding.RailFit([d0, d1], [u, v], angle, curvature)],
                   [var d0, var d1, var u, var angle, var curvature] => [new Finding.RailFit([d0, d1], [u], angle, curvature)],
                   _ => [],
               },
           };
}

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
