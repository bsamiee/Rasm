using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Wacton.Unicolour;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CoverageControls {
    internal static Unicolour Outline { get; } = new(ColourSpace.Rgb, 1d);
    internal static Notation.Number Stops { get; } = new(1) { Signed = true, Suffix = Wording.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops { get; } = new Scale(Stops).Within(ScopeKind.Stops.Low, ScopeKind.Stops.High) with { Step = 0.1d };
    internal static CoverageSource.Ramp DefaultRamp { get; } = new(new UnitLine(
        UnitPoint.Center with { Y = Fraction.Clamped(0.25f) }, UnitPoint.Center with { Y = Fraction.Clamped(0.75f) }));

    internal static double StopsAt(float light, double by = 0d) => double.Clamp(Metering.Stops(light) + by, LightStops.Low.At, LightStops.High.At);

    internal static Widget LightBar(Rectangle3d sheet, params Seq<(Bound<double> Stops, Option<string> Label)> values) {
        LineCurve rail = new(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d));
        return new WidgetPart(new Primitive.Ruler(new Track(rail, LightStops.Low.At, LightStops.High.At), [new Graduation(1d, Stops)]) { Ends = false }) { Role = WidgetRole.Tick }
            + Monoid.combine(values.Map(value => (Widget)Handles.Along(value.Stops, rail)
                .Gripped(grip => grip with { Readout = value.Label.Map(static text => (Readout)text) || grip.Readout })));
    }

    internal static Widget Drawn(WidgetState<CoverageLayer> layer, GradedFrame frame, Func<string, bool, string> label, Func<UnitPoint, bool, Widget> ends) {
        QuantityFormat format = RhinoQuantities.Of(layer.Document);
        Rectangle3d sheet = frame.Camera.Sheet;
        return On<CoverageSource.Ramp>(Ramp) + On<CoverageSource.Shape>(Shape) + On<CoverageSource.Distance>(Distance) + On<CoverageSource.Light>(Light) + On<CoverageSource.Clouds>(Clouds);

        string Word(string key) => Wording.Write(format.Culture, key);

        Widget On<TSource>(Func<WidgetState<TSource>, Widget> drawn) where TSource : CoverageSource
            => layer.Under<TSource>(new Key.Named(typeof(TSource).Name), static held => held.Source is TSource source ? Some(source) : None,
                static (held, source) => held with { Source = source }).Map(drawn).IfNone(Widget.Empty);

        Widget Ramp(WidgetState<CoverageSource.Ramp> ramp) {
            UnitLine along = ramp.Value.Along;
            (Point3d first, Point3d last) = (sheet.PointAt(along.From), sheet.PointAt(along.To));
            return sheet.Line(ramp.Of(Property.Of(static (CoverageSource.Ramp held) => held.Along) with { Name = Word("Part.Gradient") }))
                + new WidgetPart(Seq(along.From, along.To).Choose(at => sheet.CrossSection(at, Vector3d.CrossProduct(last - first, sheet.Plane.Normal)))
                    .Map<Primitive>(static line => new Primitive.Path(line.From, line.To))) {
                    Role = WidgetRole.Guide,
                    Style = new WidgetStyle { Stroke = Some<WidgetPaint>(Outline) },
                }
                + new WidgetPart(new Primitive.Ruler(new Track(new Primitive.Path(first, last), 0d, 1d), [new Graduation(1d / 8d, Scale.Percent.Notation)]) {
                    Labeled = false,
                    Side = RulerSide.Both,
                }) { Role = WidgetRole.Tick }
                + ends(along.From, arg2: true) + ends(along.To, arg2: false);
        }

        Widget Shape(WidgetState<CoverageSource.Shape> shape)
            => sheet.Area(shape.Of(new Property<CoverageSource.Shape, UnitRect>(new Key.Named(nameof(CoverageSource.Shape.Region)), Word("Vary.Place"),
                held => Some(held.Region.Bounds(frame.Extent))) {
                Write = Some<Func<CoverageSource.Shape, UnitRect, Fin<CoverageSource.Shape>>>((held, area) =>
                    held.Region.Filling(area, frame.Extent).Map(region => held with { Region = region })),
            }));

        Widget Distance(WidgetState<CoverageSource.Distance> distance)
            => frame.DepthRange.Map(depth => frame.Camera.Depths(distance.Of(new Property<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far)>(
                    new Key.Named(nameof(CoverageSource.Distance)), Word("Pill.Distance"), static held => Some((held.Near, held.Far))) {
                Domain = static _ => new Domain<(UnitsNet.Length Near, UnitsNet.Length Far)>.Measured(Scale.Length.Above(0d)),
                Write = Some<Func<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far), Fin<CoverageSource.Distance>>>(static (held, next) =>
                    new CoverageSource.Distance(next.Near, held.Near == held.Far ? next.Near : next.Far)),
            }), (Word("Part.Near"), Word("Part.Far")), (at, near) => label(layer.Units.Format(at), near), depth.Far)).IfNone(Widget.Empty);

        Widget Light(WidgetState<CoverageSource.Light> light)
            => light.Value.Channel != EdgeChannel.Luma ? Widget.Empty : LightBar(sheet, Seq(a: true, b: false).Choose(first => {
                Bound<double> end = light.Of(new Property<CoverageSource.Light, double>(new Key.Ordinal(first ? 0u : 1u), Word("Pill.Light"),
                    held => Some(first ? held.Levels.Low : held.Levels.High).Filter(float.IsFinite).Map(static level => StopsAt(level))) {
                    Domain = static _ => new Domain<double>.Measured(LightStops),
                    Write = Some<Func<CoverageSource.Light, double, Fin<CoverageSource.Light>>>((held, stops) => held with { Levels = Ended(held, first, Metering.Light(stops)) }),
                });
                return end.Value.Map(stops => (Stops: end, Label: Some(label(format.Write(Stops, stops), first))));
            }));

        Widget Clouds(WidgetState<CoverageSource.Clouds> clouds) {
            Bound<float> size = clouds.Of(new Property<CoverageSource.Clouds, float>(new Key.Named(nameof(NoiseSource.ScaleX)), Word("Vary.PatchSize"),
                static held => Some((float)held.Noise.ScaleX)) {
                Domain = static _ => new Domain<float>.Measured(Scale.Percent.Within(0.01d, 1d)),
                Write = Some<Func<CoverageSource.Clouds, float, Fin<CoverageSource.Clouds>>>(static (held, width) =>
                    ShortSideLength.TryCreate(width, out ShortSideLength? next, out Fault<ImagingReason>? fault) ? held.Noise.Rescaled(next).Map(noise => held with { Noise = noise }) : fault),
            });
            Bound<float> softness = clouds.Of(new Property<CoverageSource.Clouds, float>(new Key.Named(nameof(NoiseSource.Octaves)), Word("Vary.Softness"),
                static held => held.Noise.Basis is Perlin ? Some(1f - held.Noise.Octaves.Roughness) : None) {
                Domain = static _ => new Domain<float>.Measured(Scale.Percent),
                Write = Some<Func<CoverageSource.Clouds, float, Fin<CoverageSource.Clouds>>>(static (held, share) =>
                    held with { Noise = held.Noise with { Octaves = held.Noise.Octaves with { Roughness = 1f - share } } }),
            });
            return Handles.Radius(size, sheet.Plane with { Origin = sheet.PointAt(0.5d, 0.5d) }, 12d, 104d)
                + softness.Value.Map(_ => (Widget)Handles.Along(softness, new LineCurve(sheet.PointAt(0.4d, 0.27d), sheet.PointAt(0.6d, 0.27d)))).IfNone(Widget.Empty);
        }
    }

    private static LevelRange Ended(CoverageSource.Light light, bool first, float moved) {
        float apart = light.LuminanceRamp ? float.Exp2((float)LightStops.Step) : 1f;
        return first ? light.Levels with { Low = float.Min(moved, light.Levels.High / apart) } : light.Levels with { High = float.Max(moved, light.Levels.Low * apart) };
    }
}
