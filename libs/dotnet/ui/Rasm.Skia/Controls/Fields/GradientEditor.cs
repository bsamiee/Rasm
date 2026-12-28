using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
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
    public bool Alpha { get; init; } = true;
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    public override View Build(BuildContext context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + (Value.Domain is Domain<ColorRamp>.Offered { Items: var items }
            ? items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)) : [])).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
        QuantityFormat format = Value.Formatted(context.Format);
        ValueTrack track = ValueTrack.Bar;
        Measurement<ColorRamp> measured = new(Value with { Domain = new Domain<ColorRamp>.Measured(Scale.Percent) }, s_places, format) { Fine = context.Style<DragStyle>().Fine };
        Interaction.Drag<ColorRamp> placed = measured.Drag(at => track.At(at, (float)Fraction.Half), (at, size) => measured.At(track.Share(at), size));
        View bar = Value.Value.Map(ramp => (placed with {
            Grips = Grips.Ramp.OnLattice() with { Adjusted = placed.Grips.Adjusted },
            Chosen = Chosen,
            Face = (key, at) => Value.Stopped(key, placed.Face(key, at), static (held, at) => held.Stops.At(at).Map(static stop => stop.Color),
                static (held, at, color) => held.WithStops(held.Stops.Map((stop, index) => Grips.Keyed(index) == at ? stop with { Color = color } : stop)),
                stop => stop.Value.Map<View>(color => new ColorPicker(stop) { Alpha = Alpha, Gamut = Gamut, Space = Space }
                    .Picker(ColorPicker.In(color, Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut)), [], format.Culture)).IfNone(Bound.Blank)),
        }).Drawn(track.Plane, Painted(ramp))).IfNone(Bound.Blank);
        Seq<View> tools = offered.IsEmpty ? [] : Seq<View>(new ChoiceField<ColorRamp>(Value) {
            Kind = ControlKind.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)).Styled(picture: new ItemPicture.Drawn(Painted(ramp))),
        });
        return Alpha ? WithOpacity(bar, tools, format) : Value.Tracked(bar, tools);
    }

    private View WithOpacity(View bar, Seq<View> tools, QuantityFormat format) {
        string name = Readout.Words.Write(format.Culture, "Color.Alpha");
        Key key = new Key.Named(nameof(ColorRamp.Opacity)).Under(Value.Key);
        Bound<bool> enabled = Value.Focused(static ramp => Some(ramp.Opacity.IsSome),
            static (ramp, on) => on && ramp.Opacity.IsNone
                ? ResponseCurve.Validated([UnitPoint.BottomLeading, UnitPoint.BottomTrailing], ResponseBlend.Linear).Map(curve => ramp with { Opacity = curve })
                : ramp with { Opacity = on ? ramp.Opacity : None }) with { Key = new Key.Named(nameof(Option<>.IsSome)).Under(key), Name = name };
        Bound<ResponseCurve> opacity = Value.Focused(static ramp => ramp.Opacity, static (ramp, curve) => ramp with { Opacity = curve }) with { Key = key, Name = name };
        View track = Value.Tracked(bar, tools.Add(new Toggle(enabled) { Kind = ControlKind.Check, Content = [new Text(name) { MaxLines = 1 }] }));
        return opacity.Value.IsSome
            ? new Flex(PhysicalAxis.Vertical, track, new CurveEditor(opacity) { UpName = name }) { Gap = Gap.Row, Width = Sizing.Fill }
            : track;
    }

    private static View Painted(ColorRamp ramp) => ColorPicker.Patched(new Paint.Gradient(ramp, new GradientShape.Linear(0f)));
}
