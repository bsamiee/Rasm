using System.Numerics;
using Arches.Profiles;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Stability {
    public static readonly Stability MiddleThird = new(ThrustBand.MiddleThird, "Stands, line in the middle third");
    public static readonly Stability Ring = new(ThrustBand.Create(0.9), "Stands, line outside the middle third");
    public static readonly Stability Edge = new(ThrustBand.Ring, "Barely stands, line at its edge");

    public ThrustBand Band { get; }
    public string Sentence { get; }
}

internal sealed record Standing(Stability Stability, ThrustLine Line, double Weight) {

    // --- [SOLVING]

    public double Push => Line.Thrust / Weight;

    private static readonly ConcurrentLru<(ArchShape Shape, ArchRing Ring, Option<double> Above), Option<Standing>> s_solved = new(64);

    public static Option<Standing> Of(Arch arch)
        => arch.Section.Bind(section => s_solved.GetOrAdd(
            (section.Shape, section.Ring with { Depth = 0d, LeftJamb = 0d, RightJamb = 0d }, arch.Above),
            static key => from ring in new RingSection(key.Shape, key.Ring).Masonry(key.Above).ToOption()
                          from found in toSeq(Stability.Items).Choose(stability => ring.Range(CancellationToken.None, stability.Band).ToOption().Bind(static range => range.Least).Map(line => (Stability: stability, Line: line))).Head
                          select new Standing(found.Stability, found.Line, ring.Blocks.Bind(static block => block).Sum(static load => -load.Force.Imaginary))));

    public static string Sentence(Arch arch, Option<Standing> standing)
        => standing.Map(static held => held.Stability.Sentence).IfNone(arch.Wall.IsSome ? "Held by its wall" : "Cannot stand alone");

    // --- [THINNEST]

    private static readonly ConcurrentLru<(ArchShape Shape, ArchRing Ring, Option<double> Above, Stability Stability), Option<double>> s_thinnest = new(64);

    public static Seq<Landmark> Places(ArchState state)
        => Bare(state.Arch, state.Stone) == Bare(state.Placed, state.Placed.Ring.IfNone(state.Stone))
            ? Seq((Stability: Stability.Edge, Name: "Thinnest that stands"), (Stability: Stability.MiddleThird, Name: "Middle third"))
                .Choose(row => Thinnest(Bare(state.Arch, state.Stone), state.Arch.Above, row.Stability).Map(crown => new Landmark(crown * state.Span, row.Name))).Strict()
            : [];

    private static RingSection Bare(Arch arch, ArchRing ring)
        => new(arch.Shape, ring.Scaled(1d / arch.Length, 1d / arch.Length, 0d) with { Crown = 1d, LeftJamb = 0d, RightJamb = 0d });

    private static Option<double> Thinnest(RingSection section, Option<double> above, Stability stability)
        => s_thinnest.GetOrAdd((section.Shape, section.Ring, above, stability), static key =>
            ParameterSpan.Validated(1d / 250d, double.Min(0.5, key.Shape.Profile.Thickest))
                .Bind(span => MasonryRing.Critical(crown => new RingSection(key.Shape, key.Ring with { Crown = crown }).Masonry(key.Above), span, key.Stability.Band, 1e-5, CancellationToken.None))
                .ToOption());

    // --- [DRAWING]

    private const double Leeway = 2e-3;

    private const double Edged = 0.93;

