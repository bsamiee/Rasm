using System.Globalization;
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

    private static Widget RampAxis(Rectangle3d sheet, Bound<UnitLine> line, UnitLine place, bool firstStrong) {
        Point3d first = sheet.PointAt(place.From);
        Point3d last = sheet.PointAt(place.To);
        Seq<Fraction> divisions = Fraction.Partition(9);
        Track track = new(new Primitive.Path(first, last), 0d, 1d);
        Bound<UnitPoint> Handle(bool from) => line.Focused(held => Some(from ? held.From : held.To), (held, point) => (from, point) switch {
            (true, _) when point != held.To => held with { From = point },
            (false, _) when point != held.From => held with { To = point },
            _ => held,
        }) with { Key = new Key.Named(from ? nameof(UnitLine.From) : nameof(UnitLine.To)).Under(line.Key) };
        Vector3d run = last - first;
        Widget axis = run.IsTiny() ? Widget.Empty : RampGuide(sheet, place, Vector3d.CrossProduct(run, sheet.Plane.Normal))
            + new WidgetPart(new Primitive.Path(first, last)) { Role = WidgetRole.Line }
            + new WidgetPart(new Primitive.Ruler(track, [new Graduation(1d / (divisions.Count - 1), Scale.Percent.Notation) {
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

    internal static Widget LightBar(Rectangle3d sheet, params Seq<Bound<double>> values) {
        LineCurve rail = new(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d));
        Seq<Graduation> graduations = [new Graduation(1d, Stops)];
        return new WidgetPart(new Primitive.Ruler(new Track(rail, LightStops.Low.At, LightStops.High.At), graduations) { Ends = false }) { Role = WidgetRole.Tick }
            + Monoid.combine(values.Map(value => (Widget)Handles.Along(value, rail)));
    }

    // --- [LAYERS]

    internal static Property<CoverageLayer, T> Setting<TSource, T>(string name, Scale scale, Func<TSource, Option<T>> read, Func<TSource, T, Fin<TSource>> write, Option<Key> key = default)
        where TSource : CoverageSource where T : notnull
        => new(key.IfNone(() => new Key.Named(name)), name, layer => layer.Source is TSource source ? read(source) : None) {
            Domain = _ => new Domain<T>.Measured(scale),
            Write = Some<Func<CoverageLayer, T, Fin<CoverageLayer>>>((layer, value) => layer.Source is TSource source
                ? write(source, value).Map(next => layer with { Source = next }) : Fault.Of(SkiaReason.Unfit, name)),
        };

    internal static Widget Lights(WidgetState<CoverageLayer> layer, Rectangle3d sheet, (string First, string Last) names)
        => LightBar(sheet, Seq(true, false).Map(first => layer.Of(Setting<CoverageSource.Light, double>(first ? names.First : names.Last, LightStops,
            light => Some(first ? light.Levels.Low : light.Levels.High).Filter(float.IsFinite).Map(StopsAt), (light, stops) => light with { Levels = Ended(light, first, Metering.Light(stops)) },
            new Key.Ordinal(first ? 0u : 1u)))).Filter(static end => end.Value.IsSome));

    private static LevelRange Ended(CoverageSource.Light light, bool first, float moved) {
        float held = first ? light.Levels.High : light.Levels.Low;
        return (light.LuminanceRamp, first) switch {
            (true, true) => new LevelRange(float.Min(moved, held * float.Exp2(-(float)LightStops.Step)), held),
            (true, false) => new LevelRange(held, float.Max(moved, held * float.Exp2((float)LightStops.Step))),
            (false, _) => new LevelRange(float.Min(moved, held), float.Max(moved, held)),
        };
    }

    internal static Widget Distances(WidgetState<CoverageLayer> layer, GradedFrame frame, Func<UnitsNet.Length, bool, string> label, bool joined = false) {
        CultureInfo culture = LocalText.Culture;
        return frame.Camera.Depths(layer.Of(Setting<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far)>(Wording.Write(culture, "Pill.Distance"), DistanceScale,
                static range => Some((range.Near, range.Far)), (range, ends) => new CoverageSource.Distance(ends.Near, joined && range.Near == range.Far ? ends.Near : ends.Far))),
            (Wording.Write(culture, "Part.Near"), Wording.Write(culture, "Part.Far")), label, frame.DepthRange.Map(static range => range.Far));
    }

    internal static Widget Gradient(WidgetState<CoverageLayer> layer, Rectangle3d sheet, string name, bool firstStrong, Func<UnitLine, Widget> ends) {
        Bound<UnitLine> line = layer.Of(Setting<CoverageSource.Ramp, UnitLine>(name, Scale.Free, static ramp => Some(ramp.Along), static (_, along) => new CoverageSource.Ramp(along)));
        return line.Value.Map(place => RampAxis(sheet, line, place, firstStrong) + ends(place)).IfNone(Widget.Empty);
    }

    internal static double StopsAt(float light) => double.Clamp(Metering.Stops(light), LightStops.Low.At, LightStops.High.At);
}
