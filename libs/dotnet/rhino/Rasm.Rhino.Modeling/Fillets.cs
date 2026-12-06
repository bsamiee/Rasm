using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ArcDegree {
    public static readonly ArcDegree Cubic = new(
        3, static (engine, rail, tangent, _, extend, fillets) => engine.NonRationalCubic(rail, tangent, extend, fillets), static (engine, rail, extend, fillets) => engine.NonRationalCubicArcs(rail, extend, fillets));
    public static readonly ArcDegree Quartic = new(
        4, static (engine, rail, tangent, inner, extend, fillets) => engine.NonRationalQuartic(rail, tangent, inner, extend, fillets), static (engine, rail, extend, fillets) => engine.NonRationalQuarticArcs(rail, extend, fillets));
    public static readonly ArcDegree Quintic = new(
        5, static (engine, rail, tangent, inner, extend, fillets) => engine.NonRationalQuintic(rail, tangent, inner, extend, fillets), static (engine, rail, extend, fillets) => engine.NonRationalQuinticArcs(rail, extend, fillets));

    internal int Degree { get; }

    [UseDelegateFromConstructor]
    internal partial bool Shaped(SurfaceFilletBase engine, int railDegree, double tangent, double inner, bool extend, List<Brep> fillets);

    [UseDelegateFromConstructor]
    internal partial bool Arcs(SurfaceFilletBase engine, int railDegree, bool extend, List<Brep> fillets);
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record FilletSection {
    public sealed record Lines : FilletSection;

    public sealed record G2 : FilletSection;

    public sealed record Rational : FilletSection;

    public sealed record NonRational(ArcDegree Arc) : FilletSection {
        public double Tangent { get; init; }

        public double Inner { get; init; }
    }

    internal Option<(int Degree, Seq<double> Sliders)> Shape => Switch(
        lines: static _ => Option<(int Degree, Seq<double> Sliders)>.None,
        g2: static _ => Option<(int Degree, Seq<double> Sliders)>.None,
        rational: static _ => Some((Degree: 2, Sliders: Seq<double>())),
        nonRational: static section => Some((section.Arc.Degree, Sliders: Seq(section.Tangent, section.Inner))));

    internal bool Emit(SurfaceFilletBase engine, FilletOptions options, List<Brep> fillets) =>
        Switch(
            (Engine: engine, options.RailDegree, options.Extend, Fillets: fillets),
            lines: static (at, _) => at.Engine.Lines(at.RailDegree, at.Extend, at.Fillets),
            g2: static (at, _) => at.Engine.G2ChordalQuintic(at.RailDegree, at.Extend, at.Fillets),
            rational: static (at, _) => at.Engine.RationalArcs(at.RailDegree, at.Extend, at.Fillets),
            nonRational: static (at, section) => section is { Tangent: 0d, Inner: 0d }
                ? section.Arc.Arcs(at.Engine, at.RailDegree, at.Extend, at.Fillets)
                : section.Arc.Shaped(at.Engine, at.RailDegree, section.Tangent, section.Inner, at.Extend, at.Fillets));

    internal Brep.FilletSurfaceSettings Settings(double radius, double second, double tolerance, FilletOptions options) =>
        Switch(
            (Radius: radius, Second: second, Tolerance: tolerance, Trim: options.Split is FilletSurfaceSplitType.Trim, options.Extend),
            lines: static (at, _) => Brep.FilletSurfaceSettings.CreateChamferSettings(at.Radius, at.Second, at.Tolerance, at.Trim, at.Extend),
            g2: static (at, _) => Brep.FilletSurfaceSettings.CreateG2BlendSettings(at.Radius, at.Tolerance, at.Trim, at.Extend),
            rational: static (at, _) => Brep.FilletSurfaceSettings.CreateRationalArcSettings(at.Radius, at.Tolerance, at.Trim, at.Extend),
            nonRational: static (at, section) => Brep.FilletSurfaceSettings.CreateNonRationalSettings(at.Radius, at.Tolerance, section.Arc.Degree, section.Tangent, section.Inner, at.Trim, at.Extend));
}

[SmartEnum<int>]
public sealed partial class CurveAlignment {
    public static readonly CurveAlignment Ignore = new(0);
    public static readonly CurveAlignment Match = new(1);
    public static readonly CurveAlignment MatchToTolerance = new(2);
}

public sealed record FilletOptions {
    public int RailDegree { get; init; } = 3;

    public bool Extend { get; init; }

    public FilletSurfaceSplitType Split { get; init; }

    public bool TangentChain { get; init; }

    public int BezierSurfaces { get; init; }

    public CurveAlignment Alignment { get; init; } = CurveAlignment.Ignore;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record FilletContact {
    public sealed record Faces(BrepFace A, Point2d UvA, BrepFace B, Point2d UvB, double Radius) : FilletContact {
        public Option<double> SecondRadius { get; init; }

        public bool AllowExtend { get; init; }
    }

    public sealed record Rail(BrepFace RailFace, Curve Rail3d, BrepFace Face, Point2d Uv) : FilletContact;

    public sealed record FaceCurve(BrepFace Face, Point2d Uv, Curve Rail3d, double T, double Radius) : FilletContact;
}

public sealed record FilletFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature);

public sealed record FilletResult(Seq<Brep> Fillets, Seq<Brep> Trimmed0, Seq<Brep> Trimmed1, Option<FilletFit> Fit);

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FilletEngine : SurfaceFilletBase {
    internal FilletEngine(FilletContact.Faces faces, double tolerance)
        : base(faces.A, faces.UvA, faces.B, faces.UvB, faces.Radius, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.Faces faces, double second, double tolerance)
        : base(faces.A, faces.UvA, faces.B, faces.UvB, faces.Radius, second, faces.AllowExtend, tolerance) { }

    internal FilletEngine(FilletContact.Rail rail, double tolerance)
        : base(rail.RailFace, rail.Rail3d, rail.Face, rail.Uv, tolerance) { }

    internal FilletEngine(FilletContact.FaceCurve curve, double tolerance)
        : base(curve.Face, curve.Uv, curve.Rail3d, curve.T, curve.Radius, tolerance) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fillets {

    // --- [EDGES]

    public static IO<Seq<Brep>> Edges(Tolerances tolerances, Brep brep, Map<int, Law> radii, Spacing sampling, BlendType blendType, RailType railType, bool setbackFillets) =>
        from held in IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, toSeq(radii.Keys)))
        from filleted in toSeq(radii.Values).ForAll(static radius => radius is Law.Constant or Law.Linear)
            ? Products.Many(() => Brep.CreateFilletEdges(brep, held, radii.Values.Select(static radius => radius.At(0d)), radii.Values.Select(static radius => radius.At(1d)),
                blendType, railType, setbackFillets, tolerances.Absolute, tolerances.Angle))
            : from distances in IO.lift(() => toSeq(radii.Keys).Traverse(edge => radii[edge] switch {
                var radius => radius.Sampling(sampling).Along(tolerances, brep.Edges[edge])
                    .Map(stations => (Edge: edge, Distances: stations.Map(station => new BrepEdgeFilletDistance(station.Parameter, radius.At(station.Normalized))).Strict())),
            }).As())
              from variable in Products.Many(() => Brep.CreateFilletEdgesVariableRadius(brep, held,
                  distances.AsEnumerable().ToDictionary(static row => row.Edge, static IList<BrepEdgeFilletDistance> (row) => [.. row.Distances]),
                  blendType, railType, setbackFillets, tolerances.Absolute, tolerances.Angle))
              select variable
        select filleted;

    // --- [SURFACES]

    public static IO<FilletResult> Surface(Tolerances tolerances, FilletContact contact, FilletSection section, FilletOptions options) =>
        contact.Switch(
            (Tolerance: tolerances.Absolute, Section: section, Options: options),
            faces: static (at, faces) => at.Options.TangentChain || at.Options.Split is FilletSurfaceSplitType.Split
                ? from chamfered in IO.lift(Fault.Unless(at.Section is FilletSection.Lines || faces.SecondRadius.IsNone, RhinoReason.Unsupported, at.Section))
                  from filleted in Configured(at.Section.Settings(faces.Radius, faces.SecondRadius.IfNone(faces.Radius), at.Tolerance, at.Options), at.Options, settings =>
                      (Brep.CreateFilletSurface(faces.A, faces.UvA, faces.B, faces.UvB, settings, out Brep.FilletSurfaceResults? results), results))
                  select filleted
                : Emitted(() => faces.SecondRadius.Match(Some: second => new FilletEngine(faces, second, at.Tolerance), None: () => new FilletEngine(faces, at.Tolerance)), at.Section, at.Options),
            rail: static (at, rail) => Unchained(at.Options).Bind(_ => at.Section.Shape.Match(
                Some: arc => Fitted(faceAngles: 2, (fillets, first, second) => (
                    rail.Rail3d.FilletSurfaceToRail(rail.RailFace, rail.Face, rail.Uv.X, rail.Uv.Y, at.Options.RailDegree, arc.Degree, arc.Sliders, at.Options.BezierSurfaces, at.Options.Extend,
                        at.Options.Split, at.Tolerance, fillets, first, second, out double[]? fit), fit)),
                None: () => Emitted(() => new FilletEngine(rail, at.Tolerance), at.Section, at.Options))),
            faceCurve: static (at, curve) => Unchained(at.Options).Bind(_ => (at.Section.Shape.Case, at.Options.Split) switch {
                ((int degree, Seq<double> sliders), FilletSurfaceSplitType.Nothing) => Fitted(faceAngles: 1, (fillets, _, _) => (
                    curve.Rail3d.FilletSurfaceToCurve(curve.Face, curve.T, curve.Uv.X, curve.Uv.Y, curve.Radius, at.Options.Alignment, at.Options.RailDegree, degree, sliders,
                        at.Options.BezierSurfaces, at.Tolerance, fillets, out double[]? fit), fit)),
                (null, FilletSurfaceSplitType.Nothing or FilletSurfaceSplitType.Trim) => Emitted(() => new FilletEngine(curve, at.Tolerance), at.Section, at.Options),
                _ => from blended in IO.lift(Fault.Unless(at.Section is not FilletSection.Lines, RhinoReason.Unsupported, at.Section))
                     from filleted in Configured(at.Section.Settings(curve.Radius, curve.Radius, at.Tolerance, at.Options), at.Options, settings =>
                         (Brep.CreateFilletSurfaceCurve(curve.Face, curve.Uv, curve.Rail3d, curve.T, settings, out Brep.FilletSurfaceResults? results), results))
                     select filleted,
            }));

    private static IO<Unit> Unchained(FilletOptions options) => IO.lift(Fault.Unless(!options.TangentChain, RhinoReason.Unsupported, options));

    private static IO<FilletResult> Configured(Brep.FilletSurfaceSettings settings, FilletOptions options, Func<Brep.FilletSurfaceSettings, (bool Accepted, Brep.FilletSurfaceResults? Results)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) =>
        from held in Products.Accepted(() => {
            settings.ContinueAcrossTangentFaces = options.TangentChain;
            return host(settings);
        }, member, line)
        let kept = options.Split is not FilletSurfaceSplitType.Nothing
        from result in Decoded(held?.Fillets, kept ? held?.OutBreps0 : null, kept ? held?.OutBreps1 : null, None, member, line)
        select result;

    private static IO<FilletResult> Emitted(Func<SurfaceFilletBase> make, FilletSection section, FilletOptions options, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) =>
        from unsplit in IO.lift(Fault.Unless(options.Split is not FilletSurfaceSplitType.Split, RhinoReason.Unsupported, options))
        from engine in use(make)
        from initialized in Products.Accepted(engine.IsInitialized, member, line)
        from made in Products.Accepted(() => {
            List<Brep> fillets = [];
            List<Brep> first = [];
            List<Brep> second = [];
            return (section.Emit(engine, options, fillets) && (options.Split is FilletSurfaceSplitType.Nothing || engine.TrimBreps(options.Extend, first, second)), (Fillets: fillets, First: first, Second: second));
        }, member, line)
        from result in Decoded(made.Fillets, made.First, made.Second, None, member, line)
        select result;

    private static IO<FilletResult> Fitted(int faceAngles, Func<List<Brep>, List<Brep>, List<Brep>, (bool Accepted, double[]? Fit)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) =>
        from made in Products.Accepted(() => {
            List<Brep> fillets = [];
            List<Brep> first = [];
            List<Brep> second = [];
            (bool accepted, double[]? fit) = host(fillets, first, second);
            return (accepted, (Fillets: fillets, First: first, Second: second, Fit: fit));
        }, member, line)
        let fit = Conversions.Rows(made.Fit)
        from measured in IO.lift(Fault.Unless(fit.Count >= faceAngles + 4, RhinoReason.Missing, (member, line)))
        from result in Decoded(made.Fillets, made.First, made.Second, Some(new FilletFit(fit.Take(2), fit.Skip(2).Take(faceAngles), fit[faceAngles + 2], fit[faceAngles + 3])), member, line)
        select result;

    private static IO<FilletResult> Decoded(IEnumerable<Brep>? fillets, IEnumerable<Brep>? first, IEnumerable<Brep>? second, Option<FilletFit> fit, string member, int line) =>
        from made in Products.Many(() => fillets ?? [], required: false, member, line)
        from trimmed0 in Products.Many(() => first ?? [], required: false, member, line)
        from trimmed1 in Products.Many(() => second ?? [], required: false, member, line)
        select new FilletResult(made, trimmed0, trimmed1, fit);
}