    private static readonly Seq<(double Most, ColorBinding Paint, double Fill)> s_strains = [
        ((double)ThrustBand.MiddleThird + Leeway, WidgetStyleSheet.Ink, 0d),
        ((double)ThrustBand.Ring + Leeway, new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 245d, 184d, 61d)), 0d),
        (double.PositiveInfinity, WidgetStyleSheet.Refused, 1d),
    ];

    private static readonly WidgetStyle s_thrust = new() { Width = Some<Scalar>(2.4d), Reveal = WidgetReveal.Always };

    private static readonly WidgetStyle s_band = new() { Width = Some<Scalar>(0d), Opacity = Some<Scalar>(0.8d), Reveal = WidgetReveal.Always };

    private static (double Most, ColorBinding Paint, double Fill) Strained(double strain) => s_strains.Find(row => strain <= row.Most).IfNone(s_strains[^1]);

    public Widget Drawn(Arch arch) {
        Seq<(double Strain, Point3d At)> joints = Line.Joints.Map(joint => (Strain: double.Abs(joint.Eccentricity), At: arch.At(joint.At))).Strict();
        return Band(arch)
            + Optional(Curve.CreateInterpolatedCurve(joints.Map(static joint => joint.At), 3)).Map(line => Traced(line, joints)).IfNone(Widget.Empty)
            + new Widget(joints.Filter(static joint => joint.Strain > Edged).Map(static joint => Marked(Strained(joint.Strain), joint.At)).Strict());
    }

    private static Widget Traced(Curve line, Seq<(double Strain, Point3d At)> joints) {
        Seq<(double Strain, double Station)> stations = joints.Map(joint => (joint.Strain, Station: line.ClosestPoint(joint.At, out double station) ? station : line.Domain.T0)).Strict();
        return new Widget(toSeq(SuperLinq.SuperEnumerable.GroupAdjacent(
                stations.Zip(stations.Tail, static (near, far) => (Strained((near.Strain + far.Strain) / 2d).Paint, Start: near.Station, End: far.Station)),
                static span => span.Paint))
            .Choose(run => Optional(line.Trim(run.First().Start, run.Last().End)).Map(piece => new WidgetPart(new Primitive.Geometry(piece)) {
                Role = WidgetRole.Line, Style = s_thrust with { Stroke = Some<WidgetPaint>(run.Key) },
            }))
            .Strict());
    }

    private static WidgetPart Marked((double Most, ColorBinding Paint, double Fill) strain, Point3d at)
        => new(new Primitive.Path(at)) {
            Role = WidgetRole.Modified,
            Style = new WidgetStyle { Stroke = Some<WidgetPaint>(strain.Paint), Fill = WidgetStyleSheet.Tint(strain.Paint, strain.Fill), Width = Some<Scalar>(1.5d), Extent = Some<Scalar>(2.8d) },
        };

    public Widget Pushing(Arch bay) {
        JointThrust last = Line.Joints[^1];
        Point3d springing = bay.At(last.At);
        WidgetPart foot = WidgetPart.Anchored(springing);
        ScalarPoint tip = ((ScalarPoint)springing).Offset(bay.Facing, double.Clamp(80d * Push, 8d, 46d) * new Scalar.PointAt(foot), -36d * new Scalar.PointAt(foot));
        return foot
            + new WidgetPart(new Primitive.Path(springing, tip) { End = DimensionStyle.ArrowType.SolidTriangle }) {
                Role = WidgetRole.Line, Style = s_thrust with { Width = Some<Scalar>(2d), Stroke = Some<WidgetPaint>(Strained(double.Abs(last.Eccentricity)).Paint) },
            }
            + new WidgetPart(new Primitive.Label(Readout.Of($"{(Scalar)Push} of its weight").Weighted(Font.FontWeight.Semibold) + "\npush at each foot", tip) { Places = LabelPlace.Near, Priority = 4, Most = 80d }) {
                Role = WidgetRole.Readout,
            };
    }

    private static Widget Band(Arch arch)
        => arch.Section.Map(section => toSeq(MathNet.Numerics.Generate.LinearSpaced(91, 0d, 2d)).Map(along => new Joint(section.Inner(along), section.Outer(along))).Strict())
            .Map(joints => (Widget)new WidgetPart(new Primitive.Path((joints.Map(static joint => joint.At(-(double)ThrustBand.MiddleThird)) + joints.Rev().Map(static joint => joint.At((double)ThrustBand.MiddleThird))).Map(at => (ScalarPoint)arch.At(at)).Strict()) { Closed = true }) {
                Role = WidgetRole.Sweep, Style = s_band,
            })
            .IfNone(Widget.Empty);
}
