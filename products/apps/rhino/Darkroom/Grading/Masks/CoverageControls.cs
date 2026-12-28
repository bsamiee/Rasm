using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CoverageControls {
    internal static Unicolour Outline { get; } = new(ColourSpace.Rgb, 1d);
    private static readonly Unicolour s_shade = new(ColourSpace.Rgb, 0d);
    internal static Notation.Number Stops { get; } = new(1) { Signed = true, Suffix = Wording.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops { get; } = new Scale(Stops).Within(ScopeKind.Stops.Low, ScopeKind.Stops.High) with { Step = 0.1d };
    internal static Scale DistanceScale { get; } = Scale.Length.Above(0d);
    internal static CoverageSource.Ramp DefaultRamp { get; } = new(new UnitLine(Inside(UnitPoint.Top), Inside(UnitPoint.Bottom)));

    internal static Command<Workspace> Done { get; } = Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Pill.Done"), static workspace =>
        Workspace.Write(workspace.Document, static view => view with { Tool = None, Preview = None }));

    internal static Display<Workspace> Title(string key, string label, Option<string> detail)
        => Row.Show<Workspace>(key, _ => new View.Flex(PhysicalAxis.Horizontal,
            Seq<View>(new View.Text(label) { Role = TypeRole.Label }) + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()) {
            Align = UnitPoint.Center,
            Gap = Gap.Inner,
            Style = StyleRole.Button,
        });

    internal static Fin<IO<Unit>> Leaving(Workspace workspace, Guid id, Func<Effect, Fin<Effect>> edit)
        => workspace.Stack.Find(id).ToFin(Fault.Of(FinishingReason.Missing, id)).Bind(edit).Map(next =>
            workspace.Apply(new EffectEdit.Replace(next)) >> Workspace.Write(workspace.Document, static view => view with { Tool = None, Preview = None }));

    private static UnitPoint Inside(UnitPoint at) => UnitPoint.Clamped(System.Numerics.Vector2.Lerp(UnitPoint.Center.Vector, at.Vector, (float)Fraction.Half));

    internal static Widget RampAxis(Rectangle3d sheet, Bound<UnitLine> line, UnitLine place, bool firstStrong) {
        Point3d first = sheet.PointAt(place.From);
        Point3d last = sheet.PointAt(place.To);
        Seq<Fraction> divisions = Fraction.Partition(9);
        Rail rail = new(new Primitive.Path(first, last), 0d, 1d);
        Bound<UnitPoint> Handle(bool from) => line.Focused(held => Some(from ? held.From : held.To), (held, point) => (from, point) switch {
            (true, _) when point != held.To => held with { From = point },
            (false, _) when point != held.From => held with { To = point },
            _ => held,
        }) with { Key = new Key.Named(from ? nameof(UnitLine.From) : nameof(UnitLine.To)).Under(line.Key) };
        Vector3d run = last - first;
        Widget axis = run.IsTiny() ? Widget.Empty : RampGuide(sheet, place, Vector3d.CrossProduct(run, sheet.Plane.Normal))
            + new WidgetPart(new Primitive.Path(first, last)) { Role = WidgetRole.Line }
            + new WidgetPart(new Primitive.Ruler(rail, [new Graduation(1d / (divisions.Count - 1), Scale.Percent.Notation) {
                Marks = divisions.Map(static at => (Scalar)(float)at),
            }]) { Labeled = false, Side = RulerSide.Both, Major = 4d, Ends = true }) { Role = WidgetRole.Tick };
        return axis + RampGrip(sheet, Handle(from: true), firstStrong) + RampGrip(sheet, Handle(from: false), !firstStrong);
    }

    private static Handle RampGrip(Rectangle3d sheet, Bound<UnitPoint> point, bool strong)
        => sheet.Point(point).Gripped(grip => grip with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Marker = GripUserInterfaceObjectShape.Circle }],
            Style = new WidgetStyle { Fill = Some<WidgetPaint>(strong ? Outline : s_shade), Stroke = Some<WidgetPaint>(Outline) },
        });

    private static Widget RampGuide(Rectangle3d sheet, UnitLine place, Vector3d direction)
        => new(Seq(place.From, place.To).Choose(at => sheet.CrossSection(at, direction)).Map(line =>
            new WidgetPart(new Primitive.Path(line.From, line.To)) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { Stroke = Some<WidgetPaint>(Outline) },
            }));

    internal static CoverageLayer LightEnded(CoverageLayer layer, CoverageSource.Light light, int index, double stops) {
        float moved = LightAt(stops);
        (float, float) ends = (index, light.LuminanceRamp) switch {
            (0, true) => (float.Min(moved, light.Levels.High * float.Exp2(-(float)LightStops.Step)), light.Levels.High),
            (_, true) => (light.Levels.Low, float.Max(moved, light.Levels.Low * float.Exp2((float)LightStops.Step))),
            (0, false) => (moved, light.Levels.High),
            (_, false) => (light.Levels.Low, moved),
        };
        return layer with {
            Source = light with { Levels = new LevelRange(float.Min(ends.Item1, ends.Item2), float.Max(ends.Item1, ends.Item2)) },
            Inverted = layer.Inverted != (ends.Item1 > ends.Item2),
        };
    }

    internal static Widget LightBar(Rectangle3d sheet, params Seq<Bound<double>> values) {
        LineCurve rail = new(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d));
        Seq<Graduation> graduations = [new Graduation(1d, Stops)];
        return new WidgetPart(new Primitive.Ruler(new Rail(rail, LightStops.Low.At, LightStops.High.At), graduations) { Ends = false }) { Role = WidgetRole.Tick }
            + Monoid.combine(values.Map(value => (Widget)Handles.Along(value, rail)));
    }

    internal static Widget Distances(GradedFrame frame, Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, Func<UnitsNet.Length, bool, string> label)
        => new DepthSpan(frame.Camera, span) {
            Names = (Wording.Write(LocalText.Culture, "Part.Near"), Wording.Write(LocalText.Culture, "Part.Far")),
            Label = label,
            Farthest = frame.DepthRange.Map(static range => range.Far),
        };

    internal static bool IsDistanceEdge(UnitsNet.Length near, UnitsNet.Length far) => (float)far.Meters <= float.BitIncrement((float)near.Meters);

    internal static CoverageSource.Distance DistanceEdge(UnitsNet.Length near) => new(near, UnitsNet.Length.FromMeters(float.BitIncrement((float)near.Meters)));

    internal static (UnitsNet.Length Near, UnitsNet.Length Far) DistanceEnds(CoverageLayer layer)
        => layer.Source is CoverageSource.Distance held ? (held.Near, held.Far) : (CoverageSource.Distance.Default.Near, CoverageSource.Distance.Default.Far);

    internal static CoverageLayer DistanceEnded(CoverageLayer layer, (UnitsNet.Length Near, UnitsNet.Length Far) pair)
        => layer with {
            Source = pair.Near.CompareTo(pair.Far) switch {
                < 0 => new CoverageSource.Distance(pair.Near, pair.Far),
                > 0 => new CoverageSource.Distance(pair.Far, pair.Near),
                _ => DistanceEdge(pair.Near),
            },
            Inverted = layer.Inverted != (pair.Near > pair.Far),
        };

    internal static float LightAt(double stops) => Metering.MiddleGray * float.Exp2((float)stops);

    internal static double StopsAt(float light) => double.Clamp(double.Log2(light / Metering.MiddleGray), LightStops.Low.At, LightStops.High.At);
}
