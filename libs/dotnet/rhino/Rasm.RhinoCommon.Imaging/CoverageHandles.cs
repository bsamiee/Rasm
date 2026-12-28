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
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CoverageHandles(Scale LightStops, WidgetPaint Outline,
    (string Gradient, string Place, string Light, string Distance, (string Near, string Far) Depths, string PatchSize, string Softness) Names) {
    public static double StopsAt(Scale scale, float light, double by = 0d) => double.Clamp(Metering.Stops(light) + by, scale.Low.At, scale.High.At);

    public static Widget LightBar(Scale scale, Rectangle3d sheet, params Seq<(Bound<double> Stops, Option<string> Label)> values) {
        Track rail = new(new Primitive.Path(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d)), scale.Low.At, scale.High.At);
        return new WidgetPart(new Primitive.Ruler(rail, [new Graduation(1d, scale.Notation)]) { Ends = false }) { Role = WidgetRole.Tick }
            + Monoid.combine(values.Map(value => (Widget)Handles.Along(value.Stops, rail)
                .Gripped(grip => grip with { Readout = value.Label.Map(static text => (Readout)text) || grip.Readout })));
    }

    public Widget Drawn(WidgetState<CoverageLayer> layer, GradedFrame frame, Func<string, bool, string> label, Func<UnitPoint, bool, Widget> ends) {
        QuantityFormat format = RhinoQuantities.Of(layer.Document);
        Rectangle3d sheet = frame.Camera.Sheet;
        return On<CoverageSource.Ramp>(Ramp) + On<CoverageSource.Shape>(Shape) + On<CoverageSource.Distance>(Distance) + On<CoverageSource.Light>(Light) + On<CoverageSource.Clouds>(Clouds);

        Widget On<TSource>(Func<WidgetState<TSource>, Widget> drawn) where TSource : CoverageSource
            => layer.Under<TSource>(new Key.Named(nameof(CoverageLayer.Source)), static held => held.Source is TSource source ? Some(source) : None,
                static (held, source) => held with { Source = source }).Map(drawn).IfNone(Widget.Empty);

        Widget Ramp(WidgetState<CoverageSource.Ramp> ramp) {
            UnitLine along = ramp.Value.Along;
            (Point3d first, Point3d last) = (sheet.PointAt(along.From), sheet.PointAt(along.To));
            return sheet.Line(ramp.Of(Property.Of(static (CoverageSource.Ramp held) => held.Along) with { Name = Names.Gradient }))
                + new WidgetPart(Seq(along.From, along.To).Choose(at => sheet.CrossSection(at, Vector3d.CrossProduct(last - first, sheet.Plane.Normal)))
                    .Map<Primitive>(static line => new Primitive.Path(line.From, line.To))) {
                    Role = WidgetRole.Guide,
                    Style = new WidgetStyle { Stroke = Some(Outline) },
                }
                + new WidgetPart(new Primitive.Ruler(new Track(new Primitive.Path(first, last), 0d, 1d), [new Graduation(1d / 8d, Scale.Percent.Notation)]) {
                    Labeled = false,
                    Side = RulerSide.Both,
                }) { Role = WidgetRole.Tick }
                + ends(along.From, arg2: true) + ends(along.To, arg2: false);
        }

        Widget Shape(WidgetState<CoverageSource.Shape> shape)
            => sheet.Area(shape.Of(new Property<CoverageSource.Shape, UnitRect>(new Key.Named(nameof(CoverageSource.Shape.Region)), Names.Place,
                held => Some(held.Region.Bounds(frame.Extent))) {
                Write = Some<Func<CoverageSource.Shape, UnitRect, Fin<CoverageSource.Shape>>>((held, area) =>
                    held.Region.Filling(area, frame.Extent).Map(region => held with { Region = region })),
            }));

        Widget Distance(WidgetState<CoverageSource.Distance> distance)
            => frame.DepthRange.Map(depth => frame.Camera.Depths(distance.Of(new Property<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far)>(
                    new Key.Named(nameof(CoverageSource.Distance)), Names.Distance, static held => Some((held.Near, held.Far))) {
                Domain = static _ => new Domain<(UnitsNet.Length Near, UnitsNet.Length Far)>.Measured(Scale.Length.Above(0d)),
                Write = Some<Func<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far), Fin<CoverageSource.Distance>>>(static (held, next) =>
                    new CoverageSource.Distance(next.Near, held.Near == held.Far ? next.Near : next.Far)),
            }), Names.Depths, (at, near) => label(layer.Units.Format(at), near), depth.Far)).IfNone(Widget.Empty);

        Widget Light(WidgetState<CoverageSource.Light> light)
            => light.Value.Channel != EdgeChannel.Luma ? Widget.Empty : LightBar(LightStops, sheet, Seq(a: true, b: false).Choose(first => {
                Bound<double> end = light.Of(new Property<CoverageSource.Light, double>(new Key.Ordinal(first ? 0u : 1u), Names.Light,
                    held => Some(first ? held.Levels.Low : held.Levels.High).Filter(float.IsFinite).Map(level => StopsAt(LightStops, level))) {
                    Domain = _ => new Domain<double>.Measured(LightStops),
                    Write = Some<Func<CoverageSource.Light, double, Fin<CoverageSource.Light>>>((held, stops) => held with { Levels = Ended(held, first, Metering.Light(stops)) }),
                });
                return end.Value.Map(stops => (Stops: end, Label: Some(label(format.Write(LightStops.Notation, stops), first))));
            }));

        Widget Clouds(WidgetState<CoverageSource.Clouds> clouds) {
            Bound<float> size = clouds.Of(new Property<CoverageSource.Clouds, float>(new Key.Named(nameof(NoiseSource.ScaleX)), Names.PatchSize,
                static held => Some((float)held.Noise.ScaleX)) {
                Domain = static _ => new Domain<float>.Measured(Scale.Percent.Within(0.01d, 1d)),
                Write = Some<Func<CoverageSource.Clouds, float, Fin<CoverageSource.Clouds>>>(static (held, width) =>
                    ShortSideLength.TryCreate(width, out ShortSideLength? next, out Fault<ImagingReason>? fault) ? held.Noise.Rescaled(next).Map(noise => held with { Noise = noise }) : fault),
            });
            Bound<float> softness = clouds.Of(new Property<CoverageSource.Clouds, float>(new Key.Named(nameof(NoiseSource.Octaves)), Names.Softness,
                static held => held.Noise.Basis is Perlin ? Some(1f - held.Noise.Octaves.Roughness) : None) {
                Domain = static _ => new Domain<float>.Measured(Scale.Percent),
                Write = Some<Func<CoverageSource.Clouds, float, Fin<CoverageSource.Clouds>>>(static (held, share) =>
                    held with { Noise = held.Noise with { Octaves = held.Noise.Octaves with { Roughness = 1f - share } } }),
            });
            return Handles.Radius(size, sheet.Plane with { Origin = sheet.PointAt(0.5d, 0.5d) }, 12d, 104d)
                + softness.Value.Map(_ => (Widget)Handles.Along(softness, new Track(new Primitive.Path(sheet.PointAt(0.4d, 0.27d), sheet.PointAt(0.6d, 0.27d)), 0d, 1d))).IfNone(Widget.Empty);
        }
    }

    private LevelRange Ended(CoverageSource.Light light, bool first, float moved) {
        float apart = light.LuminanceRamp ? float.Exp2((float)LightStops.Step) : 1f;
        return first ? light.Levels with { Low = float.Min(moved, light.Levels.High / apart) } : light.Levels with { High = float.Max(moved, light.Levels.Low * apart) };
    }
}
