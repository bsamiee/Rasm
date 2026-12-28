using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradientEditor(Bound<ColorRamp> Value) : View.Component {
    private static readonly Numbers<ColorRamp> s_places = new(
        static ramp => ramp.Stops.Map<double>(static stop => (float)stop.At),
        static (ramp, places) => ramp.WithStops(ramp.Stops.Zip(places, static (stop, at) => stop with { At = Fraction.Clamped((float)at) }))) { Ordered = true };

    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public bool Alpha { get; init; } = true;
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    public override View Build(BuildContext context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        }).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
        QuantityFormat format = Value.Formatted(context.Format);
        ValueTrack track = ValueTrack.Bar;
        Measurement<ColorRamp> measured = new(Value with { Domain = new Domain<ColorRamp>.Measured(Scale.Percent) }, s_places, format) { Fine = Fine };
        Interaction.Drag<ColorRamp> placed = measured.Drag(at => track.At(at, (float)Fraction.Half), (at, size) => measured.At(track.Share(at), size));
        View bar = Value.Value.Map(ramp => (placed with {
            Grips = Grips.Ramp.OnLattice() with { Adjusted = placed.Grips.Adjusted },
            Chosen = Chosen,
            Snaps = Snaps,
            Face = (key, at) => Value.Stopped(key, placed.Face(key, at), static (held, at) => held.Stops.At(at).Map(static stop => stop.Color),
                static (held, at, color) => held.WithStops(held.Stops.Map((stop, index) => Grips.Keyed(index) == at ? stop with { Color = color } : stop)),
                stop => stop.Value.Map<View>(color => new ColorPicker(stop) { Alpha = Alpha, Gamut = Gamut, Space = Space, Fine = Fine, Snaps = Snaps }
                    .Picker(ColorPicker.In(color, Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut)), [], format.Culture)).IfNone(Bound.Blank)),
        }).Drawn(track.Plane, Painted(ramp))).IfNone(Bound.Blank);
        return Value.Tracked(bar, offered.IsEmpty ? [] : Seq<View>(new ChoiceField<ColorRamp>(Value) {
            Kind = ControlKind.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)).Styled(picture: new ItemPicture.Drawn(Painted(ramp))),
        }));
    }

    private static View Painted(ColorRamp ramp) => ColorPicker.Patched(new Paint.Gradient(ramp, new GradientShape.Linear(0f)));
}
