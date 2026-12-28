using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeTangentMode {
    Automatic = (int)rhino_tangent_direction.automatic,
    Isocurve = (int)rhino_tangent_direction.isocurve,
    Perpendicular = (int)rhino_tangent_direction.perpendicular,
}

public sealed record EdgeChainSample(
    Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
    (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

public sealed record EdgeChain(Brep Brep, Seq<(int Trim, bool Reversed)> Trims) {
    public IO<EdgeChainSample> At(double normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => At([normalized], mode).Bind(static samples => IO.lift(Conversions.Required(samples.Head)));

    public IO<Seq<EdgeChainSample>> At(Seq<double> normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => Calls.OnGeometry([Brep], IO.lift(() => Calls.Each(normalized, static (value, index) => Fault.Unless(value is >= 0d and <= 1d, RhinoReason.OutOfRange, value, index))
            .Bind(_ => Calls.Each(Trims, (link, index) => Fault.Unless(link.Trim >= 0 && link.Trim < Brep.Trims.Count && Brep.Trims[link.Trim].Edge is not null,
                    RhinoReason.OutOfRange, link.Trim, index)
                .Map(_ => new rhino_edge_chain_link { trim = link.Trim, reversed = link.Reversed })))
            .Bind(links => Evaluated(links, normalized, mode))));

    private unsafe Fin<Seq<EdgeChainSample>> Evaluated(Seq<rhino_edge_chain_link> links, Seq<double> normalized, EdgeTangentMode mode)
        => Native.Refusing(refused => Native.Rows<rhino_edge_chain_sample, EdgeChainSample>((Trims.Count, normalized.Count, mode),
            static sample => new EdgeChainSample(
                sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent, sample.normal, sample.normal_curvature,
                (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge),
            samples => {
                fixed (rhino_edge_chain_link* first = links.AsSpan())
                fixed (double* parameters = normalized.AsSpan()) {
                    return ModelingNative.rhino_edge_chain_evaluate((ON_Geometry*)Interop.NativeGeometryConstPointer(Brep), first, (nuint)links.Count,
                        (rhino_tangent_direction)mode, parameters, (nuint)normalized.Count, *samples, refused);
                }
            }, Brep)).MapFail(error => error switch {
                Fault<RhinoReason> fault => fault.Index.Match<Error>(
                    Some: at => at < links.Count ? fault with { Subject = Trims[at] } : fault with { Subject = normalized[at - links.Count], Index = at - links.Count },
                    None: () => fault),
                _ => error,
            });
}

[Description("""
    Rounds each edge by its own radius. One that stays sharp is refused by its number and place: out of range where the radius is longer than the edge,
    mismatched, at the corners it shares, where it can be rounded alone but not beside those already rounded, and declined where Rhino cannot round it
    """)]
public sealed record EdgeFillet(Map<int, Law> Radii) : IOperation<Brep, Shapes<Brep>> {
    private sealed record Arris(int Edge, Point3d Middle, Seq<Point3d> Ends, double Length, Seq<BrepEdgeFilletDistance> Stations) {
        internal double Reach { get; } = Stations.Map(static station => station.FilletDistance).Max(0d);
    }

    private sealed record Rounding(Seq<Arris> Edges, Seq<Brep> Pieces, Seq<(Seq<int> At, Error Error)> Refused);

    [Description("Multiplies every radius by its place in the model")]
    public Option<ScalarField> Scale { get; init; }
    public Option<Spacing> Sampling { get; init; }
    public BlendType Blend { get; init; } = BlendType.Fillet;
    public RailType Rail { get; init; } = RailType.RollingBall;
    public bool Setback { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Brep brep) => Attempt(conditions, brep).Bind(static made => made.Whole);

    public IO<Shapes<Brep>> Attempt(Conditions conditions, Brep brep)
        => IO.lift((Conversions.Known(Blend), Conversions.Known(Rail)).Apply(static (_, _) => unit).As()) >> Operations.Abandonable(Seq(brep), held => Rounded(conditions, held[0]));

    private IO<Shapes<Brep>> Rounded(Conditions conditions, Brep brep)
        => (from read in toSeq(Radii.AsIterable()).Map(static row => (Source: row.Key, Item: row))
                .Apart(conditions with { Progress = None }, row => IO.lift(() => Read(conditions.Tolerances, brep, row.Key, row.Value)))
            let worn = toSeq(read.Made.Map(static row => row.Made).Filter(static arris => arris.Reach > 0d).OrderBy(static arris => arris.Reach / arris.Length)).Strict()
            let sharp = new Rounding([], [], read.Refused)
            from rounding in worn.IsEmpty ? IO.pure(sharp) : Fitted(edges => Cut(conditions.Tolerances, brep, edges), sharp, worn)
            from pieces in rounding.Edges.IsEmpty ? Calls.Copied(brep).Map(static copy => Seq(copy)) : IO.pure(rounding.Pieces)
            select new Shapes<Brep>(pieces) { Refused = toSeq(rounding.Refused.OrderBy(static row => row.At[0])).Strict() }).BracketFail();

    private static IO<Rounding> Fitted(Func<Seq<Arris>, IO<Seq<Brep>>> cut, Rounding held, Seq<Arris> more, Option<Error> failed = default)
        => failed.Match(Some: static error => IO.pure(Fin.Fail<Seq<Brep>>(error)), None: () => Tried(cut(held.Edges + more))).Bind(outcome => outcome.Match(
            Succ: pieces => IO.lift(() => Calls.Disposed(held.Pieces)).Map(_ => held with { Edges = held.Edges + more, Pieces = pieces }),
            Fail: error => more switch {
                [var only] => Told(cut, held.Edges, only, error).Map(told => held with { Refused = held.Refused.Add((Seq(only.Edge), told)) }),
                _ => Fitted(cut, held, more.Take(more.Count / 2)).Bind(half =>
                    Fitted(cut, half, more.Skip(more.Count / 2), Conversions.Present(half.Refused.Count == held.Refused.Count, error))),
            }));

    private static IO<Fin<Seq<Brep>>> Tried(IO<Seq<Brep>> cut)
        => Scopes.Acquired(cut).Map(static pieces => Fin.Succ(pieces)) | @catch(static error => !error.WasCancelled, static error => IO.pure(Fin.Fail<Seq<Brep>>(error)));

    private static IO<Error> Told(Func<Seq<Arris>, IO<Seq<Brep>>> cut, Seq<Arris> rounded, Arris only, Error error) {
        Seq<Point3d> shared = only.Ends.Filter(end => rounded.Exists(other => other.Ends.Exists(end.Equals))).Strict();
        bool longer = only.Reach > only.Length;
        IO<bool> alone = longer || shared.IsEmpty ? IO.pure(value: false) : Tried(cut([only])).Map(static made => made.IsSucc).Bracket();
        return alone.Map<Error>(fits => Fault.Of(longer ? RhinoReason.OutOfRange : fits ? RhinoReason.Mismatched : RhinoReason.Declined,
            Seq<Finding>(new Finding.Located(DefectKind.UnroundedEdges, fits ? shared : [only.Middle])), only.Edge, error));
    }

    private IO<Seq<Brep>> Cut(Tolerances tolerances, Brep brep, Seq<Arris> edges)
        => (from pieces in Scopes.Acquired(Calls.Many(() => Brep.CreateFilletEdgesVariableRadius(
                brep, edges.Map(static arris => arris.Edge), edges.AsEnumerable().ToDictionary(static arris => arris.Edge, static IList<BrepEdgeFilletDistance> (arris) => [.. arris.Stations]),
                Blend, Rail, Setback, tolerances.Absolute, tolerances.Angle)))
            from closed in IO.lift(() => !brep.IsSolid || pieces.ForAll(static piece => piece.IsSolid)
                ? Fin.Succ(unit)
                : Fault.Of(RhinoReason.Declined, Diagnosis.Located(tolerances.Absolute, pieces, DefectKind.NakedEdges)))
            select pieces).BracketFail();

    // --- [STATIONS]

    private Fin<Arris> Read(Tolerances tolerances, Brep brep, int index, Law law)
        => from bounded in Conversions.Within(index, brep.Edges.Count)
           let edge = brep.Edges[index]
           let radius = Scale.Map(field => new Law(along => law.At(along) * field.Distance(edge.PointAtNormalizedLength(along).ToVector3D()))).IfNone(law)
           let length = edge.GetLength()
           from sampled in radius.Sampled(tolerances, edge, Sampling.IfNone(() => new Spacing.Stations(CurveMeasure.NormalizedLength, Followed(tolerances.Absolute, length, radius))))
           from present in Fault.Unless(!sampled.IsEmpty, RhinoReason.Missing, Sampling, index)
           from stations in Calls.Each(sampled, (station, _) => station.Value is >= 0d and < double.PositiveInfinity
               ? Fin.Succ(new BrepEdgeFilletDistance(station.Parameter, station.Value))
               : Fault.Of(RhinoReason.OutOfRange, station, index))
           select new Arris(index, edge.PointAt(edge.Domain.Mid), Seq(edge.StartVertex.Location, edge.EndVertex.Location), length, stations);

    private static Seq<double> Followed(double tolerance, double length, Law radius) {
        Seq<double> keys = radius is Response<double> response ? [0d, .. response.Knots.Map(static knot => knot.At).Filter(static at => at is > 0d and < 1d), 1d] : [0d, 1d];
        return radius is double or ValueTuple<double, double> ? keys : keys[0].Cons(keys.Zip(keys.Tail).Bind(span => Between(span.First, span.Second))).Strict();

        Seq<double> Between(double from, double to) {
            double later = double.Lerp(from, to, 1d / Constants.GoldenRatio);
            double earlier = double.Lerp(to, from, 1d / Constants.GoldenRatio);
            return (to - from) * length > double.Max(tolerance, double.Abs(radius.At(later))) && double.Max(Departure(earlier), Departure(later)) > tolerance
                ? Between(from, later) + Between(later, to)
                : [to];

            double Departure(double at) => double.Abs(radius.At(at) - double.Lerp(radius.At(from), radius.At(to), (at - from) / (to - from)));
        }
    }
}

[Description("Shape of a fillet across its rails")]
public closed record FilletSection {
    public static FilletSection Chamfer { get; } = new Plain(nameof(Chamfer),
        static (engine, railDegree, extend, fillets) => engine.Lines(railDegree, extend, fillets), Brep.FilletSurfaceSettings.CreateChamferSettings);
    public static FilletSection Arc { get; } = new Plain(nameof(Arc),
        static (engine, railDegree, extend, fillets) => engine.RationalArcs(railDegree, extend, fillets),
        static (radius, _, tolerance, trim, extend) => Brep.FilletSurfaceSettings.CreateRationalArcSettings(radius, tolerance, trim, extend));
    public static FilletSection G2 { get; } = new Plain(nameof(G2),
        static (engine, railDegree, extend, fillets) => engine.G2ChordalQuintic(railDegree, extend, fillets),
        static (radius, _, tolerance, trim, extend) => Brep.FilletSurfaceSettings.CreateG2BlendSettings(radius, tolerance, trim, extend));

    private sealed record Plain(string Name, Func<SurfaceFilletBase, int, bool, List<Brep>, bool> Drawn, Func<double, double, double, bool, bool, Brep.FilletSurfaceSettings> Settings)
        : FilletSection {
        public override string ToString() => Name;
    }

    [Description("An arc drawn without weights, whose tangent and inner control points move between -1 and 1")]
    public sealed record Polynomial([property: Range(3, 5)] int Degree) : FilletSection {
        public Option<double> Tangent { get; init; }
        public Option<double> Inner { get; init; }

        internal double[] Sliders => [Tangent.IfNone(0d), Inner.IfNone(0d)];
        internal bool Shaped => Tangent.IsSome || Inner.IsSome;
    }

    internal Seq<(int Degree, double[] Sliders)> Curved
        => this switch {
            Polynomial section => [(section.Degree, section.Sliders)],
            Plain => this == Arc ? [(2, [0d, 0d])] : [],
        };

    internal Fin<Unit> Valid
        => Fault.Unless(this is not Polynomial section
            || (section is { Degree: 3, Inner.IsNone: true } or { Degree: 4 or 5 } && toSeq(section.Sliders).ForAll(static slider => slider is >= -1d and <= 1d)), RhinoReason.OutOfRange, this);

    internal bool Emitted(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets)
        => this switch {
            Plain plain => plain.Drawn(engine, railDegree, extend, fillets),
            Polynomial { Degree: 3, Shaped: false } => engine.NonRationalCubicArcs(railDegree, extend, fillets),
            Polynomial { Degree: 3, Sliders: var sliders } => engine.NonRationalCubic(railDegree, sliders[0], extend, fillets),
            Polynomial { Degree: 4, Shaped: false } => engine.NonRationalQuarticArcs(railDegree, extend, fillets),
            Polynomial { Degree: 4, Sliders: var sliders } => engine.NonRationalQuartic(railDegree, sliders[0], sliders[1], extend, fillets),
            Polynomial { Shaped: false } => engine.NonRationalQuinticArcs(railDegree, extend, fillets),
            Polynomial { Sliders: var sliders } => engine.NonRationalQuintic(railDegree, sliders[0], sliders[1], extend, fillets),
        };

    internal Fin<Brep.FilletSurfaceSettings> Configured(double radius, double second, double tolerance, bool trim, bool extend)
        => this switch {
            Plain plain => plain.Settings(radius, second, tolerance, trim, extend),
            Polynomial { Sliders: [>= -0.95d and <= 0.95d and var tangent, >= -0.95d and <= 0.95d and var inner], Degree: var degree } =>
                Brep.FilletSurfaceSettings.CreateNonRationalSettings(radius, tolerance, degree, tangent, inner, trim, extend),
            Polynomial section => Fault.Of(RhinoReason.OutOfRange, section),
        };
}

[Description("How closely the rail of a fillet repeats the degree, spans and control points of the curve it runs along")]
public enum RailMatching { None, Structure, StructureToTolerance }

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
    [Description("Equal Bézier surfaces the fillet is divided into along its rail, for a rail that matches no curve")]
    public int Beziers { get; init; }
    public RailMatching Matching { get; init; }
    public bool Extend { get; init; }
    public FilletSurfaceSplitType Split { get; init; }
    public bool TangentChain { get; init; }

    private bool Free => (Matching, Beziers) is (RailMatching.None, 0);

    public IO<FilletShapes> Run(Conditions conditions, FilletContact contact)
        => Calls.OnGeometry(contact.Held, IO.lift(() => Validated(contact)).Bind(_ => Constructed(conditions.Tolerances.Absolute, contact)));

    private Fin<Unit> Validated(FilletContact contact)
        => from split in Conversions.Known(Split)
           from radius in Fault.Unless(contact switch {
               FilletContact.Faces faces => faces.Radius is > 0d and < double.PositiveInfinity && faces.SecondRadius.ForAll(static radius => radius is > 0d and < double.PositiveInfinity),
               FilletContact.FaceAndCurve curve => curve.Radius is > 0d and < double.PositiveInfinity,
               FilletContact.FaceAndRail => true,
           }, RhinoReason.OutOfRange, contact)
           from matching in Conversions.Known(Matching)
           from rail in Fault.Unless(RailDegree is 3 or 5 && Beziers >= 0 && (Matching is RailMatching.None || Beziers is 0), RhinoReason.OutOfRange, (RailDegree, Matching, Beziers))
           from section in Section.Valid
           from point in contact is FilletContact.FaceAndCurve curve ? Conversions.Within(curve.Curve.Domain, curve.At).Map(static _ => unit) : unit
           select unit;

    private IO<FilletShapes> Constructed(double tolerance, FilletContact contact)
        => (contact, Section.Curved, Matching) switch {
            (not FilletContact.Faces, _, _) when TangentChain => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, TangentChain))),
            (FilletContact.Faces faces, _, _) when TangentChain || Split is FilletSurfaceSplitType.Split =>
                faces.AllowExtend || (faces.SecondRadius.IsSome && Section != FilletSection.Chamfer)
                    ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (faces, Section)))
                    : Configured(faces.Radius, faces.SecondRadius, tolerance, settings =>
                        (Brep.CreateFilletSurface(faces.First.Face, faces.First.At, faces.Second.Face, faces.Second.At, settings, out Brep.FilletSurfaceResults? results), results)),
            (FilletContact.Faces faces, _, _) => Engined(() => faces.SecondRadius
                .Map(second => new FilletEngine(faces, second, tolerance))
                .IfNone(() => new FilletEngine(faces, tolerance))),
            (FilletContact.FaceAndRail rail, [], _) => Engined(() => new FilletEngine(rail, tolerance)),
            (FilletContact.FaceAndRail rail, [var arc, ..], RailMatching.None) =>
                Listed((fillets, first, second) => (rail.Rail.FilletSurfaceToRail(
                    rail.RailFace, rail.Face.Face, rail.Face.At.X, rail.Face.At.Y, RailDegree, arc.Degree, arc.Sliders, Beziers,
                    Extend, Split, tolerance, fillets, first, second, out double[]? fit), fit)),
            (FilletContact.FaceAndRail, _, _) => IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (contact, Section, Matching))),
            (FilletContact.FaceAndCurve curve, _, _) when Section == FilletSection.Chamfer => Engined(() => new FilletEngine(curve, tolerance)),
            (FilletContact.FaceAndCurve curve, [var arc, ..], _) when Split is FilletSurfaceSplitType.Nothing && !Extend =>
                Listed((fillets, _, _) => (curve.Curve.FilletSurfaceToCurve(
                    curve.Face.Face, curve.At, curve.Face.At.X, curve.Face.At.Y, curve.Radius, (int)Matching, RailDegree, arc.Degree, arc.Sliders,
                    Beziers, tolerance, fillets, out double[]? fit), fit)),
            (FilletContact.FaceAndCurve curve, _, _) => Configured(curve.Radius, None, tolerance, settings =>
                (Brep.CreateFilletSurfaceCurve(curve.Face.Face, curve.Face.At, curve.Curve, curve.At, settings, out Brep.FilletSurfaceResults? results), results)),
        };

    private IO<FilletShapes> Configured(double radius, Option<double> second, double tolerance,
        Func<Brep.FilletSurfaceSettings, (bool Accepted, Brep.FilletSurfaceResults? Results)> host)
        => (from free in IO.lift(Fault.Unless(Free && RailDegree is 3, RhinoReason.Unsupported, (Section, RailDegree, Matching, Beziers)))
            from options in IO.lift(() => Section.Configured(radius, second.IfNone(radius), tolerance, Split is FilletSurfaceSplitType.Trim, Extend))
            from continued in IO.lift(() => options.ContinueAcrossTangentFaces = TangentChain)
            from response in Scopes.Captured(() => host(options), static made =>
                [.. made.Results?.Fillets ?? [], .. made.Results?.OutBreps0 ?? [], .. made.Results?.OutBreps1 ?? []])
            from accepted in IO.lift(Fault.Unless(response.Accepted, RhinoReason.Declined, (Section, Split)))
            from results in IO.lift(Conversions.Required(response.Results, subject: (Section, Split)))
            from shapes in ShapesOf(results.Fillets, results.OutBreps0, results.OutBreps1)
            select shapes).BracketFail();

    private IO<FilletShapes> Engined(Func<SurfaceFilletBase> make)
        => Split is FilletSurfaceSplitType.Split || !Free
            ? IO.fail<FilletShapes>(Fault.Of(RhinoReason.Unsupported, (Section, Split, Matching, Beziers)))
            : (from engine in use(make)
               from initialized in Calls.Accepted(engine.IsInitialized)
               from shapes in Listed((fillets, first, second) =>
                   (Section.Emitted(engine, RailDegree, Extend, fillets) && (Split is not FilletSurfaceSplitType.Trim || engine.TrimBreps(Extend, first, second)), null))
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
