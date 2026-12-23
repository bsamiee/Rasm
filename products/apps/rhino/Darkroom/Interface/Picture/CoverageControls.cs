using Darkroom.Interface.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino.UI;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Interface.Picture;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CoverageControls {
    internal static Unicolour Outline { get; } = new(ColourSpace.Rgb, 1d);
    private static readonly Unicolour s_shade = new(ColourSpace.Rgb, 0d);
    internal static Notation.Number Stops { get; } = new(1) { Signed = true, Suffix = DarkroomWords.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops { get; } = new Scale(Stops).Within(ScopeKind.Stops.Low, ScopeKind.Stops.High) with { Step = 0.1d };
    internal static Scale DistanceScale { get; } = Scale.Length.Above(0d);

    internal static Command<DarkroomState> Done { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static room =>
        DarkroomState.Write(room.Document, static view => view with { Tool = None, Preview = None }));

    internal static Display<DarkroomState> Title(string key, string label, Option<string> detail)
        => Row.Show<DarkroomState>(key, _ => new View.Flex(PhysicalAxis.Horizontal,
            Seq<View>(new View.Text(label) { Role = TypeRole.Label }) + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()) {
            Align = UnitPoint.Center,
            Gap = Gap.Inner,
            Style = new(StyleRole.Button),
        });

    internal static Fin<IO<Unit>> Leaving(DarkroomState room, Guid id, Func<Effect, Fin<Effect>> edit)
        => room.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id)).Bind(edit).Map(next =>
            room.Apply(new EffectEdit.Replace(next)) >> DarkroomState.Write(room.Document, static view => view with { Tool = None, Preview = None }));

    internal static CoverageSource.Ramp DefaultRamp { get; } = new(new UnitLine(Inside(UnitPoint.Top), Inside(UnitPoint.Bottom)));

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

    internal static Widget FloorLines(GradedFrame frame, Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, Func<UnitsNet.Length, bool, string> label) {
        CameraView camera = frame.Camera;
        Rhino.LengthUnit unit = camera.Unit;
        double unitsPerMeter = Quantities.As(UnitsNet.Length.FromMeters(1d), unit);
        const double Minimum = 0d;
        double farthest = span.Value.Map(pair => Quantities.As(pair.Far, unit)).Filter(double.IsFinite).IfNone(Minimum);
        double maximum = double.Max(farthest + unitsPerMeter, frame.DepthRange.Map(pair => Quantities.As(pair.Far, unit)).IfNone(camera.Window.Far));
        Seq<bool> ends = span.Value.Exists(static pair => pair.Near != pair.Far) ? [true, false] : [true];
        return Monoid.combine(ends.Map(first => (Widget)FloorLine(camera, span, label, first, (Minimum, maximum))));
    }

    private static Handle FloorLine(CameraView camera, Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, Func<UnitsNet.Length, bool, string> label, bool first,
        (double Min, double Max) range) {
        Plane eye = camera.Pose.Frame;
        Rectangle3d sheet = camera.Sheet;
        Rhino.LengthUnit unit = camera.Unit;
        Bound<UnitsNet.Length> distance = span.Focused(pair => Optional(first ? pair.Near : pair.Far).Filter(static at => double.IsFinite(at.Meters.ToDouble())),
            (pair, value) => first ? (value, pair.Far) : (pair.Near, value)) with {
            Key = new Key.Named(first ? nameof(CoverageSource.Distance.Near) : nameof(CoverageSource.Distance.Far)).Under(span.Key),
            Name = first ? DarkroomWords.Write(LocalText.Culture, "Part.Near") : DarkroomWords.Write(LocalText.Culture, "Part.Far"),
            Domain = new Domain<UnitsNet.Length>.Measured(DistanceScale.Within(range.Min, range.Max)),
        };
        double at = distance.Value.Map(length => Quantities.As(length, unit)).IfNone(range.Min);
        Vector3d sight = -eye.ZAxis;
        Vector3d along = new(sight.X, sight.Y, 0d);
        Vector3d vertical = sheet.Plane.YAxis;
        bool floor = !along.IsTiny() && double.Abs(vertical.Z) > RhinoMath.ZeroTolerance && camera.TargetDepth > 0d;
        Point3d origin = new(eye.Origin.X, eye.Origin.Y, 0d);
        double depth = Vector3d.Multiply(origin - eye.Origin, sight);
        double scale = floor ? along.Length : 1d;
        double Traveled(double value) => floor ? (value - depth) / scale : value;
        Bound<double> traveled = distance.Focused(length => Some(Traveled(Quantities.As(length, unit))),
            (_, moved) => Quantities.From(floor ? moved * scale + depth : moved, unit)) with {
            Domain = new Domain<double>.Measured(Scale.Free.Within(Traveled(range.Min), Traveled(range.Max))),
        };
        Point3d OnFloor(double edge) {
            Point3d point = sheet.PointAt(edge, 0.5d);
            Point3d section = camera.Pose.Lens is CameraLens.Parallel ? point + sight * (at - camera.TargetDepth)
                : eye.Origin + (point - eye.Origin) * (at / camera.TargetDepth);
            return section - vertical * (section.Z / vertical.Z);
        }

        Point3d left = floor ? OnFloor(0d) : sheet.PointAt(0.22d, 0.2d);
        Point3d right = floor ? OnFloor(1d) : sheet.PointAt(0.78d, 0.2d);
        Handle handle = floor ? Handles.Along(traveled, new Ray3d(origin, along / scale)) : Handles.Along(traveled, new LineCurve(left, right));
        return handle with {
            Grip = handle.Grip with { Readout = Some<Readout>(label(Quantities.From(at, unit), first)) },
            Beside = [
                new WidgetPart(new Primitive.Path(left, right)) {
                    Role = WidgetRole.Line,
                    Style = new WidgetStyle { Width = Some<Scalar>(4d), Cover = 1.5d },
                },
            ],
        };
    }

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
