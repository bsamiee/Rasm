using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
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

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        }).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
        QuantityFormat format = Value.Formatted(context.Format);
        ValueTrack track = ValueTrack.Bar;
        Measurement<ColorRamp> measured = new(Value with { Domain = new Domain<ColorRamp>.Measured(Scale.Percent) }, s_places, format) { Fine = Fine };
        Part.Drag<ColorRamp> placed = measured.Drag(at => track.At(at, (float)Fraction.Half), (at, size) => measured.At(track.Share(at), size));
        View bar = Value.Value.Map(ramp => (placed with {
            Grips = FieldGrips.Latticed(Grips.Ramp) with { Incremented = placed.Grips.Incremented, Endpoint = placed.Grips.Endpoint, Assigned = placed.Grips.Assigned },
            Chosen = Chosen,
            Snaps = Snaps,
            Face = (key, at) => Stopped(placed.Face(key, at) with { Style = StyleRole.Stop }, key, format, context),
        }).Drawn(track.Plane, Painted(ramp))).IfNone(Bound.Blank).Grown();
        return (new Flex(PhysicalAxis.Horizontal, Seq(bar) + (offered.IsEmpty ? [] : Seq<View>(new ChoiceField<ColorRamp>(new Chosen<ColorRamp>.One(Value)) {
            Kind = ControlKind.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)).Styled(picture: new ItemPicture.Drawn(Painted(ramp))),
        }))) {
            Gap = Gap.Row,
            Style = StyleRole.Field,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }).Showing(Value);
    }

    private View Stopped(View marker, Key key, QuantityFormat format, Context context) {
        return Value.Settable ? new Opening(marker, Opened) { Trigger = new Trigger.Secondary() } : marker;

        View Opened() {
            Configuration gamut = Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut);
            Bound<Unicolour> stopColor = Value.Focused(
                held => held.Stops.At(key).Map(static stop => stop.Color),
                (held, color) => held.WithStops(held.Stops.Map((stop, index) => Grips.Keyed(index) == key ? stop with { Color = color } : stop))) with {
                Key = key.Under(Value.Key),
            };
            ColorPicker editor = new(stopColor) { Alpha = Alpha, Gamut = Gamut, Space = Space, Fine = Fine, Snaps = Snaps };
            return stopColor.Value.Map<View>(color => editor.Picker(ColorPicker.In(color, gamut), [], format.Culture)).IfNone(Bound.Blank);
        }
    }

    private static View Painted(ColorRamp ramp) => ColorPicker.Patched(new Paint.Gradient(ramp, new GradientShape.Linear(0f)));
}
