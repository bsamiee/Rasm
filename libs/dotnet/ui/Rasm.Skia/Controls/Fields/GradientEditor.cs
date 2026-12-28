using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RampBar(Bound<ColorRamp> Value) : View.Component {
    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public bool Alpha { get; init; } = true;
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        }).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
        QuantityFormat format = Value.Formatted(context.Format);
        Ticks ticks = new(Scale.Percent, Fine);
        Grips<ColorRamp> grips = ticks.Stepping(FieldGrips.Geared(Grips.Ramp), Shift);
        View bar = Value.Value.Map(ramp => new Part.Drag<ColorRamp>(Value, grips) {
            Chosen = Chosen,
            Fine = Fine,
            Snaps = Snaps,
            Face = (key, _) => Stopped(ramp, key, ticks, format, context),
        }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Painted(ramp))).IfNone(Bound.Blank).Grown();
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal, Seq(bar) + (offered.IsEmpty ? [] : Seq<View>(new ChoiceField<ColorRamp>(new Chosen<ColorRamp>.One(Value)) {
            Form = ControlForm.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)) {
                Picture = new ItemPicture.Drawn(Painted(ramp)),
            },
        }))) {
            Gap = Gap.Row,
            Style = new(StyleRole.Field),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }, Value);

        static Option<ColorRamp> Shift(ColorRamp ramp, Key key, Func<double, (double Low, double High), double> change)
            => from index in FieldGrips.Channel(key).Filter(held => held < ramp.Stops.Count)
               let limits = Limits(ramp, index)
               let target = change(ramp.Stops[index].At, limits)
               where double.IsFinite(target)
               select Grips.Ramp.Moved(ramp, [new Grip(key, FieldGrips.OnTrack(PhysicalAxis.Horizontal, double.Clamp(target, limits.Low, limits.High)))], KeyModifiers.None).Value;
    }

    private View Stopped(ColorRamp ramp, Key key, Ticks ticks, QuantityFormat format, Context context) {
        View marker = new Layers {
            Style = new(StyleRole.Stop),
            Spoken = (from index in FieldGrips.Channel(key)
                      from stop in ramp.Stops.At(index)
                      select ticks.Spoken(Value, format, stop.At, Limits(ramp, index), index, ramp.Stops.Count)).IfNone(Accessible.Derived),
        };
        return Value.Settable ? new Opening(marker, Opened) { Trigger = new Trigger.Secondary() } : marker;

        View Opened() {
            Configuration gamut = Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut);
            Bound<Unicolour> stopColor = Value.Focused(
                held => held.Stops.At(key).Map(stop => (stop.Color.Literal || context.Enclosing.Bind(scope => scope.Enclosing.Color(stop.Color))
                    .Map(color => color.ToUnicolour(gamut))).IfNone(() => new Unicolour(gamut, ColourSpace.Rgb, 0d))),
                (held, color) => held.WithStops(held.Stops.Map((stop, index) => Grips.Keyed(index) == key ? stop with { Color = new ColorValue.Fixed(color) } : stop))) with {
                Key = key.Under(Value.Key),
            };
            ColorBar editor = new(stopColor) { Alpha = Alpha, Gamut = Gamut, Space = Space, Fine = Fine, Snaps = Snaps };
            return stopColor.Value.Map<View>(color => editor.Picker(ColorBar.In(color, gamut), [], format.Culture)).IfNone(Bound.Blank);
        }
    }

    private static (double Low, double High) Limits(ColorRamp ramp, int index)
        => (index is 0 ? 0d : (float)ramp.Stops[index - 1].At, index + 1 < ramp.Stops.Count ? (float)ramp.Stops[index + 1].At : 1d);

    private static View Painted(ColorRamp ramp) => ColorBar.Patched(new Paint.Gradient(ramp, new GradientShape.Linear(0f)));
}
