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
            (section.Shape, section.Ring with { Depth = 0d, LeftJamb = 0d, RightJamb = 0d }, arch.Wall.Map(wall => wall.Above / arch.Length)),
            static key => from ring in new RingSection(key.Shape, key.Ring).Masonry(key.Above).ToOption()
                          from found in toSeq(Stability.Items).Choose(stability => ring.Range(CancellationToken.None, stability.Band).ToOption().Bind(static range => range.Least).Map(line => (Stability: stability, Line: line))).Head
                          select new Standing(found.Stability, found.Line, ring.Blocks.Bind(static block => block).Sum(static load => -load.Force.Imaginary))));

    public static string Sentence(Arch arch, Option<Standing> standing) => standing.Map(static held => held.Stability.Sentence).IfNone(arch.Wall.IsSome ? "Held by its wall" : "Cannot stand alone");

    // --- [THINNEST]

    private static readonly ConcurrentLru<(ArchShape Shape, ArchRing Ring, Stability Stability), Option<double>> s_thinnest = new(64);

    public static Seq<Landmark> Places(ArchState state)
        => (Section(state.Arch, state.Stone), Section(state.Placed, state.Placed.Ring.IfNone(state.Stone))) switch {
            var (now, placed) when now == placed => Seq((Stability: Stability.Edge, Name: "Thinnest that stands"), (Stability: Stability.MiddleThird, Name: "Middle third"))
                .Choose(row => Thinnest(now, row.Stability).Map(crown => new Landmark(crown * state.Span, row.Name))).Strict(),
            _ => [],
        };

    private static RingSection Section(Arch arch, ArchRing ring)
        => new(arch.Shape, ring.Scaled(1d / arch.Length, 1d / arch.Length, 0d) with { Crown = 1d, LeftJamb = 0d, RightJamb = 0d });

    private static Option<double> Thinnest(RingSection section, Stability stability)
        => s_thinnest.GetOrAdd((section.Shape, section.Ring, stability), key =>
            ParameterSpan.Validated(1d / 250d, double.Min(0.5, key.Shape.Profile.Thickest))
                .Bind(span => MasonryRing.Critical(crown => new RingSection(key.Shape, key.Ring with { Crown = crown }).Masonry(None), span, key.Stability.Band, 1e-5, CancellationToken.None))
                .ToOption());

    // --- [DRAWING]

    private static readonly WidgetPaint s_strained = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 245d, 184d, 61d));

    public Widget Drawn(Arch arch) {
        Seq<ScalarPoint> through = Line.Joints.Map(joint => (ScalarPoint)arch.At(joint.At)).Strict();
        Seq<(double Strain, ScalarPoint At)> joints = Line.Joints.Map(joint => (double.Abs(joint.Eccentricity), (ScalarPoint)arch.At(joint.At))).Strict();
        return Band(arch)
            + new WidgetPart(new Primitive.Path(through) { Degree = 3, Interpolated = true }) { Role = WidgetRole.Line, Style = s_thrust }
            + new Widget(joints.Zip(joints.Tail).Filter(static pair => double.Max(pair.First.Strain, pair.Second.Strain) > 1d / 3d + 2e-3)
                .Map(static pair => new WidgetPart(new Primitive.Path(pair.First.At, pair.Second.At)) { Role = WidgetRole.Line, Style = s_thrust with { Stroke = s_strained } }).Strict())
            + new Widget(joints.Filter(static joint => joint.Strain > 0.93)
                .Map(static joint => new WidgetPart(new Primitive.Path(joint.At)) { Role = WidgetRole.Modified, Style = new WidgetStyle { Stroke = s_strained, Extent = Some<Scalar>(2.8d) } }).Strict());
    }

    public Widget Pushing(Arch arch) {
        ScalarPoint at = arch.At(Line.Joints[^1].At);
        WidgetPart foot = WidgetPart.Anchored(arch.At(Line.Joints[^1].At));
        ScalarPoint tip = at.Offset(arch.Facing, double.Clamp(80d * Push, 8d, 46d) * new Scalar.PointAt(foot), -36d * new Scalar.PointAt(foot));
        return foot
            + new WidgetPart(new Primitive.Path(at, tip) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Line, Style = s_thrust with { Width = Some<Scalar>(2d) } }
            + new WidgetPart(new Primitive.Label(Readout.Of($"{(Scalar)Push} of its weight, push at each foot"), tip) { Places = LabelPlace.Near, Priority = 4, Most = 80d }) { Role = WidgetRole.Readout };
    }

    private static readonly WidgetStyle s_thrust = new() { Width = Some<Scalar>(2.4d), Reveal = WidgetReveal.Always };

    private static Widget Band(Arch arch)
        => arch.Section.Map(section => toSeq(MathNet.Numerics.Generate.LinearSpaced(91, 0d, 2d)).Map(along => new Joint(section.Inner(along), section.Outer(along))).Strict())
            .Map(joints => new WidgetPart(new Primitive.Path((joints.Map(static joint => joint.At(-1d / 3d)) + joints.Rev().Map(static joint => joint.At(1d / 3d))).Map(at => (ScalarPoint)arch.At(at)).Strict()) { Closed = true }) {
                Role = WidgetRole.Sweep, Style = new WidgetStyle { Width = Some<Scalar>(0d), Opacity = Some<Scalar>(0.8d), Reveal = WidgetReveal.Always },
            }).Map(static part => (Widget)part).IfNone(Widget.Empty);
}
